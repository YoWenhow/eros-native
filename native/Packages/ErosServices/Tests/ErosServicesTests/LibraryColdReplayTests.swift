import ErosCore
import ErosNetworking
@testable import ErosServices
import Foundation
import Testing

private actor ReplayTransport: HTTPTransport {
    let count: Int
    let delay: Int
    let start = ContinuousClock.now
    var events: [String] = []
    var priorities: [Bool] = []
    var requested: [[Int64]] = []
    var limitedBatch: Int?
    var metadataPolicy = "private, max-age=600"
    func forbidReuse() { metadataPolicy = "no-store" }
    func limitBatch(_ batch: Int) { limitedBatch = batch }
    var failure: AppError?
    func fail(_ failure: AppError?) { self.failure = failure }
    var hold = false
    var gate: CheckedContinuation<Void, Never>?
    func suspendNext() { hold = true }
    func resume() { gate?.resume(); gate = nil }
    var waiting: Bool { gate != nil }
    init(_ count: Int, delay: Int) { self.count = count; self.delay = delay }
    func send(request: HTTPRequest) async throws -> HTTPResponse {
        priorities.append(LibraryRequestPriority.initialPage)
        let metadata = request.body != nil
        let kind = metadata ? "metadata" : "list"
        events.append("\(kind)@\(start.duration(to: .now))")
        if hold {
            hold = false
            await withCheckedContinuation { gate = $0 }
        }
        if let failure { throw failure }
        try await Task.sleep(for: .milliseconds(metadata ? delay : 30))
        let content: String
        if let body = request.body {
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let pairs = try #require(json["gidlist"] as? [[Any]])
            requested.append(pairs.compactMap { ($0[0] as? NSNumber)?.int64Value })
            if requested.count == limitedBatch {
                return try HTTPResponse(requestID: request.id, scope: request.scope, status: 429,
                    headers: ["Retry-After":"31"], body: Data(), finalURL: request.url)
            }
            let rows = pairs.map { pair in
                ["gid": pair[0], "token": pair[1], "title": "Title", "title_jpn": "日本語", "tags": ["language:japanese"]]
            }
            content = String(decoding: try JSONSerialization.data(withJSONObject: ["gmetadata": rows]), as: UTF8.self)
        } else {
            let rows = (1...count).map { id in
                #"<tr><td class="gl1c glcat"><div>Non-H</div></td><td class="gl3c glname"><a href="/g/\#(id)/synthetic/"><div class="glink">Title</div></a></td></tr>"#
            }
            content = #"<html><body><table class="itg"><tbody>"# + rows.joined() + "</tbody></table></body></html>"
        }
        events.append("\(kind)Done@\(start.duration(to: .now))")
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: 200,
            headers: ["Content-Type": metadata ? "application/json" : "text/html","Cache-Control": metadata ? metadataPolicy : "private, max-age=600"],
            body: Data(content.utf8), finalURL: request.url)
    }
}

@MainActor struct LibraryColdReplayTests {
    @Test func controlledFirstPage() async throws {
        for site in [Site.eh, .ex] {
            for count in [25, 50, 100] {
                let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: site), generation: 1)
                let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated,
                    pageCacheAuthority: .persistent(UUID())))
                let policy = NetworkPolicy(parsing: ParsingPolicy(ehHost: "eh.example.invalid", exHost: "ex.example.invalid",
                    forumHost: "forum.example.invalid"), allowGalleryTitleReads: true)
                let wire = ReplayTransport(count, delay: site == .ex ? 100 : 20)
                let client = HTTPClient(transport: wire, policy: policy)
                let repo = LiveGalleryRepository(client: client, sessions: sessions, policy: policy,
                    publicToplistClient: client, unavailableMetadataClient: client, rankingTagClient: client)
                let sources = LibrarySourcesViewModel(repository: repo, galleryTitleStyle: { .japanese })
                sources.activate(scope: scope, authenticated: true)
                let start = ContinuousClock.now
                try await sources.load(scope: scope)
                let duration = start.duration(to: .now)
                let events = await wire.events
                #expect(sources.current.initialError == nil)
                #expect(sources.current.items.count == count)
                #expect(sources.current.items.allSatisfy { $0.displayTitle(preferred: .japanese) == "日本語" })
                #expect(events.count == 2 * (1 + count / 25))
                #expect(await wire.priorities == Array(repeating: true, count: 1 + count / 25))
                print("P9Replay \(site) \(count) \(duration) \(events)")
            }
        }
    }
}

