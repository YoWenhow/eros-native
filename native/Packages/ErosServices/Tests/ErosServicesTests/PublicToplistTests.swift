import Foundation
import XCTest
import ErosCore
import ErosNetworking
import ErosServices

private actor PublicRankingTransport: HTTPTransport {
    static let policy = NetworkPolicy(parsing: ParsingPolicy(ehHost: "eh.example.invalid", exHost: "ex.example.invalid", forumHost: "forum.example.invalid"))
    var calls: [HTTPRequest] = []
    var blocked = false
    var continuation: CheckedContinuation<Void, Never>?
    var status = 200
    var replacementLink: String?
    var finalOverride: URL?
    private var distinctSecondPage = false
    private var includesSecondRow = false
    func configure(status: Int = 200, link: String? = nil, final: URL? = nil, blocked: Bool = false,
                   distinctSecondPage: Bool = false, includesSecondRow: Bool = false) {
        self.status = status; replacementLink = link; finalOverride = final; self.blocked = blocked
        self.distinctSecondPage = distinctSecondPage
        self.includesSecondRow = includesSecondRow
    }
    func waiting() -> Bool { continuation != nil }
    func release() { continuation?.resume(); continuation = nil }
    func send(request: HTTPRequest) async throws -> HTTPResponse {
        calls.append(request)
        if blocked { blocked = false; await withCheckedContinuation { continuation = $0 } }
        let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems
        let period = query?.first { $0.name == "tl" }?.value ?? "15"
        var html = Self.html.replacingOccurrences(of: "tl=15", with: "tl=" + period)
        if distinctSecondPage, query?.first(where: { $0.name == "p" })?.value == "1" {
            html = html.replacingOccurrences(of: "/g/42/synthetictoken/", with: "/g/43/secondtoken/")
                .replacingOccurrences(of: "合成画集 日本語", with: "Second ranking title")
        }
        if includesSecondRow {
            let row = #"<tr><td class="gl1c glcat"><div>Non-H</div></td><td class="gl3c glname"><a href="/g/43/secondtoken/"><div class="glink">Unreachable original title</div></a></td></tr>"#
            html = html.replacingOccurrences(of: "</tbody>", with: row + "</tbody>")
        }
        if let replacementLink { html = html.replacingOccurrences(of: "?tl=" + period + "&amp;p=1", with: replacementLink) }
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: status,
            headers: ["Content-Type":"text/html", "Retry-After":"37", "Set-Cookie":"synthetic=never-import"],
            body: Data(html.utf8), finalURL: finalOverride ?? request.url)
    }
    // Existing F01b synthetic design layout; never claimed to be a live response.
    static let html = #"""
