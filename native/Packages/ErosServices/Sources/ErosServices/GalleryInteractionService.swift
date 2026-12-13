import Foundation
import ErosCore
import ErosNetworking

public struct GalleryInteractionReadback: Equatable, Sendable {
    public let detail: GalleryDetail
    public let snapshot: GalleryInteractionSnapshot
    public let metadataSaveFailed: Bool
    public let startedAt: ContinuousClock.Instant
}

public struct GalleryRatingUpdate: Equatable, Sendable {
    public let request: GalleryRequest
    public let receipt: GalleryRatingReceipt
    public let baseline: GalleryInteractionSnapshot
    public let preparation: GalleryRatingPreparation?
    public let receivedAt: ContinuousClock.Instant
}

public struct GalleryInteractionResult: Sendable {
    public let record: GalleryInteractionRecord
    public let readback: GalleryInteractionReadback?
    public let rating: GalleryRatingUpdate?
}
public actor GalleryInteractionService {
    private let client: HTTPClient
    private let sessions: any SessionProvider
    private let metadata: DownloadDetailMetadataService?
    public let store: GalleryInteractionStore
    private var pending:Set<String>=[]
    private let storageLease: StorageLease?
    private let pageCache: PageCache?
    private struct RatingReadKey: Hashable {
        let reference: GalleryReference
        let scope: SessionScope
    }
    private struct RatingReadFlight {
        let id: UUID
        let task: Task<GalleryInteractionReadback, any Error>
    }
    private var ratingReads: [RatingReadKey: RatingReadFlight] = [:]
    private var recentRating: (key: RatingReadKey, value: GalleryInteractionReadback)?
    public init(client: HTTPClient,sessions: any SessionProvider,store: GalleryInteractionStore,metadata: DownloadDetailMetadataService?=nil, storageLease: StorageLease? = nil, pageCache: PageCache? = nil) {
        self.storageLease = storageLease
        self.pageCache = pageCache
        self.client=client;self.sessions=sessions;self.store=store;self.metadata=metadata
    }
    private func check(_ request: GalleryRequest) async throws {
        try Task.checkCancellation();let session=try await sessions.current()
        guard session.scope==request.scope else { throw AppError.staleSession }
        guard session.authentication == .authenticated, session.permitsNetwork else { throw AppError.authenticationRequired };try Task.checkCancellation()
        try storageLease?.check()
    }
    private func source(_ request: GalleryRequest) async throws -> (HTTPResponse,GalleryDetail,GalleryInteractionSnapshot) {
        try await check(request)
        let response=try await client.send(EndpointBuilder(policy:client.classifier.policy).detail(request),expecting:.html,retryTransportFailures:false,retryRateLimits:false)
        try await check(request)
        let detail=try GalleryDetailParser().parse(response,reference:request.reference)
        guard let snapshot=detail.interaction else { throw AppError.parseMismatch };return (response,detail,snapshot)
    }
    private func apply(_ detail: GalleryDetail, snapshot: GalleryInteractionSnapshot,
                       ticket: DownloadDetailMetadataTicket?, failed: Bool, request: GalleryRequest,
                       startedAt: ContinuousClock.Instant) async throws -> GalleryInteractionReadback {
        var failed=failed;try await check(request)
        if let metadata,let ticket {
            do { try await metadata.apply(DownloadLibraryMetadata.from(detail:detail,fetchedAt:DownloadLibraryTimestamp(Int64(Date().timeIntervalSince1970*1000))),reference:request.reference,ticket:ticket) }
            catch is CancellationError { throw CancellationError() }
            catch AppError.staleSession { throw AppError.staleSession }
            catch { failed=true }
        }
        try await check(request)
        return GalleryInteractionReadback(detail: detail, snapshot: snapshot, metadataSaveFailed: failed, startedAt: startedAt)
    }

    public func read(request: GalleryRequest) async throws -> GalleryInteractionReadback {
        let startedAt = ContinuousClock.now
        try await check(request)
        let ticket=try await metadata?.capture(reference:request.reference,scope:request.scope)
        let (_,detail,snapshot)=try await source(request)
        return try await apply(detail, snapshot: snapshot, ticket: ticket, failed: false, request: request, startedAt: startedAt)
    }

    public func prepareRating(request: GalleryRequest, reuseRecent: Bool = true) async throws -> GalleryInteractionReadback {
        try await check(request)
        let key = RatingReadKey(reference: request.reference, scope: request.scope)
        if let active = ratingReads[key] {
            let value = try await active.task.value
            try await check(request)
            return value
        }
        if reuseRecent, let recentRating, recentRating.key == key,
           recentRating.value.startedAt.duration(to: .now) < .seconds(10) {
            return recentRating.value
        }
        let startedAt = ContinuousClock.now
        let active = Task {
            let (_, detail, snapshot) = try await self.source(request)
            return GalleryInteractionReadback(detail: detail, snapshot: snapshot, metadataSaveFailed: false, startedAt: startedAt)
        }
        let id = UUID()
        ratingReads[key] = RatingReadFlight(id: id, task: active)
        defer { if ratingReads[key]?.id == id { ratingReads[key] = nil } }
        let value = try await active.value
        try await check(request)
        if ratingReads[key]?.id == id { recentRating = (key, value) }
        return value
    }

    public func perform(_ action: GalleryInteractionAction, request: GalleryRequest,
                        ratingPreparation: GalleryRatingPreparation? = nil) async throws -> GalleryInteractionResult {
        try storageLease?.admit()
        defer { storageLease?.finish() }
        let key=request.scope.storage.accountID.value.uuidString+request.scope.storage.site.rawValue+String(request.reference.key.galleryID.value)
        guard pending.insert(key).inserted else { throw CommentMutationError.pending };defer { pending.remove(key) }
        let initial=try await store.begin(action,request:request)
        var state: CommentMutationState = .unknown
        var dispatched = false
        var readback: GalleryInteractionReadback?
        var rating: GalleryRatingUpdate?
        do {
            try await check(request)
            var ticket: DownloadDetailMetadataTicket?
            var metadataFailed = false
            if case .tag = action, let metadata {
                do { ticket = try await metadata.capture(reference: request.reference, scope: request.scope) }
                catch { try await check(request); metadataFailed = true }
            }

            let baseline: GalleryInteractionSnapshot
            let api: CommentAPI
            let preparation: GalleryRatingPreparation?
            if case .rating = action, let ratingPreparation, let cachedAPI = ratingPreparation.api(for: request) {
                baseline = ratingPreparation.snapshot
                api = cachedAPI
                preparation = ratingPreparation
            } else {
                let (response, detail, snapshot) = try await source(request)
                baseline = snapshot
                api = try CommentWriteParser().api(response, request: request)
                preparation = detail.ratingPreparation
            }

            var expectedVote: Int?
            switch action {
            case .rating(let value): guard baseline.ratingSteps.contains(value.steps) else { throw AppError.accessDenied }
            case .tag(let value):
                if let existing = baseline.tags.first(where: { $0.id == value.canonical }) {
                    guard let vote = existing.vote, vote != value.direction else { throw AppError.accessDenied }
                    expectedVote = vote == -value.direction ? 0 : value.direction
                } else {
                    guard baseline.canAddTag, value.direction == 1 else { throw AppError.accessDenied }
                    expectedVote = 1
                }
            }

            let post = try EndpointBuilder(policy: client.classifier.policy).galleryInteraction(action, request: request, api: api)
            try await check(request)
            try client.classifier.policy.validate(post)
            let cacheMutation = await pageCache?.beginMutation(request)
            defer { if let cacheMutation { Task { await pageCache?.endMutation(cacheMutation) } } }
            try await check(request)
            dispatched = true
            if case .rating = action {
                let key = RatingReadKey(reference: request.reference, scope: request.scope)
                if recentRating?.key == key { recentRating = nil }
                ratingReads.removeValue(forKey: key)?.task.cancel()
            }
            let reply = try await client.transport.send(request: post)
            guard reply.requestID == post.id, reply.scope == post.scope, reply.finalURL == post.url else {
                throw AppError.staleSession
            }
            if [401, 403, 429].contains(reply.status) {
                state = .rejected
            } else {
                try client.classifier.validate(reply, request: post, kind: .galleryInteractionJSON, now: Date())
                let object = try JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
                if case .rating = action, object?["redirect"] != nil { throw AppError.parseMismatch }
                if object?["error"] != nil || object?["login"] != nil {
                    state = .rejected
                } else {
                    let parser = GalleryInteractionParser()
                    switch action {
                    case .rating(let value):
                        let receipt = try parser.ratingReceipt(reply.body, expected: value)
                        try await check(request)
                        rating = GalleryRatingUpdate(request: request, receipt: receipt, baseline: baseline,
                            preparation: preparation, receivedAt: .now)
                        state = .confirmed
                    case .tag(let value):
                        let acknowledged = (try? parser.tagPane(reply.body))?.contains {
                            $0.id == value.canonical && $0.vote == expectedVote
                        } == true
                        let startedAt = ContinuousClock.now
                        let (_, detail, snapshot) = try await source(request)
                        readback = try await apply(detail, snapshot: snapshot, ticket: ticket, failed: metadataFailed,
                            request: request, startedAt: startedAt)
                        if acknowledged, snapshot.tags.contains(where: { $0.id == value.canonical && $0.vote == expectedVote }) {
                            state = .confirmed
                        }
                    }
                }
            }
        } catch {
            if !dispatched { state=(error is CancellationError || error as? AppError == .cancelled) ? .draft : .rejected }
            else { state = .unknown }
        }
        var final=initial
        do { final=try await store.finish(initial,state:state,request:request) }
        catch { final.state=dispatched ? .unknown : .rejected }
        recordOutcome(final)
        return GalleryInteractionResult(record: final, readback: readback, rating: rating)
    }

    private func recordOutcome(_ record: GalleryInteractionRecord) {
        let (phase, rejected, unknown): (StaticString, AppDiagnosticCode, AppDiagnosticCode) = switch record.action {
        case .rating: ("rating", AppDiagnosticCode("RATING_REJECTED"), AppDiagnosticCode("RATING_OUTCOME_UNKNOWN"))
        case .tag: ("galleryTag", AppDiagnosticCode("TAG_WRITE_REJECTED"), AppDiagnosticCode("TAG_WRITE_OUTCOME_UNKNOWN"))
        }
        let outcome: AppOperationOutcome
        switch record.state {
        case .confirmed: outcome = .succeeded
        case .draft: outcome = .cancelled
        case .rejected: outcome = .failed(rejected)
        case .unknown: outcome = .unknown(unknown)
        case .submitting: return
        }
        AppLog.shared.scheduleOperation(area: "siteWrite", phase: phase, outcome: outcome, request: record.id)
    }
}
