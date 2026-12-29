//  Encoder.swift — the video-toolbox half of the on-iPhone preset encoder.
//
//  Runs on the device, not on a Mac: the product's preset bitstream must be produced by Apple's
//  encoder on an iPhone, and AirPlay mirroring gives us no bitrate control (the receiver can only
//  publish displaySize / maxFPS).  So the picture is encoded here with VideoToolbox - High profile,
//  4:2:0 full range, CABAC, one forced IDR, GOP 60 - which is the shape the real streams in
//  pp/doc/carplay/stream/*.h264 carry (parsed: profile 100, level 3.1/3.2, full range, CABAC, refs 4,
//  no VUI timing).
//
//  Output: one Annex-B file at the imported PNG's pixel dimensions (start codes + SPS + PPS + IDR),
//  which the asset pipeline on the PC turns into a C header:
//
//      python _verify_h264_preset.py 1280x720.h264
//      python _gen_screen_h264.py 1280x720 1280x720.h264 0
//
//  Profile (High), level (Auto), entropy mode (CABAC) and range (full range) are fixed because the
//  preset must come out of VideoToolbox with the real iPhone streams' parameter sets.  The encoder
//  requests Apple's low-latency H.264 path and supplies the real streams' colour tags; no byte of
//  the resulting SPS/PPS/IDR is rewritten.  A nonmatching encode is an error.  AverageBitRate,
//  the DataRateLimits window, fps and GOP are supplied by the user; P frames, CABAC and full range
//  are fixed on.

import Foundation
import CoreGraphics
import CoreVideo
import VideoToolbox
import UIKit

//==================================================================================================
//  settings and results
//==================================================================================================

struct EncodeSettings {
    var fps          = 60
    var gop          = 60          // like a mirroring session; 1 = all-intra
    var profile      = "high"      // fixed: the real parameter sets require High
    var level        = "auto"      // fixed: the real parameter sets require auto level
    var averageBitrateKbps = 800   // kVTCompressionPropertyKey_AverageBitRate, in kbps
    var dataRateLimitKbps = 800    // first DataRateLimits value before bytes/s conversion
    var dataRateLimitSeconds = 1.0 // second DataRateLimits value
    var temporal     = true        // P frames allowed (GOP > 1)
    var reorder      = false       // B frames: never for mirroring
    var cabac        = true
    var fullRange    = true        // the real streams are full range
}

struct EncodeResult {
    var width = 0
    var height = 0
    var bytes = 0
    var spsBytes = 0
    var ppsBytes = 0
    var idrBytes = 0
    var profileIdc: UInt8 = 0
    var levelIdc: UInt8 = 0
    var usedHardware = false
    var averageBitrateKbps = 0
    var fileName = ""
    var fileURL: URL?
}

enum EncoderError: LocalizedError {
    case badImage, noSession, pixelBuffer, encodeFailed(String), writeFailed
    var errorDescription: String? {
        switch self {
        case .badImage:            return "the image could not be decoded"
        case .noSession:           return "VideoToolbox refused a compression session"
        case .pixelBuffer:         return "pixel buffer conversion failed"
        case .encodeFailed(let m): return "encode failed: \(m)"
        case .writeFailed:         return "could not write the output file"
        }
    }
}

//==================================================================================================
//  image -> 4:2:0 pixel buffer
//==================================================================================================

