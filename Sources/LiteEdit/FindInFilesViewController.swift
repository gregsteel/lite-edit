import AppKit

protocol FindInFilesDelegate: AnyObject {
    func findInFilesDidSelectMatch(_ url: URL, line: Int, column: Int, length: Int)
}

// MARK: - Result model

final class FileSearchMatch: NSObject {
    let lineNumber: Int
    /// UTF-16 offset of the match within `lineText`.
    let column: Int
    /// UTF-16 length of the match.
    let length: Int
    /// The full line, for display.
    let lineText: String

    init(lineNumber: Int, column: Int, length: Int, lineText: String) {
        self.lineNumber = lineNumber
        self.column = column
        self.length = length
        self.lineText = lineText
    }

    var highlightRange: NSRange { NSRange(location: column, length: length) }
}

final class FileSearchResult: NSObject {
    let url: URL
    let relativePath: String
    let matches: [FileSearchMatch]

    init(url: URL, relativePath: String, matches: [FileSearchMatch]) {
        self.url = url
        self.relativePath = relativePath
        self.matches = matches
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? FileSearchResult else { return false }
        return other.url.path == url.path
    }
    override var hash: Int { url.path.hashValue }
}

// MARK: - Search engine

final class FileSearcher {
    private static let binaryExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "bmp", "tiff", "ico", "icns", "pdf",
        "zip", "gz", "tar", "dylib", "a", "o", "so", "exe", "bin",
        "woff", "woff2", "ttf", "otf", "mp4", "mov", "mp3", "wav", "sqlite", "db",
    ]

    /// Walks `rootURL` looking for plain-text matches of `query`. Runs
    /// synchronously — call from a background queue. Checks `isCancelled`
    /// between files so a superseded search can bail out early.
    static func search(
        query: String,
        caseSensitive: Bool,
        in rootURL: URL,
        maxMatchesPerFile: Int = 200,
        maxTotalMatches: Int = 2000,
        isCancelled: () -> Bool
    ) -> [FileSearchResult] {
        guard !query.isEmpty else { return [] }

        var results: [FileSearchResult] = []
        var totalMatches = 0
        let fm = FileManager.default
        let rootPath = rootURL.standardizedFileURL.path
        let options: FileManager.DirectoryEnumerationOptions = FileItem.showHiddenFiles ? [] : [.skipsHiddenFiles]

        guard let enumerator = fm.enumerator(
            at: rootURL, includingPropertiesForKeys: [.isDirectoryKey], options: options
        ) else { return [] }

        for entry in enumerator {
            if isCancelled() { break }
            guard let url = entry as? URL else { continue }
            let name = url.lastPathComponent
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false

            if isDir {
                if FileItem.skippedDirs.contains(name) { enumerator.skipDescendants() }
                continue
            }
            if FileItem.skippedDirs.contains(name) { continue }
            guard !binaryExtensions.contains(url.pathExtension.lowercased()) else { continue }

            guard let data = try? Data(contentsOf: url), data.count < 5_000_000,
                  let text = String(data: data, encoding: .utf8) else { continue }

            let matches = matchesIn(text: text, query: query, caseSensitive: caseSensitive, cap: maxMatchesPerFile)
            guard !matches.isEmpty else { continue }

            let relative = String(url.standardizedFileURL.path.dropFirst(rootPath.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            results.append(FileSearchResult(url: url, relativePath: relative, matches: matches))
            totalMatches += matches.count
            if totalMatches >= maxTotalMatches { break }
        }

        return results.sorted { $0.relativePath.localizedCaseInsensitiveCompare($1.relativePath) == .orderedAscending }
    }

    private static func matchesIn(text: String, query: String, caseSensitive: Bool, cap: Int) -> [FileSearchMatch] {
        var matches: [FileSearchMatch] = []
        let needle = caseSensitive ? query : query.lowercased()

        for (i, line) in text.components(separatedBy: "\n").enumerated() {
            if matches.count >= cap { break }
            let haystack = caseSensitive ? line : line.lowercased()
            var searchStart = haystack.startIndex
            while let found = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
                let r = NSRange(found, in: line)
                matches.append(FileSearchMatch(lineNumber: i + 1, column: r.location, length: r.length, lineText: line))
                searchStart = found.upperBound
                if matches.count >= cap { break }
            }
        }
        return matches
    }
}

// MARK: - ripgrep-backed search engine

