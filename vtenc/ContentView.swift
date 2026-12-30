//  ContentView.swift — the on-iPhone UI for the preset encoder, deployment target iOS 27.
//
//  One screen: pick the design (bundled or imported), set the knobs, hit "Encode current PNG",
//  then share the single output off the phone (AirDrop / Files).
//
//  Output: one Annex-B file at the imported PNG's pixel dimensions, in Documents/vtenc-out.
//  On the PC: python _verify_h264_preset.py 1280x720.h264

import SwiftUI
import UIKit

//==================================================================================================
//  small helpers that replace the iOS 14+ APIs
//==================================================================================================

/// A thin progress bar; `ProgressView` is iOS 14.
struct ProgressBar: View {
    var value: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color(UIColor.tertiarySystemFill))
                Rectangle().fill(Color.accentColor)
                    .frame(width: geo.size.width * CGFloat(max(0.0, min(1.0, value))))
            }
        }
        .frame(height: 6)
        .cornerRadius(3)
    }
}

/// UIActivityViewController as a sheet; `ShareLink` is iOS 16.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// UIDocumentPickerViewController as a sheet; `.fileImporter` is iOS 14.
struct DocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // .import copies the file into the app's sandbox, so no security-scoped access is needed.
        let picker = UIDocumentPickerViewController(documentTypes: ["public.image"], in: .import)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) }
        }
    }
}

//==================================================================================================
//  the screen
//==================================================================================================

struct ContentView: View {
    // ---- settings ----------------------------------------------------------------------------
    @State private var fpsText = "60"
    @State private var gopText = "60"
    @State private var qualityText = "0.75"
    @State private var maxAllowedFrameQPText = "51"
    @State private var averageBitrateText = "4000"
    @State private var dataRateLimitKbpsText = "8000"
    @State private var dataRateLimitSecondsText = "1"

    // ---- state -------------------------------------------------------------------------------
    @State private var design: UIImage?
    @State private var designName = "splash.png"
    @State private var showPicker = false
    @State private var showShare = false
    @State private var busy = false
    @State private var progress = 0.0
    @State private var results: [EncodeResult] = []
    @State private var message = ""

