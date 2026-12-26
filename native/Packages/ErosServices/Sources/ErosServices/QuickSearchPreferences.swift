import Foundation
import ErosCore

/// Only the public id and UTC posting day survive a session. A cursor never does.
public struct QuickSearchBookmark: Codable, Equatable, Sendable {
    public let site: Site
    public let gid: GalleryID
    private let day: GallerySearchPosition.Target

    public init?(summary: GallerySummary) {
        guard let date = summary.postedAt else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        self.site = summary.reference.key.site
        self.gid = summary.reference.key.galleryID
        self.day = .date(year: year, month: month, day: day)
        guard position != nil else { return nil }
    }

    public var position: GallerySearchPosition? {
        guard case .date = day else { return nil }
        let value = GallerySearchPosition(target: day, direction: .older)
        return (try? value.parameter()) == nil ? nil : value
    }
}

public struct QuickSearchPreset: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let terms: String
    public let filters: SearchFilterSelection
    private var bookmarks: [String: QuickSearchBookmark]?
    public func bookmark(for site: Site) -> QuickSearchBookmark? {
        guard let entry = bookmarks?[site.rawValue], entry.site == site, entry.position != nil else { return nil }
        return entry
    }
    public var fromLatest: Self { var result = self; result.bookmarks = nil; return result }
    fileprivate mutating func set(_ entry: QuickSearchBookmark) {
        var locations = bookmarks ?? [:]
        locations[entry.site.rawValue] = entry
        bookmarks = locations
    }

    public init(id: UUID = UUID(), terms: String, filters: SearchFilterSelection) throws {
        let terms = filters.query(terms: terms).terms
        guard !terms.isEmpty || filters.activeCount > 0 else { throw AppError.invalidInput }
        self.id = id
        self.terms = terms
        self.filters = filters
    }

    private enum CodingKeys: String, CodingKey { case id, terms, filters, bookmarks }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: container.decode(UUID.self, forKey: .id),
            terms: container.decode(String.self, forKey: .terms),
            filters: container.decode(SearchFilterSelection.self, forKey: .filters))
        bookmarks = try? container.decode([String: QuickSearchBookmark].self, forKey: .bookmarks)
    }
}

/// All read-modify-write operations share the main actor, including when a sheet is reopened.
@MainActor public final class QuickSearchPreferences {
    public struct Snapshot {
        public let presets: [QuickSearchPreset]
        public let damagedCount: Int
    }

    public enum ReadError: Error, Equatable {
        case corrupt
        case unsupportedVersion
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private static let empty = Data(#"{"version":1,"presets":[]}"#.utf8)

    public enum EditError: Error {
        case conflictingID
    }

    public func load(account: AccountID) throws -> Snapshot {
        try read(account).record.snapshot
    }

    @discardableResult public func save(terms: String, filters: SearchFilterSelection,
                                        account: AccountID, bookmark: QuickSearchBookmark? = nil) throws -> QuickSearchPreset {
        var candidate = try QuickSearchPreset(terms: terms, filters: filters)
        if let bookmark { candidate.set(bookmark) }
        let current = try read(account)
        if var existing = current.record.snapshot.presets.first(where: { $0.terms == candidate.terms && $0.filters == candidate.filters }) {
            if let bookmark {
                let hits = current.record.rows.indices.filter { current.record.rows[$0].id == existing.id }
                guard hits.count == 1, let index = hits.first else { throw EditError.conflictingID }
                existing.set(bookmark)
                try write(current, keeping: Array(current.record.rows.indices), replacing: (index, existing), account: account)
            }
            return existing
        }
        try write(current, keeping: Array(current.record.rows.indices), prepending: candidate, account: account)
        return candidate
    }

    public func remove(_ id: UUID, account: AccountID) throws {
        let current = try read(account)
        guard let index = current.record.visible.first(where: { current.record.rows[$0].value?.id == id }) else { return }
        guard !current.record.rows.indices.contains(where: { $0 != index && current.record.rows[$0].id == id }) else {
            throw EditError.conflictingID
        }
        try write(current, keeping: current.record.rows.indices.filter { $0 != index }, account: account)
    }

    public func repair(account: AccountID) throws {
        let current: (data: Data, record: Record)
        do {
            current = try read(account)
        } catch ReadError.corrupt {
            defaults.set(Self.empty, forKey: key(account))
            return
        }
        if current.record.visible.count < current.record.rows.count {
            try write(current, keeping: current.record.visible, account: account)
        }
    }

    private func key(_ account: AccountID) -> String {
        "native.quickSearch.presets." + account.value.uuidString
    }

    private func read(_ account: AccountID) throws -> (data: Data, record: Record) {
        let data: Data
        if let value = defaults.object(forKey: key(account)) {
            guard let stored = value as? Data else { throw ReadError.corrupt }
            data = stored
        } else {
            data = Self.empty
        }
        do {
            return (data, try JSONDecoder().decode(Record.self, from: data))
        } catch ReadError.unsupportedVersion {
            throw ReadError.unsupportedVersion
        } catch {
            throw ReadError.corrupt
        }
    }

    private func write(_ current: (data: Data, record: Record), keeping: [Int], prepending: QuickSearchPreset? = nil, replacing: (Int, QuickSearchPreset)? = nil,
                       account: AccountID) throws {
        let array = try PresetArraySource(current.data, count: current.record.rows.count)
        var output = Data(array.bytes[..<array.contents.lowerBound])
        var needsComma = false
        if let prepending {
            output.append(try JSONEncoder().encode(prepending))
            needsComma = true
        }
        for index in keeping {
            if needsComma { output.append(0x2C) }
            if let replacing, replacing.0 == index { output.append(try JSONEncoder().encode(replacing.1)) }
            else { output.append(contentsOf: array.bytes[array.rows[index]]) }
            needsComma = true
        }
        output.append(contentsOf: array.bytes[array.contents.upperBound...])
        defaults.set(try array.encoded(output), forKey: key(account))
    }

    private struct Record: Decodable {
        let rows: [Row]
        let visible: [Int]

        var snapshot: Snapshot {
            Snapshot(presets: visible.compactMap { rows[$0].value }, damagedCount: rows.count - visible.count)
        }

        enum CodingKeys: String, CodingKey { case version, presets }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard try container.decode(Int.self, forKey: .version) == 1 else { throw ReadError.unsupportedVersion }
            let entries = try container.decode([Row].self, forKey: .presets)
            var ids = Set<UUID>()
            rows = entries
            visible = entries.indices.filter { index in
                guard let preset = entries[index].value else { return false }
                return ids.insert(preset.id).inserted
            }
        }

        struct Row: Decodable {
            let value: QuickSearchPreset?
            let id: UUID?
            private enum Keys: CodingKey { case id }

            init(from decoder: any Decoder) {
                value = try? QuickSearchPreset(from: decoder)
                id = value?.id ?? (try? decoder.container(keyedBy: Keys.self).decode(UUID.self, forKey: .id))
            }
        }
    }

