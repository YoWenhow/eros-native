import Synchronization
import Foundation
import Testing
import ErosCore
import ErosNetworking
@testable import ErosPersistence
@testable import ErosServices
import F21ArchiveExtraction

private actor F20PostGate {
    private var started = false
    private var onStart: CheckedContinuation<Void, Never>?
    private var onRelease: CheckedContinuation<Void, Never>?
    func pause() async {
        started = true
        onStart?.resume(); onStart = nil
        await withCheckedContinuation { onRelease = $0 }
    }
    func waitForPost() async {
        if started { return }
        await withCheckedContinuation { onStart = $0 }
    }
    var isPaused: Bool { onRelease != nil }
    func release() { onRelease?.resume(); onRelease = nil }
}

private actor F20CreateWire: HTTPTransport {
    enum Result: Sendable { case locator, unknown, transportFailure }
    var result: Result
    private var price: String?
    private var path = "synthetic"
    func show(_ price: String, result: Result = .locator, path: String = "current") {
        self.price = price
        self.result = result
        self.path = path
    }
    let changePriceAfterFirstRead: Bool
    let disableOfferAfterFirstRead: Bool
    let postGate: F20PostGate?
    var display = false
    func selectDisplay() { display = true }
    private var quoteReads = 0
    private var posts = 0

    init(result: Result = .locator, changePriceAfterFirstRead: Bool = false, postGate: F20PostGate? = nil,
         disableOfferAfterFirstRead: Bool = false) {
        self.result = result
        self.changePriceAfterFirstRead = changePriceAfterFirstRead
        self.postGate = postGate
        self.disableOfferAfterFirstRead = disableOfferAfterFirstRead
    }
    func send(request: HTTPRequest) async throws -> HTTPResponse {
        let body: String
        if request.method == .get {
            quoteReads += 1
            let amount = changePriceAfterFirstRead && quoteReads > 1 ? 25 : 23
            let label = price ?? "\(amount) GP"
            let disabled = disableOfferAfterFirstRead && quoteReads > 1 ? " disabled" : ""
            let action = request.url.absoluteString.replacingOccurrences(of: "&", with: "&amp;")
            body = """
            <html><body><div id='db'><div><div>Download Cost: <strong>\(label)</strong></div>
            <form method='post' action='\(action)'><input type='hidden' name='dltype' value='\(display ? "res" : "org")'>
            <div><input type='submit' name='dlcheck' value='Download \(display ? "Resample" : "Original") Archive'\(disabled)></div></form>
            <p>Estimated Size: <strong>1 MiB</strong></p></div></div></body></html>
            """
        } else {
            posts += 1
            if let postGate { await postGate.pause() }
            switch result {
            case .locator:
                let gallery = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "gid" })?.value ?? "42"
                let peer = "https://abcdefghijklmnopqrst.hath.network/archive/\(gallery)/0123456789012345678901234567890123456789/\(path)/2"
                body = """
                <html><body><div id='db'><p>Locating archive server and preparing file for download...</p>
                <p>(this can take several minutes)</p>
                <p id='continue'>(<a href='\(peer)'>Click here if your browser does not continue automatically</a>)</p>
                <script>function go() { document.location = "\(peer)"; } setTimeout('go()', 1);</script>
                </div></body></html>
                """
            case .unknown: body = "<html><body><div id='db'><p>Unrecognized result</p></div></body></html>"
            case .transportFailure: throw AppError.transport(code:-1)
            }
        }
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: 200,
                                headers: ["Content-Type": "text/html"], body: Data(body.utf8), finalURL: request.url)
    }
    func counts() -> (Int, Int) { (quoteReads, posts) }
}

private actor F20Peer {
    let ready: Bool
    let status: Int
    private var nextFailure: AppError?
    func failOnce(_ error: AppError) { nextFailure = error }
    private var requests = 0
    init(ready: Bool, status: Int = 200) { self.ready = ready; self.status = status }
    func send(_ request: HTTPRequest) throws -> HTTPResponse {
        requests += 1
        if let error = nextFailure { nextFailure = nil; throw error }
        let body = ready
            ? "<html><body><div id='db'><p>The file was successfully prepared, and is ready for download. <a href='?start=1'>Click Here To Start Downloading</a></p></div></body></html>"
            : "<html><body><div id='db'><p>Still preparing</p></div></body></html>"
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: status,
                                headers: ["Content-Type": "text/html"], body: Data(body.utf8), finalURL: request.url)
    }
    func count() -> Int { requests }
}

private actor F20FailingCapabilities: ArchivePreparationCapabilityStore {
    func load(for operation: ArchiveOperation) -> ArchivePreparationAddress? { nil }
    func save(_ address: ArchivePreparationAddress, for operation: ArchiveOperation) throws {
        throw ArchivePreparationCapabilityError.keychain(-1)
    }
    func remove(for operation: ArchiveOperation) {}
}

private actor F20SwitchingCapabilities: ArchivePreparationCapabilityStore {
    let base: MemoryArchivePreparationCapabilityStore
    let sessions: MutableSessionProvider
    let scope: SessionScope
    init(base: MemoryArchivePreparationCapabilityStore, sessions: MutableSessionProvider, scope: SessionScope) {
        self.base=base;self.sessions=sessions;self.scope=scope
    }
    func load(for operation: ArchiveOperation) async throws -> ArchivePreparationAddress? {
        try await base.load(for: operation)
    }
    func save(_ address: ArchivePreparationAddress, for operation: ArchiveOperation) async throws {
        try await base.save(address, for: operation)
        await sessions.update(SessionState(scope: try scope.advanced(), authentication: .authenticated))
    }
    func remove(for operation: ArchiveOperation) async throws { try await base.remove(for: operation) }
}

private actor F21TransferGate {
    private var attempts = 0
    private var entered = false
    private var onEnter: CheckedContinuation<Void, Never>?
    func waitForFirstTransfer() async {
        if entered { return }
        await withCheckedContinuation { onEnter = $0 }
    }
    func fetch(stage: URL, fixture: URL) async throws -> URL {
        attempts += 1
        if attempts == 1 {
            entered = true; onEnter?.resume(); onEnter = nil
            try await Task.sleep(for: .seconds(60))
        }
        let destination = stage.appendingPathComponent("received.zip")
        try FileManager.default.copyItem(at: fixture, to: destination)
        return destination
    }
}

private actor HeldArchiveTransfers {
    private(set) var started: Set<UUID> = []
    private var waiting: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var open = false

    func fetch(stage: URL, fixture: URL) async throws -> URL {
        let id = try #require(UUID(uuidString: stage.lastPathComponent))
        started.insert(id)
        if !open { try await withCheckedThrowingContinuation { waiting[id] = $0 } }
        try Task.checkCancellation()
        let destination = stage.appendingPathComponent("received.zip")
        try FileManager.default.copyItem(at: fixture, to: destination)
        return destination
    }

    func fail(_ id: UUID) {
        waiting.removeValue(forKey: id)?.resume(throwing: ArchiveFileTransportError.unexpectedStatus(404))
    }

    func releaseAll() {
        open = true
        let remaining = waiting.values
        waiting.removeAll()
        for continuation in remaining { continuation.resume() }
    }
}

private struct F21NoopGalleryRepository: GalleryRepository {
    func list(request: GalleryListRequest) async throws -> PagedResult<GallerySummary> { throw AppError.notFound }
    func detail(request: GalleryRequest) async throws -> GalleryDetail { throw AppError.notFound }
    func readerPages(request: ReaderPagesRequest) async throws -> PagedResult<ReaderPage> { throw AppError.notFound }
}

