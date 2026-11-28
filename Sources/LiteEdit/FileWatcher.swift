import Foundation

/// Watches a single file for changes made outside the app (another editor,
/// a build tool, `git checkout`, …) and invokes a callback on the main thread.
/// Atomic saves replace the file on disk (temp file + rename), so a
/// delete/rename event reopens the file at the same path rather than treating
/// it as gone for good.
final class FileWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private let url: URL
    private let onChange: () -> Void

    init(url: URL, onChange: @escaping () -> Void) {
        self.url = url
        self.onChange = onChange
        start()
    }

    deinit { stop() }

    private func start() {
        fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }

        let s = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .extend],
            queue: DispatchQueue.main
        )
        s.setEventHandler { [weak self, weak s] in
            guard let self = self else { return }
            let flags = s?.data ?? []
            self.onChange()
            if flags.contains(.delete) || flags.contains(.rename) {
                self.restart()
            }
        }
        s.setCancelHandler { [fd] in
            if fd >= 0 { close(fd) }
        }
        source = s
        s.resume()
    }

    private func restart() {
        source?.cancel()
        source = nil
        // Give the replacing writer a moment to finish before reopening.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.start()
        }
    }

    func stop() {
        source?.cancel()
        source = nil
    }
}
