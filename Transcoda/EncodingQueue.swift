import Foundation
import Combine
import AppKit
import UserNotifications

class EncodingQueue: ObservableObject {
    @Published var jobs: [EncodingJob] = []
    @Published var isRunning = false

    // The most recent Frame.io review link created for an upload batch this
    // session — nil until one exists. Deliberately survives Clear/Clear
    // completed, since it's about the last upload, not what's in the queue.
    @Published var lastFrameIOURL: String?

    private var currentProcess: Process?
    private let frameIOUploadManager = FrameIOUploadManager()

    init() {
        frameIOUploadManager.onReviewLinkCreated = { [weak self] url in
            self?.lastFrameIOURL = url
        }
    }

    static let videoExtensions: Set<String> = ["mp4", "mov", "mxf", "avi", "mkv", "m4v", "mpg", "mpeg", "mts", "m2ts"]
    // Only relevant for Vidchecker, which can check audio-only deliverables
    // too — every other preset only ever encodes video.
    static let audioExtensions: Set<String> = ["wav", "aiff", "aif", "mp3", "m4a", "aac", "flac", "wma", "caf"]

    // MARK: - Public API

    // Accepts a mix of file and folder URLs — folders are recursively scanned
    // for video or audio files, and each one found is tagged with its path
    // relative to the top folder (see EncodingJob.sourceRelativeDirectory) so
    // a custom output directory can mirror the source folder structure.
    // Audio files can always be queued regardless of the current preset —
    // it's only at submission time that a non-Vidchecker preset rejects an
    // audio-sourced job (see EncodingQueue.encode), since you might queue a
    // mixed batch before deciding what to do with it.
    func add(urls: [URL]) {
        let accepted = EncodingQueue.videoExtensions.union(EncodingQueue.audioExtensions)
        let newJobs = urls.flatMap { url -> [EncodingJob] in
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return [] }
            if isDirectory.boolValue {
                return jobsForFolder(url, accepted: accepted)
            } else if accepted.contains(url.pathExtension.lowercased()) {
                return [EncodingJob(inputURL: url)]
            } else {
                return []
            }
        }
        jobs.append(contentsOf: newJobs)

