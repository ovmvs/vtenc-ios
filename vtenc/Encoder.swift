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
//  preset must come out of VideoToolbox with the real iPhone streams' parameter sets.  The public
//  Usage-38 path is tried first, beginning with the explicit hardware encoder IDs (rtvc/gva/ave.avc);
//  ftvc follows.  It emits the captured 20-byte SPS/PPS (including the optional VUI bitstream-
//  restriction block).  Other public VT candidates are fallbacks.  The VideoProcessing VCP code
//  stays in the tree but this hardware-selection build does not use it.  No byte of the resulting
//  SPS/PPS/IDR is rewritten.  A nonmatching encode is an error.  All settings are fixed in
//  EncodeSettings; the UI has no parameter controls.  P frames, CABAC and full range stay on.

import Foundation
import CoreFoundation
import CoreGraphics
import CoreVideo
import VideoToolbox
import UIKit
import Darwin

//==================================================================================================
//  settings and results
//==================================================================================================

struct EncodeSettings {
    var fps          = 60
    var gop          = 60          // like a mirroring session; 1 = all-intra
    var profile      = "high"      // fixed: the real parameter sets require High
    var level        = "auto"      // fixed: the real parameter sets require auto level
    // The public Usage-38 path is tried first (explicit hardware encoder IDs before ftvc) and has
    // no working quality knob: it ignores AverageBitRate/DataRateLimits (800 and 200 kbps produced
    // the same 21,450 B IDR) and rejects Quality.  The VCP code is not used in this
    // hardware-selection build.
    var quality = 0.75            // kVTCompressionPropertyKey_Quality, 0.0...1.0
    var averageBitrateKbps = 4000  // kVTCompressionPropertyKey_AverageBitRate, in kbps
    var dataRateLimitKbps = 8000   // first DataRateLimits value before bytes/s conversion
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
    var quality = 0.0
    var peakBitrateKbps = 0
    var dataRateLimitSeconds = 0.0
    var candidateName = ""
    var setupDiagnostics = [String]()
    var supportedKnobs = [String]()
    var appliedKnobs = [String]()
    var attemptFailures = [String]()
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
    var candidateName = ""
    var supportedKnobs = [String]()
    var appliedKnobs = [String]()
    var attemptFailures = [String]()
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
    var codecType: CMVideoCodecType = kCMVideoCodecType_H264
}

/// The captured streams use four references and this VUI colour triplet.  These have to be session
/// properties: the low-latency encoder ignores the equivalent pixel-buffer attachments.
private func presetSharedProperties() -> [String: CFTypeRef] {
    return [
        kVTCompressionPropertyKey_ReferenceBufferCount as String: NSNumber(value: 4),
        kVTCompressionPropertyKey_ColorPrimaries as String:
            kCVImageBufferColorPrimaries_ITU_R_709_2 as CFString,
        kVTCompressionPropertyKey_TransferFunction as String:
            kCVImageBufferTransferFunction_ITU_R_709_2 as CFString,
        kVTCompressionPropertyKey_YCbCrMatrix as String:
            kCVImageBufferYCbCrMatrix_ITU_R_601_4 as CFString,
    ]
}

/// Resolve an exported VideoToolbox CFString constant.  The create-spec keys are exported constants,
/// not necessarily the same spelling as their Swift symbol name; hard-coding "Usage" and
/// "RequiredLowLatency" assumes that, and if the real values differ those create-time settings were
/// silently ignored.  The fallback keeps the candidate search running if a symbol is missing.
private func videoToolboxStringConstant(_ name: String) -> String? {
    guard let handle = dlopen("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox",
                              RTLD_NOW | RTLD_LOCAL) else {
        return nil
    }
    guard let symbol = dlsym(handle, name) else { return nil }
    return symbol.assumingMemoryBound(to: CFString.self).pointee as String
}

private let vtSpecUsageKey: String =
    videoToolboxStringConstant("kVTVideoEncoderSpecification_Usage") ?? "Usage"
private let vtSpecRequiredLowLatencyKey: String =
    videoToolboxStringConstant("kVTVideoEncoderSpecification_RequiredLowLatency") ?? "RequiredLowLatency"