struct ArchiveOperationServiceTests {
    private let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)
    private var policy: NetworkPolicy {
        NetworkPolicy(parsing: ParsingPolicy(ehHost: "eh.example.invalid", exHost: "ex.example.invalid"), allowArchiveWrite: true)
    }
    private func request(gallery: Int64 = 42) throws -> GalleryRequest {
        try GalleryRequest(reference: GalleryReference(key: GalleryKey(site: .ex, galleryID: GalleryID(gallery)),
                                                        token: SensitiveText("synthetic")), scope: scope)
    }
    private func storeURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("F20-" + UUID().uuidString).appendingPathComponent("operations.sqlite")
    }
    private func service(store: ArchiveOperationStore, wire: F20CreateWire, peer: F20Peer,
                         sessions: MutableSessionProvider,
                         capabilities: any ArchivePreparationCapabilityStore = MemoryArchivePreparationCapabilityStore(),
                         database: SQLiteDatabase? = nil, installer: ArchiveFileInstaller? = nil,
                         archiveFileHop: (@Sendable (PreparedArchive,URL) async throws -> URL)? = nil) -> ArchiveOperationService {
        let client = HTTPClient(transport: wire, policy: policy)
        return ArchiveOperationService(store: store, quoteReader: ArchiveQuoteService(client: client, sessions: sessions),
                                       client: client, sessions: sessions, capabilities: capabilities,
                                       peerHop: { request in try await peer.send(request) },
                                       database:database,installer:installer,archiveFileHop:archiveFileHop)
    }

    @Test func oneExplicitPostThenReady() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(), peer = F20Peer(ready: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let operation = try await service(store: store, wire: wire, peer: peer, sessions: sessions).create(confirmed: offer, request: request())
        #expect(operation.state == .ready && operation.purchaseAttempted && operation.downloadJobID == nil)
        #expect(operation.lastConfirmedCreationStep == nil)
        let counts = await wire.counts(), peerCount = await peer.count()
        #expect(counts.1 == 1 && peerCount == 1)
        let second = service(store: store, wire: wire, peer: peer, sessions: sessions)
        await #expect(throws: ArchiveContractError.invalidTransition) { _ = try await second.create(confirmed: offer, request: request()) }
        #expect(await wire.counts().1 == 1)
    }

    @Test(arguments: ["27 GP", "Free!", "0 GP"])
    func newActionAfterUnknownUsesOnlyTheNewOffer(_ price: String) async throws {
        let url = storeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let wire = F20CreateWire(result: .transportFailure), peer = F20Peer(ready: true)
        let store = try ArchiveOperationStore(url: url)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let request = try request()
        let old = try #require(await reader.read(request).first)
        let first = service(store: store, wire: wire, peer: peer, sessions: sessions)
        await #expect(throws: AppError.transport(code: -1)) { _ = try await first.create(confirmed: old, request: request) }
        let restarted = service(store: try ArchiveOperationStore(url: url), wire: wire, peer: peer, sessions: sessions)
        let previous = try #require(await restarted.status(request: request, variant: .original))
        #expect(previous.state == .creationUnknown && previous.acceptsNewOffer)
        await wire.show(price)
        let offer = try #require(await reader.read(request).first)
        #expect(offer.quote.price.isFree == (price != "27 GP"))
        #expect(await wire.counts().1 == 1)
        await #expect(throws: ArchiveContractError.invalidTransition) {
            _ = try await restarted.create(confirmed: offer, request: request)
        }
        let ready = try await restarted.create(confirmed: offer, request: request, replacing: previous)
        #expect(ready.id != previous.id && ready.state == .ready)
        await #expect(throws: ArchiveContractError.invalidTransition) {
            _ = try await first.create(confirmed: offer, request: request, replacing: previous)
        }
        #expect(await wire.counts().1 == 2)
        #expect(await peer.count() == 1)
    }

    @Test func currentFreeAddressWinsWithoutChangingACompletedDownload() async throws {
        let url = storeURL(), root = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let wire = F20CreateWire(), peer = F20Peer(ready: true)
        await wire.selectDisplay()
        let store = try ArchiveOperationStore(url: url), capabilities = MemoryArchivePreparationCapabilityStore()
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let database = try await SQLiteDatabase.open(url: root.appendingPathComponent("library.sqlite"))
        let installer = ArchiveFileInstaller(libraryRoot: root) { _ in }
        let fixture = try #require(Bundle.module.url(forResource:"one-page",withExtension:"zip",subdirectory:"Fixtures"))
        let live = service(store: store, wire: wire, peer: peer, sessions: sessions, capabilities: capabilities,
            database: database, installer: installer, archiveFileHop: { prepared, stage in
                try ArchiveFileTransport.checkLink(prepared)
                #expect(prepared.downloadURL.path.hasSuffix("/newReceipt/2"))
                let file = stage.appendingPathComponent("received.zip")
                try FileManager.default.copyItem(at: fixture, to: file)
                return file
            })
        let request = try request()
        let summary = try GallerySummary(reference: request.reference, title: "Synthetic", pageCount: NonnegativeCount(1))
        let old = try #require(await reader.read(request).first)
        let initial = try await live.create(confirmed: old, request: request)
        #expect(initial.state == .ready)
        await wire.show("Free!", path: "newReceipt")
        let free = try #require(await reader.read(request).first)
        let fresh = try await live.create(confirmed: free, request: request, replacing: initial)
        #expect(fresh.id != initial.id && fresh.state == .ready)
        #expect(try await capabilities.load(for: initial) == nil)
        await #expect(throws: ArchiveContractError.invalidTransition) {
            _ = try await live.enqueueDownloadResult(request: request, summary: summary, variant: .display,
                                                      expectedOperationID: initial.id)
        }
        let done = try await live.download(request: request, summary: summary, variant: .display)
        let job = try #require(await database.archiveDownload(key: done.contentKey))
        #expect(done.state == .completed && done.downloadJobID == job.job.id)
        await wire.show("28 GP")
        let paid = try #require(await reader.read(request).first)
        await #expect(throws: ArchiveContractError.invalidTransition) {
            _ = try await live.create(confirmed: paid, request: request, replacing: done)
        }
        let same = try #require(await database.archiveDownload(key: done.contentKey))
        #expect(same.job.id == job.job.id && same.job.generation == job.job.generation && same.job.state == .completed)
        #expect(await wire.counts().1 == 2)
    }

    @Test func repricedFreeOrUnknownCannotPostOrDisplaceHistory() async throws {
        let url = storeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let wire = F20CreateWire(result: .unknown), peer = F20Peer(ready: true)
        let store = try ArchiveOperationStore(url: url)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let live = service(store: store, wire: wire, peer: peer, sessions: sessions)
        let request = try request()
        let paid = try #require(await reader.read(request).first)
        await #expect(throws: AppError.parseMismatch) { _ = try await live.create(confirmed: paid, request: request) }
        let old = try #require(await live.status(request: request, variant: .original))
        await wire.show("Free!")
        let free = try #require(await reader.read(request).first)
        await wire.show("27 GP")
        await #expect(throws: ArchiveContractError.quoteChanged) {
            _ = try await live.create(confirmed: free, request: request, replacing: old)
        }
        await wire.show("?")
        let unknown = try #require(await reader.read(request).first)
        #expect(!unknown.quote.price.isFree && !unknown.quote.price.isKnown)
        await #expect(throws: ArchiveContractError.unknownPrice) {
            _ = try await live.create(confirmed: unknown, request: request, replacing: old)
        }
        #expect(try await store.operation(key: old.contentKey) == old)
        #expect(await wire.counts().1 == 1)
        #expect(await peer.count() == 0)
    }

    @Test func waitingRequiresStoppingBeforeANewExplicitAttemptAndAnotherFailureStaysUnknown() async throws {
        let url = storeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let wire = F20CreateWire(), peer = F20Peer(ready: false)
        let store = try ArchiveOperationStore(url: url)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let live = service(store: store, wire: wire, peer: peer, sessions: sessions)
        let request = try request()
        let quote = try #require(await reader.read(request).first)
        let waiting = try await live.create(confirmed: quote, request: request)
        await wire.show("Free!", result: .transportFailure)
        let free = try #require(await reader.read(request).first)
        await #expect(throws: ArchiveContractError.invalidTransition) {
            _ = try await live.create(confirmed: free, request: request, replacing: waiting)
        }
        let stopped = try await live.cancelLocalWait(request: request, variant: .original)
        await #expect(throws: AppError.transport(code: -1)) {
            _ = try await live.create(confirmed: free, request: request, replacing: stopped)
        }
        let latest = try #require(await live.status(request: request, variant: .original))
        #expect(latest.id != waiting.id && latest.state == .creationUnknown)
        await #expect(throws: ArchiveContractError.invalidTransition) {
            _ = try await live.create(confirmed: free, request: request, replacing: stopped)
        }
        #expect(await wire.counts().1 == 2)
    }

    @Test func cancellingAReplacementCannotStartAnotherRequestOrPublishALateReceipt() async throws {
        let url = storeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let wire = F20CreateWire(result: .unknown), peer = F20Peer(ready: true)
        let store = try ArchiveOperationStore(url: url)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let first = service(store: store, wire: wire, peer: peer, sessions: sessions)
        let request = try request()
        let price = try #require(await reader.read(request).first)
        await #expect(throws: AppError.parseMismatch) { _ = try await first.create(confirmed: price, request: request) }
        let old = try #require(await first.status(request: request, variant: .original))
        let gate = F20PostGate(), next = F20CreateWire(postGate: gate)
        let live = service(store: store, wire: next, peer: peer, sessions: sessions)
        let fresh = try #require(await reader.read(request).first)
        let task = Task { try await live.create(confirmed: fresh, request: request, replacing: old) }
        await gate.waitForPost()
        await #expect(throws: ArchiveContractError.invalidTransition) {
            _ = try await live.create(confirmed: fresh, request: request, replacing: old)
        }
        task.cancel()
        await gate.release()
        if case .success = await task.result { Issue.record("cancelled create published a receipt") }
        let current = try #require(await live.status(request: request, variant: .original))
        #expect(current.id != old.id && current.state == .creationUnknown)
        #expect(await next.counts().1 == 1)
        #expect(await peer.count() == 0)
    }

    @Test func changedQuoteNeverPostsAndCanBeReconfirmed() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ArchiveOperationStore(url: url)
        let wire = F20CreateWire(changePriceAfterFirstRead: true), peer = F20Peer(ready: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let operationService = service(store: store, wire: wire, peer: peer, sessions: sessions)
        let stale = try #require(await reader.read(request()).first)
        await #expect(throws: ArchiveContractError.quoteChanged) { _ = try await operationService.create(confirmed: stale, request: request()) }
        #expect(await wire.counts().1 == 0)
        #expect(try await operationService.status(request: request(), variant: .original) == nil)
        let updated = try #require(await reader.read(request()).first)
        let result = try await operationService.create(confirmed: updated, request: request())
        #expect(result.state == .ready)
        #expect(await wire.counts().1 == 1)
    }

    @Test func disabledArchiveAtConfirmationDoesNotStartACreate() async throws {
        let wire = F20CreateWire(disableOfferAfterFirstRead: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let url = storeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ArchiveOperationStore(url: url)
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let request = try request()
        let original = try #require(await reader.read(request).first)
        let operationService = service(store: store, wire: wire, peer: F20Peer(ready: true), sessions: sessions)

        await #expect(throws: ArchiveContractError.quoteChanged) {
            _ = try await operationService.create(confirmed: original, request: request)
        }
        let counts = await wire.counts()
        #expect(counts.0 == 2 && counts.1 == 0)
        let key = DownloadContentKey(account: scope.storage.accountID, gallery: request.reference.key.galleryID,
            sourceKind: .archive, variant: .original)
        #expect(try await store.operation(key: key) == nil)
        try await store.checkpointAndClose()
    }

    @Test func unknownCreateResultSurvivesRestartWithoutRepost() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(result: .unknown), peer = F20Peer(ready: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let first = service(store: store, wire: wire, peer: peer, sessions: sessions)
        await #expect(throws: AppError.parseMismatch) { _ = try await first.create(confirmed: offer, request: request()) }
        let journal = try #require(await first.status(request: request(), variant: .original))
        #expect(journal.state == .creationUnknown && journal.purchaseAttempted && journal.lastConfirmedCreationStep == .responseReceived)
        let reopened = try ArchiveOperationStore(url: url)
        let restored = service(store: reopened, wire: wire, peer: peer, sessions: sessions)
        #expect(try await restored.status(request: request(), variant: .original)?.state == .creationUnknown)
        await #expect(throws: ArchiveContractError.invalidTransition) { _ = try await restored.create(confirmed: offer, request: request()) }
        let counts = await wire.counts(), peerCount = await peer.count()
        #expect(counts.1 == 1 && peerCount == 0)
    }

    @Test func transportFailurePersistsOnlyTheLastConfirmedMilestone() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(result: .transportFailure), peer = F20Peer(ready: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let first = service(store: store, wire: wire, peer: peer, sessions: sessions)
        await #expect(throws: AppError.transport(code:-1)) { _ = try await first.create(confirmed: offer, request: request()) }
        let restored = service(store: try ArchiveOperationStore(url: url), wire: wire, peer: peer, sessions: sessions)
        let operation = try #require(await restored.status(request: request(), variant: .original))
        #expect(operation.state == .creationUnknown && operation.purchaseAttempted)
        #expect(operation.lastConfirmedCreationStep == .attemptRecorded)
        await #expect(throws: ArchiveContractError.invalidTransition) { _ = try await restored.create(confirmed: offer, request: request()) }
        #expect(await wire.counts().1 == 1)
    }

    @Test func waitingRecoveryPausesWithoutGuessingPeerAddress() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(), peer = F20Peer(ready: false)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let initial = try await service(store: store, wire: wire, peer: peer, sessions: sessions).create(confirmed: offer, request: request())
        #expect(initial.state == .waiting)
        let reopened = try ArchiveOperationStore(url: url)
        let restored = service(store: reopened, wire: wire, peer: peer, sessions: sessions)
        #expect(try await restored.status(request: request(), variant: .original)?.state == .paused)
        let counts = await wire.counts(), peerCount = await peer.count()
        #expect(counts.1 == 1 && peerCount == 1)
    }

    @Test func activeCreateIsNotMistakenForColdRecovery() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let gate = F20PostGate(), wire = F20CreateWire(postGate: gate), peer = F20Peer(ready: true)
        let store = try ArchiveOperationStore(url: url)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let operationService = service(store: store, wire: wire, peer: peer, sessions: sessions)
        let creation = Task { try await operationService.create(confirmed: offer, request: request()) }
        await gate.waitForPost()
        let inFlight = try #require(await operationService.status(request: request(), variant: .original))
        #expect(inFlight.state == .creating)
        await gate.release()
        #expect(try await creation.value.state == .ready)
    }

    @Test func localRecoveryRemainsVisibleWhenNetworkIsDisabled() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(), peer = F20Peer(ready: false)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let initial = try await service(store: store, wire: wire, peer: peer, sessions: sessions).create(confirmed: offer, request: request())
        #expect(initial.state == .waiting)
        await sessions.update(SessionState(scope: scope, authentication: .authenticated, permitsNetwork: false))
        let restored = service(store: try ArchiveOperationStore(url: url), wire: wire, peer: peer, sessions: sessions)
        #expect(try await restored.status(request: request(), variant: .original)?.state == .paused)
        #expect(await wire.counts().1 == 1)
    }

    @Test func verifiedReceiptRestoresWaitingWithoutAnotherPostOrPeerRequest() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let capabilities = MemoryArchivePreparationCapabilityStore()
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(), peer = F20Peer(ready: false)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let first = service(store: store, wire: wire, peer: peer, sessions: sessions, capabilities: capabilities)
        #expect(try await first.create(confirmed: offer, request: request()).state == .waiting)
        let restored = service(store: try ArchiveOperationStore(url: url), wire: wire, peer: peer,
                               sessions: sessions, capabilities: capabilities)
        #expect(try await restored.status(request: request(), variant: .original)?.state == .waiting)
        let counts = await wire.counts(), peerCount = await peer.count()
        #expect(counts.1 == 1 && peerCount == 1)
    }

    @Test func verifiedReadyStateRemainsReadyAfterColdStart() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let capabilities = MemoryArchivePreparationCapabilityStore()
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(), peer = F20Peer(ready: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let first = service(store: store, wire: wire, peer: peer, sessions: sessions, capabilities: capabilities)
        #expect(try await first.create(confirmed: offer, request: request()).state == .ready)
        let restored = service(store: try ArchiveOperationStore(url: url), wire: wire, peer: peer,
                               sessions: sessions, capabilities: capabilities)
        #expect(try await restored.status(request: request(), variant: .original)?.state == .ready)
        #expect(await peer.count() == 1)
    }

    @Test func durableReceiptBeforeWaitingTransitionRecoversTheSameOperation() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let capabilities = MemoryArchivePreparationCapabilityStore()
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(), peer = F20Peer(ready: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let initial = try ArchiveOperation(owner: scope.storage.accountID, gallery: GalleryID(42),
                                           variant: .original, addedAt: Date())
        _ = try await store.insert(initial)
        var creating = initial
        try creating.beginQuote(scope: scope)
        try creating.receiveQuote(offer.quote, scope: scope)
        try creating.authorizeCreation(confirmed: offer.quote, fresh: offer.quote, scope: scope, now: Date())
        try await store.replace(creating, expected: initial)
        let peerURL = try #require(URL(string: "https://abcdefghijklmnopqrst.hath.network/archive/42/0123456789012345678901234567890123456789/synthetic/2"))
        try await capabilities.save(ArchivePreparationAddress(url: peerURL, gallery: GalleryID(42)), for: creating)
        let restored = service(store: try ArchiveOperationStore(url: url), wire: wire, peer: peer,
                               sessions: sessions, capabilities: capabilities)
        let operation = try #require(await restored.status(request: request(), variant: .original))
        #expect(operation.id == initial.id && operation.state == .waiting && operation.purchaseAttempted)
        let counts = await wire.counts(), peerCount = await peer.count()
        #expect(counts.1 == 0 && peerCount == 0)
    }

    @Test func failedCapabilitySaveKeepsThePurchaseUncertainWithoutRepost() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(), peer = F20Peer(ready: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let first = service(store: store, wire: wire, peer: peer, sessions: sessions,
                            capabilities: F20FailingCapabilities())
        await #expect(throws: ArchivePreparationCapabilityError.keychain(-1)) {
            _ = try await first.create(confirmed: offer, request: request())
        }
        #expect(try await first.status(request: request(), variant: .original)?.state == .creationUnknown)
        #expect(try await first.status(request: request(), variant: .original)?.lastConfirmedCreationStep == .receiptVerified)
        await #expect(throws: ArchiveContractError.invalidTransition) {
            _ = try await first.create(confirmed: offer, request: request())
        }
        let counts = await wire.counts(), peerCount = await peer.count()
        #expect(counts.1 == 1 && peerCount == 0)
    }

    @Test func cancellingLocalWaitRemovesTheSavedCapability() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let capabilities = MemoryArchivePreparationCapabilityStore()
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(), peer = F20Peer(ready: false)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let first = service(store: store, wire: wire, peer: peer, sessions: sessions, capabilities: capabilities)
        let waiting = try await first.create(confirmed: offer, request: request())
        #expect(try await capabilities.load(for: waiting) != nil)
        let cancelled = try await first.cancelLocalWait(request: request(), variant: .original)
        #expect(cancelled.state == .cancelled && cancelled.purchaseAttempted)
        #expect(try await capabilities.load(for: cancelled) == nil)
        #expect(try await first.status(request: request(), variant: .original)?.state == .cancelled)
    }

    @Test func sessionChangeAfterCapabilitySaveCannotPublishOldAccountState() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let capabilities = MemoryArchivePreparationCapabilityStore()
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(), peer = F20Peer(ready: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let switching = F20SwitchingCapabilities(base: capabilities, sessions: sessions, scope: scope)
        let first = service(store: store, wire: wire, peer: peer, sessions: sessions, capabilities: switching)
        await #expect(throws: AppError.staleSession) { _ = try await first.create(confirmed: offer, request: request()) }
        #expect(await peer.count() == 0)
        let key=DownloadContentKey(account:scope.storage.accountID,gallery:try GalleryID(42),sourceKind:.archive,variant:.original)
        let uncertain=try #require(await store.operation(key:key))
        #expect(uncertain.state == .creationUnknown && uncertain.lastConfirmedCreationStep == .addressStored)
        await sessions.update(SessionState(scope: scope, authentication: .authenticated))
        let restored = service(store: try ArchiveOperationStore(url: url), wire: wire, peer: peer,
                               sessions: sessions, capabilities: capabilities)
        let waiting=try #require(await restored.status(request: request(), variant: .original))
        #expect(waiting.state == .waiting && waiting.lastConfirmedCreationStep == nil)
        #expect(await wire.counts().1 == 1)
    }

    @Test(arguments: [AppError.transport(code: -1001), .transport(code: -1005), .httpStatus(504)])
    func interruptedPreparationSurfacesOnceWithoutReposting(_ failure: AppError) async throws {
        let url = storeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(), peer = F20Peer(ready: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let req = try request()
        let offer = try #require(await reader.read(req).first)
        let worker = service(store: store, wire: wire, peer: peer, sessions: sessions)
        await peer.failOnce(failure)
        await #expect(throws: failure) { _ = try await worker.create(confirmed: offer, request: req) }
        let pending = try #require(await worker.status(request: req, variant: offer.variant))
        #expect(pending.state == .waiting && pending.purchaseAttempted && pending.downloadJobID == nil)
        #expect(pending.pollCount == 0)
        #expect(await peer.count() == 1)
        #expect(await wire.counts().1 == 1)
        await #expect(throws: ArchiveContractError.pollNotDue) {
            _ = try await worker.poll(request: req, variant: offer.variant, expectedOperationID: pending.id)
        }
        #expect(await peer.count() == 1)
        #expect(await wire.counts().1 == 1)
    }

    @Test func timedOutPreparationNeedsTheSameOperationAndExplicitRefresh() async throws {
        let url = storeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(), peer = F20Peer(ready: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let req = try request()
        let offer = try #require(await reader.read(req).first)
        var cards = ArchiveQuoteCards()
        cards.receive([offer], manual: false, operations: [:])
        let worker = service(store: store, wire: wire, peer: peer, sessions: sessions)
        await peer.failOnce(.transport(code: -1001))
        do {
            _ = try await worker.create(confirmed: offer, request: req)
            Issue.record("Preparation timeout was treated as success")
        } catch { cards.invalidate(offer.variant, error: error) }
        let pending = try #require(await worker.status(request: req, variant: .original))
        #expect(cards.offers.isEmpty && cards.interrupted == [.original])
        #expect(!cards.isPrepared(pending) && cards.sizeLabel(.original) == "1 MiB")
        cards.beginRefresh()
        cards.receive(try await reader.read(req), manual: true, operations: [.original: pending])
        #expect(cards.offers.isEmpty && cards.interrupted == [.original])
        // Advance only this fixture's recorded wait, without sleeping or changing production delays.
        var due = pending
        try due.receiveStatus(ready: false, scope: scope, now: Date().addingTimeInterval(-60), retryAfter: nil)
        try await store.replace(due, expected: pending)
        await #expect(throws: ArchiveContractError.invalidTransition) {
            _ = try await worker.poll(request: req, variant: .original, expectedOperationID: UUID())
        }
        #expect(await peer.count() == 1)
        let ready = try await worker.poll(request: req, variant: .original, expectedOperationID: pending.id)
        cards.record(ready)
        #expect(cards.isPrepared(ready) && ready.id == pending.id && !cards.isPrepared(pending))
        #expect(cards.sizeLabel(.original) == offer.quote.sizeLabel && cards.interrupted.isEmpty)
        #expect(cards.offers.isEmpty && ready.downloadJobID == nil)
        #expect(await wire.counts().1 == 1)
        #expect(await peer.count() == 2)
        cards.beginRefresh()
        #expect(!cards.isPrepared(ready))
    }

    @Test func interruptedPostKeepsOnlySizeUntilFreshQuoteAndNeverRetriesOnRefresh() async throws {
        let url = storeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(result: .transportFailure)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let req = try request()
        let original = try #require(await reader.read(req).first)
        await wire.selectDisplay()
        let offer = try #require(await reader.read(req).first)
        var cards = ArchiveQuoteCards()
        cards.receive([original, offer], manual: false, operations: [:])
        let peer = F20Peer(ready: true)
        let worker = service(store: store, wire: wire, peer: peer, sessions: sessions)
        do {
            _ = try await worker.create(confirmed: offer, request: req)
            Issue.record("Expected an interrupted POST")
        } catch { cards.invalidate(.display, error: error) }
        let unknown = try #require(await worker.status(request: req, variant: .display))
        #expect(unknown.state == .creationUnknown && !cards.isPrepared(unknown))
        #expect(cards.offers.map(\.variant) == [.original] && cards.interrupted == [.display])
        #expect(cards.sizeLabel(.display) == offer.quote.sizeLabel)
        cards.beginRefresh()
        cards.receive([offer], manual: false, operations: [.display: unknown])
        #expect(cards.offers.isEmpty && cards.interrupted == [.display])
        cards.beginRefresh()
        #expect(cards.sizeLabel(.display) == "1 MiB" && cards.interrupted == [.display])
        await wire.show("Free!")
        cards.receive(try await reader.read(req), manual: true, operations: [.display: unknown])
        #expect(cards.offers.first?.quote.price.isFree == true && cards.interrupted.isEmpty)
        #expect(try await worker.status(request: req, variant: .display) == unknown)
        #expect(await wire.counts().1 == 1)
        #expect(await peer.count() == 0)
    }

    @Test func unknownPeerStatusDoesNotClaimServerDenialOrRepost() async throws {
        let url = storeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(), peer = F20Peer(ready: false, status: 404)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let operation = try await service(store: store, wire: wire, peer: peer, sessions: sessions)
            .create(confirmed: offer, request: request())
        #expect(operation.state == .waiting && operation.failure == nil)
        #expect(await wire.counts().1 == 1)
    }

    @Test(arguments: [DownloadVariant.display, .original])
    func readyArchivePublishesOneOfflineJobAndColdRetryDoesNotDownloadAgain(_ variant: DownloadVariant) async throws {
        let url=storeURL(), root=url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at:root) }
        let store=try ArchiveOperationStore(url:url), wire=F20CreateWire(), peer=F20Peer(ready:true)
        if variant == .display { await wire.selectDisplay() }
        let sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let capabilities=MemoryArchivePreparationCapabilityStore()
        let database=try await SQLiteDatabase.open(url:root.appendingPathComponent("library.sqlite"))
        let installer=ArchiveFileInstaller(libraryRoot:root) { data in
            guard data.starts(with:[0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]) else {
                throw AppError.unsupportedContent
            }
        }
        let reader=ArchiveQuoteService(client:HTTPClient(transport:wire,policy:policy),sessions:sessions)
        let offer=try #require(await reader.read(request()).first)
        let fixture=try #require(Bundle.module.url(forResource:"one-page",withExtension:"zip",subdirectory:"Fixtures"))
        let first=service(store:store,wire:wire,peer:peer,sessions:sessions,capabilities:capabilities,
            database:database,installer:installer,archiveFileHop:{ prepared,stage in
                try ArchiveFileTransport.checkLink(prepared)
                let target=stage.appendingPathComponent("received.zip")
                try FileManager.default.copyItem(at:fixture,to:target)
                return target
            })
        #expect(try await first.create(confirmed:offer,request:request()).state == .ready)
        let summary=try GallerySummary(reference:request().reference,title:"Synthetic archive",pageCount:NonnegativeCount(1))
        let gallery = GalleryDetail(summary: summary, tags: [
            TagGroup(namespace: "artist", tags: ["测试作者", "second"]),
            TagGroup(namespace: "group", tags: ["サークル"]),
            TagGroup(namespace: "other", tags: [])
        ])
        let metadata = try DownloadLibraryMetadata.from(detail: gallery, fetchedAt: DownloadLibraryTimestamp(100))
        let info = DownloadGalleryInfo(detail: gallery, sourceSite: scope.storage.site, capturedAt: DownloadLibraryTimestamp(100))
        let done=try await first.download(request:request(),summary:summary,variant:variant,metadata:metadata,galleryInfo:info)
        #expect(done.state == .completed && done.downloadJobID != nil)
        let jobs=try await database.allDownloads(scope:scope.storage)
        let job=try #require(jobs.first(where:{$0.job.id == done.downloadJobID}))
        #expect(job.job.state == .completed && job.job.sourceKind == .archive && job.job.variant == variant)
        #expect(job.pages.count == 1 && job.pages[0].state == .completed)
        #expect(try await database.completedReaderPage(jobID:job.job.id,galleryID:job.job.reference.key.galleryID,
                                                       index:PageIndex(0),account:scope.storage.accountID) != nil)
        #expect(try await database.downloadLibraryItem(jobID: job.job.id, account: scope.storage.accountID)?.metadata == metadata)
        let directory = root.appendingPathComponent("Downloads/\(job.job.id.uuidString)")
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["0.img", "receipt.json", DownloadGalleryInfo.fileName])
        let saved = try await installer.galleryInfoStore(database: database).read(jobID: job.job.id,
            account: scope.storage.accountID, gid: summary.reference.key.galleryID)
        #expect(saved == info)
        #expect(await wire.counts().1 == 1)
        let peerCount=await peer.count()
        let reopened=service(store:try ArchiveOperationStore(url:url),wire:wire,peer:peer,
            sessions:sessions,capabilities:capabilities,database:database,installer:installer,
            archiveFileHop:{ _,_ in throw AppError.accessDenied })
        let again=try await reopened.download(request:request(),summary:summary,variant:variant)
        let posts=await wire.counts().1, peerAfter=await peer.count()
        #expect(again == done && posts == 1 && peerAfter == peerCount)
        try await reopened.pauseDownload(id: job.job.id, scope: scope)
        try await reopened.reconcileDownloads(scope: scope)
        #expect(try await database.download(jobID: job.job.id, scope: scope.storage)?.job == job.job)
        #expect(try await reopened.store.operation(key: done.contentKey) == done)
        #expect(await wire.counts().1 == 1)
        await database.close()
    }

    // Each path commits a different database first. Fail only the second write.
    @Test(arguments: [false, true], [ArchiveState.ready, .transferring, .verifying, .extracting])
    func pauseSurvivesSecondWriteFailure(cold: Bool, state: ArchiveState) async throws {
        let url = storeURL(), root = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library.sqlite")
        let store = try ArchiveOperationStore(url: url), wire = F20CreateWire(), peer = F20Peer(ready: true)
        let db = try await SQLiteDatabase.open(url: library)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await reader.read(request()).first)
        let live = service(store: store, wire: wire, peer: peer, sessions: sessions, database: db)
        let ready = try await live.create(confirmed: offer, request: request())
        let id = UUID()
        let summary = try GallerySummary(reference: request().reference, title: "Synthetic", pageCount: NonnegativeCount(1))
        let job = try DownloadJob(id: id, scope: scope.storage, reference: summary.reference,
            state: .queued, totalPages: NonnegativeCount(1), completedPages: NonnegativeCount(0),
            generation: 1, sourceKind: .archive, variant: .original)
        let snapshot = try DownloadSnapshot(job: job, pages: [DownloadPage(jobID: id, index: PageIndex(0), state: .pending)])
        _ = try await db.insertDownloadWithLibrary(summary: summary, snapshot: snapshot)
        var bound = ready
        try bound.attachDownload(jobID: id, key: job.contentKey, scope: scope)
        if state != .ready { try bound.beginTransfer(jobID: id, scope: scope) }
        if state == .verifying || state == .extracting { try bound.advanceTransfer(to: .verifying, scope: scope) }
        if state == .extracting { try bound.advanceTransfer(to: .extracting, scope: scope) }
        try await store.replace(bound, expected: ready)

        let other = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 2)
        await sessions.update(SessionState(scope: other, authentication: .authenticated))
        await #expect(throws: AppError.staleSession) { try await live.pauseDownload(id: id, scope: scope) }
        try await live.reconcileDownloads(scope: other)
        #expect(try await store.operation(key: job.contentKey) == bound)
        #expect(try await db.download(jobID: id, scope: scope.storage)?.job.generation == 1)
        await sessions.update(SessionState(scope: scope, authentication: .authenticated))

        let target = cold ? "download_jobs" : "archive_operations"
        let fault = try cold ? SQLiteConnection(path: library.path) :
            SQLiteConnection(path: url.path, migrations: [Migration(version: 1, statements: [])])
        try fault.execute("CREATE TRIGGER pause_fault BEFORE UPDATE ON \(target) BEGIN SELECT RAISE(ABORT,'second write'); END")
        do {
            if cold { try await live.reconcileDownloads(scope: scope) }
            else { try await live.pauseDownload(id: id, scope: scope) }
            Issue.record("the second write did not fail")
        } catch PersistenceError.sqlite {}
        let firstRow = try #require(await db.download(jobID: id, scope: scope.storage))
        let firstOp = try #require(await store.operation(key: job.contentKey))
        #expect(firstRow.job.state == (cold ? .queued : .paused))
        #expect(firstRow.job.generation == (cold ? 1 : 2))
        #expect(firstOp.state == (cold ? .paused : state))
        try fault.execute("DROP TRIGGER pause_fault")
        fault.close()
        try await store.checkpointAndClose()
        await db.close()

        let reopened = try await SQLiteDatabase.open(url: library)
        let journal = try ArchiveOperationStore(url: url)
        let restored = service(store: journal, wire: wire, peer: peer, sessions: sessions, database: reopened)
        if cold { try await restored.reconcileDownloads(scope: scope) }
        else { try await restored.pauseDownload(id: id, scope: scope) }
        try await restored.pauseDownload(id: id, scope: scope)
        try await restored.reconcileDownloads(scope: scope)
        let result = try #require(await journal.operation(key: job.contentKey))
        let row = try #require(await reopened.download(jobID: id, scope: scope.storage))
        #expect(result.state == .paused && result.downloadJobID == id && result.purchaseAttempted)
        #expect(result.transferIssue?.reason == (state == .ready ? nil : .interrupted))
        #expect(row.job.state == .paused && row.job.generation == 2)
        await #expect(throws: AppError.staleSession) { try await journal.replace(result, expected: bound) }
        await #expect(throws: AppError.staleSession) { try await reopened.updateDownload(snapshot, expectedGeneration: 1) }
        #expect(try await journal.operation(key: job.contentKey) == result)
        #expect(try await reopened.download(jobID: id, scope: scope.storage)?.job.generation == 2)
        #expect(await wire.counts().1 == 1)
        #expect(await peer.count() == 1)
        try await journal.checkpointAndClose()
        await reopened.close()
    }

    @Test func coldTransferRecoveryPausesBothOperationAndDownloadRow() async throws {
        let url=storeURL(), root=url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at:root) }
        let store=try ArchiveOperationStore(url:url), wire=F20CreateWire(), peer=F20Peer(ready:true)
        let sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let capabilities=MemoryArchivePreparationCapabilityStore()
        let database=try await SQLiteDatabase.open(url:root.appendingPathComponent("library.sqlite"))
        let reader=ArchiveQuoteService(client:HTTPClient(transport:wire,policy:policy),sessions:sessions)
        let offer=try #require(await reader.read(request()).first)
        let first=service(store:store,wire:wire,peer:peer,sessions:sessions,capabilities:capabilities)
        let ready=try await first.create(confirmed:offer,request:request())
        let jobID=UUID()
        let summary=try GallerySummary(reference:request().reference,title:"Synthetic archive",pageCount:NonnegativeCount(1))
        let job=try DownloadJob(id:jobID,scope:scope.storage,reference:summary.reference,
            state:.queued,totalPages:NonnegativeCount(1),completedPages:NonnegativeCount(0),generation:1,
            sourceKind:.archive,variant:.original)
        let page=try DownloadPage(jobID:jobID,index:PageIndex(0),state:.pending)
        _=try await database.insertDownloadWithLibrary(summary:summary,
            snapshot:DownloadSnapshot(job:job,pages:[page]))
        let active=try DownloadStateMachine.replacing(DownloadSnapshot(job:job,pages:[page]),
            state:.downloading,generation:2)
        try await database.updateDownload(active,expectedGeneration:1)
        var attached=ready
        try attached.attachDownload(jobID:jobID,key:job.contentKey,scope:scope)
        try await store.replace(attached,expected:ready)
        var transferring=attached
        try transferring.beginTransfer(jobID:jobID,scope:scope)
        try await store.replace(transferring,expected:attached)
        let installer=ArchiveFileInstaller(libraryRoot:root) { data in
            guard data.starts(with:[0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]) else {
                throw AppError.unsupportedContent
            }
        }
        let stage=try installer.prepare(jobID:jobID)
        let fixture=try #require(Bundle.module.url(forResource:"one-page",withExtension:"zip",subdirectory:"Fixtures"))
        let archive=stage.appendingPathComponent("received.zip")
        try FileManager.default.copyItem(at:fixture,to:archive)
        _=try installer.publish(archiveURL:archive,jobID:jobID,expectedPages:1)
        let restored=service(store:try ArchiveOperationStore(url:url),wire:wire,peer:peer,
            sessions:sessions,capabilities:capabilities,database:database,installer:installer,
            archiveFileHop:{ _,_ in throw AppError.accessDenied })
        try await restored.reconcileDownloads(scope:scope)
        #expect(try await database.download(jobID:jobID,scope:scope.storage)?.job.state == .paused)
        #expect(try await restored.status(request:request(),variant:.original)?.state == .paused)
        #expect(try await database.download(jobID:jobID,scope:scope.storage)?.job.state == .paused)
        #expect(try await restored.download(request:request(),summary:summary,variant:.original).state == .completed)
        #expect(try await database.download(jobID:jobID,scope:scope.storage)?.job.state == .completed)
        #expect(await wire.counts().1 == 1)
        #expect(await peer.count() == 1)
        await database.close()
    }

    @Test func cancelledTransferCanRetryTheSamePreparedOperation() async throws {
        let url=storeURL(), root=url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at:root) }
        let store=try ArchiveOperationStore(url:url), wire=F20CreateWire(), peer=F20Peer(ready:true)
        let sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let capabilities=MemoryArchivePreparationCapabilityStore()
        let database=try await SQLiteDatabase.open(url:root.appendingPathComponent("library.sqlite"))
        let installer=ArchiveFileInstaller(libraryRoot:root) { data in
            guard data.starts(with:[0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]) else {
                throw AppError.unsupportedContent
            }
        }
        let reader=ArchiveQuoteService(client:HTTPClient(transport:wire,policy:policy),sessions:sessions)
        let offer=try #require(await reader.read(request()).first)
        let first=service(store:store,wire:wire,peer:peer,sessions:sessions,capabilities:capabilities,
            database:database,installer:installer,archiveFileHop:{ _,_ in throw CancellationError() })
        #expect(try await first.create(confirmed:offer,request:request()).state == .ready)
        let summary=try GallerySummary(reference:request().reference,title:"Synthetic archive",pageCount:NonnegativeCount(1))
        await #expect(throws:CancellationError.self) {
            _=try await first.download(request:request(),summary:summary,variant:.original)
        }
        let interrupted=try #require(await first.status(request:request(),variant:.original))
        let jobID=try #require(interrupted.downloadJobID)
        #expect(interrupted.state == .paused)
        #expect(try await database.download(jobID:jobID,scope:scope.storage)?.job.state == .paused)
        #expect(!FileManager.default.fileExists(atPath:root.appendingPathComponent("ArchiveStaging-v1/\(jobID.uuidString)").path))
        let fixture=try #require(Bundle.module.url(forResource:"one-page",withExtension:"zip",subdirectory:"Fixtures"))
        let retry=service(store:try ArchiveOperationStore(url:url),wire:wire,peer:peer,
            sessions:sessions,capabilities:capabilities,database:database,installer:installer,
            archiveFileHop:{ _,stage in
                let target=stage.appendingPathComponent("received.zip")
                try FileManager.default.copyItem(at:fixture,to:target)
                return target
            })
        #expect(try await retry.download(request:request(),summary:summary,variant:.original).state == .completed)
        #expect(await wire.counts().1 == 1)
        await database.close()
    }

    @Test func uncertainCreationCannotEnterArchiveTransfer() async throws {
        let url=storeURL(), root=url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at:root) }
        let store=try ArchiveOperationStore(url:url), wire=F20CreateWire(result:.unknown), peer=F20Peer(ready:true)
        let sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let database=try await SQLiteDatabase.open(url:root.appendingPathComponent("library.sqlite"))
        let installer=ArchiveFileInstaller(libraryRoot:root) { _ in }
        let first=service(store:store,wire:wire,peer:peer,sessions:sessions,database:database,
                          installer:installer,archiveFileHop:{ _,_ in throw AppError.accessDenied })
        let reader=ArchiveQuoteService(client:HTTPClient(transport:wire,policy:policy),sessions:sessions)
        let offer=try #require(await reader.read(request()).first)
        await #expect(throws:AppError.parseMismatch) { _=try await first.create(confirmed:offer,request:request()) }
        let summary=try GallerySummary(reference:request().reference,title:"Synthetic archive",pageCount:NonnegativeCount(1))
        await #expect(throws:ArchiveContractError.invalidTransition) {
            _=try await first.download(request:request(),summary:summary,variant:.original)
        }
        #expect(try await database.allDownloads(scope:scope.storage).isEmpty)
        #expect(await wire.counts().1 == 1)
        await database.close()
    }

    @Test func batchResumesBoundArchiveWithoutNewPurchase() async throws {
        let url=storeURL(),root=url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at:root) }
        let store=try ArchiveOperationStore(url:url),wire=F20CreateWire(),peer=F20Peer(ready:true)
        let sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let database=try await SQLiteDatabase.open(url:root.appendingPathComponent("library.sqlite"))
        let capabilities=MemoryArchivePreparationCapabilityStore()
        let installer=ArchiveFileInstaller(libraryRoot:root) { data in
            guard data.starts(with:[0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]) else { throw AppError.unsupportedContent }
        }
        let gate=F21TransferGate()
        let fixture=try #require(Bundle.module.url(forResource:"one-page",withExtension:"zip",subdirectory:"Fixtures"))
        let worker=service(store:store,wire:wire,peer:peer,sessions:sessions,capabilities:capabilities,
            database:database,installer:installer,
            archiveFileHop:{ _,stage in try await gate.fetch(stage:stage,fixture:fixture) })
        let coordinator=DownloadCoordinator(database:database,repository:F21NoopGalleryRepository(),
            sessions:sessions,root:root.appendingPathComponent("Downloads"),validate:{ _ in },
            load:{ _,_ in throw AppError.notFound },archiveOperations:worker)
        let reader=ArchiveQuoteService(client:HTTPClient(transport:wire,policy:policy),sessions:sessions)
        let offer=try #require(await reader.read(request()).first)
        #expect(try await worker.create(confirmed:offer,request:request()).state == .ready)
        let summary=try GallerySummary(reference:request().reference,title:"Synthetic archive",pageCount:NonnegativeCount(1))
        let account = scope.storage.accountID
        let folder = try await database.createFolder(name: DownloadFolderName("archive destination"), account: account)
        let result = try await worker.enqueueDownloadResult(request: request(), summary: summary, variant: .original,
                                                           destinationFolderID: folder.id)
        guard case .inserted(let id) = result else {
            Issue.record("A new archive should report that it inserted a download")
            return
        }
        #expect(try await database.download(jobID:id,scope:scope.storage) != nil)
        #expect(try await database.listItems(target: .folder(folder.id), account: account).first?.jobID == id)
        await gate.waitForFirstTransfer()
        let operation = try #require(try await store.operation(key: DownloadContentKey(account: account, gallery: summary.reference.key.galleryID, sourceKind: .archive, variant: .original)))
        let session = try await sessions.current()
        for state in [DownloadJobState.queued, .resolving, .downloading, .completed, .cancelled] {
            let actions = DownloadBatchCandidate.archiveActions(state: state, operation: operation, session: session, running: true)
            #expect(actions == (DownloadStateMachine.restartable(state) ? [.pause] : []))
        }
        let active = try #require(try await coordinator.candidates(scope: scope)[id])
        #expect(try await coordinator.apply(.pause, candidate: active, scope: scope))
        let paused = try #require(try await coordinator.candidates(scope: scope)[id])
        let interrupted = try #require(try await store.operation(key: operation.contentKey))
        for state in [DownloadJobState.paused, .waitingForNetwork, .authenticationRequired, .failed] {
            let actions = DownloadBatchCandidate.archiveActions(state: state, operation: interrupted, session: session, running: false)
            #expect(actions == [.resume])
        }
        #expect(try await !coordinator.apply(.cancel, candidate: paused, scope: scope))
        #expect(try await coordinator.apply(.resume, candidate: paused, scope: scope))
        #expect(try await !coordinator.apply(.resume, candidate: paused, scope: scope))
        for _ in 0..<150 {
            if try await database.download(jobID:id,scope:scope.storage)?.job.state == .completed { break }
            try await Task.sleep(for:.milliseconds(20))
        }
        #expect(try await database.download(jobID:id,scope:scope.storage)?.job.state == .completed)
        #expect(try await database.listItems(target: .folder(folder.id), account: account).first?.jobID == id)
        #expect(await wire.counts().1 == 1)
    }

    @Test func enqueuedArchiveSurvivesSheetHandoffAndPausesFromDownloadPage() async throws {
        let url=storeURL(),root=url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at:root) }
        let store=try ArchiveOperationStore(url:url),wire=F20CreateWire(),peer=F20Peer(ready:true)
        let sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let database=try await SQLiteDatabase.open(url:root.appendingPathComponent("library.sqlite"))
        let capabilities=MemoryArchivePreparationCapabilityStore()
        let installer=ArchiveFileInstaller(libraryRoot:root) { data in
            guard data.starts(with:[0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]) else { throw AppError.unsupportedContent }
        }
        let gate=F21TransferGate()
        let fixture=try #require(Bundle.module.url(forResource:"one-page",withExtension:"zip",subdirectory:"Fixtures"))
        let worker=service(store:store,wire:wire,peer:peer,sessions:sessions,capabilities:capabilities,
            database:database,installer:installer,
            archiveFileHop:{ _,stage in try await gate.fetch(stage:stage,fixture:fixture) })
        let coordinator=DownloadCoordinator(database:database,repository:F21NoopGalleryRepository(),
            sessions:sessions,root:root.appendingPathComponent("Downloads"),validate:{ _ in },
            load:{ _,_ in throw AppError.notFound },archiveOperations:worker)
        let reader=ArchiveQuoteService(client:HTTPClient(transport:wire,policy:policy),sessions:sessions)
        let offer=try #require(await reader.read(request()).first)
        #expect(try await worker.create(confirmed:offer,request:request()).state == .ready)
        let summary=try GallerySummary(reference:request().reference,title:"Synthetic archive",pageCount:NonnegativeCount(1))
        let account = scope.storage.accountID
        let picker = await DownloadDestinationModel(store: database, sessions: sessions, scope: scope)
        await picker.load()
        #expect(await picker.createFolder(name: "archive destination"))
        let folder = try #require(await picker.folders.first)
        await picker.load()
        let selected = await picker.selectedFolderID
        #expect(selected == folder.id)
        #expect(try await database.loadDefaultFolder(account: account) == nil)
        #expect(try await database.listItems(target: .all, account: account).isEmpty)
        let result = try await worker.enqueueDownloadResult(request: request(), summary: summary, variant: .original,
                                                           destinationFolderID: selected)
        guard case .inserted(let id) = result else {
            Issue.record("A new archive should report that it inserted a download")
            return
        }
        #expect(try await database.download(jobID:id,scope:scope.storage) != nil)
        #expect(try await database.listItems(target: .folder(folder.id), account: account).first?.jobID == id)
        await gate.waitForFirstTransfer()
        try await coordinator.pause(id:id,scope:scope)
        #expect(try await database.download(jobID:id,scope:scope.storage)?.job.state == .paused)
        #expect(try await worker.status(request:request(),variant:.original)?.state == .paused)
        let other = try await database.createFolder(name: DownloadFolderName("unused retry destination"), account: account)
        let retried = try await worker.enqueueDownloadResult(request: request(), summary: summary, variant: .original,
                                                           destinationFolderID: other.id)
        #expect(retried == .existing(id))
        #expect(try await database.listItems(target: .folder(folder.id), account: account).first?.jobID == id)
        #expect(try await database.listItems(target: .folder(other.id), account: account).isEmpty)
        for _ in 0..<100 {
            if try await database.download(jobID:id,scope:scope.storage)?.job.state == .completed,
               try await worker.status(request:request(),variant:.original)?.state == .completed { break }
            try await Task.sleep(for:.milliseconds(20))
        }
        #expect(try await database.download(jobID:id,scope:scope.storage)?.job.state == .completed)
        #expect(try await worker.status(request:request(),variant:.original)?.state == .completed)
        #expect(await wire.counts().1 == 1)
        try await coordinator.delete(id:id,scope:scope)
        #expect(try await database.download(jobID:id,scope:scope.storage) == nil)
        let restored=try await worker.enqueueDownload(request:request(),summary:summary,variant:.original)
        #expect(restored == id)
        for _ in 0..<100 {
            if try await database.download(jobID:id,scope:scope.storage)?.job.state == .completed,
               try await worker.status(request:request(),variant:.original)?.state == .completed { break }
            try await Task.sleep(for:.milliseconds(20))
        }
        #expect(try await database.download(jobID:id,scope:scope.storage)?.job.state == .completed)
        #expect(await wire.counts().1 == 1)
        await database.close()
    }

    @Test func archiveKeepsItsPreparedTransferWhileBrowsingChangesSites() async throws {
        let url = storeURL()
        let root = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ArchiveOperationStore(url: url)
        let wire = F20CreateWire()
        let peer = F20Peer(ready: true)
        let browser = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let database = try await SQLiteDatabase.open(url: root.appendingPathComponent("library.sqlite"))
        let installer = ArchiveFileInstaller(libraryRoot: root) { _ in }
        let held = F20PostGate()
        let fixture = try #require(Bundle.module.url(forResource: "one-page", withExtension: "zip", subdirectory: "Fixtures"))
        let archive = service(store: store, wire: wire, peer: peer, sessions: browser, database: database,
            installer: installer, archiveFileHop: { _, directory in
                await held.pause()
                try Task.checkCancellation()
                let file = directory.appendingPathComponent("received.zip")
                try FileManager.default.copyItem(at: fixture, to: file)
                return file
            })
        let ex = SessionScope(storage: scope.storage, generation: 10)
        let eh = SessionScope(storage: StorageScope(accountID: scope.storage.accountID, site: .eh), generation: 10)
        let ehSession = MutableSessionProvider(SessionState(scope: eh, authentication: .authenticated))
        let exSession = MutableSessionProvider(SessionState(scope: ex, authentication: .authenticated))
        let repo = F21NoopGalleryRepository()
        let gate = DownloadDispatchGate(accountWide: true)
        let coordinator = DownloadCoordinator(database: database, repository: repo, sessions: browser,
            root: root.appendingPathComponent("Downloads"), validate: { _ in },
            load: { _, _ in throw AppError.notFound }, dispatchGate: gate, archiveOperations: archive,
            siteContexts: [.eh: DownloadSiteContext(sessions: ehSession, galleries: repo),
                           .ex: DownloadSiteContext(sessions: exSession, galleries: repo)])
        await coordinator.connectArchiveExecution()
        await coordinator.activate(scope: eh, foreground: true)

        let request = try request()
        let quoteReader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: browser)
        let offer = try #require(await quoteReader.read(request).first)
        #expect(try await archive.create(confirmed: offer, request: request).state == .ready)
        let summary = try GallerySummary(reference: request.reference, title: "Synthetic archive", pageCount: NonnegativeCount(1))
        let id = try await archive.enqueueDownload(request: request, summary: summary, variant: .original)
        try await awaitState { await held.isPaused }

        let newBrowse = SessionScope(storage: eh.storage, generation: 2)
        await browser.update(SessionState(scope: newBrowse, authentication: .authenticated))
        await coordinator.activate(scope: eh, foreground: true)
        let browsingRequest = try GalleryRequest(reference: request.reference.onSite(.eh), scope: newBrowse)
        let active = try await archive.status(request: browsingRequest, variant: .original)
        await held.release()
        #expect(active?.state == .transferring)
        try await awaitState {
            let state = try await database.download(jobID: id, scope: ex.storage)?.job.state
            return try await archive.status(request: browsingRequest, variant: .original)?.state == .completed && state == .completed
        }
        let sameArchive = try await coordinator.localSnapshot(id: id, scope: newBrowse)
        #expect(sameArchive.job.scope == ex.storage)
        #expect(await wire.counts().1 == 1)
        #expect(await peer.count() == 2)
        await database.close()
    }

    @Test func archiveWaitsForThreadBudgetThenContinuesAfterFailure() async throws {
        let url = storeURL()
        let root = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ArchiveOperationStore(url: url)
        let wire = F20CreateWire(), peer = F20Peer(ready: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let database = try await SQLiteDatabase.open(url: root.appendingPathComponent("library.sqlite"))
        let fixture = try #require(Bundle.module.url(forResource: "one-page", withExtension: "zip", subdirectory: "Fixtures"))
        let held = HeldArchiveTransfers()
        defer { Task { await held.releaseAll() } }
        let archive = service(store: store, wire: wire, peer: peer, sessions: sessions, database: database,
            installer: ArchiveFileInstaller(libraryRoot: root) { _ in },
            archiveFileHop: { _, stage in try await held.fetch(stage: stage, fixture: fixture) })
        let quoteReader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)

        func enqueue(_ gallery: Int64) async throws -> UUID {
            let request = try request(gallery: gallery)
            let offer = try #require(await quoteReader.read(request).first)
            #expect(try await archive.create(confirmed: offer, request: request).state == .ready)
            let summary = try GallerySummary(reference: request.reference, title: "Archive fixture", pageCount: NonnegativeCount(1))
            return try await archive.enqueueDownload(request: request, summary: summary, variant: .original)
        }

        try await archive.setDownloadLimits(galleries: 3, threads: 6)
        let first = try await enqueue(42)
        try await awaitState { await held.started == [first] }
        try await archive.setDownloadLimits(galleries: 1, threads: 4)
        let second = try await enqueue(43)
        #expect(try await database.download(jobID: second, scope: scope.storage)?.job.state == .queued)
        #expect(await held.started == [first])
        try await archive.setDownloadLimits(galleries: 3, threads: 4)
        try await awaitState { await held.started == [first, second] }
        let third = try await enqueue(44)
        let cancelled = try await enqueue(45)
        try await archive.pauseDownload(id: cancelled, scope: scope)
        #expect(try await database.download(jobID: third, scope: scope.storage)?.job.state == .queued)
        #expect(await held.started == [first, second])

        await held.fail(first)
        try await awaitState { await held.started == [first, second, third] }
        await held.releaseAll()
        try await awaitState {
            let rows = try await database.allDownloads(scope: scope.storage)
            let states = Dictionary(uniqueKeysWithValues: rows.map { ($0.job.id, $0.job.state) })
            return states == [first: .failed, second: .completed, third: .completed, cancelled: .paused]
        }
        #expect(await wire.counts().1 == 4)
        await database.close()
    }

    @Test func continuedArchiveStopsWhenExpiredAndExplicitResumeUsesTheSamePurchase() async throws {
        let url = storeURL()
        let root = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ArchiveOperationStore(url: url)
        let wire = F20CreateWire()
        let peer = F20Peer(ready: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let database = try await SQLiteDatabase.open(url: root.appendingPathComponent("library.sqlite"))
        let installer = ArchiveFileInstaller(libraryRoot: root) { _ in }
        let held = F21TransferGate()
        let fixture = try #require(Bundle.module.url(forResource: "one-page", withExtension: "zip", subdirectory: "Fixtures"))
        let archive = service(store: store, wire: wire, peer: peer, sessions: sessions, database: database,
            installer: installer, archiveFileHop: { _, directory in try await held.fetch(stage: directory, fixture: fixture) })
        let gate = DownloadDispatchGate()
        let scheduler = SimulatedDownloadScheduler()
        let coordinator = DownloadCoordinator(database: database, repository: F21NoopGalleryRepository(),
            sessions: sessions, root: root.appendingPathComponent("Downloads"), validate: { _ in },
            load: { _, _ in throw AppError.notFound }, dispatchGate: gate, archiveOperations: archive,
            continuationScheduler: scheduler.adapter)
        await coordinator.connectArchiveExecution()
        await coordinator.activate(scope: scope, foreground: true)

        let request = try request()
        let quoteReader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await quoteReader.read(request).first)
        #expect(try await archive.create(confirmed: offer, request: request).state == .ready)
        let summary = try GallerySummary(reference: request.reference, title: "Synthetic archive", pageCount: NonnegativeCount(1))
        let id = try await archive.enqueueDownload(request: request, summary: summary, variant: .original)
        try await awaitState { await scheduler.submissions.count == 1 }
        let requestID = try #require(await scheduler.submissions.first)
        let task = SimulatedContinuedTask()
        await scheduler.launch(requestID, task: task)
        try await awaitState { task.hasProgress }
        await held.waitForFirstTransfer()
        await coordinator.activate(scope: scope, foreground: false)
        #expect(try await database.download(jobID: id, scope: scope.storage)?.job.state == .downloading)

        task.expire()
        try await awaitState { task.outcomes == [false] }
        #expect(try await database.download(jobID: id, scope: scope.storage)?.job.state == .paused)
        #expect(try await archive.status(request: request, variant: .original)?.state == .paused)
        await coordinator.activate(scope: scope, foreground: true)
        #expect(try await database.download(jobID: id, scope: scope.storage)?.job.state == .paused)
        try await coordinator.resume(id: id, scope: scope)
        try await awaitState {
            try await database.download(jobID: id, scope: scope.storage)?.job.state == .completed
        }
        #expect(await wire.counts().1 == 1)
        await database.close()
    }

    @Test(arguments: [false, true])
    func reopeningCompletesAnAlreadyPublishedArchive(_ downloadCommitCompleted: Bool) async throws {
        let url = storeURL()
        let root = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ArchiveOperationStore(url: url)
        let wire = F20CreateWire()
        let peer = F20Peer(ready: true)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let databaseURL = root.appendingPathComponent("library.sqlite")
        let database = try await SQLiteDatabase.open(url: databaseURL)
        let capabilities = MemoryArchivePreparationCapabilityStore()
        let installer = ArchiveFileInstaller(libraryRoot: root) { _ in }
        let archive = service(store: store, wire: wire, peer: peer, sessions: sessions,
            capabilities: capabilities, database: database, installer: installer)
        let request = try request()
        let quoteReader = ArchiveQuoteService(client: HTTPClient(transport: wire, policy: policy), sessions: sessions)
        let offer = try #require(await quoteReader.read(request).first)
        let ready = try await archive.create(confirmed: offer, request: request)
        let id = UUID()
        let staged = try installer.prepare(jobID: id).appendingPathComponent("received.zip")
        let fixture = try #require(Bundle.module.url(forResource: "one-page", withExtension: "zip", subdirectory: "Fixtures"))
        try FileManager.default.copyItem(at: fixture, to: staged)
        let pages = try installer.publish(archiveURL: staged, jobID: id, expectedPages: 1)
        let summary = try GallerySummary(reference: request.reference, title: "Synthetic archive", pageCount: NonnegativeCount(1))
        let job = try DownloadJob(id: id, scope: scope.storage, reference: request.reference, state: .queued,
            totalPages: NonnegativeCount(1), completedPages: NonnegativeCount(0), generation: 1,
            sourceKind: .archive, variant: .original)
        let pending = try DownloadPage(jobID: id, index: PageIndex(0), state: .pending)
        let queued = try DownloadSnapshot(job: job, pages: [pending])
        _ = try await database.insertDownloadWithLibrary(summary: summary, snapshot: queued)
        let active = try DownloadStateMachine.replacing(queued, state: .downloading, generation: job.generation + 1)
        try await database.updateDownload(active, expectedGeneration: job.generation)
        if downloadCommitCompleted {
            let published = try DownloadStateMachine.replacing(active, state: .completed, pages: pages)
            try await database.updateDownload(published, expectedGeneration: active.job.generation)
        }
        var saved = ready
        try saved.attachDownload(jobID: id, key: job.contentKey, scope: scope)
        try saved.beginTransfer(jobID: id, scope: scope)
        try saved.advanceTransfer(to: .verifying, scope: scope)
        try saved.advanceTransfer(to: .extracting, scope: scope)
        try await store.replace(saved, expected: ready)
        let peerBeforeReopen = await peer.count()

        try await store.checkpointAndClose()
        try await database.checkpointAndClose()
        let reopenedStore = try ArchiveOperationStore(url: url)
        let reopenedDatabase = try await SQLiteDatabase.open(url: databaseURL)
        let reopened = service(store: reopenedStore, wire: wire, peer: peer, sessions: sessions,
            capabilities: capabilities, database: reopenedDatabase, installer: installer,
            archiveFileHop: { _, _ in throw AppError.unsupportedContent })
        let restored = try #require(try await reopened.status(request: request, variant: .original))
        if !downloadCommitCompleted {
            #expect(restored.state == .paused)
            #expect(try await reopenedDatabase.download(jobID: id, scope: scope.storage)?.job.state == .paused)
        }
        let result = downloadCommitCompleted ? restored : try await reopened.download(request: request, summary: summary, variant: .original)
        let committed = try #require(try await reopenedDatabase.download(jobID: id, scope: scope.storage))
        #expect(result.state == .completed && result.id == ready.id && result.downloadJobID == id)
        #expect(committed.job.state == .completed && committed.job.generation == active.job.generation)
        #expect(committed.pages == pages)
        #expect(await peer.count() == peerBeforeReopen)
        #expect(await wire.counts().1 == 1)
        try await reopenedStore.checkpointAndClose()
        await reopenedDatabase.close()
    }

    @Test func downloadedArchiveCheckpointSurvivesInterruptedExtractionScratch() throws {
        let root = storeURL().deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let installer = ArchiveFileInstaller(libraryRoot: root) { _ in }
        let id = UUID()
        let staging = try installer.prepare(jobID: id)
        let fixture = try #require(Bundle.module.url(forResource: "one-page", withExtension: "zip", subdirectory: "Fixtures"))
        let received = staging.appendingPathComponent("received.zip")
        try FileManager.default.copyItem(at: fixture, to: received)
        let checkpoint = try installer.checkpointArchive(received, jobID: id)
        try FileManager.default.createDirectory(at: staging.appendingPathComponent("ready"), withIntermediateDirectories: false)
        #expect(try installer.retainedArchive(jobID: id) == checkpoint)
        #expect(try installer.checkpointArchive(checkpoint, jobID: id) == checkpoint)
        #expect(try installer.publish(archiveURL: checkpoint, jobID: id, expectedPages: 1).count == 1)
    }

    @Test func failedFileResponsePersistsOnlySafeStageAndStatus() async throws {
        let url=storeURL(),root=url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at:root) }
        let store=try ArchiveOperationStore(url:url),wire=F20CreateWire(),peer=F20Peer(ready:true)
        let sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let database=try await SQLiteDatabase.open(url:root.appendingPathComponent("library.sqlite"))
        let capabilities=MemoryArchivePreparationCapabilityStore()
        let installer=ArchiveFileInstaller(libraryRoot:root) { _ in }
        let worker=service(store:store,wire:wire,peer:peer,sessions:sessions,capabilities:capabilities,
            database:database,installer:installer,
            archiveFileHop:{ _,_ in throw ArchiveFileTransportError.redirect(302) })
        let reader=ArchiveQuoteService(client:HTTPClient(transport:wire,policy:policy),sessions:sessions)
        let offer=try #require(await reader.read(request()).first)
        #expect(try await worker.create(confirmed:offer,request:request()).state == .ready)
        let summary=try GallerySummary(reference:request().reference,title:"Synthetic archive",pageCount:NonnegativeCount(1))
        await #expect(throws:ArchiveFileTransportError.redirect(302)) {
            _=try await worker.download(request:request(),summary:summary,variant:.original)
        }
        let journal=try #require(await worker.status(request:request(),variant:.original))
        let id=try #require(journal.downloadJobID)
        #expect(journal.state == .paused)
        #expect(journal.transferIssue == ArchiveTransferIssue(phase:.file,reason:.redirect,code:302))
        #expect(try await database.download(jobID:id,scope:scope.storage)?.job.state == .failed)
        #expect(!String(decoding:try JSONEncoder().encode(journal),as:UTF8.self).contains("hath.network"))
        #expect(await wire.counts().1 == 1)
        await database.close()
    }

    @Test(arguments: [1, 2])
    func storageFailureBeforeOrAfterRenameRecoversWithoutAnotherGET(_ failAt: Int) async throws {
        let url=storeURL(),root=url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at:root) }
        let store=try ArchiveOperationStore(url:url),wire=F20CreateWire(),peer=F20Peer(ready:true)
        let sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let database=try await SQLiteDatabase.open(url:root.appendingPathComponent("library.sqlite"))
        let capabilities=MemoryArchivePreparationCapabilityStore()
        let validations = Mutex(0)
        let installer = ArchiveFileInstaller(libraryRoot: root) { _ in
            let attempt = validations.withLock { n in n += 1; return n }
            if attempt == failAt { throw AppError.storageFull }
        }
        let fixture=try #require(Bundle.module.url(forResource:"one-page",withExtension:"zip",subdirectory:"Fixtures"))
        let first=service(store:store,wire:wire,peer:peer,sessions:sessions,capabilities:capabilities,
            database:database,installer:installer,archiveFileHop:{ _,stage in
                let target=stage.appendingPathComponent("received.zip")
                try FileManager.default.copyItem(at:fixture,to:target)
                return target
            })
        let reader=ArchiveQuoteService(client:HTTPClient(transport:wire,policy:policy),sessions:sessions)
        let offer=try #require(await reader.read(request()).first)
        #expect(try await first.create(confirmed:offer,request:request()).state == .ready)
        let summary=try GallerySummary(reference:request().reference,title:"Synthetic archive",pageCount:NonnegativeCount(1))
        await #expect(throws: AppError.storageFull) {
            _ = try await first.download(request: request(), summary: summary, variant: .original)
        }
        let paused = try #require(await first.status(request: request(), variant: .original))
        let id = try #require(paused.downloadJobID)
        #expect(paused.transferIssue?.reason == .storageFull)
        #expect(try await database.download(jobID: id, scope: scope.storage)?.job.state == .failed)
        if failAt == 1 {
            #expect(try installer.retainedArchive(jobID: id) != nil)
        } else {
            #expect(try installer.recover(jobID: id, expectedPages: 1)?.count == 1)
        }
        let before = await peer.count()
        let second = service(store: store, wire: wire, peer: peer, sessions: sessions,
            capabilities: capabilities, database: database, installer: installer,
            archiveFileHop: { _, _ in throw AppError.invalidInput })
        let result = try await second.download(request: request(), summary: summary, variant: .original)
        #expect(result.id == paused.id && result.downloadJobID == id)
        #expect(result.state == .completed && result.transferIssue == nil)
        #expect(try await database.download(jobID: id, scope: scope.storage)?.job.state == .completed)
        #expect(try installer.retainedArchive(jobID: id) == nil)
        #expect(await peer.count() == before)
        #expect(await wire.counts().1 == 1)
        await database.close()
    }

    @Test func importMismatchKeepsZipForOfflineRetryWithoutAnotherRequest() async throws {
        let url=storeURL(),root=url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at:root) }
        let store=try ArchiveOperationStore(url:url),wire=F20CreateWire(),peer=F20Peer(ready:true)
        let sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let database=try await SQLiteDatabase.open(url:root.appendingPathComponent("library.sqlite"))
        let capabilities=MemoryArchivePreparationCapabilityStore()
        let installer=ArchiveFileInstaller(libraryRoot:root) { data in
            guard data.starts(with:[0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]) else {
                throw AppError.unsupportedContent
            }
        }
        let fixture=try #require(Bundle.module.url(forResource:"one-page",withExtension:"zip",subdirectory:"Fixtures"))
        let first=service(store:store,wire:wire,peer:peer,sessions:sessions,capabilities:capabilities,
            database:database,installer:installer,archiveFileHop:{ _,stage in
                let target=stage.appendingPathComponent("received.zip")
                try FileManager.default.copyItem(at:fixture,to:target)
                return target
            })
        let reader=ArchiveQuoteService(client:HTTPClient(transport:wire,policy:policy),sessions:sessions)
        let offer=try #require(await reader.read(request()).first)
        #expect(try await first.create(confirmed:offer,request:request()).state == .ready)
        let summary=try GallerySummary(reference:request().reference,title:"Synthetic archive",pageCount:NonnegativeCount(2))
        await #expect(throws:ArchivePagePlanError.countMismatch(actual:1)) {
            _=try await first.download(request:request(),summary:summary,variant:.original)
        }
        let operation=try #require(await first.status(request:request(),variant:.original))
        let id=try #require(operation.downloadJobID)
        #expect(operation.transferIssue == ArchiveTransferIssue(phase:.importFiles,reason:.pageCount,
            code:1,retainedArchive:true))
        #expect(try installer.retainedArchive(jobID:id) != nil)
        let peerBefore=await peer.count()
        await sessions.update(SessionState(scope:scope,authentication:.authenticated,permitsNetwork:false))
        let second=service(store:try ArchiveOperationStore(url:url),wire:wire,peer:peer,
            sessions:sessions,capabilities:capabilities,database:database,installer:installer,
            archiveFileHop:{ _,_ in throw AppError.invalidInput })
        await #expect(throws:ArchivePagePlanError.countMismatch(actual:1)) {
            _=try await second.download(request:request(),summary:summary,variant:.original)
        }
        #expect(await peer.count() == peerBefore)
        #expect(await wire.counts().1 == 1)
        let coordinator=DownloadCoordinator(database:database,repository:F21NoopGalleryRepository(),
            sessions:sessions,root:root.appendingPathComponent("Downloads"),validate:{ _ in },
            load:{ _,_ in throw AppError.notFound },archiveOperations:second)
        try await coordinator.delete(id:id,scope:scope)
        #expect(try installer.retainedArchive(jobID:id) == nil)
        #expect(try await database.download(jobID:id,scope:scope.storage) == nil)
        await database.close()
    }
}
