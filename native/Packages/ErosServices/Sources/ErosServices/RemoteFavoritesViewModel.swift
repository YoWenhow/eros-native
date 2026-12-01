import Foundation
import Observation
import ErosCore

@MainActor @Observable public final class RemoteFavoritesViewModel {
    public private(set) var items: [GallerySummary] = []
    public private(set) var lastPageKeys: Set<GalleryKey> = []
    public private(set) var pagesLoaded = 0
    public var queryID: UUID { context.queryID }
    public private(set) var groups: [FavoriteGroup] = []
    public private(set) var loadingGroups = false
    public private(set) var titleQuery: String?
    public private(set) var loading = false
    public private(set) var error: AppError?
    public private(set) var next: PageCursor?
    public private(set) var groupID: String?
    public let scope: SessionScope
    private let repository: any RemoteFavoritesRepository
    private var context: RequestContext
    private var appearanceContext: RequestContext?
    private var consumed: Set<String> = []
    public init(repository: any RemoteFavoritesRepository, scope: SessionScope) {
        self.repository = repository; self.scope = scope; context = RequestContext(scope: scope, queryID: UUID())
    }
    public func loadGroupsIfNeeded() async {
        guard !Task.isCancelled, groups.isEmpty, !loadingGroups else { return }
        loadingGroups = true
        defer { loadingGroups = false }
        guard let groups = try? await repository.groups(scope: scope),
              !Task.isCancelled, self.groups.isEmpty else { return }
        self.groups = groups
    }

    public func loadOnAppearance(group: String? = nil, titleQuery: String? = nil, refreshAfterChild: Bool = false) async {
        let selectionChanged = groupID != group || self.titleQuery != titleQuery
        guard refreshAfterChild || selectionChanged || pagesLoaded == 0 else { return }
        // A different selection takes over immediately. Reappearing with the
        // same selection leaves a user-requested refresh or pagination in control.
        guard selectionChanged || !loading || appearanceContext == context else { return }
        await loadFirstPage(group: group, titleQuery: titleQuery, onAppearance: true)
    }

    public func refresh(group: String? = nil, titleQuery: String? = nil) async {
        await loadFirstPage(group: group, titleQuery: titleQuery, onAppearance: false)
    }

    private func loadFirstPage(group: String?, titleQuery: String?, onAppearance: Bool) async {
        guard !Task.isCancelled else { return }
        let ticket = RequestContext(scope: scope, queryID: UUID())
        context = ticket
        appearanceContext = onAppearance ? ticket : nil
        groupID = group
        self.titleQuery = titleQuery
        items = []; lastPageKeys = []; pagesLoaded = 0; next = nil; consumed = []; loading = true; error = nil
        defer {
            if context == ticket {
                loading = false
                appearanceContext = nil
            }
        }
        do {
            if groups.isEmpty || !onAppearance {
                let groups = try await repository.groups(scope: scope)
                try Task.checkCancellation()
                guard context == ticket else { return }
                self.groups = groups
            }
            let page = try await repository.list(request: FavoritesListRequest(groupID: group, titleQuery: titleQuery, context: ticket))
            try page.validate(current: ticket); try Task.checkCancellation()
            guard context == ticket else { return }
            for item in page.items { try item.reference.validate(scope: scope) }
            append(page.items); lastPageKeys = Set(page.items.map(\.reference.key)); pagesLoaded = 1; next = page.next
        } catch is CancellationError {
        } catch AppError.cancelled {
        } catch {
            if context == ticket, !Task.isCancelled { self.error = error as? AppError ?? .parseMismatch }
        }
    }
    public var retryNeedsRefresh: Bool { next == nil }
    public func retry() async {
        guard !loading else { return }
        if retryNeedsRefresh { await refresh(group: groupID, titleQuery: titleQuery) }
        else { await more() }
    }
    public func loadMoreIfCurrent(queryID: UUID, afterPage page: Int) async {
        guard self.queryID == queryID, pagesLoaded == page, error == nil else { return }
        await more()
    }

    public func more() async {
        guard !Task.isCancelled, !loading, let cursor = next else { return }
        guard !consumed.contains(cursor.opaque.value) else { next = nil; error = .parseMismatch; return }
        let ticket = context; loading = true; error = nil
        defer { if context == ticket { loading = false } }
        do {
            let page = try await repository.list(request: FavoritesListRequest(groupID: groupID, titleQuery: titleQuery, context: ticket, cursor: cursor))
            try page.validate(current: ticket); try Task.checkCancellation()
            guard context == ticket else { return }
            for item in page.items { try item.reference.validate(scope: scope) }
            consumed.insert(cursor.opaque.value); append(page.items); lastPageKeys = Set(page.items.map(\.reference.key)); pagesLoaded += 1; next = page.next
            if let next, consumed.contains(next.opaque.value) { self.next = nil; error = .parseMismatch }
        } catch is CancellationError {
        } catch AppError.cancelled {
        } catch {
            if context == ticket, !Task.isCancelled { self.error = error as? AppError ?? .parseMismatch }
        }
    }
    private func append(_ values: [GallerySummary]) {
        var merged = items
        var indices = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($0.element.reference.key, $0.offset) })
        for item in values {
            if let index = indices[item.reference.key] {
                if merged[index] != item { merged[index] = item }
            } else {
                indices[item.reference.key] = merged.count
                merged.append(item)
            }
        }
        items = merged
    }
}