/// VideoToolbox encoder configurations tried in order.  The first one whose own output matches the
/// real streams wins.  The private keys are the VCP/low-latency path used by Apple's streaming
/// frameworks; an unsupported key simply makes that candidate fail and the next one is tried.
private func presetEncoderCandidates() -> [PresetEncoderCandidate] {
    let hardware = kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String
    let requireHardware = kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String
    let base: [String: Any] = [hardware: true, requireHardware: true]
    let rtvc = "com.apple.videotoolbox.videoencoder.h264.rtvc"
    let ftvc: CMVideoCodecType = 0x66747663
    let shared = presetSharedProperties()
    var usage1 = shared
    usage1["EncoderUsage"] = NSNumber(value: 1)
    var usage38 = shared
    usage38["EncoderUsage"] = NSNumber(value: 38)
    var usage42 = shared
    usage42["EncoderUsage"] = NSNumber(value: 42)

    let ftvcNative: [String: Any] = [:]
    let ftvcHardware38 = base
    var ftvcLowLatency38 = base
    ftvcLowLatency38["EnableLowLatencyRateControl"] = true
    var ftvcSoftware38 = base
    ftvcSoftware38[hardware] = false
    ftvcSoftware38[requireHardware] = false
    var vcpVT = base
    vcpVT[kVTVideoEncoderSpecification_EncoderID as String] = rtvc
    vcpVT["EnableLowLatencyRateControl"] = true
    vcpVT[vtSpecUsageKey] = 1
    var vcpRequired = base
    vcpRequired[kVTVideoEncoderSpecification_EncoderID as String] = rtvc
    vcpRequired[vtSpecRequiredLowLatencyKey] = true
    vcpRequired[vtSpecUsageKey] = 1
    var vcpOnly = base
    vcpOnly[kVTVideoEncoderSpecification_EncoderID as String] = rtvc
    vcpOnly[vtSpecUsageKey] = 1
    var publicLowLatency = base
    publicLowLatency["EnableLowLatencyRateControl"] = true
    var publicUsage42 = publicLowLatency
    publicUsage42[vtSpecUsageKey] = 42
    var rtvcUsage42 = vcpVT
    rtvcUsage42[vtSpecUsageKey] = 42
    var rtvcNoLatencyUsage42 = vcpOnly
    rtvcNoLatencyUsage42[vtSpecUsageKey] = 42
    var requiredUsage42 = vcpRequired
    requiredUsage42[vtSpecUsageKey] = 42
    var ftvcLowLatency = publicUsage42
    ftvcLowLatency[kVTCompressionPropertyKey_ProfileLevel as String] = profileConstant("high")
    var ftvcStandard = base
    ftvcStandard[vtSpecUsageKey] = 42
    ftvcStandard[kVTCompressionPropertyKey_ProfileLevel as String] = profileConstant("high")
    var ftvcUsage1 = base
    ftvcUsage1[vtSpecUsageKey] = 1
    ftvcUsage1[kVTCompressionPropertyKey_ProfileLevel as String] = profileConstant("high")
    var aveUsage42 = publicUsage42
    aveUsage42[kVTVideoEncoderSpecification_EncoderID as String] =
        "com.apple.videotoolbox.videoencoder.h264.ave.avc"
    var gvaUsage42 = publicUsage42
    gvaUsage42[kVTVideoEncoderSpecification_EncoderID as String] =
        "com.apple.videotoolbox.videoencoder.h264.gva"
    var rtvc38 = base
    rtvc38[kVTVideoEncoderSpecification_EncoderID as String] = rtvc
    var gva38 = base
    gva38[kVTVideoEncoderSpecification_EncoderID as String] =
        "com.apple.videotoolbox.videoencoder.h264.gva"
    var ave38 = base
    ave38[kVTVideoEncoderSpecification_EncoderID as String] =
        "com.apple.videotoolbox.videoencoder.h264.ave.avc"
    var standardUsage42 = base
    standardUsage42[vtSpecUsageKey] = 42
    let standardHardware = base

    return [
        // Usage 38 is tried first, starting with the explicit hardware encoder IDs.  ftvc with
        // RequireHardwareAcceleratedVideoEncoder still reports SW, so test rtvc/gva/ave before it.
        PresetEncoderCandidate(name: "VT rtvc + EncoderUsage 38 + require hardware",
                               specification: rtvc38, properties: usage38),
        PresetEncoderCandidate(name: "VT gva + EncoderUsage 38 + require hardware",
                               specification: gva38, properties: usage38),
        PresetEncoderCandidate(name: "VT ave.avc + EncoderUsage 38 + require hardware",
                               specification: ave38, properties: usage38),
        PresetEncoderCandidate(name: "VT standard hardware + EncoderUsage 38",
                               specification: base, properties: usage38),
        PresetEncoderCandidate(name: "VT ftvc + EncoderUsage 38 + require hardware (CarPlay native)",
                               specification: ftvcHardware38, properties: usage38, codecType: ftvc),
        PresetEncoderCandidate(name: "VT ftvc + EncoderUsage 38 (no hardware requirement)",
                               specification: ftvcNative, properties: usage38, codecType: ftvc),
        PresetEncoderCandidate(name: "VT ftvc + EncoderUsage 38 + low-latency",
                               specification: ftvcLowLatency38, properties: usage38, codecType: ftvc),
        PresetEncoderCandidate(name: "VT ftvc + EncoderUsage 38 + software",
                               specification: ftvcSoftware38, properties: usage38, codecType: ftvc),
        PresetEncoderCandidate(name: "VT ftvc + EncoderUsage 42 + low-latency",
                               specification: ftvcLowLatency, properties: usage42, codecType: ftvc),
        PresetEncoderCandidate(name: "VT ftvc + EncoderUsage 42", specification: ftvcStandard,
                               properties: usage42, codecType: ftvc),
        PresetEncoderCandidate(name: "VT ftvc + EncoderUsage 1", specification: ftvcUsage1,
                               properties: usage1, codecType: ftvc),
        PresetEncoderCandidate(name: "VT public low-latency + EncoderUsage 42",
                               specification: publicUsage42, properties: usage42),
        PresetEncoderCandidate(name: "VT rtvc + EncoderUsage 42", specification: rtvcUsage42,
                               properties: usage42),
        PresetEncoderCandidate(name: "VT public low-latency + EncoderUsage 1",
                               specification: publicLowLatency, properties: usage1),
        PresetEncoderCandidate(name: "VT rtvc + EncoderUsage 1", specification: vcpVT,
                               properties: usage1),
        PresetEncoderCandidate(name: "VT rtvc + RequiredLowLatency + EncoderUsage 1",
                               specification: vcpRequired, properties: usage1),
        PresetEncoderCandidate(name: "VT rtvc + RequiredLowLatency + EncoderUsage 42",
                               specification: requiredUsage42, properties: usage42),
        PresetEncoderCandidate(name: "VT rtvc + Usage 42 (no latency key)",
                               specification: rtvcNoLatencyUsage42, properties: usage42),
        PresetEncoderCandidate(name: "VT rtvc + Usage 1 (no latency key)",
                               specification: vcpOnly, properties: usage1),
        PresetEncoderCandidate(name: "VT ave.avc + EncoderUsage 42 + low-latency",
                               specification: aveUsage42, properties: usage42),
        PresetEncoderCandidate(name: "VT gva + EncoderUsage 42 + low-latency",
                               specification: gvaUsage42, properties: usage42),
        PresetEncoderCandidate(name: "public low-latency", specification: publicLowLatency,
                               properties: shared),
        PresetEncoderCandidate(name: "VT standard hardware + EncoderUsage 42",
                               specification: standardUsage42, properties: usage42),
        PresetEncoderCandidate(name: "standard real-time", specification: standardHardware,
                               properties: shared),
    ]
}

