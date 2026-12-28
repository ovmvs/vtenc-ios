//  Encoder.swift — the video-toolbox half of the on-iPhone preset encoder.
//
//  Runs on the device, not on a Mac: the product's preset bitstream must be produced by Apple's
//  encoder on an iPhone, and AirPlay mirroring gives us no bitrate control (the receiver can only
//  publish displaySize / maxFPS).  So the picture is encoded here with VideoToolbox - High profile,
//  4:2:0 full range, CABAC, one forced IDR, GOP 60 - which is the shape the real streams in
//  pp/doc/carplay/stream/*.h264 carry (parsed: profile 100, level 3.1/3.2, full range, CABAC, refs 4,
//  no VUI timing).
//
//  Output: one Annex-B file per resolution (start codes + SPS + PPS + IDR), which the asset pipeline
//  on the PC turns into a C header:
//
//      python _gen_screen_h264.py 1280x720 1280x720.h264
//
//  Everything is adjustable from the UI: byte budget, bitrate, fps, GOP, profile, level, entropy
//  mode, range and whether P frames may exist at all.

import Foundation
import CoreGraphics
import CoreImage
import CoreVideo
import VideoToolbox
import UIKit

//==================================================================================================
//  settings and results
//==================================================================================================

struct EncodeSettings {
    var maxBytes     = 1024        // the per-picture budget the search aims at
    var fps          = 60
    var gop          = 60          // like a mirroring session; 1 = all-intra
    var profile      = "high"      // high | main | baseline
    var level        = "auto"      // auto | 3.0 … 5.2
    var bitrateKbps  = 0           // 0 = derive from maxBytes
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
    var bitrateKbps = 0
    var fileName = ""
    var fileURL: URL?
    var withinBudget: Bool { bytes <= budget }
    var budget = 1024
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
/// VTPixelTransferSession on iOS 16+; older systems use Core Image because that session API was not
/// public until iOS 16.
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

    if #available(iOS 16.0, *) {
        var transfer: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr,
              let ts = transfer else { throw EncoderError.pixelBuffer }
        guard VTPixelTransferSessionTransferImage(ts, from: src, to: dst) == noErr else {
            throw EncoderError.pixelBuffer
        }
    } else {
        // The deployment target is iOS 13, below VTPixelTransferSession's iOS 16 introduction.
        // CIContext has rendered into 4:2:0 CVPixelBuffers since iOS 5 and keeps old devices usable.
        let ci = CIImage(cvPixelBuffer: src)
        CIContext(options: nil).render(ci, to: dst)
    }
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
    var idr = [UInt8]()
    var usedHardware = false
    var total: Int { sps.count + pps.count + idr.count }
    var profileIdc: UInt8 { sps.count > 1 ? sps[1] : 0 }
    var levelIdc: UInt8 { sps.count > 3 ? sps[3] : 0 }
}

func encodeOnce(pixelBuffer: CVPixelBuffer, width: Int, height: Int,
                bitrateKbps: Int, settings s: EncodeSettings) throws -> RawEncode {
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault,
                                            width: Int32(width), height: Int32(height),
                                            codecType: kCMVideoCodecType_H264,
                                            encoderSpecification: nil,
                                            imageBufferAttributes: nil,
                                            compressedDataAllocator: nil,
                                            outputCallback: nil,
                                            refcon: nil,
                                            compressionSessionOut: &session)
    guard status == noErr, let vt = session else { throw EncoderError.noSession }

    var props: [String: Any] = [
        kVTCompressionPropertyKey_ProfileLevel as String:
            (levelConstant(profile: s.profile, level: s.level) ?? profileConstant(s.profile)),
        kVTCompressionPropertyKey_AllowFrameReordering as String: s.reorder,
        kVTCompressionPropertyKey_AllowTemporalCompression as String: s.temporal,
        kVTCompressionPropertyKey_MaxKeyFrameInterval as String: s.gop,
        kVTCompressionPropertyKey_RealTime as String: false,
        kVTCompressionPropertyKey_ExpectedFrameRate as String: s.fps,
        kVTCompressionPropertyKey_H264EntropyMode as String:
            s.cabac ? kVTH264EntropyMode_CABAC : kVTH264EntropyMode_CAVLC,
        kVTCompressionPropertyKey_AverageBitRate as String: bitrateKbps * 1000,
    ]
    props[kVTCompressionPropertyKey_DataRateLimits as String] =
        [ NSNumber(value: (bitrateKbps * 1000) / 8), NSNumber(value: 1) ] as CFArray
    VTSessionSetProperties(vt, propertyDictionary: props as CFDictionary)
    guard VTCompressionSessionPrepareToEncodeFrames(vt) == noErr else { throw EncoderError.noSession }

    var hwRef: CFTypeRef?
    var usedHW = false
    let hwKey: CFString
    if #available(iOS 17.4, *) {
        hwKey = kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder
    } else {
        // The constant is only exposed in the iOS 17.4 SDK. The underlying property key has the same
        // string value; an encoder that does not implement it returns an error, which leaves usedHW false.
        hwKey = "UsingHardwareAcceleratedVideoEncoder" as CFString
    }
    if VTSessionCopyProperty(vt, key: hwKey,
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
            for k in 0..<nalSize { idr.append(UInt8(bitPattern: dp[offset + k])) }
            offset += nalSize
        }
        out.idr = idr
        raw = out
    }

    VTCompressionSessionCompleteFrames(vt, untilPresentationTimeStamp: pts)
    _ = sem.wait(timeout: .now() + 15)
    VTCompressionSessionInvalidate(vt)
    if let f = failure { throw EncoderError.encodeFailed(f) }
    guard let r = raw else { throw EncoderError.encodeFailed("no output") }
    return r
}