/// Shells out to `rg` (ripgrep) when it's installed: a parallel, SIMD-
/// optimized search that's dramatically faster than the pure-Swift walker
/// above on large trees, and respects `.gitignore` for free. Returns `nil`
/// (never an empty array) when `rg` isn't available or fails to launch, so
/// the caller knows to fall back to `FileSearcher`.
final class RipgrepSearcher {
    /// GUI apps on macOS often launch with a minimal `PATH` that excludes
    /// Homebrew, so common install locations are checked explicitly before
    /// falling back to a `which` lookup in whatever `PATH` the app did get.
    static let executablePath: String? = {
        let candidates = ["/opt/homebrew/bin/rg", "/usr/local/bin/rg", "/opt/local/bin/rg", "/usr/bin/rg"]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) { return path }

        let which = Process()
        which.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        which.arguments = ["rg"]
        let pipe = Pipe()
        which.standardOutput = pipe
        which.standardError = FileHandle.nullDevice
        guard (try? which.run()) != nil else { return nil }
        which.waitUntilExit()
        guard which.terminationStatus == 0 else { return nil }
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
        let path = output?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (path?.isEmpty == false) ? path : nil
    }()

    static func search(
        query: String,
        caseSensitive: Bool,
        in rootURL: URL,
        maxMatchesPerFile: Int = 200,
        maxTotalMatches: Int = 2000,
        isCancelled: () -> Bool
    ) -> [FileSearchResult]? {
        guard let rg = executablePath, !query.isEmpty else { return nil }

        var args = ["--json", "--fixed-strings", "--max-filesize", "5M"]
        if !caseSensitive { args.append("--ignore-case") }
        if FileItem.showHiddenFiles { args.append("--hidden") }
        for dir in FileItem.skippedDirs { args += ["--glob", "!\(dir)"] }
        args += ["--", query, rootURL.path]

        let process = Process()
        process.executableURL = URL(fileURLWithPath: rg)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let stdout = Pipe()
        process.standardOutput = stdout

        do { try process.run() } catch { return nil }

        var matchesByPath: [String: [FileSearchMatch]] = [:]
        var pathOrder: [String] = []
        var total = 0
        var buffer = Data()
        let handle = stdout.fileHandleForReading

        outer: while true {
            if isCancelled() { process.terminate(); break }
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)

            while let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let event = parseMatchEvent(lineData) else { continue }

                var existing = matchesByPath[event.path] ?? []
                if existing.isEmpty { pathOrder.append(event.path) }
                for sm in event.submatches {
                    guard existing.count < maxMatchesPerFile else { break }
                    let (col, len) = utf16Range(in: event.lineText, byteStart: sm.start, byteEnd: sm.end)
                    existing.append(FileSearchMatch(lineNumber: event.lineNumber, column: col, length: len, lineText: event.lineText))
                    total += 1
                }
                matchesByPath[event.path] = existing
                if total >= maxTotalMatches { process.terminate(); break outer }
            }
        }
        process.waitUntilExit()

        let rootPath = rootURL.standardizedFileURL.path
        return pathOrder.compactMap { path -> FileSearchResult? in
            guard let matches = matchesByPath[path], !matches.isEmpty else { return nil }
            let url = URL(fileURLWithPath: path)
            let relative = String(url.standardizedFileURL.path.dropFirst(rootPath.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return FileSearchResult(url: url, relativePath: relative, matches: matches)
        }.sorted { $0.relativePath.localizedCaseInsensitiveCompare($1.relativePath) == .orderedAscending }
    }

    private struct MatchEvent {
        let path: String
        let lineNumber: Int
        let lineText: String
        let submatches: [(start: Int, end: Int)]
    }

    private static func parseMatchEvent(_ lineData: Data) -> MatchEvent? {
        guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              obj["type"] as? String == "match",
              let data = obj["data"] as? [String: Any],
              let pathObj = data["path"] as? [String: Any], let path = pathObj["text"] as? String,
              let lineObj = data["lines"] as? [String: Any], let rawLine = lineObj["text"] as? String,
              let lineNumber = data["line_number"] as? Int,
              let rawSubmatches = data["submatches"] as? [[String: Any]]
        else { return nil }

        let lineText = rawLine.hasSuffix("\n") ? String(rawLine.dropLast()) : rawLine
        let submatches: [(start: Int, end: Int)] = rawSubmatches.compactMap { sm in
            guard let start = sm["start"] as? Int, let end = sm["end"] as? Int else { return nil }
            return (start, end)
        }
        return MatchEvent(path: path, lineNumber: lineNumber, lineText: lineText, submatches: submatches)
    }

    /// `rg`'s submatch offsets are byte offsets into the line's UTF-8
    /// representation; convert to UTF-16 (NSString) offset + length.
    private static func utf16Range(in line: String, byteStart: Int, byteEnd: Int) -> (Int, Int) {
        let bytes = Array(line.utf8)
        guard byteStart >= 0, byteEnd <= bytes.count, byteStart <= byteEnd else { return (0, 0) }
        let prefix = String(decoding: bytes[0..<byteStart], as: UTF8.self)
        let match = String(decoding: bytes[byteStart..<byteEnd], as: UTF8.self)
        return (prefix.utf16.count, match.utf16.count)
    }
}

