import Foundation
import Compression

/// Renders a lightweight visual preview of zip-packaged Office documents
/// (`.xlsx`, `.docx`) as HTML, reusing the same preview pipeline as
/// Markdown. Only the specific inner XML parts needed are decompressed
/// (e.g. one worksheet + the shared-string table, or `document.xml`) —
/// never the whole archive, and never any embedded media.
enum OfficeDocument {
    static func xlsxHTML(for url: URL) -> String? {
        guard let workbookData = extractEntry(named: "xl/workbook.xml", from: url) else { return nil }
        let sheetFinder = FirstSheetRelIdParser()
        let p1 = XMLParser(data: workbookData)
        p1.delegate = sheetFinder
        p1.parse()
        guard let relId = sheetFinder.relId else { return nil }

        guard let relsData = extractEntry(named: "xl/_rels/workbook.xml.rels", from: url) else { return nil }
        let relsFinder = RelsTargetParser(wantedId: relId)
        let p2 = XMLParser(data: relsData)
        p2.delegate = relsFinder
        p2.parse()
        guard let target = relsFinder.target else { return nil }
        // Target is either archive-root-relative ("/xl/worksheets/sheet1.xml")
        // or relative to xl/ itself ("worksheets/sheet1.xml") — producers vary.
        let sheetEntryName = target.hasPrefix("/") ? String(target.dropFirst()) : "xl/" + target

        guard let sheetData = extractEntry(named: sheetEntryName, from: url) else { return nil }

        var sharedStrings: [String] = []
        if let stringsData = extractEntry(named: "xl/sharedStrings.xml", from: url) {
            let stringsParser = SharedStringsParser()
            let p3 = XMLParser(data: stringsData)
            p3.delegate = stringsParser
            p3.parse()
            sharedStrings = stringsParser.strings
        }

        let rowParser = SheetDataParser(sharedStrings: sharedStrings, rowCap: 500, colCap: 60)
        let p4 = XMLParser(data: sheetData)
        p4.delegate = rowParser
        p4.parse()

        guard rowParser.maxCols > 0, !rowParser.rows.isEmpty else { return "<p><em>Empty sheet</em></p>" }

        var html = "<table>\n<tr><th></th>"
        for c in 0..<rowParser.maxCols { html += "<th>\(colLetter(c))</th>" }
        html += "</tr>\n"
        for (i, row) in rowParser.rows.enumerated() {
            html += "<tr><th>\(i + 1)</th>"
            for c in 0..<rowParser.maxCols {
                html += "<td>\(escape(row[c] ?? ""))</td>"
            }
            html += "</tr>\n"
        }
        html += "</table>"
        if rowParser.truncated {
            html += "<p><em>Showing the first \(rowParser.rows.count) rows.</em></p>"
        }
        return html
    }

    static func docxHTML(for url: URL) -> String? {
        guard let data = extractEntry(named: "word/document.xml", from: url) else { return nil }
        let bodyParser = DocxBodyParser()
        let parser = XMLParser(data: data)
        parser.delegate = bodyParser
        parser.parse()
        return bodyParser.html.isEmpty ? "<p><em>Empty document</em></p>" : bodyParser.html
    }

    // MARK: - Zip entry extraction (decompresses only the one named entry)

    private static func extractEntry(named name: String, from url: URL) -> Data? {
        guard let entries = ArchiveListing.zipEntries(at: url),
              let entry = entries.first(where: { $0.fullPath == name })
        else { return nil }

        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard (try? handle.seek(toOffset: UInt64(entry.localHeaderOffset))) != nil,
              let headerData = try? handle.read(upToCount: 30), headerData.count == 30
        else { return nil }
        let header = [UInt8](headerData)
        guard header[0] == 0x50, header[1] == 0x4B, header[2] == 0x03, header[3] == 0x04 else { return nil }
        let nameLen = Int(header[26]) | (Int(header[27]) << 8)
        let extraLen = Int(header[28]) | (Int(header[29]) << 8)
        let dataOffset = UInt64(entry.localHeaderOffset) + 30 + UInt64(nameLen) + UInt64(extraLen)

        guard (try? handle.seek(toOffset: dataOffset)) != nil,
              let compressed = try? handle.read(upToCount: entry.compressedSize),
              compressed.count == entry.compressedSize
        else { return nil }

        switch entry.compressionMethod {
        case 0: return compressed
        case 8: return inflate(compressed, expectedSize: entry.size)
        default: return nil // unsupported method (rare for Office zips)
        }
    }

