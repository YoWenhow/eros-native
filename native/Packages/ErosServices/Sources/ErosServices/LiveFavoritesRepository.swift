import Foundation
import ErosCore
import ErosNetworking

public actor LiveFavoritesRepository: RemoteFavoritesRepository {
    private let client: HTTPClient
    private let titleClient: HTTPClient?
    private let provider: any SessionProvider
    private let builder: EndpointBuilder
    private let parser: FavoritesParser
    private struct Key: Hashable { let storage: StorageScope; let galleryID: GalleryID }
    private var pending: Set<Key> = []
    private var unconfirmed: Set<Key> = []
    private let storageLease: StorageLease?
    private let pageCache: PageCache?
    public init(client: HTTPClient, sessions: any SessionProvider, policy: NetworkPolicy = NetworkPolicy(),
                storageLease: StorageLease? = nil, titleClient: HTTPClient? = nil, pageCache: PageCache? = nil) {
        self.storageLease = storageLease
        self.pageCache = pageCache
        self.titleClient = titleClient
        self.client = client; provider = sessions; builder = EndpointBuilder(policy: policy); parser = FavoritesParser(policy: policy.parsing)
    }
    private func check(_ scope: SessionScope) async throws {
        try Task.checkCancellation()
        let state = try await provider.current()
        guard state.scope == scope else { throw AppError.staleSession }
        guard state.permitsNetwork, state.authentication == .authenticated else { throw AppError.authenticationRequired }
        try Task.checkCancellation()
        try storageLease?.check()
    }
    private func response(_ request: FavoritesListRequest) async throws -> HTTPResponse {
        try await check(request.context.scope)
        let response = try await client.send(builder.favorites(request), expecting: .html)
        try await check(request.context.scope); return response
    }
    public func groups(scope: SessionScope) async throws -> [FavoriteGroup] {
        let context = RequestContext(scope: scope, queryID: UUID())
        return try parser.groups(await response(FavoritesListRequest(groupID: nil, context: context)), context: context)
    }
    public func list(request: FavoritesListRequest) async throws -> PagedResult<GallerySummary> {
        let page = try parser.list(await response(request), request: request)
        guard request.prefersJapaneseTitles, !page.items.isEmpty else { return page }
        guard let titleClient else { throw AppError.unsupportedContent }
        let scope = request.context.scope
        let resolved = try await GalleryPageMetadata.resolve(page, activeScope: scope, metadataScope: scope,
            client: titleClient, sessions: SessionGuard(provider: provider), includeTitles: true)
        try await check(scope)
        return resolved
    }
    public func popup(request: GalleryRequest) async throws -> FavoritePopup {
        try await check(request.scope)
        let response = try await client.send(builder.favoritePopup(request), expecting: .html)
        try await check(request.scope); return try parser.popup(response, request: request)
    }
    public func mutate(request: FavoriteMutation) async throws {
        let gallery = try GalleryRequest(reference: request.reference, scope: request.scope)
        guard case .updated = try await update(request: gallery, action: .edit(request.action)) else {
            throw FavoriteWriteFailure.unconfirmed
        }
    }

    public func update(request: GalleryRequest, action: FavoriteUpdate) async throws -> FavoriteUpdateResult {
        let phase: StaticString = switch action {
        case .edit(.add): "saveWebsite"
        case .edit(.remove): "removeWebsite"
        case .quickAdd: "quickAddWebsite"
        case .verify: "verifyWebsite"
        }
        do {
            let (result, recovered) = try await performUpdate(request: request, action: action)
            let outcome: AppOperationOutcome
            let resultPhase: StaticString
            switch result {
            case _ where recovered:
                outcome = .recovered(.init("FAVORITE_READBACK_VERIFIED")); resultPhase = phase
            case .chooseGroup:
                outcome = .succeeded; resultPhase = "prepareWebsiteEditor"
            default:
                outcome = .succeeded; resultPhase = phase
            }
            AppLog.shared.scheduleOperation(area: "favorites", phase: resultPhase, outcome: outcome)
            return result
        } catch {
            let outcome: AppOperationOutcome = switch error {
            case FavoriteWriteFailure.unconfirmed: .unknown(.init("FAVORITE_WRITE_UNCONFIRMED"))
            case FavoriteWriteFailure.pending: .failed(.init("FAVORITE_WRITE_BUSY"))
            default: .ended(with: error)
            }
            AppLog.shared.scheduleOperation(area: "favorites", phase: phase, outcome: outcome)
            throw error
        }
    }

    private func performUpdate(request: GalleryRequest, action: FavoriteUpdate) async throws -> (FavoriteUpdateResult, Bool) {
        try storageLease?.admit()
        defer { storageLease?.finish() }
        let key = Key(storage: request.scope.storage, galleryID: request.reference.key.galleryID)
        guard pending.insert(key).inserted else { throw FavoriteWriteFailure.pending }
        defer { pending.remove(key) }

        let needsReadback = unconfirmed.contains(key)
        let form: FavoritePopup
        do { form = try await popup(request: request) }
        catch {
            if needsReadback { throw FavoriteWriteFailure.unconfirmed }
            throw error
        }
        if needsReadback {
            unconfirmed.remove(key)
            return (.verified(form), true)
        }

        let edit: FavoriteAction
        switch action {
        case .verify:
            return (.verified(form), false)
        case .edit(let value):
            if case .remove = value, !form.isFavorite { return (.updated(form), false) }
            edit = value
        case .quickAdd(let groupID):
            guard let groupID, form.groups.contains(where: { $0.id == groupID }) else { return (.chooseGroup(form), false) }
            if form.selectedGroup == groupID { return (.alreadyInGroup(form), false) }
            edit = .add(groupID: groupID, note: nil)
        }

        let mutation = try FavoriteMutation(reference: request.reference, scope: request.scope, action: edit)
        let post = try builder.favoriteMutation(mutation, form: form)
        let cacheMutation = await pageCache?.beginMutation(request)
        defer { if let cacheMutation { Task { await pageCache?.endMutation(cacheMutation) } } }
        try await check(request.scope)
        // Resolve an ambiguous POST with a read. The lock also covers a new detail on the same target.
        let needsRecovery: Bool
        do {
            _ = try await client.send(post, expecting: .html)
            needsRecovery = false
        } catch {
            needsRecovery = true
        }
        do {
            let actual = try await popup(request: request)
            switch edit {
            case .remove:
                guard !actual.isFavorite else { throw FavoriteWriteFailure.unconfirmed }
            case .add(let group, let note):
                guard actual.selectedGroup == group, actual.note == (note ?? form.note) else { throw FavoriteWriteFailure.unconfirmed }
            }
            return (.updated(actual), needsRecovery)
        } catch {
            unconfirmed.insert(key)
            throw FavoriteWriteFailure.unconfirmed
        }
    }
}
