import ErosCore
import ErosNetworking
import ErosOfflineDemo
import Foundation
import Synchronization
import Testing
@testable import ErosServices

@Suite struct PageCacheTests {
    @Test func slidingExpiryClearIsolationAndLateReplies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = CacheTestClock()
        let cache = PageCache(root: root, lifetime: 30, now: clock.now)
        let first = try sample()
        let other = try sample()
        let a = first.key
        let b = other.key
        let old = await cache.begin(a)
        let latest = await cache.begin(a)
        await cache.save("new", ticket: latest)
        await cache.save("old", ticket: old)
        let separate = await cache.begin(b)
        await cache.save("other", ticket: separate)
        clock.advance(25)
        #expect(await cache.load(String.self, a) == "new")
        clock.advance(10)
        let reopened = PageCache(root: root, lifetime: 30, now: clock.now)
        #expect(await reopened.load(String.self, a) == "new")
        #expect(await reopened.load(String.self, b) == nil)
        let stillOther = await reopened.begin(b)
        await reopened.save("other again", ticket: stillOther)
        let late = await reopened.begin(a)
        try await reopened.clear(account: first.request.scope.storage.accountID)
        await reopened.save("never reappears", ticket: late)
        #expect(await reopened.load(String.self, a) == nil)
        #expect(try await reopened.bytes(account: first.request.scope.storage.accountID) == 0)
        #expect(await reopened.load(String.self, b) == "other again")
        let mutation = await reopened.beginMutation(other.request)
        #expect(await reopened.load(String.self, b) == nil)
        let duringWrite = await reopened.begin(b)
        await reopened.endMutation(mutation)
        await reopened.save("before write receipt", ticket: duringWrite)
        #expect(await reopened.load(String.self, b) == nil)
        let beforeLogout = await reopened.begin(a)
        await reopened.revokeInFlight(account: first.request.scope.storage.accountID)
        await reopened.save("prior session", ticket: beforeLogout)
        #expect(await reopened.load(String.self, a) == nil)
    }

    @Test func repeatDetailAndThumbnailsHitDiskWhilePullRefreshAndOtherScopesUseTheWire() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try sample()
        let sessions = MutableSessionProvider(original.state)
        let wire = FixtureTransport()
        let policy = FixtureTransport.policy
        let client = HTTPClient(transport: wire, policy: policy)
        func repository() -> LiveGalleryRepository {
            LiveGalleryRepository(client: client, sessions: sessions, policy: policy, pageCache: PageCache(root: root))
        }
        let first = repository()
        let new = try await first.readDetail(request: original.request, policy: .preferCache)
        #expect(!new.fromCache && !new.detail.tags.isEmpty)
        let subsequent = repository()
        let cached = try await subsequent.readDetail(request: original.request, policy: .preferCache)
        #expect(cached.fromCache && cached.capturedAt == new.capturedAt && cached.detail.tags == new.detail.tags)
        #expect(cached.detail.ratingPreparation == nil)
        #expect(await wire.requestCount == 1)
        let refresh = try await subsequent.readDetail(request: original.request, policy: .refresh)
        #expect(!refresh.fromCache)
        #expect(await wire.requestCount == 2)
        let context = RequestContext(scope: original.request.scope, queryID: UUID())
        let nextContext = RequestContext(scope: original.request.scope, queryID: UUID())
        let previews = try await subsequent.readThumbnails(request: ReaderPagesRequest(reference: original.request.reference, context: context), policy: .preferCache)
        let repeated = try await subsequent.readThumbnails(request: ReaderPagesRequest(reference: original.request.reference, context: nextContext), policy: .preferCache)
        #expect(previews.items == repeated.items && repeated.context == nextContext)
        #expect(await wire.requestCount == 3)
        let other = try sample(account: original.request.scope.storage.accountID, site: .ex)
        await sessions.update(other.state)
        #expect(try await !subsequent.readDetail(request: other.request, policy: .preferCache).fromCache)
        #expect(await wire.requestCount == 4)
        await #expect(throws: AppError.staleSession) {
            _ = try await subsequent.readDetail(request: original.request, policy: .preferCache)
        }
    }

    @Test func restoredAuthorityReadsTheSameDiskEntryWithANewRuntimeScope() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountID(UUID())
        let authority = PageCacheAccess.persistent(UUID())
        let first = try sample(account: account, authority: authority)
        let reopened = try sample(account: account, generation: 3, authority: authority)
        let rotated = try sample(account: account, generation: 4, authority: .persistent(UUID()))
        let wire = FixtureTransport()
        let policy = FixtureTransport.policy
        let client = HTTPClient(transport: wire, policy: policy)
        func repository(_ state: SessionState) -> LiveGalleryRepository {
            LiveGalleryRepository(client: client, sessions: MutableSessionProvider(state), policy: policy,
                                  pageCache: PageCache(root: root))
        }
        func thumbnails(_ value: GalleryRequest) throws -> ReaderPagesRequest {
            try ReaderPagesRequest(reference: value.reference, context: RequestContext(scope: value.scope, queryID: UUID()))
        }
        let repositoryBeforeRestart = repository(first.state)
        let before = try await repositoryBeforeRestart.readDetail(request: first.request, policy: .preferCache)
        _ = try await repositoryBeforeRestart.readThumbnails(request: thumbnails(first.request), policy: .preferCache)
        #expect(await wire.requestCount == 2)

        let repositoryAfterRestart = repository(reopened.state)
        let after = try await repositoryAfterRestart.readDetail(request: reopened.request, policy: .preferCache)
        let newThumbnails = try thumbnails(reopened.request)
        let batch = try await repositoryAfterRestart.readThumbnails(request: newThumbnails, policy: .preferCache)
        #expect(after.fromCache && after.capturedAt == before.capturedAt)
        #expect(batch.context == newThumbnails.context)
        #expect(await wire.requestCount == 2)
        await #expect(throws: AppError.staleSession) {
            _ = try await repositoryAfterRestart.readDetail(request: first.request, policy: .preferCache)
        }

        let unavailable = SessionState(scope: reopened.state.scope, authentication: .authenticated,
                                       pageCacheAuthority: .unavailable)
        #expect(try await !repository(unavailable).readDetail(request: reopened.request, policy: .preferCache).fromCache)
        #expect(try await !repository(rotated.state).readDetail(request: rotated.request, policy: .preferCache).fromCache)
        #expect(await wire.requestCount == 4)
    }

    @Test func revalidatedGalleriesAccumulateSnapshotsAndReopenFromDiskOffline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = UUID()
        let initial = try sample(authority: .persistent(authority))
        let scope = initial.request.scope
        let another = try GalleryRequest(reference: GalleryReference(
            key: GalleryKey(site: .eh, galleryID: GalleryID(43)), token: SensitiveText("secondtoken")), scope: scope)
        let cache = PageCache(root: root)
        let wire = RevalidatingGalleryTransport()
        let policy = FixtureTransport.policy
        let client = HTTPClient(transport: wire, policy: policy)
        let repository = LiveGalleryRepository(client: client, sessions: MutableSessionProvider(initial.state),
                                               policy: policy, pageCache: cache)
        let online = try await repository.readDetail(request: initial.request, policy: .preferCache)
        let initialThumbnails = try ReaderPagesRequest(reference: initial.request.reference,
            context: RequestContext(scope: scope, queryID: UUID()))
        let previews = try await repository.readThumbnails(request: initialThumbnails, policy: .preferCache)
        let firstBytes = try await cache.bytes(account: scope.storage.accountID)
        #expect(firstBytes > 0)
        _ = try await repository.readDetail(request: another, policy: .preferCache)
        #expect(try await cache.bytes(account: scope.storage.accountID) > firstBytes)
        let revalidated = try await repository.readDetail(request: initial.request, policy: .preferCache)
        #expect(!revalidated.fromCache)
        #expect(await wire.successfulCount == 4)

        let offline = AppError.transport(code: URLError.notConnectedToInternet.rawValue)
        await wire.failWith(offline)
        let restarted = SessionScope(storage: scope.storage, generation: scope.generation + 1)
        let restored = SessionState(scope: restarted, authentication: .needsVerification, pageCacheAuthority: .offline(authority))
        let cold = LiveGalleryRepository(client: client, sessions: MutableSessionProvider(restored),
                                         policy: policy, pageCache: PageCache(root: root))
        let request = try GalleryRequest(reference: initial.request.reference, scope: restarted)
        let value = try await cold.readDetail(request: request, policy: .preferCache)
        #expect(value.fromCache && value.capturedAt == revalidated.capturedAt)
        #expect(value.detail.summary.reference == online.detail.summary.reference)
        let context = RequestContext(scope: restarted, queryID: UUID())
        let thumbnails = try ReaderPagesRequest(reference: request.reference, context: context)
        let cached = try await cold.readThumbnails(request: thumbnails, policy: .preferCache)
        #expect(cached.context == context && cached.items == previews.items)
        await #expect(throws: offline) {
            _ = try await cold.readDetail(request: request, policy: .refresh)
        }
        await #expect(throws: offline) {
            _ = try await cold.readDetail(request: request, policy: .uncached)
        }
        let unavailable = SessionState(scope: restarted, authentication: .needsVerification, pageCacheAuthority: .unavailable)
        let denied = LiveGalleryRepository(client: client, sessions: MutableSessionProvider(unavailable),
                                           policy: policy, pageCache: PageCache(root: root))
        await #expect(throws: offline) {
            _ = try await denied.readDetail(request: request, policy: .preferCache)
        }
    }

    @Test func coldEXRouteCanReadPreferredEHSnapshotWithoutUsingThatSiteOnTheWire() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = UUID()
        let first = try sample(authority: .persistent(authority))
        let account = first.request.scope.storage.accountID
        let wire = RevalidatingGalleryTransport()
        let policy = FixtureTransport.policy
        let client = HTTPClient(transport: wire, policy: policy)
        let online = LiveGalleryRepository(client: client, sessions: MutableSessionProvider(first.state),
                                           policy: policy, pageCache: PageCache(root: root))
        _ = try await online.readDetail(request: first.request, policy: .preferCache)
        let offline = AppError.transport(code: URLError.notConnectedToInternet.rawValue)
        await wire.failWith(offline)

        let ex = try sample(account: account, site: .ex, generation: 4)
        let eh = try sample(account: account, generation: 5)
        let mainState = SessionState(scope: ex.request.scope, authentication: .needsVerification, pageCacheAuthority: .offline(authority))
        let preferredState = SessionState(scope: eh.request.scope, authentication: .needsVerification,
                                          permitsNetwork: false, pageCacheAuthority: .offline(authority))
        let cache = PageCache(root: root)
        let mainSession = MutableSessionProvider(mainState)
        let original = LiveGalleryRepository(client: client, sessions: mainSession, policy: policy, pageCache: cache)
        let preferred = LiveGalleryRepository(client: client, sessions: MutableSessionProvider(preferredState),
                                              policy: policy, pageCache: cache)
        let router = GalleryDetailRouter(sessions: mainSession) { _ in
            GalleryDetailReadSource(request: eh.request, repository: preferred)
        }
        let source = GalleryDetailReadSource(request: ex.request, repository: original)
        let shown = try await router.load(source)
        #expect(shown.read.fromCache)
        #expect(shown.detail.summary.reference == ex.request.reference && shown.source.request.reference == eh.request.reference)
        #expect(await wire.requestHosts.allSatisfy { $0 == "ex.demo.invalid" })
        await #expect(throws: offline) { _ = try await router.load(source, policy: .refresh) }
    }

    @Test func forbiddenOrNoStoreReplacesOfflineEligibility() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try sample()
        let cache = PageCache(root: root)
        let wire = RevalidatingGalleryTransport()
        let policy = FixtureTransport.policy
        let repository = LiveGalleryRepository(client: HTTPClient(transport: wire, policy: policy),
            sessions: MutableSessionProvider(original.state), policy: policy, pageCache: cache)
        let offline = AppError.transport(code: URLError.notConnectedToInternet.rawValue)
        for blocked in [AppError.accessDenied, nil] {
            await wire.failWith(nil)
            await wire.useCacheControl("no-cache")
            _ = try await repository.readDetail(request: original.request, policy: .refresh)
            #expect(try await cache.bytes(account: original.request.scope.storage.accountID) > 0)
            if let blocked {
                await wire.failWith(blocked)
                await #expect(throws: blocked) {
                    _ = try await repository.readDetail(request: original.request, policy: .preferCache)
                }
            } else {
                await wire.useCacheControl("no-cache, no-store")
                _ = try await repository.readDetail(request: original.request, policy: .refresh)
            }
            #expect(try await cache.bytes(account: original.request.scope.storage.accountID) == 0)
            await wire.failWith(offline)
            await #expect(throws: offline) {
                _ = try await repository.readDetail(request: original.request, policy: .preferCache)
            }
        }
    }

    @Test func offlineSnapshotsKeepTheirOriginalExpiryAndClearLikeOtherPages() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try sample()
        let clock = CacheTestClock()
        let cache = PageCache(root: root, lifetime: 30, now: clock.now)
        let ticket = await cache.begin(sample.key)
        await cache.save("offline snapshot", ticket: ticket, retention: .offlineSnapshot)
        clock.advance(25)
        let cold = PageCache(root: root, lifetime: 30, now: clock.now)
        #expect(await cold.load(String.self, sample.key) == nil)
        #expect(await cold.load(String.self, sample.key, offline: true) == "offline snapshot")
        clock.advance(6)
        #expect(await cold.load(String.self, sample.key, offline: true) == nil)
        #expect(try await cold.bytes(account: sample.request.scope.storage.accountID) == 0)
    }

    @Test(arguments: ["p=0", nil, ""] as [String?])
    func parsedThumbnailCursorsSurviveDiskCacheAndContinueBothWays(firstPageQuery: String?) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountID(UUID())
        let authority = PageCacheAccess.persistent(UUID())
        let first = try sample(account: account, authority: authority)
        let reopened = try sample(account: account, generation: 3, authority: authority)
        let wire = PaginatedThumbnailTransport(firstPageQuery: firstPageQuery)
        let policy = FixtureTransport.policy
        let client = HTTPClient(transport: wire, policy: policy)
        func repository(_ state: SessionState) -> LiveGalleryRepository {
            LiveGalleryRepository(client: client, sessions: MutableSessionProvider(state), policy: policy,
                                  pageCache: PageCache(root: root))
        }

        let initialContext = RequestContext(scope: first.request.scope, queryID: UUID())
        let initialRepository = repository(first.state)
        let initial = try await initialRepository.readThumbnails(
            request: ReaderPagesRequest(reference: first.request.reference, context: initialContext), policy: .preferCache)
        let initialNext = try #require(initial.next)
        let middle = try await initialRepository.readThumbnails(
            request: ReaderPagesRequest(reference: first.request.reference, context: initialContext,
                                        cursor: initialNext), policy: .preferCache)
        #expect(middle.items.map(\.page.index.displayNumber) == [2])
        let initialPrevious = try #require(middle.previous)
        let initialPreviousURL = try policy.parsing.navigationURL(cursor: initialPrevious, context: initialContext)
        #expect(initialPreviousURL.query == firstPageQuery)
        #expect(await wire.queries == [nil, "p=1"])

        let restoredContext = RequestContext(scope: reopened.request.scope, queryID: UUID())
        let restoredRepository = repository(reopened.state)
        func read(_ cursor: PageCursor? = nil) async throws -> PagedResult<GalleryThumbnail> {
            try await restoredRepository.readThumbnails(
                request: ReaderPagesRequest(reference: reopened.request.reference, context: restoredContext,
                                            cursor: cursor), policy: .preferCache)
        }
        let restoredFirst = try await read()
        let restoredNext = try #require(restoredFirst.next)
        #expect(restoredFirst.items == initial.items)
        #expect(restoredFirst.previous == nil)
        #expect(restoredNext.context == restoredContext)
        #expect(await wire.queries == [nil, "p=1"])

        let restoredMiddle = try await read(restoredNext)
        #expect(restoredMiddle.items == middle.items)
        #expect(await wire.queries == [nil, "p=1"])
        let previous = try #require(restoredMiddle.previous)
        let next = try #require(restoredMiddle.next)
        #expect(previous.context == restoredContext)
        #expect(next.context == restoredContext)
        let restoredPreviousURL = try policy.parsing.navigationURL(cursor: previous, context: restoredContext)
        #expect(restoredPreviousURL.query == firstPageQuery)
        #expect(try await read(previous).items.map(\.page.index.displayNumber) == [1])
        let last = try await read(next)
        #expect(last.items.map(\.page.index.displayNumber) == [3])
        #expect(last.next == nil)
        var expectedQueries: [String?] = [nil, "p=1"]
        if let firstPageQuery { expectedQueries.append(firstPageQuery) }
        expectedQueries.append("p=2")
        #expect(await wire.queries == expectedQueries)
    }

    @Test func readerCacheHitKeepsResolvedTimeAndHydratesLiveChangeSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = PageCacheAccess.persistent(UUID())
        let account = AccountID(UUID())
        let fixture = try sample(account: account, authority: authority)
        let restarted = try sample(account: account, generation: 3, authority: authority)
        let reference = fixture.request.reference
        let scope = fixture.request.scope
        let sessions = MutableSessionProvider(fixture.state)
        let wire = FixtureTransport()
        let policy = FixtureTransport.policy
        let client = HTTPClient(transport: wire, policy: policy)
        func resolver() -> LiveImagePageResolver {
            LiveImagePageResolver(client: client, sessions: sessions, policy: policy, pageCache: PageCache(root: root))
        }
        let page = try ReaderPage(reference: reference, index: PageIndex(0),
                                  pageURL: #require(URL(string: "https://eh.demo.invalid/s/demoimage/42-1")))
        let request = try ImageResolutionRequest(page: page, scope: scope, reason: .initial)
        let live = try await resolver().resolve(request: request)
        await sessions.update(restarted.state)
        let restoredScope = restarted.request.scope
        let coldResolver = resolver()
        let cached = try await coldResolver.resolve(request: ImageResolutionRequest(page: page, scope: restoredScope, reason: .initial))
        #expect(live.resolvedAt == cached.resolvedAt && cached.headers.isEmpty && cached.url == live.url)
        #expect(cached.scope == restoredScope)
        #expect(await wire.requestCount == 1)
        _ = try await coldResolver.resolve(request: ImageResolutionRequest(page: page, scope: restoredScope, reason: .changeSource))
        #expect(await wire.requestCount == 3)
    }

    @Test(arguments: [("", true), ("Accept-Encoding", true), ("Accept-Encoding, Cookie", false), ("*", false)])
    func cacheHonorsResponseVariants(vary: String, permitted: Bool) throws {
        let url = try #require(URL(string: "https://eh.demo.invalid/g/42/demotoken"))
        let scope = try sample().request.scope
        let response = try HTTPResponse(requestID: UUID(), scope: scope, status: 200, headers: ["Vary": vary],
                                    body: Data(), finalURL: url)
        #expect(PageCache.permits(response) == permitted)
    }

    private func sample(account: AccountID = AccountID(UUID()), site: Site = .eh, generation: UInt64 = 1,
                        authority: PageCacheAccess = .session) throws
        -> (request: GalleryRequest, state: SessionState, key: PageCache.Key) {
        let scope = SessionScope(storage: StorageScope(accountID: account, site: site), generation: generation)
        let reference = try GalleryReference(key: GalleryKey(site: site, galleryID: GalleryID(42)), token: SensitiveText("demotoken"))
        let state = SessionState(scope: scope, authentication: .authenticated, pageCacheAuthority: authority)
        let request = try GalleryRequest(reference: reference, scope: scope)
        let url = try EndpointBuilder(policy: FixtureTransport.policy).detail(request).url
        return (request, state, try #require(PageCache.Key(state: state, reference: reference, kind: "detail", requestURL: url)))
    }
}

