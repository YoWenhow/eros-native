import Foundation
import Testing
import XCTest
import ErosCore
import ErosServices

private actor RetryFavorites: RemoteFavoritesRepository {
    private var failNext = false
    private var requests: [FavoritesListRequest] = []
    private let containsFavorites: Bool
    private let allowedGroups: Set<String>
    private var holdNextGroups = false
    private var heldGroups: CheckedContinuation<Void, Never>?
    private var pages: [String?: Page] = [:]
    private var updateFailure: FavoriteWriteFailure?
    private var heldCursor: String?
    private var heldList: CheckedContinuation<Void, Never>?
    private var listReached: CheckedContinuation<Bool, Never>?
    private var childRefreshFinished = false

    struct Page {
        let ids: [Int64]
        let next: String?
        let title: String

        init(_ ids: [Int64], next: String?, title: String = "Synthetic favorite") {
            self.ids = ids
            self.next = next
            self.title = title
        }
    }

    init(containsFavorites: Bool = true, allowedGroups: Set<String> = ["2"]) {
        self.containsFavorites = containsFavorites
        self.allowedGroups = allowedGroups
    }
    func failPage() { failNext = true }
    func failUpdate(_ error: FavoriteWriteFailure) { updateFailure = error }
    func cursors() -> [String?] { requests.map { $0.cursor?.opaque.value } }
    func listRequests() -> [FavoritesListRequest] { requests }
    func replacePages(_ pages: [String?: Page]) { self.pages = pages }
    func holdListRead(cursor: String) { heldCursor = cursor }
    func waitForHeldListRead() async -> Bool {
        if heldList != nil { return true }
        if childRefreshFinished { return false }
        return await withCheckedContinuation { listReached = $0 }
    }
    func finishChildRefresh() {
        childRefreshFinished = true
        listReached?.resume(returning: false)
        listReached = nil
    }
    func releaseListRead() {
        let continuation = heldList
        heldList = nil
        continuation?.resume()
    }
    func holdUpcomingGroupsRead() { holdNextGroups = true }
    func groupsReadIsHeld() -> Bool { heldGroups != nil }
    func releaseGroupsRead() {
        let continuation = heldGroups
        heldGroups = nil
        continuation?.resume()
    }
    func groups(scope: SessionScope) async -> [FavoriteGroup] {
        if holdNextGroups {
            holdNextGroups = false
            await withCheckedContinuation { heldGroups = $0 }
        }
        return []
    }
    func mutate(request: FavoriteMutation) throws { throw AppError.unsupportedContent }
    func update(request: GalleryRequest, action: FavoriteUpdate) throws -> FavoriteUpdateResult {
        if let updateFailure { throw updateFailure }
        throw AppError.unsupportedContent
    }
    func popup(request: GalleryRequest) throws -> FavoritePopup { throw AppError.unsupportedContent }
    func list(request: FavoritesListRequest) async throws -> PagedResult<GallerySummary> {
        XCTAssertTrue(allowedGroups.contains(request.groupID ?? ""))
        let cursor = request.cursor?.opaque.value
        requests.append(request)
        if cursor != nil && failNext { failNext = false; throw AppError.transport(code: -1009) }
        guard containsFavorites else { return try PagedResult(items: [], context: request.context, next: nil) }
        let page = pages[cursor] ?? Page([cursor == nil ? 42 : 43], next: cursor == "A" ? "B" : "A")
        if let heldCursor, cursor == heldCursor {
            self.heldCursor = nil
            await withCheckedContinuation { continuation in
                heldList = continuation
                listReached?.resume(returning: true)
                listReached = nil
            }
        }
        let items = try page.ids.map { id in
            let ref = try GalleryReference(
                key: GalleryKey(site: request.context.scope.storage.site, galleryID: GalleryID(id)),
                token: SensitiveText("synthetic"))
            return try GallerySummary(reference: ref, title: page.title)
        }
        let next = try page.next.map { PageCursor(context: request.context, opaque: try SensitiveText($0)) }
        return try PagedResult(items: items, context: request.context, next: next)
    }
}
@MainActor
struct FavoriteAutomaticPaginationTests {
    private let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)

    @Test func rejectsAnOldSelectionAndAScheduledPageAlreadyLoadedManually() async {
        let repo = RetryFavorites(allowedGroups: ["2", "3"])
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2", titleQuery: "old")
        let oldQuery = model.queryID

        await model.loadOnAppearance(group: "3", titleQuery: "new")
        let currentQuery = model.queryID
        await model.loadMoreIfCurrent(queryID: oldQuery, afterPage: 1)
        #expect(await repo.cursors() == [nil, nil])

        await model.more()
        await model.loadMoreIfCurrent(queryID: currentQuery, afterPage: 1)

        let requests = await repo.listRequests()
        #expect(requests.map(\.groupID) == ["2", "3", "3"])
        #expect(requests.map(\.titleQuery) == ["old", "new", "new"])
        #expect(requests.map { $0.cursor?.opaque.value } == [nil, nil, "A"])
        #expect(model.pagesLoaded == 2)
    }

    @Test func disabledScrollAndHiddenLoadLeaveTheCurrentCursorForManualLoading() async {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2")
        let query = model.queryID
        var budget = HiddenPageBudget()
        let disabled = PaginationTrigger.automatic(when: { false }, consumeBudget: {
            budget.consume(allHidden: true, hasNext: true)
        })
        await model.loadMoreIfCurrent(queryID: query, afterPage: 1, trigger: disabled)
        #expect(await repo.cursors() == [nil])
        #expect(budget.batches == 0)
        await model.loadMoreIfCurrent(queryID: query, afterPage: 1)
        await model.loadMoreIfCurrent(queryID: query, afterPage: 2, trigger: .automatic(when: { true }))
        #expect(await repo.cursors() == [nil, "A", "B"])
    }

    @Test func automaticReceiptExcludesDuplicateAndOldSelectionKeys() async throws {
        let repo = RetryFavorites(allowedGroups: ["2", "3"])
        await repo.replacePages([nil: .init([42, 43], next: "A"), "A": .init([43, 44, 44, 45], next: "B")])
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2")
        let query = model.queryID
        await model.loadMoreIfCurrent(queryID: query, afterPage: 1, trigger: .automatic(when: { true }))
        let receipt = try #require(model.pageEntrance)
        #expect(receipt.items.map(\.galleryID.value) == [44, 45])
        await model.loadOnAppearance(group: "3")
        await model.loadMoreIfCurrent(queryID: query, afterPage: 1, trigger: .automatic(when: { true }))
        #expect(model.pageEntrance == nil)
    }

    @Test func repeatedScrollEventsLoadTheCurrentPageOnce() async {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2")
        let query = model.queryID

        await model.loadMoreIfCurrent(queryID: query, afterPage: 1)
        await model.loadMoreIfCurrent(queryID: query, afterPage: 1)

        #expect(await repo.cursors() == [nil, "A"])
        #expect(model.pagesLoaded == 2)
        #expect(model.items.count == 2)
    }

    @Test func scrollEventsLeaveAFailedPageForExplicitRetry() async {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2", titleQuery: "favorite")
        let query = model.queryID
        await repo.failPage()

        await model.loadMoreIfCurrent(queryID: query, afterPage: 1)
        await model.loadMoreIfCurrent(queryID: query, afterPage: 1)
        #expect(model.error == .transport(code: -1009))
        #expect(model.pagesLoaded == 1)
        #expect(await repo.cursors() == [nil, "A"])

        await model.retry()
        #expect(model.error == nil)
        #expect(model.pagesLoaded == 2)
        #expect(await repo.cursors() == [nil, "A", "A"])
    }
}