/// The H.264 encoder used by AirPlay/CarPlay registers the private `ftvc` codec type.  It is reached
/// through Apple's VideoProcessing framework, the same current private API WebKit soft-links.  The
/// framework is loaded only when that candidate is tried, so a missing symbol is a normal candidate
/// failure and does not prevent the public VideoToolbox paths below from running.
private func vcpFunction<T>(_ handle: UnsafeMutableRawPointer, _ name: String,
                            _ type: T.Type) throws -> T {
    guard let symbol = dlsym(handle, name) else {
        throw EncoderError.encodeFailed("VideoProcessing is missing \(name)")
    }
    return unsafeBitCast(symbol, to: T.self)
}

private struct VCPPresetAPI {
    typealias Create = @convention(c) (
        CFAllocator?, Int32, Int32, CMVideoCodecType, CFDictionary?, CFDictionary?, CFAllocator?,
        VTCompressionOutputCallback?, UnsafeMutableRawPointer?, UnsafeMutablePointer<Unmanaged<AnyObject>?>
    ) -> OSStatus
    typealias SetProperty = @convention(c) (AnyObject, CFString, CFTypeRef?) -> OSStatus
    typealias Encode = @convention(c) (
        AnyObject, CVImageBuffer, CMTime, CMTime, CFDictionary?, UnsafeMutableRawPointer?,
        UnsafeMutablePointer<VTEncodeInfoFlags>?
    ) -> OSStatus
    typealias Complete = @convention(c) (AnyObject, CMTime) -> OSStatus
    typealias Invalidate = @convention(c) (AnyObject) -> Void