extension LibraryColdReplayTests {
    @Test func responseLimitsOnlyShortenReuse() throws {
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let url = try #require(URL(string: "https://eh.example.invalid/"))
        let now = Date(timeIntervalSince1970: 1000)
        func observe(_ policy: LibraryFreshness, _ headers: [String: String]) throws {
            let reply = try HTTPResponse(requestID: UUID(), scope: scope, status: 200, headers: headers, body: Data(), finalURL: url)
            policy.observe(reply, expected: url, at: now)
        }
        for forbidden in [["Vary":"Cookie"],["Cache-Control":"no-cache"],["Cache-Control":"no-store"],
                          ["Cache-Control":"max-age=0"],["Expires":"0"],["Pragma":"no-cache"]] {
            let policy = LibraryFreshness()
            try observe(policy, ["Cache-Control":"max-age=30", "Age":"12"])
            try observe(policy, [:])
            #expect(policy.expires == now.addingTimeInterval(18))
            try observe(policy, forbidden)
            try observe(policy, [:])
            #expect(policy.expires == nil)
        }
    }

    @Test func firstPageReusesOnlyExplicitLibraryReads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated,
            pageCacheAuthority: .persistent(UUID())))
        let policy = NetworkPolicy(parsing: ParsingPolicy(ehHost: "eh.example.invalid", exHost: "ex.example.invalid",
            forumHost: "forum.example.invalid"), allowGalleryTitleReads: true)
        let wire = ReplayTransport(1, delay: 1)
        let client = HTTPClient(transport: wire, policy: policy)
        func open() -> LiveGalleryRepository {
            LiveGalleryRepository(client: client, sessions: sessions, policy: policy, publicToplistClient: client,
                unavailableMetadataClient: client, rankingTagClient: client, pageCache: PageCache(root: root))
        }
        for source in [GallerySource.browse, .popular, .watched, .toplist(period: "15")] {
            let request = try GalleryListRequest(query: GalleryQuery(source: source),
                context: RequestContext(scope: scope, queryID: UUID()), prefersJapaneseTitles: true)
            _ = try await open().list(request: request)
            var hits = 0
            let preview: @MainActor @Sendable (LibrarySnapshot, PageCache.Ticket) -> Void = { snapshot, ticket in
                #expect(ticket.valid)
                #expect(snapshot.items.first?.reference.key.site == .ex)
                #expect(snapshot.items.first?.displayTitle(preferred: .japanese) == "日本語")
                hits += 1
            }
            _ = try await open().libraryFirstPage(request, preview: preview)
            #expect(hits == 0)
            let before = await wire.events.count
            await wire.suspendNext()
            let reading = Task { try await open().libraryFirstPage(request, preview: preview) }
            for _ in 0..<1000 {
                if await wire.waiting, hits == 1 { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(hits == 1)
            await wire.resume()
            _ = try await reading.value
            #expect(await wire.events.count == before + 2)
            _ = try await open().libraryFirstPage(request, preview: nil)
            #expect(await wire.events.count == before + 6)
            await open().invalidateLibrary(account: scope.storage.accountID)
            _ = try await open().libraryFirstPage(request, preview: preview)
            #expect(hits == 1)
        }
    }
}

