// H.264 NAL framing helpers used when preparing video for the head unit.

import Foundation

enum CarLifeNalError: Error, Equatable {
    case truncatedLength
    case invalidLength
    case missingStartCode
    case emptyUnit
}

enum CarLifeNal {
    /// Iterates copied NAL payloads from AVCC (4-byte length prefixed) data.
    static func avccUnits(_ data: Data) throws -> [Data] {
        let bytes = [UInt8](data)
        var units: [Data] = []
        var offset = 0
        while offset < bytes.count {
            guard bytes.count - offset >= 4 else { throw CarLifeNalError.truncatedLength }
            var length = 0
            for index in 0..<4 { length = (length << 8) | Int(bytes[offset + index]) }
            offset += 4
            guard length > 0, length <= bytes.count - offset else {
                throw CarLifeNalError.invalidLength
            }
            units.append(Data(bytes[offset..<offset + length]))
            offset += length
        }
        return units
    }

    /// Converts AVCC to Annex B, preserving emulation-prevention bytes.
    static func avccToAnnexB(_ data: Data) throws -> Data {
        var out = Data()
        for unit in try avccUnits(data) {
            out.append(contentsOf: [0, 0, 0, 1])
            out.append(unit)
        }
        return out
    }

    /// True when any NAL in `data` is an IDR slice.
    static func containsIDR(_ units: [Data]) -> Bool {
        units.contains { unit in
            guard let first = unit.first else { return false }
            return Int(first) & 0x1f == 5
        }
    }

    /// Drops leading NALs until the first IDR, so a keyframe can be rebuilt from an IDR onward.
    static func fromFirstIDR(_ units: [Data]) -> [Data] {
        guard let index = units.firstIndex(where: { unit in
            unit.first.map { Int($0) & 0x1f == 5 } ?? false
        }) else { return [] }
        return Array(units[index...])
    }

    /// Parses an avcC record and returns its SPS and PPS units plus coded dimensions.
    static func parameterSets(fromAvcC config: Data) throws -> (sps: [Data], pps: [Data], width: Int, height: Int) {
        let bytes = [UInt8](config)
        var offset = 0
        func u8() throws -> Int {
            guard offset < bytes.count else { throw CarLifeNalError.truncatedLength }
            defer { offset += 1 }
            return Int(bytes[offset])
        }
        func u16() throws -> Int {
            let high = try u8()
            let low = try u8()
            return high << 8 | low
        }
        func take(_ count: Int) throws -> Data {
            guard count >= 0, offset + count <= bytes.count else {
                throw CarLifeNalError.truncatedLength
            }
            defer { offset += count }
            return Data(bytes[offset..<offset + count])
        }
        guard try u8() == 1 else { throw CarLifeNalError.invalidLength }
        _ = try u8() // profile
        _ = try u8() // compatibility
        _ = try u8() // level
        let lengthSize = (try u8() & 3) + 1
        guard lengthSize != 3 else { throw CarLifeNalError.invalidLength }
        let spsCount = try u8() & 0x1f
        var sps: [Data] = []
        for _ in 0..<spsCount {
            let unit = try take(try u16())
            guard unit.first.map({ Int($0) & 0x9f == 7 }) == true else {
                throw CarLifeNalError.invalidLength
            }
            sps.append(unit)
        }
        let ppsCount = try u8()
        var pps: [Data] = []
        for _ in 0..<ppsCount {
            let unit = try take(try u16())
            guard unit.first.map({ Int($0) & 0x9f == 8 }) == true else {
                throw CarLifeNalError.invalidLength
            }
            pps.append(unit)
        }
        guard let first = sps.first else { throw CarLifeNalError.invalidLength }
        let size = try parseSpsSize(first)
        return (sps, pps, size.width, size.height)
    }

