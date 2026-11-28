import Foundation

/// Best-effort cache of directory listings, persisted across launches, so
/// the sidebar can populate a folder's children instantly on expand instead
/// of blocking on disk I/O. The real listing is still fetched in the
/// background and the tree is corrected if it turns out to be stale.
final class DirectoryCache {
    static let shared = DirectoryCache()

    struct Entry: Codable, Hashable {
        let name: String
        let isDirectory: Bool
    }

    private var store: [String: [Entry]] = [:]
    private let lock = NSLock()
    private let fileURL: URL
    private let ioQueue = DispatchQueue(label: "com.liteedit.directory-cache", qos: .utility)
    private var saveWorkItem: DispatchWorkItem?

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let supportDir = base.appendingPathComponent("LiteEdit", isDirectory: true)
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        fileURL = supportDir.appendingPathComponent("directory-cache.json")

        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: [Entry]].self, from: data) {
            store = decoded
        }
    }

    /// `key` should fold in anything that changes what counts as a "child"
    /// for the same path (e.g. whether hidden files are shown).
    func children(for key: String) -> [Entry]? {
        lock.lock(); defer { lock.unlock() }
        return store[key]
    }

    func setChildren(_ entries: [Entry], for key: String) {
        lock.lock()
        store[key] = entries
        lock.unlock()
        scheduleSave()
    }

    private func scheduleSave() {
        saveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.save() }
        saveWorkItem = item
        ioQueue.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func save() {
        lock.lock()
        let snapshot = store
        lock.unlock()
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