extension LibraryColdReplayTests {
    @Test func syntheticBatchComparison() async throws {
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)
        let policy = NetworkPolicy(parsing: ParsingPolicy(ehHost: "eh.example.invalid", exHost: "ex.example.invalid",
            forumHost: "forum.example.invalid"), allowGalleryTitleReads: true)
        for count in [0, 1, 25, 26, 50, 100] {
            let items = try (0..<count).map { index in
                try GallerySummary(reference: GalleryReference(key: GalleryKey(site: .ex, galleryID: GalleryID(Int64(index + 1))),
                    token: SensitiveText("test")), title: "Title")
            }
            let page = try PagedResult(items: items, context: RequestContext(scope: scope, queryID: UUID()))
            let session = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
            for (titles, tags) in [(false, false), (true, false), (false, true), (true, true)] {
                let wire = ReplayTransport(count, delay: 15)
                let client = HTTPClient(transport: wire, policy: policy)
                let start = ContinuousClock.now
                let result = try await GalleryPageMetadata.resolve(page, activeScope: scope, metadataScope: scope,
                    client: client, sessions: SessionGuard(provider: session), includeTitles: titles, includeTags: tags)
                let elapsed = start.duration(to: .now)
                #expect(result.items.map(\.reference) == items.map(\.reference))
                #expect(result.items.allSatisfy { ($0.sourceTitles != nil) == titles && ($0.completeRuleTags != nil) == tags })
                let events = await wire.events
                #expect(events.count == (titles || tags ? (count + 24) / 25 * 2 : 0))
                if count == 100 && titles && tags {
                    let second = ContinuousClock.now
                    for offset in [0, 50] {
                        let refs = items.map(\.reference)
                        async let a = GalleryTitleAPI.loadPageMetadata(Array(refs[offset..<(offset+25)]), scope: scope,
                            client: client, includeTitles: true, includeTags: true)
                        async let b = GalleryTitleAPI.loadPageMetadata(Array(refs[(offset+25)..<(offset+50)]), scope: scope,
                            client: client, includeTitles: true, includeTags: true)
                        _ = try await (a, b)
                    }
                    print("P9SyntheticBatch serial \(elapsed) paired \(second.duration(to: .now))")
                }
            }
        }
    }
}

extension LibraryColdReplayTests {
    @Test func coldPreviewDoesNotOwnPaginationOrSuppressNetwork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated,
            pageCacheAuthority: .persistent(UUID())))
        let policy = NetworkPolicy(parsing: ParsingPolicy(ehHost: "eh.example.invalid", exHost: "ex.example.invalid",
            forumHost: "forum.example.invalid"), allowGalleryTitleReads: true)
        let wire = ReplayTransport(3, delay: 10)
        let client = HTTPClient(transport: wire, policy: policy)
        func launch() -> LibrarySourcesViewModel {
            let repo = LiveGalleryRepository(client: client, sessions: sessions, policy: policy,
                unavailableMetadataClient: client, pageCache: PageCache(root: root))
            let sources = LibrarySourcesViewModel(repository: repo, galleryTitleStyle: { .japanese })
            sources.activate(scope: scope, authenticated: true)
            return sources
        }
        let initial = launch()
        try await initial.load(scope: scope)
        let expected = initial.current.items
        try #require(expected.count == 3)
        for action in ["success", "refresh", "leave", "network", "revoked"] {
            let sources = launch()
            let feed = sources.current
            await wire.suspendNext()
            let running = Task { try await sources.load(scope: scope) }
            for _ in 0..<200 {
                if await wire.waiting, feed.items == expected { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(feed.items == expected)
            #expect(!feed.initialLoading && !feed.refreshing && !feed.canLoadMore)
            #expect(feed.pagesLoaded == 0 && feed.lastPageKeys.isEmpty && feed.pageEntrance == nil)
            let context = feed.context
            try await sources.load(scope: scope)
            if action == "network" { await wire.fail(.transport(code: -1009)) }
            if action == "revoked" { await wire.fail(.authenticationRequired) }
            if action == "leave" { try await sources.select(.popular, scope: scope) }
            if action == "refresh" { try await sources.refresh(scope: scope) }
            await wire.resume()
            try await running.value
            await wire.fail(nil)
            switch action {
            case "network":
                #expect(feed.items == expected && feed.refreshError != nil && feed.next == nil)
            case "revoked":
                #expect(feed.items.isEmpty && feed.initialError == .authenticationRequired)
            case "leave":
                try await sources.select(.browse, scope: scope)
                #expect(feed.pagesLoaded == 1 && feed.context != context)
            default:
                #expect(feed.items == expected && feed.pagesLoaded == 1)
                #expect((feed.context == context) == (action == "success"))
            }
        }
    }
}

