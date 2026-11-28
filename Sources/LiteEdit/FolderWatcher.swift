import Foundation
import CoreServices

/// Watches a directory tree recursively for changes (files/folders created,
/// removed, renamed, or moved) and invokes a callback on the main thread.
///
/// Noisy paths (`.git` internals, `node_modules`, build output, …) are
/// filtered out before the callback fires, and bursts of events are
/// debounced into a single callback. Without this, a background `git
/// status` touching `.git/index` every few seconds — or a build writing
/// hundreds of files — would fire a full sidebar reload mid-interaction,
/// which is what made the disclosure triangle feel unresponsive: a reload
/// landing between mouse-down and mouse-up on the triangle cancels the
/// expand/collapse that was in progress.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: () -> Void
    private let ignoresNoise: Bool
    private var pendingWorkItem: DispatchWorkItem?

    /// `ignoresNoise` filters out events under paths containing a
    /// skipped-dir component (`.git`, `node_modules`, …) — pass `false`
    /// when watching inside one of those directories on purpose (e.g.
    /// `GitStatusStore` watching `.git` itself).
    init(url: URL, ignoresNoise: Bool = true, onChange: @escaping () -> Void) {
        self.onChange = onChange
        self.ignoresNoise = ignoresNoise
        start(url: url)
    }

    deinit {
        stop()
    }

    private func start(url: URL) {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, _, _ in
            guard let info = info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()

            let paths = eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            var relevant = !watcher.ignoresNoise
            if watcher.ignoresNoise {
                for i in 0..<numEvents {
                    if !FolderWatcher.isIgnored(String(cString: paths[i])) {
                        relevant = true
                        break
                    }
                }
            }
            guard relevant else { return }

            DispatchQueue.main.async {
                watcher.scheduleChange()
            }
        }

        let pathsToWatch = [url.path] as CFArray
        guard let s = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.4,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagIgnoreSelf)
        ) else { return }

        stream = s
        FSEventStreamSetDispatchQueue(s, DispatchQueue.main)
        FSEventStreamStart(s)
    }

    /// Coalesces a burst of events (e.g. a build writing many files) into
    /// one reload, so the sidebar doesn't refresh mid-click.
    private func scheduleChange() {
        pendingWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.onChange() }
        pendingWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    private static func isIgnored(_ path: String) -> Bool {
        path.split(separator: "/").contains { FileItem.skippedDirs.contains(String($0)) }
    }

    func stop() {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }
}
