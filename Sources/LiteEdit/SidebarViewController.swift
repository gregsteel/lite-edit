import AppKit

protocol SidebarDelegate: AnyObject {
    func sidebarDidSelectFile(_ url: URL, inNewTab: Bool)
    /// A file or folder was renamed/moved in the sidebar; any open tab under
    /// `oldURL` should be remapped to the equivalent path under `newURL`.
    func sidebarDidRenameFile(from oldURL: URL, to newURL: URL)
    /// A file or folder was deleted (moved to Trash) in the sidebar; any open
    /// tab under `url` has lost its on-disk backing.
    func sidebarDidDeleteFile(_ url: URL)
    /// A Find in Files result was selected; open `url` and select the match
    /// at (1-based) `line`, UTF-16 `column` within that line, for `length`.
    func sidebarDidSelectMatch(_ url: URL, line: Int, column: Int, length: Int)
}

final class FileItem: NSObject {
    static var showHiddenFiles = false

    /// Called on the main thread when a background refresh finds that a
    /// cached listing was stale and `children` has been corrected in place.
    static var onBackgroundRefresh: ((FileItem) -> Void)?

    let url: URL
    let isDirectory: Bool
    private var childrenLoaded = false
    var children: [FileItem]?

    var name: String { url.lastPathComponent }

    static let skippedDirs: Set<String> = [
        ".git", ".svn", ".hg", "node_modules", ".build", ".swiftpm",
        "Pods", "DerivedData", ".next", "__pycache__", ".cache",
        "build", "dist", ".DS_Store", ".Trash",
    ]

    init(url: URL, isDir: Bool? = nil) {
        self.url = url
        if let known = isDir {
            self.isDirectory = known
        } else {
            var d: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &d)
            self.isDirectory = d.boolValue
        }
        super.init()
    }

    /// Cache key folds in the hidden-files setting, since that changes what
    /// counts as a "child" for the same path.
    private var cacheKey: String { url.path + (FileItem.showHiddenFiles ? "#h" : "") }

    /// Populates `children` from the on-disk cache (if any) for an instant
    /// expand, then verifies against the real filesystem in the background
    /// and corrects the tree if the cache was stale.
    func loadChildrenIfNeeded() {
        guard isDirectory, !childrenLoaded else { return }
        childrenLoaded = true

        if let cached = DirectoryCache.shared.children(for: cacheKey) {
            children = cached.map { FileItem(url: url.appendingPathComponent($0.name), isDir: $0.isDirectory) }
            refreshFromDiskInBackground()
        } else {
            children = FileItem.scanDisk(at: url)
            cacheCurrentChildren()
        }
    }

    private func cacheCurrentChildren() {
        let entries = (children ?? []).map { DirectoryCache.Entry(name: $0.name, isDirectory: $0.isDirectory) }
        DirectoryCache.shared.setChildren(entries, for: cacheKey)
    }

    /// Whether this directory's children have actually been loaded (i.e. it
    /// was expanded at some point) — an unloaded directory has nothing
    /// in-memory worth refreshing.
    var hasLoadedChildren: Bool { childrenLoaded }

    /// Re-scans this directory in the background if (and only if) it's
    /// already loaded, correcting `children` in place and notifying
    /// `onBackgroundRefresh` when something actually changed. A no-op for
    /// directories that were never expanded, so a filesystem change under
    /// an unexpanded folder costs nothing — it'll scan fresh the first time
    /// it's expanded anyway.
    func refreshIfLoaded() {
        guard childrenLoaded else { return }
        refreshFromDiskInBackground()
    }

    private func refreshFromDiskInBackground() {
        let dirURL = url
        let key = cacheKey
        let cachedNames = Set((children ?? []).map { $0.name })

        DispatchQueue.global(qos: .utility).async {
            let fresh = FileItem.scanDisk(at: dirURL)
            let freshNames = Set(fresh.map { $0.name })

            guard freshNames != cachedNames else {
                DirectoryCache.shared.setChildren(
                    fresh.map { DirectoryCache.Entry(name: $0.name, isDirectory: $0.isDirectory) }, for: key
                )
                return
            }
            DispatchQueue.main.async {
                self.children = fresh
                self.cacheCurrentChildren()
                FileItem.onBackgroundRefresh?(self)
            }
        }
    }

    private static func scanDisk(at url: URL) -> [FileItem] {
        let fm = FileManager.default
        let options: FileManager.DirectoryEnumerationOptions = FileItem.showHiddenFiles ? [] : [.skipsHiddenFiles]
        guard let items = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: options
        ) else { return [] }

        return items
            .filter { !FileItem.skippedDirs.contains($0.lastPathComponent) }
            .sorted {
                let aDir = (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let bDir = (try? $1.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if aDir != bDir { return aDir }
                return $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
            }
            .map {
                let isDir = (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                return FileItem(url: $0, isDir: isDir)
            }
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? FileItem else { return false }
        return other.url.path == url.path
    }

    override var hash: Int { url.path.hashValue }
}

// MARK: - Custom outline view that intercepts Cmd+Click

private final class SidebarOutlineView: NSOutlineView {
    var onCmdClick: ((_ row: Int) -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            let pt = convert(event.locationInWindow, from: nil)
            let row = self.row(at: pt)
            if row >= 0 {
                onCmdClick?(row)
                return
            }
        }
        super.mouseDown(with: event)
    }
}