extension LibraryColdReplayTests {
    @Test func mixedReuseChecksTokenAndTitleAndDoesNotRenewFields() async throws {
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)
        let state = SessionState(scope: scope, authentication: .authenticated, pageCacheAuthority: .persistent(UUID()))
        let key = try #require(PageCache.Key(library: state, identity: "synthetic"))
        let freshness = LibraryFreshness()
        let ticket = PageCache.Ticket(key: key, lease: nil)
        let expiry = Date().addingTimeInterval(120)
        func item(_ id: Int64, token: String = "test", title: String = "Title") throws -> GallerySummary {
            try GallerySummary(reference: GalleryReference(key: GalleryKey(site: .ex, galleryID: GalleryID(id)),
                token: SensitiveText(token)), title: title)
        }
        let rows = try [item(1), item(2), item(3), item(4)]
        let saved = try rows.map { try $0.withSourceTitles(GallerySourceTitles(gn: "Title", gj: "保持")) }
        freshness.offer(LibrarySnapshot(key: key, items: saved, expires: expiry), ticket: ticket)
        let items = try [item(1), item(2, token: "new"), item(3, title: "Edited"), item(4), item(5), item(5)]
        let page = try PagedResult(items: items, context: RequestContext(scope: scope, queryID: UUID()))
        let wire = ReplayTransport(0, delay: 1)
        let client = HTTPClient(transport: wire, policy: NetworkPolicy(allowGalleryTitleReads: true))
        let result = try await GalleryPageMetadata.resolve(page, activeScope: scope, metadataScope: scope,
            client: client, sessions: SessionGuard(provider: MutableSessionProvider(state)), includeTitles: true, freshness: freshness)
        #expect(await wire.requested == [[2, 3, 5]])
        #expect(result.items.map { $0.displayTitle(preferred: .japanese) } == ["保持", "日本語", "日本語", "保持", "日本語", "日本語"])
        #expect(freshness.expires == expiry)
    }

    @Test func secondBatchLimitedDoesNotPublishOrRetry() async throws {
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)
        let wire = ReplayTransport(100, delay: 1)
        await wire.limitBatch(2)
        let policy = NetworkPolicy(parsing: ParsingPolicy(ehHost: "eh.example.invalid", exHost: "ex.example.invalid",
            forumHost: "forum.example.invalid"), allowGalleryTitleReads: true)
        let client = HTTPClient(transport: wire, policy: policy)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let repo = LiveGalleryRepository(client: client, sessions: sessions, policy: policy, unavailableMetadataClient: client)
        let model = LibrarySourcesViewModel(repository: repo, galleryTitleStyle: { .japanese })
        model.activate(scope: scope, authenticated: true)
        try await model.load(scope: scope)
        #expect(model.current.items.isEmpty && !model.current.hasLoaded)
        #expect(model.current.initialError == .rateLimited(retryAfter: 31))
        #expect(await wire.requested.map(\.count) == [25, 25])
    }

    @Test func manualNoStoreMetadataEvictsPriorLibrarySnapshot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = PageCache(root: root)
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)
        let wire = ReplayTransport(3, delay: 1)
        let policy = NetworkPolicy(parsing: ParsingPolicy(ehHost: "eh.example.invalid", exHost: "ex.example.invalid",
            forumHost: "forum.example.invalid"), allowGalleryTitleReads: true)
        let client = HTTPClient(transport: wire, policy: policy)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated,
            pageCacheAuthority: .persistent(UUID())))
        let repo = LiveGalleryRepository(client: client, sessions: sessions, policy: policy,
            unavailableMetadataClient: client, pageCache: cache)
        let model = LibrarySourcesViewModel(repository: repo, galleryTitleStyle: { .japanese })
        model.activate(scope: scope, authenticated: true)
        try await model.load(scope: scope)
        #expect(try await cache.bytes(account: scope.storage.accountID) > 0)
        await wire.forbidReuse()
        try await model.refresh(scope: scope)
        #expect(await wire.priorities == [true, true, false, false])
        #expect(model.current.items.count == 3)
        #expect(try await cache.bytes(account: scope.storage.accountID) == 0)
    }
}