// MARK: - View controller

final class FindInFilesViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {
    weak var delegate: FindInFilesDelegate?
    var rootURL: URL?

    private var searchField: NSTextField!
    private var caseBtn: NSButton!
    private var statusLabel: NSTextField!
    private var outlineView: NSOutlineView!

    private var results: [FileSearchResult] = []
    private var searchGeneration = 0
    private var pendingSearch: DispatchWorkItem?

    private var caseSensitive: Bool { caseBtn.state == .on }

    override func loadView() {
        let wrapper = NSView()

        searchField = NSTextField()
        searchField.placeholderString = "Search in Files"
        searchField.font = Theme.uiFontSmall
        searchField.focusRingType = .none
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        caseBtn = NSButton(title: "Aa", target: self, action: #selector(toggleCase))
        caseBtn.bezelStyle = .inline
        caseBtn.isBordered = false
        caseBtn.font = Theme.uiFontSmall
        caseBtn.contentTintColor = Theme.tabText
        caseBtn.toolTip = "Match Case"
        caseBtn.setButtonType(.pushOnPushOff)
        caseBtn.translatesAutoresizingMaskIntoConstraints = false

        statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = Theme.uiFontSmall
        statusLabel.textColor = Theme.statusText
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        let sv = NSScrollView()
        sv.translatesAutoresizingMaskIntoConstraints = false
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.borderType = .noBorder
        sv.drawsBackground = false
        sv.scrollerStyle = .overlay

        outlineView = NSOutlineView()
        outlineView.headerView = nil
        outlineView.backgroundColor = Theme.sidebarBg
        outlineView.indentationPerLevel = 14
        outlineView.rowHeight = 20
        outlineView.selectionHighlightStyle = .regular
        outlineView.allowsMultipleSelection = false

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("M"))
        col.isEditable = false
        outlineView.addTableColumn(col)
        outlineView.outlineTableColumn = col
        outlineView.dataSource = self
        outlineView.delegate = self

        sv.documentView = outlineView

        wrapper.addSubview(searchField)
        wrapper.addSubview(caseBtn)
        wrapper.addSubview(statusLabel)
        wrapper.addSubview(sv)

        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 8),
            searchField.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 10),

            caseBtn.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            caseBtn.leadingAnchor.constraint(equalTo: searchField.trailingAnchor, constant: 4),
            caseBtn.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -10),
            caseBtn.widthAnchor.constraint(equalToConstant: 26),

            statusLabel.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 6),
            statusLabel.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 12),
            statusLabel.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -10),

            sv.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 4),
            sv.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            sv.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
        ])

        view = wrapper
    }

    /// Focuses the field and, if given, replaces the query and searches immediately.
    func activate(prefill: String? = nil) {
        if let prefill, !prefill.isEmpty {
            searchField.stringValue = prefill
            runSearch()
        }
        view.window?.makeFirstResponder(searchField)
    }

    // MARK: - Search

    @objc private func toggleCase() {
        caseBtn.contentTintColor = caseSensitive ? .controlAccentColor : Theme.tabText
        runSearch()
    }

    func controlTextDidChange(_ n: Notification) {
        pendingSearch?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.runSearch() }
        pendingSearch = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    private func runSearch() {
        searchGeneration += 1
        let generation = searchGeneration
        let query = searchField.stringValue
        let caseSensitive = self.caseSensitive

        guard let root = rootURL, !query.isEmpty else {
            results = []
            statusLabel.stringValue = ""
            outlineView.reloadData()
            return
        }

        // Clear stale results immediately rather than leaving the previous
        // query's matches on screen while the new search runs.
        results = []
        outlineView.reloadData()
        statusLabel.stringValue = "Searching…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let isCancelled = { self?.searchGeneration != generation }
            let found = RipgrepSearcher.search(query: query, caseSensitive: caseSensitive, in: root, isCancelled: isCancelled)
                ?? FileSearcher.search(query: query, caseSensitive: caseSensitive, in: root, isCancelled: isCancelled)
            DispatchQueue.main.async {
                guard let self = self, self.searchGeneration == generation else { return }
                self.results = found
                self.outlineView.reloadData()
                self.outlineView.expandItem(nil, expandChildren: true)
                let total = found.reduce(0) { $0 + $1.matches.count }
                self.statusLabel.stringValue = total == 0
                    ? "No results"
                    : "\(total) result\(total == 1 ? "" : "s") in \(found.count) file\(found.count == 1 ? "" : "s")"
            }
        }
    }

    // MARK: - NSOutlineViewDataSource

    func outlineView(_ ov: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return results.count }
        return (item as? FileSearchResult)?.matches.count ?? 0
    }

    func outlineView(_ ov: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return results[index] }
        return (item as! FileSearchResult).matches[index]
    }

    func outlineView(_ ov: NSOutlineView, isItemExpandable item: Any) -> Bool {
        item is FileSearchResult
    }

    // MARK: - NSOutlineViewDelegate

    func outlineView(_ ov: NSOutlineView, viewFor col: NSTableColumn?, item: Any) -> NSView? {
        let cell = NSTableCellView()
        let tf = NSTextField(labelWithString: "")
        tf.font = Theme.uiFontSmall
        tf.lineBreakMode = .byTruncatingTail
        tf.usesSingleLineMode = true
        tf.cell?.wraps = false
        tf.cell?.isScrollable = false
        tf.maximumNumberOfLines = 1
        tf.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(tf)
        cell.textField = tf

        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])

        if let file = item as? FileSearchResult {
            tf.textColor = Theme.sidebarText
            let name = (file.relativePath as NSString).lastPathComponent
            let dir = (file.relativePath as NSString).deletingLastPathComponent
            let text = NSMutableAttributedString(string: name, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: Theme.sidebarText,
            ])
            text.append(NSAttributedString(string: " (\(file.matches.count))", attributes: [
                .font: Theme.uiFontSmall, .foregroundColor: Theme.statusText,
            ]))
            if !dir.isEmpty {
                text.append(NSAttributedString(string: "  ·  \(dir)", attributes: [
                    .font: Theme.uiFontSmall, .foregroundColor: Theme.statusText,
                ]))
            }
            tf.attributedStringValue = text
        } else if let match = item as? FileSearchMatch {
            tf.attributedStringValue = snippet(for: match)
        }
        return cell
    }

    /// Builds "N  ...text before MATCH text after..." with the match
    /// highlighted, trimming the line's own leading/trailing whitespace
    /// (so heavy indentation doesn't eat the display window) and then,
    /// for long lines, a further window of context around the match. All
    /// indices are UTF-16 (NSString) units throughout, since
    /// `match.highlightRange` is too. Rendered in a monospaced font so code
    /// reads naturally, matching how other editors show search results.
    private func snippet(for match: FileSearchMatch) -> NSAttributedString {
        let ns = match.lineText as NSString
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

        var start = 0
        while start < ns.length, isTrimmable(ns.character(at: start)) { start += 1 }
        var end = ns.length
        while end > start, isTrimmable(ns.character(at: end - 1)) { end -= 1 }
        let trimmedRange = NSRange(location: start, length: max(0, end - start))

        let window = 60
        var displayRange = trimmedRange
        var prefixEllipsis = false
        var suffixEllipsis = false
        if trimmedRange.length > window * 2 {
            let s = max(trimmedRange.location, match.highlightRange.location - window)
            let e = min(NSMaxRange(trimmedRange), NSMaxRange(match.highlightRange) + window)
            displayRange = NSRange(location: s, length: e - s)
            prefixEllipsis = s > trimmedRange.location
            suffixEllipsis = e < NSMaxRange(trimmedRange)
        }

        let lineNumberPrefix = "\(match.lineNumber)  "
        let bodyPrefix = prefixEllipsis ? "…" : ""
        let bodySuffix = suffixEllipsis ? "…" : ""
        let body = displayRange.length > 0 ? ns.substring(with: displayRange) : ""

        let result = NSMutableAttributedString(
            string: lineNumberPrefix + bodyPrefix + body + bodySuffix,
            attributes: [.font: font, .foregroundColor: Theme.sidebarText]
        )
        result.addAttribute(
            .foregroundColor, value: Theme.statusText,
            range: NSRange(location: 0, length: (lineNumberPrefix as NSString).length)
        )

        let highlightStart = (lineNumberPrefix as NSString).length + (bodyPrefix as NSString).length
            + (match.highlightRange.location - displayRange.location)
        let highlightRange = NSRange(location: highlightStart, length: match.highlightRange.length)
        if highlightRange.location >= 0, NSMaxRange(highlightRange) <= (result.string as NSString).length {
            result.addAttributes(
                [.foregroundColor: Theme.accent, .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .bold)],
                range: highlightRange
            )
        }
        return result
    }

    private func isTrimmable(_ utf16: unichar) -> Bool {
        utf16 == 0x20 || utf16 == 0x09 // space or tab
    }

    func outlineViewSelectionDidChange(_ n: Notification) {
        let row = outlineView.selectedRow
        guard row >= 0, let match = outlineView.item(atRow: row) as? FileSearchMatch,
              let file = outlineView.parent(forItem: match) as? FileSearchResult else { return }
        delegate?.findInFilesDidSelectMatch(file.url, line: match.lineNumber, column: match.column, length: match.length)
    }
}
