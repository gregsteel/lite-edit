import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private var windowController: MainWindowController?
    private var recentMenu: NSMenu!

    @discardableResult
    private func ensureWindowControllerReady() -> MainWindowController {
        if let wc = windowController { return wc }
        let wc = MainWindowController()
        windowController = wc
        wc.showWindow(nil)
        wc.restoreSession()
        return wc
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        EditorShortcuts.install()
        buildMenu()
        _ = ensureWindowControllerReady()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let wc = windowController, wc.hasUnsavedChanges, !wc.unsavedChangesReviewed,
              wc.window?.isVisible == true else { return .terminateNow }
        wc.reviewUnsavedChanges { ok in sender.reply(toApplicationShouldTerminate: ok) }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        windowController?.saveSession()
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        ensureWindowControllerReady().openFile(URL(fileURLWithPath: filename))
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let wc = ensureWindowControllerReady()
        for url in urls where url.isFileURL {
            wc.openFile(url)
        }
    }

    // MARK: - Menu bar

    private func buildMenu() {
        let main = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About LiteEdit", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(item("Register as Default for Common Types…", #selector(doRegisterDefaults), ""))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit LiteEdit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        // File menu
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(item("New File", #selector(doNew), "n"))
        fileMenu.addItem(item("Open...", #selector(doOpen), "o"))
        fileMenu.addItem(item("Open Folder...", #selector(doOpenFolder), "O"))

        recentMenu = NSMenu(title: "Open Recent")
        recentMenu.delegate = self
        let recentItem = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        recentItem.submenu = recentMenu
        fileMenu.addItem(recentItem)

        fileMenu.addItem(.separator())
        fileMenu.addItem(item("Save", #selector(doSave), "s"))
        fileMenu.addItem(item("Save As...", #selector(doSaveAs), "S"))
        fileMenu.addItem(item("Export Preview as PDF...", #selector(doExportPreviewPDF), "E"))
        fileMenu.addItem(.separator())
        fileMenu.addItem(item("Close Tab", #selector(doClose), "w"))
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        // Edit menu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        let beautify = item("Beautify", #selector(doBeautify), "f")
        beautify.keyEquivalentModifierMask = [.option, .shift]
        editMenu.addItem(beautify)
        editItem.submenu = editMenu
        main.addItem(editItem)

        // Find menu
        let findItem = NSMenuItem()
        let findMenu = NSMenu(title: "Find")
        findMenu.addItem(item("Find...", #selector(doFind), "f"))
        let replaceItem = item("Find and Replace...", #selector(doFindReplace), "f")
        replaceItem.keyEquivalentModifierMask = [.command, .option]
        findMenu.addItem(replaceItem)
        findMenu.addItem(item("Find Next", #selector(doFindNext), "g"))
        findMenu.addItem(item("Find Previous", #selector(doFindPrev), "G"))
        findMenu.addItem(.separator())
        findMenu.addItem(item("Go to Line...", #selector(doGoToLine), "l"))
        findMenu.addItem(.separator())
        let findInFilesItem = item("Find in Files...", #selector(doFindInFiles), "f")
        findInFilesItem.keyEquivalentModifierMask = [.command, .shift]
        findMenu.addItem(findInFilesItem)
        findMenu.addItem(.separator())
        findMenu.addItem(item("Quick Open...", #selector(doQuickOpen), "p"))
        findItem.submenu = findMenu
        main.addItem(findItem)

        // View menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(item("Toggle Sidebar", #selector(doToggleSidebar), "b"))
        let previewItem = item("Toggle Markdown Preview", #selector(doToggleMarkdownPreview), "v")
        previewItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(previewItem)
        let hiddenFilesItem = item("Show Hidden Files", #selector(doToggleHiddenFiles), ".")
        hiddenFilesItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(hiddenFilesItem)
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        // Window menu
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: "Window")
        winMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.zoom(_:)), keyEquivalent: "")
        winItem.submenu = winMenu
        main.addItem(winItem)

        NSApp.mainMenu = main
        NSApp.windowsMenu = winMenu
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(doExportPreviewPDF) {
            return windowController?.canExportPreviewPDF ?? false
        }
        if menuItem.action == #selector(doToggleHiddenFiles) {
            menuItem.state = FileItem.showHiddenFiles ? .on : .off
        }
        return true
    }

    private func item(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
        mi.target = self
        return mi
    }

    // MARK: - NSMenuDelegate (Open Recent)

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === recentMenu else { return }
        menu.removeAllItems()

        let recentFiles = RecentItems.files
        let recentFolders = RecentItems.folders

        if recentFolders.isEmpty && recentFiles.isEmpty {
            let empty = NSMenuItem(title: "No Recent Items", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }

        if !recentFolders.isEmpty {
            let header = NSMenuItem(title: "Folders", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for url in recentFolders {
                let mi = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecentFolder(_:)), keyEquivalent: "")
                mi.target = self
                mi.toolTip = url.path
                mi.representedObject = url
                mi.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
                mi.image?.size = NSSize(width: 14, height: 14)
                menu.addItem(mi)
            }
        }

        if !recentFiles.isEmpty {
            if !recentFolders.isEmpty { menu.addItem(.separator()) }
            let header = NSMenuItem(title: "Files", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for url in recentFiles {
                let mi = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecentFile(_:)), keyEquivalent: "")
                mi.target = self
                mi.toolTip = url.path
                mi.representedObject = url
                mi.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
                mi.image?.size = NSSize(width: 14, height: 14)
                menu.addItem(mi)
            }
        }

        menu.addItem(.separator())
        let clear = NSMenuItem(title: "Clear Recent", action: #selector(doClearRecent), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
    }

    @objc private func openRecentFile(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        ensureWindowControllerReady().openFile(url)
    }

    @objc private func openRecentFolder(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        ensureWindowControllerReady().openFolderDirect(url)
    }

    @objc private func doClearRecent() {
        RecentItems.clearAll()
    }

    // MARK: - Actions

    @objc func doNew()           { ensureWindowControllerReady().newDocument() }
    @objc func doOpen()          { ensureWindowControllerReady().openDocument() }
    @objc func doOpenFolder()    { ensureWindowControllerReady().openFolder() }
    @objc func doSave()          { ensureWindowControllerReady().saveDocument() }
    @objc func doSaveAs()        { ensureWindowControllerReady().saveDocumentAs() }
    @objc func doClose()         { ensureWindowControllerReady().closeCurrentTab() }
    @objc func doFind()          { ensureWindowControllerReady().showFind() }
    @objc func doFindReplace()   { ensureWindowControllerReady().showFind(replace: true) }
    @objc func doFindNext()      { ensureWindowControllerReady().findNextFromMenu(backwards: false) }
    @objc func doFindPrev()      { ensureWindowControllerReady().findNextFromMenu(backwards: true) }
    @objc func doGoToLine()      { ensureWindowControllerReady().showGoToLine() }
    @objc func doFindInFiles()   { ensureWindowControllerReady().showFindInFiles() }
    @objc func doQuickOpen()     { ensureWindowControllerReady().showQuickOpen() }
    @objc func doToggleSidebar() { ensureWindowControllerReady().toggleSidebar() }
    @objc func doToggleMarkdownPreview() { ensureWindowControllerReady().toggleMarkdownPreview() }
    @objc func doToggleHiddenFiles() { ensureWindowControllerReady().toggleHiddenFiles() }
    @objc func doExportPreviewPDF() { ensureWindowControllerReady().exportPreviewPDF() }
    @objc func doBeautify() { ensureWindowControllerReady().beautifyDocument() }

    @objc func doRegisterDefaults() {
        let wc = ensureWindowControllerReady()
        DefaultAppRegistrar.confirmAndRegister(from: wc.window)
    }
}
