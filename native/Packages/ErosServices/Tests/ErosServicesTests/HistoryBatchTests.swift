import Foundation
import Testing
import ErosCore
@testable import ErosPersistence
import ErosServices

@MainActor struct HistoryBatchTests {
    @Test func readingListLifecycle() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteDatabase(url: url.appendingPathComponent("list.sqlite"))
        let account = AccountID(UUID())
        let scope = SessionScope(storage: StorageScope(accountID: account, site: .ex), generation: 1)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let state = ReadingListState(), id = try GalleryID(1)
        #expect(state.hasRecord(id, scope: scope) == nil)
        try await db.seedHistoryBatch(1, account: account)
        let task = Task { await state.observe([id], scope: scope, database: db, sessions: sessions) }
        defer { task.cancel() }
        for _ in 0..<100 where state.hasRecord(id, scope: scope) != true { try await Task.sleep(for: .milliseconds(5)) }
        #expect(state.page(id, scope: scope, total: 10) == 1)
        #expect(state.page(id, scope: scope, total: nil) == nil)
        #expect(state.page(id, scope: scope, total: 0) == nil)
        #expect(state.page(id, scope: SessionScope(storage: scope.storage, generation: 2), total: 10) == nil)
        try await db.removeAccountProgress(galleryID: id, account: account)
        for _ in 0..<100 where state.hasRecord(id, scope: scope) != false { try await Task.sleep(for: .milliseconds(5)) }
        #expect(state.hasRecord(id, scope: scope) == false)
        await db.close()
    }

    @Test(arguments: [0, 100, 10_000])
    func fullRange(_ count: Int) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteDatabase(url: url.appendingPathComponent("batch.sqlite"))
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let model = HistoryViewModel(database: db, sessions: sessions, scope: scope)
        try await db.seedHistoryBatch(count, account: scope.storage.accountID)
        for _ in 0..<3 {
            #if DEBUG
            let start = await db.historyStatements()
            #endif
            let clock = ContinuousClock.now
            await model.load()
            let elapsed = clock.duration(to: .now)
            #if DEBUG
            let sql = await db.historyStatements() - start
            #expect(sql <= 2 + (count + 255) / 256)
            print("P12BENCH \(count) rows \(sql) sql \(elapsed)")
            #endif
            #expect(model.items.count == count)
            #expect(model.items.first?.progress.scope.site == (count == 0 ? nil : .eh))
            #expect(model.items.enumerated().allSatisfy { $0.element.id.value == Int64($0.offset + 1) })
        }
        if count > 0 {
            let ids = Set(model.items.map(\.id))
            let latest = try await db.latestProgress(account: scope.storage.accountID, ids: ids)
            #expect(latest.count == count)
            let firstID = try GalleryID(1)
            #expect(latest[firstID]?.scope.site == .eh)
            let other = try await db.latestProgress(account: AccountID(UUID()), ids: ids)
            #expect(other.isEmpty)
            let first = Task { await model.search("画师") }
            await Task.yield()
            first.cancel()
            await model.search("原題 + NEEDLE")
            _ = await first.value
            #expect(model.results.map(\.id.value) == [Int64(count)])
            await model.search("artist:画师")
            #expect(model.results.count == count)
            await model.search("missing")
            #expect(model.results.isEmpty)
            await model.search("")
            #expect(model.results.count == count)
        }
        await db.close()
    }
}

private extension SQLiteDatabase {
    #if DEBUG
    func historyStatements() -> Int { connection.diagnosticStatementCount }
    #endif
    func seedHistoryBatch(_ count: Int, account: AccountID) throws {
        try connection.transaction {
            for i in 0..<count {
                let id = try GalleryID(Int64(i + 1))
                for site: Site in (i == 0 ? [.eh, .ex] : [.eh]) {
                    let scope = StorageScope(accountID: account, site: site)
                    let key = GalleryKey(site: site, galleryID: id)
                    let summary = try GallerySummary(reference: GalleryReference(key: key, token: SensitiveText("fake")),
                        title: i == count - 1 ? "原題 + needle" : "Item \(i)", pageCount: NonnegativeCount(10),
                        listTags: [TagGroup(namespace: "artist", tags: ["画师"])])
                    let progress = try ReadingProgress(scope: scope, galleryID: id, index: PageIndex(0),
                        fraction: UnitFraction(0), readingMode: .vertical, updatedAt: Date(timeIntervalSince1970: 12345))
                    let k: [SQLValue] = [.text(account.value.uuidString), .text(site.rawValue), .integer(id.value)]
                    try connection.execute("INSERT INTO galleries(account,site,gid,pageCount,payload) VALUES (?,?,?,10,?)",
                        k + [.blob(try JSONEncoder().encode(summary))])
                    try connection.execute("INSERT INTO reading_progress(account,site,gid,pageIndex,updatedAt,payload) VALUES (?,?,?,0,'1970',?)",
                        k + [.blob(try JSONEncoder().encode(progress))])
                }
            }
        }
    }
}
