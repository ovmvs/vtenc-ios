//  PresetValidator.swift — verify that VideoToolbox itself produced the real-stream parameter sets.
//
//  Nothing in this file rewrites SPS, PPS or slice bytes.  The encoder first requests CarPlay's
//  legacy ftvc path (EncoderUsage 38), then Apple's low-latency and VCP alternatives, and supplies
//  the real streams' BT.709 / BT.601 / full-range colour signalling.  The selected encoder path is
//  what makes VideoToolbox emit the target frame_num / POC widths and bitstream restriction.  We
//  then parse its actual output and reject any encode that does not already match the captured
//  streams.  The usage-42 ScreenSharing path is also accepted with the same SPS minus the optional
//  VUI bitstream-restriction block (16 instead of 20 bytes for 720p).  This is deliberately a
//  one-way check: the preset is never patched.

import Foundation

private let expectedPresetPPS: [UInt8] = [0x28, 0xEE, 0x3C, 0xB0]
private let expectedSPS720: [UInt8] = [
    0x27, 0x64, 0x00, 0x20, 0xAC, 0x13, 0x14, 0x50, 0x14, 0x01,
    0x6E, 0x9B, 0x80, 0x80, 0x83, 0x03, 0x68, 0x22, 0x11, 0x96,
]
// Usage 42 (the ScreenSharing VCP path) omits the optional VUI bitstream-restriction block, which
// shortens the 720p SPS from 20 to 16 bytes.  It keeps the same profile, level, reference count
// and colour VUI as the captured usage-38 stream.
private let expectedSPS720NoRestriction: [UInt8] = [
    0x27, 0x64, 0x00, 0x20, 0xAC, 0x13, 0x14, 0x50, 0x14, 0x01,
    0x6E, 0x9B, 0x80, 0x80, 0x83, 0x01,
]
private let expectedSPS480: [UInt8] = [
    0x27, 0x64, 0x00, 0x1F, 0xAC, 0x13, 0x14, 0x50, 0x32, 0x0F,
    0x69, 0xB8, 0x08, 0x08, 0x30, 0x36, 0x82, 0x21, 0x19, 0x60,
]

private func presetCheckFailure(_ message: String) -> EncoderError {
    return .encodeFailed("preset check: \(message)")
}

private func presetCheckDetail(_ error: Error) -> String {
    guard case let EncoderError.encodeFailed(message) = error else {
        return error.localizedDescription
    }
    let prefix = "preset check: "
    return message.hasPrefix(prefix) ? String(message.dropFirst(prefix.count)) : message
}

private func presetHex(_ bytes: [UInt8]) -> String {
    return bytes.map { String(format: "%02X", $0) }.joined()
}

private struct PresetBitReader {
    let data: [UInt8]
    var position = 0

    init(_ bytes: [UInt8]) {
        self.data = bytes
    }

    mutating func readBits(_ count: Int) throws -> UInt32 {
        guard count >= 0, count <= 32, position + count <= data.count * 8 else {
            throw presetCheckFailure("truncated RBSP")
        }
        var value: UInt32 = 0
        for _ in 0..<count {
            let shift = 7 - (position & 7)
            let bit = (data[position >> 3] >> UInt8(shift)) & 1
            value = (value << 1) | UInt32(bit)
            position += 1
        }
        return value
    }

    mutating func readUE() throws -> Int {
        var zeros = 0
        while try readBits(1) == 0 {
            zeros += 1
            guard zeros <= 31 else { throw presetCheckFailure("Exp-Golomb value too long") }
        }
        let suffix: UInt32
        if zeros == 0 {
            suffix = 0
        } else {
            suffix = try readBits(zeros)
        }
        return Int(((UInt32(1) << zeros) - 1) + suffix)
    }
}

private func presetRBSPUnescape(_ raw: ArraySlice<UInt8>) -> [UInt8] {
    var out = [UInt8]()
    var zeros = 0
    for byte in raw {
        if zeros >= 2 && byte == 3 {
            zeros = 0
            continue
        }
        out.append(byte)
        zeros = byte == 0 ? zeros + 1 : 0
    }
    return out
}