    let create: Create
    let setProperty: SetProperty
    let encode: Encode
    let complete: Complete
    let invalidate: Invalidate

    private static let loaded: Result<VCPPresetAPI, Error> = Result {
        try VCPPresetAPI()
    }

    static func load() throws -> VCPPresetAPI {
        return try loaded.get()
    }

    private init() throws {
        let path = "/System/Library/PrivateFrameworks/VideoProcessing.framework/VideoProcessing"
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            throw EncoderError.encodeFailed("VideoProcessing is unavailable")
        }
        create = try vcpFunction(handle, "VCPCompressionSessionCreate", Create.self)
        setProperty = try vcpFunction(handle, "VCPCompressionSessionSetProperty", SetProperty.self)
        encode = try vcpFunction(handle, "VCPCompressionSessionEncodeFrame", Encode.self)
        complete = try vcpFunction(handle, "VCPCompressionSessionCompleteFrames", Complete.self)
        invalidate = try vcpFunction(handle, "VCPCompressionSessionInvalidate", Invalidate.self)
    }
}

private struct VCPPresetCandidate {
    let name: String
    let codecType: CMVideoCodecType
    let usage: Int?
}

private func vcpPresetCandidates() -> [VCPPresetCandidate] {
    let ftvc: CMVideoCodecType = 0x66747663
    // These VCP candidates are fallbacks only: the public list is tried first and starts with
    // CarPlay's native ftvc Usage-38 candidate.  Usage 42 is the value Apple's ScreenSharing VCP
    // path passes in the create specification.  The
    // create-time "EnableLowLatencyRateControl" key is not accepted by VCPCompressionSessionCreate
    // (-12902).  Usage 38 stays here too as a 20-byte-SPS fallback.
    return [
        VCPPresetCandidate(name: "VideoProcessing ftvc + EncoderUsage 42",
                           codecType: ftvc, usage: 42),
        VCPPresetCandidate(name: "VideoProcessing ftvc + EncoderUsage 38",
                           codecType: ftvc, usage: 38),
        VCPPresetCandidate(name: "VideoProcessing ftvc + EncoderUsage 1",
                           codecType: ftvc, usage: 1),
        VCPPresetCandidate(name: "VideoProcessing avc1 + EncoderUsage 42",
                           codecType: kCMVideoCodecType_H264, usage: 42),
        VCPPresetCandidate(name: "VideoProcessing avc1 + EncoderUsage 1",
                           codecType: kCMVideoCodecType_H264, usage: 1),
        VCPPresetCandidate(name: "VideoProcessing ftvc + default usage",
                           codecType: ftvc, usage: nil),
    ]
}

