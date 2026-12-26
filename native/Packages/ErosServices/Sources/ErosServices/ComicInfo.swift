import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import ErosCore

enum ComicInfo {
    static let name = "ComicInfo.xml"
    static let limit = 4 * 1024 * 1024
    // ComicInfo 2.0 has no Tags element. Preserve namespaced originals in Notes.
    static func encode(_ info: DownloadGalleryInfo, count: Int) throws -> Data {
        try info.validate(gid: GalleryID(info.gid))
        guard (1...100_000).contains(count) else { throw AppError.invalidInput }
        var elements: [(String, String)] = []
        func add(_ key: String, _ text: String?) {
            guard let text else { return }
            let value = String(text.unicodeScalars.filter {
                switch $0.value {
                case 9, 10, 13, 32...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: true
                default: false
                }
            }).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return }
            elements.append((key, value.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&apos;")))
        }
        add("Title", info.title)
        guard !elements.isEmpty else { throw AppError.invalidInput }
        let groups = info.tags ?? []
        let tags = groups.flatMap { group in group.tags.map { tag in group.namespace.map { "\($0):\(tag)" } ?? tag } }
        add("Notes", tags.joined(separator: ", "))
        if let posted = info.postedAt {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            let date = calendar.dateComponents([.year, .month, .day], from: posted)
            if let year = date.year, let month = date.month, let day = date.day, (1...9999).contains(year) {
                add("Year", String(year)); add("Month", String(month)); add("Day", String(day))
            }
        }
        add("Penciller", groups.filter { $0.namespace == "artist" }.flatMap(\.tags).joined(separator: ", "))
        add("Genre", info.category)
        add("PageCount", String(count))
        let languages = ["english":"en", "japanese":"ja", "chinese":"zh", "korean":"ko", "french":"fr", "german":"de",
                         "italian":"it", "portuguese":"pt", "spanish":"es", "russian":"ru", "thai":"th", "polish":"pl"]
        let known = Set(groups.filter { $0.namespace == "language" }.flatMap(\.tags).compactMap { languages[$0.lowercased()] })
        let language = info.language?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        add("LanguageISO", language.flatMap { languages[$0] } ?? (known.count == 1 ? known.first : nil))
        let body = elements.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined(separator: "\n")
        let bytes = Data("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<ComicInfo>\n\(body)\n</ComicInfo>\n".utf8)
        try validate(bytes, count: count)
        return bytes
    }

    static func validate(_ bytes: Data, count: Int) throws {
        guard bytes.count <= limit, let xml = String(data: bytes, encoding: .utf8), !xml.contains("<!") else {
            throw AppError.unsupportedContent
        }
        let parser = XMLParser(data: bytes)
        parser.shouldResolveExternalEntities = false
        let checker = Checker()
        parser.delegate = checker
        guard parser.parse(), checker.depth == 0, checker.names.contains("Title"), checker.pages == String(count) else {
            throw AppError.parseMismatch
        }
    }

    private final class Checker: NSObject, XMLParserDelegate {
        var depth = 0
        var names = Set<String>()
        var pages = ""
        var readingCount = false
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            guard attributes.isEmpty, depth < 2, names.insert(name).inserted,
                  depth == 0 ? name == "ComicInfo" :
                    ["Title","Notes","Year","Month","Day","Penciller","Genre","PageCount","LanguageISO"].contains(name) else {
                parser.abortParsing(); return
            }
            depth += 1
            readingCount = name == "PageCount"
        }
        func parser(_ parser: XMLParser, foundCharacters text: String) { if readingCount { pages += text } }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            depth -= 1
            readingCount = false
        }
    }
}
