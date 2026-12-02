import Foundation
import Testing
import ErosCore
@testable import ErosPersistence
import ErosServices

@MainActor struct HistorySummaryRecoveryTests {
    private func seed(_ id: Int64, in database: SQLiteDatabase, scope: StorageScope) async throws -> GallerySummary {
        let key = try GalleryKey(site: scope.site, galleryID: GalleryID(id))
        let summary = try GallerySummary(reference: GalleryReference(key: key, token: SensitiveText("synthetic")),
            title: "Initial", pageCount: NonnegativeCount(12), sourceTitles: GallerySourceTitles(gn: "Original", gj: nil))
        try await database.saveGallery(summary, scope: scope)
        try await database.saveProgress(ReadingProgress(scope: scope, galleryID: key.galleryID, index: PageIndex(6),
            fraction: UnitFraction(0.3), readingMode: .vertical, updatedAt: Date(timeIntervalSince1970: Double(id))))
        return summary
    }

    @Test(arguments: [false, true])
    func favoriteWithMissingLengthKeepsKnownCountInPersistedSummary(fromDetail: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("history.sqlite")
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let database = try SQLiteDatabase(url: url)
        let initial = try await seed(42, in: database, scope: scope.storage)
        let sparse: GallerySummary
        if fromDetail {
            let html = "<h1 id='gn'>Updated title</h1><div id='gdd'><table><tbody><tr><td>Visible:</td><td>Yes</td></tr></tbody></table></div>"
            let url = try #require(URL(string: "https://example.invalid/g/42/synthetic/"))
            let response = try HTTPResponse(requestID: UUID(), scope: scope, status: 200,
                headers: ["content-type": "text/html; charset=utf-8"], body: Data(html.utf8), finalURL: url)
            sparse = try GalleryDetailParser(policy: ParsingPolicy(ehHost: "example.invalid"))
                .parse(response, reference: initial.reference).summary
            #expect(sparse.sourceTitles?.gn == "Updated title")
        } else {
            sparse = try GallerySummary(reference: initial.reference, title: "Updated title")
        }
        #expect(sparse.pageCount == nil)
        let favorite = LocalFavoritesViewModel(database: database, sessions: sessions, scope: scope)
        await favorite.set(sparse, saved: true)
        #expect(favorite.error == nil)
        await database.close()

        let raw = try SQLiteConnection(path: url.path)
        defer { raw.close() }
        let row = try #require(raw.rows("SELECT payload FROM galleries WHERE gid=42").first)
        guard case .blob(let payload) = row[0] else { Issue.record("Missing gallery payload"); return }
        let stored = try JSONDecoder().decode(GallerySummary.self, from: payload)
        #expect(stored.pageCount == initial.pageCount)
        #expect(stored.title == sparse.title)
        #expect(stored.sourceTitles == (sparse.sourceTitles ?? initial.sourceTitles))
        let reopened = try SQLiteDatabase(url: url)
        let history = HistoryViewModel(database: reopened, sessions: sessions, scope: scope)
        await history.load()
        #expect(history.error == nil)
        #expect(history.items.map(\.id.value) == [42])
        await reopened.close()
    }

    @Test func legacyMissingCountAndUnreadableNeighborAreIsolatedOnReopen() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("history.sqlite")
        let owner = AccountID(UUID())
        let scope = SessionScope(storage: StorageScope(accountID: owner, site: .ex), generation: 1)
        let otherSite = StorageScope(accountID: owner, site: .eh)
        let foreign = StorageScope(accountID: AccountID(UUID()), site: .eh)
        let database = try SQLiteDatabase(url: url)
        let legacy = try await seed(42, in: database, scope: otherSite)
        let damaged = try await seed(43, in: database, scope: otherSite)
        _ = try await seed(44, in: database, scope: scope.storage)
        _ = try await seed(43, in: database, scope: foreign)
        await database.close()

        let raw = try SQLiteConnection(path: url.path)
        let sparse = try GallerySummary(reference: legacy.reference, title: "Legacy sparse")
        try raw.execute("UPDATE galleries SET payload=? WHERE account=? AND site='eh' AND gid=42",
            [.blob(try JSONEncoder().encode(sparse)), .text(owner.value.uuidString)])
        try raw.execute("UPDATE galleries SET payload=X'00' WHERE account=? AND site='eh' AND gid=43",
            [.text(owner.value.uuidString)])
        raw.close()

        let reopened = try SQLiteDatabase(url: url)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let history = HistoryViewModel(database: reopened, sessions: sessions, scope: scope)
        await history.load()
        #expect(history.items.map(\.id.value) == [44, 42])
        #expect(history.items.last?.summary.pageCount?.value == 12)
        #expect(history.items.last?.summary.reference.key.site == .ex)
        #expect(history.items.last?.progress.scope == otherSite)
        #expect(history.items.last?.progress.index.value == 6)
        #expect(history.error == .parseMismatch)
        #expect(try await reopened.accountProgressList(account: owner).map(\.galleryID.value) == [44, 43, 42])
        #expect(try await reopened.accountProgressList(account: foreign.accountID).map(\.galleryID.value) == [43])
        // An independent repair of the one corrupt payload makes the original progress visible again.
        try await reopened.saveGallery(damaged, scope: otherSite)
        await history.load()
        #expect(history.error == nil)
        #expect(history.items.map(\.id.value) == [44, 43, 42])
        await reopened.close()
    }
}
