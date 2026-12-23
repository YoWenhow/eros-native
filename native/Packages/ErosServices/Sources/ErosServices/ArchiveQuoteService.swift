import Foundation
import ErosCore
import ErosNetworking

/// Read-only F20 entry. A quote GET must never become a create POST or archive-file request.
public struct ArchiveQuoteService: Sendable {
    private let client: HTTPClient
    private let sessions: any SessionProvider
    public init(client: HTTPClient, sessions: any SessionProvider) { self.client=client; self.sessions=sessions }
    private func check(_ scope: SessionScope) async throws {
        try Task.checkCancellation()
        let session=try await sessions.current()
        guard session.scope==scope else { throw AppError.staleSession }
        guard session.authentication == .authenticated,session.permitsNetwork else { throw AppError.authenticationRequired }
        try Task.checkCancellation()
    }
    public func read(_ request: GalleryRequest) async throws -> [ArchiveOffer] {
        let operation = UUID()
        do {
            let offers = try await readQuote(request, logID: operation)
            AppLog.shared.scheduleOperation(area: "archive", phase: "quote", outcome: .succeeded, request: operation)
            return offers
        } catch {
            AppLog.shared.scheduleOperation(area: "archive", phase: "quote", outcome: .ended(with: error), request: operation)
            throw error
        }
    }
    private func readQuote(_ request: GalleryRequest, logID: UUID) async throws -> [ArchiveOffer] {
        try request.reference.validate(scope:request.scope)
        try await check(request.scope)
        let policy=client.classifier.policy
        var parts=URLComponents(); parts.scheme="https"; parts.host=policy.parsing.host(for:request.scope.storage.site); parts.path="/archiver.php"
        parts.queryItems=[URLQueryItem(name:"gid",value:String(request.reference.key.galleryID.value)),URLQueryItem(name:"token",value:request.reference.token.value)]
        parts.percentEncodedQuery=parts.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%2B")
        guard let url=parts.url else { throw AppError.invalidInput }
        let http=HTTPRequest(id:logID,scope:request.scope,url:url,method:.get,headers:["Accept":"text/html"])
        try policy.validate(http)
        let response=try await client.send(http,expecting:.html,retryTransportFailures:false,retryRateLimits:false)
        try await check(request.scope)
        return try ArchiveQuoteParser(policy:policy.parsing).parse(response,request:request,now:Date())
    }
}

/// Ephemeral state for one quote sheet. Size is display-only. Neither the old
/// form nor the old price is actionable after an attempt, even on timeout.
public struct ArchiveQuoteCards: Sendable {
    public private(set) var offers: [ArchiveOffer] = []
    public private(set) var interrupted: Set<DownloadVariant> = []
    private var sizes: [DownloadVariant: String] = [:]
    private var prepared: [DownloadVariant: UUID] = [:]

    public init() {}

    public func sizeLabel(_ variant: DownloadVariant) -> String? { sizes[variant] }

    public func isPrepared(_ operation: ArchiveOperation) -> Bool {
        operation.state == .ready && operation.downloadJobID == nil && prepared[operation.variant] == operation.id
    }

    public mutating func beginRefresh() {
        offers.removeAll()
        prepared.removeAll()
    }

    /// A failed or incidental refresh must not re-enable a timed-out purchase.
    /// A waiting operation needs its own verified status, not another quote.
    public mutating func receive(_ fresh: [ArchiveOffer], manual: Bool,
                                 operations: [DownloadVariant: ArchiveOperation]) {
        if manual {
            for offer in fresh where operations[offer.variant]?.state != .waiting {
                interrupted.remove(offer.variant)
            }
        }
        offers = fresh.filter { !interrupted.contains($0.variant) }
        for offer in offers { sizes[offer.variant] = offer.quote.sizeLabel }
    }

    public mutating func record(_ operation: ArchiveOperation) {
        let variant = operation.variant
        offers.removeAll { $0.variant == variant }
        interrupted.remove(variant)
        prepared[variant] = operation.state == .ready ? operation.id : nil
    }

    public mutating func invalidate(_ variant: DownloadVariant, error: any Error) {
        offers.removeAll { $0.variant == variant }
        prepared[variant] = nil
        if let error = error as? AppError, error.interruptsArchiveResponse {
            interrupted.insert(variant)
        }
    }
}

extension AppError {
    var interruptsArchiveResponse: Bool {
        switch self {
        case .transport, .httpStatus(408), .httpStatus(504): true
        default: false
        }
    }
}