@MainActor final class FavoriteRetryTests: XCTestCase {
    let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
    func testCursorCycleRecoversByRefreshingSameGroup() async throws {
        let repo = RetryFavorites()
        let target = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await target.refresh(group: "2"); await target.more(); await target.more()
        XCTAssertEqual(target.error, .parseMismatch); XCTAssertTrue(target.retryNeedsRefresh)
        XCTAssertFalse(target.items.isEmpty)
        let oldQuery = target.queryID
        await target.retry()
        XCTAssertNil(target.error); XCTAssertEqual(target.groupID, "2")
        XCTAssertNotEqual(target.queryID, oldQuery); XCTAssertEqual(target.pagesLoaded, 1)
        let cursors = await repo.cursors(); XCTAssertEqual(cursors, [nil, "A", "B", nil])
    }
    func testTransportErrorRetainsCursorAndQueryForRetry() async throws {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.refresh(group: "2"); let query = model.queryID
        await repo.failPage(); await model.more()
        XCTAssertNotNil(model.error); XCTAssertFalse(model.retryNeedsRefresh)
        await model.retry()
        XCTAssertNil(model.error); XCTAssertEqual(model.queryID, query); XCTAssertEqual(model.pagesLoaded, 2)
        let cursors = await repo.cursors(); XCTAssertEqual(cursors, [nil, "A", "A"])
    }

