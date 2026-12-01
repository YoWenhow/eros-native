import Foundation
import ErosCore

public struct QuickSearchPreset: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let terms: String
    public let filters: SearchFilterSelection

    public init(id: UUID = UUID(), terms: String, filters: SearchFilterSelection) throws {
        let terms = filters.query(terms: terms).terms
        guard !terms.isEmpty || filters.activeCount > 0 else { throw AppError.invalidInput }
        self.id = id
        self.terms = terms
        self.filters = filters
    }

    private enum CodingKeys: String, CodingKey { case id, terms, filters }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: container.decode(UUID.self, forKey: .id),
            terms: container.decode(String.self, forKey: .terms),
            filters: container.decode(SearchFilterSelection.self, forKey: .filters))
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

    public func load(account: AccountID) throws -> Snapshot {
        guard let stored = defaults.object(forKey: key(account)) else {
            return Snapshot(presets: [], damagedCount: 0)
        }
        guard let data = stored as? Data else { throw ReadError.corrupt }
        do {
            let record = try JSONDecoder().decode(Record.self, from: data)
            return Snapshot(presets: record.presets, damagedCount: record.damagedCount)
        } catch ReadError.unsupportedVersion {
            throw ReadError.unsupportedVersion
        } catch {
            throw ReadError.corrupt
        }
    }

    @discardableResult public func save(terms: String, filters: SearchFilterSelection,
                                        account: AccountID) throws -> QuickSearchPreset {
        let candidate = try QuickSearchPreset(terms: terms, filters: filters)
        let current = try load(account: account).presets
        if let existing = current.first(where: { $0.terms == candidate.terms && $0.filters == candidate.filters }) {
            return existing
        }
        try write([candidate] + current, account: account)
        return candidate
    }

    public func remove(_ id: UUID, account: AccountID) throws {
        let current = try load(account: account).presets
        let remaining = current.filter { $0.id != id }
        if remaining.count != current.count { try write(remaining, account: account) }
    }

    public func repair(account: AccountID) throws {
        let current: Snapshot
        do {
            current = try load(account: account)
        } catch ReadError.corrupt {
            try write([], account: account)
            return
        }
        if current.damagedCount > 0 { try write(current.presets, account: account) }
    }

    private func write(_ presets: [QuickSearchPreset], account: AccountID) throws {
        defaults.set(try JSONEncoder().encode(Record(presets: presets)), forKey: key(account))
    }

    private func key(_ account: AccountID) -> String {
        "native.quickSearch.presets." + account.value.uuidString
    }

    private struct Record: Codable {
        private static let currentVersion = 1
        let version: Int
        let presets: [QuickSearchPreset]
        let damagedCount: Int

        enum CodingKeys: String, CodingKey { case version, presets }

        init(presets: [QuickSearchPreset]) {
            version = Self.currentVersion
            self.presets = presets
            damagedCount = 0
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            guard version == Self.currentVersion else { throw ReadError.unsupportedVersion }
            let entries = try container.decode([DecodedPreset].self, forKey: .presets)
            var ids = Set<UUID>()
            presets = entries.compactMap(\.value).filter { ids.insert($0.id).inserted }
            damagedCount = entries.count - presets.count
        }

        private struct DecodedPreset: Decodable {
            let value: QuickSearchPreset?

            init(from decoder: any Decoder) {
                value = try? QuickSearchPreset(from: decoder)
            }
        }
    }
}
