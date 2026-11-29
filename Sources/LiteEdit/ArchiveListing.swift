import Foundation

/// Lists the contents of a zip-based archive (`.zip`, `.jar`, and
/// zip-packaged document formats like `.xlsx`/`.docx`/`.pptx`) as a plain
/// text tree — names, sizes and modified dates — without decompressing or
/// reading the archive's actual payload. Only the zip's trailing central
/// directory is read (just headers + names), which stays small regardless
/// of how large or numerous the archive's contents are.
enum ArchiveListing {
    /// Reads just the first 4 bytes to check for a zip local-file-header or
    /// empty-archive signature — cheap regardless of file size, and avoids
    /// reading the rest of the file at all for non-zip formats.
    static func isZipArchive(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count == 4 else { return false }
        let bytes = [UInt8](header)
        return bytes == [0x50, 0x4B, 0x03, 0x04] || bytes == [0x50, 0x4B, 0x05, 0x06]
    }

    /// Caps how many entries are parsed/shown so a pathological archive
    /// (tens of thousands of entries) can't make this slow or the tab huge.
    private static let maxEntries = 3000

    /// A central-directory record — not just listing metadata, but enough
    /// (`localHeaderOffset`, `compressionMethod`, `compressedSize`) for
    /// `OfficeDocument` to locate and decompress one specific entry's data
    /// without touching anything else in the archive.
    struct Entry {
        let path: [String]
        let isDirectory: Bool
        let size: Int
        let compressedSize: Int
        let compressionMethod: Int
        let localHeaderOffset: Int
        let modified: Date?

        var fullPath: String { path.joined(separator: "/") }
    }

    /// Central-directory entries for a zip-based file (names, sizes, and
    /// where each entry's data lives), or `nil` if it isn't a zip / its
    /// central directory couldn't be parsed. Still reads only the trailing
    /// central directory, not the entries' actual (possibly large) data.
    static func zipEntries(at url: URL) -> [Entry]? {
        readEntries(at: url)?.entries
    }

    private final class Node {
        var isDirectory: Bool
        var size: Int?
        var modified: Date?
        var children: [String: Node] = [:]
        init(isDirectory: Bool) { self.isDirectory = isDirectory }
    }

    /// Returns a formatted text tree of the archive's contents, or `nil` if
    /// it couldn't be parsed as zip (corrupt, zip64, encrypted/odd central
    /// directory, …) — callers should fall back to the generic
    /// unsupported-format message in that case.
    static func textTree(for url: URL) -> String? {
        guard let (entries, truncated) = readEntries(at: url) else { return nil }
        guard !entries.isEmpty else { return "Empty archive" }

        let root = Node(isDirectory: true)
        for entry in entries {
            var node = root
            for (i, component) in entry.path.enumerated() {
                let isLast = i == entry.path.count - 1
                let child = node.children[component] ?? Node(isDirectory: !isLast || entry.isDirectory)
                if isLast {
                    child.isDirectory = entry.isDirectory
                    child.size = entry.isDirectory ? nil : entry.size
                    child.modified = entry.modified
                }
                node.children[component] = child
                node = child
            }
        }

        var rows: [(prefixAndName: String, size: Int?, modified: Date?)] = []
        render(root, prefix: "", into: &rows)

        let maxWidth = rows.map { $0.prefixAndName.count }.max() ?? 0
        let byteFormatter = ByteCountFormatter()
        byteFormatter.countStyle = .file
        byteFormatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]

        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"

