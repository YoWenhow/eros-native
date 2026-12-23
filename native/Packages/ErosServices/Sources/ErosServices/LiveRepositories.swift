import Foundation
import ErosCore
import ErosNetworking

struct SessionGuard: Sendable {
    let provider: any SessionProvider
    @discardableResult func checkNetwork(_ scope:SessionScope) async throws -> SessionState {
        try Task.checkCancellation();let state=try await provider.current()
        guard state.scope==scope else{throw AppError.staleSession}
        guard state.permitsNetwork else{throw AppError.authenticationRequired};try Task.checkCancellation()
        return state
    }
    func checkPageRead(_ scope: SessionScope, policy: PageReadPolicy) async throws -> SessionState {
        guard policy == .preferCache else { return try await checkNetwork(scope) }
        try Task.checkCancellation()
        let state = try await provider.current()
        guard state.scope == scope else { throw AppError.staleSession }
        guard state.permitsNetwork || state.pageCacheAuthority.isOfflineOnly else { throw AppError.authenticationRequired }
        try Task.checkCancellation()
        return state
    }
    func check(_ scope: SessionScope) async throws {
        try Task.checkCancellation()
        guard try await provider.current().scope == scope else { throw AppError.staleSession }
        try Task.checkCancellation()
    }
}

private extension SessionState {
    func hasSamePageCacheAccess(as previous: SessionState) -> Bool {
        scope == previous.scope && authentication == previous.authentication
            && pageCacheAuthority == previous.pageCacheAuthority && permitsNetwork == previous.permitsNetwork
    }
}

/// Settles a whole page before it can be published, preserving its context and cursors.
enum GalleryPageMetadata {
    static func resolve(_ page: PagedResult<GallerySummary>, activeScope: SessionScope, metadataScope: SessionScope,
                        client: HTTPClient, sessions: SessionGuard, includeTitles: Bool,
                        includeTags: Bool = false, freshness: LibraryFreshness? = nil) async throws -> PagedResult<GallerySummary> {
        let prior = freshness?.matchingRows() ?? [:]
        var requiredTitles = Set<GalleryReference>()
        var titles: [GalleryReference: GallerySourceTitles] = [:]
        var unavailableTitles = Set<GalleryReference>()
        var tags: [GalleryReference: [TagGroup]] = [:]
        for item in page.items {
            let key = item.reference.onSite(metadataScope.storage.site)
            let needsTitle = includeTitles && item.sourceTitles == nil
            if needsTitle { requiredTitles.insert(key) }
            guard let saved = prior[item.reference], saved.title == item.title else { continue }
            if needsTitle { titles[key] = saved.sourceTitles }
            if includeTags { tags[key] = saved.completeRuleTags }
        }
        if !titles.isEmpty || !tags.isEmpty { freshness?.usedPriorFields() }
        var seen = Set<GalleryReference>()
        let references = page.items.map { $0.reference.onSite(metadataScope.storage.site) }.filter {
            ((includeTags && tags[$0] == nil) || (requiredTitles.contains($0) && titles[$0] == nil))
                && seen.insert($0).inserted
        }
        guard !references.isEmpty || !titles.isEmpty || !tags.isEmpty else { return page }
        for start in stride(from: 0, to: references.count, by: GalleryTitleAPI.batchSize) {
            try await sessions.checkNetwork(activeScope)
            let end = min(start + GalleryTitleAPI.batchSize, references.count)
            let request = Array(references[start..<end])
            let needsTitles = request.contains { requiredTitles.contains($0) && titles[$0] == nil }
            let batch = try await GalleryTitleAPI.loadPageMetadata(request, scope: metadataScope,
                client: client, includeTitles: needsTitles, includeTags: includeTags,
                observe: { freshness?.observe($0, expected: $1) })
            try await sessions.checkNetwork(activeScope)
            guard !includeTags || !batch.tags.isEmpty else { throw AppError.parseMismatch }
            titles.merge(batch.titles) { existing, _ in existing }
            if !batch.unavailable.isEmpty { freshness?.restrict(to: nil) }
            unavailableTitles.formUnion(batch.unavailable)
            tags.merge(batch.tags) { existing, _ in existing }
        }
        let items = try page.items.map { item in
            let reference = item.reference.onSite(metadataScope.storage.site)
            let tagged = try tags[reference].map { try item.withCompleteRuleTags($0) } ?? item
            guard requiredTitles.contains(reference) else { return tagged }
            let fetched = titles[reference]
            guard fetched != nil || unavailableTitles.contains(reference) else { throw AppError.parseMismatch }
            return try tagged.withSourceTitles(GallerySourceTitles(gn: fetched?.gn ?? item.title, gj: fetched?.gj))
        }
        return try PagedResult(items: items, context: page.context, next: page.next, previous: page.previous,
                               totalCount: page.totalCount)
    }
}