    /// Office zips use raw DEFLATE (method 8); Apple's Compression framework
    /// decodes it directly via `COMPRESSION_ZLIB` with no external dependency.
    private static func inflate(_ input: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0 else { return Data() }
        var output = Data(count: expectedSize)
        let written = output.withUnsafeMutableBytes { outBuf -> Int in
            input.withUnsafeBytes { inBuf -> Int in
                compression_decode_buffer(
                    outBuf.bindMemory(to: UInt8.self).baseAddress!, expectedSize,
                    inBuf.bindMemory(to: UInt8.self).baseAddress!, input.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written == expectedSize else { return nil }
        return output
    }

    fileprivate static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func colLetter(_ index: Int) -> String {
        var n = index + 1
        var s = ""
        while n > 0 {
            let rem = (n - 1) % 26
            s = String(UnicodeScalar(65 + rem)!) + s
            n = (n - 1) / 26
        }
        return s
    }
}

// MARK: - Namespace-agnostic element matching
//
// `XMLParser` (with namespace processing off, the default) reports element
// names exactly as written, prefix and all — and real-world Office XML
// doesn't agree on prefixes (e.g. some xlsx producers use `x:sheet`
// instead of the usual bare `sheet`). Matching on the local name only
// keeps these parsers correct regardless of which prefix a given producer
// chose.
private func localName(_ qualified: String) -> String {
    guard let colon = qualified.firstIndex(of: ":") else { return qualified }
    return String(qualified[qualified.index(after: colon)...])
}

/// Looks up an attribute by local name, tolerating whatever namespace
/// prefix the producer used (falls back to an exact match first, since
/// that's the common case and needs no scan).
private func attr(_ dict: [String: String], _ localKey: String) -> String? {
    if let v = dict[localKey] { return v }
    for (k, v) in dict where localName(k) == localKey { return v }
    return nil
}

// MARK: - xlsx XML parsing

/// Finds the workbook's first `<sheet>` tab and its relationship id.
private final class FirstSheetRelIdParser: NSObject, XMLParserDelegate {
    var relId: String?
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        guard localName(elementName) == "sheet", relId == nil else { return }
        relId = attr(attributeDict, "id")
        parser.abortParsing()
    }
}

/// Resolves a relationship id (e.g. from workbook.xml) to its target path.
private final class RelsTargetParser: NSObject, XMLParserDelegate {
    let wantedId: String
    var target: String?
    init(wantedId: String) { self.wantedId = wantedId }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        guard localName(elementName) == "Relationship", attributeDict["Id"] == wantedId else { return }
        target = attributeDict["Target"]
        parser.abortParsing()
    }
}

/// `xl/sharedStrings.xml` — one string per `<si>`, concatenating any runs.
private final class SharedStringsParser: NSObject, XMLParserDelegate {
    var strings: [String] = []
    private var inText = false
    private var buffer = ""
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if localName(elementName) == "si" { buffer = "" }
        else if localName(elementName) == "t" { inText = true }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText { buffer += string }
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if localName(elementName) == "t" { inText = false }
        else if localName(elementName) == "si" { strings.append(buffer) }
    }
}

/// A worksheet's `<sheetData>` — rows of cells, resolving shared-string
/// indices, bounded to `rowCap`/`colCap` so a huge sheet can't blow up
/// render time or memory.
private final class SheetDataParser: NSObject, XMLParserDelegate {
    private(set) var rows: [[Int: String]] = []
    private(set) var maxCols = 0
    private(set) var truncated = false

    private let sharedStrings: [String]
    private let rowCap: Int
    private let colCap: Int

    private var currentRow: [Int: String] = [:]
    private var hasPendingRow = false
    private var inCell = false
    private var currentCellType: String?
    private var currentCellCol = 0
    private var inValueOrText = false
    private var currentText = ""