private final class VCPPresetOutput {
    static let callback: VTCompressionOutputCallback = {
        refcon, _, status, _, sampleBuffer in
        guard let refcon = refcon else { return }
        let output = Unmanaged<VCPPresetOutput>.fromOpaque(refcon).takeUnretainedValue()
        output.receive(status: status, sampleBuffer: sampleBuffer)
    }

    private let lock = NSLock()
    private var raw: RawEncode?
    private var failure: String?
    let ready = DispatchSemaphore(value: 0)

    private func finish(_ raw: RawEncode?, _ failure: String?) {
        lock.lock()
        self.raw = raw
        self.failure = failure
        lock.unlock()
        ready.signal()
    }

    func result() -> (RawEncode?, String?) {
        lock.lock()
        defer { lock.unlock() }
        return (raw, failure)
    }

    func receive(status: OSStatus, sampleBuffer: CMSampleBuffer?) {
        guard status == noErr else {
            finish(nil, "VideoProcessing output status \(status)")
            return
        }
        guard let sb = sampleBuffer, let fmt = CMSampleBufferGetFormatDescription(sb) else {
            finish(nil, "VideoProcessing returned no sample buffer")
            return
        }

        var out = RawEncode()
        out.usedHardware = true
        var nalLen: Int32 = 4
        for index in 0..<2 {
            var ptr: UnsafePointer<UInt8>?
            var size = 0, count = 0
            let st = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: index, parameterSetPointerOut: &ptr,
                parameterSetSizeOut: &size, parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalLen)
            guard st == noErr, let p = ptr, size > 0 else {
                finish(nil, "VideoProcessing returned no parameter sets")
                return
            }
            let bytes = Array(UnsafeBufferPointer(start: p, count: size))
            if index == 0 { out.sps = bytes } else { out.pps = bytes }
        }

        guard let bb = CMSampleBufferGetDataBuffer(sb) else {
            finish(nil, "VideoProcessing returned no data buffer")
            return
        }
        var length = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &length, dataPointerOut: &dataPtr) == noErr,
              let dp = dataPtr else {
            finish(nil, "VideoProcessing returned no data pointer")
            return
        }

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
        finish(out, nil)
    }
}

private func vcpPresetSpecification(usage: Int?) -> [String: Any] {
    let hardware = kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String
    let requireHardware = kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String
    var specification: [String: Any] = [
        hardware: true,
        requireHardware: true,
        kVTCompressionPropertyKey_RealTime as String: true,
        kVTCompressionPropertyKey_ProfileLevel as String: profileConstant("high"),
    ]
    if let usage = usage {
        // The create-time key is the exported VideoToolbox constant, not a guessed spelling.  The
        // session-property spelling below is "EncoderUsage"; both are needed by the streaming path.
        specification[vtSpecUsageKey] = NSNumber(value: usage)
    }
    return specification
}

private func vcpPresetProperties(settings s: EncodeSettings,
                                 usage: Int?) -> [String: CFTypeRef] {
    let entropy: CFString = s.cabac ? kVTH264EntropyMode_CABAC : kVTH264EntropyMode_CAVLC
    var properties = presetSharedProperties()
    properties[kVTCompressionPropertyKey_ProfileLevel as String] =
        (levelConstant(profile: s.profile, level: s.level) ?? profileConstant(s.profile))
    properties[kVTCompressionPropertyKey_AllowFrameReordering as String] =
        NSNumber(value: s.reorder)
    properties[kVTCompressionPropertyKey_AllowTemporalCompression as String] =
        NSNumber(value: s.temporal)
    properties[kVTCompressionPropertyKey_MaxKeyFrameInterval as String] =
        NSNumber(value: s.gop)
    properties[kVTCompressionPropertyKey_RealTime as String] = NSNumber(value: true)
    properties[kVTCompressionPropertyKey_ExpectedFrameRate as String] =
        NSNumber(value: s.fps)
    properties[kVTCompressionPropertyKey_H264EntropyMode as String] = entropy
    properties[kVTCompressionPropertyKey_AverageBitRate as String] =
        NSNumber(value: s.averageBitrateKbps * 1000)
    properties[kVTCompressionPropertyKey_Quality as String] = NSNumber(value: s.quality)
    properties[kVTCompressionPropertyKey_DataRateLimits as String] =
        [NSNumber(value: (s.dataRateLimitKbps * 1000) / 8),
         NSNumber(value: s.dataRateLimitSeconds)] as CFArray
    if let usage = usage {
        properties["EncoderUsage"] = NSNumber(value: usage)
    }
    return properties
}