private actor RevalidatingGalleryTransport: HTTPTransport {
    private(set) var successfulCount = 0
    private(set) var requestHosts: [String] = []
    private var failure: AppError?
    private var control = "no-cache"

    func failWith(_ value: AppError?) {
        failure = value
        requestHosts.removeAll()
    }
    func useCacheControl(_ value: String) { control = value }

    func send(request: HTTPRequest) throws -> HTTPResponse {
        if let host = request.url.host { requestHosts.append(host) }
        if let failure { throw failure }
        let gid = try #require(request.url.path.split(separator: "/").dropFirst().first)
        let html = """
        <html><body><h1 id='gn'>Controlled gallery \(gid)</h1>
        <div id='gdd'><table><tr><td>Length:</td><td>1 page</td></tr></table></div>
        <div id='gdt'><div class='gdtl'><a href='/s/demoimage/\(gid)-1'>
        <img alt='1' src='https://media.demo.invalid/fixture.png'>
        </a></div></div>
        </body></html>
        """
        successfulCount += 1
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: 200,
            headers: ["Content-Type": "text/html", "Cache-Control": control, "Vary": "Content-Type, Accept-Encoding"],
            body: Data(html.utf8), finalURL: request.url)
    }
}

private actor PaginatedThumbnailTransport: HTTPTransport {
    private let firstPageQuery: String?
    private(set) var queries: [String?] = []

    init(firstPageQuery: String?) { self.firstPageQuery = firstPageQuery }

    func send(request: HTTPRequest) throws -> HTTPResponse {
        let query = request.url.query
        let page: Int
        switch query {
        case nil, "", "p=0": page = 0
        case "p=1": page = 1
        case "p=2": page = 2
        default: throw AppError.notFound
        }
        queries.append(query)
        let number = page + 1
        let cells = (0...2).map { index in
            let label = index + 1
            if index == page { return "<td class='ptds'>\(label)</td>" }
            let href = if index == 0 {
                firstPageQuery.map { "?" + $0 } ?? "/g/42/demotoken/"
            } else {
                "?p=\(index)"
            }
            return "<td><a href='\(href)'>\(label)</a></td>"
        }.joined()
        let html = """
        <html><body><h1 id='gn'>Synthetic paginated gallery</h1>
        <div id='gdd'><table><tbody><tr><td>Length:</td><td>3 pages</td></tr></tbody></table></div>
        <div id='gdt'><div class='gdtl'><a href='/s/demoimage/42-\(number)'>
        <img alt='\(number)' src='https://media.demo.invalid/page\(number).png'>
        </a></div></div>
        <table class='ptt'><tbody><tr>\(cells)</tr></tbody></table>
        </body></html>
        """
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: 200,
                                headers: ["Content-Type": "text/html"], body: Data(html.utf8), finalURL: request.url)
    }
}