//==================================================================================================
//  annex-B output
//==================================================================================================

func annexB(_ r: RawEncode) -> Data {
    var out = [UInt8]()
    for nal in [r.sps, r.pps, r.idr] where !nal.isEmpty {
        out += [0, 0, 0, 1]
        out += nal
    }
    return Data(out)
}

//==================================================================================================
//  one resolution, with the byte-budget search
//==================================================================================================

func encodeOne(image: CGImage, width: Int, height: Int,
               settings: EncodeSettings, into directory: URL) throws -> EncodeResult {
    let px = try makePixelBuffer(image, width: width, height: height, fullRange: settings.fullRange)

    var bitrate = settings.bitrateKbps > 0
        ? settings.bitrateKbps
        : max(64, Int(Double(settings.maxBytes * 8 * settings.fps) / 1000.0 * 1.6))
    var best: RawEncode?
    var bestRate = bitrate

    for _ in 1...14 {
        let r = try encodeOnce(pixelBuffer: px, width: width, height: height,
                               bitrateKbps: bitrate, settings: settings)
        if best == nil || r.total < best!.total { best = r; bestRate = bitrate }
        if r.total <= settings.maxBytes { best = r; bestRate = bitrate; break }
        let next = Int(Double(bitrate) * 0.8)
        if next < 24 { break }
        bitrate = next
    }
    guard let out = best else { throw EncoderError.encodeFailed("no encode") }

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
    res.bitrateKbps = bestRate
    res.budget = settings.maxBytes
    res.fileName = url.lastPathComponent
    res.fileURL = url
    return res
}

//==================================================================================================
//  the resolution list (from the car-model table) and the batch driver
//==================================================================================================

struct Resolution: Identifiable, Hashable {
    let width: Int
    let height: Int
    let model: String
    var id: String { "\(width)x\(height)" }
}

/// Bundled `resolutions.csv`: `width,height,model` per line.  Fall back to a small list so the app
/// is usable even if the file is missing.
func loadResolutions() -> [Resolution] {
    guard let url = Bundle.main.url(forResource: "resolutions", withExtension: "csv"),
          let text = try? String(contentsOf: url, encoding: .utf8) else {
        return [Resolution(width: 800, height: 480, model: ""),
                Resolution(width: 1280, height: 720, model: "")]
    }
    var out = [Resolution]()
    // Swift treats CRLF as one grapheme, so split(separator: "\n") keeps the whole CSV as one line.
    // Split on any newline character instead; the bundled CSV is generated on Windows with CRLF.
    for line in text.split(whereSeparator: { $0.isNewline }).dropFirst() {
        let f = line.split(separator: ",", omittingEmptySubsequences: false)
        guard f.count >= 2, let w = Int(f[0]), let h = Int(f[1]) else { continue }
        let model = f.count > 2 ? String(f[2]) : ""
        out.append(Resolution(width: w, height: h, model: model))
    }
    return out
}