private func encodeVCPAttempt(pixelBuffer: CVPixelBuffer, width: Int, height: Int,
                              settings s: EncodeSettings, candidate: VCPPresetCandidate,
                              api: VCPPresetAPI) throws -> RawEncode {
    let output = VCPPresetOutput()
    let refcon = Unmanaged.passRetained(output)
    let attributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        kCVImageBufferColorPrimariesKey as String: kCVImageBufferColorPrimaries_ITU_R_709_2,
        kCVImageBufferTransferFunctionKey as String: kCVImageBufferTransferFunction_ITU_R_709_2,
        kCVImageBufferYCbCrMatrixKey as String: kCVImageBufferYCbCrMatrix_ITU_R_601_4,
    ]
    var created: Unmanaged<AnyObject>?
    let createStatus = api.create(
        kCFAllocatorDefault, Int32(width), Int32(height), candidate.codecType,
        vcpPresetSpecification(usage: candidate.usage) as CFDictionary,
        attributes as CFDictionary, nil, VCPPresetOutput.callback, refcon.toOpaque(), &created)
    guard createStatus == noErr else {
        refcon.release()
        throw EncoderError.encodeFailed("VideoProcessing session create failed (\(createStatus))")
    }
    guard let session = created?.takeRetainedValue() else {
        refcon.release()
        throw EncoderError.encodeFailed("VideoProcessing returned no compression session")
    }
    defer {
        api.invalidate(session)
        refcon.release()
    }

    var diagnostics = [String]()
    var applied = [String]()
    var properties = vcpPresetProperties(settings: s, usage: candidate.usage)
    // Let VideoProcessing choose its streaming encoder mode before applying rate/shape properties.
    if let usage = properties.removeValue(forKey: "EncoderUsage") {
        let status = api.setProperty(session, "EncoderUsage" as CFString, usage)
        if status != noErr { diagnostics.append("EncoderUsage=\(status)") }
    }
    for (key, value) in properties {
        let status = api.setProperty(session, key as CFString, value)
        if status != noErr {
            diagnostics.append("\(key)=\(status)")
        } else if isQualityKnob(key) {
            applied.append(key)
        }
    }

    let pts = CMTime(value: 0, timescale: CMTimeScale(s.fps))
    let frameDuration = CMTime(value: 1, timescale: CMTimeScale(s.fps))
    let frameProperties: [String: Any] = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true]
    let encodeStatus = api.encode(session, pixelBuffer, pts, frameDuration,
                                  frameProperties as CFDictionary, nil, nil)
    guard encodeStatus == noErr else {
        throw EncoderError.encodeFailed(
            "VideoProcessing encode failed (\(encodeStatus)); setup=\(diagnostics.joined(separator: ","))")
    }
    let completeStatus = api.complete(session, .invalid)
    if completeStatus != noErr { diagnostics.append("CompleteFrames=\(completeStatus)") }
    _ = output.ready.wait(timeout: .now() + 15)
    let (encoded, failure) = output.result()
    guard let encodedOutput = encoded else {
        let reason = failure ?? "VideoProcessing produced no output"
        throw EncoderError.encodeFailed(
            "\(reason); setup=\(diagnostics.joined(separator: ","))")
    }
    var raw = encodedOutput
    raw.diagnostics = diagnostics
    raw.appliedKnobs = applied
    return raw
}

private func isQualityKnob(_ name: String) -> Bool {
    let needles = ["quality", "qp", "bitrate", "datarate", "preset"]
    return needles.contains(where: { name.localizedCaseInsensitiveContains($0) })
}

