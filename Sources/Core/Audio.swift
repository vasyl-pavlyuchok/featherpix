import Foundation
import AVFoundation

// MARK: - Options

/// Audio tab outputs. AAC comes from macOS (AudioToolbox); MP3 (LAME), Opus and FLAC from the bundled LGPL ffmpeg.
public enum AudioFormat: String, CaseIterable, Identifiable, Sendable {
    case mp3, aac, opus, flac
    public var id: String { rawValue }
    public var label: String {
        switch self { case .mp3: return "MP3"; case .aac: return "AAC"; case .opus: return "Opus"; case .flac: return "FLAC" }
    }
    public var fileExtension: String {
        switch self { case .mp3: return "mp3"; case .aac: return "m4a"; case .opus: return "opus"; case .flac: return "flac" }
    }
    public var isLossless: Bool { self == .flac }
    /// The ffmpeg muxer that writes (and later re-reads, to verify) this format.
    var muxer: String? {
        switch self { case .mp3: return "mp3"; case .opus: return "ogg"; case .flac: return "flac"; case .aac: return nil }
    }
}

public enum AudioPreset: String, CaseIterable, Identifiable, Sendable {
    /// Voice, podcast, voice note: mono, low bitrate, loudness −16 LUFS.
    case voice
    /// Music: stereo, transparent bitrate, loudness −14 LUFS (what streaming services play at).
    case music
    /// Best quality: stereo, high bitrate, the level is left as it is.
    case max
    public var id: String { rawValue }
    /// kb/s at quality 100 %.
    func bitrate(_ f: AudioFormat) -> Int {
        switch (self, f) {
        case (.voice, .opus): return 32
        case (.voice, _): return 64
        case (.music, .opus): return 96
        case (.music, .aac): return 128
        case (.music, _): return 160
        case (.max, .opus): return 160
        case (.max, .aac): return 256
        case (.max, _): return 320
        }
    }
    public var mono: Bool { self == .voice }
    /// Integrated loudness target in LUFS; nil = do not touch the level.
    public var loudnessTarget: Double? { switch self { case .voice: return -16; case .music: return -14; case .max: return nil } }
    public var normalizesByDefault: Bool { loudnessTarget != nil }
}

public struct AudioOptions: Sendable {
    public var preset: AudioPreset = .voice
    public var format: AudioFormat = .mp3
    /// nil = preset default.
    public var normalize: Bool? = nil
    /// Multiplier on the preset bitrate (0.5 … 2.0). Ignored for FLAC.
    public var qualityFactor: Double = 1.0
    public var skipIfLarger: Bool = true
    public var outputDirectory: URL? = nil
    public init() {}

    var effectiveNormalize: Bool { normalize ?? preset.normalizesByDefault }
    /// Loudness target when normalising: the preset's, or −14 LUFS when the user turns it on for "max".
    var target: Double { preset.loudnessTarget ?? -14 }

    /// The bitrate actually asked for, snapped to values every encoder accepts.
    func bitrateKbps(channels: Int) -> Int {
        let raw = Double(preset.bitrate(format)) * max(0.5, min(2.0, qualityFactor))
        switch format {
        case .mp3:  return snap(raw, [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320])
        case .aac:  return snap(raw, channels == 1 ? [48, 64, 80, 96, 128, 160] : [64, 96, 128, 160, 192, 256, 320])
        case .opus: return Int(max(16, min(256, raw)).rounded())
        case .flac: return 0
        }
    }
    private func snap(_ v: Double, _ allowed: [Int]) -> Int { allowed.min { abs(Double($0) - v) < abs(Double($1) - v) }! }
}

/// Audio files the Audio tab reads (decoded by macOS). Videos are accepted too: their audio track is extracted.
public let supportedAudioExtensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "wav", "aif", "aiff", "aifc", "caf", "flac"]
public func isAudioFile(_ u: URL) -> Bool { supportedAudioExtensions.contains(u.pathExtension.lowercased()) }
public func isAudioInput(_ u: URL) -> Bool { isAudioFile(u) || isVideoFile(u) }

// MARK: - Result

public struct AudioResult: Sendable {
    public enum Kind: Sendable {
        case done(before: Int64, after: Int64)
        case notSmaller(before: Int64, after: Int64)
        case failed(String)
        case cancelled
    }
    public let input: URL
    public let output: URL?
    public let kind: Kind
    public let info: String
}

// MARK: - Engine

