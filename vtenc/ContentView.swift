//  ContentView.swift — the on-iPhone UI for the preset encoder, written for iOS 13.
//
//  One screen: pick the design (bundled or imported), set the knobs, hit "Encode all", watch the
//  per-resolution sizes come in, then share the files off the phone (AirDrop / Files).
//
//  iOS 13 CONSTRAINTS THIS FILE RESPECTS (each one would otherwise force iOS 14/15/16):
//    NavigationStack        -> NavigationView + StackNavigationViewStyle
//    Section("title")       -> Section(header: Text("title"))
//    .foregroundStyle       -> .foregroundColor
//    ProgressView           -> the little bar below (GeometryReader)
//    .task                  -> .onAppear
//    ShareLink              -> ShareSheet (UIActivityViewController)
//    .fileImporter          -> DocumentPicker (UIDocumentPickerViewController)
//    .monospaced()          -> Font.system(_:design: .monospaced)
//    Swift concurrency      -> GCD, so no back-deployment questions at all
//
//  Output: one Annex-B file per panel resolution plus `sizes.csv`, in Documents/vtenc-out.
//  On the PC: python _gen_screen_h264.py 1280x720 1280x720.h264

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
    @State private var maxBytes = 1024
    @State private var fps = 60
    @State private var gop = 60
    @State private var profile = "high"
    @State private var level = "auto"
    @State private var bitrateKbps = 0
    @State private var fullRange = true
    @State private var cabac = true
    @State private var temporal = true

    // ---- state -------------------------------------------------------------------------------
    @State private var design: UIImage?
    @State private var designName = "splash.png"
    @State private var showPicker = false
    @State private var showShare = false
    @State private var busy = false
    @State private var progress = 0.0
    @State private var results: [EncodeResult] = []
    @State private var message = ""

    private let resolutions = loadResolutions()

    private var outDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("vtenc-out", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var settings: EncodeSettings {
        var s = EncodeSettings()
        s.maxBytes = max(64, maxBytes)
        s.fps = max(1, fps)
        s.gop = max(1, gop)
        s.profile = profile
        s.level = level
        s.bitrateKbps = max(0, bitrateKbps)
        s.fullRange = fullRange
        s.cabac = cabac
        s.temporal = temporal
        return s
    }

    private var totalBytes: Int { results.reduce(0) { $0 + $1.bytes } }
    private var overCount: Int { results.filter { $0.bytes > maxBytes }.count }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("设计图")) {
                    HStack {
                        Text(designName)
                        Spacer()
                        if let d = design {
                            Text("\(Int(d.size.width))x\(Int(d.size.height))")
                                .foregroundColor(.secondary)
                        } else {
                            Text("未加载").foregroundColor(.secondary)
                        }
                    }
                    Button("导入 PNG…") { showPicker = true }
                }

                Section(header: Text("编码参数")) {
                    Stepper("单帧预算 \(maxBytes) B", value: $maxBytes, in: 256...8192, step: 128)
                    Stepper("fps \(fps)", value: $fps, in: 1...60, step: 1)
                    Stepper("GOP \(gop)（1 = 全 I）", value: $gop, in: 1...300, step: 1)
                    Stepper(bitrateKbps == 0 ? "起始码率 自动" : "起始码率 \(bitrateKbps) kbps",
                            value: $bitrateKbps, in: 0...8000, step: 100)
                    Picker("Profile", selection: $profile) {
                        Text("High").tag("high"); Text("Main").tag("main"); Text("Baseline").tag("baseline")
                    }
                    Picker("Level", selection: $level) {
                        Text("auto").tag("auto"); Text("3.1").tag("3.1"); Text("3.2").tag("3.2")
                        Text("4.0").tag("4.0"); Text("4.1").tag("4.1"); Text("5.1").tag("5.1")
                    }
                    Toggle("Full range (4:2:0)", isOn: $fullRange)
                    Toggle("CABAC", isOn: $cabac)
                    Toggle("允许 P 帧（GOP>1）", isOn: $temporal)
                }

                Section(header: Text("编码")) {
                    Button(busy ? "编码中…" : "编码全部 \(resolutions.count) 个分辨率") { runAll() }
                        .disabled(busy || design == nil)
                    if busy {
                        ProgressBar(value: progress)
                        Text("\(Int(progress * Double(resolutions.count))) / \(resolutions.count)")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    if !results.isEmpty {
                        Text("合计 \(totalBytes) B（\(totalBytes / 1024) KB），超预算 \(overCount) 张")
                            .font(.footnote)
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
                                .foregroundColor(r.bytes <= maxBytes ? .primary : .red)
                            Text("L\(r.levelIdc)").font(.caption2).foregroundColor(.secondary)
                            Text(r.usedHardware ? "HW" : "SW").font(.caption2).foregroundColor(.secondary)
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
        message = "已导入 \(Int(img.size.width))x\(Int(img.size.height))"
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

    // MARK: - batch (GCD: iOS 13, no concurrency back-deployment questions)

    private func runAll() {
        guard let img = design, let cg = img.cgImage else { message = "没有可用的设计图"; return }
        let s = settings
        let dir = outDir
        let list = resolutions

        busy = true
        results = []
        progress = 0
        message = ""

        DispatchQueue.global(qos: .userInitiated).async {
            var out: [EncodeResult] = []
            var csv = ["width,height,bytes,status"]

            for (i, r) in list.enumerated() {
                do {
                    let res = try encodeOne(image: cg, width: r.width, height: r.height,
                                            settings: s, into: dir)
                    out.append(res)
                    csv.append("\(r.width),\(r.height),\(res.bytes),\(res.bytes <= s.maxBytes ? "ok" : "over")")
                } catch {
                    csv.append("\(r.width),\(r.height),0,failed")
                }
                let snapshot = out
                let p = Double(i + 1) / Double(list.count)
                DispatchQueue.main.async {
                    self.results = snapshot
                    self.progress = p
                }
            }

            try? csv.joined(separator: "\n").write(to: dir.appendingPathComponent("sizes.csv"),
                                                   atomically: true, encoding: .utf8)
            DispatchQueue.main.async {
                self.busy = false
                self.message = "输出在 文件/vtenc/vtenc-out/（\(list.count) 个文件 + sizes.csv）"
            }
        }
    }
}