/// Draw the image into a BGRA buffer at exactly w x h, then convert to 4:2:0 with Apple's
/// VTPixelTransferSession.
func makePixelBuffer(_ image: CGImage, width: Int, height: Int, fullRange: Bool) throws -> CVPixelBuffer {
    let attrs: [String: Any] = [ kCVPixelBufferIOSurfacePropertiesKey as String: [:] ]
    var bgra: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                              attrs as CFDictionary, &bgra) == kCVReturnSuccess,
          let src = bgra else { throw EncoderError.pixelBuffer }

    CVPixelBufferLockBaseAddress(src, [])
    guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(src),
                              width: width, height: height,
                              bitsPerComponent: 8,
                              bytesPerRow: CVPixelBufferGetBytesPerRow(src),
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                        | CGBitmapInfo.byteOrder32Little.rawValue) else {
        CVPixelBufferUnlockBaseAddress(src, [])
        throw EncoderError.pixelBuffer
    }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    CVPixelBufferUnlockBaseAddress(src, [])

    let fmt = fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                        : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    var yuv: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, fmt, attrs as CFDictionary, &yuv) == kCVReturnSuccess,
    let dst = yuv else { throw EncoderError.pixelBuffer }

    var transfer: VTPixelTransferSession?
    guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr,
          let ts = transfer else { throw EncoderError.pixelBuffer }
    guard VTPixelTransferSessionTransferImage(ts, from: src, to: dst) == noErr else {
        throw EncoderError.pixelBuffer
    }
    // These are the real streams' VUI values: BT.709 primaries/transfer, BT.601 matrix, full range.
    // VideoToolbox derives video_signal_type/colour_description in its SPS from these attachments.
    CVBufferSetAttachment(dst, kCVImageBufferColorPrimariesKey,
                          kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(dst, kCVImageBufferTransferFunctionKey,
                          kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(dst, kCVImageBufferYCbCrMatrixKey,
                          kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
    return dst
}

//==================================================================================================
//  profile / level constants
//==================================================================================================

func profileConstant(_ name: String) -> CFString {
    switch name.lowercased() {
    case "baseline": return kVTProfileLevel_H264_Baseline_AutoLevel
    case "main":     return kVTProfileLevel_H264_Main_AutoLevel
    default:         return kVTProfileLevel_H264_High_AutoLevel
    }
}

func levelConstant(profile: String, level: String) -> CFString? {
    if level.lowercased() == "auto" { return nil }
    let p = profile.lowercased()
    switch level {
    case "3.0": return p == "baseline" ? kVTProfileLevel_H264_Baseline_3_0 : p == "main" ? kVTProfileLevel_H264_Main_3_0 : kVTProfileLevel_H264_High_3_0
    case "3.1": return p == "baseline" ? kVTProfileLevel_H264_Baseline_3_1 : p == "main" ? kVTProfileLevel_H264_Main_3_1 : kVTProfileLevel_H264_High_3_1
    case "3.2": return p == "baseline" ? kVTProfileLevel_H264_Baseline_3_2 : p == "main" ? kVTProfileLevel_H264_Main_3_2 : kVTProfileLevel_H264_High_3_2
    case "4.0": return p == "baseline" ? kVTProfileLevel_H264_Baseline_4_0 : p == "main" ? kVTProfileLevel_H264_Main_4_0 : kVTProfileLevel_H264_High_4_0
    case "4.1": return p == "baseline" ? kVTProfileLevel_H264_Baseline_4_1 : p == "main" ? kVTProfileLevel_H264_Main_4_1 : kVTProfileLevel_H264_High_4_1
    case "4.2": return p == "baseline" ? kVTProfileLevel_H264_Baseline_4_2 : p == "main" ? kVTProfileLevel_H264_Main_4_2 : kVTProfileLevel_H264_High_4_2
    case "5.0": return p == "baseline" ? kVTProfileLevel_H264_Baseline_5_0 : p == "main" ? kVTProfileLevel_H264_Main_5_0 : kVTProfileLevel_H264_High_5_0
    case "5.1": return p == "baseline" ? kVTProfileLevel_H264_Baseline_5_1 : p == "main" ? kVTProfileLevel_H264_Main_5_1 : kVTProfileLevel_H264_High_5_1
    case "5.2": return p == "baseline" ? kVTProfileLevel_H264_Baseline_5_2 : p == "main" ? kVTProfileLevel_H264_Main_5_2 : kVTProfileLevel_H264_High_5_2
    default:    return nil
    }
}

//==================================================================================================
//  one encode
//==================================================================================================

struct RawEncode {
    var sps = [UInt8]()
    var pps = [UInt8]()
    // Sample-buffer slice NALs in Annex-B form, each with its own start code. VideoToolbox can put a
    // user-data SEI before the IDR; the preset format is SPS + PPS + IDR, so non-VCL NALs are dropped.
    var idr = [UInt8]()
    var usedHardware = false
    var diagnostics = [String]()
    var total: Int {
        let parameterSetBytes = (sps.isEmpty ? 0 : 4 + sps.count) + (pps.isEmpty ? 0 : 4 + pps.count)
        return parameterSetBytes + idr.count
    }
    var profileIdc: UInt8 { sps.count > 1 ? sps[1] : 0 }
    var levelIdc: UInt8 { sps.count > 3 ? sps[3] : 0 }
}

private struct PresetEncoderCandidate {
    let name: String
    let specification: [String: Any]
    let properties: [String: CFTypeRef]
}

/// VideoToolbox encoder configurations tried in order.  The first one whose own output matches the
/// real streams wins.  The private keys are the VCP/low-latency path used by Apple's streaming
/// frameworks; an unsupported key simply makes that candidate fail and the next one is tried.
private func presetEncoderCandidates() -> [PresetEncoderCandidate] {
    let hardware = kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String
    let requireHardware = kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String
    let base: [String: Any] = [hardware: true, requireHardware: true]
    let rtvc = "com.apple.videotoolbox.videoencoder.h264.rtvc"

    // The real stream has four references and this VUI colour triplet.  These are set as session
    // properties (not just as pixel-buffer attachments, which the low-latency encoder ignores).
    let shared: [String: CFTypeRef] = [
        kVTCompressionPropertyKey_ReferenceBufferCount as String: NSNumber(value: 4),
        kVTCompressionPropertyKey_ColorPrimaries as String:
            kCVImageBufferColorPrimaries_ITU_R_709_2 as CFString,
        kVTCompressionPropertyKey_TransferFunction as String:
            kCVImageBufferTransferFunction_ITU_R_709_2 as CFString,
        kVTCompressionPropertyKey_YCbCrMatrix as String:
            kCVImageBufferYCbCrMatrix_ITU_R_601_4 as CFString,
    ]

    var vcpVT = base
    vcpVT[kVTVideoEncoderSpecification_EncoderID as String] = rtvc
    vcpVT["EnableLowLatencyRateControl"] = true
    vcpVT["Usage"] = 1
    var vcpProperties = shared
    vcpProperties["Usage"] = NSNumber(value: 1)
    var vcpRequired = base
    vcpRequired[kVTVideoEncoderSpecification_EncoderID as String] = rtvc
    vcpRequired["RequiredLowLatency"] = true
    vcpRequired["Usage"] = 1
    var vcpOnly = base
    vcpOnly[kVTVideoEncoderSpecification_EncoderID as String] = rtvc
    vcpOnly["Usage"] = 1
    var publicLowLatency = base
    publicLowLatency["EnableLowLatencyRateControl"] = true
    let standardHardware = base
    var delayed = publicLowLatency
    delayed["Usage"] = 1
    var delayedProperties = shared
    delayedProperties["Usage"] = NSNumber(value: 1)
    delayedProperties[kVTCompressionPropertyKey_MaxFrameDelayCount as String] =
        NSNumber(value: 4)

    return [
        PresetEncoderCandidate(name: "VCP rtvc + Usage (no latency key)", specification: vcpOnly,
                               properties: vcpProperties),
        PresetEncoderCandidate(name: "VCP rtvc + Usage", specification: vcpVT,
                               properties: vcpProperties),
        PresetEncoderCandidate(name: "RequiredLowLatency rtvc + Usage", specification: vcpRequired,
                               properties: vcpProperties),
        PresetEncoderCandidate(name: "public low-latency + Usage", specification: publicLowLatency,
                               properties: vcpProperties),
        PresetEncoderCandidate(name: "public low-latency", specification: publicLowLatency,
                               properties: shared),
        PresetEncoderCandidate(name: "public low-latency + frame delay 4", specification: delayed,
                               properties: delayedProperties),
        PresetEncoderCandidate(name: "standard real-time", specification: standardHardware,
                               properties: shared),
    ]
}

private func encodeAttempt(pixelBuffer: CVPixelBuffer, width: Int, height: Int,
                           settings s: EncodeSettings,
                           candidate: PresetEncoderCandidate) throws -> RawEncode {
    var session: VTCompressionSession?
    let sourceAttributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        kCVImageBufferColorPrimariesKey as String: kCVImageBufferColorPrimaries_ITU_R_709_2,
        kCVImageBufferTransferFunctionKey as String: kCVImageBufferTransferFunction_ITU_R_709_2,
        kCVImageBufferYCbCrMatrixKey as String: kCVImageBufferYCbCrMatrix_ITU_R_601_4,
    ]
    let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault,
                                            width: Int32(width), height: Int32(height),
                                            codecType: kCMVideoCodecType_H264,
                                            encoderSpecification: candidate.specification as CFDictionary,
                                            imageBufferAttributes: sourceAttributes as CFDictionary,
                                            compressedDataAllocator: nil,
                                            outputCallback: nil,
                                            refcon: nil,
                                            compressionSessionOut: &session)
    guard status == noErr, let vt = session else { throw EncoderError.noSession }
    defer { VTCompressionSessionInvalidate(vt) }

    var props: [String: Any] = [
        kVTCompressionPropertyKey_ProfileLevel as String:
            (levelConstant(profile: s.profile, level: s.level) ?? profileConstant(s.profile)),
        kVTCompressionPropertyKey_AllowFrameReordering as String: s.reorder,
        kVTCompressionPropertyKey_AllowTemporalCompression as String: s.temporal,
        kVTCompressionPropertyKey_MaxKeyFrameInterval as String: s.gop,
        kVTCompressionPropertyKey_RealTime as String: true,
        kVTCompressionPropertyKey_ExpectedFrameRate as String: s.fps,
        kVTCompressionPropertyKey_H264EntropyMode as String:
            s.cabac ? kVTH264EntropyMode_CABAC : kVTH264EntropyMode_CAVLC,
        kVTCompressionPropertyKey_AverageBitRate as String: s.averageBitrateKbps * 1000,
    ]
    props[kVTCompressionPropertyKey_DataRateLimits as String] =
        [ NSNumber(value: (s.dataRateLimitKbps * 1000) / 8),
          NSNumber(value: s.dataRateLimitSeconds) ] as CFArray
    VTSessionSetProperties(vt, propertyDictionary: props as CFDictionary)
    var propertyDiagnostics = [String]()
    for (key, value) in candidate.properties {
        let propertyStatus = VTSessionSetProperty(vt, key: key as CFString, value: value)
        if propertyStatus != noErr {
            propertyDiagnostics.append("\(key)=\(propertyStatus)")
        }
    }
    guard VTCompressionSessionPrepareToEncodeFrames(vt) == noErr else { throw EncoderError.noSession }

    var hwRef: CFTypeRef?
    var usedHW = false
    if VTSessionCopyProperty(vt, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                             allocator: kCFAllocatorDefault, valueOut: &hwRef) == noErr,
       let flag = hwRef as? Bool, flag { usedHW = true }

    let sem = DispatchSemaphore(value: 0)
    var raw: RawEncode?
    var failure: String?
    let pts = CMTime(value: 0, timescale: CMTimeScale(s.fps))
    let frameProps: [String: Any] = [ kVTEncodeFrameOptionKey_ForceKeyFrame as String: true ]

    VTCompressionSessionEncodeFrame(vt, imageBuffer: pixelBuffer,
                                    presentationTimeStamp: pts, duration: .invalid,
                                    frameProperties: frameProps as CFDictionary,
                                    infoFlagsOut: nil) { _, _, sampleBuffer in
        defer { sem.signal() }
        guard let sb = sampleBuffer, let fmt = CMSampleBufferGetFormatDescription(sb) else {
            failure = "no sample buffer"; return
        }
        var out = RawEncode()
        out.usedHardware = usedHW
        out.diagnostics = propertyDiagnostics
        for index in 0..<2 {
            var ptr: UnsafePointer<UInt8>?
            var size = 0, count = 0
            var nalLen: Int32 = 0
            let st = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: index, parameterSetPointerOut: &ptr,
                parameterSetSizeOut: &size, parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalLen)
            guard st == noErr, let p = ptr, size > 0 else { failure = "no parameter sets"; return }
            let bytes = Array(UnsafeBufferPointer(start: p, count: size))
            if index == 0 { out.sps = bytes } else { out.pps = bytes }
        }
        var nalLen: Int32 = 4
        var dPtr: UnsafePointer<UInt8>?; var dSize = 0; var dCount = 0
        _ = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fmt, parameterSetIndex: 0, parameterSetPointerOut: &dPtr,
            parameterSetSizeOut: &dSize, parameterSetCountOut: &dCount,
            nalUnitHeaderLengthOut: &nalLen)

        guard let bb = CMSampleBufferGetDataBuffer(sb) else { failure = "no data buffer"; return }
        var length = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &length, dataPointerOut: &dataPtr) == noErr,
              let dp = dataPtr else { failure = "no data pointer"; return }
        var offset = 0
        var idr = [UInt8]()
        while offset + Int(nalLen) <= length {
            var nalSize = 0
            for k in 0..<Int(nalLen) {
                nalSize = (nalSize << 8) | Int(UInt8(bitPattern: dp[offset + k]))
            }
            offset += Int(nalLen)
            guard nalSize > 0, offset + nalSize <= length else { break }
            let nalType = UInt8(bitPattern: dp[offset]) & 0x1f
            if nalType == 1 || nalType == 5 {
                idr += [0, 0, 0, 1]
                for k in 0..<nalSize { idr.append(UInt8(bitPattern: dp[offset + k])) }
            }
            offset += nalSize
        }
        out.idr = idr
        raw = out
    }

    VTCompressionSessionCompleteFrames(vt, untilPresentationTimeStamp: pts)
    _ = sem.wait(timeout: .now() + 15)
    if let f = failure { throw EncoderError.encodeFailed(f) }
    guard let r = raw else { throw EncoderError.encodeFailed("no output") }
    return r
}