    func testTitleSearchAndFolderSurvivePaginationRetry() async {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2", titleQuery: "favorite")
        await repo.failPage()
        await model.more()
        await model.retry()

        let requests = await repo.listRequests()
        XCTAssertEqual(requests.map(\.groupID), ["2", "2", "2"])
        XCTAssertEqual(requests.map(\.titleQuery), ["favorite", "favorite", "favorite"])
        XCTAssertEqual(requests.map { $0.cursor?.opaque.value }, [nil, "A", "A"])
        XCTAssertEqual(Set(requests.map(\.context.queryID)).count, 1)
        XCTAssertEqual(model.pagesLoaded, 2)
    }

    func testNewFavoriteSearchSupersedesALateRefreshForAnotherFolder() async {
        let repo = RetryFavorites(allowedGroups: ["2", "3"])
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await repo.holdUpcomingGroupsRead()
        let old = Task { await model.refresh(group: "2", titleQuery: "old") }
        while !(await repo.groupsReadIsHeld()) { await Task.yield() }

        await model.loadOnAppearance(group: "3", titleQuery: "new")
        let accepted = model.queryID
        await repo.releaseGroupsRead()
        await old.value

        XCTAssertEqual(model.queryID, accepted)
        XCTAssertEqual(model.groupID, "3")
        XCTAssertEqual(model.titleQuery, "new")
        XCTAssertFalse(model.loading)
        let requests = await repo.listRequests()
        XCTAssertEqual(requests.map(\.groupID), ["3"])
        XCTAssertEqual(requests.map(\.titleQuery), ["new"])
    }

    func testReappearanceKeepsAcceptedRowsAndCursor() async {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2")
        await model.more()
        let items = model.items
        let query = model.queryID
        let keys = model.lastPageKeys
        let cursor = model.next?.opaque.value

        await model.loadOnAppearance(group: "2")
        await model.loadOnAppearance(group: "2")

        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(model.items, items)
        XCTAssertEqual(model.pagesLoaded, 2)
        XCTAssertEqual(model.queryID, query)
        XCTAssertEqual(model.lastPageKeys, keys)
        XCTAssertEqual(model.next?.opaque.value, cursor)
        let reads = await repo.cursors()
        XCTAssertEqual(reads, [nil, "A"])
    }

    func testEmptyGroupStaysLoadedWhileChildReturnAndManualReadsStillRefresh() async {
        let repo = RetryFavorites(containsFavorites: false, allowedGroups: ["2", "3"])
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2")
        let initial = model.queryID
        await model.loadOnAppearance(group: "2")
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.pagesLoaded, 1)
        XCTAssertEqual(model.queryID, initial)

