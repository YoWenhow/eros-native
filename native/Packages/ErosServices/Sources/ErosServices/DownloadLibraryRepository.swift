import Foundation
import Synchronization
import ErosCore
import ErosPersistence

public struct DownloadLibraryViewSnapshot: Sendable {
    public let target: DownloadLibraryTarget
    public let sort: DownloadSort
    public let folders: [DownloadFolder]
    public let counts: [DownloadLibraryTarget:Int]
    public let items: [DownloadLibraryItem]
    public init(target: DownloadLibraryTarget, sort: DownloadSort, folders: [DownloadFolder], counts: [DownloadLibraryTarget:Int], items: [DownloadLibraryItem]) {
        self.target=target; self.sort=sort; self.folders=folders; self.counts=counts; self.items=items
    }
}
public protocol DownloadLibraryReading: Sendable {
    func load(target: DownloadLibraryTarget, scope: SessionScope, force: Bool) async throws -> DownloadLibraryViewSnapshot
    func saveSort(_ sort: DownloadSort, target: DownloadLibraryTarget, scope: SessionScope) async throws
}
public enum DownloadLibraryControl: Sendable { case pause, resume, cancel, delete }
public protocol DownloadLibraryControlling: Sendable {
    func control(_ action: DownloadLibraryControl, id: UUID, scope: SessionScope) async throws
}
extension DownloadCoordinator: DownloadLibraryControlling {
    public func control(_ action: DownloadLibraryControl, id: UUID, scope: SessionScope) async throws {
        switch action {
        case .pause: try await pause(id:id,scope:scope)
        case .resume: try await resume(id:id,scope:scope)
        case .cancel: try await cancel(id:id,scope:scope)
        case .delete: try await delete(id:id,scope:scope)
        }
    }
}
/// One live database. Gallery lists can also verify files through the local verifier.
public actor DownloadLibraryRepository: DownloadLibraryReading {
    private nonisolated let database: SQLiteDatabase
    private let sessions: any SessionProvider

    public nonisolated func observeReading(_ state: ReadingListState, ids: Set<GalleryID>, scope: SessionScope) async {
        await state.observe(ids, scope: scope, database: database, sessions: sessions)
    }

    private struct CacheKey: Hashable {
        let scope: SessionScope
        let target: DownloadLibraryTarget
    }

    private struct CachedRead: Sendable {
        let token: [String]
        let revision: UInt64?
        let snapshot: DownloadLibraryViewSnapshot
    }

    private nonisolated let cache = Mutex(ReaderMemoryCache<CacheKey, CachedRead>(maximumCost: 6_000, maximumCount: 4))
    private var request = UUID()
    private let downloadStatusSite: Site?
    private let availableSites: (@Sendable (AccountID) async -> Set<Site>)?
    private let verifyFileHealth: (@Sendable (GalleryDownloadTask) async throws -> DownloadFileHealth)?

    public init(database: SQLiteDatabase, sessions: any SessionProvider,
                verifyFileHealth: (@Sendable (GalleryDownloadTask) async throws -> DownloadFileHealth)? = nil,
                downloadStatusSite: Site? = nil,
                availableSites: (@Sendable (AccountID) async -> Set<Site>)? = nil) {
        self.database = database
        self.sessions = sessions
        self.verifyFileHealth = verifyFileHealth
        self.downloadStatusSite = downloadStatusSite
        self.availableSites = availableSites
    }

    public func downloadSites(scope: SessionScope) async -> Set<Site> {
        guard let availableSites else { return [downloadStatusSite ?? scope.storage.site] }
        return await availableSites(scope.storage.accountID)
    }

    private func check(_ scope: SessionScope) async throws {
        try Task.checkCancellation()
        guard try await sessions.current().scope == scope else { throw AppError.staleSession }
        try Task.checkCancellation()
    }
    /// A gallery list reads its own IDs independently of the download screen snapshot.
    public func galleryDownloadProjections(galleryIDs: Set<GalleryID>, scope: SessionScope) async throws -> [GalleryID: GalleryDownloadProjection] {
        try await check(scope)
        let projections = try await database.galleryDownloadProjections(account: scope.storage.accountID, galleryIDs: galleryIDs)
        try await check(scope)
        return projections
    }
    func watchGalleryDownloads(galleryIDs: Set<GalleryID>, scope: SessionScope) async throws -> GalleryDownloadWatch {
        try await check(scope)
        return await database.watchGalleryDownloads(account: scope.storage.accountID, galleryIDs: galleryIDs)
    }

    func takeGalleryDownloadChanges(_ watch: GalleryDownloadWatch) async -> GalleryDownloadChanges {
        await database.takeGalleryDownloadChanges(watch)
    }

    func pendingGalleryDownloadChanges(_ watch: GalleryDownloadWatch) async -> GalleryDownloadChanges {
        await database.pendingGalleryDownloadChanges(watch)
    }

    func stopGalleryDownloadWatch(_ watch: GalleryDownloadWatch) async {
        await database.stopGalleryDownloadWatch(watch)
    }

    func galleryDownloadHealth(task: GalleryDownloadTask, scope: SessionScope) async throws -> DownloadFileHealth {
        guard task.contentKey.account == scope.storage.accountID else { throw AppError.scopeMismatch }
        try await check(scope)
        let health = try await verifyFileHealth?(task) ?? .unverified
        try await check(scope)
        return health
    }

    public func saveSort(_ sort: DownloadSort, target: DownloadLibraryTarget, scope: SessionScope) async throws {
        try await check(scope)
        try await database.saveSort(target:target,sort:sort,account:scope.storage.accountID)
        try await check(scope)
        request = UUID()
        cache.withLock { $0.clear() }
    }
    public nonisolated func preparedSnapshot(target: DownloadLibraryTarget, scope: SessionScope) -> DownloadLibraryViewSnapshot? {
        guard let revision = database.downloadPresentationRevision else { return nil }
        let key = CacheKey(scope: scope, target: target)
        let entry = cache.withLock { $0.value(for: key) }
        guard let entry, entry.revision == revision, database.downloadPresentationRevision == revision else { return nil }
        return entry.snapshot
    }

    public func load(target: DownloadLibraryTarget, scope: SessionScope, force: Bool = false) async throws -> DownloadLibraryViewSnapshot {
        let ticket = UUID()
        request = ticket
        try await check(scope)
        let key = CacheKey(scope: scope, target: target)
        let previous = cache.withLock { $0.value(for: key) }
        let read: CachedRead
        if target == .unfinished, !force, let previous, let revision = previous.revision,
           revision == database.downloadPresentationRevision {
            read = previous
        } else if target != .unfinished, !force, let previous,
                  let updated = try await polling(previous, account: scope.storage.accountID) {
            read = updated
        } else {
            let fresh = try await database.readDownloadLibraryTarget(target, account: scope.storage.accountID)
            let selected = DownloadLibrarySort.sorted(fresh.items, by: fresh.sort)
            let snapshot = DownloadLibraryViewSnapshot(target: fresh.target, sort: fresh.sort, folders: fresh.folders,
                counts: fresh.counts, items: selected)
            read = CachedRead(token: fresh.changeToken, revision: fresh.revision, snapshot: snapshot)
        }
        try await check(scope)
        if request == ticket {
            cache.withLock { $0.insert(read, for: key, cost: max(1, read.snapshot.items.count)) }
        }
        return read.snapshot
    }

    private func polling(_ previous: CachedRead, account: AccountID) async throws -> CachedRead? {
        let poll = try await database.pollDownloadLibrary(account: account)
        guard previous.token == poll.changeToken else { return nil }
        let updates = Dictionary(uniqueKeysWithValues: poll.progress.map { ($0.jobID, $0) })
        let unfinished = poll.progress.filter { $0.state != .completed }
        let items = try previous.snapshot.items.map { item -> DownloadLibraryItem in
            guard let row = updates[item.jobID] else { throw PersistenceError.corruptRecord }
            return try DownloadLibraryItem(jobID: item.jobID, owner: item.owner, folderID: item.folderID, summary: item.summary,
                state: row.state, completedPages: row.completed, totalPages: row.total, addedAt: item.addedAt,
                firstCompletedAt: item.firstCompletedAt, completionTimePolicy: item.completionTimePolicy,
                completionTimeOrigin: item.completionTimeOrigin, membershipRevision: item.membershipRevision,
                metadataRevision: item.metadataRevision, metadata: item.metadata, skippedPages: row.skipped,
                sourceKind: item.sourceKind, variant: item.variant, storedBytes: row.storedBytes)
        }
        var counts = previous.snapshot.counts
        counts[.unfinished] = unfinished.count
        let snapshot = DownloadLibraryViewSnapshot(target: previous.snapshot.target, sort: previous.snapshot.sort,
            folders: previous.snapshot.folders, counts: counts, items: items)
        return CachedRead(token: poll.changeToken, revision: poll.revision, snapshot: snapshot)
    }
}
/// Dedicated folder-home reader; never loads/sorts task details or counts pages.
public struct DownloadFolderOverviewReader: DownloadLibraryReading {
    private let database: SQLiteDatabase
    private let sessions: any SessionProvider
    public init(database: SQLiteDatabase, sessions: any SessionProvider) { self.database=database; self.sessions=sessions }
    private func check(_ scope: SessionScope) async throws {
        try Task.checkCancellation()
        guard try await sessions.current().scope == scope else { throw AppError.staleSession }
        try Task.checkCancellation()
    }
    public func load(target: DownloadLibraryTarget, scope: SessionScope, force: Bool) async throws -> DownloadLibraryViewSnapshot {
        guard target == .all else { throw AppError.invalidInput }
        try await check(scope)
        let overview=try await database.downloadFolderOverview(account:scope.storage.accountID)
        try await check(scope)
        return DownloadLibraryViewSnapshot(target:.all,sort:DownloadSort(),folders:overview.folders,counts:overview.counts,items:[])
    }
    public func saveSort(_ sort: DownloadSort, target: DownloadLibraryTarget, scope: SessionScope) async throws {
        // Folder home has no item sort UI; do not silently persist an irrelevant sort.
        throw AppError.invalidInput
    }
}