<!doctype html>
<!-- SYNTHETIC F01b layout assumption; NOT a captured endpoint response. -->
<html><head><meta charset="utf-8"></head><body><table class="itg"><tbody><tr><td class="gl1c glcat"><div>Non-H</div></td><td class="gl2c"><div><div><img src="https://cdn.example.invalid/cover.png" style="height:120px;width:80px"></div></div><div><div>2020-01-01 00:00</div><div class="ir" style="background-position:-16px -0px"></div></div><div><div></div><div class="ir"></div></div></td><td class="gl3c glname"><a href="/g/42/synthetictoken/"><div class="glink">合成画集 日本語</div></a><div class="gt">synthetic</div></td><td class="gl4c glhide"><div>SYNTHETIC_UPLOADER</div><div>3 pages</div></td></tr></tbody></table><table class="ptt"><tr><td>&lt;</td><td class="ptds"><a href="?tl=15&amp;p=0">1</a></td><td><a href="?tl=15&amp;p=1">2</a></td><td>&gt;</td></tr></table></body></html>
"""#
}
private actor PrivateRankingTransport: HTTPTransport {
    var calls: [HTTPRequest] = []
    func send(request: HTTPRequest) throws -> HTTPResponse { calls.append(request); throw AppError.notFound }
}

private actor RankingTagTransport: HTTPTransport {
    private(set) var calls: [HTTPRequest] = []
    private var metadataAvailable = true
    private var status = 200
    private var japaneseTitle = "二番目の合成画集"
    private var bodyOverride: String?
    private var blockNext = false
    private var continuation: CheckedContinuation<Void, Never>?

    func setMetadataAvailable(_ available: Bool) { metadataAvailable = available }
    func configure(status: Int = 200, japaneseTitle: String = "二番目の合成画集", blockNext: Bool = false,
                   bodyOverride: String? = nil) {
        self.status = status
        self.japaneseTitle = japaneseTitle
        self.blockNext = blockNext
        self.bodyOverride = bodyOverride
    }
    func waiting() -> Bool { continuation != nil }
    func release() { continuation?.resume(); continuation = nil }

    func send(request: HTTPRequest) async throws -> HTTPResponse {
        calls.append(request)
        if blockNext {
            blockNext = false
            await withCheckedContinuation { continuation = $0 }
        }
        let body = metadataAvailable ? #"""
            {"gmetadata":[
                {"gid":42,"token":"wrong","tags":["language:english"]},
                {"gid":42,"token":"synthetictoken","title":"First ranking title","title_jpn":"一番目の合成画集","tags":["other:ai generated","language:japanese"]},
                {"gid":43,"token":"wrong","title":"Unrelated","title_jpn":"違う画集","tags":["language:english"]},
                {"gid":43,"token":"secondtoken","title":"Second ranking title","title_jpn":"\#(japaneseTitle)","tags":["language:japanese"]}
            ]}
            """# : #"{"gmetadata":[{"gid":42,"error":"Key missing"}]}"#
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: status,
            headers: ["Content-Type": "application/json", "Retry-After": "37"],
            body: Data((bodyOverride ?? body).utf8), finalURL: request.url)
    }
}

@MainActor final class PublicToplistTests: XCTestCase {
    let ex = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 7)
    private func setup(_ transport: PublicRankingTransport, _ privateTransport: PrivateRankingTransport) -> (LiveGalleryRepository, MutableSessionProvider) {
        let session = MutableSessionProvider(SessionState(scope: ex, authentication: .authenticated))
        let policy = PublicRankingTransport.policy
        let repository = LiveGalleryRepository(client: HTTPClient(transport: privateTransport, policy: policy), sessions: session, policy: policy,
            publicToplistClient: HTTPClient(transport: transport, policy: policy))
        return (repository, session)
    }
    func request(period: String = "15", cursor: PageCursor? = nil, context: RequestContext? = nil) throws -> GalleryListRequest {
        try GalleryListRequest(query: GalleryQuery(terms: "must-not-send", excludedCategories: ["Manga"], source: .toplist(period: period), filters: SearchFilters(requireTorrent: true)),
            context: context ?? RequestContext(scope: ex, queryID: UUID()), cursor: cursor)
    }
    func testPublicRankingProjectsAllPeriodsToEXAndDetailUsesEXClient() async throws {
        let transport = PublicRankingTransport(), privateTransport = PrivateRankingTransport()
        let (repo, session) = setup(transport, privateTransport)
        for period in ["15", "13", "12", "11"] {
            let req = try request(period: period)
            let page = try await repo.list(request: req)
            XCTAssertEqual(page.context, req.context); XCTAssertEqual(page.items.first?.reference.key.site, .ex)
            XCTAssertEqual(page.items.first?.reference.key.galleryID.value, 42)
            XCTAssertEqual(page.items.first?.title, "合成画集 日本語")
            XCTAssertEqual(page.items.first?.listTags, [TagGroup(namespace: nil, tags: ["synthetic"])])
            XCTAssertEqual(page.items.first?.postedAt?.timeIntervalSince1970, 1577836800)
            XCTAssertEqual(page.items.first?.rating, 4)
            let cursor = try XCTUnwrap(page.next); XCTAssertEqual(cursor.context, req.context)
            _ = try await repo.list(request: request(period: period, cursor: cursor, context: req.context))
            do { _ = try await repo.detail(request: GalleryRequest(reference: page.items[0].reference, scope: ex)); XCTFail("spy") }
            catch { XCTAssertEqual(error as? AppError, .notFound) }
        }
        let calls = await transport.calls; XCTAssertEqual(calls.count, 8)
        for call in calls {
            XCTAssertEqual(call.url.host, "eh.example.invalid"); XCTAssertEqual(call.url.path, "/toplist.php")
            XCTAssertEqual(call.scope.storage.site, .eh); XCTAssertNil(call.headers["Cookie"]); XCTAssertNil(call.headers["Authorization"])
            let names = URLComponents(url: call.url, resolvingAgainstBaseURL: false)!.queryItems!.map(\.name)
            XCTAssertTrue(Set(names).isSubset(of: ["tl", "p"]))
        }
        let details = await privateTransport.calls; XCTAssertEqual(details.count, 4)
        XCTAssertTrue(details.allSatisfy { $0.url.host == "ex.example.invalid" && $0.scope == ex && $0.url.path.hasPrefix("/g/") })
        let state = await session.current(); XCTAssertEqual(state.scope, ex)
    }
    func testRankingLoadsCompleteTagsForRulesBeforeReturningFirstAndNextPages() async throws {
        for site in [Site.eh, .ex] {
            let scope = SessionScope(storage: StorageScope(accountID: ex.storage.accountID, site: site), generation: 7)
            let session = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
            let html = PublicRankingTransport()
            let metadata = RankingTagTransport()
            let policy = PublicRankingTransport.policy
            let repository = LiveGalleryRepository(client: HTTPClient(transport: html, policy: policy),
                sessions: session, policy: policy, publicToplistClient: HTTPClient(transport: html, policy: policy),
                rankingTagClient: HTTPClient(transport: metadata,
                    policy: NetworkPolicy(parsing: policy.parsing, allowGalleryTitleReads: true)))
            let context = RequestContext(scope: scope, queryID: UUID())
            let query = try request(context: context).query
            let rule = try LocalDisplayRule(account: scope.storage.accountID, kind: .tag,
                                            namespace: "other", value: "ai generated")

            let sparse = try await repository.list(request: GalleryListRequest(query: query, context: context))
            let unfiltered = try XCTUnwrap(sparse.items.first)
            XCTAssertNil(unfiltered.completeRuleTags)
            XCTAssertTrue(LocalRuleEvaluator.hiddenKeys(in: sparse.items, rules: [rule], account: rule.account).isEmpty)
            let initialCalls = await metadata.calls
            XCTAssertTrue(initialCalls.isEmpty)

            let firstRequest = try GalleryListRequest(query: query, context: context, requiresRankingRuleTags: true)
            await metadata.setMetadataAvailable(false)
            do {
                _ = try await repository.list(request: firstRequest)
                XCTFail("Unavailable metadata must not publish an unfiltered ranking.")
            } catch { XCTAssertEqual(error as? AppError, .parseMismatch) }

            await metadata.setMetadataAvailable(true)
            let first = try await repository.list(request: firstRequest)
            let next = try await repository.list(request: GalleryListRequest(query: query, context: context,
                cursor: XCTUnwrap(first.next), requiresRankingRuleTags: true))
            for page in [first, next] {
                let item = try XCTUnwrap(page.items.first)
                XCTAssertEqual(item.reference.key.site, site)
                XCTAssertEqual(item.listTags, unfiltered.listTags)
                XCTAssertEqual(LocalRuleEvaluator.hiddenKeys(in: page.items, rules: [rule], account: rule.account),
                               [item.reference.key])
            }

            let calls = await metadata.calls
            XCTAssertEqual(calls.count, 3)
            for call in calls {
                XCTAssertEqual(call.url.host, "api.e-hentai.org")
                XCTAssertEqual(call.scope.storage.site, .eh)
                XCTAssertNil(call.headers["Cookie"])
                XCTAssertNil(call.headers["Authorization"])
                let body = try XCTUnwrap(call.body)
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(payload["namespace"] as? Int, 1)
            }
        }
    }

    func testJapaneseRankingFirstPageAndContinuationWaitForTitlesAndPreserveCursorOnFailure() async throws {
        for site in [Site.eh, .ex] {
            let scope = SessionScope(storage: StorageScope(accountID: ex.storage.accountID, site: site), generation: 7)
            let session = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
            let html = PublicRankingTransport()
            await html.configure(distinctSecondPage: true)
            let metadata = RankingTagTransport()
            let policy = PublicRankingTransport.policy
            let repository = LiveGalleryRepository(client: HTTPClient(transport: html, policy: policy),
                sessions: session, policy: policy, publicToplistClient: HTTPClient(transport: html, policy: policy),
                rankingTagClient: HTTPClient(transport: metadata,
                    policy: NetworkPolicy(parsing: policy.parsing, allowGalleryTitleReads: true)))
            let model = LibrarySourcesViewModel(repository: repository, hasActiveTagRules: { _ in site == .ex },
                                               galleryTitleStyle: { .japanese })
            model.activate(scope: scope, authenticated: true)
            await metadata.configure(blockNext: true)
            let firstPage = Task { try await model.select(.toplist(.yesterday), scope: scope) }
            for _ in 0..<100 {
                if await metadata.waiting() { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let firstWaiting = await metadata.waiting()
            XCTAssertTrue(firstWaiting)
            XCTAssertTrue(model.current.initialLoading)
            XCTAssertTrue(model.current.items.isEmpty)
            XCTAssertNil(model.current.next)
            if !firstWaiting { firstPage.cancel() }
            await metadata.release()
            try await firstPage.value
            let cursor = try XCTUnwrap(model.current.next)
            XCTAssertEqual(model.current.items.map(\.reference.key.galleryID.value), [42])
            XCTAssertEqual(model.current.items.first?.displayTitle(preferred: .japanese), "一番目の合成画集")

            await metadata.configure(status: 429)
            try await model.loadMore(scope: scope)
            XCTAssertEqual(model.current.paginationError, .rateLimited(retryAfter: 37))
            XCTAssertEqual(model.current.next, cursor)
            XCTAssertEqual(model.current.items.map(\.reference.key.galleryID.value), [42])

            await metadata.configure(japaneseTitle: site == .eh ? "二番目の合成画集" : " ", blockNext: true)
            let pagination = Task { try await model.loadMore(scope: scope) }
            for _ in 0..<100 {
                if await metadata.waiting() { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let waiting = await metadata.waiting()
            XCTAssertTrue(waiting)
            XCTAssertTrue(model.current.loadingMore)
            XCTAssertEqual(model.current.items.map(\.reference.key.galleryID.value), [42])
            XCTAssertEqual(model.current.next, cursor)
            if !waiting { pagination.cancel() }
            await metadata.release()
            try await pagination.value

            XCTAssertEqual(model.current.items.map(\.reference.key.galleryID.value), [42, 43])
            let appended = try XCTUnwrap(model.current.items.last)
            XCTAssertEqual(appended.reference.key.site, site)
            XCTAssertEqual(appended.title, "Second ranking title")
            XCTAssertEqual(appended.sourceTitles?.gn, "Second ranking title")
            XCTAssertEqual(appended.displayTitle(preferred: .japanese),
                           site == .eh ? "二番目の合成画集" : "Second ranking title")
            XCTAssertEqual(appended.completeRuleTags, site == .ex ? [TagGroup(namespace: "language", tags: ["japanese"])] : nil)
            let calls = await metadata.calls
            XCTAssertEqual(calls.count, 3)
            let request = try XCTUnwrap(calls.last)
            XCTAssertEqual(request.url.host, "api.e-hentai.org")
            XCTAssertNil(request.headers["Cookie"])
            let body = try XCTUnwrap(request.body)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(payload["namespace"] as? Int, site == .ex ? 1 : nil)
        }
    }

    func testJapaneseCatalogueRequestsUseCurrentSiteAndKeepOriginalWhenJapaneseIsEmpty() async throws {
        for site in [Site.eh, .ex] {
            let scope = SessionScope(storage: StorageScope(accountID: ex.storage.accountID, site: site), generation: 7)
            let session = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
            let html = PublicRankingTransport()
            await html.configure(distinctSecondPage: true)
            let metadata = RankingTagTransport()
            await metadata.configure(japaneseTitle: " ")
            let policy = PublicRankingTransport.policy
            let titleClient = HTTPClient(transport: metadata,
                policy: NetworkPolicy(parsing: policy.parsing, allowGalleryTitleReads: true))
            let repository = LiveGalleryRepository(client: HTTPClient(transport: html, policy: policy),
                sessions: session, policy: policy, unavailableMetadataClient: titleClient)
            let context = RequestContext(scope: scope, queryID: UUID())

            let queries: [GalleryQuery] = [
                GalleryQuery(), GalleryQuery(source: .watched), GalleryQuery(source: .popular), GalleryQuery(terms: "synthetic")
            ]
            for query in queries {
                let originalRequest = try GalleryListRequest(query: query, context: context)
                let originalPage = try await repository.list(request: originalRequest)
                XCTAssertNil(originalPage.items.first?.sourceTitles)
                let first = try await repository.list(request: GalleryListRequest(query: query, context: context,
                    prefersJapaneseTitles: true))
                XCTAssertEqual(first.items.first?.displayTitle(preferred: .japanese), "一番目の合成画集")
                XCTAssertEqual(first.context, originalPage.context)
                XCTAssertEqual(first.next, originalPage.next)
                let next = try await repository.list(request: GalleryListRequest(query: query, context: context,
                    cursor: XCTUnwrap(first.next), prefersJapaneseTitles: true))
                let item = try XCTUnwrap(next.items.first)
                XCTAssertEqual(item.reference.key.site, site)
                XCTAssertEqual(item.reference.key.galleryID.value, 43)
                XCTAssertEqual(item.displayTitle(preferred: .japanese), "Second ranking title")
                XCTAssertNotNil(item.sourceTitles)
            }
            let calls = await metadata.calls
            XCTAssertEqual(calls.count, queries.count * 2)
            XCTAssertTrue(calls.allSatisfy { $0.scope == scope && $0.url.path == "/api.php" })
            XCTAssertTrue(calls.allSatisfy { $0.url.host == (site == .eh ? "api.e-hentai.org" : "ex.example.invalid") })
        }
    }

    func testJapanesePagesKeepOtherTitlesWhenOneGalleryHasAConfirmedKeyError() async throws {
        let session = MutableSessionProvider(SessionState(scope: ex, authentication: .authenticated))
        let html = PublicRankingTransport()
        await html.configure(includesSecondRow: true)
        let metadata = RankingTagTransport()
        let policy = PublicRankingTransport.policy
        let metadataClient = HTTPClient(transport: metadata,
            policy: NetworkPolicy(parsing: policy.parsing, allowGalleryTitleReads: true))
        let htmlClient = HTTPClient(transport: html, policy: policy)
        let repository = LiveGalleryRepository(client: htmlClient, sessions: session, policy: policy,
            publicToplistClient: htmlClient, unavailableMetadataClient: metadataClient, rankingTagClient: metadataClient)
        let context = RequestContext(scope: ex, queryID: UUID())
        let first = #"{"gid":42,"token":"synthetictoken","title":"First original","title_jpn":"一番目の合成画集","tags":[]}"#
        let knownError = #"{"gid":43,"error":"Key missing, or incorrect key provided."}"#
        let partialReply = #"{"gmetadata":[\#(first),\#(knownError)]}"#

        for query in [GalleryQuery(), GalleryQuery(source: .toplist(period: "15"))] {
            let ranking = query.source != .browse
            let request = try GalleryListRequest(query: query, context: context,
                requiresRankingRuleTags: ranking, prefersJapaneseTitles: true)
            await metadata.configure(bodyOverride: partialReply)
            let page = try await repository.list(request: request)
            XCTAssertEqual(page.context, context)
            XCTAssertNotNil(page.next)
            XCTAssertEqual(page.items.map(\.reference.key.galleryID.value), [42, 43])
            XCTAssertEqual(page.items.map { $0.displayTitle(preferred: .japanese) },
                           ["一番目の合成画集", "Unreachable original title"])
            XCTAssertEqual(page.items.last?.sourceTitles, GallerySourceTitles(gn: "Unreachable original title", gj: nil))
            XCTAssertEqual(page.items.first?.completeRuleTags, ranking ? [] : nil)

            let unmatched = [
                #"{"gmetadata":[\#(first)]}"#,
                #"{"gmetadata":[\#(first),{"gid":43,"token":"other","error":"Key missing, or incorrect key provided."}]}"#,
                #"{"gmetadata":[\#(first),{"gid":44,"error":"Key missing, or incorrect key provided."}]}"#,
                #"{"gmetadata":[\#(first),{"gid":43,"error":"Unknown failure"}]}"#
            ]
            for reply in unmatched {
                await metadata.configure(bodyOverride: reply)
                do {
                    _ = try await repository.list(request: request)
                    XCTFail("Unconfirmed metadata must leave the page on the retry path")
                } catch { XCTAssertEqual(error as? AppError, .parseMismatch) }
            }

            let expected = try XCTUnwrap(page.items.last?.reference)
            let other = GalleryReference(key: expected.key, token: try SensitiveText("another"))
            let ambiguous = try GalleryTitleMetadataParser.pageTitles(Data(partialReply.utf8), requested: [expected, other])
            XCTAssertTrue(ambiguous.unavailable.isEmpty)
        }
    }

    func testForeignOrUnscopedCursorNeverReachesEitherTransport() async throws {
        let transport = PublicRankingTransport(), privateTransport = PrivateRankingTransport(); let (repo, _) = setup(transport, privateTransport)
        let context = RequestContext(scope: ex, queryID: UUID())
        for opaque in ["url-v1:https://eh.example.invalid/toplist.php?tl=15&p=1", "public-toplist-v1:url-v1:https://evil.invalid/toplist.php?tl=15", "public-toplist-v1:url-v1:https://eh.example.invalid/mytags?tl=15", "public-toplist-v1:url-v1:https://eh.example.invalid/toplist.php?tl=12", "public-toplist-v1:url-v1:https://eh.example.invalid/toplist.php?tl=15&act=login", "public-toplist-v1:url-v1:https://eh.example.invalid/toplist.php?tl=15&p=-1"] {
            let cursor = PageCursor(context: context, opaque: try SensitiveText(opaque))
            do { _ = try await repo.list(request: request(cursor: cursor, context: context)); XCTFail("invalid cursor") } catch {}
        }
        let calls = await transport.calls, privateCalls = await privateTransport.calls
        XCTAssertTrue(calls.isEmpty); XCTAssertTrue(privateCalls.isEmpty)
    }
    func testUnsafeResponseNavigationAndFinalURLAreRejected() async throws {
        let transport = PublicRankingTransport(), privateTransport = PrivateRankingTransport(); let (repo, _) = setup(transport, privateTransport)
        for link in ["/mytags?tl=15", "?tl=12&amp;p=1", "?tl=15&amp;p=1&amp;p=2"] {
            await transport.configure(link: link)
            do { _ = try await repo.list(request: request()); XCTFail("invalid response navigation") } catch {}
        }
        await transport.configure(final: URL(string: "https://eh.example.invalid/mytags?tl=15")!)
        do { _ = try await repo.list(request: request()); XCTFail("wrong final path") } catch {}
    }
    func testHTTPFailuresPropagateWithoutAuthenticatedFallback() async throws {
        let transport = PublicRankingTransport(), privateTransport = PrivateRankingTransport(); let (repo, _) = setup(transport, privateTransport)
        for (status, error) in [(401, AppError.authenticationRequired), (403, .accessDenied), (429, .rateLimited(retryAfter: 37))] {
            await transport.configure(status: status)
            do { _ = try await repo.list(request: request()); XCTFail("HTTP failure") }
            catch let actual { XCTAssertEqual(actual as? AppError, error) }
        }
        let calls = await transport.calls, privateCalls = await privateTransport.calls
        XCTAssertEqual(calls.count, 3); XCTAssertTrue(privateCalls.isEmpty)
    }
    func testSessionChangeDropsLatePublicResponse() async throws {
        let transport = PublicRankingTransport(), privateTransport = PrivateRankingTransport(); let (repo, session) = setup(transport, privateTransport)
        await transport.configure(blocked: true)
        let req = try request(); let old = Task { try await repo.list(request: req) }
        while !(await transport.waiting()) { await Task.yield() }
        await session.update(SessionState(scope: try ex.advanced(), authentication: .authenticated))
        await transport.release()
        do { _ = try await old.value; XCTFail("stale") } catch { XCTAssertEqual(error as? AppError, .staleSession) }
    }
    func testPublicRequestCancellationDoesNotReturnPage() async throws {
        let transport = PublicRankingTransport(), privateTransport = PrivateRankingTransport(); let (repo, _) = setup(transport, privateTransport)
        await transport.configure(blocked: true)
        let req = try request(); let old = Task { try await repo.list(request: req) }
        while !(await transport.waiting()) { await Task.yield() }
        old.cancel(); await transport.release()
        do { _ = try await old.value; XCTFail("cancelled") } catch { XCTAssertTrue(error is CancellationError || error as? AppError == .cancelled) }
    }
}

extension PublicToplistTests {
    func testLocalOnlyBlocksEvenCookieFreePublicRankingClient() async throws {
        let publicTransport=PublicRankingTransport(),privateTransport=PrivateRankingTransport()
        let (repository,sessions)=setup(publicTransport,privateTransport)
        await sessions.update(SessionState(scope:ex,authentication:.needsVerification,permitsNetwork:false))
        do{_=try await repository.list(request:request());XCTFail()}catch AppError.authenticationRequired{}catch{XCTFail()}
        let publicCalls=await publicTransport.calls.count,privateCalls=await privateTransport.calls.count
        XCTAssertEqual(publicCalls,0);XCTAssertEqual(privateCalls,0)
    }
}