    /// The decoder has already validated the document. Locate its array boundaries so that
    /// editing one row never re-encodes another row's unknown fields or numeric literals.
    private struct PresetArraySource {
        let bytes: [UInt8]
        let contents: Range<Int>
        let rows: [Range<Int>]
        private let encoding: String.Encoding

        func encoded(_ utf8: Data) throws -> Data {
            if encoding == .utf8 { return utf8 }
            guard let output = String(decoding: utf8, as: UTF8.self).data(using: encoding) else { throw ReadError.corrupt }
            return output
        }

        init(_ data: Data, count: Int) throws {
            // The app writes UTF-8. JSONDecoder can also read older, externally encoded JSON.
            if data.contains(0) {
                let encodings: [String.Encoding] = [.utf32BigEndian, .utf32LittleEndian, .utf16BigEndian, .utf16LittleEndian]
                let whitespace = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
                guard let (format, text) = encodings.lazy.compactMap({ format in
                    String(data: data, encoding: format).map { (format, $0) }
                }).first(where: { _, text in !text.contains("\0") && text.trimmingCharacters(in: whitespace).first == "{" })
                else { throw ReadError.corrupt }
                encoding = format
                bytes = Array(text.utf8)
            } else {
                encoding = .utf8
                bytes = Array(data)
            }

            let start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
            let object = try Self.interior(bytes, range: start..<bytes.count, opening: 0x7B, closing: 0x7D)
            var found: Range<Int>?
            for member in Self.split(bytes, range: object, at: 0x2C) {
                let pair = Self.split(bytes, range: member, at: 0x3A)
                guard pair.count == 2 else { throw ReadError.corrupt }
                if try JSONDecoder().decode(String.self, from: Data(bytes[pair[0]])) == "presets" {
                    guard found == nil else { throw ReadError.corrupt }
                    found = try Self.interior(bytes, range: pair[1], opening: 0x5B, closing: 0x5D)
                }
            }
            guard let found else { throw ReadError.corrupt }
            contents = found
            rows = count == 0 ? [] : Self.split(bytes, range: found, at: 0x2C)
            guard rows.count == count else { throw ReadError.corrupt }
        }

        private static func interior(_ bytes: [UInt8], range: Range<Int>, opening: UInt8, closing: UInt8) throws -> Range<Int> {
            guard let first = range.first(where: { bytes[$0] > 0x20 }),
                  let last = range.last(where: { bytes[$0] > 0x20 }),
                  bytes[first] == opening, bytes[last] == closing else { throw ReadError.corrupt }
            return (first + 1)..<last
        }

        private static func split(_ bytes: [UInt8], range: Range<Int>, at separator: UInt8) -> [Range<Int>] {
            var parts: [Range<Int>] = []
            var start = range.lowerBound, depth = 0
            var quoted = false, escaped = false
            for index in range {
                let byte = bytes[index]
                if quoted {
                    if escaped { escaped = false }
                    else if byte == 0x5C { escaped = true }
                    else if byte == 0x22 { quoted = false }
                } else {
                    switch byte {
                    case 0x22: quoted = true
                    case 0x5B, 0x7B: depth += 1
                    case 0x5D, 0x7D: depth -= 1
                    case separator where depth == 0:
                        parts.append(start..<index)
                        start = index + 1
                    default: break
                    }
                }
            }
            parts.append(start..<range.upperBound)
            return parts
        }
    }
}
