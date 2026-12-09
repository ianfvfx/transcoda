import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var queue         = EncodingQueue()
    @StateObject private var presetStore   = PresetStore.shared
    @ObservedObject private var whisperSetup = WhisperSetup.shared
    @EnvironmentObject private var launchURLs: LaunchURLs

    // The in-session, editable working copy. Selecting a preset (including
    // reselecting the current one) always reloads a fresh canonical copy from
    // presetStore, discarding any unsaved edits — see EncodeOptionsView.
    @State private var workingPreset: Preset   = BuiltInPresets.mp4
    // Downloads is the default output location for every preset — Same as
    // Source needs an explicit opt-in via the Output section's toggles.
    @State private var useCustomOutput: Bool   = true
    @State private var outputDirectory: URL?   = EncodeOptionsView.downloadsURL
    @State private var outputFileName: String  = ""
    @State private var outputSuffix: String    = ""
    @State private var isDropTargeted: Bool     = false

    // Frame.io upload — unpersisted, like every other session setting above;
    // resets to off on every launch and on resetAll().
    @State private var frameIOProject: FrameIOProjectOption? = nil

    // Soundlay — also unpersisted (a specific audio file is a one-off choice,
    // not a reusable preset setting; see EncodingJob.soundlayAudioURL).
    // soundlayAudioDuration is probed by EncodeOptionsView right after a file
    // is picked, since only ContentView has the queued job's own duration to
    // compare it against.
    @State private var soundlayEnabled: Bool = false
    // Hand-edited ffmpeg command for this session (nil = use the settings).
    // Cleared when the preset changes — see EncodeOptionsView.
    @State private var commandOverride: String? = nil
    @State private var soundlayAudioURL: URL? = nil
    @State private var soundlayAudioDuration: Double? = nil

    // AutoFrameIO — unpersisted session config, single active watch at a
    // time. autoFrameIOWatcher/Session are only non-nil while active; both
    // are torn down (and monitoring stops) on Deactivate or on quit.
    @State private var autoFrameIOWatchPath: URL? = nil
    @State private var autoFrameIOProject: FrameIOProjectOption? = nil
    @State private var autoFrameIOEmails: String = ""
    @State private var autoFrameIORunForHours: String = ""
    @State private var autoFrameIOActive: Bool = false
    @State private var autoFrameIOStatusLines: [String] = []
    // Only one file encodes at a time (the session is strictly serial), so a
    // single progress bar suffices. Progress stays nil (indeterminate bar)
    // until the first ffmpeg progress update, or throughout if the source's
    // duration couldn't be probed.
    @State private var autoFrameIOEncodingFilename: String? = nil
    @State private var autoFrameIOEncodeProgress: Double? = nil
    @State private var autoFrameIOWatcher: AutoFrameIOWatcher? = nil
    @State private var autoFrameIOSession: AutoFrameIOSession? = nil
    @State private var autoFrameIORunForTimer: Timer? = nil

    private var canStart: Bool {
        !queue.isRunning &&
        !queue.jobs.isEmpty &&
        queue.jobs.contains(where: { $0.status == .waiting }) &&
        optionsValid &&
        collidingJobs.isEmpty &&
        pendingDurationJobs.isEmpty &&
        !soundlayTooManyJobs
    }

    // Soundlay only makes sense against a single file — a batch would mean
    // applying the same one audio file to every video in it.
    private var soundlayTooManyJobs: Bool {
        soundlayEnabled && queue.jobs.count > 1
    }

    // Just a warning, not blocking — PresetConfig end-aligns automatically
    // either way (see PresetConfig.soundlayFilterAndMapArguments).
    private var soundlayDurationMismatch: Bool {
        guard soundlayEnabled, queue.jobs.count == 1,
              let audioDuration = soundlayAudioDuration,
              let videoDuration = queue.jobs.first?.sourceDurationSeconds else { return false }
        return abs(videoDuration - audioDuration) > 0.05
    }

    private var isTranscribePreset: Bool {
        if case .transcribe = workingPreset.kind { return true }
        return false
    }

    private var isVidCheckerPreset: Bool {
        if case .vidchecker = workingPreset.kind { return true }
        return false
    }

    private var isAutoFrameIOPreset: Bool {
        if case .autoFrameIO = workingPreset.kind { return true }
        return false
    }

    // A bare username with no "@" is resolved to a Black Kite address, e.g.
    // "ian, tony@blackkitestudios.com" -> ["ian@blackkitestudios.com", "tony@blackkitestudios.com"].
    // Mirrored (preview-only) in EncodeOptionsView.autoFrameIOResolvedEmails.
    private var autoFrameIOEmailAddresses: [String] {
        autoFrameIOEmails
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { $0.contains("@") ? $0 : "\($0)@blackkitestudios.com" }
    }

    private var autoFrameIORunForHoursValue: Double? {
        let trimmed = autoFrameIORunForHours.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return Double(trimmed)
    }

    private var autoFrameIOCanActivate: Bool {
        guard !autoFrameIOActive,
              autoFrameIOWatchPath != nil,
              autoFrameIOProject != nil,
              !autoFrameIOEmailAddresses.isEmpty else { return false }
        let trimmed = autoFrameIORunForHours.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            guard let hours = Double(trimmed), hours > 0 else { return false }
        }
        return true
    }

    private var actionButtonLabel: String {
        if isVidCheckerPreset { return "Submit" }
        return isTranscribePreset ? "Transcribe" : "Encode"
    }

    private var optionsValid: Bool {
        // VidChecker has no output settings at all (they're hidden in the UI)
        // — the only requirement is that a template has actually been picked.
        if case .vidchecker(let templateId) = workingPreset.kind {
            return templateId != nil
        }
        // GIF's size cap is mandatory (it's the whole point of the preset) —
        // unlike H.264, there's no "blank means unused" fallback.
        if case .gif(let maxFileSizeMB) = workingPreset.kind {
            guard PresetConfig.gifMaxBytes(maxFileSizeMB) != nil else { return false }
        }
        if case .structured(let settings) = workingPreset.kind, settings.codecFamily == .h264Mp4 {
            let maxSize = settings.maxFileSizeMB.trimmingCharacters(in: .whitespaces)
            if !maxSize.isEmpty {
                // Max File Size active — it supersedes bitrateMbps entirely, so
                // only maxFileSizeMB itself needs to be a valid positive number.
                guard let v = Double(maxSize), v > 0 else { return false }
            } else {
                // Blank bitrate is fine — PresetConfig falls back to the default.
                // Anything entered must still be a valid positive number, though
                // (Double, not Int — fractional Mbps like 12.5 is valid ffmpeg
                // input and already flows through the actual encode/estimate
                // paths unchanged; this was the only place still Int-only).
                let trimmed = settings.bitrateMbps.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    guard let v = Double(trimmed), v > 0 else { return false }
                }
            }
        }
        if let commandOverride, case .structured = workingPreset.kind {
            guard commandOverride.contains("{input}"), commandOverride.contains("{output}") else { return false }
        }
        if customResolutionInvalid { return false }
        if customFramerateInvalid { return false }
        if useCustomOutput && outputDirectory == nil { return false }
        return true
    }

    // Custom Width/Height (shared by both codec families) must both be valid
    // positive EVEN integers — yuv420p chroma subsampling halves each
    // dimension, so an odd value fails the encode outright. Only checked when
    // at least one of the two fields is non-blank (i.e. custom mode is in use).
    private var customResolutionInvalid: Bool {
        guard case .structured(let settings) = workingPreset.kind else { return false }
        let w = settings.customWidth.trimmingCharacters(in: .whitespaces)
        let h = settings.customHeight.trimmingCharacters(in: .whitespaces)
        guard !w.isEmpty || !h.isEmpty else { return false }
        guard let wi = Int(w), let hi = Int(h), wi > 0, hi > 0, wi % 2 == 0, hi % 2 == 0 else { return true }
        return false
    }

    // Custom Frame Rate (shared by both codec families) just needs to be a
    // valid positive number — decimals like 23.976 are meaningful here, so
    // there's no even/odd constraint like Width/Height.
    private var customFramerateInvalid: Bool {
        guard case .structured(let settings) = workingPreset.kind else { return false }
        let fr = settings.customFramerate.trimmingCharacters(in: .whitespaces)
        guard !fr.isEmpty else { return false }
        guard let v = Double(fr), v > 0 else { return true }
        return false
    }

    private var maxSizeModeActive: Bool {
        if case .structured(let settings) = workingPreset.kind {
            return !settings.maxFileSizeMB.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return false
    }

    // Max File Size needs each file's own duration to calculate its bitrate —
    // ffprobe runs asynchronously right when a file is queued, so this can be
    // briefly non-empty for a file added moments ago. Encode waits it out
    // rather than risk stamping a job with the wrong (or no) bitrate.
    private var pendingDurationJobs: [EncodingJob] {
        guard maxSizeModeActive else { return [] }
        return queue.jobs.filter { $0.status == .waiting && $0.sourceDurationSeconds == nil }
    }

    // Waiting jobs whose calculated bitrate falls below the recommended
    // minimum — i.e. the target size is unrealistically small for that file's
    // length. Still honored as calculated, just flagged for a quality warning.
    private var belowMinimumBitrateJobs: [EncodingJob] {
        guard maxSizeModeActive, case .structured(let settings) = workingPreset.kind else { return [] }
        return queue.jobs.filter { job in
            guard job.status == .waiting, let duration = job.sourceDurationSeconds else { return false }
            let effectiveDur = PresetConfig.effectiveDuration(for: workingPreset, sourceDuration: duration)
            return PresetConfig.calculatedBitrateMbps(settings: settings, effectiveDurationSeconds: effectiveDur)?.belowRecommendedMinimum == true
        }
    }

    // Jobs whose resolved output path would equal their input path under the
    // currently-edited settings — e.g. no suffix/filename, same extension as
    // source, writing back into the source folder. Encoding into that path
    // would try to overwrite the input while ffmpeg is still reading it.
    private var collidingJobs: [EncodingJob] {
        guard !isVidCheckerPreset else { return [] }   // no output file at all for VidChecker jobs
        guard !useCustomOutput || outputDirectory != nil else { return [] }
        let outDir  = useCustomOutput ? outputDirectory : nil
        let name    = outputFileName.trimmingCharacters(in: .whitespaces)
        let suffix  = outputSuffix.trimmingCharacters(in: .whitespaces)
        return queue.jobs.filter { job in
            guard job.status == .waiting else { return false }
            let resolved = EncodingJob.resolvedOutputURL(
                inputURL: job.inputURL,
                preset: workingPreset,
                outputDirectory: outDir,
                customFileName: name,
                customSuffix: suffix,
                sourceRelativeDirectory: job.sourceRelativeDirectory
            )
            return resolved == job.inputURL
        }
    }

    // Live estimate under the currently-edited settings — only meaningful while
    // a job is still Waiting (job.preset isn't stamped with real settings until
    // encoding starts, and duration is fetched asynchronously when queued).
    private func estimatedOutputBytes(for job: EncodingJob) -> Int64? {
        guard job.status == .waiting, let duration = job.sourceDurationSeconds else { return nil }
        let effective = PresetConfig.effectivePreset(for: workingPreset, sourceDurationSeconds: duration)
        return PresetConfig.estimatedOutputBytes(preset: effective, sourceDurationSeconds: duration)
    }

    // Factored out so both branches of `body` below can use it without
    // repeating this long parameter list — only one branch is ever active.
    private var encodeOptionsViewInstance: some View {
        EncodeOptionsView(
            workingPreset: $workingPreset,
            presetStore: presetStore,
            useCustomOutput: $useCustomOutput,
            outputDirectory: $outputDirectory,
            outputFileName: $outputFileName,
            outputSuffix: $outputSuffix,
            frameIOProject: $frameIOProject,
            soundlayEnabled: $soundlayEnabled,
            soundlayAudioURL: $soundlayAudioURL,
            soundlayAudioDuration: $soundlayAudioDuration,
            commandOverride: $commandOverride,
            autoFrameIOWatchPath: $autoFrameIOWatchPath,
            autoFrameIOProject: $autoFrameIOProject,
            autoFrameIOEmails: $autoFrameIOEmails,
            autoFrameIORunForHours: $autoFrameIORunForHours,
            autoFrameIOActive: autoFrameIOActive,
            onReset: resetAll
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            if isAutoFrameIOPreset {
                // Not wrapped in a ScrollView, unlike the encode/queue layout
                // below — a ScrollView sizes its content to its own intrinsic
                // height and leaves any leftover space blank rather than
                // stretching a child to fill it, which is exactly why the
                // status box used to stop short of the window's bottom edge.
                // Outside a ScrollView, a plain VStack DOES hand out its
                // remaining space to a `.frame(maxHeight: .infinity)` child.
                VStack(spacing: 16) {
                    encodeOptionsViewInstance
                    autoFrameIOStatusBox
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(16)
            } else {
            ScrollView {
                VStack(spacing: 16) {
                    encodeOptionsViewInstance

                    GroupBox {
                        ZStack {
                            if queue.jobs.isEmpty {
                                emptyState
                            } else {
                                LazyVStack(spacing: 4) {
                                    ForEach(queue.jobs) { job in
                                        JobRowView(
                                            job: job,
                                            estimatedOutputBytes: estimatedOutputBytes(for: job),
                                            onRemove: { queue.remove(job) }
                                        )
                                    }
                                }
                            }

                            // Drop overlay
                            if isDropTargeted {
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                                    .background(Color.accentColor.opacity(0.06).clipShape(RoundedRectangle(cornerRadius: 8)))
                                    .overlay(
                                        VStack(spacing: 6) {
                                            Image(systemName: "plus.circle.fill")
                                                .font(.title)
                                                .foregroundColor(.accentColor)
                                            Text("Drop to add to queue")
                                                .font(.callout.weight(.medium))
                                                .foregroundColor(.accentColor)
                                        }
                                    )
                            }
                        }
                        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                            handleDrop(providers: providers)
                        }
                    } label: {
                        HStack {
                            Text("Queue").font(.headline)
                            Spacer()
                            if let frameIOURL = queue.lastFrameIOURL {
                                Button("Copy URL") { copyFrameIOURL(frameIOURL) }
                                    .buttonStyle(.plain)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .help("Copy the most recent Frame.io review link: \(frameIOURL)")
                            }
                            if !completedOutputFilenames.isEmpty {
                                Button("Copy filenames") { copyCompletedFilenames() }
                                    .buttonStyle(.plain)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if !queue.jobs.isEmpty {
                                Button("Clear completed") { queue.removeCompleted() }
                                    .buttonStyle(.plain)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .disabled(queue.isRunning)
                            }
                        }
                    }
                }
                .padding(16)
            }
            }

            if customResolutionInvalid {
                Divider()
                Label(
                    "Custom resolution needs valid Width and Height values, both even numbers.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(.horizontal, 20)
                .padding(.top, 8)
            }

            if customFramerateInvalid {
                Divider()
                Label(
                    "Custom frame rate needs a valid positive number.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(.horizontal, 20)
                .padding(.top, 8)
            }

            if !collidingJobs.isEmpty {
                Divider()
                Label(
                    "Output would overwrite \(collidingJobs.count) input file\(collidingJobs.count == 1 ? "" : "s") — add a suffix, filename, or choose a different output folder.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(.horizontal, 20)
                .padding(.top, 8)
            }

            if !pendingDurationJobs.isEmpty {
                Divider()
                Label(
                    "Waiting for file info on \(pendingDurationJobs.count) file\(pendingDurationJobs.count == 1 ? "" : "s") before Max File Size can calculate a bitrate…",
                    systemImage: "clock"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.top, 8)
            } else if !belowMinimumBitrateJobs.isEmpty {
                Divider()
                Label(
                    "\(belowMinimumBitrateJobs.count) file\(belowMinimumBitrateJobs.count == 1 ? "" : "s") require a bitrate below \(String(format: "%.1f", PresetConfig.recommendedMinimumMbps)) Mbps to hit this target — quality may suffer.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(.horizontal, 20)
                .padding(.top, 8)
            }

            if soundlayTooManyJobs {
                Divider()
                Label(
                    "Soundlay only supports a single file — remove extra files from the queue, or turn Soundlay off.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(.horizontal, 20)
                .padding(.top, 8)
            } else if soundlayDurationMismatch {
                Divider()
                Label(
                    "Soundlay audio duration doesn't match the video — audio will be aligned to end together.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(.horizontal, 20)
                .padding(.top, 8)
            }

            Divider()

            HStack(spacing: 10) {
                if isAutoFrameIOPreset {
                    Spacer()
                    Button(autoFrameIOActive ? "Deactivate" : "Activate") {
                        if autoFrameIOActive {
                            deactivateAutoFrameIO()
                        } else {
                            activateAutoFrameIO()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(autoFrameIOActive ? .red : .accentColor)
                    .disabled(!autoFrameIOActive && !autoFrameIOCanActivate)
                } else {
                    Button("Add Files…") { addFiles() }
                        .buttonStyle(.bordered)
                        .disabled(queue.isRunning)
                    Spacer()
                    if queue.isRunning {
                        Button("Cancel") { queue.cancel() }
                            .buttonStyle(.bordered)
                            .tint(.red)
                    } else {
                        Button(actionButtonLabel) { startEncoding() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canStart)
                            .keyboardShortcut(.return, modifiers: .command)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .frame(minWidth: 580, idealWidth: 700, minHeight: 480, idealHeight: 790)
        .onAppear {
            if !launchURLs.urls.isEmpty {
                enqueueURLs(launchURLs.urls)
                launchURLs.urls = []
            }
        }
        // Transcribe SRTs needs a one-time Python/Whisper setup — offer it as
        // soon as the preset is chosen (and again if Transcribe is pressed
        // without it; see startEncoding).
        .onChange(of: workingPreset.id) {
            if isTranscribePreset { _ = whisperSetup.ensureReady() }
        }
        .alert("Set up transcription?", isPresented: $whisperSetup.showPrompt) {
            Button("Set Up Now") { whisperSetup.beginSetup() }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Transcribe SRTs needs a one-time setup on this Mac: Transcoda installs a private Python environment with Whisper into ~/Library/Application Support/Transcoda. It takes a few minutes and needs an internet connection.")
        }
        .sheet(isPresented: $whisperSetup.showProgress) {
            WhisperSetupView(setup: whisperSetup)
        }
    }

    // MARK: - AutoFrameIO status

    private func formatElapsed(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return total >= 60 ? "\(total / 60)m \(total % 60)s" : "\(total)s"
    }

    private var autoFrameIOStatusBox: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if let encodingName = autoFrameIOEncodingFilename {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Encoding \(encodingName)")
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            if let progress = autoFrameIOEncodeProgress {
                                Text("\(Int(progress * 100))%")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let progress = autoFrameIOEncodeProgress {
                            ProgressView(value: progress)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                    Divider()
                }

                if autoFrameIOStatusLines.isEmpty {
                    Text("Not watching. Fill in the fields above and press Activate.")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.top, 30)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(autoFrameIOStatusLines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } label: {
            HStack {
                Circle()
                    .fill(autoFrameIOActive ? Color.green : Color.secondary)
                    .frame(width: 8, height: 8)
                Text(autoFrameIOActive ? "Watching" : "Activity").font(.headline)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
            Text("No files in queue")
                .foregroundStyle(.secondary)
            Text("Add files below, or right-click video files in Finder")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 30)
    }

    // MARK: - Actions

    private func addFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles           = true
        panel.canChooseDirectories     = true
        panel.allowsMultipleSelection  = true
        // Audio files are always accepted into the queue regardless of the
        // current preset — only submission time (EncodingQueue.encode) cares
        // whether the selected preset is Vidchecker.
        panel.allowedContentTypes      = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .audio]
        panel.prompt = "Add to Queue"
        if panel.runModal() == .OK { enqueueURLs(panel.urls) }
    }

    func enqueueURLs(_ urls: [URL]) {
        queue.add(urls: urls)
    }

    // Accepts both files and folders — EncodingQueue.add expands any folder into
    // the accepted files it contains (recursively), so a dropped folder just
    // needs to pass through here unfiltered.
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let accepted = EncodingQueue.videoExtensions.union(EncodingQueue.audioExtensions)
        var handled = false
        for provider in providers {
            provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                guard let data = item as? Data,
                      let url  = URL(dataRepresentation: data, relativeTo: nil) else { return }
                var isDirectory: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                guard exists, isDirectory.boolValue || accepted.contains(url.pathExtension.lowercased()) else { return }
                DispatchQueue.main.async {
                    self.enqueueURLs([url])
                }
            }
            handled = true
        }
        return handled
    }

    // Output filenames (not full paths), not source filenames — "encoded
    // files" means what was actually produced. Excludes VidChecker jobs,
    // which are also .complete but never produce a real output file.
    private var completedOutputFilenames: [String] {
        queue.jobs
            .filter { $0.status == .complete && !$0.isVidCheckerJob }
            .map { $0.outputURL.lastPathComponent }
    }

    private func copyFrameIOURL(_ url: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }

    private func copyCompletedFilenames() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(completedOutputFilenames.joined(separator: "\n"), forType: .string)
    }

    // Preset settings no longer need resetting here — reselecting a preset (or
    // the "Discard Edits" action in EncodeOptionsView) already reloads its
    // canonical stored settings. This just clears the queue and output naming.
    private func resetAll() {
        useCustomOutput   = true
        outputDirectory   = EncodeOptionsView.downloadsURL
        outputFileName    = ""
        outputSuffix      = ""
        frameIOProject    = nil
        soundlayEnabled   = false
        soundlayAudioURL  = nil
        soundlayAudioDuration = nil
        commandOverride   = nil
        queue.clear()

        // Never clear these while a watch is running — Activate keeps using
        // whatever config it captured, and blanking the (disabled) fields
        // out from under it would just be confusing to look at.
        if !autoFrameIOActive {
            autoFrameIOWatchPath = nil
            autoFrameIOProject = nil
            autoFrameIOEmails = ""
            autoFrameIORunForHours = ""
            autoFrameIOStatusLines = []
        }
    }

    // MARK: - AutoFrameIO

    private func activateAutoFrameIO() {
        guard let watchPath = autoFrameIOWatchPath, let project = autoFrameIOProject else { return }
        let addresses = autoFrameIOEmailAddresses

        let session = AutoFrameIOSession(config: AutoFrameIOSession.Config(
            watchRoot: watchPath,
            accountID: project.accountID,
            projectID: project.project.id,
            rootFolderID: project.project.rootFolderID,
            projectName: project.project.name,
            notifyAddresses: addresses
        ))
        session.onEvent = { event in
            DispatchQueue.main.async {
                switch event {
                case .encodeStarted(let filename):
                    autoFrameIOEncodingFilename = filename
                    autoFrameIOEncodeProgress = nil
                    autoFrameIOStatusLines.append("Encoding started: \(filename)")
                case .encodeProgress(let filename, let fraction):
                    if autoFrameIOEncodingFilename == filename { autoFrameIOEncodeProgress = fraction }
                case .sourceChanged(let filename):
                    if autoFrameIOEncodingFilename == filename {
                        autoFrameIOEncodingFilename = nil
                        autoFrameIOEncodeProgress = nil
                    }
                    autoFrameIOStatusLines.append("\(filename) changed while it was being encoded (still being written) — discarded, will re-process once it settles")
                case .encodeFinished(let filename, let seconds):
                    autoFrameIOEncodingFilename = nil
                    autoFrameIOEncodeProgress = nil
                    autoFrameIOStatusLines.append("Encoding finished: \(filename) (\(formatElapsed(seconds)))")
                case .uploaded(let filename, let destination):
                    autoFrameIOStatusLines.append("Uploaded \(filename) → \(destination)")
                case .shared(let folderName, let url):
                    autoFrameIOStatusLines.append("Shared '\(folderName)': \(url)")
                case .shareFailed(let folderName, let message):
                    autoFrameIOStatusLines.append("Could not create share for '\(folderName)': \(message)")
                case .emailSent(let folderName, let sentAddresses):
                    autoFrameIOStatusLines.append("Emailed '\(folderName)' link to \(sentAddresses.joined(separator: ", "))")
                case .emailFailed(let folderName, let message):
                    autoFrameIOStatusLines.append("Share for '\(folderName)' created, but the email failed: \(message)")
                case .failed(let filename, let message):
                    if autoFrameIOEncodingFilename == filename {
                        autoFrameIOEncodingFilename = nil
                        autoFrameIOEncodeProgress = nil
                    }
                    autoFrameIOStatusLines.append("Failed: \(filename) — \(message)")
                }
            }
        }

        let watcher = AutoFrameIOWatcher(watchRoot: watchPath, onDetected: { url in
            DispatchQueue.main.async {
                autoFrameIOStatusLines.append("Detected \(url.lastPathComponent)")
            }
        }, onNote: { message in
            DispatchQueue.main.async {
                autoFrameIOStatusLines.append(message)
            }
        }, onStableFile: { url in
            session.handle(fileURL: url)
        })

        autoFrameIOSession = session
        autoFrameIOWatcher = watcher
        autoFrameIOStatusLines = ["Watching \(watchPath.path)…"]
        autoFrameIOActive = true
        watcher.start()

        if let hours = autoFrameIORunForHoursValue {
            autoFrameIOStatusLines.append("Will stop automatically after \(hours) hour(s).")
            autoFrameIORunForTimer = Timer.scheduledTimer(withTimeInterval: hours * 3600, repeats: false) { _ in
                DispatchQueue.main.async { deactivateAutoFrameIO() }
            }
        }
    }

    private func deactivateAutoFrameIO() {
        autoFrameIOWatcher?.stop()
        autoFrameIOWatcher = nil
        autoFrameIOSession = nil
        autoFrameIORunForTimer?.invalidate()
        autoFrameIORunForTimer = nil
        autoFrameIOActive = false
        autoFrameIOStatusLines.append("Stopped.")
    }

    private func startEncoding() {
        // Raises the "set up transcription?" prompt and stops here if the
        // Whisper environment isn't installed yet.
        if isTranscribePreset, !whisperSetup.ensureReady() { return }

        let outDir = useCustomOutput ? outputDirectory : nil

        queue.start(
            preset: workingPreset,
            outputDirectory: outDir,
            outputFileName: outputFileName.trimmingCharacters(in: .whitespaces),
            outputSuffix: outputSuffix.trimmingCharacters(in: .whitespaces),
            frameIOProject: frameIOProject,
            soundlayAudioURL: soundlayEnabled ? soundlayAudioURL : nil,
            commandOverride: commandOverride
        )
    }
}