/// Parsing runs on this actor, never the UI actor. No implicit database/network side effects beyond each request.
public actor LiveGalleryRepository: GalleryRepository {
    private let client: HTTPClient
    private let builder: EndpointBuilder
    private let publicToplistClient: HTTPClient
    private let rankingMetadataClient: HTTPClient
    private let unavailableMetadataClient: HTTPClient?
    private let pageCache: PageCache?
    private let sessions: SessionGuard
    public init(client: HTTPClient, sessions: any SessionProvider, policy: NetworkPolicy = NetworkPolicy(),
                publicToplistClient: HTTPClient? = nil, unavailableMetadataClient: HTTPClient? = nil,
                rankingTagClient: HTTPClient? = nil, pageCache: PageCache? = nil) {
        self.client = client;builder = EndpointBuilder(policy: policy);self.sessions = SessionGuard(provider: sessions)
        self.unavailableMetadataClient = unavailableMetadataClient
        self.pageCache = pageCache
        // Separate ephemeral transport: no RequestCredentials, cookies, shared storage or account writes.
        self.publicToplistClient = publicToplistClient ?? HTTPClient(transport: URLSessionTransport(policy: policy), policy: policy)
        let metadataPolicy = NetworkPolicy(parsing: policy.parsing, allowGalleryTitleReads: true)
        self.rankingMetadataClient = rankingTagClient ?? HTTPClient(
            transport: URLSessionTransport(policy: metadataPolicy, requestTimeout: 4, resourceTimeout: 6),
            policy: metadataPolicy)
    }
    public func list(request: GalleryListRequest) async throws -> PagedResult<GallerySummary> {
        try await fetchList(request, freshness: nil)
    }

    func invalidateLibrary(account: AccountID) async {
        await pageCache?.invalidateLibrary(account: account)
    }

    /// Explicitly entered only by library feeds, never inferred from an empty search.
    func libraryFirstPage(_ request: GalleryListRequest,
                          preview: (@MainActor @Sendable (LibrarySnapshot, PageCache.Ticket) -> Void)?) async throws
        -> PagedResult<GallerySummary> {
        let scope = request.context.scope
        let state = try await sessions.checkNetwork(scope)
        guard request.cursor == nil, request.imageSearch == nil, request.position == nil, request.query.terms.isEmpty,
              request.query.source != .watched || state.authentication == .authenticated else {
            return try await list(request: request)
        }
        var wire = request
        if case .toplist = request.query.source, scope.storage.site == .ex {
            let eh = SessionScope(storage: StorageScope(accountID: scope.storage.accountID, site: .eh),
                                  generation: scope.generation)
            wire = try GalleryListRequest(query: request.query, context: RequestContext(scope: eh, queryID: request.context.queryID))
        }
        // Only initial restoration has a preview callback. Never promote a manual refresh,
        // search, background download or a later page, even when its URL is identical.
        func fetch(_ freshness: LibraryFreshness?) async throws -> PagedResult<GallerySummary> {
            try await LibraryRequestPriority.$initialPage.withValue(preview != nil) {
                try await self.fetchList(request, freshness: freshness)
            }
        }
        let url = try builder.list(wire).url
        let identity = [url.absoluteString, String(request.prefersJapaneseTitles),
                        String(request.requiresRankingRuleTags)].joined(separator: "\0")
        guard let pageCache, let key = PageCache.Key(library: state, identity: identity) else {
            return try await fetch(nil)
        }
        let ticket = await pageCache.begin(key)
        let freshness = LibraryFreshness()
        let read = preview.map { publish in
            Task { [sessions] in
                guard let snapshot = await pageCache.librarySnapshot(ticket, state: state,
                    japanese: request.prefersJapaneseTitles, completeTags: request.requiresRankingRuleTags),
                    (try? await sessions.checkNetwork(scope)) == state, ticket.valid, !Task.isCancelled else { return }
                freshness.offer(snapshot, ticket: ticket)
                await MainActor.run {
                    guard !Task.isCancelled, ticket.valid, snapshot.expires > Date() else { return }
                    publish(snapshot, ticket)
                }
            }
        }
        defer { read?.cancel() }
        do {
            guard try await sessions.checkNetwork(scope) == state else { throw AppError.staleSession }
            let page = try await fetch(freshness)
            read?.cancel()
            guard try await sessions.checkNetwork(scope) == state else { throw AppError.staleSession }
            if let expires = freshness.expires, expires > Date(), !page.items.isEmpty {
                let snapshot = LibrarySnapshot(key: key, items: page.items, expires: expires)
                if snapshot.accepts(key, scope: scope, now: Date(), japanese: request.prefersJapaneseTitles,
                                    completeTags: request.requiresRankingRuleTags) {
                    await pageCache.save(snapshot, ticket: ticket)
                } else { await pageCache.discard(key, ticket: ticket) }
            } else { await pageCache.discard(key, ticket: ticket) }
            guard try await sessions.checkNetwork(scope) == state else { throw AppError.staleSession }
            return page
        } catch {
            read?.cancel()
            if freshness.expires == nil || (error as? AppError)?.invalidatesLibrary == true {
                await pageCache.discard(key, ticket: ticket)
            } else { _ = await pageCache.finish(ticket) }
            throw error
        }
    }

    private func fetchList(_ request: GalleryListRequest, freshness: LibraryFreshness?) async throws -> PagedResult<GallerySummary> {
        try await sessions.checkNetwork(request.context.scope)
        let page: PagedResult<GallerySummary>
        if request.context.scope.storage.site == .ex, case .toplist(let period) = request.query.source {
            page = try await publicToplist(request, period: period, freshness: freshness)
        } else {
            let http = try builder.list(request)
            let response = try await client.send(http, expecting: .html)
            freshness?.observe(response, expected: http.url)
            try await sessions.checkNetwork(request.context.scope)
            if request.imageSearch != nil, response.finalURL != http.url,
               !ImageSearchEndpoint.isCanonicalResultRedirect(from: http.url, to: response.finalURL,
                                                               scope: request.context.scope, policy: builder.policy) {
                throw AppError.accessDenied
            }
            page = try GalleryListParser(policy: builder.policy.parsing).parse(response, context: request.context)
        }
        try await sessions.checkNetwork(request.context.scope)
        let activeScope = request.context.scope
        if case .toplist = request.query.source {
            guard request.requiresRankingRuleTags || request.prefersJapaneseTitles else { return page }
            // Rankings are public EH even while browsing EX. Preserve the anonymous metadata route.
            let publicScope = SessionScope(storage: StorageScope(accountID: activeScope.storage.accountID, site: .eh),
                                           generation: activeScope.generation)
            return try await GalleryPageMetadata.resolve(page, activeScope: activeScope, metadataScope: publicScope,
                client: rankingMetadataClient, sessions: sessions, includeTitles: request.prefersJapaneseTitles,
                includeTags: request.requiresRankingRuleTags, freshness: freshness)
        }
        guard request.prefersJapaneseTitles else { return page }
        return try await GalleryPageMetadata.resolve(page, activeScope: activeScope, metadataScope: activeScope,
            client: unavailableMetadataClient ?? client, sessions: sessions, includeTitles: true, freshness: freshness)
    }

    private func publicToplist(_ request: GalleryListRequest, period: String, freshness: LibraryFreshness?) async throws -> PagedResult<GallerySummary> {
        let active = request.context
        let transportScope = SessionScope(storage: StorageScope(accountID: active.scope.storage.accountID, site: .eh), generation: active.scope.generation)
        let transportContext = RequestContext(scope: transportScope, queryID: active.queryID)
        let prefix = "public-toplist-v1:"
        let cursor: PageCursor?
        if let original = request.cursor {
            guard original.context == active, original.opaque.value.hasPrefix(prefix) else { throw AppError.parseMismatch }
            cursor = PageCursor(context: transportContext, opaque: try SensitiveText(String(original.opaque.value.dropFirst(prefix.count))))
        } else { cursor = nil }
        // Validate the period even on cursor requests (the generic builder consumes opaque cursors first).
        guard ["11", "12", "13", "15"].contains(period) else { throw AppError.invalidInput }
        let http = try builder.list(GalleryListRequest(query: GalleryQuery(source: .toplist(period: period)), context: transportContext, cursor: cursor))
        try validatePublicToplistURL(http.url, period: period)
        let response = try await publicToplistClient.send(http, expecting: .html, retryRateLimits: false)
        freshness?.observe(response, expected: http.url)
        try await sessions.checkNetwork(active.scope)
        try validatePublicToplistURL(response.finalURL, period: period)
        let page = try GalleryListParser(policy: builder.policy.parsing).parse(response, context: transportContext)
        let items = try page.items.map { try $0.onSite(.ex) }
        func project(_ cursor: PageCursor?) throws -> PageCursor? {
            guard let cursor else { return nil }
            let url = try builder.policy.parsing.navigationURL(cursor: cursor, context: transportContext)
            try validatePublicToplistURL(url, period: period)
            return PageCursor(context: active, opaque: try SensitiveText(prefix + cursor.opaque.value))
        }
        let result = try PagedResult(items: items, context: active, next: project(page.next), previous: project(page.previous), totalCount: page.totalCount)
        try await sessions.checkNetwork(active.scope)
        return result
    }
    private func validatePublicToplistURL(_ url: URL, period: String) throws {
        guard url.scheme == "https", url.host == builder.policy.parsing.ehHost, url.path == "/toplist.php",
              url.user == nil, url.password == nil, url.fragment == nil, url.port == nil || url.port == 443,
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              query.filter({ $0.name == "tl" }).map(\.value) == [period],
              query.allSatisfy({ $0.name == "tl" || $0.name == "p" }), query.filter({ $0.name == "p" }).count <= 1
        else { throw AppError.accessDenied }
        if let page = query.first(where: { $0.name == "p" }) {
            guard let value = page.value, !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }), Int(value) != nil else { throw AppError.accessDenied }
        }
    }
    public func detail(request: GalleryRequest) async throws -> GalleryDetail {
        try await readDetail(request: request, policy: .uncached).detail
    }

    public func readDetail(request: GalleryRequest, policy: PageReadPolicy) async throws -> GalleryDetailRead {
        let state = try await sessions.checkPageRead(request.scope, policy: policy)
        let http = try builder.detail(request)
        let cache = policy == .uncached ? nil : pageCache
        let key = PageCache.Key(state: state, reference: request.reference, kind: "detail", requestURL: http.url,
                                allowsOfflineAuthority: true)
        if policy == .preferCache, !state.pageCacheAuthority.isOfflineOnly || !state.permitsNetwork,
           let cached = try await cachedPage(CachedGalleryDetail.self, key: key, state: state, offline: !state.permitsNetwork),
           let value = try? cached.read(request.reference) {
            return value
        }
        guard state.permitsNetwork else { throw AppError.transport(code: URLError.notConnectedToInternet.rawValue) }
        let ticket: PageCache.Ticket? = if let key { await cache?.begin(key) } else { nil }
        let capturedAt = DownloadLibraryTimestamp(Int64(Date().timeIntervalSince1970 * 1000))
        do {
            try await sessions.checkNetwork(request.scope)
            let response = try await catalogueHTML(http, phase: "galleryDetailResponse")
            try await sessions.checkNetwork(request.scope)
            let result = try await parseDetail(response, reference: request.reference, phase: "galleryDetail")
            let current = try await sessions.checkNetwork(request.scope)
            let read = GalleryDetailRead(detail: result, capturedAt: capturedAt)
            if let ticket {
                if !current.hasSamePageCacheAccess(as: state) {
                    _ = await cache?.finish(ticket)
                } else if let retention = PageCache.detailRetention(for: response, request: http),
                          result.availability == .available || result.availability == .unknown {
                    if state.pageCacheAuthority.isOfflineOnly {
                        _ = await cache?.finish(ticket)
                    } else {
                        await cache?.save(CachedGalleryDetail(read), ticket: ticket, retention: retention)
                    }
                } else { await cache?.discard(ticket.key, ticket: ticket) }
            }
            try await sessions.checkNetwork(request.scope)
            return read
        } catch {
            if let ticket {
                switch error {
                case AppError.authenticationRequired, AppError.accessDenied, AppError.notFound,
                     AppError.httpStatus(401), AppError.httpStatus(403), AppError.httpStatus(404), AppError.httpStatus(410),
                     AppError.gallerySite:
                    await cache?.discard(ticket.key, ticket: ticket)
                default:
                    _ = await cache?.finish(ticket)
                }
            }
            if policy == .preferCache, (error as? AppError)?.isConnectionUnavailable == true,
               let cached = try await cachedPage(CachedGalleryDetail.self, key: key, state: state, offline: true),
               let value = try? cached.read(request.reference) {
                return value
            }
            throw error
        }
    }

    public func unavailableSummary(request: GalleryRequest) async throws -> GallerySummary? {
        guard let unavailableMetadataClient else { return nil }
        try await sessions.checkNetwork(request.scope)
        let summary = try await GalleryTitleAPI.unavailableSummary(request.reference, scope: request.scope,
            client: unavailableMetadataClient)
        try await sessions.checkNetwork(request.scope)
        return summary
    }

    public func readerPages(request: ReaderPagesRequest) async throws -> PagedResult<ReaderPage> {
        try await readReaderPages(request: request, policy: .uncached)
    }
    public func readReaderPages(request: ReaderPagesRequest, policy: PageReadPolicy) async throws -> PagedResult<ReaderPage> {
        let (batch, count) = try await thumbnailBatch(request: request, policy: policy)
        var pages = batch.items.map { item in
            let page = item.page
            let thumbnail = item.thumbnailURL.map {
                ReaderPage.Thumbnail(url: $0, size: item.thumbnailSize, horizontalOffset: item.horizontalOffset)
            }
            return ReaderPage(reference: page.reference, index: page.index, pageURL: page.pageURL,
                dimensions: page.dimensions, thumbnail: thumbnail)
        }
        if let first = pages.first(where: { $0.pageURL.path.hasPrefix("/mpv/") }) {
            // Legacy thumbnails can lack the original hash. Use their MPV directory
            // for any remaining single-page keys without blocking the detail thumbnail grid.
            guard let count else { throw AppError.parseMismatch }
            var parts = URLComponents(url: first.pageURL, resolvingAgainstBaseURL: false); parts?.fragment = nil
            guard let entry = parts?.url else { throw AppError.parseMismatch }
            let http = HTTPRequest(id: UUID(), scope: request.context.scope, url: entry, method: .get, headers: ["Accept":"text/html"])
            let response = try await catalogueHTML(http, phase: "mpvDirectoryResponse")
            try await sessions.checkNetwork(request.context.scope)
            let directory: MPVDirectory
            var issue = ReaderParseIssue("directoryMarkup")
            do {
                directory = try MPVDirectoryParser(policy: builder.policy.parsing).parse(
                    response, reference: request.reference, context: request.context, expectedCount: count.value,
                    use: .singlePageLinks) { issue = $0 }
            } catch AppError.parseMismatch {
                await logReaderParseFailure(request: http.id, phase: "mpvDirectory", issue: issue)
                throw AppError.parseMismatch
            }
            pages = try pages.map { page in
                guard page.pageURL.path.hasPrefix("/mpv/") else { return page }
                let locator = try directory.page(at: page.index, scope: request.context.scope)
                let normal = URL(string: "https://" + builder.policy.parsing.host(for: request.context.scope.storage.site))!
                    .appendingPathComponent("s").appendingPathComponent(locator.imageKey.value)
                    .appendingPathComponent("\(request.reference.key.galleryID.value)-\(locator.wirePage)")
                return ReaderPage(reference: page.reference, index: page.index, pageURL: normal,
                    dimensions: page.dimensions, thumbnail: page.thumbnail)
            }
        }
        try Task.checkCancellation(); try await sessions.checkNetwork(request.context.scope)
        return try PagedResult(items: pages, context: batch.context, next: batch.next, previous: batch.previous)
    }
    public func thumbnails(request: ReaderPagesRequest) async throws -> PagedResult<GalleryThumbnail> {
        try await readThumbnails(request: request, policy: .uncached)
    }
    public func readThumbnails(request: ReaderPagesRequest, policy: PageReadPolicy) async throws -> PagedResult<GalleryThumbnail> {
        try await thumbnailBatch(request: request, policy: policy).0
    }
    private func thumbnailBatch(request: ReaderPagesRequest, policy: PageReadPolicy) async throws -> (PagedResult<GalleryThumbnail>, NonnegativeCount?) {
        let state = try await sessions.checkPageRead(request.context.scope, policy: policy)
        let base = try builder.detail(GalleryRequest(reference: request.reference, scope: request.context.scope)).url
        let http: HTTPRequest
        if let cursor = request.cursor {
            let url = try builder.policy.parsing.navigationURL(cursor: cursor,context: request.context)
            guard url.path == base.path || url.path == base.path + "/" else {
                await logReaderParseFailure(request: request.context.queryID, phase: "thumbnailCursor", issue: ReaderParseIssue("cursorGalleryIdentity"))
                throw AppError.parseMismatch
            }
            http = HTTPRequest(id: UUID(),scope: request.context.scope,url: url,method: .get,headers: ["Accept":"text/html"])
        } else { http = try builder.detail(GalleryRequest(reference: request.reference,scope: request.context.scope)) }
        let cache = policy == .uncached ? nil : pageCache
        let key = PageCache.Key(state: state, reference: request.reference, kind: "thumbnails", requestURL: http.url,
                                allowsOfflineAuthority: true)
        if policy == .preferCache, !state.pageCacheAuthority.isOfflineOnly || !state.permitsNetwork,
           let cached = try await cachedPage(CachedThumbnailBatch.self, key: key, state: state, offline: !state.permitsNetwork),
           let value = try? cached.read(request, base: base, policy: builder.policy.parsing) {
            return (value, cached.pageCount)
        }
        guard state.permitsNetwork else { throw AppError.transport(code: URLError.notConnectedToInternet.rawValue) }
        let ticket: PageCache.Ticket? = if let key { await cache?.begin(key) } else { nil }
        do {
            try await sessions.checkNetwork(request.context.scope)
            let response = try await catalogueHTML(http, phase: "thumbnailResponse")
            try await sessions.checkNetwork(request.context.scope)
            let detail = try await parseDetail(response, reference: request.reference, phase: "thumbnailDetail")
            let parsed: PagedResult<GalleryThumbnail>
            var issue = ReaderParseIssue("thumbnailMarkup")
            do {
                parsed = try ThumbnailPageParser(policy: builder.policy.parsing).parse(response, reference: request.reference,
                    context: request.context, totalPages: detail.summary.pageCount) { issue = $0 }
            } catch AppError.parseMismatch {
                await logReaderParseFailure(request: http.id, phase: "thumbnail", issue: issue)
                throw AppError.parseMismatch
            }
            let current = try await sessions.checkNetwork(request.context.scope)
            if let ticket {
                if !current.hasSamePageCacheAccess(as: state) {
                    _ = await cache?.finish(ticket)
                } else if let retention = PageCache.detailRetention(for: response, request: http),
                          detail.availability == .available || detail.availability == .unknown,
                          let cached = CachedThumbnailBatch(parsed, pageCount: detail.summary.pageCount, base: base,
                                                            policy: builder.policy.parsing) {
                    if state.pageCacheAuthority.isOfflineOnly {
                        _ = await cache?.finish(ticket)
                    } else {
                        await cache?.save(cached, ticket: ticket, retention: retention)
                    }
                } else { await cache?.discard(ticket.key, ticket: ticket) }
            }
            try await sessions.checkNetwork(request.context.scope)
            return (parsed, detail.summary.pageCount)
        } catch {
            if let ticket {
                switch error {
                case AppError.authenticationRequired, AppError.accessDenied, AppError.notFound, AppError.gallerySite,
                     AppError.httpStatus(401), AppError.httpStatus(403), AppError.httpStatus(404), AppError.httpStatus(410):
                    await cache?.discard(ticket.key, ticket: ticket)
                default:
                    _ = await cache?.finish(ticket)
                }
            }
            if policy == .preferCache, (error as? AppError)?.isConnectionUnavailable == true,
               let cached = try await cachedPage(CachedThumbnailBatch.self, key: key, state: state, offline: true),
               let value = try? cached.read(request, base: base, policy: builder.policy.parsing) {
                return (value, cached.pageCount)
            }
            throw error
        }
    }

    private func cachedPage<Value: Codable & Sendable>(_ type: Value.Type, key: PageCache.Key?,
                                                       state: SessionState, offline: Bool) async throws -> Value? {
        guard let key, let cached = await pageCache?.load(type, key, offline: offline),
              try await sessions.checkPageRead(state.scope, policy: .preferCache).hasSamePageCacheAccess(as: state)
        else { return nil }
        return cached
    }

    private func parseDetail(_ response: HTTPResponse, reference: GalleryReference, phase: StaticString) async throws -> GalleryDetail {
        do {
            return try GalleryDetailParser(policy: builder.policy.parsing).parse(response, reference: reference)
        } catch let error as AppError {
            switch error {
            case .parseMismatch, .gallerySite:
                let check = error == .parseMismatch ? "galleryDetail" : ReaderLog.failureKind(error)
                await ReaderLog.record(.readerParseFailure, request: response.requestID, url: response.finalURL,
                    status: response.status, phase: phase, failureKind: check)
            default: break
            }
            throw error
        }
    }

    private func catalogueHTML(_ request: HTTPRequest, phase: StaticString) async throws -> HTTPResponse {
        do {
            return try await client.send(request, expecting: .html)
        } catch let error as AppError {
            switch error {
            case .parseMismatch, .unsupportedContent, .gallerySite:
                let check = error == .parseMismatch ? "responseClassifier" : ReaderLog.failureKind(error)
                await ReaderLog.record(.readerParseFailure, request: request.id, url: request.url,
                    phase: phase, failureKind: check)
            default: break
            }
            throw error
        }
    }
}