/// Each account shares one last confirmed selection across its browsing sites.
@MainActor public struct WebsiteFavoritePreferences {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func lastGroup(account: AccountID) -> String? {
        defaults.object(forKey: key(account)) as? String
    }

    func record(_ groupID: String, account: AccountID) {
        defaults.set(groupID, forKey: key(account))
    }

    private func key(_ account: AccountID) -> String {
        "native.websiteFavorite.lastGroup.v1." + account.value.uuidString
    }
}

@MainActor @Observable public final class RemoteFavoriteEditorModel {
    private enum Feedback: Equatable {
        case updated, alreadyInGroup, verified, pending, failed
    }

    public private(set) var form: FavoritePopup?
    public private(set) var busy = false
    public private(set) var unconfirmed = false
    private var feedback: Feedback?
    private var revision = UUID()
    private let repository: any RemoteFavoritesRepository
    private let sessions: any SessionProvider
    private let request: GalleryRequest
    private let preferences: WebsiteFavoritePreferences

    public init(repository: any RemoteFavoritesRepository, sessions: any SessionProvider,
                request: GalleryRequest, preferences: WebsiteFavoritePreferences = WebsiteFavoritePreferences()) {
        self.repository = repository
        self.sessions = sessions
        self.request = request
        self.preferences = preferences
    }

    public var message: String? {
        if unconfirmed { return "操作结果未确认。请先刷新核验，避免重复提交。" }
        switch feedback {
        case .updated: return "网站收藏已更新。"
        case .alreadyInGroup: return "已收藏到此分类。"
        case .verified: return "已刷新网站收藏状态。"
        case .pending: return "此画廊的收藏操作正在进行，请稍后再试。"
        case .failed: return "无法核对网站收藏，请刷新核验后重试。"
        case nil: return nil
        }
    }

    public var canVerify: Bool { unconfirmed || feedback == .failed }

    /// Appearance can read current status. Only an explicit verification consumes an unknown result.
    public func loadStatus() async {
        guard !busy, !Task.isCancelled else { return }
        let ticket = UUID()
        revision = ticket
        guard let latest = try? await repository.popup(request: request),
              await isCurrent(), revision == ticket else { return }
        form = latest
    }

    public func loadEditor() async -> Bool {
        guard begin() else { return false }
        defer { busy = false }
        do {
            let latest = try await repository.popup(request: request)
            guard await isCurrent() else { return false }
            form = latest
            feedback = nil
            return true
        } catch {
            if await isCurrent() { feedback = .failed }
            return false
        }
    }

    @discardableResult public func load() async -> Bool {
        await perform(.verify) != nil
    }

    @discardableResult public func save(_ action: FavoriteAction) async -> Bool {
        guard !unconfirmed, form != nil else { return false }
        if case .updated = await perform(.edit(action)) { return true }
        return false
    }

    /// Returns true when this tap needs to present the category editor.
    public func quickAdd() async -> Bool {
        let groupID = preferences.lastGroup(account: request.scope.storage.accountID)
        let action: FavoriteUpdate = unconfirmed ? .verify : .quickAdd(groupID: groupID)
        if case .chooseGroup = await perform(action) { return true }
        return false
    }

    private func begin() -> Bool {
        guard !busy, !Task.isCancelled else { return false }
        revision = UUID()
        busy = true
        return true
    }

    private func isCurrent() async -> Bool {
        guard !Task.isCancelled, let state = try? await sessions.current(),
              state.scope == request.scope, state.permitsNetwork, state.authentication == .authenticated else { return false }
        return !Task.isCancelled
    }

    private func perform(_ action: FavoriteUpdate) async -> FavoriteUpdateResult? {
        guard begin() else { return nil }
        defer { busy = false }
        feedback = nil
        do {
            let result = try await repository.update(request: request, action: action)
            guard await isCurrent() else { return nil }
            form = result.form
            unconfirmed = false
            switch result {
            case .updated(let confirmed):
                if let groupID = confirmed.selectedGroup {
                    preferences.record(groupID, account: request.scope.storage.accountID)
                }
                feedback = .updated
            case .alreadyInGroup: feedback = .alreadyInGroup
            case .chooseGroup: break
            case .verified: feedback = .verified
            }
            return result
        } catch {
            guard await isCurrent() else { return nil }
            switch error {
            case FavoriteWriteFailure.unconfirmed: unconfirmed = true
            case FavoriteWriteFailure.pending: feedback = .pending
            default: feedback = .failed
            }
            return nil
        }
    }
}
