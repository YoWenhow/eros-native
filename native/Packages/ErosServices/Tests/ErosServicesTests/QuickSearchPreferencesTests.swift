import Foundation
import Testing
import ErosCore
import ErosServices

@MainActor
struct QuickSearchPreferencesTests {
    let suite = "p3-08-" + UUID().uuidString
    let account = AccountID(UUID())

    @Test func deduplicatesNormalizedPresetsAndKeepsOwnerRecordsSeparate() throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = QuickSearchPreferences(defaults: defaults)
        let expression = "artist:\"blue moon\"  title:a+b 中文"
        let empty = SearchFilterSelection()
        var draft = SearchFilterDraft()
        draft.excludedCategories = [.manga]
        let filtered = try SearchFilterSelection(draft: draft)
        #expect(try store.load(account: account).presets.isEmpty)
        #expect(throws: AppError.invalidInput) {
            try store.save(terms: " \n ", filters: empty, account: account)
        }

        let onlyTerms = try store.save(terms: " \t" + expression + "  ", filters: empty, account: account)
        let both = try store.save(terms: expression, filters: filtered, account: account)
        let onlyFilters = try store.save(terms: "\n", filters: filtered, account: account)
        let repeatTerms = try store.save(terms: expression, filters: empty, account: account)
        #expect(onlyTerms.terms == expression)
        #expect(onlyFilters.terms.isEmpty)
        #expect(onlyTerms.id == repeatTerms.id)
        #expect(both.id != onlyTerms.id)

        let reopened = QuickSearchPreferences(defaults: defaults)
        #expect(try reopened.load(account: account).presets == [onlyFilters, both, onlyTerms])
        let other = AccountID(UUID())
        try reopened.remove(onlyTerms.id, account: other)
        #expect(try reopened.load(account: other).presets.isEmpty)
        #expect(try reopened.load(account: account).presets.count == 3)
        try reopened.remove(onlyTerms.id, account: account)
        #expect(try store.load(account: account).presets == [onlyFilters, both])

        let data = try #require(defaults.data(forKey: key))
        let envelope = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try #require(envelope["presets"] as? [[String: Any]])
        #expect(envelope["version"] as? Int == 1)
        #expect(Set(envelope.keys) == ["version", "presets"])
        #expect(rows.allSatisfy { Set($0.keys) == ["id", "terms", "filters"] })
    }

    @Test func repairRecoversReadableRowsAndRejectsUnknownFormat() throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = QuickSearchPreferences(defaults: defaults)
        let valid = try QuickSearchPreset(terms: "title:synthetic", filters: SearchFilterSelection())
        let row = try JSONSerialization.jsonObject(with: JSONEncoder().encode(valid))
        defaults.set(try JSONSerialization.data(withJSONObject: [
            "version": 1, "presets": [row, ["id": "broken"], NSNull(), row]
        ]), forKey: key)

        let read = try store.load(account: account)
        #expect(read.presets == [valid])
        #expect(read.damagedCount == 3)
        try store.repair(account: account)
        let repaired = try store.load(account: account)
        #expect(repaired.presets == [valid])
        #expect(repaired.damagedCount == 0)

        defaults.set(Data("bad JSON".utf8), forKey: key)
        #expect(throws: QuickSearchPreferences.ReadError.corrupt) { try store.load(account: account) }
        try store.repair(account: account)
        #expect(try store.load(account: account).presets.isEmpty)

        let future = Data(#"{"version":2,"presets":[]}"#.utf8)
        defaults.set(future, forKey: key)
        #expect(throws: QuickSearchPreferences.ReadError.unsupportedVersion) {
            try store.repair(account: account)
        }
        #expect(defaults.data(forKey: key) == future)
    }

    private var key: String { "native.quickSearch.presets." + account.value.uuidString }
}