    private var outDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("vtenc-out", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var pixelSizeText: String {
        guard let cg = design?.cgImage else { return "未加载" }
        return "\(cg.width)x\(cg.height)"
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("设计图")) {
                    HStack {
                        Text(designName)
                        Spacer()
                        Text(pixelSizeText).foregroundColor(.secondary)
                    }
                    Button("导入 PNG…") { showPicker = true }
                }

                Section(header: Text("编码参数")) {
                    HStack {
                        Text("fps")
                        TextField("60", text: $fpsText)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("GOP")
                        TextField("60", text: $gopText)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("Quality (0–1)")
                        TextField("0.75", text: $qualityText)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("MaxAllowedFrameQP (0–51)")
                        TextField("51", text: $maxAllowedFrameQPText)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("AverageBitRate (kbps)")
                        TextField("4000", text: $averageBitrateText)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("DataRateLimits 峰值 (kbps)")
                        TextField("8000", text: $dataRateLimitKbpsText)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("DataRateLimits 窗口 (秒)")
                        TextField("1", text: $dataRateLimitSecondsText)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                    }
                    Text("优先使用 VideoProcessing VCP（EncoderUsage 42）。该路径接受 MaxAllowedFrameQP，但拒绝 Quality；AverageBitRate/DataRateLimits 目前不影响单帧 IDR。")
                        .font(.caption).foregroundColor(.secondary)
                    Text("严格校验要求真实 20 B SPS（含 VUI bitstream-restriction）且 MaxAllowedFrameQP 被接受；不满足的候选会被拒收，候选列表会记录原因。")
                        .font(.caption).foregroundColor(.secondary)
                    HStack { Text("Profile"); Spacer(); Text("High（固定）").foregroundColor(.secondary) }
                    HStack { Text("Level"); Spacer(); Text("Auto（固定）").foregroundColor(.secondary) }
                    HStack { Text("Full range (4:2:0)"); Spacer(); Text("开（固定）").foregroundColor(.secondary) }
                    HStack { Text("CABAC"); Spacer(); Text("开（固定）").foregroundColor(.secondary) }
                    HStack { Text("P 帧"); Spacer(); Text("使能（固定）").foregroundColor(.secondary) }
                }

                Section(header: Text("编码")) {
                    Button(busy ? "编码中…" : "编码当前 PNG") { runCurrent() }
                        .disabled(busy || design?.cgImage == nil)
                    if busy {
                        ProgressBar(value: progress)
                        Text(progress > 0 ? "1 / 1" : "0 / 1")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    if !results.isEmpty {
                        Button("分享输出文件") { showShare = true }
                    }
                    if !message.isEmpty {
                        Text(message).font(.caption).foregroundColor(.secondary)
                    }
                }

                Section(header: Text("结果")) {
                    ForEach(results, id: \.fileName) { r in
                        HStack {
                            Text("\(r.width)x\(r.height)")
                                .font(.system(.body, design: .monospaced))
                            Spacer()
                            Text("\(r.bytes) B")
                                .font(.system(.body, design: .monospaced))
                            Text("L\(r.levelIdc)").font(.caption).foregroundColor(.secondary)
                            Text(r.usedHardware ? "HW" : "SW").font(.caption).foregroundColor(.secondary)
                        }
                        if !r.attemptFailures.isEmpty {
                            Text("先前候选被拒绝：")
                                .font(.caption2).foregroundColor(.secondary)
                            ForEach(r.attemptFailures, id: \.self) { reason in
                                Text(reason)
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationBarTitle("vtenc", displayMode: .inline)
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear { loadDesign() }
        .sheet(isPresented: $showPicker) {
            DocumentPicker { url in
                showPicker = false
                importDesign(url)
            }
        }
        .sheet(isPresented: $showShare) {
            ShareSheet(items: results.compactMap { $0.fileURL })
        }
    }

    // MARK: - design

    private func importDesign(_ url: URL) {
        guard let data = try? Data(contentsOf: url), let img = UIImage(data: data) else {
            message = "无法读取这个 PNG"; return
        }
        let dest = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("splash.png")
        try? data.write(to: dest)
        design = img
        designName = "splash.png（已导入）"
        results = []
        message = "已导入 \(img.cgImage?.width ?? 0)x\(img.cgImage?.height ?? 0) 像素"
    }

    private func loadDesign() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if let img = UIImage(contentsOfFile: docs.appendingPathComponent("splash.png").path) {
            design = img; designName = "splash.png（已导入）"; return
        }
        if let url = Bundle.main.url(forResource: "splash", withExtension: "png"),
           let img = UIImage(contentsOfFile: url.path) {
            design = img; designName = "splash.png（内置）"; return
        }
        message = "把设计图作为 splash.png 加进 App bundle，或点“导入 PNG…”"
    }

    // MARK: - current PNG

    private func currentSettings() -> EncodeSettings? {
        guard let fps = Int(fpsText.trimmingCharacters(in: .whitespacesAndNewlines)), fps > 0 else {
            message = "fps 必须是正整数"; return nil
        }
        guard fps <= Int(Int32.max) else {
            message = "fps 超出编码时间刻度可表示范围"; return nil
        }
        guard let gop = Int(gopText.trimmingCharacters(in: .whitespacesAndNewlines)), gop > 0 else {
            message = "GOP 必须是正整数"; return nil
        }
        guard let quality = Double(qualityText.trimmingCharacters(in: .whitespacesAndNewlines)),
              quality.isFinite, quality >= 0.0, quality <= 1.0 else {
            message = "Quality 必须是 0 到 1 之间的数值"; return nil
        }
        guard let maxQP = Int(maxAllowedFrameQPText.trimmingCharacters(in: .whitespacesAndNewlines)),
              maxQP >= 0, maxQP <= 51 else {
            message = "MaxAllowedFrameQP 必须是 0 到 51 的整数"; return nil
        }
        guard let averageBitrate = Int(averageBitrateText.trimmingCharacters(in: .whitespacesAndNewlines)),
              averageBitrate > 0 else {
            message = "AverageBitRate 必须是正整数（kbps）"; return nil
        }
        guard averageBitrate <= Int.max / 1000 else {
            message = "AverageBitRate 数值过大，无法换算为 bps"; return nil
        }
        guard let dataRateKbps = Int(dataRateLimitKbpsText.trimmingCharacters(in: .whitespacesAndNewlines)),
              dataRateKbps > 0 else {
            message = "DataRateLimits 峰值必须是正整数（kbps）"; return nil
        }
        guard dataRateKbps <= Int.max / 1000 else {
            message = "DataRateLimits 峰值数值过大，无法换算为字节数"; return nil
        }
        guard let dataRateSeconds = Double(dataRateLimitSecondsText.trimmingCharacters(in: .whitespacesAndNewlines)),
              dataRateSeconds.isFinite, dataRateSeconds > 0 else {
            message = "DataRateLimits 窗口必须是正的有限数值（秒）"; return nil
        }

        var s = EncodeSettings()
        s.fps = fps
        s.gop = gop
        s.quality = quality
        s.maxAllowedFrameQP = maxQP
        s.averageBitrateKbps = averageBitrate
        s.dataRateLimitKbps = dataRateKbps
        s.dataRateLimitSeconds = dataRateSeconds
        // Fixed because the stream's SPS/PPS must come straight from VideoToolbox.
        s.profile = "high"
        s.level = "auto"
        s.fullRange = true
        s.cabac = true
        s.temporal = true
        s.reorder = false
        return s
    }

    private func runCurrent() {
        guard let img = design, let cg = img.cgImage else { message = "没有可用的设计图"; return }
        guard let s = currentSettings() else { return }
        let dir = outDir

        // Remove the previous result before encoding.  Keeping it on a failed attempt makes the
        // unchanged file look as if the new UI values had no effect.
        let previous = (try? FileManager.default.contentsOfDirectory(at: dir,
                                                                     includingPropertiesForKeys: nil)) ?? []
        for url in previous {
            let name = url.lastPathComponent
            if name == "sizes.csv" || url.pathExtension.lowercased() == "h264" {
                try? FileManager.default.removeItem(at: url)
            }
        }

        busy = true
        results = []
        progress = 0
        message = ""

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let res = try encodeOne(image: cg, settings: s, into: dir)
                DispatchQueue.main.async {
                    self.results = [res]
                    self.progress = 1
                    self.busy = false
                    var summary = "输出 \(res.fileName)；编码器 \(res.candidateName)；" +
                        "MaxAllowedFrameQP \(res.maxAllowedFrameQP)；" +
                        "Quality \(res.quality)；" +
                        "AverageBitRate \(res.averageBitrateKbps) kbps / DataRateLimits " +
                        "\(res.peakBitrateKbps) kbps / \(res.dataRateLimitSeconds) 秒；" +
                        "SPS \(res.spsBytes) B / PPS \(res.ppsBytes) B / IDR \(res.idrBytes) B"
                    if !res.setupDiagnostics.isEmpty {
                        summary += "；未接受属性：" + res.setupDiagnostics.joined(separator: ", ")
                    }
                    if !res.supportedKnobs.isEmpty {
                        summary += "；支持属性：" + res.supportedKnobs.joined(separator: ", ")
                    }
                    if !res.appliedKnobs.isEmpty {
                        summary += "；已接受属性：" + res.appliedKnobs.joined(separator: ", ")
                    }
                    self.message = summary
                }
            } catch {
                DispatchQueue.main.async {
                    self.busy = false
                    self.message = "编码失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