    /// Reads coded width and height from an SPS, honouring frame cropping.
    static func parseSpsSize(_ sps: Data) throws -> (width: Int, height: Int) {
        let bytes = [UInt8](sps)
        guard bytes.count > 4, Int(bytes[0]) & 0x9f == 7 else {
            throw CarLifeNalError.invalidLength
        }
        var reader = BitReader(bytes, start: 1)
        let profile = try reader.bits(8)
        try reader.skip(16)
        _ = try reader.ue() // seq_parameter_set_id
        var chromaFormat = 1
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            chromaFormat = try reader.ue()
            if chromaFormat == 3 { _ = try reader.flag() }
            _ = try reader.ue() // bit_depth_luma_minus8
            _ = try reader.ue() // bit_depth_chroma_minus8
            _ = try reader.flag() // qpprime_y_zero_transform_bypass_flag
            if try reader.flag() {
                for index in 0..<(chromaFormat == 3 ? 12 : 8) {
                    if try reader.flag() {
                        try reader.skipScalingList(size: index < 6 ? 16 : 64)
                    }
                }
            }
        }
        _ = try reader.ue() // log2_max_frame_num_minus4
        let pocType = try reader.ue()
        if pocType == 0 {
            _ = try reader.ue()
        } else if pocType == 1 {
            _ = try reader.flag()
            _ = try reader.se()
            _ = try reader.se()
            let cycle = try reader.ue()
            for _ in 0..<cycle { _ = try reader.se() }
        }
        _ = try reader.ue() // max_num_ref_frames
        _ = try reader.flag() // gaps_in_frame_num_value_allowed_flag
        let widthInMbs = try reader.ue() + 1
        let heightInMapUnits = try reader.ue() + 1
        let frameMbsOnly = try reader.flag()
        if !frameMbsOnly { _ = try reader.flag() }
        _ = try reader.flag() // direct_8x8_inference_flag
        var cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0
        if try reader.flag() {
            cropLeft = try reader.ue()
            cropRight = try reader.ue()
            cropTop = try reader.ue()
            cropBottom = try reader.ue()
        }
        let subWidth: Int = chromaFormat == 3 ? 1 : 2
        let subHeight: Int = chromaFormat == 1 ? 2 : 1
        let cropUnitX: Int = chromaFormat == 0 ? 1 : subWidth
        let verticalStep: Int = frameMbsOnly ? 1 : 2
        let cropUnitY: Int = (chromaFormat == 0 ? 1 : subHeight) * verticalStep
        let width: Int = widthInMbs * 16 - cropUnitX * (cropLeft + cropRight)
        let heightUnits: Int = 2 - (frameMbsOnly ? 1 : 0)
        let height: Int = heightUnits * heightInMapUnits * 16 - cropUnitY * (cropTop + cropBottom)
        return (width, height)
    }
}

/// Bit reader for the SPS fields we need.
struct BitReader {
    private let bytes: [UInt8]
    private var byteIndex: Int
    private var bitIndex = 0

    init(_ bytes: [UInt8], start: Int = 0) {
        self.bytes = bytes
        byteIndex = start
    }

    mutating func bits(_ count: Int) throws -> Int {
        var value = 0
        for _ in 0..<count { value = (value << 1) | Int(try bit()) }
        return value
    }

    mutating func flag() throws -> Bool { try bit() == 1 }

    mutating func skip(_ count: Int) throws {
        for _ in 0..<count { _ = try bit() }
    }

    mutating func ue() throws -> Int {
        var leading = 0
        while try bit() == 0 {
            leading += 1
            if leading > 31 { throw CarLifeNalError.invalidLength }
        }
        guard leading > 0 else { return 0 }
        return (1 << leading) - 1 + (try bits(leading))
    }

    mutating func se() throws -> Int {
        let value = try ue()
        return (value + 1) / 2 * (value % 2 == 0 ? -1 : 1)
    }

    mutating func skipScalingList(size: Int) throws {
        var lastScale = 8
        var nextScale = 8
        for _ in 0..<size {
            if nextScale != 0 {
                let delta = try se()
                nextScale = (lastScale + delta + 256) % 256
            }
            lastScale = nextScale == 0 ? lastScale : nextScale
        }
    }

    private mutating func bit() throws -> Int {
        guard byteIndex < bytes.count else { throw CarLifeNalError.truncatedLength }
        let value = (Int(bytes[byteIndex]) >> (7 - bitIndex)) & 1
        bitIndex += 1
        if bitIndex == 8 { bitIndex = 0; byteIndex += 1 }
        return value
    }
}