        await model.loadOnAppearance(group: "2", refreshAfterChild: true)
        let returnedFromChild = model.queryID
        XCTAssertNotEqual(returnedFromChild, initial)
        await model.refresh(group: "2")
        XCTAssertNotEqual(model.queryID, returnedFromChild)
        await model.refresh(group: "3")
        XCTAssertEqual(model.groupID, "3")
        let reads = await repo.cursors()
        XCTAssertEqual(reads, [nil, nil, nil, nil])
    }

    func testAppearanceReplacesCancelledFirstReadAndRejectsItsLateCompletion() async {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await repo.holdUpcomingGroupsRead()
        let previous = Task { await model.loadOnAppearance(group: "2") }
        while !(await repo.groupsReadIsHeld()) { await Task.yield() }
        previous.cancel()
        let cancelled = model.queryID

        await model.loadOnAppearance(group: "2")
        let accepted = model.queryID
        await repo.releaseGroupsRead()
        await previous.value

        XCTAssertNotEqual(accepted, cancelled)
        XCTAssertEqual(model.queryID, accepted)
        XCTAssertEqual(model.pagesLoaded, 1)
        XCTAssertFalse(model.loading)
        XCTAssertNil(model.error)
        let reads = await repo.cursors()
        XCTAssertEqual(reads, [nil])
    }

    func testAppearanceKeepsAnActiveExplicitRefreshInControl() async {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await repo.holdUpcomingGroupsRead()
        let refresh = Task { await model.refresh(group: "2") }
        while !(await repo.groupsReadIsHeld()) { await Task.yield() }
        let inFlight = model.queryID

        await model.loadOnAppearance(group: "2")
        XCTAssertEqual(model.queryID, inFlight)
        XCTAssertTrue(model.loading)
        await repo.releaseGroupsRead()
        await refresh.value

        XCTAssertEqual(model.pagesLoaded, 1)
        let reads = await repo.cursors()
        XCTAssertEqual(reads, [nil])
    }
}


