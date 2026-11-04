import Foundation

// Polling-based recursive folder watcher for the AutoFrameIO utility.
// Ported from autoframeio/autoframeio/watcher.py (the standalone Python
// tool at /Users/ian.fallon/Documents/Claude/autoframeio) — see that file's
// header comment for why polling is used instead of a native watch
// mechanism (FSEvents is unreliable over the network-mounted watch folders
// this is meant for).
//
// Only reports files created after `start()` — anything already present in
// the watch root is pre-seeded and never reported. A file whose size/mtime
// changes after being reported (e.g. the same filename re-rendered and
// overwritten) is treated as new and reported again.
//
// A file is only handed off once it's genuinely finished: its size has
// stopped changing AND (for video) ffprobe can read it. A file that's still
// growing is waited on indefinitely — never handed off half-written. (The
// size check alone isn't enough: a slow render can pause writing for longer
// than the check window, and network shares can report a stale size.) A
// QuickTime under export has no moov atom until it finishes, so "ffprobe can
// read a duration" is the real "export is done" signal.
final class AutoFrameIOWatcher {
    private struct FileStat: Equatable {
        let size: Int64
        let modified: Date
    }

    // Every size/mtime read in this file goes through here — deliberately NOT
    // URL.resourceValues, which caches its results on the URL object. A URL
    // that's re-read in a loop (as the readiness wait does) would keep
    // returning the first size it ever saw and never notice the file growing.
    // FileManager.attributesOfItem does a fresh stat every call.
    private static func fileStat(atPath path: String) -> FileStat? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date) ?? Date.distantPast
        return FileStat(size: size, modified: modified)
    }

    private let watchRoot: URL
    private let onDetected: (URL) -> Void
    // Human-readable progress/diagnostic lines for the status log (called on
    // an arbitrary background thread).
    private let onNote: (String) -> Void
    private let onStableFile: (URL) -> Void

    // Serial — owns all mutable state below (lastKnownStats/inFlight/timer),
    // and runs the poll itself.
    private let queue = DispatchQueue(label: "autoframeio.watcher")
    // Concurrent — actually runs each file's stability wait (up to ~30s of
    // sleeping), so several files landing in the same poll cycle stabilise
    // in parallel instead of blocking the poll timer / each other in turn.
    private let stabilityQueue = DispatchQueue(label: "autoframeio.watcher.stability", attributes: .concurrent)
    private var timer: DispatchSourceTimer?
    private var lastKnownStats: [String: FileStat] = [:]
    private var inFlight: Set<String> = []
    private var isRunning = false

    init(watchRoot: URL, onDetected: @escaping (URL) -> Void, onNote: @escaping (String) -> Void, onStableFile: @escaping (URL) -> Void) {
        self.watchRoot = watchRoot
        self.onDetected = onDetected
        self.onNote = onNote
        self.onStableFile = onStableFile
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isRunning = true
            // Pre-seed with anything already present so startup doesn't
            // re-process it — only new arrivals are ever reported.
            self.lastKnownStats = self.currentSnapshot()

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(
                deadline: .now() + AutoFrameIOConstants.pollIntervalSeconds,
                repeating: AutoFrameIOConstants.pollIntervalSeconds
            )
            timer.setEventHandler { [weak self] in self?.poll() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.isRunning = false
            self?.timer?.cancel()
            self?.timer = nil
        }
    }

    // MARK: - Polling

    private func currentSnapshot() -> [String: FileStat] {
        var result: [String: FileStat] = [:]
        guard let enumerator = FileManager.default.enumerator(
            at: watchRoot,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return result }

        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey]),
                  values.isDirectory != true else { continue }
            let path = url.standardizedFileURL.path
            // Same stat method as the readiness wait and recordSettledStat, so
            // stats recorded by one are always comparable with the others.
            guard let stat = Self.fileStat(atPath: path) else { continue }
            result[path] = stat
        }
        return result
    }

    private func poll() {
        guard isRunning else { return }
        let snapshot = currentSnapshot()

        for (path, stat) in snapshot {
            guard !inFlight.contains(path) else { continue }
            if let known = lastKnownStats[path], known == stat {
                continue
            }
            inFlight.insert(path)
            let url = URL(fileURLWithPath: path)
            onDetected(url)
            stabilityQueue.asyncAfter(deadline: .now() + AutoFrameIOConstants.ingestDelaySeconds) { [weak self] in
                self?.waitUntilReadyThenHandle(url: url)
            }
        }

        // Drop stats for files that vanished, so a same-named file that
        // reappears later (a re-render mid-copy) is treated as new rather
        // than "unchanged since last poll."
        for path in lastKnownStats.keys where snapshot[path] == nil {
            lastKnownStats.removeValue(forKey: path)
        }
    }

    // Runs on `stabilityQueue` (concurrent) via the asyncAfter above, so
    // several files being waited on at once don't block each other or the
    // poll timer on `queue`. Only touches `lastKnownStats`/`inFlight` via
    // `queue.async`, never directly.
    //
    // Loops until the file is ready (size unchanged for two consecutive
    // checks AND, for video, ffprobe reports a duration). Exits early, without
    // handing off, if the file vanishes, the watch is stopped, or a video has
    // stopped growing but stays unreadable for unreadableGiveUpSeconds.
    private func waitUntilReadyThenHandle(url: URL) {
        let path = url.standardizedFileURL.path
        let name = url.lastPathComponent
        let isVideo = AutoFrameIOConstants.videoExtensions.contains(url.pathExtension.lowercased())

        let started = Date()
        var lastSize: Int64 = -1
        var stableCount = 0
        var lastGrowth = Date()
        var announced = false

        while true {
            if !queue.sync(execute: { isRunning }) {      // watch was deactivated
                finishInFlight(path: path)
                return
            }
            guard let size = Self.fileStat(atPath: path)?.size else {
                finishInFlight(path: path)                 // file vanished
                return
            }

            if size != lastSize {
                lastSize = size
                stableCount = 0
                lastGrowth = Date()
            } else if size > 0 {
                stableCount += 1
            }

            if stableCount >= 2 {
                if !isVideo || PresetConfig.duration(url) > 0 { break }       // ready

                if Date().timeIntervalSince(lastGrowth) > AutoFrameIOConstants.unreadableGiveUpSeconds {
                    // Record it so the next poll doesn't re-detect the same
                    // unchanged file forever — it's only retried if it changes.
                    recordSettledStat(for: url)
                    onNote("Gave up on \(name) — it stopped growing but still can't be read as a video")
                    finishInFlight(path: path)
                    return
                }
            }

            if !announced, Date().timeIntervalSince(started) > AutoFrameIOConstants.waitingAnnounceSeconds {
                announced = true
                onNote("Waiting for \(name) to finish writing…")
            }
            Thread.sleep(forTimeInterval: AutoFrameIOConstants.stabilityIntervalSeconds)
        }

        // Record the settled stat before handing off, so an unrelated poll
        // firing while this file is being processed doesn't re-report it.
        recordSettledStat(for: url)

        onStableFile(url)
        finishInFlight(path: path)
    }

    private func recordSettledStat(for url: URL) {
        let path = url.standardizedFileURL.path
        guard let stat = Self.fileStat(atPath: path) else { return }
        queue.async { [weak self] in
            self?.lastKnownStats[path] = stat
        }
    }

    private func finishInFlight(path: String) {
        queue.async { [weak self] in
            self?.inFlight.remove(path)
        }
    }
}