    init(sharedStrings: [String], rowCap: Int, colCap: Int) {
        self.sharedStrings = sharedStrings
        self.rowCap = rowCap
        self.colCap = colCap
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        switch localName(elementName) {
        case "row":
            if rows.count >= rowCap { truncated = true; parser.abortParsing(); return }
            if hasPendingRow { rows.append(currentRow) }
            currentRow = [:]
            hasPendingRow = true
        case "c":
            inCell = true
            currentCellType = attributeDict["t"]
            currentCellCol = Self.columnIndex(fromRef: attributeDict["r"] ?? "")
        case "v", "t":
            inValueOrText = true
            currentText = ""
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inValueOrText { currentText += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch localName(elementName) {
        case "v", "t":
            inValueOrText = false
        case "c":
            if inCell, currentCellCol < colCap {
                let text: String
                if currentCellType == "s" {
                    let i = Int(currentText) ?? -1
                    text = (i >= 0 && i < sharedStrings.count) ? sharedStrings[i] : ""
                } else {
                    text = currentText
                }
                if !text.isEmpty {
                    currentRow[currentCellCol] = text
                    maxCols = max(maxCols, currentCellCol + 1)
                }
            }
            inCell = false
            currentText = ""
        default: break
        }
    }

    func parserDidEndDocument(_ parser: XMLParser) {
        if hasPendingRow { rows.append(currentRow) }
    }

    private static func columnIndex(fromRef ref: String) -> Int {
        var idx = 0
        for ch in ref {
            guard ch.isASCII, ch.isUppercase, ch.isLetter, let v = ch.asciiValue else { break }
            idx = idx * 26 + Int(v - 64)
        }
        return max(idx - 1, 0)
    }
}

// MARK: - docx XML parsing

/// `word/document.xml` — paragraphs of runs, rendered as `<p>`/`<h1-4>`
/// with bold/italic/underline, dropping embedded images and tables (text
/// content only — this is a lightweight viewer, not a layout engine).
private final class DocxBodyParser: NSObject, XMLParserDelegate {
    private(set) var html = ""

    private static let maxParagraphs = 2000
    private var paragraphCount = 0

    private var runs: [(text: String, bold: Bool, italic: Bool, underline: Bool)] = []
    private var headingLevel: Int?
    private var inParagraphProps = false
    private var inRunProps = false
    private var runBold = false
    private var runItalic = false
    private var runUnderline = false
    private var inText = false
    private var currentText = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        switch localName(elementName) {
        case "p":
            guard paragraphCount < Self.maxParagraphs else { parser.abortParsing(); return }
            runs = []
            headingLevel = nil
        case "pPr":
            inParagraphProps = true
        case "pStyle":
            guard inParagraphProps, let val = attr(attributeDict, "val") else { break }
            let lower = val.lowercased()
            if lower.hasPrefix("heading"), let digit = lower.last, let n = Int(String(digit)) {
                headingLevel = min(max(n, 1), 4)
            } else if lower == "title" {
                headingLevel = 1
            }
        case "rPr":
            inRunProps = true
        case "r":
            runBold = false; runItalic = false; runUnderline = false
        case "b":
            let val = attr(attributeDict, "val")
            if inRunProps, val != "0", val != "false" { runBold = true }
        case "i":
            let val = attr(attributeDict, "val")
            if inRunProps, val != "0", val != "false" { runItalic = true }
        case "u":
            if inRunProps, attr(attributeDict, "val") != "none" { runUnderline = true }
        case "t":
            inText = true; currentText = ""
        case "tab":
            currentText += "\t"
        case "br":
            currentText += "\n"
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText { currentText += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch localName(elementName) {
        case "pPr":
            inParagraphProps = false
        case "rPr":
            inRunProps = false
        case "t":
            inText = false
        case "r":
            if !currentText.isEmpty {
                runs.append((currentText, runBold, runItalic, runUnderline))
            }
            currentText = ""
        case "p":
            flushParagraph()
        default: break
        }
    }

    private func flushParagraph() {
        paragraphCount += 1
        guard !runs.isEmpty else {
            html += "<p>&nbsp;</p>\n"
            return
        }
        var inner = ""
        for run in runs {
            var text = OfficeDocument.escape(run.text).replacingOccurrences(of: "\n", with: "<br>")
            if run.bold { text = "<strong>\(text)</strong>" }
            if run.italic { text = "<em>\(text)</em>" }
            if run.underline { text = "<u>\(text)</u>" }
            inner += text
        }
        if let level = headingLevel {
            html += "<h\(level)>\(inner)</h\(level)>\n"
        } else {
            html += "<p>\(inner)</p>\n"
        }
    }
}