private func logReaderParseFailure(request: UUID, phase: StaticString, issue: ReaderParseIssue, pageIndex: Int? = nil) async {
    var fields: [AppLogField: AppLogValue] = [.phase: .label(phase), .failureKind: .label(issue.check)]
    fields[.expectedCount] = issue.expected.map(AppLogValue.integer)
    fields[.observedCount] = issue.observed.map(AppLogValue.integer)
    fields[.pageIndex] = pageIndex.map(AppLogValue.integer)
    await AppLog.shared.record(.readerParseFailure, request: request, fields: fields)
}

public actor LiveImagePageResolver: ImagePageResolver {
    private struct Key: Hashable { let scope: SessionScope;let reference: GalleryReference }
    private let client: HTTPClient
    private let sessions: SessionGuard
    private let policy: NetworkPolicy
    private let clock: any Clock
    private let retriesSiteReads: Bool
    private let pageCache: PageCache?
    private var coldCachedPages: [PageCache.Key: SessionScope] = [:]
    // The showpage key belongs to the gallery. A peer address and its reload
    // selector belong to exactly one page, even with several pages in flight.
    private struct SourceKey: Hashable {
        let gallery: Key
        let index: PageIndex
    }
    private var pageSources: [SourceKey: ImageResolutionContext] = [:]
    private var sourceOrder: [SourceKey] = []
    private var pendingSources: [SourceKey: UUID] = [:]
    private var contexts: [Key: ImageResolutionContext] = [:]
    private var latest: [Key:UUID] = [:]
    private var htmlOnly: Set<Key> = []
    public init(client: HTTPClient, sessions: any SessionProvider, policy: NetworkPolicy = NetworkPolicy(),
                clock: any Clock = SystemNetworkClock(), retriesSiteReads: Bool = true, pageCache: PageCache? = nil) {
        self.client = client
        self.sessions = SessionGuard(provider: sessions)
        self.policy = policy
        self.clock = clock
        self.retriesSiteReads = retriesSiteReads
        self.pageCache = pageCache
    }
    public func resolve(request: ImageResolutionRequest) async throws -> ResolvedImage {
        try await resolveBackgroundImage(request: request).image
    }

    public func resolveBackgroundImage(request: ImageResolutionRequest) async throws -> BackgroundImageResolution {
        try await resolvePage(request, usePageCache: true)
    }

    private func resolvePage(_ request: ImageResolutionRequest, usePageCache: Bool) async throws -> BackgroundImageResolution {
        let state = try await sessions.checkNetwork(request.scope)
        let pageKey = usePageCache ? PageCache.Key(state: state, reference: request.page.reference,
            kind: "image:\(request.page.index.value)", requestURL: request.page.pageURL) : nil
        _ = try ImageResolutionPolicy(request: request, parsing: policy.parsing)
        if let pageKey, request.reason == .initial, let cached = await pageCache?.load(CachedImagePage.self, pageKey) {
            let age = await clock.now().timeIntervalSince(cached.resolvedAt)
            let current = try await sessions.checkNetwork(request.scope)
            if current.hasSamePageCacheAccess(as: state) {
                if (0..<3600).contains(age) {
                    if coldCachedPages.count >= 256 { coldCachedPages.removeAll(keepingCapacity: true) }
                    coldCachedPages[pageKey] = request.scope
                    let value = try ResolvedImage(page: request.page, scope: request.scope, url: cached.url, resolvedAt: cached.resolvedAt)
                    return BackgroundImageResolution(image: value)
                }
                await pageCache?.discard(pageKey)
            }
        } else if let pageKey, request.reason != .initial {
            await pageCache?.discard(pageKey)
        }
        contexts = contexts.filter { $0.key.scope == request.scope }
        htmlOnly = htmlOnly.filter { $0.scope == request.scope }
        let key = Key(scope: request.scope, reference: request.page.reference)
        let source = SourceKey(gallery: key, index: request.page.index)
        if pageSources.keys.contains(where: { $0.gallery.scope != request.scope }) {
            sourceOrder.removeAll { $0.gallery.scope != request.scope }
            pageSources = pageSources.filter { $0.key.gallery.scope == request.scope }
            pendingSources = pendingSources.filter { $0.key.gallery.scope == request.scope }
        }
        if request.reason == .changeSource, let pageKey, coldCachedPages.removeValue(forKey: pageKey) == request.scope,
           pageSources[source]?.resolvedImage(for: request) == nil {
            let fresh = try ImageResolutionRequest(page: request.page, scope: request.scope, reason: .initial)
            _ = try await resolvePage(fresh, usePageCache: false)
            try await sessions.checkNetwork(request.scope)
        }
        let previous = request.reason == .initial ? contexts[key] : pageSources[source]
        let context = request.reason == .initial && htmlOnly.contains(key) ? nil : previous
        var flow = try ImageResolutionPolicy(request: request, context: context, parsing: policy.parsing)
        if request.reason == .retryDownloadAddress, let image = previous?.resolvedImage(for: request) {
            try Task.checkCancellation()
            return BackgroundImageResolution(image: image)
        }
        let ticket = UUID()
        latest[key] = ticket
        pendingSources[source] = ticket
        let pageTicket: PageCache.Ticket? = if request.reason == .initial, let pageKey {
            await pageCache?.begin(pageKey)
        } else { nil }
        do {
            var action = try flow.start()
            while true {
                try await sessions.checkNetwork(request.scope)
                let http: HTTPRequest, kind: ResponseKind
                switch action {
                case .html(let url):
                    http = HTTPRequest(id: UUID(), scope: request.scope, url: url, method: .get, headers: ["Accept":"text/html"])
                    kind = .html
                    if request.reason == .retryDownloadSource {
                        let sentReloadKey = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
                            $0.name == "nl" && $0.value?.isEmpty == false
                        } == true
                        await ReaderLog.record(.downloadRetry, request: http.id, pageIndex: request.page.index.value,
                            phase: sentReloadKey ? "imagePageWithReloadKey" : "imagePageWithoutReloadKey")
                        try await sessions.checkNetwork(request.scope)
                    }
                case .showPage(let url,let body):
                    http = HTTPRequest(id: UUID(),scope: request.scope,url: url,method: .post,
                        headers: ["Accept":"application/json","Content-Type":"application/json"],body: body)
                    kind = .json
                }
                do {
                    let response = try await client.send(http, expecting: kind,
                        retryTransportFailures: retriesSiteReads, retryRateLimits: retriesSiteReads)
                    try await sessions.checkNetwork(request.scope)
                    let result = try flow.accept(response,resolvedAt: await clock.now(), diagnostics: true)
                    let current = try await sessions.checkNetwork(request.scope)
                    try Task.checkCancellation()
                    if pendingSources[source] == ticket {
                        pendingSources.removeValue(forKey: source)
                        if pageSources.count >= 128, pageSources[source] == nil, let oldest = sourceOrder.first {
                            sourceOrder.removeFirst()
                            pageSources.removeValue(forKey: oldest)
                        }
                        sourceOrder.removeAll { $0 == source }
                        sourceOrder.append(source)
                        pageSources[source] = flow.context
                    }
                    if latest[key] == ticket {
                        if contexts.count >= 16 { contexts.removeAll() }
                        contexts[key] = flow.context
                        latest.removeValue(forKey: key)
                    }
                    if let pageTicket {
                        if !current.hasSamePageCacheAccess(as: state) {
                            _ = await pageCache?.finish(pageTicket)
                        } else if http.method == .get, response.finalURL == http.url, PageCache.permits(response),
                           result.image.headers.isEmpty, result.image.url.scheme == "https",
                           result.image.url.query == nil, result.image.url.fragment == nil,
                           result.image.url.user == nil, result.image.url.password == nil {
                            await pageCache?.save(CachedImagePage(url: result.image.url, resolvedAt: result.image.resolvedAt), ticket: pageTicket)
                        } else {
                            await pageCache?.discard(pageTicket.key, ticket: pageTicket)
                        }
                    }
                    try await sessions.checkNetwork(request.scope)
                    return BackgroundImageResolution(image: result.image)
                } catch let error as AppError {
                    if error == .unsupportedContent, kind == .json {
                        if htmlOnly.count >= 16 { htmlOnly.removeAll() }
                        htmlOnly.insert(key)
                        await ReaderLog.record(.imageAPIFallback, request: http.id, pageIndex: request.page.index.value, phase: "showpageUnsupportedToHTML", failureKind: "unsupportedContent")
                    }
                    if error == .parseMismatch, kind == .json { throw ImagePageFailure(stage: .api) }
                    if error == .parseMismatch, kind == .html {
                        await logReaderParseFailure(request: http.id, phase: "singlePage", issue: ReaderParseIssue("htmlBeforeImageParse"),
                            pageIndex: request.page.index.value)
                    }
                    action = try flow.recover(from: error)
                }
            }
        } catch {
            if let pageTicket { _ = await pageCache?.finish(pageTicket) }
            if pendingSources[source] == ticket {
                pendingSources.removeValue(forKey: source)
                if request.reason != .retryDownloadSource || !PageDownloadRetry.isTransient(error) {
                    pageSources.removeValue(forKey: source)
                    sourceOrder.removeAll { $0 == source }
                }
            }
            if latest[key] == ticket {
                // A transient error while asking for a new node must not lose the
                // last valid key for this exact page. A successful replacement
                // supersedes it, even when the replacement has no reload key.
                let preserve = request.reason == .retryDownloadSource && previous?.resolvedImage(for: request) != nil
                    && PageDownloadRetry.isTransient(error)
                if !preserve { contexts.removeValue(forKey: key) }
                latest.removeValue(forKey: key)
            }
            throw error
        }
    }
}