/// Which rate/quality controls does this encoder session actually expose?  The public ftvc
/// session accepts AverageBitRate without applying it, so the returned property dictionary is the
/// authority for deciding which knob can work before we add another guess.
private func supportedEncoderKnobs(_ session: VTCompressionSession) -> [String] {
    var names = Set<String>()
    let needles = ["quality", "qp", "bitrate", "datarate", "preset"]

    var rawProperties: CFDictionary?
    if VTSessionCopySupportedPropertyDictionary(
        session, supportedPropertyDictionaryOut: &rawProperties) == noErr,
       let rawProperties = rawProperties {
        let properties = rawProperties as NSDictionary
        for key in properties.allKeys {
            guard let name = key as? String else { continue }
            if needles.contains(where: { name.localizedCaseInsensitiveContains($0) }) {
                names.insert(name)
            }
        }
    }

    var rawPresets: CFTypeRef?
    if VTSessionCopyProperty(session,
                             key: kVTCompressionPropertyKey_SupportedPresetDictionaries,
                             allocator: kCFAllocatorDefault,
                             valueOut: &rawPresets) == noErr,
       let rawPresets = rawPresets,
       let presets = rawPresets as? NSDictionary {
        for key in presets.allKeys {
            if let name = key as? String { names.insert("preset:" + name) }
        }
    }
    return names.sorted()
}

