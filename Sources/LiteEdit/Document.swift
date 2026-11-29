import AppKit

final class Document {
    var fileURL: URL?
    var content: String
    var isModified: Bool = false
    var language: Language
    var cursorPosition: Int = 0
    var scrollOffset: NSPoint = .zero
    var cachedTextStorage: NSTextStorage?
    /// Per-document undo stack — the editor's single NSTextView is shared across tabs.
    let undoManager = UndoManager()
    private var savedContent: String

    /// Set when this document couldn't actually be read from disk (wrong
    /// encoding, corrupted, unreadable, …) — `content` is a placeholder
    /// message rather than the real file, shown read-only in its tab
    /// instead of failing to open at all. Must never be saved back out,
    /// since that would overwrite the original file with the placeholder.
    private(set) var openFailureReason: String?
    /// Set for generated, informational content (e.g. an archive listing)
    /// that isn't a failure but still must never be saved over the real file.
    private(set) var isGeneratedContent = false
    var isReadOnly: Bool { openFailureReason != nil || isGeneratedContent }

    init(fileURL: URL? = nil, content: String = "", language: Language = .plainText) {
        self.fileURL = fileURL
        self.content = content
        self.language = language
        self.savedContent = content
        // Safety net: undo actions should only ever hold small, incremental
        // diffs, but cap levels so a pathological case can't grow unbounded.
        undoManager.levelsOfUndo = 200
    }

    var displayName: String { fileURL?.lastPathComponent ?? "Untitled" }
    /// Untitled, empty and untouched — safe to replace when opening a file.
    var isPristine: Bool { fileURL == nil && !isModified && content.isEmpty }
    var title: String { isModified ? "\(displayName) •" : displayName }

    func markModified() {
        isModified = content != savedContent
    }

    func markSaved() {
        savedContent = content
        isModified = false
    }

    static func open(url: URL) throws -> Document {
        let text = try String(contentsOf: url, encoding: .utf8)
        return Document(fileURL: url, content: text, language: detectLanguage(for: url))
    }

    /// A read-only stand-in tab for a file that failed to open, showing
    /// `reason` in place of its content instead of leaving the file unopened.
    static func placeholder(url: URL, failureReason: String) -> Document {
        let doc = Document(
            fileURL: url,
            content: "The file format is not supported",
            language: .plainText
        )
        doc.openFailureReason = failureReason
        doc.markSaved()
        return doc
    }

    /// A read-only tab showing a zip-based archive's contents as a text
    /// tree, in place of the raw (undecodable) archive bytes.
    static func archiveListing(url: URL, tree: String) -> Document {
        let doc = Document(fileURL: url, content: tree, language: .plainText)
        doc.isGeneratedContent = true
        doc.markSaved()
        return doc
    }

    /// A read-only tab for a file whose rendered look lives entirely in the
    /// preview pane (`.xlsx`/`.docx` via `OfficeDocument`, `.pdf` natively),
    /// driven straight from the file on disk — the tab's own content is
    /// just a short explanatory note.
    static func filePreview(url: URL, language: Language) -> Document {
        let doc = Document(
            fileURL: url,
            content: "\(language.displayName) — see the preview pane.",
            language: language
        )
        doc.isGeneratedContent = true
        doc.markSaved()
        return doc
    }

    func save() throws {
        guard let url = fileURL else { return }
        guard !isReadOnly else { return }
        try content.write(to: url, atomically: true, encoding: .utf8)
        markSaved()
    }

    func save(to url: URL) throws {
        fileURL = url
        language = Document.detectLanguage(for: url)
        try save()
    }

    // MARK: - Language

    enum Language: String, CaseIterable {
        case swift, python, javascript, typescript, html, css, json, markdown
        case rust, go, c, cpp, java, ruby, shell, xml, yaml, sql, toml, mermaid, plantuml, plainText
        case xlsx, docx, pdf, image

        var displayName: String {
            switch self {
            case .swift:      return "Swift"
            case .python:     return "Python"
            case .javascript: return "JavaScript"
            case .typescript: return "TypeScript"
            case .html:       return "HTML"
            case .css:        return "CSS"
            case .json:       return "JSON"
            case .markdown:   return "Markdown"
            case .rust:       return "Rust"
            case .go:         return "Go"
            case .c:          return "C"
            case .cpp:        return "C++"
            case .java:       return "Java"
            case .ruby:       return "Ruby"
            case .shell:      return "Shell"
            case .xml:        return "XML"
            case .yaml:       return "YAML"
            case .sql:        return "SQL"
            case .toml:       return "TOML"
            case .mermaid:    return "Mermaid"
            case .plantuml:   return "PlantUML"
            case .plainText:  return "Plain Text"
            case .xlsx:       return "Excel Spreadsheet"
            case .docx:       return "Word Document"
            case .pdf:        return "PDF"
            case .image:      return "Image"
            }
        }

        /// Languages that get the side-by-side rendered preview.
        var hasPreview: Bool {
            self == .markdown || self == .mermaid || self == .plantuml
                || self == .xlsx || self == .docx || self == .pdf || self == .image
        }

        /// Rendered entirely from the file on disk (via `OfficeDocument`, or
        /// natively for PDF/images) rather than from the document's own
        /// (placeholder) text content.
        var rendersFromFile: Bool { self == .xlsx || self == .docx || self == .pdf || self == .image }
    }

    static func detectLanguage(for url: URL) -> Language {
        switch url.pathExtension.lowercased() {
        case "swift":                          return .swift
        case "py", "pyw":                      return .python
        case "js", "jsx", "mjs", "cjs":       return .javascript
        case "ts", "tsx":                      return .typescript
        case "html", "htm":                    return .html
        case "css", "scss", "less":            return .css
        case "json":                           return .json
        case "md", "markdown":                 return .markdown
        case "rs":                             return .rust
        case "go":                             return .go
        case "c", "h":                         return .c
        case "cpp", "hpp", "cc", "cxx", "hxx": return .cpp
        case "java":                           return .java
        case "rb":                             return .ruby
        case "sh", "bash", "zsh", "fish":      return .shell
        case "xml", "plist":                   return .xml
        case "yml", "yaml":                    return .yaml
        case "sql":                            return .sql
        case "toml":                           return .toml
        case "mmd", "mermaid":                 return .mermaid
        case "puml", "plantuml", "pu", "wsd":  return .plantuml
        case "xlsx":                           return .xlsx
        case "docx":                           return .docx
        case "pdf":                            return .pdf
        case "png", "jpg", "jpeg", "gif", "bmp", "tiff", "tif", "webp", "heic", "svg":
                                               return .image
        default:                               return .plainText
        }
    }
}
