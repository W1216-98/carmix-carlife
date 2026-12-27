// Hardware H.264 encoder that produces AVCC access units for the head unit.

import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

enum CarLifeVideoEncoderError: Error, Equatable, LocalizedError {
    case unsupportedSize
    case sessionCreateFailed(Int32)
    case propertySetFailed(String)
    case noParameterSets
    case notReady

    var errorDescription: String? {
        switch self {
        case .unsupportedSize: return "编码尺寸无效"
        case .sessionCreateFailed(let status): return "VideoToolbox 编码失败（\(status)）"
        case .propertySetFailed(let name): return "编码器属性设置失败（\(name)）"
        case .noParameterSets: return "编码器缺少 SPS/PPS"
        case .notReady: return "编码器会话尚未就绪"
        }
    }
}

/// One encoded access unit in AVCC form plus the avcC record that describes it.
struct CarLifeVideoFormat: Equatable {
    var avcC: Data
    var width: Int
    var height: Int
}

struct CarLifeVideoFrame {
    var data: Data
    var keyFrame: Bool
    var format: CarLifeVideoFormat
    var isAnnexB = false

    /// Prepare on the bridge queue, not the UI actor. The normal 720p path returns the
    /// original compressed buffer; only the size-conversion fallback needs repacking.
    func annexBAccessUnit() -> Data? {
        if isAnnexB { return data }
        if !keyFrame { return try? CarLifeNal.avccToAnnexB(data) }
        guard let parsed = try? CarLifeNal.parameterSets(fromAvcC: format.avcC),
              let decoded = try? CarLifeNal.avccUnits(data) else { return nil }
        let units = CarLifeNal.fromFirstIDR(decoded)
        guard !units.isEmpty else { return nil }
        var bytes = Data()
        for unit in parsed.sps + parsed.pps + units {
            bytes.append(contentsOf: [0, 0, 0, 1]); bytes.append(unit)
        }
        return bytes
    }
}

/// Wraps VideoToolbox and hands frames to a sink on the encoder's own callback queue.
final class CarLifeVideoEncoder {
    private var session: VTCompressionSession?
    private let width: Int
    private let height: Int
    private let fps: Int
    private let bitrate: Int
    private let sink: (CarLifeVideoFrame) -> Void
    private let failure: ((Error) -> Void)?
    private let queue = DispatchQueue(label: "carlife.encoder")
    private var format: CarLifeVideoFormat?
    private var frameIndex: Int64 = 0
    private var ready = false

    init(
        width: Int,
        height: Int,
        fps: Int,
        bitrate: Int = 4_000_000,
        failure: ((Error) -> Void)? = nil,
        sink: @escaping (CarLifeVideoFrame) -> Void
    ) throws {
        guard width > 0, height > 0, width % 2 == 0, height % 2 == 0 else {
            throw CarLifeVideoEncoderError.unsupportedSize
        }
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrate = bitrate
        self.sink = sink
        self.failure = failure
        try configure()
    }

    deinit { invalidate() }

    var currentFormat: CarLifeVideoFormat? { queue.sync { format } }