        // Duration is a property of the source file, not of the chosen preset, so
        // fetch it once here rather than re-probing every time settings change.
        for job in newJobs {
            DispatchQueue.global(qos: .utility).async {
                let duration = PresetConfig.duration(job.inputURL)
                DispatchQueue.main.async {
                    job.sourceDurationSeconds = duration > 0 ? duration : nil
                }
            }
        }
    }

    private func jobsForFolder(_ folderURL: URL, accepted: Set<String>) -> [EncodingJob] {
        let topFolderName = folderURL.lastPathComponent
        let folderComponents = folderURL.standardizedFileURL.pathComponents

        guard let enumerator = FileManager.default.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }

        var result: [EncodingJob] = []
        for case let fileURL as URL in enumerator {
            let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard !isDir, accepted.contains(fileURL.pathExtension.lowercased()) else { continue }

            let containingDirComponents = fileURL.deletingLastPathComponent().standardizedFileURL.pathComponents
            let extraComponents = containingDirComponents.count > folderComponents.count
                ? Array(containingDirComponents.suffix(from: folderComponents.count))
                : []
            let relativeDirectory = ([topFolderName] + extraComponents).joined(separator: "/")

            result.append(EncodingJob(inputURL: fileURL, sourceRelativeDirectory: relativeDirectory))
        }
        return result
    }

    func start(preset: Preset,
               outputDirectory: URL?,
               outputFileName: String,
               outputSuffix: String,
               frameIOProject: FrameIOProjectOption? = nil,
               soundlayAudioURL: URL? = nil,
               commandOverride: String? = nil) {
        guard !isRunning else { return }

        let batchID = UUID()
        let batchTimestamp = Self.makeBatchTimestamp()

        for job in jobs where job.status == .waiting {
            // Substitutes a per-file calculated bitrate when Max File Size is
            // active, using this job's own duration — a no-op otherwise.
            job.preset          = PresetConfig.effectivePreset(for: preset, sourceDurationSeconds: job.sourceDurationSeconds)
            job.outputDirectory = outputDirectory
            job.customFileName  = outputFileName
            job.customSuffix    = outputSuffix
            job.soundlayAudioURL = soundlayAudioURL
            job.commandOverride  = commandOverride

            job.frameIOUploadEnabled = frameIOProject != nil
            job.frameIOAccountID     = frameIOProject?.accountID
            job.frameIOProjectID     = frameIOProject?.project.id
            job.frameIORootFolderID  = frameIOProject?.project.rootFolderID
            job.frameIOBatchTimestamp = batchTimestamp
            job.frameIOBatchID        = batchID
        }

        if let frameIOProject {
            let uploadingJobs = jobs.filter { $0.status == .waiting && $0.frameIOUploadEnabled }
            frameIOUploadManager.startBatch(
                jobs: uploadingJobs,
                accountID: frameIOProject.accountID,
                projectID: frameIOProject.project.id,
                rootFolderID: frameIOProject.project.rootFolderID,
                batchID: batchID
            )
        }

        isRunning = true
        encodeNext()
    }

    // Format matches the "YYYY_MM_DD_HHMM" folder-naming spec for standalone
    // (non-folder-dropped) files uploaded to Frame.io.
    private static func makeBatchTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy_MM_dd_HHmm"
        return formatter.string(from: Date())
    }

    func cancel() {
        currentProcess?.terminate()
        isRunning = false
    }

    func removeCompleted() {
        jobs.removeAll {
            if case .complete = $0.status { return true }
            return false
        }
    }

    // Not allowed for the job currently mid-encode — its ffmpeg process is
    // already running, and removing it here would just orphan that process
    // without any way to track or cancel it via the UI.
    func remove(_ job: EncodingJob) {
        guard job.status != .encoding else { return }
        jobs.removeAll { $0.id == job.id }
    }

    func clear() {
        guard !isRunning else { return }
        jobs.removeAll()
    }

    // MARK: - Private encoding loop

    private func encodeNext() {
        guard let job = jobs.first(where: { $0.status == .waiting }) else {
            isRunning = false
            notifyComplete()
            return
        }
        encode(job: job) { [weak self] in
            self?.encodeNext()
        }
    }

    private func encode(job: EncodingJob, completion: @escaping () -> Void) {
        // Audio files can sit in the queue under any preset (see add(urls:)),
        // but only Vidchecker actually knows what to do with one — every
        // other preset rejects it outright here rather than handing an
        // audio-only source to ffmpeg or the transcriber. completion() must
        // stay inside the dispatched block (not called synchronously right
        // here) — encodeNext()'s completion calls straight back into encode()
        // for the next job, and every other path in this file already hops
        // onto another queue before ever calling completion() for exactly
        // this reason: several audio files in a row would otherwise recurse
        // encode -> completion -> encodeNext -> encode synchronously on the
        // same stack with no async break, overflowing it.
        if EncodingQueue.audioExtensions.contains(job.inputURL.pathExtension.lowercased()), !job.isVidCheckerJob {
            DispatchQueue.main.async {
                job.status = .failed("Audio files cannot be submitted with this preset")
                completion()
            }
            return
        }

        if case .transcribe = job.preset.kind {
            encodeTranscribe(job: job, completion: completion)
            return
        }
        if case .vidchecker(let templateId) = job.preset.kind {
            submitVidCheckerTask(job: job, templateId: templateId, completion: completion)
            return
        }
        if case .gif(let maxFileSizeMB) = job.preset.kind {
            encodeGIF(job: job, maxFileSizeMB: maxFileSizeMB, completion: completion)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }

            let sourceDuration = PresetConfig.duration(job.inputURL)
            let duration = PresetConfig.effectiveDuration(for: job.preset, sourceDuration: sourceDuration)
            DispatchQueue.main.async { job.status = .encoding }

            // Output may land in a not-yet-existing subfolder (e.g. mirroring a
            // dropped folder's structure under a custom output directory) — ffmpeg
            // won't create intermediate directories itself.
            try? FileManager.default.createDirectory(
                at: job.outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpegPath)
            process.arguments     = PresetConfig.arguments(
                preset: job.preset,
                inputURL: job.inputURL,
                input: job.inputURL.path,
                output: job.outputURL.path,
                soundlayAudioURL: job.soundlayAudioURL,
                commandOverride: job.commandOverride
            )

            let pipe = Pipe()
            process.standardOutput = pipe
            let readStderr = EncodingQueue.attachStderrCapture(to: process)
            self.currentProcess = process

            let startTime = Date()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let text = String(data: handle.availableData, encoding: .utf8) ?? ""
                self.parseProgress(text: text, job: job, duration: duration, startTime: startTime)
            }

            do {
                try process.run()
            } catch {
                let log = EncodingQueue.makeFailureLog(job: job, process: process, exitStatus: nil, launchError: error.localizedDescription, stderr: "")
                DispatchQueue.main.async {
                    job.failureLog = log
                    job.status = .failed(error.localizedDescription)
                    if job.frameIOUploadEnabled { self.frameIOUploadManager.skipDueToEncodeFailure(job) }
                }
                completion()
                return
            }

            process.waitUntilExit()
            pipe.fileHandleForReading.readabilityHandler = nil
            let capturedStderr = readStderr()

            DispatchQueue.main.async {
                if process.terminationStatus == 0 {
                    job.status   = .complete
                    job.progress = 1.0
                    if job.frameIOUploadEnabled { self.frameIOUploadManager.enqueue(job) }
                } else {
                    let tail = EncodingQueue.lastLines(capturedStderr, count: 3)
                    job.failureLog = EncodingQueue.makeFailureLog(job: job, process: process, exitStatus: process.terminationStatus, launchError: nil, stderr: capturedStderr)
                    job.status = .failed(tail.isEmpty ? "Exit code \(process.terminationStatus)" : tail)
                    if job.frameIOUploadEnabled { self.frameIOUploadManager.skipDueToEncodeFailure(job) }
                }
                completion()
            }
        }
    }

    // MARK: - GIF (hard size cap)

    // The gif encoder has no bitrate/quality target, so a size cap can only be
    // met by shrinking the picture. Resolution is the ONLY thing varied —
    // aspect ratio, source frame rate and the 256-colour palette never change.
    //
    // Each attempt is a full encode to a temp file, measured against the cap.
    // The next width is predicted from the measured size (GIF size grows
    // roughly with pixel count, so ~width^2; the exponent is re-fitted from
    // the last two attempts) and aimed a little under the cap. The loop keeps
    // the LARGEST width that fit, stops once that uses >=80% of the cap, once
    // it's already at the maximum picture size, or once the bracket between
    // "fits" and "too big" has converged — so a result is never needlessly
    // tiny, and never over the cap. Only the winning attempt is moved into
    // place; temp files are always cleaned up.
    private static let gifMaxStartWidth = 1920   // never start (or end up) wider than this
    private static let gifMinWidth      = 160
    private static let gifMaxAttempts   = 8
    private static let gifGoodEnoughFill = 0.80  // stop once a fit uses this much of the cap
    private static let gifTargetFill     = 0.92  // aim here when predicting the next width

    private func encodeGIF(job: EncodingJob, maxFileSizeMB: String, completion: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }

            func finishFailed(_ message: String, log: String? = nil) {
                DispatchQueue.main.async {
                    job.failureLog = log
                    job.status = .failed(message)
                    job.statusDetail = nil
                    if job.frameIOUploadEnabled { self.frameIOUploadManager.skipDueToEncodeFailure(job) }
                    completion()
                }
            }

            guard let limitBytes = PresetConfig.gifMaxBytes(maxFileSizeMB) else {
                finishFailed("Set a valid Max File Size (MB) for GIF")
                return
            }
            guard let geometry = PresetConfig.videoGeometry(job.inputURL) else {
                finishFailed("Couldn't read the source video's resolution")
                return
            }
            let duration = PresetConfig.duration(job.inputURL)
            DispatchQueue.main.async { job.status = .encoding }

            let fm = FileManager.default
            let finalURL = job.outputURL
            let outDir = finalURL.deletingLastPathComponent()
            try? fm.createDirectory(at: outDir, withIntermediateDirectories: true)

            let tempPrefix = ".\(finalURL.deletingPathExtension().lastPathComponent).transcoda-gif-"
            func tempURL(_ attempt: Int) -> URL { outDir.appendingPathComponent("\(tempPrefix)\(attempt).tmp") }
            struct Attempt { let actualWidth: Int; let bytes: Int64; let url: URL }
            var best: Attempt?                 // largest width that fit under the cap
            var smallestTooBig: Int?           // narrowest width that was still over it
            var history: [(width: Double, bytes: Double)] = []
            var tempsToClean: [URL] = []
            // Runs on every exit path. The winner is moved out before success,
            // so removing it here is then a harmless no-op; on any failure it
            // (and every other temp) is deleted rather than left behind.
            defer {
                tempsToClean.forEach { try? fm.removeItem(at: $0) }
                if let fit = best { try? fm.removeItem(at: fit.url) }
            }

            func evenDown(_ v: Double) -> Int { max(2, (Int(v) / 2) * 2) }
            let startWidth = evenDown(Double(min(geometry.displayWidth, EncodingQueue.gifMaxStartWidth)))
            let minWidth = min(EncodingQueue.gifMinWidth, startWidth)
            var width = startWidth
            let startTime = Date()
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file

            for attempt in 1...EncodingQueue.gifMaxAttempts {
                let attemptWidth = width
                DispatchQueue.main.async {
                    job.progress = 0
                    job.statusDetail = "Attempt \(attempt) · \(attemptWidth)px"
                }

                let tmp = tempURL(attempt)
                tempsToClean.append(tmp)

                let process = Process()
                process.executableURL = URL(fileURLWithPath: ffmpegPath)
                process.arguments = PresetConfig.gifArguments(
                    input: job.inputURL.path,
                    output: tmp.path,
                    maxWidth: width,
                    squarePixelCorrection: geometry.needsSquarePixelCorrection
                )
                let pipe = Pipe()
                process.standardOutput = pipe
                let readStderr = EncodingQueue.attachStderrCapture(to: process)
                self.currentProcess = process
                pipe.fileHandleForReading.readabilityHandler = { handle in
                    let text = String(data: handle.availableData, encoding: .utf8) ?? ""
                    self.parseProgress(text: text, job: job, duration: duration, startTime: startTime)
                }

                do {
                    try process.run()
                } catch {
                    finishFailed(
                        error.localizedDescription,
                        log: EncodingQueue.makeFailureLog(job: job, process: process, exitStatus: nil, launchError: error.localizedDescription, stderr: "")
                    )
                    return
                }
                process.waitUntilExit()
                pipe.fileHandleForReading.readabilityHandler = nil
                let capturedStderr = readStderr()

                guard process.terminationStatus == 0 else {
                    let tail = EncodingQueue.lastLines(capturedStderr, count: 3)
                    finishFailed(
                        tail.isEmpty ? "Exit code \(process.terminationStatus)" : tail,
                        log: EncodingQueue.makeFailureLog(job: job, process: process, exitStatus: process.terminationStatus, launchError: nil, stderr: capturedStderr)
                    )
                    return
                }

                let bytes = ((try? fm.attributesOfItem(atPath: tmp.path))?[.size] as? NSNumber)?.int64Value ?? 0
                // Measure the real output width rather than trusting the
                // requested one — min(W,iw) may have kept it narrower.
                let actualWidth = PresetConfig.videoGeometry(tmp)?.width ?? width
                guard bytes > 0 else {
                    finishFailed("ffmpeg produced an empty GIF")
                    return
                }
                history.append((Double(actualWidth), Double(bytes)))

                if bytes <= limitBytes {
                    if best == nil || actualWidth > best!.actualWidth {
                        if let previous = best { try? fm.removeItem(at: previous.url) }
                        best = Attempt(actualWidth: actualWidth, bytes: bytes, url: tmp)
                        tempsToClean.removeAll { $0 == tmp }   // keep it until it's moved into place
                    }
                } else {
                    smallestTooBig = min(smallestTooBig ?? actualWidth, actualWidth)
                }

                // Stop conditions: a fit that already uses the budget well, or
                // that can't get any bigger (already at the maximum picture size).
                if let fit = best {
                    if Double(fit.bytes) >= EncodingQueue.gifGoodEnoughFill * Double(limitBytes) { break }
                    if fit.actualWidth >= startWidth { break }
                }

                // Predict the next width from the last measurement.
                let last = history[history.count - 1]
                var exponent = 2.0
                if history.count >= 2 {
                    let previous = history[history.count - 2]
                    if previous.width != last.width, previous.bytes > 0, last.bytes > 0 {
                        let fitted = log(last.bytes / previous.bytes) / log(last.width / previous.width)
                        if fitted.isFinite { exponent = min(max(fitted, 1.0), 2.5) }
                    }
                }
                let target = EncodingQueue.gifTargetFill * Double(limitBytes)
                var next = last.width * pow(target / last.bytes, 1.0 / exponent)

                // Stay strictly inside what's still unexplored: wider than the
                // best fit so far, narrower than the narrowest failure.
                let lower = Double(best?.actualWidth ?? 0)
                if let tooBig = smallestTooBig {
                    let upper = Double(tooBig)
                    if upper - lower <= max(4, 0.03 * lower), best != nil { break }   // converged
                    if next <= lower + 2 || next >= upper - 2 { next = (lower + upper) / 2 }
                }

                var nextWidth = evenDown(next)
                nextWidth = min(max(nextWidth, minWidth), startWidth)
                if best == nil, actualWidth <= minWidth { break }      // nowhere smaller to go
                if nextWidth == width { break }                         // no change left to try
                width = nextWidth
            }

            guard let winner = best else {
                let smallest = history.min { $0.width < $1.width }
                let detail = smallest.map { " Smallest attempt was \(Int($0.width))px at \(formatter.string(fromByteCount: Int64($0.bytes)))." } ?? ""
                finishFailed("Couldn't get 0.1 MB under the \(maxFileSizeMB) MB limit.\(detail) Try a larger limit or a shorter clip.")
                return
            }

            do {
                if fm.fileExists(atPath: finalURL.path) { try fm.removeItem(at: finalURL) }
                try fm.moveItem(at: winner.url, to: finalURL)
            } catch {
                try? fm.removeItem(at: winner.url)
                finishFailed("Couldn't write the GIF: \(error.localizedDescription)")
                return
            }

            DispatchQueue.main.async {
                job.status = .complete
                job.progress = 1.0
                job.statusDetail = "\(winner.actualWidth)px · \(formatter.string(fromByteCount: winner.bytes))"
                if job.frameIOUploadEnabled { self.frameIOUploadManager.enqueue(job) }
                completion()
            }
        }
    }

    // No ffmpeg involved at all — runs the bundled transcribeSRTs.py against
    // the external Whisper Python environment to produce an .srt from the
    // source file's audio. No stdout progress channel like ffmpeg's
    // -progress pipe:1, so progress just stays indeterminate until it
    // finishes (JobRowView shows a spinner rather than a percentage for it).
    private func encodeTranscribe(job: EncodingJob, completion: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }

            DispatchQueue.main.async { job.status = .encoding }

            try? FileManager.default.createDirectory(
                at: job.outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            let args = PresetConfig.transcribeArguments(input: job.inputURL.path, output: job.outputURL.path)
            guard !args.isEmpty else {
                DispatchQueue.main.async {
                    job.status = .failed("transcribeSRTs.py not found in app bundle.")
                }
                completion()
                return
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: transcribePythonPath)
            process.arguments     = args
            let readStderr = EncodingQueue.attachStderrCapture(to: process)
            self.currentProcess = process

            do {
                try process.run()
            } catch {
                // Most likely cause: the whisper-env venv hasn't been set up
                // yet on this machine — see WhisperSetup.
                let log = EncodingQueue.makeFailureLog(job: job, process: process, exitStatus: nil, launchError: error.localizedDescription, stderr: "")
                DispatchQueue.main.async {
                    job.failureLog = log
                    job.status = .failed("Couldn't launch transcription environment — select Transcribe SRTs and choose Set Up… to install it (\(error.localizedDescription))")
                }
                completion()
                return
            }

            process.waitUntilExit()
            let capturedStderr = readStderr()

            DispatchQueue.main.async {
                if process.terminationStatus == 0 {
                    job.status   = .complete
                    job.progress = 1.0
                    if job.frameIOUploadEnabled { self.frameIOUploadManager.enqueue(job) }
                } else {
                    let tail = EncodingQueue.lastLines(capturedStderr, count: 3)
                    job.failureLog = EncodingQueue.makeFailureLog(job: job, process: process, exitStatus: process.terminationStatus, launchError: nil, stderr: capturedStderr)
                    job.status = .failed(tail.isEmpty ? "Exit code \(process.terminationStatus)" : tail)
                }
                completion()
            }
        }
    }

    // MARK: - VidChecker

    // No ffmpeg, no local output file at all — submits job.inputURL directly
    // to VidChecker's PublicService over SOAP, using the template picked in
    // the UI, then polls GetTask until it settles. PercentComplete drives the
    // same progress bar ffmpeg jobs use; Failed/Reject map to job.status
    // .failed (red), Passed/Warning map to .complete (green) — the actual
    // CheckResult name is what's shown in the row (see EncodingJob.statusLabel).
    private func submitVidCheckerTask(job: EncodingJob, templateId: Int?, completion: @escaping () -> Void) {
        // completion() must stay inside the dispatched block here, not called
        // synchronously right after it — see the identical stack-overflow fix
        // in encode()'s audio-rejection guard for the full explanation. A
        // queue with several files all hitting one of these two guards would
        // otherwise recurse encode -> completion -> encodeNext -> encode
        // synchronously on the same stack with no async break.
        guard let templateId else {
            DispatchQueue.main.async {
                job.status = .failed("No Vidchecker template selected")
                completion()
            }
            return
        }
        guard let uncPath = Self.convertToVidCheckerPath(job.inputURL) else {
            DispatchQueue.main.async {
                job.status = .failed("File must be on the jobs share (/Volumes/jobs) to submit to Vidchecker")
                completion()
            }
            return
        }

        DispatchQueue.main.async { job.status = .encoding }

        VidCheckerAPIClient.shared.newTask(filename: uncPath, templateId: templateId) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                DispatchQueue.main.async { job.status = .failed(error.localizedDescription) }
                completion()
            case .success(let taskId):
                job.vidCheckerTaskId = taskId
                self.pollVidCheckerTask(job: job, taskId: taskId, completion: completion)
            }
        }
    }

    private func pollVidCheckerTask(job: EncodingJob, taskId: Int, consecutiveFailures: Int = 0, completion: @escaping () -> Void) {
        VidCheckerAPIClient.shared.getTask(id: taskId) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                // Transient network hiccups on a local-network SOAP call
                // shouldn't fail the whole job — only give up after several
                // consecutive failures, since polling tries again shortly anyway.
                guard consecutiveFailures < 4 else {
                    DispatchQueue.main.async { job.status = .failed(error.localizedDescription) }
                    completion()
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.pollVidCheckerTask(job: job, taskId: taskId, consecutiveFailures: consecutiveFailures + 1, completion: completion)
                }
            case .success(let task):
                DispatchQueue.main.async { job.progress = Double(task.percentComplete) / 100.0 }

                let doneStatuses: Set<VidCheckerTaskStatus> = [.complete, .postProcessing, .movingFiles]
                if let status = task.status, doneStatuses.contains(status), let checkResult = task.checkResult {
                    DispatchQueue.main.async {
                        job.vidCheckerCheckResult = checkResult.rawValue
                        switch checkResult {
                        case .passed, .warning:
                            job.progress = 1.0
                            job.status = .complete
                        case .failed, .reject:
                            job.status = .failed(checkResult.rawValue)
                        }
                    }
                    completion()
                } else {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [weak self] in
                        self?.pollVidCheckerTask(job: job, taskId: taskId, completion: completion)
                    }
                }
            }
        }
    }

    // Converts this Mac's local mount of the jobs share into the UNC path
    // VidChecker's own (Windows) server needs to read the same file —
    // /Volumes/jobs/foo/bar.mp4 -> \\qs-c1\jobs\foo\bar.mp4. Returns nil for
    // anything not on that share, since VidChecker has no way to read it.
    private static func convertToVidCheckerPath(_ url: URL) -> String? {
        let prefix = "/Volumes/jobs/"
        let path = url.path
        guard path.hasPrefix(prefix) else { return nil }
        let relative = String(path.dropFirst(prefix.count)).replacingOccurrences(of: "/", with: "\\")
        return "\\\\qs-c1\\jobs\\" + relative
    }

    // Wires up continuous stderr capture on `process` (so it never blocks
    // trying to write to a full, undrained pipe buffer) and returns a closure
    // to retrieve what's been captured — call after waitUntilExit().
    private static func attachStderrCapture(to process: Process) -> () -> String {
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        let queue = DispatchQueue(label: "com.transcoda.stderr-capture")
        var output = ""
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            queue.sync { output += text }
        }
        return {
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            return queue.sync { output }
        }
    }

    // The text behind a failed job's "Copy full log" button: enough context to
    // diagnose a failure remotely (what ran, on what, where, with what result)
    // followed by the tool's complete stderr. ffmpeg's stats lines end in a
    // carriage return rather than a newline, so those are turned into real
    // line breaks; a pathologically long log keeps its start (banner, build
    // info) and its end (the failure) and drops the middle.
    private static func makeFailureLog(job: EncodingJob, process: Process, exitStatus: Int32?, launchError: String?, stderr: String) -> String {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif

        func shellQuoted(_ s: String) -> String {
            let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./-_")
            if !s.isEmpty, s.unicodeScalars.allSatisfy({ safe.contains($0) }) { return s }
            return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }

        let executable = process.executableURL?.path ?? "(unknown)"
        let command = ([executable] + (process.arguments ?? [])).map(shellQuoted).joined(separator: " ")

        var lines = [
            "Transcoda \(AppVersion.current) (\(arch)) — failed job log",
            "macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Preset: \(job.preset.name)",
            "Input: \(job.inputURL.path)",
            "Output: \(job.outputURL.path)",
            "Command: \(command)",
        ]
        if let launchError {
            lines.append("Result: couldn't launch — \(launchError)")
        } else if let exitStatus {
            lines.append("Result: exited with status \(exitStatus)")
        }
        lines.append("")
        lines.append("----- stderr -----")

        var body = stderr
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let maxChars = 100_000
        if body.count > maxChars {
            body = String(body.prefix(20_000)) + "\n[… log truncated …]\n" + String(body.suffix(80_000))
        }
        lines.append(body.isEmpty ? "(no output)" : body)
        return lines.joined(separator: "\n")
    }

    // Verbose subprocess stderr (banner/info/warnings) usually has the actual
    // fatal error among the last few lines before exiting — that's what's
    // worth showing in a compact queue row.
    private static func lastLines(_ text: String, count: Int) -> String {
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.suffix(count).joined(separator: " — ")
    }

    // MARK: - Progress parsing

    private func parseProgress(text: String, job: EncodingJob, duration: Double, startTime: Date) {
        let lines = text.components(separatedBy: "\n")
        var kv: [String: String] = [:]
        for line in lines {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { kv[String(parts[0])] = String(parts[1]) }
        }
        if let timeStr = kv["out_time_us"], let timeUS = Double(timeStr), duration > 0 {
            let progress = min(timeUS / 1_000_000 / duration, 1.0)
            let fps      = Double(kv["fps"] ?? "0") ?? 0
            let elapsed  = Date().timeIntervalSince(startTime)
            DispatchQueue.main.async {
                job.progress       = progress
                job.fps            = fps
                job.elapsedSeconds = elapsed
            }
        }
    }

    // MARK: - Completion notification

    private func notifyComplete() {
        let total   = jobs.count
        let failed  = jobs.filter { if case .failed = $0.status { return true }; return false }.count
        let success = total - failed

        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content   = UNMutableNotificationContent()
            content.title = "Queue Complete"
            content.body  = "\(success) of \(total) file\(total == 1 ? "" : "s") processed successfully."
            content.sound = .default
            let request   = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            center.add(request)
        }
    }
}
