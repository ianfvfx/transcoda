import Foundation

let ffmpegPath  = "/Applications/ffmpeg"
let ffprobePath = "/Applications/ffprobe"

// External, like ffmpeg/ffprobe — a dedicated Python virtual environment set
// up once per user account (WhisperSetup offers to do it in-app the first time
// Transcribe SRTs is used), keeping faster-whisper/ctranslate2 fully isolated
// from whatever else is on the machine's Python installation.
let transcribePythonPath = NSHomeDirectory() + "/Library/Application Support/Transcoda/whisper-env/bin/python3"

// Bundled inside the app itself (unlike the Python environment) since it's a
// small, dependency-free script with no external state — always ships in
// sync with the app version rather than needing separate deployment.
let transcribeScriptPath: String? = Bundle.main.path(forResource: "transcribeSRTs", ofType: "py")

enum PresetConfig {

    // MARK: - ffprobe helper

    private static func runProbe(_ args: [String]) -> String? {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: ffprobePath)
        probe.arguments = args
        let pipe = Pipe()
        probe.standardOutput = pipe
        probe.standardError  = Pipe()
        try? probe.run()
        probe.waitUntilExit()
        // Only the first non-empty line: every caller wants a single value for
        // the first video stream. Newer ffprobe builds list a stream a second
        // time when it belongs to a stream group (e.g. a QuickTime with a
        // timecode "Track Reference"), so the raw output can be "progressive\n
        // progressive" — which must still read as "progressive".
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        return out
    }

    // MARK: - Field-order detection
    static func isProgressive(_ inputURL: URL) -> Bool {
        runProbe([
            "-v", "error", "-select_streams", "v:0",
            "-show_entries", "stream=field_order",
            "-of", "default=nokey=1:noprint_wrappers=1",
            inputURL.path
        ]) == "progressive"
    }

    // MARK: - Duration detection
    static func duration(_ inputURL: URL) -> Double {
        let out = runProbe([
            "-v", "error", "-show_entries", "format=duration",
            "-of", "default=nokey=1:noprint_wrappers=1",
            inputURL.path
        ])
        return out.flatMap(Double.init) ?? 0
    }

    // MARK: - Trim-adjusted duration
    //
    // When a structured preset has a valid Trim Start value, the real encoded
    // output is that many seconds shorter than the source (an -ss seek before
    // -i). Progress reporting needs the trimmed duration, not the source
    // duration, or it never reaches 100%.
    static func effectiveDuration(for preset: Preset, sourceDuration: Double) -> Double {
        guard let trim = trimStartValue(for: preset) else { return sourceDuration }
        return max(sourceDuration - trim, 0.1)
    }

    // Parses a structured preset's trimStartSeconds field — nil if blank, not a
    // number, or not positive (no trim).
    private static func trimStartValue(for preset: Preset) -> Double? {
        guard case .structured(let settings) = preset.kind else { return nil }
        let trimmed = settings.trimStartSeconds.trimmingCharacters(in: .whitespaces)
        guard let value = Double(trimmed), value > 0 else { return nil }
        return value
    }

    // MARK: - Timecode shift for Trim Start
    //
    // Without this, ffmpeg's mov/mxf muxers carry the SOURCE's original starting
    // timecode straight through unchanged even when -ss trims seconds off the
    // front — so a file starting at 09:59:50:00, trimmed by 10s, would still
    // read 09:59:50:00 instead of the correct 10:00:00:00. This reads the
    // source's embedded start timecode and frame rate via ffprobe and shifts it
    // forward by the trimmed duration.
    //
    // Only handles non-drop-frame timecode (":" frame separator). Drop-frame
    // (";" separator — an NTSC-only convention) is left unshifted rather than
    // risk an incorrect drop-frame calculation; every built-in preset here is a
    // UK/PAL broadcast delivery spec, where drop-frame essentially doesn't occur.
    private static func shiftedTimecode(inputURL: URL, trimSeconds: Double, framerateOverride: String?) -> String? {
        guard let sourceTC = probeTimecode(inputURL), !sourceTC.contains(";") else { return nil }
        let parts = sourceTC.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 4 else { return nil }

        let fps: Double
        if let framerateOverride, let v = Double(framerateOverride) {
            fps = v
        } else if let probed = probeFrameRate(inputURL) {
            fps = probed
        } else {
            return nil
        }
        let frRound = Int(fps.rounded())
        guard frRound > 0 else { return nil }

        let (h, m, s, f) = (parts[0], parts[1], parts[2], parts[3])
        let startFrames = ((h * 3600 + m * 60 + s) * frRound) + f
        let shiftFrames = Int((trimSeconds * Double(frRound)).rounded())
        let totalFrames = startFrames + shiftFrames

        let newF = totalFrames % frRound
        let totalSeconds = totalFrames / frRound
        let newS = totalSeconds % 60
        let newM = (totalSeconds / 60) % 60
        let newH = (totalSeconds / 3600) % 24

        return String(format: "%02d:%02d:%02d:%02d", newH, newM, newS, newF)
    }

    private static func probeTimecode(_ inputURL: URL) -> String? {
        if let tc = runProbe([
            "-v", "error", "-select_streams", "v:0",
            "-show_entries", "stream_tags=timecode",
            "-of", "default=nokey=1:noprint_wrappers=1",
            inputURL.path
        ]) { return tc }

        return runProbe([
            "-v", "error", "-show_entries", "format_tags=timecode",
            "-of", "default=nokey=1:noprint_wrappers=1",
            inputURL.path
        ])
    }

    private static func probeFrameRate(_ inputURL: URL) -> Double? {
        guard let raw = runProbe([
            "-v", "error", "-select_streams", "v:0",
            "-show_entries", "stream=r_frame_rate",
            "-of", "default=nokey=1:noprint_wrappers=1",
            inputURL.path
        ]) else { return nil }

        let comps = raw.split(separator: "/").compactMap { Double($0) }
        if comps.count == 2, comps[1] != 0 { return comps[0] / comps[1] }
        if comps.count == 1 { return comps[0] }
        return nil
    }

    // Blank Bitrate field falls back to the same default shown as its
    // placeholder (StructuredSettings.defaultH264BitrateMbps) — this is a real
    // fallback used in the actual ffmpeg command, not just cosmetic hint text.
    private static func effectiveBitrateMbps(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? StructuredSettings.defaultH264BitrateMbps : trimmed
    }

    // nil unless both customWidth/customHeight are valid positive integers —
    // evenness is a UI-level validation concern (ContentView.optionsValid),
    // not enforced here, matching how bitrate/max-size validation is split
    // between mechanical arg-building (this file) and gating (ContentView).
    private static func customResolutionValue(_ settings: StructuredSettings) -> String? {
        let w = settings.customWidth.trimmingCharacters(in: .whitespaces)
        let h = settings.customHeight.trimmingCharacters(in: .whitespaces)
        guard let wi = Int(w), let hi = Int(h), wi > 0, hi > 0 else { return nil }
        return "\(wi)x\(hi)"
    }

    // nil unless customFramerate is a valid positive number. Unlike width/
    // height, decimals are meaningful here (23.976, 29.97) so the raw typed
    // string is passed straight through rather than reformatted.
    private static func customFramerateValue(_ settings: StructuredSettings) -> String? {
        let fr = settings.customFramerate.trimmingCharacters(in: .whitespaces)
        guard let v = Double(fr), v > 0 else { return nil }
        return fr
    }

    // Shared by estimatedOutputBytes and calculatedBitrateMbps so the audio
    // portion of the size budget is computed identically in both directions.
    private static func audioBitsPerSecond(for settings: StructuredSettings) -> Double {
        guard !settings.muted else { return 0 }
        switch settings.audioCodec {
        case .aac:
            return (Double(settings.audioBitrate.rawValue) ?? 0) * 1000
        case .pcm:
            // Matches AudioCodec.pcm's hardcoded pcm_s24le, stereo.
            let sampleRate = Double(settings.audioSampleRate.rawValue) ?? 48000
            return sampleRate * 24 * 2
        }
    }

    // -an strips audio entirely instead of the usual -c:a/-b:a/-ar/-ac flags.
    private static func audioArguments(for settings: StructuredSettings) -> [String] {
        guard !settings.muted else { return ["-an"] }
        switch settings.codecFamily {
        case .h264Mp4:
            var args = ["-c:a", settings.audioCodec.ffmpegValue]
            if settings.audioCodec.usesBitrate { args += ["-b:a", settings.audioBitrate.ffmpegValue] }
            args += ["-ac", "2", "-ar", settings.audioSampleRate.rawValue]
            return args
        case .proRes:
            return ["-c:a", settings.audioSampleSize.pcmCodec, "-ar", settings.audioSampleRate.rawValue, "-ac", "2"]
        }
    }

    // MARK: - Estimated output size
    //
    // Only meaningful for the H.264/MP4 structured family, since it's the one
    // preset shape using a constant target bitrate (-b:v/-maxrate/-bufsize all
    // equal) rather than a quality-based codec — size ≈ (video + audio bitrate)
    // × duration is a solid approximation there. Returns nil for anything else
    // (ProRes, advanced presets) where bitrate isn't a fixed target.
    static func estimatedOutputBytes(preset: Preset, sourceDurationSeconds: Double) -> Int64? {
        guard case .structured(let settings) = preset.kind, settings.codecFamily == .h264Mp4 else { return nil }
        guard let videoMbps = Double(effectiveBitrateMbps(settings.bitrateMbps)), videoMbps > 0 else { return nil }
        guard sourceDurationSeconds > 0 else { return nil }

        let duration = effectiveDuration(for: preset, sourceDuration: sourceDurationSeconds)
        let videoBitsPerSecond = videoMbps * 1_000_000
        let totalBitsPerSecond = videoBitsPerSecond + audioBitsPerSecond(for: settings)
        return Int64((totalBitsPerSecond * duration) / 8.0)
    }

    // MARK: - Max File Size → calculated bitrate
    //
    // The reverse of estimatedOutputBytes: given a target file size, solve for
    // the video bitrate that would produce it. A 2% margin keeps real output
    // safely under the target rather than exactly at it, absorbing container
    // overhead and any residual encoder rounding. `mbps` is floored to 2
    // decimal places — fine enough to distinguish values below 0.1 Mbps, not
    // just 1.0/0.1-style round numbers. No enforced floor beyond
    // `absoluteMinimumMbps` (a purely technical safety net so -b:v is never
    // zero/negative, which ffmpeg would reject outright) — a target size too
    // small for the file's length is still honored as calculated;
    // `belowRecommendedMinimum` just flags it so the UI can warn that quality
    // may suffer, rather than silently clamping.
    struct MaxSizeBitrateResult {
        let mbps: Double
        let belowRecommendedMinimum: Bool
    }

    private static let maxSizeMarginFactor = 0.98
    static let recommendedMinimumMbps = 1.0
    private static let absoluteMinimumMbps = 0.01

    static func calculatedBitrateMbps(settings: StructuredSettings, effectiveDurationSeconds: Double) -> MaxSizeBitrateResult? {
        let trimmed = settings.maxFileSizeMB.trimmingCharacters(in: .whitespaces)
        guard let maxSizeMB = Double(trimmed), maxSizeMB > 0, effectiveDurationSeconds > 0 else { return nil }

        let targetBytes = maxSizeMB * 1_000_000 * maxSizeMarginFactor
        let totalBitsPerSecond = (targetBytes * 8) / effectiveDurationSeconds
        let videoBitsPerSecond = totalBitsPerSecond - audioBitsPerSecond(for: settings)
        let rawMbps = videoBitsPerSecond / 1_000_000
        let flooredMbps = (rawMbps * 100).rounded(.down) / 100

        let mbps = max(flooredMbps, absoluteMinimumMbps)
        return MaxSizeBitrateResult(mbps: mbps, belowRecommendedMinimum: mbps < recommendedMinimumMbps)
    }

    // Substitutes a per-file calculated bitrate into a copy of `preset` when
    // Max File Size is active, using `sourceDurationSeconds` (that specific
    // file's own duration) — this is what makes files of different lengths in
    // the same queue each get an independently correct bitrate. Returns
    // `preset` unchanged for anything Max File Size doesn't apply to (ProRes,
    // advanced presets, blank Max Size field, or an unknown duration).
    static func effectivePreset(for preset: Preset, sourceDurationSeconds: Double?) -> Preset {
        guard case .structured(var settings) = preset.kind, settings.codecFamily == .h264Mp4 else { return preset }
        guard !settings.maxFileSizeMB.trimmingCharacters(in: .whitespaces).isEmpty else { return preset }
        guard let sourceDurationSeconds else { return preset }

        let effectiveDur = effectiveDuration(for: preset, sourceDuration: sourceDurationSeconds)
        guard let result = calculatedBitrateMbps(settings: settings, effectiveDurationSeconds: effectiveDur) else { return preset }

        settings.bitrateMbps = String(format: "%.2f", result.mbps)
        var newPreset = preset
        newPreset.kind = .structured(settings)
        return newPreset
    }

    // MARK: - GIF
    //
    // One attempt of the GIF encode. Frame rate is deliberately never touched
    // (no fps filter — the gif muxer keeps the source's timing, verified
    // frame-for-frame), the palette is always a full 256 colours built from
    // the whole clip, and the width is the ONLY thing EncodingQueue.encodeGIF
    // varies between attempts. `maxWidth` nil means "show a placeholder" for
    // the preview string. min(W,iw) means a source narrower than W is never
    // upscaled; -2 keeps the aspect ratio (height rounded to even). The
    // expression is single-quoted because its comma would otherwise be read
    // as a filter separator.
    //
    // `squarePixelCorrection` first widens anamorphic sources (non-square
    // pixels, e.g. 720x576 16:9) to their true display shape, since GIF can't
    // carry a pixel aspect ratio and would otherwise play back squashed.
    static func gifArguments(input: String, output: String, maxWidth: Int?, squarePixelCorrection: Bool, reportProgress: Bool = true) -> [String] {
        let width = maxWidth.map(String.init) ?? "<width>"
        let sarStep = squarePixelCorrection ? "scale=trunc(iw*sar/2)*2:ih,setsar=1," : ""
        let filter = sarStep
            + "scale='min(\(width),iw)':-2:flags=lanczos,"
            + "split[a][b];[a]palettegen=max_colors=256:stats_mode=diff[p];"
            + "[b][p]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle"
        var args = ["-y", "-i", input, "-an", "-vf", filter, "-loop", "0", "-f", "gif"]
        if reportProgress { args += ["-progress", "pipe:1"] }
        args.append(output)
        return args
    }

    // The GIF must finish this far BELOW the stated Max File Size, so the
    // result always clears a limit that's counted slightly differently
    // elsewhere (uploader/platform rounding, MB vs MiB).
    static let gifSizeMarginMB = 0.1

    // Decimal MB (1 MB = 1,000,000 bytes), matching Max File Size on the
    // H.264 preset and Finder's own file sizes. Returns the EFFECTIVE cap in
    // bytes — the stated size minus gifSizeMarginMB — checked against the
    // real measured file size. nil unless the field is a valid number big
    // enough to leave a positive cap after the margin.
    static func gifMaxBytes(_ maxFileSizeMB: String) -> Int64? {
        let trimmed = maxFileSizeMB.trimmingCharacters(in: .whitespaces)
        guard let mb = Double(trimmed), mb > gifSizeMarginMB else { return nil }
        return Int64((mb - gifSizeMarginMB) * 1_000_000)
    }

    struct VideoGeometry {
        let width: Int
        let height: Int
        // Display shape correction: sample aspect ratio as a single number
        // (1.0 for square pixels, or when unknown).
        let sar: Double
        var needsSquarePixelCorrection: Bool { abs(sar - 1.0) > 0.001 }
        // Width the picture actually shows at, accounting for non-square pixels.
        var displayWidth: Int { max(2, Int((Double(width) * sar).rounded())) }
    }

    static func videoGeometry(_ url: URL) -> VideoGeometry? {
        guard let raw = runProbe([
            "-v", "error", "-select_streams", "v:0",
            "-show_entries", "stream=width,height,sample_aspect_ratio",
            "-of", "csv=p=0",
            url.path
        ]) else { return nil }

        let parts = raw.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 else { return nil }

        var sar = 1.0
        if parts.count >= 3 {
            let ratio = parts[2].split(separator: ":").compactMap { Double($0) }
            if ratio.count == 2, ratio[0] > 0, ratio[1] > 0 { sar = ratio[0] / ratio[1] }
        }
        return VideoGeometry(width: w, height: h, sar: sar)
    }

    // MARK: - Unified argument builder
    //
    // Single source of truth used both for the real ffmpeg invocation (EncodingQueue)
    // and the "FFmpeg Parameters" preview string (EncodeOptionsView) — avoids the two
    // near-duplicate switch statements the old arguments(for:)/previewArguments(...)
    // pair required.
    //
    // `inputURL` is the real source file, used only to resolve `.autoDetect` scan via
    // ffprobe. Pass nil for preview/display purposes (no real file to probe yet) —
    // `.autoDetect` is then treated as non-interlaced for display only.

    static func arguments(preset: Preset, inputURL: URL?, input: String, output: String, soundlayAudioURL: URL? = nil, commandOverride: String? = nil) -> [String] {
        switch preset.kind {
        case .structured(let settings):
            // A hand-edited command (see commandTemplate) replaces the generated
            // one for real encodes; the per-file placeholders in it are resolved
            // against this specific file.
            if let commandOverride, let inputURL {
                return resolveCommandOverride(commandOverride, settings: settings, inputURL: inputURL, input: input, output: output, soundlayAudioURL: soundlayAudioURL)
            }
            return structuredArguments(settings: settings, inputURL: inputURL, input: input, output: output, soundlayAudioURL: soundlayAudioURL)
        case .advanced(let rawTemplate):
            return tokenize(rawTemplate, input: input, output: output)
        case .gif:
            // Preview only ("FFmpeg Parameters" box) — the real encode calls
            // gifArguments directly with each attempt's actual width.
            return gifArguments(input: input, output: output, maxWidth: nil, squarePixelCorrection: false, reportProgress: false)
        case .transcribe, .vidchecker, .autoFrameIO:
            // Never actually invoked in practice — EncodingQueue and
            // previewString both branch on preset.kind before reaching here,
            // since neither a transcribe, VidChecker, nor AutoFrameIO job
            // runs ffmpeg through this path (AutoFrameIO uses its own fixed
            // encode spec — see AutoFrameIOConstants). Present only so this
            // switch stays exhaustive.
            return []
        }
    }

    // Args passed to the Python interpreter (transcribePythonPath) when
    // running the bundled transcribeSRTs.py: script path, then input, then
    // output. Empty if the script wasn't found in the app bundle.
    static func transcribeArguments(input: String, output: String) -> [String] {
        guard let scriptPath = transcribeScriptPath else { return [] }
        return [scriptPath, input, output]
    }

    static func previewString(for preset: Preset, soundlayAudioURL: URL? = nil) -> String {
        if case .transcribe = preset.kind {
            let args = transcribeArguments(input: "<input>", output: "<output>.srt")
            guard !args.isEmpty else { return "transcribeSRTs.py not found in app bundle" }
            return ([transcribePythonPath] + args).joined(separator: " ")
        }
        let args = arguments(preset: preset, inputURL: nil, input: "<input>", output: "<output>.\(preset.outputExtension)", soundlayAudioURL: soundlayAudioURL)
        return "ffmpeg " + args.joined(separator: " ")
    }

    private static func isInterlaced(settings: StructuredSettings, inputURL: URL?) -> Bool {
        switch settings.scan {
        case .interlacedTFF: return true
        case .progressive:   return false
        case .autoDetect:    return inputURL.map { !isProgressive($0) } ?? false
        }
    }

    // `templateMode` builds the editable command shown for "Edit": the values
    // that differ per file (filter chain, scan flags, bitrate, shifted
    // timecode, Soundlay mapping) appear as {placeholders} instead of values,
    // and -progress is left out (resolveCommandOverride adds it back).
    private static func structuredArguments(settings: StructuredSettings, inputURL: URL?, input: String, output: String, soundlayAudioURL: URL? = nil, templateMode: Bool = false) -> [String] {
        let interlaced = isInterlaced(settings: settings, inputURL: inputURL)

        var args = ["-y"]
        let trimmedStart = settings.trimStartSeconds.trimmingCharacters(in: .whitespaces)
        let trimValue = Double(trimmedStart)
        if let trimValue, trimValue > 0 { args += ["-ss", trimmedStart] }
        args += ["-i", input]

        // Soundlay's audio file is a second input — trimmed identically to the
        // video (same -ss) on the assumption its own timeline matches the
        // UNTRIMMED video, so both stay in sync after trimming.
        if let soundlayAudioURL {
            if let trimValue, trimValue > 0 { args += ["-ss", trimmedStart] }
            args += ["-i", soundlayAudioURL.path]
        }

        // Explicit video mapping is required whenever there's more than one
        // input to disambiguate (soundlay) or the timecode track is being
        // dropped — by default ffmpeg's mov/mxf muxers regenerate a tmcd
        // track from the source video stream's own "timecode" metadata tag
        // even if that data stream itself isn't copied, so the tag itself has
        // to be cleared too (confirmed by direct testing; -map_metadata -1
        // alone works but wipes every other metadata tag along with it, not
        // just the timecode).
        let needsExplicitMapping = soundlayAudioURL != nil || !settings.includeTimecodeTrack
        if needsExplicitMapping {
            args += ["-map", "0:v:0"]
            if !settings.includeTimecodeTrack {
                args += ["-map_metadata:s:v:0", "-1:s:v:0"]
            }
        }

        let vfChain = vfFilterChain(settings: settings, interlaced: interlaced)
        if templateMode {
            args += ["-vf", "{vf}", "{scan_flags}"]
        } else {
            if !vfChain.isEmpty { args += ["-vf", vfChain] }
            if interlaced { args += ["-flags", "+ildct+ilme"] }
        }
        let effectiveFramerate = customFramerateValue(settings) ?? settings.framerate.ffmpegValue
        if let fr = effectiveFramerate { args += ["-r", fr] }

        // Which physical stream actually becomes "the audio" — orthogonal to
        // audioArguments(for:) below, which only picks codec/bitrate/etc. and
        // knows nothing about where the samples come from.
        if let soundlayAudioURL {
            args += templateMode ? ["{soundlay_map}"] : soundlayFilterAndMapArguments(soundlayAudioURL: soundlayAudioURL, inputURL: inputURL)
        } else if needsExplicitMapping, !settings.muted {
            // Timecode-off only, no soundlay — map the source's own audio
            // explicitly (mirrors the video map above); "?" tolerates a
            // source with no audio stream at all.
            args += ["-map", "0:a:0?"]
        }

        switch settings.codecFamily {
        case .h264Mp4:
            // Software libx264. -b:v/-maxrate/-bufsize alone only set a target
            // AVERAGE and a peak cap (VBV model) — x264's single-pass rate control
            // still lets the real output average drift below that target for
            // easy-to-compress content, since nothing forces it to pad up to the
            // requested rate. -x264-params nal-hrd=cbr is what actually asks x264
            // for HRD-compliant constant bitrate (padding the bitstream as needed
            // to hit the target exactly); force-cfr=1 keeps frame timing perfectly
            // regular, which true CBR's padding model assumes.
            // -preset veryfast trades some compression efficiency for much faster
            // encodes than the unset default ("medium").
            //
            // When Max File Size is active, the real per-file bitrate is only
            // known once a specific file's duration is available — EncodingQueue
            // substitutes the calculated value into bitrateMbps before stamping
            // a job (see PresetConfig.effectivePreset), so by the time a REAL
            // encode reaches here, bitrateMbps already holds that number. Only
            // the preview (inputURL == nil, no specific file in play) needs the
            // placeholder.
            let isMaxSizePreview = inputURL == nil && !settings.maxFileSizeMB.trimmingCharacters(in: .whitespaces).isEmpty
            let br = templateMode ? "{bitrate}" : (isMaxSizePreview ? "<calculated>" : effectiveBitrateMbps(settings.bitrateMbps) + "M")
            args += [
                "-c:v", "libx264", "-preset", "veryfast", "-profile:v", "high", "-level:v", "4.1",
                "-b:v", br, "-maxrate", br, "-bufsize", br,
                "-x264-params", "nal-hrd=cbr:force-cfr=1",
                "-g", "25", "-keyint_min", "30", "-pix_fmt", "yuv420p",
                "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709",
                "-movflags", "+faststart",
            ]
            args += audioArguments(for: settings)

        case .proRes:
            args += [
                "-c:v", "prores_ks",
                "-profile:v", settings.proResCodec.profileIndex,
                "-pix_fmt", settings.proResCodec.pixFmt,
                "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709",
            ]
            args += audioArguments(for: settings)
            args += ["-f", "mov"]
        }

        if templateMode {
            if settings.includeTimecodeTrack, let trimValue, trimValue > 0 { args.append("{timecode}") }
            args.append(output)
            return args
        }

        if settings.includeTimecodeTrack, let trimValue, trimValue > 0, let inputURL {
            if let newTC = shiftedTimecode(inputURL: inputURL, trimSeconds: trimValue, framerateOverride: effectiveFramerate) {
                args += ["-timecode", newTC]
            }
        }

        args += ["-progress", "pipe:1", output]
        return args
    }

    // The -vf chain for one file: field-order tag (interlaced only), then
    // scale + setsar when a resolution is set. Empty when nothing applies.
    private static func vfFilterChain(settings: StructuredSettings, interlaced: Bool) -> String {
        var vfFilters = [String]()
        if interlaced { vfFilters.append("setfield=tff") }
        if let res = customResolutionValue(settings) ?? settings.resolution.ffmpegValue {
            vfFilters.append("scale=\(res)")
            // Without this, the output can carry over aspect-ratio metadata
            // from the source that no longer matches the new pixel dimensions
            // (e.g. scaling 1920x1080 -> 1920x540 but the file still reports
            // a 16:9 display aspect ratio instead of the correct 32:9) —
            // setsar=1 forces square pixels so DAR is derived from the actual
            // output dimensions instead.
            vfFilters.append("setsar=1")
        }
        return vfFilters.joined(separator: ",")
    }

    // MARK: - Editable command (per-file placeholders)
    //
    // "Edit" on the FFmpeg Parameters box starts from this text. Everything in
    // it is literal except the placeholders, which are filled in separately for
    // each file at encode time (see resolveCommandOverride):
    //   {input} {output}  that file's paths
    //   {bitrate}         e.g. 18M — fixed, or calculated from Max File Size
    //   {vf}              that file's -vf chain (empty → the whole -vf is dropped)
    //   {scan_flags}      -flags +ildct+ilme for an interlaced file, else nothing
    //   {timecode}        the shifted -timecode when Trim Start is used, else nothing
    //   {soundlay_map}    Soundlay's end-aligned audio mapping
    // nil for anything that isn't a structured preset.
    static func commandTemplate(for preset: Preset, soundlayAudioURL: URL? = nil) -> String? {
        guard case .structured(let settings) = preset.kind else { return nil }
        let args = structuredArguments(settings: settings, inputURL: nil, input: "{input}", output: "{output}", soundlayAudioURL: soundlayAudioURL, templateMode: true)
        return args.map { arg in
            arg.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" }) ? "\"\(arg)\"" : arg
        }.joined(separator: " ")
    }

    // Quote-aware split (single or double quotes). Curly quotes and em dashes
    // that macOS text substitution may have typed are put back to plain ones.
    static func splitCommand(_ text: String) -> [String] {
        let plain = text
            .replacingOccurrences(of: "\u{201C}", with: "\"").replacingOccurrences(of: "\u{201D}", with: "\"")
            .replacingOccurrences(of: "\u{2018}", with: "'").replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2014}", with: "--")
        var tokens = [String]()
        var current = ""
        var quote: Character?
        var inToken = false
        for ch in plain {
            if let q = quote {
                if ch == q { quote = nil } else { current.append(ch) }
            } else if ch == "\"" || ch == "'" {
                quote = ch
                inToken = true
            } else if ch.isWhitespace {
                if inToken { tokens.append(current); current = ""; inToken = false }
            } else {
                current.append(ch)
                inToken = true
            }
        }
        if inToken { tokens.append(current) }
        return tokens.filter { $0 != "\\" }   // line-continuation backslashes
    }

    // Turns an edited command into ffmpeg arguments for one specific file.
    private static func resolveCommandOverride(_ template: String, settings: StructuredSettings, inputURL: URL, input: String, output: String, soundlayAudioURL: URL?) -> [String] {
        let interlaced = isInterlaced(settings: settings, inputURL: inputURL)
        let vf = vfFilterChain(settings: settings, interlaced: interlaced)
        let scanFlags = interlaced ? ["-flags", "+ildct+ilme"] : []
        let bitrate = effectiveBitrateMbps(settings.bitrateMbps) + "M"

        var timecode = [String]()
        if settings.includeTimecodeTrack,
           let trim = Double(settings.trimStartSeconds.trimmingCharacters(in: .whitespaces)), trim > 0,
           let tc = shiftedTimecode(inputURL: inputURL, trimSeconds: trim, framerateOverride: customFramerateValue(settings) ?? settings.framerate.ffmpegValue) {
            timecode = ["-timecode", tc]
        }
        let soundlayMap = soundlayAudioURL.map { soundlayFilterAndMapArguments(soundlayAudioURL: $0, inputURL: inputURL) } ?? []

        let tokens = splitCommand(template)
        var out = [String]()
        for token in tokens {
            switch token {
            case "{scan_flags}":   out += scanFlags
            case "{timecode}":     out += timecode
            case "{soundlay_map}": out += soundlayMap
            default:
                var t = token
                    .replacingOccurrences(of: "{input}", with: input)
                    .replacingOccurrences(of: "{output}", with: output)
                    .replacingOccurrences(of: "{bitrate}", with: bitrate)
                if token.contains("{vf}") {
                    t = t.replacingOccurrences(of: "{vf}", with: vf)
                    while t.contains(",,") { t = t.replacingOccurrences(of: ",,", with: ",") }
                    t = t.trimmingCharacters(in: CharacterSet(charactersIn: ","))
                    // Nothing left for the flag to apply to (e.g. -vf {vf} on a
                    // progressive file with no resize) — drop the flag too.
                    if t.isEmpty, let last = out.last, last.hasPrefix("-") {
                        out.removeLast()
                        continue
                    }
                }
                out.append(t)
            }
        }
        // Progress reporting drives the progress bar; it's a global option, so
        // it can go first whatever the user's text looks like.
        if !out.contains("-progress") { out = ["-progress", "pipe:1"] + out }
        return out
    }

    // MARK: - Soundlay audio mapping
    //
    // Confirmed by direct testing: ffmpeg's adelay (pad silence onto the
    // front) and atrim+asetpts (cut the front off) filters correctly
    // end-align a shorter/longer audio file against the video's own length —
    // both verified to produce matching stream durations. A ~50ms difference
    // is treated as "matching" (encoder/container rounding noise, not a real
    // mismatch worth padding/trimming for).
    private static let soundlayMatchToleranceSeconds = 0.05

    private static func soundlayFilterAndMapArguments(soundlayAudioURL: URL, inputURL: URL?) -> [String] {
        // Preview only (no real files to measure) — shown for display, not
        // valid ffmpeg syntax, matching Max File Size's "<calculated>" preview.
        guard let inputURL else {
            return ["-filter_complex", "[1:a]<end-aligned to video length>[aout]", "-map", "[aout]"]
        }

        let videoDuration = duration(inputURL)
        let audioDuration = duration(soundlayAudioURL)
        let diff = videoDuration - audioDuration

        if abs(diff) < soundlayMatchToleranceSeconds {
            return ["-map", "1:a:0"]
        } else if diff > 0 {
            // Audio shorter than video — pad silence onto its front so it
            // ends exactly when the video does (e.g. video has a pre-roll
            // the audio doesn't cover).
            let delayMs = Int((diff * 1000).rounded())
            return ["-filter_complex", "[1:a]adelay=\(delayMs):all=1[aout]", "-map", "[aout]"]
        } else {
            // Audio longer than video — trim the excess off its front so
            // what remains still ends when the video does.
            let trimStart = -diff
            return ["-filter_complex", "[1:a]atrim=start=\(trimStart),asetpts=PTS-STARTPTS[aout]", "-map", "[aout]"]
        }
    }

    // MARK: - Raw-template tokenizer (advanced presets)
    //
    // Simple whitespace split — safe for every current built-in template since none
    // of their fixed argument values contain an embedded space. A future advanced
    // preset that needs a space inside a single argument (e.g. a quoted filter
    // description) would need a smarter, quote-aware tokenizer than this.

    private static func tokenize(_ template: String, input: String, output: String) -> [String] {
        template
            .split(whereSeparator: { $0.isWhitespace })
            .map { token -> String in
                switch token {
                case "{input}":  return input
                case "{output}": return output
                default:         return String(token)
                }
            }
    }
}
