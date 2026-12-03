import Foundation
import XCTest
import ErosCore
import ErosServices
import ErosNetworking

private actor RoutedDetailRepository: GalleryRepository {
    let failure: AppError?
    let hasMetadata: Bool
    private var holdsMetadata: Bool
    private(set) var detailSites: [Site] = []
    private(set) var previewSites: [Site] = []
    private(set) var metadataScopes: [SessionScope] = []
    private var waitingMetadata: CheckedContinuation<Void, Never>?

    init(failure: AppError? = nil, hasMetadata: Bool = false, holdsMetadata: Bool = false) {
        self.failure = failure
        self.hasMetadata = hasMetadata
        self.holdsMetadata = holdsMetadata
    }
    func list(request: GalleryListRequest) throws -> PagedResult<GallerySummary> { throw AppError.notFound }
    func readerPages(request: ReaderPagesRequest) throws -> PagedResult<ReaderPage> { throw AppError.notFound }

    func detail(request: GalleryRequest) throws -> GalleryDetail {
        detailSites.append(request.scope.storage.site)
        if let failure { throw failure }
        let summary = try GallerySummary(reference: request.reference, title: "Synthetic detail")
        let info = GalleryInfoMetadata(language: request.scope.storage.site == .eh ? "Japanese" : "English",
            favoriteCount: try NonnegativeCount(7))
        return GalleryDetail(summary: summary, infoMetadata: info)
    }

    func unavailableSummary(request: GalleryRequest) async throws -> GallerySummary? {
        metadataScopes.append(request.scope)
        if holdsMetadata { await withCheckedContinuation { waitingMetadata = $0 } }
        guard hasMetadata else { return nil }
        return try GallerySummary(reference: request.reference, title: "Read-only metadata")
    }

    var hasPendingMetadata: Bool { waitingMetadata != nil }

    func finishMetadata() {
        holdsMetadata = false
        waitingMetadata?.resume()
        waitingMetadata = nil
    }

    func thumbnails(request: ReaderPagesRequest) throws -> PagedResult<GalleryThumbnail> {
        previewSites.append(request.context.scope.storage.site)
        return try PagedResult(items: [], context: request.context)
    }
}

private actor ClipboardImageTransport: HTTPTransport {
    let responses: [Site: Result<String, AppError>]
    private(set) var requests: [HTTPRequest] = []

    init(_ responses: [Site: Result<String, AppError>] = [:]) { self.responses = responses }

    func send(request: HTTPRequest) throws -> HTTPResponse {
        requests.append(request)
        let html = try (responses[request.scope.storage.site] ?? .failure(.notFound)).get()
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: 200,
            headers: ["Content-Type": "text/html"], body: Data(html.utf8), finalURL: request.url)
    }
}

private func clipboardSource(site: Site, origin: SessionScope, transport: ClipboardImageTransport) throws -> ExternalLinkResolver.ReadSource {
    let scope = SessionScope(storage: StorageScope(accountID: origin.storage.accountID, site: site),
                             generation: try origin.advanced().generation)
    let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
    return ExternalLinkResolver.ReadSource(resolver: ExternalLinkResolver(client: HTTPClient(transport: transport), sessions: sessions),
                                           scope: scope)
}

private func preferredTestSource(_ request: GalleryRequest, repository: any GalleryRepository) throws -> GalleryDetailReadSource {
    let eh = SessionScope(storage: StorageScope(accountID: request.scope.storage.accountID, site: .eh), generation: 2)
    let ref = GalleryReference(key: GalleryKey(site: .eh, galleryID: request.reference.key.galleryID),
                               token: request.reference.token)
    return GalleryDetailReadSource(request: try GalleryRequest(reference: ref, scope: eh), repository: repository)
}

