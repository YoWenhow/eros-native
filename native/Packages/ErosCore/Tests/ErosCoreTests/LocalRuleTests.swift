import Foundation
import XCTest
import ErosCore

final class LocalRuleTests: XCTestCase {
    let account = AccountID(UUID())
    func summary(tags: [TagGroup]? = nil, category: String? = nil, uploader: String? = nil) throws -> GallerySummary {
        try GallerySummary(reference: GalleryReference(key: GalleryKey(site: .eh, galleryID: GalleryID(7)), token: SensitiveText("synthetic")),
                           title: "Synthetic", category: category, uploader: uploader, listTags: tags)
    }
    func testExactNormalizedAnyMatchAndNamespace() throws {
        let artist = try LocalDisplayRule(account: account, kind: .tag, namespace: "artist", value: "  ALP ")
        let other = try LocalDisplayRule(account: account, kind: .uploader, value: "someone")
        let hit = try summary(tags: [TagGroup(namespace: "artist", tags: ["alp"])])
        XCTAssertEqual(LocalRuleEvaluator.evaluate(hit, rules: [other, artist], account: account).matches, [artist])
        for group in [TagGroup(namespace: "group", tags: ["alp"]), TagGroup(namespace: "artist", tags: ["alp extra"])] {
            let result = LocalRuleEvaluator.evaluate(try summary(tags: [group]), rules: [artist], account: account)
            XCTAssertFalse(result.hidden); XCTAssertTrue(result.hasUnknown)
        }
    }
    func testMissingMetadataUnknownAndCompleteTagsNegative() throws {
        let language = try LocalDisplayRule(account: account, kind: .language, value: "chinese")
        let uploader = try LocalDisplayRule(account: account, kind: .uploader, value: "user")
        let result = LocalRuleEvaluator.evaluate(try summary(), rules: [language, uploader], account: account)
        XCTAssertTrue(result.hasUnknown); XCTAssertFalse(result.hidden)
        let known = LocalRuleEvaluator.evaluate(try summary(uploader: "other"), rules: [language, uploader], account: account, completeTags: [])
        XCTAssertFalse(known.hasUnknown); XCTAssertFalse(known.hidden)
        XCTAssertTrue(LocalRuleEvaluator.evaluate(try summary(), rules: [language], account: account,
            completeTags: [TagGroup(namespace: "language", tags: ["Chinese"])]).hidden)
    }
    func testDisabledRemovedAndOtherAccountRestore() throws {
        let item = try summary(category: "Manga")
        let rule = try LocalDisplayRule(account: account, kind: .category, value: "manga")
        let disabled = try LocalDisplayRule(account: account, enabled: false, kind: .category, value: "manga")
        XCTAssertTrue(LocalRuleEvaluator.evaluate(item, rules: [rule], account: account).hidden)
        XCTAssertFalse(LocalRuleEvaluator.evaluate(item, rules: [disabled], account: account).hidden)
        XCTAssertFalse(LocalRuleEvaluator.evaluate(item, rules: [], account: account).hidden)
        XCTAssertFalse(LocalRuleEvaluator.evaluate(item, rules: [rule], account: AccountID(UUID())).hidden)
    }
    func testProjectionForAllLibrarySourcesKeepsUnknownOrderAndReevaluatesScopedDetailTags() throws {
        let rule = try LocalDisplayRule(account: account, kind: .tag, namespace: "artist", value: "alp")
        let category = try LocalDisplayRule(account: account, kind: .category, value: "manga")
        let scope = SessionScope(storage: StorageScope(accountID: account, site: .ex), generation: 1)
        let other = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)
        func row(_ id: Int64, category: String? = nil) throws -> GallerySummary {
            try GallerySummary(reference: GalleryReference(key: GalleryKey(site: .ex, galleryID: GalleryID(id)),
                token: SensitiveText("synthetic")), title: "Fixture", category: category)
        }
        let rows = try [row(2), row(1, category: "manga"), row(3)]
        let second = rows[2].reference.key
        let ids: ([GallerySummary]) -> [Int64] = { $0.map(\.reference.key.galleryID.value) }
        for source in LibrarySourceSelection.all {
            let query = source.query
            XCTAssertEqual(query.source, source.source)
            let context = RequestContext(scope: scope, queryID: UUID())
            var tags = LibraryRuleTags()
            let hidden = LocalRuleEvaluator.hiddenKeys(in: rows, rules: [rule, category], account: account)
            XCTAssertEqual(ids(rows.filter { !hidden.contains($0.reference.key) }), [2, 3])
            tags.record([TagGroup(namespace: "artist", tags: ["ALP"])], for: second, context: context)
            let confirmed = LocalRuleEvaluator.hiddenKeys(in: rows, rules: [rule, category], account: account,
                                                           completeTags: tags.tags(for: context))
            XCTAssertEqual(ids(rows.filter { !confirmed.contains($0.reference.key) }), [2])
            XCTAssertEqual(tags.tags(for: RequestContext(scope: other, queryID: context.queryID)), [:])
            XCTAssertEqual(tags.tags(for: RequestContext(scope: scope, queryID: UUID())), [:])
            XCTAssertTrue(LocalRuleEvaluator.hiddenKeys(in: rows, rules: [rule, category],
                account: other.storage.accountID, completeTags: tags.tags(for: context)).isEmpty)
            XCTAssertEqual(LocalRuleEvaluator.hiddenKeys(in: rows, rules: [category], account: account,
                completeTags: tags.tags(for: context)), hidden)
        }
    }

    func testInvalidRulesAndCodable() throws {
        XCTAssertThrowsError(try LocalDisplayRule(account: account, kind: .tag, value: "x"))
        XCTAssertThrowsError(try LocalDisplayRule(account: account, kind: .uploader, value: " "))
        let rule = try LocalDisplayRule(account: account, kind: .language, value: "english")
        XCTAssertEqual(try JSONDecoder().decode(LocalDisplayRule.self, from: JSONEncoder().encode(rule)), rule)
    }
    func testHiddenPageBudgetStopsAfterThreeAndManualReset() {
        var budget = HiddenPageBudget()
        XCTAssertFalse(budget.consume(allHidden: false, hasNext: true))
        XCTAssertFalse(budget.consume(allHidden: true, hasNext: false))
        for _ in 0..<3 { XCTAssertTrue(budget.consume(allHidden: true, hasNext: true)) }
        XCTAssertFalse(budget.consume(allHidden: true, hasNext: true))
        budget.reset()
        XCTAssertTrue(budget.consume(allHidden: true, hasNext: true))
    }
}
