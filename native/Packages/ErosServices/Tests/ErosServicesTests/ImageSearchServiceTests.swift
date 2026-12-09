import Foundation
import Testing
import ErosCore
import ErosNetworking
import ErosServices

private actor ImageSearchTestSession: SessionProvider {
    var scope: SessionScope
    init(_ scope: SessionScope) { self.scope = scope }
    func current() -> SessionState { SessionState(scope: scope, authentication: .authenticated) }
    func advance() throws { scope = try scope.advanced() }
}

private actor ImageSearchTestTransport: HTTPTransport {
    enum Outcome { case found, rejected, empty, mismatchedImage, authentication, rateLimited, timeout, stale }
    let outcome: Outcome
    let session: ImageSearchTestSession
    var methods: [HTTPMethod] = []
    init(_ outcome: Outcome, session: ImageSearchTestSession) {
        self.outcome = outcome
        self.session = session
    }

    func send(request: HTTPRequest) async throws -> HTTPResponse {
        methods.append(request.method)
        if request.method == .get {
            let html = """
                <div id='nb'></div><div class='ido'><div id='toppane'></div>
                <div id='searchbox'><form action='/'></form></div>
                <div><p>No hits found</p></div></div>
                """
            var canonical = try #require(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
            var items = try #require(canonical.queryItems).filter { $0.name != "inline_set" }
            if outcome == .mismatchedImage {
                let hash = try #require(items.firstIndex { $0.name == "f_shash" })
                items[hash].value = String(repeating: "b", count: 40)
            }
            canonical.queryItems = items
            let finalURL = try #require(canonical.url)
            return try HTTPResponse(requestID: request.id, scope: request.scope, status: 200,
                headers: ["Content-Type": "text/html"], body: Data(html.utf8), finalURL: finalURL)
        }
        let resultURL = "https://e-hentai.org/?f_shash=" + String(repeating: "a", count: 40) + "&fs_similar=on"
        let status: Int
        let headers: [String: String]
        switch outcome {
        case .found, .empty, .mismatchedImage, .stale:
            if outcome == .stale { try await session.advance() }
            status = 302
            headers = ["Location": resultURL]
        case .rejected:
            status = 307
            headers = ["Location": resultURL]
        case .authentication:
            status = 302
            headers = ["Location": "https://e-hentai.org/bounce_login.php"]
        case .rateLimited:
            status = 429
            headers = ["Retry-After": "5"]
        case .timeout:
            throw AppError.transport(code: -1001)
        }
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: status, headers: headers,
            body: Data(), finalURL: request.url)
    }
}

struct ImageSearchServiceTests {
    @Test func imageReceiptSupportsEmptyReadingWithoutAnotherUpload() async throws {
        let (service, repository, transport, scope) = setup(.empty)
        let result = try await service.search(jpeg(), scope: scope)
        let context = RequestContext(scope: scope, queryID: UUID())
        let request = try GalleryListRequest(query: GalleryQuery(), context: context, imageSearch: result)
        let first = try await repository.list(request: request)
        let refreshed = try await repository.list(request: request)
        #expect(first.items.isEmpty && refreshed.items.isEmpty)
        #expect(first.totalCount == .exact(0))
        #expect(await transport.methods == [.post, .get, .get])
    }

    @Test func imageReadRejectsARedirectThatChangesTheImage() async throws {
        let (service, repository, transport, scope) = setup(.mismatchedImage)
        let result = try await service.search(jpeg(), scope: scope)
        let context = RequestContext(scope: scope, queryID: UUID())
        let request = try GalleryListRequest(query: GalleryQuery(), context: context, imageSearch: result)
        await #expect(throws: AppError.accessDenied) { try await repository.list(request: request) }
        #expect(await transport.methods == [.post, .get])
    }

    @Test func noRetriesOnUnknownOrRejectedReceiptAndNeverReadsAfterScopeChange() async throws {
        for outcome in [ImageSearchTestTransport.Outcome.timeout, .rejected] {
            let (service, _, transport, scope) = setup(outcome)
            await #expect(throws: ImageSearchError.outcomeUnknown) { try await service.search(jpeg(), scope: scope) }
            #expect(await transport.methods == [.post])
        }
        let (stale, _, staleTransport, staleScope) = setup(.stale)
        await #expect(throws: AppError.staleSession) { try await stale.search(jpeg(), scope: staleScope) }
        #expect(await staleTransport.methods == [.post])
        let (authentication, _, authTransport, scope) = setup(.authentication)
        await #expect(throws: AppError.authenticationRequired) { try await authentication.search(jpeg(), scope: scope) }
        #expect(await authTransport.methods == [.post])
        let (limited, _, limitedTransport, limitedScope) = setup(.rateLimited)
        await #expect(throws: AppError.rateLimited(retryAfter: 5)) { try await limited.search(jpeg(), scope: limitedScope) }
        #expect(await limitedTransport.methods == [.post])
    }

    @Test func refusesUnsupportedAndOversizeInputsBeforeNetworking() {
        #expect(throws: ImageSearchError.unsupportedFormat) { try ImageSearchUpload(bytes: Data("HEIC".utf8)) }
        #expect(throws: ImageSearchError.tooLarge) {
            try ImageSearchUpload(bytes: Data(count: ImageSearchUpload.maximumBytes + 1))
        }
    }

    private func jpeg() throws -> ImageSearchUpload {
        try ImageSearchUpload(bytes: Data([0xff, 0xd8, 0xff, 0x11, 0xff, 0xd9]))
    }

    private func setup(_ outcome: ImageSearchTestTransport.Outcome)
        -> (ImageSearchService, LiveGalleryRepository, ImageSearchTestTransport, SessionScope) {
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let session = ImageSearchTestSession(scope)
        let transport = ImageSearchTestTransport(outcome, session: session)
        let uploadClient = HTTPClient(transport: transport, policy: NetworkPolicy(allowImageSearchUpload: true))
        let reader = LiveGalleryRepository(client: HTTPClient(transport: transport), sessions: session)
        return (ImageSearchService(client: uploadClient, sessions: session), reader, transport, scope)
    }
}
