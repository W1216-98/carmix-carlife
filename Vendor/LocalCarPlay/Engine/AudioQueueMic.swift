import Foundation
#if os(iOS)
import AudioToolbox
import AVFoundation

/// v2.0.5r27：用 AudioQueue 直接采麦，替掉一直起不来的 AVAudioEngine。
///
/// 2026-12-30 13:58 日志实证：无论路由是 CarAudio(24000/1) 还是钉到内置麦(48000/1)，
/// `engine.start()` 五次全报 2003329396('what') / 第一次 -10868('fmt?')，measurement 模式也没起来。
/// AVAudioEngine 的采集图在这套「本机 CarPlay 接收端 + 播放图同会话」的环境里就是建不起来。
/// AudioQueue 是更底层的输入栈，不吃 AVAudioEngine 的图结构，只要会话是 playAndRecord 就能录。
final class AudioQueueMic {
    private(set) var queue: AudioQueueRef?
    private var buffers: [AudioQueueBufferRef] = []
    private let sampleRate: Double
    private let frames: UInt32 = 960      // 20ms @48k
    private let bufferCount = 3
    private var running = false
    /// 回调只给 PCM 数据，转换/打包交给上层（复用 NativeMicrophone.send）。
    var onPCM: ((UnsafePointer<Int16>, Int) -> Void)?
    var onLog: ((String) -> Void)?

    init(sampleRate: Double = 48000) {
        self.sampleRate = sampleRate
    }

    var isRunning: Bool { running }

    func start() throws {
        guard !running else { return }
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var newQueue: AudioQueueRef?
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = AudioQueueNewInput(&format, { userData, _, inBuffer, _, _, _ in
            guard let userData, let inBuffer else { return }
            let mic = Unmanaged<AudioQueueMic>.fromOpaque(userData).takeUnretainedValue()
            let byteSize = Int(inBuffer.pointee.mAudioDataByteSize)
            guard byteSize >= 2, let data = inBuffer.pointee.mAudioData else { return }
            let samples = byteSize / 2
            mic.onPCM?(data.assumingMemoryBound(to: Int16.self), samples)
            // 归还缓冲，AudioQueue 会继续往里录。
            if let q = mic.queue { AudioQueueEnqueueBuffer(q, inBuffer, 0, nil) }
        }, selfPtr, nil, nil, 0, &newQueue)
        guard status == noErr, let newQueue else {
            throw NSError(domain: "CarMixAudioQueue", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "AudioQueueNewInput 失败 \(status)"])
        }
        queue = newQueue
        let byteSize = frames * 2
        for _ in 0..<bufferCount {
            var buffer: AudioQueueBufferRef?
            let s = AudioQueueAllocateBuffer(newQueue, byteSize, &buffer)
            if s != noErr {
                onLog?("mic_aq_alloc_failed \(s)")
                continue
            }
            if let buffer {
                buffers.append(buffer)
                AudioQueueEnqueueBuffer(newQueue, buffer, 0, nil)
            }
        }
        let startStatus = AudioQueueStart(newQueue, nil)
        guard startStatus == noErr else {
            AudioQueueDispose(newQueue, true)
            queue = nil
            buffers.removeAll()
            throw NSError(domain: "CarMixAudioQueue", code: Int(startStatus),
                          userInfo: [NSLocalizedDescriptionKey: "AudioQueueStart 失败 \(startStatus)"])
        }
        running = true
        onLog?("mic_aq_started AudioQueue 采麦 \(Int(sampleRate)) Hz / 1 声道 / 16bit")
    }

    func stop() {
        guard running || queue != nil else { return }
        running = false
        if let queue {
            AudioQueueStop(queue, true)
            AudioQueueDispose(queue, true)
        }
        queue = nil
        buffers.removeAll()
        onLog?("mic_aq_stopped AudioQueue 采集已停（会话类别与音乐未动）")
    }
}
#endif
