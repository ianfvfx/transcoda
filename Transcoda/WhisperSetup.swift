import Foundation

// In-app replacement for setup_transcoda_whisper.command: creates the
// isolated Python environment (~/Library/Application Support/Transcoda/
// whisper-env) that the Transcribe SRTs preset runs in, and installs
// faster-whisper into it — same steps as that script, but offered the first
// time Transcribe SRTs is used instead of needing to be run by hand.
//
// Safe to re-run: an existing working environment is reused (pip just
// updates it), a broken/partial one is rebuilt. GCD + main-queue @Published
// updates, matching EncodingQueue — not @MainActor.
final class WhisperSetup: ObservableObject {
    static let shared = WhisperSetup()

    enum State: Equatable {
        case idle
        case running
        case succeeded
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var logLines: [String] = []
    // "Set up now?" confirmation alert / progress sheet — presented by ContentView.
    @Published var showPrompt = false
    @Published var showProgress = false

    static let venvURL = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/Transcoda/whisper-env")

    private let lock = NSLock()
    private var currentProcess: Process?
    private var cancelled = false

    // MARK: - Installed check

    // Computed each time (cheap — a couple of directory lookups) rather than
    // cached, so it stays correct if the environment is created or removed
    // outside the app while it's open. Checks that faster_whisper itself is
    // present, not just the interpreter, so an interrupted setup (venv made,
    // pip never finished) correctly counts as "not set up".
    var isInstalled: Bool { Self.checkInstalled() }

    static func checkInstalled() -> Bool {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: transcribePythonPath) else { return false }
        let lib = venvURL.appendingPathComponent("lib")
        guard let pythonDirs = try? fm.contentsOfDirectory(atPath: lib.path) else { return false }
        return pythonDirs.contains {
            fm.fileExists(atPath: lib.appendingPathComponent($0).appendingPathComponent("site-packages/faster_whisper").path)
        }
    }

    // MARK: - Entry points (call on the main thread)

    // True if transcription is ready to use. Otherwise raises the "set up
    // now?" prompt (or re-opens the progress sheet if setup is already
    // running) and returns false, so the caller should stop and wait.
    func ensureReady() -> Bool {
        if isInstalled { return true }
        if state == .running {
            showProgress = true
        } else {
            showPrompt = true
        }
        return false
    }

    func beginSetup() {
        if state == .running {
            showProgress = true
            return
        }
        lock.lock(); cancelled = false; lock.unlock()
        logLines = []
        state = .running
        showProgress = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runSetup()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let process = currentProcess
        lock.unlock()
        process?.terminate()
    }

    func dismissProgress() {
        showProgress = false
    }

    // MARK: - Setup steps (background thread)

    private func runSetup() {
        let fm = FileManager.default

        log("Looking for Python 3…")
        guard let python = findPython() else {
            finish(.failed("Python 3 wasn't found on this Mac. Install the Xcode Command Line Tools (macOS may have just offered to) or Python from python.org, then try again."))
            return
        }
        log("Using \(python.path) (\(python.version))")

        let venvPython = Self.venvURL.appendingPathComponent("bin/python3").path
        if fm.isExecutableFile(atPath: venvPython) {
            log("Reusing the existing environment at \(Self.venvURL.path)")
        } else {
            // A directory without a working interpreter is a leftover from an
            // interrupted setup — rebuild it rather than trusting it.
            if fm.fileExists(atPath: Self.venvURL.path) { try? fm.removeItem(at: Self.venvURL) }
            try? fm.createDirectory(at: Self.venvURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            log("Creating the transcription environment…")
            guard run(python.path, ["-m", "venv", Self.venvURL.path]) == 0 else {
                finishAfterFailedStep("Couldn't create the Python environment.")
                return
            }
        }

        log("Installing faster-whisper (this can take a few minutes)…")
        guard run(venvPython, ["-m", "pip", "install", "--upgrade", "pip"]) == 0 else {
            finishAfterFailedStep("Couldn't update pip — check this Mac's internet connection.")
            return
        }
        guard run(venvPython, ["-m", "pip", "install", "faster-whisper"]) == 0 else {
            finishAfterFailedStep("Couldn't install faster-whisper — check this Mac's internet connection.")
            return
        }

        guard Self.checkInstalled() else {
            finish(.failed("Setup finished, but faster-whisper wasn't found in the environment. See the log above."))
            return
        }
        finish(.succeeded)
    }

    // GUI apps get a minimal PATH, so look in the usual places directly:
    // Homebrew first (newer), then the system python3.
    private func findPython() -> (path: String, version: String)? {
        for candidate in ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"] {
            guard FileManager.default.isExecutableFile(atPath: candidate) else { continue }
            let result = capture(candidate, ["--version"])
            if result.status == 0, result.output.hasPrefix("Python 3") {
                return (candidate, result.output)
            }
        }
        return nil
    }

    private func finishAfterFailedStep(_ message: String) {
        lock.lock(); let wasCancelled = cancelled; lock.unlock()
        finish(wasCancelled ? .idle : .failed(message))
    }

    // MARK: - Process helpers

    private func capture(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (process.terminationStatus, text)
    }

    // Runs a command, streaming its output into the log line by line.
    private func run(_ executable: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PIP_DISABLE_PIP_VERSION_CHECK"] = "1"
        process.environment = environment

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        var partialLine = ""
        func emit(_ text: String, flush: Bool) {
            partialLine += text.replacingOccurrences(of: "\r", with: "\n")
            var lines = partialLine.components(separatedBy: "\n")
            partialLine = flush ? "" : (lines.popLast() ?? "")
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { log(trimmed) }
            }
        }
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            emit(text, flush: false)
        }

        do {
            lock.lock(); currentProcess = process; lock.unlock()
            try process.run()
        } catch {
            log("Couldn't start \(executable): \(error.localizedDescription)")
            return -1
        }
        process.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        emit("", flush: true)
        lock.lock(); currentProcess = nil; lock.unlock()
        return process.terminationStatus
    }

    // MARK: - State updates (hop to main)

    private func log(_ line: String) {
        DispatchQueue.main.async {
            self.logLines.append(line)
            if self.logLines.count > 300 { self.logLines.removeFirst(self.logLines.count - 300) }
        }
    }

    private func finish(_ newState: State) {
        DispatchQueue.main.async {
            self.state = newState
            if newState == .idle { self.showProgress = false }   // cancelled — nothing to show
        }
    }
}