private final class CacheTestClock: Sendable {
    private let date = Mutex(Date(timeIntervalSince1970: 1000))
    func now() -> Date { date.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { date.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

extension PageCacheTests {
    @Test func libraryReopenAbsoluteExpiryAndReadWriteRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = CacheTestClock()
        let authority = PageCacheAccess.persistent(UUID())
        let first = try sample(authority: authority)
        let account = first.state.scope.storage.accountID
        let key = try #require(PageCache.Key(library: first.state, identity: "feed"))
        let row = try GallerySummary(reference: first.request.reference, title: "Sample")
        let cache = PageCache(root: root, now: clock.now)
        let saved = LibrarySnapshot(key: key, items: [row], expires: clock.now().addingTimeInterval(20))
        let older = await cache.begin(key)
        let ticket = await cache.begin(key)
        await cache.save(saved, ticket: ticket)
        await cache.discard(key, ticket: older)
        clock.advance(17)
        let reopened = PageCache(root: root, now: clock.now)
        let state = try sample(account: account, generation: 44, authority: authority).state
        #expect(PageCache.Key(library: state, identity: "feed") == key)
        let read = await reopened.begin(key)
        let snapshot = await reopened.librarySnapshot(read, state: state, japanese: false, completeTags: false)
        #expect(snapshot?.items == [row])
        #expect(await reopened.librarySnapshot(read, state: state, japanese: true, completeTags: false) == nil)
        clock.advance(4)
        #expect(await reopened.librarySnapshot(read, state: state, japanese: false, completeTags: false) == nil)
        try await reopened.clear(account: account)
        #expect(!read.valid)
        await reopened.save(saved, ticket: read)
        #expect(try await reopened.bytes(account: account) == 0)
        let late = await reopened.begin(key)
        let mutation = await reopened.beginMutation(first.request)
        #expect(!late.valid)
        await reopened.endMutation(mutation)
        await reopened.save(saved, ticket: late)
        #expect(try await reopened.bytes(account: account) == 0)
    }

    @Test func libraryKeysRequireOnlinePersistentAuthorityAndMatchingSite() throws {
        let auth = PageCacheAccess.persistent(UUID())
        let state = try sample(authority: auth).state
        let key = try #require(PageCache.Key(library: state, identity: "feed"))
        let ex = try sample(account: state.scope.storage.accountID, site: .ex, authority: auth).state
        #expect(PageCache.Key(library: ex, identity: "feed") != key)
        #expect(PageCache.Key(library: state, identity: "other") != key)
        #expect(PageCache.Key(library: try sample(authority: auth).state, identity: "feed") != key)
        for authority in [PageCacheAccess.offline(UUID()), .unavailable, .session] {
            let other = SessionState(scope: state.scope, authentication: .authenticated, pageCacheAuthority: authority)
            #expect(PageCache.Key(library: other, identity: "feed") == nil)
        }
    }
}

extension PageCacheTests {
    @Test func libraryReadWithUnrelatedFilesAndCorruptEntry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = try sample(authority: .persistent(UUID()))
        let key = try #require(PageCache.Key(library: state.state, identity: "browse"))
        let row = try GallerySummary(reference: state.request.reference, title: "Sample")
        let cache = PageCache(root: root)
        let write = await cache.begin(key)
        await cache.save(LibrarySnapshot(key: key, items: [row], expires: Date().addingTimeInterval(300)), ticket: write)
        let files = FileManager.default
        if ProcessInfo.processInfo.environment["EROS_P9_INDEX"] == "1" {
            let other = root.appendingPathComponent("other/other")
            try files.createDirectory(at: other, withIntermediateDirectories: true)
            for i in 0..<3000 { try Data("{}".utf8).write(to: other.appendingPathComponent("\(i).json")) }
        }
        for _ in 0..<3 {
            let reopened = PageCache(root: root)
            let start = ContinuousClock.now
            let ticket = await reopened.begin(key)
            let entry = await reopened.librarySnapshot(ticket, state: state.state, japanese: false, completeTags: false)
            print("P9Index \(start.duration(to: .now))")
            #expect(entry?.items == [row])
        }
        let url = root.appendingPathComponent("\(key.partition)/\(key.gallery)/\(key.entry).json")
        try Data("{}".utf8).write(to: url)
        let read = await cache.begin(key)
        #expect(await cache.librarySnapshot(read, state: state.state, japanese: false, completeTags: false) == nil)
        let invalid = try GallerySummary(reference: row.reference, title: "Test", coverURL: URL(string: "file:///private/blocked"))
        let snapshot = LibrarySnapshot(key: key, items: [invalid], expires: Date().addingTimeInterval(50))
        #expect(!snapshot.accepts(key, scope: state.state.scope, now: Date(), japanese: false, completeTags: false))
    }
}
