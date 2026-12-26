import Foundation
import Testing
import ErosCore
import ErosServices

@MainActor
struct QuickSearchPreferencesTests {
    let suite = "p3-08-" + UUID().uuidString
    let account = AccountID(UUID())

    @Test func scopedLocationSurvivesReopenAndNormalSave() throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = QuickSearchPreferences(defaults: defaults)
        let old = try store.save(terms: "q", filters: .init(), account: account)
        let key = GalleryKey(site: .eh, galleryID: try GalleryID(321))
        let summary = try GallerySummary(reference: GalleryReference(key: key, token: SensitiveText("synthetic")),
                                         title: "Title", postedAt: Date(timeIntervalSince1970: 86401))
        let bookmark = try #require(QuickSearchBookmark(summary: summary))
        let updated = try store.save(terms: "q", filters: .init(), account: account, bookmark: bookmark)
        #expect(updated.id == old.id)
        #expect(updated.fromLatest == old)
        #expect(try updated.bookmark(for: .eh)?.position?.parameter().value == "1970-01-02")
        #expect(updated.bookmark(for: .ex) == nil)
        let normal = try store.save(terms: "q", filters: .init(), account: account)
        #expect(normal == updated)
        #expect(try QuickSearchPreferences(defaults: defaults).load(account: account).presets == [updated])
        let data = try JSONEncoder().encode(updated)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["bookmarks"] = 42
        let decoded = try JSONDecoder().decode(QuickSearchPreset.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded == old)
        try store.remove(old.id, account: account)
        #expect(try store.load(account: account).presets.isEmpty)
    }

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
        #expect(throws: QuickSearchPreferences.ReadError.unsupportedVersion) {
            try store.save(terms: "unused", filters: SearchFilterSelection(), account: account)
        }
        #expect(throws: QuickSearchPreferences.ReadError.unsupportedVersion) {
            try store.remove(valid.id, account: account)
        }
        #expect(defaults.data(forKey: key) == future)
    }

    @Test func ordinaryEditsKeepOpaqueRowsAndDuplicateIDsUntilRepair() throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = QuickSearchPreferences(defaults: defaults)
        let filters = SearchFilterSelection()
        let duplicate = UUID().uuidString
        let other = UUID().uuidString
        let raw = #"""
        {"version":1,"futureEnvelope":{"big":123456789012345678901234567890123456789012345678901234567890},"presets":[
          {"id":"\#(duplicate)","terms":"first","filters":{},"future":"preserve {this}"},
          {"id":"\#(duplicate)","terms":"hidden","filters":{},"opaque":[null,{"precision":1.12345678901234567890123456789012345678901234567890}]},
          {"wrong":["comma, ] closing","\"quoted\""]},null,
          {"id":"\#(other)","terms":"other","filters":{}}
        ]}
        """#
        // Filters use the production encoder, including the required categories field.
        let encodedFilters = try #require(String(data: JSONEncoder().encode(filters), encoding: .utf8))
        let initial = raw.replacingOccurrences(of: #""filters":{}"#, with: #""filters":"# + encodedFilters)
        defaults.set(Data(initial.utf8), forKey: key)

        let snapshot = try store.load(account: account)
        #expect(snapshot.presets.map(\.terms) == ["first", "other"])
        #expect(snapshot.damagedCount == 3)
        let duplicateSave = try store.save(terms: "first", filters: filters, account: account)
        #expect(defaults.data(forKey: key) == Data(initial.utf8))
        let added = try store.save(terms: "new", filters: filters, account: account)
        let reopened = QuickSearchPreferences(defaults: defaults)
        #expect(try reopened.load(account: account).damagedCount == 3)
        try reopened.remove(try #require(UUID(uuidString: other)), account: account)
        #expect(try reopened.load(account: account).presets.map(\.terms) == ["new", "first"])
        let beforeConflict = try #require(defaults.data(forKey: key))
        let text = try #require(String(data: beforeConflict, encoding: .utf8))
        #expect(text.contains("123456789012345678901234567890123456789012345678901234567890"))
        #expect(text.contains("1.12345678901234567890123456789012345678901234567890"))
        #expect(text.contains(#""future":"preserve {this}""#))
        #expect(text.contains(#""wrong":["comma, ] closing","\"quoted\""]"#))
        #expect(try reopened.load(account: account).damagedCount == 3)
        #expect(throws: QuickSearchPreferences.EditError.conflictingID) {
            try reopened.remove(duplicateSave.id, account: account)
        }
        #expect(defaults.data(forKey: key) == beforeConflict)
        try reopened.repair(account: account)
        let repaired = try reopened.load(account: account)
        #expect(repaired.damagedCount == 0)
        #expect(repaired.presets.map(\.id) == [added.id, duplicateSave.id])
        let repairedData = try #require(defaults.data(forKey: key))
        let repairedText = try #require(String(data: repairedData, encoding: .utf8))
        #expect(repairedText.contains("123456789012345678901234567890123456789012345678901234567890"))
        #expect(repairedText.contains(#""future":"preserve {this}""#))
        try reopened.remove(duplicateSave.id, account: account)
        #expect(try reopened.load(account: account).presets == [added])
    }

    @Test(arguments: [String.Encoding.utf8, .utf16LittleEndian, .utf16BigEndian, .utf32LittleEndian, .utf32BigEndian])
    func retainedDocumentKeepsItsEncodingAndEscapedArrayKey(_ encoding: String.Encoding) throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = QuickSearchPreferences(defaults: defaults)
        let original = #"{"prefix":{"presets":["ignored"]},"\u0070resets":[],"version":1,"tail":"漢字"}"#
        let originalData = try #require(original.data(using: encoding))
        defaults.set(originalData, forKey: key)
        let preset = try store.save(terms: "normal", filters: SearchFilterSelection(), account: account)
        #expect(try store.load(account: account).presets == [preset])
        try store.remove(preset.id, account: account)
        #expect(defaults.data(forKey: key) == originalData)
    }

    private var key: String { "native.quickSearch.presets." + account.value.uuidString }
}
