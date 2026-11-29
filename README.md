# LiteEdit

The fastest way to open, browse, and quick-edit code on macOS — a native editor under 1 MB, built entirely with Swift and AppKit.

[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-blue)](https://arietan.github.io/lite-edit/)
[![Swift 5.9](https://img.shields.io/badge/Swift-5.9-orange)](https://arietan.github.io/lite-edit/)
[![License: MIT](https://img.shields.io/badge/License-MIT-green)](LICENSE)
[![Download DMG](https://img.shields.io/github/v/release/arietan/lite-edit?label=Download&color=blue)](https://github.com/arietan/lite-edit/releases/latest)

**[Website](https://arietan.github.io/lite-edit/)** · **[Download](https://github.com/arietan/lite-edit/releases/latest)** · **[Source](https://github.com/arietan/lite-edit)**

---

## Screenshots

![LiteEdit — Main Editor](screenshots/main-editor.png)

*Syntax highlighting, sidebar file tree, tabbed editing, line numbers, and status bar — all in under 1 MB.*

<details>
<summary>Quick Open (Cmd+P)</summary>

![Quick Open](screenshots/quick-open.png)

</details>

<details>
<summary>Find & Replace (Cmd+F)</summary>

![Find & Replace](screenshots/find-replace.png)

</details>

---

## Who This Is For

LiteEdit is for macOS developers who want a **fast, zero-overhead editor** alongside their main IDE. Use it when you want to:

- **Open a repo instantly** — browse code and read through files without waiting for VS Code to load
- **Make quick edits** — fix a typo, tweak a config, update a script, and close
- **Review files** — read through Markdown, JSON, YAML, or logs with syntax highlighting and zero lag
- **Stay in flow** — keep a snappy editor open for side tasks while your IDE handles the heavy project

### Who This Is Not For

LiteEdit is not trying to replace VS Code, Xcode, or Sublime Text. If you need extensions, LSP, integrated terminals, or Git UI, use those. LiteEdit is the tool you reach for when you want to **open, read, edit, and move on — in seconds**.

---

## Why LiteEdit?

Most code editors ship hundreds of megabytes of bundled runtimes, web engines, and frameworks before you even open a file. LiteEdit takes the opposite approach: a single native binary under 1 MB that launches instantly and uses minimal resources.

### Size Comparison

| Editor | App Size | RAM (editing, no preview open) | Runtime |
|---|---|---|---|
| **LiteEdit** | **< 1.5 MB** | **~20 MB** | Native (AppKit) |
| Sublime Text | ~40 MB | ~90–140 MB | Native (C++) |
| VS Code | ~400 MB | ~226+ MB | Electron (Chromium + Node.js) |

The entire app — editor, syntax highlighter, file explorer, session persistence — compiles to a single binary under 1.5 MB from Swift. No bundled runtime, no `node_modules`. Just `swift build`.

> **A note on scope:** this fork trades a bit of LiteEdit's original "zero web views" purity for fast, native-feeling previews. Preview support (below) renders through `WKWebView` — part of WebKit, a system framework already on every Mac, not a bundled runtime, so the binary itself stays tiny — but opening a preview does spin up WebKit's own sandboxed helper processes (WebContent, Networking, GPU), typically another 100+ MB combined while a preview pane is visible, on top of the editor's own ~20 MB. That's deliberate runtime bloat in exchange for previews that are genuinely instant rather than something LiteEdit would otherwise need its own renderer for — see [Preview Support](#preview-support).

### What Makes It Different

- **Instant launch** — no runtime to bootstrap, opens in milliseconds
- **Native macOS citizen** — built on AppKit and TextKit, uses system text rendering, respects macOS conventions
- **Single binary** — no `node_modules`, no embedded Chromium, no support files
- **Session persistence** — remembers your folder, open tabs, cursor positions, and window state across restarts
- **Multi-cursor editing** — VS Code-style Cmd+Shift+L to rename across a file in one shot

---

## Features

- **Syntax highlighting** for 20+ languages (Swift, Python, JS/TS, Rust, Go, C/C++, Java, HTML, CSS, JSON, YAML, SQL, and more)
- **Tabbed editing** with Cmd+W to close, Cmd+click for new tab
- **Sidebar file explorer** with folder tree navigation
- **Find & Replace** with regex support and match count
- **Quick Open** (Cmd+P) for fast file switching
- **Session persistence** — reopens your folder, files, cursor positions, and window state on relaunch
- **Line numbers** with current-line highlighting
- **Status bar** showing cursor position and detected language
- **Live file-system watching** — the sidebar and Git status update automatically when files change on disk, without rebuilding or redrawing anything outside what's actually open
- **Right-click → Open in Default App** — hand a file off to whatever app macOS has associated with it
- **Archive listing** — opening a `.zip`/`.jar` (or any other zip-based file without a dedicated preview) shows its contents as a text tree — names, sizes, dates — without decompressing anything

## Preview Support

Markdown, Office documents, PDFs, and images open with a live, rendered preview alongside the source (or in place of it, for formats with no meaningful "source" to edit):

- **Markdown** — CommonMark + GFM tables, with [Mermaid](https://mermaid.js.org) and [PlantUML](https://plantuml.com) diagram rendering, and PDF export of the rendered preview
- **Excel (`.xlsx`) and Word (`.docx`)** — rendered as an HTML table / formatted document, read directly from the file's own internal XML (`xl/worksheets/sheetN.xml`, `word/document.xml`, …) using only Foundation's `XMLParser` and Apple's `Compression` framework to inflate the specific parts needed — no spreadsheet/document library, and the file's compressed payload is never decompressed in full
- **PDF** — rendered natively by `WKWebView`
- **Images** (`.png`, `.jpg`/`.jpeg`, `.gif`, `.bmp`, `.tiff`, `.webp`, `.heic`, `.svg`) — rendered natively by `WKWebView`

Anything rendered this way opens as a **read-only** tab — there's no round-trip back to a `.xlsx`/`.docx`/`.pdf`/image file, so LiteEdit won't silently corrupt one by "saving" a preview over it.

### Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| Cmd+N | New file |
| Cmd+O | Open file |
| Cmd+Shift+O | Open folder |
| Cmd+S | Save |
| Cmd+Shift+S | Save as |
| Cmd+W | Close tab |
| Cmd+F | Find & Replace |
| Cmd+G | Go to line |
| Cmd+P | Quick Open |
| Cmd+B | Toggle sidebar |
| Option+Up/Down | Move line up/down |
| Cmd+Shift+K | Delete current line |
| Cmd+Shift+L | Select all occurrences (multi-cursor edit) |

---

## Install

Download the latest DMG from the [Releases page](https://github.com/arietan/lite-edit/releases/latest), open it, and drag LiteEdit to Applications.

> **macOS Gatekeeper note:** Because the app is not signed with an Apple Developer certificate, macOS may show *"LiteEdit is damaged and can't be opened."* This is a false positive — run the command below to clear the quarantine flag, or install via Homebrew which handles it automatically:
>
> ```bash
> xattr -rd com.apple.quarantine /Applications/LiteEdit.app
> ```

**Or install with Homebrew** (no quarantine issue):

```bash
brew install arietan/lite-edit/lite-edit
```

## Build from Source

Requires **Xcode Command Line Tools** and **macOS 13+**.

```bash
# Build and package the .app bundle
bash build.sh

# Run directly
open LiteEdit.app

# Or install to /Applications
cp -r LiteEdit.app /Applications/

# Or create a DMG installer
bash create-dmg.sh
```

## Project Structure

```
lite-edit/
├── Package.swift
├── build.sh
├── Sources/LiteEdit/
│   ├── main.swift                          # App entry point
│   ├── AppDelegate.swift                   # Menu bar, app lifecycle
│   ├── MainWindowController.swift          # Window, tabs, session persistence
│   ├── EditorViewController.swift          # Text view, find/replace, cursor
│   ├── EditorViewController+Shortcuts.swift # Line move, delete, multi-edit
│   ├── SidebarViewController.swift         # File tree explorer
│   ├── SyntaxHighlighter.swift             # Regex-based highlighting
│   ├── Document.swift                      # File model
│   ├── TabBarView.swift                    # Tab strip
│   ├── FindBarView.swift                   # Find/replace bar
│   ├── StatusBarView.swift                 # Bottom status bar
│   ├── LineNumberView.swift                # Gutter with line numbers
│   ├── QuickOpenPanel.swift                # Cmd+P fuzzy file picker
│   ├── RecentItems.swift                   # Recent files/folders
│   ├── FolderWatcher.swift                 # FSEvents-based sidebar/Git auto-refresh
│   ├── GitStatusStore.swift                # `git status` cache for sidebar icons
│   ├── ArchiveListing.swift                # Zip central-directory → text tree
│   ├── OfficeDocument.swift                # xlsx/docx → HTML, via XMLParser + Compression
│   ├── MarkdownHTML.swift                  # Markdown → HTML (CommonMark + GFM)
│   ├── MarkdownPreviewViewController.swift # WKWebView-backed preview pane
│   └── Theme.swift                         # Colors and fonts
└── .gitignore
```

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines on how to contribute.

## License

[MIT](LICENSE)