@MainActor final class GalleryDetailRouterTests: XCTestCase {
    private func makeInput(_ site: Site) throws -> (SessionScope, GalleryReference, MutableSessionProvider) {
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: site), generation: 1)
        let reference = GalleryReference(key: GalleryKey(site: site, galleryID: try GalleryID(41)),
                                         token: try SensitiveText("0a1234b567"))
        return (scope, reference, MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated)))
    }

    func testActiveGalleryHostsUseTheCurrentIdentityAndExistingDetailRouter() async throws {
        for (activeSite, prefersEH) in [(Site.eh, false), (.ex, false), (.ex, true)] {
            let (scope, reference, sessions) = try makeInput(activeSite)
            let eh = RoutedDetailRepository(), ex = RoutedDetailRepository()
            let transport = ClipboardImageTransport()
            let resolver = ExternalLinkResolver(client: HTTPClient(transport: transport), sessions: sessions)
            let router = GalleryDetailRouter(sessions: sessions) { request in
                if prefersEH { return try preferredTestSource(request, repository: eh) }
                return nil
            }
            for host in ["e-hentai.org", "exhentai.org"] {
                let target = try ExternalLinkParser.parse("https://\(host)/g/41/0a1234b567/")
                let request = try await resolver.resolveActiveDetail(target, scope: scope, preferredEH: {
                    XCTFail("Gallery links require no image read lease")
                    return nil
                }, sourceSite: { _ in
                    XCTFail("Gallery links require no alternate authorization")
                    return nil
                })
                XCTAssertEqual(request.reference, reference)
                XCTAssertEqual(request.scope, scope)
                let model = GalleryDetailViewModel(repository: activeSite == .eh ? eh : ex, router: router)
                await model.load(reference: request.reference, scope: request.scope)
                XCTAssertEqual(model.detail?.summary.reference, reference)
                XCTAssertEqual(model.context?.scope, scope)
                XCTAssertEqual(model.detailSite, prefersEH ? .eh : activeSite)
            }
            let requests = await transport.requests
            XCTAssertTrue(requests.isEmpty)
        }
    }

    func testActiveImageUsesPreferredThenCurrentThenUntriedSourceWithGalleryToken() async throws {
        let html = "<a href='/g/41/0a1234b567/'>Gallery</a>"
        let cases: [(Site, String, Bool, [Site: Result<String, AppError>], [Site])] = [
            (.eh, "e-hentai.org", false, [.eh: .success(html)], [.eh]),
            (.eh, "exhentai.org", false, [.eh: .success(html)], [.eh]),
            (.eh, "exhentai.org", false, [.eh: .success("<a href='/g/44/0a1234b567/'>Other</a>"), .ex: .success(html)], [.eh, .ex]),
            (.ex, "e-hentai.org", false, [.ex: .success(html)], [.ex]),
            (.ex, "e-hentai.org", false, [.ex: .failure(.notFound), .eh: .success(html)], [.ex, .eh]),
            (.ex, "exhentai.org", true, [.eh: .success(html)], [.eh]),
            (.ex, "e-hentai.org", true, [.eh: .failure(.notFound), .ex: .success(html)], [.eh, .ex])
        ]
        for (site, host, preferred, responses, order) in cases {
            let (scope, reference, sessions) = try makeInput(site)
            let transport = ClipboardImageTransport(responses)
            let resolver = ExternalLinkResolver(client: HTTPClient(transport: transport), sessions: sessions)
            let target = try ExternalLinkParser.parse("https://\(host)/s/012345abcd/41-3")
            let request = try await resolver.resolveActiveDetail(target, scope: scope, preferredEH: {
                preferred ? try clipboardSource(site: .eh, origin: scope, transport: transport) : nil
            }, sourceSite: { site in
                try clipboardSource(site: site, origin: scope, transport: transport)
            })
            XCTAssertEqual(request.reference, reference)
            XCTAssertEqual(request.scope, scope)
            let requests = await transport.requests
            XCTAssertEqual(requests.map { $0.scope.storage.site }, order)
            XCTAssertTrue(requests.allSatisfy {
                $0.scope.storage.accountID == scope.storage.accountID && $0.method == .get && $0.body == nil &&
                $0.url.path == "/s/012345abcd/41-3"
            })
        }
    }

    func testActiveImageRejectsUnprovenSourceAndDoesNotSwitchOnServerFailure() async throws {
        let (scope, _, sessions) = try makeInput(.ex)
        let target = try ExternalLinkParser.parse("https://e-hentai.org/s/012345abcd/41-3")
        let transport = ClipboardImageTransport([.eh: .failure(.httpStatus(503))])
        let resolver = ExternalLinkResolver(client: HTTPClient(transport: transport), sessions: sessions)
        do {
            _ = try await resolver.resolveActiveDetail(target, scope: scope, preferredEH: {
                try clipboardSource(site: .eh, origin: scope, transport: transport)
            }, sourceSite: { _ in
                XCTFail("No extra authorization on transient transport failures")
                return nil
            })
            XCTFail("A server failure should be recoverable from the originating screen")
        } catch AppError.httpStatus(503) {}
        let attempted = await transport.requests
        XCTAssertEqual(attempted.map { $0.scope.storage.site }, [.eh])

        let missing = ClipboardImageTransport([.eh: .success("<a href='/g/42/0a1234b567/'>Wrong gallery</a>")])
        let fallback = ExternalLinkResolver(client: HTTPClient(transport: missing), sessions: sessions)
        do {
            _ = try await fallback.resolveActiveDetail(target, scope: scope, preferredEH: {
                try clipboardSource(site: .eh, origin: scope, transport: missing)
            }, sourceSite: { _ in
                XCTFail("The source site must not be probed again")
                return nil
            })
            XCTFail("An image key alone cannot mint a gallery reference")
        } catch AppError.notFound {}
        let fallbackAttempts = await missing.requests
        XCTAssertEqual(fallbackAttempts.map { $0.scope.storage.site }, [.eh, .ex])
    }

    func testActiveGalleryRejectsOfflineScopeAndImageRejectsALeaseForAnotherOwner() async throws {
        let (scope, _, sessions) = try makeInput(.ex)
        let (other, _, _) = try makeInput(.eh)
        let transport = ClipboardImageTransport()
        let resolver = ExternalLinkResolver(client: HTTPClient(transport: transport), sessions: sessions)
        do {
            let image = try ExternalLinkParser.parse("https://e-hentai.org/s/012345abcd/41-3")
            _ = try await resolver.resolveActiveDetail(image, scope: scope, preferredEH: {
                try clipboardSource(site: .eh, origin: other, transport: transport)
            }, sourceSite: { _ in nil })
            XCTFail("A foreign owner's read lease must be rejected")
        } catch AppError.scopeMismatch {}

        await sessions.update(SessionState(scope: scope, authentication: .needsVerification, permitsNetwork: false))
        do {
            let gallery = try ExternalLinkParser.parse("https://e-hentai.org/g/41/0a1234b567/")
            _ = try await resolver.resolveActiveDetail(gallery, scope: scope, preferredEH: { nil }, sourceSite: { _ in nil })
            XCTFail("An offline session must not produce a network detail")
        } catch AppError.authenticationRequired {}
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testFallbackImageDoesNotSendFromAnOfflineReadLease() async throws {
        let (origin, _, sessions) = try makeInput(.eh)
        let fallback = SessionScope(storage: StorageScope(accountID: origin.storage.accountID, site: .ex), generation: 2)
        let fallbackSessions = MutableSessionProvider(SessionState(scope: fallback,
            authentication: .needsVerification, permitsNetwork: false))
        let transport = ClipboardImageTransport([.eh: .failure(.notFound)])
        let client = HTTPClient(transport: transport)
        let resolver = ExternalLinkResolver(client: client, sessions: sessions)
        let target = try ExternalLinkParser.parse("https://exhentai.org/s/012345abcd/41-3")

        do {
            _ = try await resolver.resolveActiveDetail(target, scope: origin, preferredEH: { nil }, sourceSite: { site in
                XCTAssertEqual(site, .ex)
                return ExternalLinkResolver.ReadSource(resolver: ExternalLinkResolver(client: client, sessions: fallbackSessions),
                    scope: fallback)
            })
            XCTFail("A read lease without network access must not send the fallback request")
        } catch AppError.authenticationRequired {}
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.scope.storage.site }, [.eh])
    }

    func testEHPreferredForDetailsAndPreviewsWhilePresentationUsesEX() async throws {
        let (scope, reference, sessions) = try makeInput(.ex)
        let eh = RoutedDetailRepository(), ex = RoutedDetailRepository()
        let router = GalleryDetailRouter(sessions: sessions) { request in
            try preferredTestSource(request, repository: eh)
        }
        let model = GalleryDetailViewModel(repository: ex, router: router)
        await model.load(reference: reference, scope: scope)
        XCTAssertEqual(model.detailSite, .eh)
        XCTAssertEqual(model.detail?.summary.reference, reference)
        XCTAssertEqual(model.detail?.infoMetadata?.language, "Japanese")
        XCTAssertEqual(model.detail?.infoMetadata?.favoriteCount?.value, 7)
        XCTAssertEqual(model.context?.scope, scope)
        let ehRequests = await eh.detailSites, ehPreviews = await eh.previewSites, exRequests = await ex.detailSites
        XCTAssertEqual(ehRequests, [.eh])
        XCTAssertEqual(ehPreviews, [.eh])
        XCTAssertTrue(exRequests.isEmpty)
    }

    func testFallbackRemembersGalleryUnavailableOnEHForThisEXSession() async throws {
        let (scope, reference, sessions) = try makeInput(.ex)
        let eh = RoutedDetailRepository(failure: .notFound), ex = RoutedDetailRepository()
        let router = GalleryDetailRouter(sessions: sessions) { request in
            try preferredTestSource(request, repository: eh)
        }
        let model = GalleryDetailViewModel(repository: ex, router: router)
        await model.load(reference: reference, scope: scope)
        XCTAssertEqual(model.detailSite, .ex)
        XCTAssertEqual(model.detail?.infoMetadata?.language, "English")
        await model.load(reference: reference, scope: scope)
        let ehRequests = await eh.detailSites, exRequests = await ex.detailSites, exPreviews = await ex.previewSites
        XCTAssertEqual(ehRequests, [.eh])
        XCTAssertEqual(exRequests, [.ex, .ex])
        XCTAssertEqual(exPreviews, [.ex, .ex])
    }

    func testTemporaryEHSiteNoticesUseEXWithoutRememberingGalleryAsEXOnly() async throws {
        for issue in [GallerySiteIssue.contentWarning, .emptyResponse, .ipRestricted, .browserChallenge, .serverError] {
            let (scope, reference, sessions) = try makeInput(.ex)
            let eh = RoutedDetailRepository(failure: .gallerySite(issue)), ex = RoutedDetailRepository()
            let router = GalleryDetailRouter(sessions: sessions) { request in
                try preferredTestSource(request, repository: eh)
            }
            let model = GalleryDetailViewModel(repository: ex, router: router)
            await model.load(reference: reference, scope: scope)
            XCTAssertEqual(model.detailSite, .ex)
            XCTAssertNil(model.error)
            await model.load(reference: reference, scope: scope)
            let ehRequests = await eh.detailSites, exRequests = await ex.detailSites
            XCTAssertEqual(ehRequests, [.eh, .eh])
            XCTAssertEqual(exRequests, [.ex, .ex])
        }
    }

    func testUnclassifiedFailureAndQuotaLeaveTheOriginalSiteErrorVisible() async throws {
        let (scope, reference, sessions) = try makeInput(.ex)
        for error in [AppError.parseMismatch, .unsupportedContent, .quotaExceeded, .rateLimited(retryAfter: 20)] {
            let eh = RoutedDetailRepository(failure: error), ex = RoutedDetailRepository()
            let router = GalleryDetailRouter(sessions: sessions) { request in
                try preferredTestSource(request, repository: eh)
            }
            let model = GalleryDetailViewModel(repository: ex, router: router)
            await model.load(reference: reference, scope: scope)
            XCTAssertEqual(model.error, error)
            let exRequests = await ex.detailSites
            XCTAssertTrue(exRequests.isEmpty)
        }
    }

    func testRemovalRetainsTheSpecificReasonAndFetchesOnlyOriginMetadata() async throws {
        let (scope, reference, sessions) = try makeInput(.ex)
        let eh = RoutedDetailRepository(failure: .gallerySite(.copyrightRestricted), hasMetadata: true)
        let ex = RoutedDetailRepository(failure: .httpStatus(404), hasMetadata: true)
        let router = GalleryDetailRouter(sessions: sessions) { request in
            try preferredTestSource(request, repository: eh)
        }
        let model = GalleryDetailViewModel(repository: ex, router: router)
        await model.load(reference: reference, scope: scope)
        XCTAssertNil(model.detail)
        XCTAssertEqual(model.error, .gallerySite(.copyrightRestricted))
        XCTAssertEqual(model.unavailableSummary?.title, "Read-only metadata")
        XCTAssertEqual(model.unavailableSummary?.reference, reference)
        let ehMetadata = await eh.metadataScopes, exMetadata = await ex.metadataScopes
        let ehPreviews = await eh.previewSites, exPreviews = await ex.previewSites
        XCTAssertEqual(ehMetadata, [])
        XCTAssertEqual(exMetadata, [scope])
        XCTAssertEqual(ehPreviews + exPreviews, [])
    }

    func testLeavingDetailDiscardsLateUnavailableSummary() async throws {
        let (scope, reference, _) = try makeInput(.eh)
        let repository = RoutedDetailRepository(failure: .gallerySite(.removed), hasMetadata: true, holdsMetadata: true)
        let model = GalleryDetailViewModel(repository: repository)
        let load = Task { await model.load(reference: reference, scope: scope) }
        for _ in 0..<200 {
            if await repository.hasPendingMetadata { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let started = await repository.hasPendingMetadata
        XCTAssertTrue(started)
        model.reset()
        await repository.finishMetadata()
        await load.value
        XCTAssertNil(model.unavailableSummary)
        XCTAssertNil(model.error)
    }

    func testTransportFailureDoesNotSwitchAndDisabledPreferenceUsesEX() async throws {
        let (scope, reference, sessions) = try makeInput(.ex)
        let eh = RoutedDetailRepository(failure: .transport(code: -1001)), ex = RoutedDetailRepository()
        let router = GalleryDetailRouter(sessions: sessions) { request in
            try preferredTestSource(request, repository: eh)
        }
        let model = GalleryDetailViewModel(repository: ex, router: router)
        await model.load(reference: reference, scope: scope)
        XCTAssertEqual(model.error, .transport(code: -1001))
        let exBeforeOptOut = await ex.detailSites
        XCTAssertTrue(exBeforeOptOut.isEmpty)
        let optedOut = GalleryDetailViewModel(repository: ex, router: GalleryDetailRouter(sessions: sessions) { _ in nil })
        await optedOut.load(reference: reference, scope: scope)
        XCTAssertEqual(optedOut.detailSite, .ex)
        let exRequests = await ex.detailSites
        XCTAssertEqual(exRequests, [.ex])
    }

    func testDirectEHAccessNeverAttemptsAnAlternateSite() async throws {
        let (scope, reference, sessions) = try makeInput(.eh)
        let eh = RoutedDetailRepository(failure: .notFound)
        let router = GalleryDetailRouter(sessions: sessions) { _ in
            XCTFail("Direct EH requests must stay on EH")
            return nil
        }
        let model = GalleryDetailViewModel(repository: eh, router: router)
        await model.load(reference: reference, scope: scope)
        XCTAssertEqual(model.error, .notFound)
        let requests = await eh.detailSites
        XCTAssertEqual(requests, [.eh])
    }
}