    private func configure() throws {
        var created: VTCompressionSession?
        let specification: CFDictionary
        if #available(iOS 17.4, macOS 14.4, *) {
            specification = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            ] as CFDictionary
        } else {
            // Older systems still pick the hardware encoder when one is available.
            specification = [:] as CFDictionary
        }
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification,
            imageBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
            ] as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let created else {
            throw CarLifeVideoEncoderError.sessionCreateFailed(status)
        }
        session = created
        try set(created, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        try set(created, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        try set(created, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        try set(created, kVTCompressionPropertyKey_AverageBitRate, bitrate as NSNumber)
        try set(created, kVTCompressionPropertyKey_ExpectedFrameRate, fps as NSNumber)
        // v1.9.2 试装：关键帧间隔改成 1 帧 = 每一帧都是 I 帧（全帧内编码）。
        // 好处：任何一帧丢了/花了，下一帧自己就是完整的，画面不会糊一片、拖影不会累积，
        //       车机端解码也不依赖前帧，Wi-Fi 抖动时恢复最快。
        // 代价：同画质下码率大约翻 3~5 倍，会被 AverageBitRate 上限卡住 → 画面细节变软；
        //       车机解码压力上升。掉帧/发热明显就回退这一行（改回 fps）。
        try set(created, kVTCompressionPropertyKey_MaxKeyFrameInterval, 1 as NSNumber)
        try? set(created, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                 NSNumber(value: 1.0 / Double(max(1, fps))))
        ready = true
    }

    private func set(_ session: VTCompressionSession, _ key: CFString, _ value: AnyObject) throws {
        let status = VTSessionSetProperty(session, key: key, value: value)
        guard status == noErr else {
            throw CarLifeVideoEncoderError.propertySetFailed(key as String)
        }
    }

    func invalidate() {
        guard let session else { return }
        VTCompressionSessionInvalidate(session)
        self.session = nil
        ready = false
    }

    /// Forces the next encoded frame to be an IDR.
    func requestKeyFrame() { queue.sync { pendingForceKeyFrame = true } }

    private var pendingForceKeyFrame = false

    func encode(_ pixelBuffer: CVPixelBuffer) throws {
        guard ready, let session else { throw CarLifeVideoEncoderError.notReady }
        let force = queue.sync { () -> Bool in
            let value = pendingForceKeyFrame
            pendingForceKeyFrame = false
            return value
        }
        let options: CFDictionary? = force
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil
        let time = CMTime(value: frameIndex, timescale: Int32(fps))
        frameIndex += 1
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: time,
            duration: CMTime(value: 1, timescale: Int32(fps)),
            frameProperties: options,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            guard status == noErr else { self.failure?(CarLifeVideoEncoderError.sessionCreateFailed(status)); return }
            guard let sampleBuffer else { return }
            self.queue.async { self.deliver(sampleBuffer) }
        }
        guard status == noErr else { throw CarLifeVideoEncoderError.sessionCreateFailed(status) }
    }

    private func deliver(_ sampleBuffer: CMSampleBuffer) {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        if format == nil {
            guard let avcC = CarLifeVideoEncoder.avcC(from: formatDescription) else { return }
            let dimensions = CMVideoFormatDescriptionGetDimensions(formatDescription)
            format = CarLifeVideoFormat(
                avcC: avcC,
                width: Int(dimensions.width),
                height: Int(dimensions.height)
            )
        }
        guard let format, let data = CarLifeVideoEncoder.accessUnit(from: sampleBuffer) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
        var keyFrame = false
        if let attachments, CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(
                CFArrayGetValueAtIndex(attachments, 0), to: CFDictionary.self
            )
            let notSync = CFDictionaryGetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque())
            keyFrame = notSync == nil
        }
        sink(CarLifeVideoFrame(data: data, keyFrame: keyFrame, format: format))
    }

    /// Reads the avcC record out of an H.264 format description.
    static func avcC(from description: CMFormatDescription) -> Data? {
        // Rebuild the avcC from the parameter sets so the sink does not depend on
        // VideoToolbox's extension atom layout.
        var sets: [Data] = []
        var count = 0
        var headerLength: Int32 = 4
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            description, parameterSetIndex: 0, parameterSetPointerOut: nil,
            parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength
        ) == noErr else { return nil }
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var length = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                description, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &length, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            ) == noErr, let pointer else { return nil }
            sets.append(Data(bytes: pointer, count: length))
        }
        guard sets.count >= 2, headerLength == 4 else { return nil }
        let profile = sets[0].count > 1 ? Int(sets[0][1]) : 66
        let compatibility = sets[0].count > 2 ? Int(sets[0][2]) : 0
        let level = sets[0].count > 3 ? Int(sets[0][3]) : 30
        var avcC = Data([1, UInt8(profile), UInt8(compatibility), UInt8(level),
                         0xff, 0xe0 | UInt8(min(sets.count - 1, 31))])
        for set in sets where (set.first.map { Int($0) & 0x9f }) == 7 {
            avcC.append(contentsOf: [UInt8(set.count >> 8), UInt8(set.count & 0xff)])
            avcC.append(set)
        }
        let ppsSets = sets.filter { $0.first.map { Int($0) & 0x9f == 8 } ?? false }
        avcC.append(UInt8(ppsSets.count))
        for set in ppsSets {
            avcC.append(contentsOf: [UInt8(set.count >> 8), UInt8(set.count & 0xff)])
            avcC.append(set)
        }
        return avcC
    }

    /// Copies the AVCC sample bytes, which is what the NAL helpers expect.
    static func accessUnit(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        guard length > 0 else { return nil }
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            let status = CMBlockBufferCopyDataBytes(
                blockBuffer, atOffset: 0, dataLength: length, destination: base
            )
            return status == kCMBlockBufferNoErr
        }
        return copied ? data : nil
    }
}