/// Read the hardware-acceleration property the way the framework publishes it (CFBoolean), instead
/// of assuming a bridge to Swift Bool.  Also called after the first frame: some encoders only
/// publish the final choice once encoding has actually started.
private func hardwareAccelerated(_ session: VTCompressionSession) -> Bool? {
    var value: CFTypeRef?
    guard VTSessionCopyProperty(session,
                                key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                allocator: kCFAllocatorDefault,
                                valueOut: &value) == noErr,
          let value = value else {
        return nil
    }
    if CFGetTypeID(value) == CFBooleanGetTypeID() {
        return CFBooleanGetValue(value as! CFBoolean)
    }
    if let number = value as? NSNumber {
        return number.boolValue
    }
    return nil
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
                                            codecType: candidate.codecType,
                                            encoderSpecification: candidate.specification as CFDictionary,
                                            imageBufferAttributes: sourceAttributes as CFDictionary,
                                            compressedDataAllocator: nil,
                                            outputCallback: nil,
                                            refcon: nil,
                                            compressionSessionOut: &session)
    guard status == noErr, let vt = session else { throw EncoderError.noSession }
    defer { VTCompressionSessionInvalidate(vt) }

    let supportedKnobs = supportedEncoderKnobs(vt)
    var appliedKnobs = [String]()
    var propertyDiagnostics = [String]()
    // CarPlay sets EncoderUsage immediately after creating its ftvc session, before the shape and
    // rate properties.  Keep that order: the legacy path is selected by this property.
    if let usage = candidate.properties["EncoderUsage"] {
        let usageStatus = VTSessionSetProperty(vt, key: "EncoderUsage" as CFString, value: usage)
        if usageStatus != noErr { propertyDiagnostics.append("EncoderUsage=\(usageStatus)") }
    }
    let entropy: CFString = s.cabac ? kVTH264EntropyMode_CABAC : kVTH264EntropyMode_CAVLC
    var props: [String: CFTypeRef] = [
        kVTCompressionPropertyKey_ProfileLevel as String:
            (levelConstant(profile: s.profile, level: s.level) ?? profileConstant(s.profile)),
        kVTCompressionPropertyKey_AllowFrameReordering as String: NSNumber(value: s.reorder),
        kVTCompressionPropertyKey_AllowTemporalCompression as String: NSNumber(value: s.temporal),
        kVTCompressionPropertyKey_MaxKeyFrameInterval as String: NSNumber(value: s.gop),
        kVTCompressionPropertyKey_RealTime as String: NSNumber(value: true),
        kVTCompressionPropertyKey_ExpectedFrameRate as String: NSNumber(value: s.fps),
        kVTCompressionPropertyKey_H264EntropyMode as String: entropy,
        kVTCompressionPropertyKey_AverageBitRate as String:
            NSNumber(value: s.averageBitrateKbps * 1000),
        kVTCompressionPropertyKey_Quality as String: NSNumber(value: s.quality),
    ]
    props[kVTCompressionPropertyKey_DataRateLimits as String] =
        [ NSNumber(value: (s.dataRateLimitKbps * 1000) / 8),
          NSNumber(value: s.dataRateLimitSeconds) ] as CFArray
    // Set each property separately and keep the failures: the legacy ftvc path supports a subset,
    // and a dictionary call can hide that AverageBitRate/DataRateLimits never took effect.
    for (key, value) in props {
        let propertyStatus = VTSessionSetProperty(vt, key: key as CFString, value: value)
        if propertyStatus != noErr {
            propertyDiagnostics.append("\(key)=\(propertyStatus)")
        } else if isQualityKnob(key) {
            appliedKnobs.append(key)
        }
    }
    for (key, value) in candidate.properties {
        if key == "EncoderUsage" { continue }
        let propertyStatus = VTSessionSetProperty(vt, key: key as CFString, value: value)
        if propertyStatus != noErr {
            propertyDiagnostics.append("\(key)=\(propertyStatus)")
        } else if isQualityKnob(key) {
            appliedKnobs.append(key)
        }
    }
    guard VTCompressionSessionPrepareToEncodeFrames(vt) == noErr else { throw EncoderError.noSession }

    let hwBefore = hardwareAccelerated(vt)

    let sem = DispatchSemaphore(value: 0)
    var raw: RawEncode?
    var failure: String?
    let pts = CMTime(value: 0, timescale: CMTimeScale(s.fps))
    let frameDuration = CMTime(value: 1, timescale: CMTimeScale(s.fps))
    let frameProps: [String: Any] = [ kVTEncodeFrameOptionKey_ForceKeyFrame as String: true ]

    VTCompressionSessionEncodeFrame(vt, imageBuffer: pixelBuffer,
                                    presentationTimeStamp: pts, duration: frameDuration,
                                    frameProperties: frameProps as CFDictionary,
                                    infoFlagsOut: nil) { _, _, sampleBuffer in
        defer { sem.signal() }
        guard let sb = sampleBuffer, let fmt = CMSampleBufferGetFormatDescription(sb) else {
            failure = "no sample buffer"; return
        }
        var out = RawEncode()
        out.usedHardware = hwBefore ?? false
        out.diagnostics = propertyDiagnostics
        out.supportedKnobs = supportedKnobs
        out.appliedKnobs = appliedKnobs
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
    guard var r = raw else { throw EncoderError.encodeFailed("no output") }
    r.usedHardware = hardwareAccelerated(vt) ?? (hwBefore ?? false)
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
    // Hardware-selection experiment (2026-12-30): public VideoToolbox candidates are tried in order
    // and only accepted when both the SPS/PPS/IDR pass and VideoToolbox reports hardware encoding.
    // VCP is not reached in this build: its hardware flag is set by this app rather than read back
    // from a session, so it cannot answer whether the CarPlay-native stream ran on hardware.
    for candidate in presetEncoderCandidates() {
        do {
            var raw: RawEncode = try encodeAttempt(pixelBuffer: pixelBuffer, width: width, height: height,
                                                   settings: s, candidate: candidate)
            try validateEncodedPreset(raw, expectedWidth: width, expectedHeight: height)
            guard raw.usedHardware else {
                throw EncoderError.encodeFailed("real-stream SPS/PPS/IDR but VideoToolbox reports software encoding")
            }
            raw.attemptFailures = failures
            raw.candidateName = candidate.name
            return raw
        } catch {
            failures.append("\(candidate.name): \(encoderFailureDetail(error))")
        }
    }
    throw EncoderError.encodeFailed(
        "no VideoToolbox hardware encoder configuration produced the real-stream SPS/PPS:\n"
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
    res.quality = settings.quality
    res.peakBitrateKbps = settings.dataRateLimitKbps
    res.dataRateLimitSeconds = settings.dataRateLimitSeconds
    res.candidateName = out.candidateName
    res.setupDiagnostics = out.diagnostics
    res.supportedKnobs = out.supportedKnobs
    res.appliedKnobs = out.appliedKnobs
    res.attemptFailures = out.attemptFailures
    res.fileName = url.lastPathComponent
    res.fileURL = url
    return res
}