private func encoderFailureDetail(_ error: Error) -> String {
    guard case let EncoderError.encodeFailed(message) = error else {
        return error.localizedDescription
    }
    let prefix = "preset check: "
    return message.hasPrefix(prefix) ? String(message.dropFirst(prefix.count)) : message
}

func encodeOnce(pixelBuffer: CVPixelBuffer, width: Int, height: Int,
                settings s: EncodeSettings) throws -> RawEncode {
    try validatePresetSettings(s)
    var failures = [String]()
    for candidate in presetEncoderCandidates() {
        do {
            let raw: RawEncode = try encodeAttempt(pixelBuffer: pixelBuffer, width: width, height: height,
                                                   settings: s, candidate: candidate)
            try validateEncodedPreset(raw, expectedWidth: width, expectedHeight: height)
            return raw
        } catch {
            failures.append("\(candidate.name): \(encoderFailureDetail(error))")
        }
    }
    throw EncoderError.encodeFailed(
        "no VideoToolbox encoder configuration produced the real-stream SPS/PPS:\n"
        + failures.joined(separator: "\n"))
}

//==================================================================================================
//  annex-B output
//==================================================================================================

func annexB(_ r: RawEncode) -> Data {
    var out = [UInt8]()
    for nal in [r.sps, r.pps] where !nal.isEmpty {
        out += [0, 0, 0, 1]
        out += nal
    }
    out += r.idr
    return Data(out)
}

//==================================================================================================
//  the current picture
//==================================================================================================

func encodeOne(image: CGImage, settings: EncodeSettings, into directory: URL) throws -> EncodeResult {
    // The output resolution is the imported PNG's actual pixel size.  There is no caller-supplied
    // target size, so the image is never resampled to a panel dimension from another list.
    let width = image.width
    let height = image.height
    let px = try makePixelBuffer(image, width: width, height: height, fullRange: settings.fullRange)

    let out = try encodeOnce(pixelBuffer: px, width: width, height: height, settings: settings)

    let url = directory.appendingPathComponent("\(width)x\(height).h264")
    guard FileManager.default.createFile(atPath: url.path, contents: annexB(out)) else {
        throw EncoderError.writeFailed
    }

    var res = EncodeResult()
    res.width = width; res.height = height
    res.bytes = out.total
    res.spsBytes = out.sps.count; res.ppsBytes = out.pps.count; res.idrBytes = out.idr.count
    res.profileIdc = out.profileIdc; res.levelIdc = out.levelIdc
    res.usedHardware = out.usedHardware
    res.averageBitrateKbps = settings.averageBitrateKbps
    res.fileName = url.lastPathComponent
    res.fileURL = url
    return res
}