// MARK: - Sidebar

final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    weak var sidebarDelegate: SidebarDelegate?

    private var outlineView: SidebarOutlineView!
    private var headerLabel: NSTextField!
    private var rootItem: FileItem?
    private var rootItems: [FileItem] = []
    private(set) var rootFolderURL: URL?
    private var suppressSelectionCallback = false
    let gitStatus = GitStatusStore()
    private var folderWatcher: FolderWatcher?

    private var explorerModeBtn: NSButton!
    private var searchModeBtn: NSButton!
    private var explorerContainer: NSView!
    private var searchContainer: NSView!
    private let findInFilesVC = FindInFilesViewController()
    private enum Mode { case explorer, search }
    private var mode: Mode = .explorer

    override func loadView() {
        let wrapper = NSView()
        wrapper.wantsLayer = true
        wrapper.layer?.backgroundColor = Theme.sidebarBg.cgColor
        wrapper.appearance = NSAppearance(named: .darkAqua)

        func modeButton(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
            let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(), target: self, action: action)
            b.bezelStyle = .inline
            b.isBordered = false
            b.imageScaling = .scaleProportionallyDown
            b.toolTip = tip
            b.translatesAutoresizingMaskIntoConstraints = false
            return b
        }
        explorerModeBtn = modeButton("folder", "Explorer", #selector(showExplorerMode))
        searchModeBtn = modeButton("magnifyingglass", "Search", #selector(showSearchModeFromButton))
        wrapper.addSubview(explorerModeBtn)
        wrapper.addSubview(searchModeBtn)

        explorerContainer = NSView()
        explorerContainer.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(explorerContainer)

        headerLabel = NSTextField(labelWithString: "EXPLORER")
        headerLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        headerLabel.textColor = Theme.sidebarText.withAlphaComponent(0.5)
        headerLabel.translatesAutoresizingMaskIntoConstraints = false
        explorerContainer.addSubview(headerLabel)

        let sv = NSScrollView()
        sv.translatesAutoresizingMaskIntoConstraints = false
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.borderType = .noBorder
        sv.drawsBackground = false
        sv.scrollerStyle = .overlay

        outlineView = SidebarOutlineView()
        outlineView.headerView = nil
        outlineView.backgroundColor = Theme.sidebarBg
        outlineView.indentationPerLevel = 16
        outlineView.rowHeight = 24
        outlineView.selectionHighlightStyle = .regular
        outlineView.allowsMultipleSelection = false

        outlineView.onCmdClick = { [weak self] row in
            self?.handleNewTab(row: row)
        }

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("F"))
        col.isEditable = false
        outlineView.addTableColumn(col)
        outlineView.outlineTableColumn = col

        outlineView.dataSource = self
        outlineView.delegate = self

        FileItem.onBackgroundRefresh = { [weak self] item in
            guard let self = self else { return }
            if item.url == self.rootFolderURL {
                self.rootItems = item.children ?? []
                self.outlineView.reloadData()
            } else if self.outlineView.row(forItem: item) >= 0 {
                self.outlineView.reloadItem(item, reloadChildren: true)
            }
        }

        let contextMenu = NSMenu()
        contextMenu.delegate = self
        outlineView.menu = contextMenu

        sv.documentView = outlineView
        explorerContainer.addSubview(sv)

        findInFilesVC.delegate = self
        searchContainer = findInFilesVC.view
        searchContainer.translatesAutoresizingMaskIntoConstraints = false
        searchContainer.isHidden = true
        wrapper.addSubview(searchContainer)

        NSLayoutConstraint.activate([
            explorerModeBtn.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 8),
            explorerModeBtn.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 10),
            explorerModeBtn.widthAnchor.constraint(equalToConstant: 22),
            explorerModeBtn.heightAnchor.constraint(equalToConstant: 18),

            searchModeBtn.centerYAnchor.constraint(equalTo: explorerModeBtn.centerYAnchor),
            searchModeBtn.leadingAnchor.constraint(equalTo: explorerModeBtn.trailingAnchor, constant: 6),
            searchModeBtn.widthAnchor.constraint(equalToConstant: 22),
            searchModeBtn.heightAnchor.constraint(equalToConstant: 18),

            explorerContainer.topAnchor.constraint(equalTo: explorerModeBtn.bottomAnchor, constant: 4),
            explorerContainer.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            explorerContainer.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            explorerContainer.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),

            searchContainer.topAnchor.constraint(equalTo: explorerContainer.topAnchor),
            searchContainer.leadingAnchor.constraint(equalTo: explorerContainer.leadingAnchor),
            searchContainer.trailingAnchor.constraint(equalTo: explorerContainer.trailingAnchor),
            searchContainer.bottomAnchor.constraint(equalTo: explorerContainer.bottomAnchor),

            headerLabel.topAnchor.constraint(equalTo: explorerContainer.topAnchor, constant: 4),
            headerLabel.leadingAnchor.constraint(equalTo: explorerContainer.leadingAnchor, constant: 14),

            sv.topAnchor.constraint(equalTo: headerLabel.bottomAnchor, constant: 8),
            sv.leadingAnchor.constraint(equalTo: explorerContainer.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: explorerContainer.trailingAnchor),
            sv.bottomAnchor.constraint(equalTo: explorerContainer.bottomAnchor),
        ])

        updateModeUI()
        view = wrapper
    }

    // MARK: - Explorer / Search mode switching

    @objc private func showExplorerMode() { setMode(.explorer) }
    @objc private func showSearchModeFromButton() { setMode(.search); findInFilesVC.activate() }

    private func setMode(_ newMode: Mode) {
        mode = newMode
        updateModeUI()
    }

    private func updateModeUI() {
        explorerContainer.isHidden = mode != .explorer
        searchContainer.isHidden = mode != .search
        explorerModeBtn.contentTintColor = mode == .explorer ? .controlAccentColor : Theme.tabText
        searchModeBtn.contentTintColor = mode == .search ? .controlAccentColor : Theme.tabText
    }

    /// Switches to Find in Files, focusing the query field — prefilled when given.
    func showFindInFiles(prefill: String? = nil) {
        setMode(.search)
        findInFilesVC.activate(prefill: prefill)
    }

    deinit {
        folderWatcher?.stop()
    }

    func toggleHiddenFiles() {
        FileItem.showHiddenFiles.toggle()
        refreshTree()
    }

    func openFolder(_ url: URL) {
        rootFolderURL = url
        findInFilesVC.rootURL = url
        let root = FileItem(url: url, isDir: true)
        root.loadChildrenIfNeeded()
        rootItem = root
        rootItems = root.children ?? []
        headerLabel.stringValue = url.lastPathComponent.uppercased()
        outlineView.reloadData()
        gitStatus.setFolder(url)
        refreshGitStatus()

        folderWatcher?.stop()
        folderWatcher = FolderWatcher(url: url) { [weak self] changedPaths in
            self?.handleFileSystemChange(changedPaths)
        }
    }

    /// Called when the watched tree reports directories as changed. Only
    /// re-scans directories that are actually loaded (i.e. currently
    /// expanded, or the root) — collapsed folders elsewhere under the
    /// watched root are left untouched and will scan fresh the first time
    /// they're expanded. This avoids rebuilding and redrawing the whole
    /// outline view for every unrelated write under a broad watch root.
    private func handleFileSystemChange(_ changedPaths: Set<String>) {
        guard let rootURL = rootFolderURL else { return }
        for path in changedPaths {
            if path == rootURL.path {
                rootItem?.refreshIfLoaded()
            } else if let item = findLoadedItem(forPath: path) {
                item.refreshIfLoaded()
            }
        }
        refreshGitStatus()
    }

    /// Finds the `FileItem` for `path` among directories that are actually
    /// loaded in the current tree, descending only into already-expanded
    /// subtrees (an unloaded directory can't contain a loaded descendant).
    private func findLoadedItem(forPath path: String, in items: [FileItem]? = nil) -> FileItem? {
        for item in (items ?? rootItems) {
            if item.url.path == path { return item }
            guard item.isDirectory, item.hasLoadedChildren,
                  let children = item.children,
                  path.hasPrefix(item.url.path + "/")
            else { continue }
            if let found = findLoadedItem(forPath: path, in: children) { return found }
        }
        return nil
    }

    /// Rebuilds the file tree from disk, preserving expansion and selection
    /// (FileItem equality is by path, so NSOutlineView keeps expanded nodes).
    func refreshTree() {
        guard let rootURL = rootFolderURL else { return }
        let selectedURL = (outlineView.item(atRow: outlineView.selectedRow) as? FileItem)?.url

        let root = FileItem(url: rootURL, isDir: true)
        root.loadChildrenIfNeeded()
        rootItem = root
        rootItems = root.children ?? []
        outlineView.reloadData()

        if let selectedURL, let row = rowForURL(selectedURL) {
            suppressSelectionCallback = true
            outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            suppressSelectionCallback = false
        }

        refreshGitStatus()
    }

    private func rowForURL(_ url: URL) -> Int? {
        let row = outlineView.row(forItem: FileItem(url: url))
        return row >= 0 ? row : nil
    }

    func refreshGitStatus() {
        gitStatus.refresh(immediate: false) { [weak self] in
            self?.reloadVisibleIcons()
        }
    }

    private func reloadVisibleIcons() {
        let rows = IndexSet(integersIn: 0..<outlineView.numberOfRows)
        outlineView.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
    }

    /// Expand parent directories and select the row matching `url`.
    func revealFile(_ url: URL) {
        guard let root = rootFolderURL else { return }
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard url.path.hasPrefix(rootPath) else { return }

        let relative = String(url.path.dropFirst(rootPath.count))
        let components = relative.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return }

        var currentItems = rootItems

        for (i, name) in components.enumerated() {
            guard let match = currentItems.first(where: { $0.name == name }) else { return }

            if i < components.count - 1 {
                guard match.isDirectory else { return }
                match.loadChildrenIfNeeded()
                outlineView.expandItem(match)
                currentItems = match.children ?? []
            } else {
                let row = outlineView.row(forItem: match)
                guard row >= 0 else { return }
                suppressSelectionCallback = true
                outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                outlineView.scrollRowToVisible(row)
                suppressSelectionCallback = false
            }
        }
    }

    // MARK: - New tab handling

    private func handleNewTab(row: Int) {
        guard let fi = outlineView.item(atRow: row) as? FileItem, !fi.isDirectory else { return }
        sidebarDelegate?.sidebarDidSelectFile(fi.url, inNewTab: true)
    }

    @objc private func contextOpenInNewTab(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0 else { return }
        handleNewTab(row: row)
    }

    // MARK: - Data source

    func outlineView(_ ov: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return rootItems.count }
        guard let fi = item as? FileItem else { return 0 }
        fi.loadChildrenIfNeeded()
        return fi.children?.count ?? 0
    }

    func outlineView(_ ov: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return rootItems[index] }
        return (item as! FileItem).children![index]
    }

    func outlineView(_ ov: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? FileItem)?.isDirectory ?? false
    }

    // MARK: - Delegate

    func outlineView(_ ov: NSOutlineView, viewFor col: NSTableColumn?, item: Any) -> NSView? {
        guard let fi = item as? FileItem else { return nil }

        let cell = NSTableCellView()
        let iv = NSImageView()
        iv.translatesAutoresizingMaskIntoConstraints = false
        let git = fi.isDirectory ? nil : gitStatus.status(for: fi.url)
        let iconName = fi.isDirectory ? "folder.fill" : fileIcon(fi.url)
        iv.image = NSImage(systemSymbolName: iconName, accessibilityDescription: nil)
        iv.contentTintColor = iconTint(fi: fi, git: git)
        iv.imageScaling = .scaleProportionallyDown

        let tf = NSTextField(labelWithString: fi.name)
        tf.font = Theme.uiFontSmall
        tf.textColor = textColor(fi: fi, git: git)
        tf.lineBreakMode = .byTruncatingTail
        tf.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(iv)
        cell.addSubview(tf)
        cell.imageView = iv
        cell.textField = tf

        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: 16),
            iv.heightAnchor.constraint(equalToConstant: 16),
            tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func outlineViewSelectionDidChange(_ n: Notification) {
        guard !suppressSelectionCallback else { return }
        let row = outlineView.selectedRow
        guard row >= 0, let fi = outlineView.item(atRow: row) as? FileItem, !fi.isDirectory else { return }
        sidebarDelegate?.sidebarDidSelectFile(fi.url, inNewTab: false)
    }

    private func fileIcon(_ url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "swift":                        return "swift"
        case "html", "htm":                  return "globe"
        case "css", "scss":                  return "paintbrush"
        case "json":                         return "curlybraces"
        case "md", "markdown":               return "doc.richtext"
        case "sh", "bash", "zsh":            return "terminal"
        case "png", "jpg", "jpeg", "gif":    return "photo"
        case "pdf":                          return "doc.fill"
        case "zip", "tar", "gz":             return "archivebox"
        case "js", "ts", "jsx", "tsx":       return "chevron.left.forwardslash.chevron.right"
        case "py":                           return "text.word.spacing"
        case "rs":                           return "gearshape.2"
        case "go":                           return "arrow.right.arrow.left"
        case "yml", "yaml", "toml":          return "list.bullet.indent"
        default:                             return "doc"
        }
    }

    private func iconTint(fi: FileItem, git: GitFileStatus?) -> NSColor {
        if fi.isDirectory {
            return NSColor(srgbRed: 0.4, green: 0.85, blue: 0.94, alpha: 1)
        }
        switch git {
        case .modified: return Theme.gitModified
        case .added:    return Theme.gitAdded
        case .deleted:  return Theme.gitDeleted
        case nil:       return Theme.sidebarText
        }
    }

    private func textColor(fi: FileItem, git: GitFileStatus?) -> NSColor {
        switch git {
        case .modified: return Theme.gitModified
        case .added:    return Theme.gitAdded
        case .deleted:  return Theme.gitDeleted
        case nil:       return Theme.sidebarText
        }
    }
}