private func presetCheckSPS(_ sps: [UInt8], width: Int, height: Int) throws {
    guard sps.count >= 4 else {
        throw presetCheckFailure("VideoToolbox SPS is too short")
    }
    guard sps[0] == 0x27 else {
        throw presetCheckFailure("unexpected SPS NAL header \(presetHex([sps[0]]))")
    }
    var reader = PresetBitReader(presetRBSPUnescape(sps.dropFirst()))
    guard try reader.readBits(8) == 100 else {
        throw presetCheckFailure("VideoToolbox did not emit High profile")
    }
    guard try reader.readBits(8) == 0 else {
        throw presetCheckFailure("unexpected SPS constraint flags")
    }
    let level = UInt8(try reader.readBits(8))
    guard try reader.readUE() == 0 else {
        throw presetCheckFailure("unexpected SPS id")
    }
    guard try reader.readUE() == 1 else {
        throw presetCheckFailure("VideoToolbox did not emit 4:2:0")
    }
    guard try reader.readUE() == 0, try reader.readUE() == 0 else {
        throw presetCheckFailure("VideoToolbox did not emit 8-bit coding")
    }
    guard try reader.readBits(1) == 0, try reader.readBits(1) == 0 else {
        throw presetCheckFailure("VideoToolbox emitted scaling/bypass coding tools")
    }
    guard try reader.readUE() + 4 == 12 else {
        throw presetCheckFailure("VideoToolbox did not emit 12-bit frame_num")
    }
    guard try reader.readUE() == 0 else {
        throw presetCheckFailure("VideoToolbox did not emit POC type 0")
    }
    guard try reader.readUE() + 4 == 13 else {
        throw presetCheckFailure("VideoToolbox did not emit 13-bit POC LSB")
    }
    guard try reader.readUE() == 4 else {
        throw presetCheckFailure("VideoToolbox did not emit four reference frames")
    }
    guard try reader.readBits(1) == 0 else {
        throw presetCheckFailure("unexpected frame_num gap flag")
    }
    let widthInMbs = try reader.readUE() + 1
    let heightInMapUnits = try reader.readUE() + 1
    guard try reader.readBits(1) == 1 else {
        throw presetCheckFailure("VideoToolbox did not emit progressive frames")
    }
    guard try reader.readBits(1) == 1 else {
        throw presetCheckFailure("VideoToolbox omitted direct_8x8_inference")
    }
    var crop = [0, 0, 0, 0]
    if try reader.readBits(1) != 0 {
        for index in 0..<4 { crop[index] = try reader.readUE() }
    }
    let actualWidth = widthInMbs * 16 - (crop[0] + crop[1]) * 2
    let actualHeight = heightInMapUnits * 16 - (crop[2] + crop[3]) * 2
    guard actualWidth == width, actualHeight == height else {
        throw presetCheckFailure("SPS says \(actualWidth)x\(actualHeight), image is \(width)x\(height)")
    }

    guard try reader.readBits(1) == 1 else {
        throw presetCheckFailure("VideoToolbox omitted VUI")
    }
    guard try reader.readBits(1) == 0, try reader.readBits(1) == 0 else {
        throw presetCheckFailure("VideoToolbox emitted aspect/overscan VUI")
    }
    guard try reader.readBits(1) == 1 else {
        throw presetCheckFailure("VideoToolbox omitted video-signal VUI")
    }
    guard try reader.readBits(3) == 5 else {
        throw presetCheckFailure("VideoToolbox did not emit video_format 5")
    }
    guard try reader.readBits(1) == 1 else {
        throw presetCheckFailure("VideoToolbox did not emit full-range video")
    }
    guard try reader.readBits(1) == 1 else {
        throw presetCheckFailure("VideoToolbox omitted colour description")
    }
    guard try reader.readBits(8) == 1, try reader.readBits(8) == 1, try reader.readBits(8) == 6 else {
        throw presetCheckFailure("VideoToolbox colour VUI is not BT.709/BT.709/BT.601")
    }
    guard try reader.readBits(1) == 0 else {
        throw presetCheckFailure("unexpected chroma location VUI")
    }
    guard try reader.readBits(1) == 0 else {
        throw presetCheckFailure("VideoToolbox emitted timing VUI")
    }
    guard try reader.readBits(1) == 0, try reader.readBits(1) == 0 else {
        throw presetCheckFailure("VideoToolbox emitted HRD parameters")
    }
    guard try reader.readBits(1) == 0 else {
        throw presetCheckFailure("VideoToolbox emitted pic_struct VUI")
    }
    // The bitstream-restriction block is optional in the VUI.  Usage 38 (the captured iPhone
    // stream) emits it; usage 42 finishes the VUI after the colour description and emits a 16-byte
    // SPS.  Check its fields only when it is present.
    if try reader.readBits(1) == 1 {
        guard try reader.readBits(1) == 1 else {
            throw presetCheckFailure("unexpected motion-vector restriction")
        }
        guard try reader.readUE() == 2, try reader.readUE() == 1,
              try reader.readUE() == 16, try reader.readUE() == 16,
              try reader.readUE() == 0, try reader.readUE() == 4 else {
            throw presetCheckFailure("VideoToolbox bitstream restriction differs from the real stream")
        }
    }
    guard try reader.readBits(1) == 1 else {
        throw presetCheckFailure("SPS RBSP trailing bits are missing")
    }
    while reader.position < reader.data.count * 8 {
        guard try reader.readBits(1) == 0 else {
            throw presetCheckFailure("unexpected SPS RBSP trailing data")
        }
    }

    // Exact fingerprints for the two streams captured from a real iPhone.  These are comparison
    // targets only; the bytes returned to the caller are the untouched VideoToolbox NALs.
    if width == 1280 && height == 720 {
        guard sps == expectedSPS720 || sps == expectedSPS720NoRestriction else {
            throw presetCheckFailure("VideoToolbox SPS \(presetHex(sps)) is not the real 720p SPS")
        }
    } else if width == 800 && height == 480 {
        guard sps == expectedSPS480 else {
            throw presetCheckFailure("VideoToolbox SPS \(presetHex(sps)) is not the real 480p SPS")
        }
    }
    _ = level
}