        var lines = [entries.count == 1 ? "1 entry" : "\(entries.count) entries", ""]
        for row in rows {
            let padded = row.prefixAndName.padding(toLength: maxWidth + 2, withPad: " ", startingAt: 0)
            guard let size = row.size else {
                lines.append(row.prefixAndName)
                continue
            }
            let sizeStr = byteFormatter.string(fromByteCount: Int64(size))
                .padding(toLength: 10, withPad: " ", startingAt: 0)
            let dateStr = row.modified.map(dateFormatter.string(from:)) ?? ""
            lines.append(padded + sizeStr + dateStr)
        }
        if truncated {
            lines.append("")
            lines.append("… truncated after \(maxEntries) entries")
        }
        return lines.joined(separator: "\n")
    }

    private static func render(_ node: Node, prefix: String, into rows: inout [(prefixAndName: String, size: Int?, modified: Date?)]) {
        let sorted = node.children.sorted { a, b in
            if a.value.isDirectory != b.value.isDirectory { return a.value.isDirectory }
            return a.key.localizedCaseInsensitiveCompare(b.key) == .orderedAscending
        }
        for (i, pair) in sorted.enumerated() {
            let (name, child) = pair
            let isLastChild = i == sorted.count - 1
            let connector = isLastChild ? "└─ " : "├─ "
            let displayName = child.isDirectory ? name + "/" : name
            rows.append((prefix + connector + displayName, child.isDirectory ? nil : (child.size ?? 0), child.modified))
            if child.isDirectory {
                render(child, prefix: prefix + (isLastChild ? "   " : "│  "), into: &rows)
            }
        }
    }

    // MARK: - Zip central directory parsing

    /// Reads the end-of-central-directory record (in the last ~64KB of the
    /// file) to locate the central directory, then reads just that —
    /// never the compressed entry data itself.
    private static func readEntries(at url: URL) -> (entries: [Entry], truncated: Bool)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard let fileSize = try? handle.seekToEnd(), fileSize >= 22 else { return nil }

        let tailSize = min(fileSize, UInt64(22 + 65536))
        guard (try? handle.seek(toOffset: fileSize - tailSize)) != nil,
              let tailData = try? handle.read(upToCount: Int(tailSize))
        else { return nil }
        let tail = [UInt8](tailData)

        guard let eocd = findEOCD(in: tail) else { return nil }
        let cdSize = readUInt32LE(tail, eocd + 12)
        let cdOffset = readUInt32LE(tail, eocd + 16)
        guard cdOffset != 0xFFFFFFFF, cdSize != 0xFFFFFFFF else { return nil } // zip64 — not handled

        guard (try? handle.seek(toOffset: UInt64(cdOffset))) != nil,
              let cdData = try? handle.read(upToCount: Int(cdSize)), cdData.count == Int(cdSize)
        else { return nil }

        return parseCentralDirectory([UInt8](cdData))
    }

    private static func findEOCD(in bytes: [UInt8]) -> Int? {
        guard bytes.count >= 22 else { return nil }
        var i = bytes.count - 22
        while i >= 0 {
            if bytes[i] == 0x50, bytes[i + 1] == 0x4B, bytes[i + 2] == 0x05, bytes[i + 3] == 0x06 {
                return i
            }
            i -= 1
        }
        return nil
    }

    private static func parseCentralDirectory(_ bytes: [UInt8]) -> (entries: [Entry], truncated: Bool) {
        var entries: [Entry] = []
        var pos = 0
        while pos + 46 <= bytes.count, entries.count < maxEntries {
            guard bytes[pos] == 0x50, bytes[pos + 1] == 0x4B, bytes[pos + 2] == 0x01, bytes[pos + 3] == 0x02 else { break }

            let compressionMethod = Int(readUInt16LE(bytes, pos + 10))
            let modTime = readUInt16LE(bytes, pos + 12)
            let modDate = readUInt16LE(bytes, pos + 14)
            let compressedSize = readUInt32LE(bytes, pos + 20)
            let uncompressedSize = readUInt32LE(bytes, pos + 24)
            let nameLen = Int(readUInt16LE(bytes, pos + 28))
            let extraLen = Int(readUInt16LE(bytes, pos + 30))
            let commentLen = Int(readUInt16LE(bytes, pos + 32))
            let localHeaderOffset = readUInt32LE(bytes, pos + 42)

            let nameStart = pos + 46
            guard nameStart + nameLen <= bytes.count else { break }
            let name = String(decoding: bytes[nameStart..<(nameStart + nameLen)], as: UTF8.self)

            let isDirectory = name.hasSuffix("/")
            let components = name.split(separator: "/").map(String.init)
            if !components.isEmpty {
                entries.append(Entry(
                    path: components,
                    isDirectory: isDirectory,
                    size: Int(uncompressedSize),
                    compressedSize: Int(compressedSize),
                    compressionMethod: compressionMethod,
                    localHeaderOffset: Int(localHeaderOffset),
                    modified: dosDateTimeToDate(modDate, modTime)
                ))
            }

            pos = nameStart + nameLen + extraLen + commentLen
        }
        return (entries, pos + 46 <= bytes.count && entries.count >= maxEntries)
    }

    private static func readUInt16LE(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func dosDateTimeToDate(_ date: UInt16, _ time: UInt16) -> Date? {
        guard date > 0 else { return nil }
        let year = Int((date >> 9) & 0x7F) + 1980
        let month = Int((date >> 5) & 0xF)
        let day = Int(date & 0x1F)
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }

        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = Int((time >> 11) & 0x1F)
        comps.minute = Int((time >> 5) & 0x3F)
        comps.second = Int(time & 0x1F) * 2
        return Calendar(identifier: .gregorian).date(from: comps)
    }
}
