import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The Audio tab: same queue, progress and results as Videos (it reuses VideoRow), with its own engine.
@MainActor
final class AudioModel: ObservableObject {
    static let shared = AudioModel()

    @AppStorage("audio.preset") var presetRaw = AudioPreset.voice.rawValue
    @AppStorage("audio.format") var formatRaw = AudioFormat.mp3.rawValue
    @AppStorage("audio.normalize") var normalize = true
    @AppStorage("audio.quality") var quality = 100          // % of the preset bitrate
    @AppStorage("audio.skipLarger") var skipLarger = true

    @Published var outputDir: URL? = nil
    @Published var running = false
    @Published var rows: [VideoRow] = []
    @Published var before: Int64 = 0
    @Published var after: Int64 = 0
    @Published var lastOutput: URL? = nil
    @Published var notes: [String] = []
    private var engine: AudioEngine?
    private var stop = false

    var preset: AudioPreset {
        get { AudioPreset(rawValue: presetRaw) ?? .voice }
        set { presetRaw = newValue.rawValue; normalize = newValue.normalizesByDefault; objectWillChange.send() }
    }
    var format: AudioFormat {
        get { AudioFormat(rawValue: formatRaw) ?? .mp3 }
        set { formatRaw = newValue.rawValue; objectWillChange.send() }
    }

    func options() -> AudioOptions {
        var o = AudioOptions()
        o.preset = preset
        o.format = format
        o.normalize = normalize
        o.qualityFactor = Double(quality) / 100
        o.skipIfLarger = skipLarger
        o.outputDirectory = outputDir
        return o
    }

    /// Files and folders → the audio (and videos, for their sound) inside; one level of folders.
    static func collect(_ urls: [URL]) -> (files: [URL], skipped: [String]) {
        var found: [URL] = [], skipped: [String] = []
        let fm = FileManager.default
        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let items = (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                // In a folder only real audio files: a folder of footage belongs to the Videos tab.
                found += items.filter(isAudioFile).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            } else if isAudioInput(u) {
                found.append(u)
            } else {
                skipped.append("\(u.lastPathComponent): \(L.notAnAudio)")
            }
        }
        return (found, skipped)
    }

    func start(_ urls: [URL]) {
        guard !running else { return }
        let (files, skipped) = Self.collect(urls)
        notes = skipped
        guard !files.isEmpty else { return }
        rows = files.map { VideoRow(name: $0.lastPathComponent) }
        before = 0; after = 0; lastOutput = nil
        running = true; stop = false
        let o = options()
        Task.detached(priority: .userInitiated) {
            for (i, f) in files.enumerated() {
                if await MainActor.run(body: { AudioModel.shared.stop }) {
                    await MainActor.run { AudioModel.shared.rows[i].state = .cancelled }
                    continue
                }
                let e = AudioEngine()
                await MainActor.run { AudioModel.shared.engine = e; AudioModel.shared.rows[i].state = .working }
                let gate = ProgressGate()
                let r = e.encode(f, options: o) { p in
                    guard gate.pass(p) else { return }
                    Task { @MainActor in AudioModel.shared.rows[i].progress = p }
                }
                await MainActor.run { AudioModel.shared.finish(i, r) }
            }
            await MainActor.run { AudioModel.shared.running = false; AudioModel.shared.engine = nil }
        }
    }

    private func finish(_ i: Int, _ r: AudioResult) {
        guard rows.indices.contains(i) else { return }
        rows[i].progress = 1
        switch r.kind {
        case .done(let b, let a):
            rows[i].state = .ok
            rows[i].saved = b > 0 ? 1 - Double(a) / Double(b) : nil
            rows[i].detail = "\(formatBytes(b)) → \(formatBytes(a)) · \(r.info)"
            before += b; after += a
            lastOutput = r.output
        case .notSmaller(let b, _):
            rows[i].state = .kept
            rows[i].detail = "\(formatBytes(b)) · \(L.notSmaller)"
        case .failed(let m):
            rows[i].state = .failed; rows[i].detail = m
        case .cancelled:
            rows[i].state = .cancelled; rows[i].detail = L.cancelled
        }
    }

    func cancel() { stop = true; engine?.cancel() }

    func chooseInputs() {
        let p = NSOpenPanel()
        p.canChooseFiles = true; p.canChooseDirectories = true; p.allowsMultipleSelection = true
        p.allowedContentTypes = [.audio, .movie, .folder]
        if p.runModal() == .OK { start(p.urls) }
    }

    func chooseOutput() {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true; p.canCreateDirectories = true
        p.prompt = L.t("Use this folder", "Usar esta carpeta")
        if p.runModal() == .OK { outputDir = p.url }
    }
}