// MARK: - Context menu

extension SidebarViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outlineView.clickedRow
        guard row >= 0, let fi = outlineView.item(atRow: row) as? FileItem else {
            guard rootFolderURL != nil else { return }
            menu.addItem(menuItem("New File...", #selector(contextNewFile(_:))))
            return
        }

        if !fi.isDirectory {
            menu.addItem(menuItem("Open", #selector(contextOpen(_:))))
            menu.addItem(menuItem("Open in New Tab", #selector(contextOpenInNewTab(_:))))
            menu.addItem(menuItem("Open in Default App", #selector(contextOpenInDefaultApp(_:))))
            menu.addItem(.separator())
        } else {
            menu.addItem(menuItem("New File...", #selector(contextNewFile(_:))))
            menu.addItem(.separator())
        }

        menu.addItem(menuItem("Reveal in Finder", #selector(contextRevealInFinder(_:))))
        menu.addItem(.separator())
        menu.addItem(menuItem("Rename...", #selector(contextRename(_:))))
        menu.addItem(menuItem("Delete...", #selector(contextDelete(_:))))
    }

    private func menuItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
        mi.target = self
        return mi
    }

    @objc private func contextOpen(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0, let fi = outlineView.item(atRow: row) as? FileItem, !fi.isDirectory else { return }
        sidebarDelegate?.sidebarDidSelectFile(fi.url, inNewTab: false)
    }

    @objc private func contextOpenInDefaultApp(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0, let fi = outlineView.item(atRow: row) as? FileItem, !fi.isDirectory else { return }
        NSWorkspace.shared.open(fi.url)
    }

    @objc private func contextRevealInFinder(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0, let fi = outlineView.item(atRow: row) as? FileItem else { return }
        NSWorkspace.shared.activateFileViewerSelecting([fi.url])
    }

    @objc private func contextNewFile(_ sender: Any?) {
        let row = outlineView.clickedRow
        let parentURL: URL
        if row >= 0, let fi = outlineView.item(atRow: row) as? FileItem {
            parentURL = fi.isDirectory ? fi.url : fi.url.deletingLastPathComponent()
        } else if let root = rootFolderURL {
            parentURL = root
        } else { return }

        promptForName(title: "New File", message: "Enter a name for the new file:", defaultValue: "") { [weak self] name in
            guard let self = self, let name = name, !name.isEmpty else { return }
            let newURL = parentURL.appendingPathComponent(name)
            guard !FileManager.default.fileExists(atPath: newURL.path) else {
                self.showAlert("\"\(name)\" already exists.")
                return
            }
            guard FileManager.default.createFile(atPath: newURL.path, contents: Data()) else {
                self.showAlert("Couldn't create \"\(name)\".")
                return
            }
            self.refreshTree()
            self.sidebarDelegate?.sidebarDidSelectFile(newURL, inNewTab: false)
        }
    }

    @objc private func contextRename(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0, let fi = outlineView.item(atRow: row) as? FileItem else { return }

        promptForName(title: "Rename", message: "Enter a new name for \"\(fi.name)\":", defaultValue: fi.name) { [weak self] name in
            guard let self = self, let name = name, !name.isEmpty, name != fi.name else { return }
            let newURL = fi.url.deletingLastPathComponent().appendingPathComponent(name)
            guard !FileManager.default.fileExists(atPath: newURL.path) else {
                self.showAlert("\"\(name)\" already exists.")
                return
            }
            do {
                try FileManager.default.moveItem(at: fi.url, to: newURL)
                self.refreshTree()
                self.sidebarDelegate?.sidebarDidRenameFile(from: fi.url, to: newURL)
            } catch {
                self.showAlert(error.localizedDescription)
            }
        }
    }

    @objc private func contextDelete(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0, let fi = outlineView.item(atRow: row) as? FileItem, let w = view.window else { return }

        let a = NSAlert()
        a.messageText = "Move \"\(fi.name)\" to Trash?"
        a.informativeText = fi.isDirectory
            ? "This folder and all of its contents will be moved to the Trash."
            : "This file will be moved to the Trash."
        a.addButton(withTitle: "Move to Trash")
        a.addButton(withTitle: "Cancel")
        a.buttons[0].hasDestructiveAction = true
        a.beginSheetModal(for: w) { [weak self] resp in
            guard resp == .alertFirstButtonReturn, let self = self else { return }
            NSWorkspace.shared.recycle([fi.url]) { _, error in
                if let error = error { self.showAlert(error.localizedDescription); return }
                self.refreshTree()
                self.sidebarDelegate?.sidebarDidDeleteFile(fi.url)
            }
        }
    }

    private func promptForName(title: String, message: String, defaultValue: String, completion: @escaping (String?) -> Void) {
        guard let w = view.window else { completion(nil); return }
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        input.stringValue = defaultValue
        a.accessoryView = input
        a.window.initialFirstResponder = input
        a.beginSheetModal(for: w) { resp in
            guard resp == .alertFirstButtonReturn else { completion(nil); return }
            completion(input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func showAlert(_ message: String) {
        guard let w = view.window else { return }
        let a = NSAlert()
        a.messageText = message
        a.addButton(withTitle: "OK")
        a.beginSheetModal(for: w, completionHandler: nil)
    }
}

// MARK: - FindInFilesDelegate

extension SidebarViewController: FindInFilesDelegate {
    func findInFilesDidSelectMatch(_ url: URL, line: Int, column: Int, length: Int) {
        sidebarDelegate?.sidebarDidSelectMatch(url, line: line, column: column, length: length)
    }
}
