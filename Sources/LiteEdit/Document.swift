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

    func save() throws {
        guard let url = fileURL else { return }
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
            }
        }

        /// Languages that get the side-by-side rendered preview.
        var hasPreview: Bool { self == .markdown || self == .mermaid || self == .plantuml }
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
        default:                               return .plainText
        }
    }
}
