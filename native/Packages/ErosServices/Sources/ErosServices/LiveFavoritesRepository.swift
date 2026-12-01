import Foundation
import ErosCore
import ErosNetworking

public actor LiveFavoritesRepository: RemoteFavoritesRepository {
    private let client: HTTPClient
    private let provider: any SessionProvider
    private let builder: EndpointBuilder
    private let parser: FavoritesParser
    private struct Key: Hashable { let storage: StorageScope; let galleryID: GalleryID }
    private var pending: Set<Key> = []
    private var unconfirmed: Set<Key> = []
    private let storageLease: StorageLease?
    public init(client: HTTPClient, sessions: any SessionProvider, policy: NetworkPolicy = NetworkPolicy(), storageLease: StorageLease? = nil) {
        self.storageLease = storageLease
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
        try parser.list(await response(request), request: request)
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
            return .verified(form)
        }

        let edit: FavoriteAction
        switch action {
        case .verify:
            return .verified(form)
        case .edit(let value):
            if case .remove = value, !form.isFavorite { return .updated(form) }
            edit = value
        case .quickAdd(let groupID):
            guard let groupID, form.groups.contains(where: { $0.id == groupID }) else { return .chooseGroup(form) }
            if form.selectedGroup == groupID { return .alreadyInGroup(form) }
            edit = .add(groupID: groupID, note: nil)
        }

        let mutation = try FavoriteMutation(reference: request.reference, scope: request.scope, action: edit)
        let post = try builder.favoriteMutation(mutation, form: form)
        try await check(request.scope)
        // Resolve an ambiguous POST with a read. The lock also covers a new detail on the same target.
        do { _ = try await client.send(post, expecting: .html) } catch {}
        do {
            let actual = try await popup(request: request)
            switch edit {
            case .remove:
                guard !actual.isFavorite else { throw FavoriteWriteFailure.unconfirmed }
            case .add(let group, let note):
                guard actual.selectedGroup == group, actual.note == (note ?? form.note) else { throw FavoriteWriteFailure.unconfirmed }
            }
            return .updated(actual)
        } catch {
            unconfirmed.insert(key)
            throw FavoriteWriteFailure.unconfirmed
        }
    }
}