private func presetCheckIDR(_ idr: [UInt8]) throws {
    var starts = [(offset: Int, length: Int)]()
    var index = 0
    while index + 3 <= idr.count {
        if index + 4 <= idr.count,
           idr[index] == 0, idr[index + 1] == 0, idr[index + 2] == 0, idr[index + 3] == 1 {
            starts.append((index, 4))
            index += 4
        } else if idr[index] == 0, idr[index + 1] == 0, idr[index + 2] == 1 {
            starts.append((index, 3))
            index += 3
        } else {
            index += 1
        }
    }
    guard starts.count == 1 else {
        throw presetCheckFailure("expected one IDR access unit, got \(starts.count) NALs")
    }
    let headerIndex = starts[0].offset + starts[0].length
    guard headerIndex < idr.count, idr[headerIndex] & 0x1F == 5 else {
        throw presetCheckFailure("VideoToolbox did not emit an IDR slice")
    }
}

/// The encoder settings that can change the captured streams' parameter sets are not adjustable.
func validatePresetSettings(_ s: EncodeSettings) throws {
    guard s.fps > 0, s.fps <= Int(Int32.max) else {
        throw presetCheckFailure("fps must be a positive value representable by the timebase")
    }
    guard s.gop > 0 else {
        throw presetCheckFailure("GOP must be positive")
    }
    guard s.averageBitrateKbps > 0, s.averageBitrateKbps <= Int.max / 1000 else {
        throw presetCheckFailure("AverageBitRate must fit in bits per second")
    }
    guard s.dataRateLimitKbps > 0, s.dataRateLimitKbps <= Int.max / 1000 else {
        throw presetCheckFailure("DataRateLimits peak must fit in bytes per window")
    }
    guard s.dataRateLimitSeconds.isFinite, s.dataRateLimitSeconds > 0 else {
        throw presetCheckFailure("DataRateLimits window must be a positive finite number")
    }
    guard s.profile.lowercased() == "high" else {
        throw presetCheckFailure("profile must be High")
    }
    guard s.level.lowercased() == "auto" else {
        throw presetCheckFailure("level must be Auto")
    }
    guard s.cabac else {
        throw presetCheckFailure("CABAC must be enabled")
    }
    guard s.fullRange else {
        throw presetCheckFailure("full range must be enabled")
    }
    guard s.temporal else {
        throw presetCheckFailure("P frames must be enabled")
    }
    guard !s.reorder else {
        throw presetCheckFailure("B-frame reordering must stay disabled")
    }
}

/// Verify the untouched output of VideoToolbox against the real stream's parameter-set layout.
func validateEncodedPreset(_ raw: RawEncode, expectedWidth: Int, expectedHeight: Int) throws {
    guard raw.pps == expectedPresetPPS else {
        throw presetCheckFailure("VideoToolbox PPS \(presetHex(raw.pps)) is not 28EE3CB0")
    }
    do {
        try presetCheckSPS(raw.sps, width: expectedWidth, height: expectedHeight)
        try presetCheckIDR(raw.idr)
    } catch {
        let diagnostics = raw.diagnostics.isEmpty ? "" : "; setup=\(raw.diagnostics.joined(separator: ","))"
        throw presetCheckFailure(
            "\(presetCheckDetail(error)); encoder SPS=\(presetHex(raw.sps)) PPS=\(presetHex(raw.pps))\(diagnostics)")
    }
}