@MainActor
struct FavoriteRetryTestsAcceptedPages {
    private let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)

    @Test func unchangedFirstPageBoundaryRefreshesMetadataAndKeepsAcceptedTail() async {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2")
        await model.more()
        let acceptedQuery = model.queryID
        let acceptedTail = model.items.last
        let acceptedLastPage = model.lastPageKeys
        await repo.replacePages([
            nil: .init([42], next: "A", title: "Updated synthetic favorite"),
            "B": .init([44], next: nil),
        ])

        await model.loadOnAppearance(group: "2", refreshAfterChild: true)

        #expect(await repo.cursors() == [nil, "A", nil])
        #expect(model.items.first?.title == "Updated synthetic favorite")
        #expect(model.items.last == acceptedTail)
        #expect(model.pagesLoaded == 2)
        #expect(model.lastPageKeys == acceptedLastPage)
        #expect(model.next?.opaque.value == "B")

        await model.loadMoreIfCurrent(queryID: acceptedQuery, afterPage: 2)
        #expect(await repo.cursors() == [nil, "A", nil])
        await model.loadMoreIfCurrent(queryID: model.queryID, afterPage: 2)
        #expect(await repo.cursors() == [nil, "A", nil, "B"])
        #expect(model.pagesLoaded == 3)
        #expect(model.next == nil)
    }

    @Test func changedBoundaryReloadsToAcceptedDepthWithoutPublishingPartialRows() async throws {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2")
        await model.more()
        let acceptedItems = model.items
        await repo.replacePages([nil: .init([42], next: "C"), "C": .init([45], next: "D")])
        await repo.holdListRead(cursor: "C")
        let refresh = Task {
            await model.loadOnAppearance(group: "2", refreshAfterChild: true)
            await repo.finishChildRefresh()
        }
        try #require(await repo.waitForHeldListRead())

        #expect(model.items == acceptedItems)
        #expect(model.pagesLoaded == 2)
        #expect(model.next?.opaque.value == "B")
        await model.loadMoreIfCurrent(queryID: model.queryID, afterPage: 2)
        #expect(await repo.cursors() == [nil, "A", nil, "C"])

        await repo.releaseListRead()
        await refresh.value
        #expect(model.items.map(\.reference.key.galleryID.value) == [42, 45])
        #expect(model.pagesLoaded == 2)
        #expect(model.next?.opaque.value == "D")
        #expect(model.error == nil)
    }

    @Test func failedReloadRetainsAcceptedRowsAndRetriesThroughTheChangedBoundary() async {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2")
        await model.more()
        let acceptedItems = model.items
        await repo.replacePages([nil: .init([42], next: "C"), "C": .init([45], next: nil)])
        await repo.failPage()

        await model.loadOnAppearance(group: "2", refreshAfterChild: true)
        #expect(model.items == acceptedItems)
        #expect(model.pagesLoaded == 2)
        #expect(model.next?.opaque.value == "B")
        #expect(model.error == .transport(code: -1009))
        #expect(model.retryNeedsRefresh)

        await model.more()
        #expect(await repo.cursors() == [nil, "A", nil, "C"])
        await model.retry()
        #expect(await repo.cursors() == [nil, "A", nil, "C", nil, "C"])
        #expect(model.items.map(\.reference.key.galleryID.value) == [42, 45])
        #expect(model.next == nil)
        #expect(model.error == nil)
    }

    @Test func unknownDeepPageWriteRevalidatesOnlyItsAccountAfterLeavingDetail() async throws {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        let otherScope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let other = RemoteFavoritesViewModel(repository: repo, scope: otherScope)
        await model.loadOnAppearance(group: "2")
        await model.more()
        await other.loadOnAppearance(group: "2")
        await other.more()
        let deepFavorite = try #require(model.items.last)
        let request = try GalleryRequest(reference: deepFavorite.reference, scope: scope)
        let editor = RemoteFavoriteEditorModel(repository: repo, sessions: DepartedSession(), request: request)
        await repo.failUpdate(.unconfirmed)

        _ = await editor.quickAdd()
        #expect(!editor.unconfirmed)

        await repo.replacePages(["A": .init([45], next: "B")])
        await other.loadOnAppearance(group: "2", refreshAfterChild: true)
        await model.loadOnAppearance(group: "2", refreshAfterChild: true)

        let requests = await repo.listRequests()
        #expect(requests.filter { $0.context.scope == otherScope }.map { $0.cursor?.opaque.value } == [nil, "A", nil])
        #expect(requests.filter { $0.context.scope == scope }.map { $0.cursor?.opaque.value } == [nil, "A", nil, "A"])
        #expect(other.items.last == deepFavorite)
        #expect(model.items.map(\.reference.key.galleryID.value) == [42, 45])
        #expect(model.pagesLoaded == 2)
        #expect(model.next?.opaque.value == "B")
    }

    private struct DepartedSession: SessionProvider {
        func current() throws -> SessionState { throw AppError.staleSession }
    }

    @Test func newTerminalFirstPageReplacesTheOldTail() async {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2")
        await model.more()
        await repo.replacePages([nil: .init([42], next: nil)])

        await model.loadOnAppearance(group: "2", refreshAfterChild: true)

        #expect(await repo.cursors() == [nil, "A", nil])
        #expect(model.items.map(\.reference.key.galleryID.value) == [42])
        #expect(model.pagesLoaded == 1)
        #expect(model.next == nil)
    }

    @Test func cancelledChildReturnLeavesTheAcceptedSnapshot() async throws {
        let repo = RetryFavorites()
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2")
        await model.more()
        let accepted = model.items
        await repo.replacePages([nil: .init([42], next: "C"), "C": .init([45], next: "D")])
        await repo.holdListRead(cursor: "C")
        let refresh = Task {
            await model.loadOnAppearance(group: "2", refreshAfterChild: true)
            await repo.finishChildRefresh()
        }
        try #require(await repo.waitForHeldListRead())

        refresh.cancel()
        await repo.releaseListRead()
        await refresh.value

        #expect(model.items == accepted)
        #expect(model.pagesLoaded == 2)
        #expect(model.next?.opaque.value == "B")
        #expect(model.next?.context.queryID == model.queryID)
        #expect(!model.loading)
        #expect(model.error == nil)
    }

    @Test func changedSelectionSupersedesAnInFlightChildReturn() async throws {
        let repo = RetryFavorites(allowedGroups: ["2", "3"])
        let model = RemoteFavoritesViewModel(repository: repo, scope: scope)
        await model.loadOnAppearance(group: "2")
        await model.more()
        await repo.replacePages([nil: .init([42], next: "C"), "C": .init([45], next: "D")])
        await repo.holdListRead(cursor: "C")
        let refresh = Task {
            await model.loadOnAppearance(group: "2", refreshAfterChild: true)
            await repo.finishChildRefresh()
        }
        try #require(await repo.waitForHeldListRead())

        await repo.replacePages([nil: .init([50], next: nil)])
        await model.loadOnAppearance(group: "3")
        let selectedQuery = model.queryID
        await repo.releaseListRead()
        await refresh.value

        #expect(model.groupID == "3")
        #expect(model.queryID == selectedQuery)
        #expect(model.items.map(\.reference.key.galleryID.value) == [50])
        #expect(model.pagesLoaded == 1)
        #expect(!model.loading)
        #expect(model.error == nil)
    }
}