/// macOS decodes the input (any audio file, or the audio track of a video) to a 24-bit WAV.
/// Only that WAV ever reaches ffmpeg, so ffmpeg never parses a file the user dropped (and decodes no patented format).
/// Then: optional two-pass loudness normalisation (EBU R128 `loudnorm`), resampling, mono for voice, and the encoder.
public final class AudioEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var reader: AVAssetReader?
    private var writer: AVAssetWriter?
    /// Runs ffmpeg with the same hardening, timeouts and cancellation as the Videos tab.
    private let ff = VideoEngine()
    public init() {}

    public func cancel() {
        lock.lock(); let r = reader; let w = writer; lock.unlock()
        ff.cancel()
        r?.cancelReading(); w?.cancelWriting()
    }
    private var isCancelled: Bool { ff.isCancelled }

    public static func outputURL(for input: URL, options o: AudioOptions) -> URL {
        let dir = o.outputDirectory ?? input.deletingLastPathComponent()
        let base = input.deletingPathExtension().lastPathComponent + "-" + o.preset.rawValue
        var n = 1
        while true {
            let name = n == 1 ? "\(base).\(o.format.fileExtension)" : "\(base) (\(n)).\(o.format.fileExtension)"
            let u = dir.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: u.path) { return u }
            n += 1
        }
    }

    public func encode(_ input: URL, options o: AudioOptions, progress: @escaping @Sendable (Double) -> Void = { _ in }) -> AudioResult {
        let fm = FileManager.default
        let before = (try? fm.attributesOfItem(atPath: input.path)[.size] as? Int64) ?? 0
        let out = Self.outputURL(for: input, options: o)
        // Every working file lives in one hidden folder next to the result (same disk, so the final move is instant),
        // removed as a whole: macOS's AAC writer leaves its own ".sb-…" side files that a per-file cleanup would miss.
        let work = out.deletingLastPathComponent().appendingPathComponent(".featherpix-\(UUID().uuidString)", isDirectory: true)
        WorkDirs.add(work)
        defer { try? fm.removeItem(at: work); WorkDirs.remove(work) }
        func temp(_ ext: String) -> URL { work.appendingPathComponent("\(UUID().uuidString).\(ext)") }
        let cancelled = AudioResult(input: input, output: nil, kind: .cancelled, info: "")
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            // 1 · macOS decodes to a 24-bit WAV (0 … 35 %)
            let wav = temp("wav")
            let src = try decode(input, to: wav) { progress($0 * 0.35) }
            if isCancelled { return cancelled }

            // Downmix FIRST, then measure: a stereo file with one dead side loses ~6 dB when folded to mono,
            // so measuring the stereo and folding afterwards would miss the target (verifier, 4-dic-2026).
            let channels = o.preset.mono ? 1 : min(2, max(1, src.channels))
            let layout = "aformat=channel_layouts=\(channels == 1 ? "mono" : "stereo")"

            // 2 · measure loudness (35 … 55 %)
            var loud: Loudness? = nil
            var levelNote = L10.levelKept
            if o.effectiveNormalize {
                if src.duration < 0.5 {
                    levelNote = L10.tooShort   // EBU R128 needs 400 ms blocks: nothing to measure
                } else {
                    loud = try measure(wav, layout: layout, target: o.target, duration: src.duration) { progress(0.35 + $0 * 0.2) }
                    if isCancelled { return cancelled }
                    levelNote = loud == nil ? L10.silentNotNormalized : String(format: "%.0f LUFS", o.target).replacingOccurrences(of: "-", with: "−")
                }
            }

            // 3 · filter + encode (55 … 100 %)
            let rate: Int = {
                switch o.format {
                case .opus: return 48_000
                case .flac: return src.sampleRate
                default: return src.sampleRate >= 48_000 && o.preset == .max ? 48_000 : 44_100
                }
            }()
            let kbps = o.bitrateKbps(channels: channels)
            var filters: [String] = [layout]
            if let l = loud { filters.append(l.secondPass(target: o.target)) }
            filters.append("aresample=\(rate)")
            let tmp = temp(o.format.fileExtension)
            let encodeShare: (Double) -> Void = { progress(0.55 + $0 * 0.45) }

            var args = ["-nostdin", "-hide_banner", "-loglevel", "error", "-protocol_whitelist", "file,pipe",
                        "-f", "wav", "-i", "file:" + wav.path, "-map", "0:a:0", "-vn",
                        "-af", filters.joined(separator: ","), "-ac", "\(channels)", "-ar", "\(rate)"]
            let inputSize = (try? fm.attributesOfItem(atPath: wav.path)[.size] as? Int64) ?? 0
            let limits = ["-t", String(format: "%.3f", src.duration + 1), "-fs", "\(max(inputSize * 2, 50_000_000))",
                          "-progress", "pipe:1", "-nostats"]
            let meta = ["-map_metadata", "-1", "-metadata", "comment=Featherpix \(Credits.version)"]
            let timeout = src.duration * 20 + 300
            let onLine: (String) -> Void = { line in
                if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)), src.duration > 0 {
                    encodeShare(min(1, max(0, us / 1_000_000 / src.duration)))
                }
            }
            switch o.format {
            case .mp3:
                args += ["-c:a", "libmp3lame", "-b:a", "\(kbps)k", "-compression_level", "0", "-id3v2_version", "3"]
                args += meta + limits + ["-f", "mp3", "file:" + tmp.path]
                try ff.runFFmpeg(args, timeout: timeout, onLine: onLine)
            case .opus:
                args += ["-c:a", "libopus", "-b:a", "\(kbps)k", "-vbr", "on", "-compression_level", "10",
                         "-application", o.preset == .voice ? "voip" : "audio"]
                args += meta + limits + ["-f", "ogg", "file:" + tmp.path]
                try ff.runFFmpeg(args, timeout: timeout, onLine: onLine)
            case .flac:
                let deep = src.bitsPerChannel > 16 && o.preset == .max
                args += ["-c:a", "flac", "-compression_level", "8", "-sample_fmt", deep ? "s32" : "s16"]
                if deep { args += ["-bits_per_raw_sample", "24"] }
                args += meta + limits + ["-f", "flac", "file:" + tmp.path]
                try ff.runFFmpeg(args, timeout: timeout, onLine: onLine)
            case .aac:
                // ffmpeg only filters (to a float WAV); macOS's AAC encoder writes the .m4a.
                let filtered = temp("wav")
                args += ["-c:a", "pcm_f32le"] + limits + ["-f", "wav", "file:" + filtered.path]
                try ff.runFFmpeg(args, timeout: timeout) { line in
                    if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)), src.duration > 0 {
                        encodeShare(min(1, max(0, us / 1_000_000 / src.duration)) * 0.3)
                    }
                }
                if isCancelled { return cancelled }
                try writeAAC(filtered, to: tmp, channels: channels, rate: rate, kbps: kbps, duration: src.duration) { encodeShare(0.3 + $0 * 0.7) }
            }
            if isCancelled { return cancelled }

            let after = (try fm.attributesOfItem(atPath: tmp.path)[.size] as? Int64) ?? 0
            guard after > 0 else { throw EncodeError("the encoder produced an empty file") }
            try verify(tmp, format: o.format)
            progress(1)
            let rateText = rate % 1000 == 0 ? "\(rate / 1000) kHz" : String(format: "%.1f kHz", Double(rate) / 1000).replacingOccurrences(of: ".", with: ",")
            let info = [o.format.label,
                        o.format.isLossless ? L10.lossless : "\(kbps) kb/s",
                        channels == 1 ? "mono" : L10.stereo,
                        rateText,
                        levelNote].joined(separator: " · ")
            if o.skipIfLarger && after >= before {
                return AudioResult(input: input, output: nil, kind: .notSmaller(before: before, after: after), info: info)
            }
            try fm.moveItem(at: tmp, to: out)
            return AudioResult(input: input, output: out, kind: .done(before: before, after: after), info: info)
        } catch {
            if isCancelled { return cancelled }
            return AudioResult(input: input, output: nil, kind: .failed("\(error)"), info: "")
        }
    }

    // MARK: 1 · decode with macOS

    struct Source { let duration: Double; let sampleRate: Int; let channels: Int; let bitsPerChannel: Int }

    private func decode(_ input: URL, to wav: URL, progress: @escaping (Double) -> Void) throws -> Source {
        let asset = AVURLAsset(url: input, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = asset.tracks(withMediaType: .audio).first else {
            throw EncodeError(asset.tracks(withMediaType: .video).isEmpty ? "not a readable audio file" : "this video has no audio track")
        }
        let duration = asset.duration.seconds
        guard duration.isFinite, duration > 0 else { throw EncodeError("cannot read the audio length") }
        guard duration < 6 * 3600 else { throw EncodeError("audio longer than 6 hours") }
        var rate = 44_100, channels = 2, bits = 16
        if let d = track.formatDescriptions.first, CFGetTypeID(d as CFTypeRef) == CMFormatDescriptionGetTypeID(),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(d as! CMAudioFormatDescription)?.pointee {
            if asbd.mSampleRate >= 8_000 && asbd.mSampleRate <= 384_000 { rate = Int(asbd.mSampleRate.rounded()) }
            if asbd.mChannelsPerFrame > 0 { channels = Int(asbd.mChannelsPerFrame) }
            bits = Int(asbd.mBitsPerChannel)   // 0 for compressed sources (MP3, AAC)
        }
        let outCh = min(2, max(1, channels))   // macOS downmixes 5.1 and friends
        let pcm: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: outCh,
            // 24-bit integer: macOS's WAV writer refuses float, and 24 bits is far below audible noise.
            AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: wav, fileType: .wav)
        lock.lock(); self.reader = reader; self.writer = writer; lock.unlock()
        defer { lock.lock(); self.reader = nil; self.writer = nil; lock.unlock() }
        let ro = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: pcm)
        guard reader.canAdd(ro) else { throw EncodeError("cannot read the audio track") }
        reader.add(ro)
        let wi = AVAssetWriterInput(mediaType: .audio, outputSettings: pcm)
        wi.expectsMediaDataInRealTime = false
        guard writer.canAdd(wi) else { throw EncodeError("cannot write the working copy") }
        writer.add(wi)
        try pump(reader: reader, output: ro, writer: writer, input: wi, duration: duration, progress: progress)
        return Source(duration: duration, sampleRate: rate, channels: channels, bitsPerChannel: bits)
    }

    /// Copies every buffer from a reader output into a writer input, then finishes the file.
    private func pump(reader: AVAssetReader, output: AVAssetReaderOutput, writer: AVAssetWriter, input: AVAssetWriterInput,
                      duration: Double, progress: (Double) -> Void) throws {
        guard reader.startReading() else { throw EncodeError(reader.error?.localizedDescription ?? "cannot start reading") }
        guard writer.startWriting() else { throw EncodeError(writer.error?.localizedDescription ?? "cannot start writing") }
        writer.startSession(atSourceTime: .zero)
        while let buf = output.copyNextSampleBuffer() {
            if isCancelled { break }
            while !input.isReadyForMoreMediaData && !isCancelled { Thread.sleep(forTimeInterval: 0.002) }
            if isCancelled || !input.append(buf) { break }
            let pts = CMSampleBufferGetPresentationTimeStamp(buf).seconds
            if pts.isFinite { progress(min(1, max(0, pts / duration))) }
        }
        input.markAsFinished()
        if isCancelled { writer.cancelWriting(); reader.cancelReading(); throw EncodeError("cancelled") }
        if reader.status == .failed { writer.cancelWriting(); throw EncodeError(reader.error?.localizedDescription ?? "read failed") }
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw EncodeError(writer.error?.localizedDescription ?? "write failed") }
        progress(1)
    }

    // MARK: 2 · loudness (EBU R128, two passes)

    struct Loudness {
        let i: Double, tp: Double, lra: Double, thresh: Double, offset: Double
        /// Second pass: linear gain from the measurement (no pumping), true peak kept under −1.5 dBTP.
        func secondPass(target: Double) -> String {
            func f(_ v: Double) -> String { String(format: "%.2f", v) }
            return "loudnorm=I=\(f(target)):TP=-1.5:LRA=11:measured_I=\(f(i)):measured_TP=\(f(tp)):measured_LRA=\(f(lra))"
                + ":measured_thresh=\(f(thresh)):offset=\(f(offset)):linear=true:print_format=none"
        }
    }

    /// First pass. nil when the audio is (almost) silent: there is nothing to bring up.
    private func measure(_ wav: URL, layout: String, target: Double, duration: Double, progress: @escaping (Double) -> Void) throws -> Loudness? {
        let args = ["-nostdin", "-hide_banner", "-loglevel", "info", "-protocol_whitelist", "file,pipe",
                    "-f", "wav", "-i", "file:" + wav.path, "-map", "0:a:0", "-vn",
                    "-af", "\(layout),loudnorm=I=\(target):TP=-1.5:LRA=11:print_format=json",
                    "-progress", "pipe:1", "-nostats", "-f", "null", "-"]
        let err = try ff.runFFmpeg(args, timeout: duration * 10 + 300) { line in
            if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)), duration > 0 {
                progress(min(1, max(0, us / 1_000_000 / duration)))
            }
        }
        return Self.parseLoudness(err)
    }

    static func parseLoudness(_ stderr: String) -> Loudness? {
        guard let start = stderr.range(of: "{", options: .backwards),
              let end = stderr.range(of: "}", options: .backwards), start.lowerBound < end.upperBound,
              let obj = try? JSONSerialization.jsonObject(with: Data(stderr[start.lowerBound..<end.upperBound].utf8)) as? [String: Any]
        else { return nil }
        func num(_ k: String) -> Double? { (obj[k] as? String).flatMap(Double.init) ?? (obj[k] as? Double) }
        guard let i = num("input_i"), let tp = num("input_tp"), let lra = num("input_lra"),
              let th = num("input_thresh"), let off = num("target_offset"),
              [i, tp, lra, th, off].allSatisfy(\.isFinite), i > -70 else { return nil }
        return Loudness(i: i, tp: tp, lra: lra, thresh: th, offset: off)
    }

    // MARK: 3 · AAC with macOS

    private func writeAAC(_ wav: URL, to out: URL, channels: Int, rate: Int, kbps: Int, duration: Double, progress: @escaping (Double) -> Void) throws {
        let asset = AVURLAsset(url: wav)
        guard let track = asset.tracks(withMediaType: .audio).first else { throw EncodeError("working copy has no audio") }
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: out, fileType: .m4a)
        lock.lock(); self.reader = reader; self.writer = writer; lock.unlock()
        defer { lock.lock(); self.reader = nil; self.writer = nil; lock.unlock() }
        let ro = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        guard reader.canAdd(ro) else { throw EncodeError("cannot read the working copy") }
        reader.add(ro)
        let wi = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: channels, AVSampleRateKey: rate,
            AVEncoderBitRateKey: kbps * 1000,
        ])
        wi.expectsMediaDataInRealTime = false
        guard writer.canAdd(wi) else { throw EncodeError("this Mac cannot encode AAC at \(kbps) kb/s") }
        writer.add(wi)
        let sw = AVMutableMetadataItem()
        sw.keySpace = .common; sw.key = AVMetadataKey.commonKeySoftware as NSString
        sw.value = "Featherpix \(Credits.version)" as NSString
        writer.metadata = [sw]
        writer.shouldOptimizeForNetworkUse = true
        try pump(reader: reader, output: ro, writer: writer, input: wi, duration: duration, progress: progress)
    }

    // MARK: checks

    /// Decode the whole result once: proves it is complete and playable.
    private func verify(_ url: URL, format: AudioFormat) throws {
        if let mux = format.muxer {
            try ff.runFFmpeg(["-nostdin", "-hide_banner", "-loglevel", "error", "-protocol_whitelist", "file,pipe",
                              "-f", mux, "-i", "file:" + url.path, "-c:a", "pcm_s16le", "-f", "null", "-"],
                             timeout: 600, onLine: { _ in })
        } else {
            // AAC: macOS decodes the whole file once, like ffmpeg does for the other formats.
            let a = AVURLAsset(url: url)
            guard let t = a.tracks(withMediaType: .audio).first, a.duration.seconds > 0,
                  let r = try? AVAssetReader(asset: a) else { throw EncodeError("the result is not playable audio") }
            let ro = AVAssetReaderTrackOutput(track: t, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            guard r.canAdd(ro) else { throw EncodeError("the result is not playable audio") }
            r.add(ro)
            guard r.startReading() else { throw EncodeError("the result is not playable audio") }
            var frames = 0
            while let b = ro.copyNextSampleBuffer() { frames += CMSampleBufferGetNumSamples(b) }
            guard r.status == .completed, frames > 0 else { throw EncodeError("the result does not decode completely") }
        }
    }
}

/// The few words of the result line that come from the engine (the CLI prints them too).
enum L10 {
    static let es = (ProcessInfo.processInfo.environment["FEATHERPIX_LANG"] ?? Locale.preferredLanguages.first ?? "en").hasPrefix("es")
    static var levelKept: String { es ? "volumen original" : "original level" }
    static var silentNotNormalized: String { es ? "casi silencio: sin normalizar" : "near silence: not normalised" }
    static var tooShort: String { es ? "demasiado corto para medir el volumen" : "too short to measure loudness" }
    static var lossless: String { es ? "sin pérdida" : "lossless" }
    static var stereo: String { es ? "estéreo" : "stereo" }
}
