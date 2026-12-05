import Foundation
import Observation
import ErosCore

@MainActor private enum WebsiteFavoriteChanges {
    private static var revisions: [AccountID: UUID] = [:]

    static func revision(account: AccountID) -> UUID? { revisions[account] }
    static func record(account: AccountID) { revisions[account] = UUID() }
}

@MainActor @Observable public final class RemoteFavoritesViewModel {
    public private(set) var items: [GallerySummary] = []
    public private(set) var lastPageKeys: Set<GalleryKey> = []
    public private(set) var pageEntrance: PageEntranceBatch<GalleryKey>?
    public private(set) var pagesLoaded = 0
    public var queryID: UUID { context.queryID }
    public private(set) var groups: [FavoriteGroup] = []
    public private(set) var loadingGroups = false
    public private(set) var titleQuery: String?
    public private(set) var prefersJapaneseTitles = false
    public private(set) var loading = false
    public private(set) var error: AppError?
    public private(set) var next: PageCursor?
    public private(set) var groupID: String?
    public let scope: SessionScope
    private let repository: any RemoteFavoritesRepository
    private var context: RequestContext
    private var appearanceContext: RequestContext?
    private var consumed: Set<String> = []
    private var firstPageBoundary: PageBoundary?
    private var acceptedWebsiteRevision: UUID?
    private var retryChildRefresh = false

    private struct PageBoundary: Equatable {
        let keys: [GalleryKey]
        let next: SensitiveText?

        init(_ page: PagedResult<GallerySummary>) {
            keys = page.items.map(\.reference.key)
            next = page.next?.opaque
        }
    }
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

    public func loadOnAppearance(group: String? = nil, titleQuery: String? = nil, refreshAfterChild: Bool = false,
                                 prefersJapaneseTitles: Bool = false) async {
        let selectionChanged = groupID != group || self.titleQuery != titleQuery || self.prefersJapaneseTitles != prefersJapaneseTitles
        guard refreshAfterChild || selectionChanged || pagesLoaded == 0 else { return }
        // A different selection takes over immediately. Reappearing with the
        // same selection leaves a user-requested refresh or pagination in control.
        guard selectionChanged || !loading || appearanceContext == context else { return }
        if refreshAfterChild, !selectionChanged, !items.isEmpty {
            await refreshAcceptedPages(group: group, titleQuery: titleQuery)
            return
        }
        await loadFirstPage(group: group, titleQuery: titleQuery, prefersJapaneseTitles: prefersJapaneseTitles, onAppearance: true)
    }

    public func refresh(group: String? = nil, titleQuery: String? = nil, prefersJapaneseTitles: Bool? = nil) async {
        await loadFirstPage(group: group, titleQuery: titleQuery,
            prefersJapaneseTitles: prefersJapaneseTitles ?? self.prefersJapaneseTitles, onAppearance: false)
    }

    private func loadFirstPage(group: String?, titleQuery: String?, prefersJapaneseTitles: Bool, onAppearance: Bool) async {
        guard !Task.isCancelled else { return }
        let ticket = RequestContext(scope: scope, queryID: UUID())
        context = ticket
        pageEntrance = nil
        appearanceContext = onAppearance ? ticket : nil
        groupID = group
        self.titleQuery = titleQuery
        self.prefersJapaneseTitles = prefersJapaneseTitles
        let websiteRevision = WebsiteFavoriteChanges.revision(account: scope.storage.accountID)
        items = []; lastPageKeys = []; pagesLoaded = 0; next = nil; consumed = []; loading = true; error = nil
        firstPageBoundary = nil; acceptedWebsiteRevision = nil; retryChildRefresh = false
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
            let page = try await checkedPage(group: group, titleQuery: titleQuery, ticket: ticket)
            guard context == ticket else { return }
            try Task.checkCancellation()
            items = Self.merge(page.items, into: [])
            lastPageKeys = Set(page.items.map(\.reference.key))
            pagesLoaded = 1
            next = page.next
            firstPageBoundary = PageBoundary(page)
            acceptedWebsiteRevision = websiteRevision
            AppLog.shared.scheduleOperation(area: "favorites", phase: "loadWebsite", outcome: .succeeded, request: ticket.queryID)
        } catch {
            AppLog.shared.scheduleOperation(area: "favorites", phase: "loadWebsite",
                outcome: context == ticket && !Task.isCancelled ? .ended(with: error) : .cancelled, request: ticket.queryID)
            guard !(error is CancellationError), error as? AppError != .cancelled else { return }
            if context == ticket, !Task.isCancelled { self.error = error as? AppError ?? .parseMismatch }
        }
    }
    private func refreshAcceptedPages(group: String?, titleQuery: String?) async {
        guard !Task.isCancelled else { return }
        let ticket = RequestContext(scope: scope, queryID: UUID())
        let depth = pagesLoaded
        let account = scope.storage.accountID
        let websiteRevision = WebsiteFavoriteChanges.revision(account: account)
        let canReuseTail = error != .parseMismatch && acceptedWebsiteRevision == websiteRevision
        context = ticket
        pageEntrance = nil
        appearanceContext = ticket
        // The opaque website cursor is still paired with the same selection.
        // Bind it to this ticket so the accepted snapshot remains usable on cancellation.
        if let next { self.next = PageCursor(context: ticket, opaque: next.opaque) }
        loading = true
        defer {
            if context == ticket {
                loading = false
                appearanceContext = nil
            }
        }
        do {
            let first = try await checkedPage(group: group, titleQuery: titleQuery, ticket: ticket)
            guard context == ticket else { return }
            try Task.checkCancellation()
            let boundary = PageBoundary(first)
            if depth > 1, canReuseTail, firstPageBoundary == boundary,
               WebsiteFavoriteChanges.revision(account: account) == websiteRevision {
                // The same ordered gallery keys and continuation identify the
                // same first-page boundary. Refresh its metadata in place.
                let refreshed = Self.merge(first.items, into: [])
                if !items.prefix(refreshed.count).elementsEqual(refreshed) {
                    items.replaceSubrange(..<refreshed.count, with: refreshed)
                }
                error = nil
            } else {
                var page = first
                var reloaded = Self.merge(first.items, into: [])
                var visited: Set<String> = []
                var loaded = 1
                while loaded < depth, let cursor = page.next, visited.insert(cursor.opaque.value).inserted {
                    page = try await checkedPage(group: group, titleQuery: titleQuery, ticket: ticket, cursor: cursor)
                    guard context == ticket else { return }
                    try Task.checkCancellation()
                    reloaded = Self.merge(page.items, into: reloaded)
                    loaded += 1
                }
                let hasCursorCycle = page.next.map { visited.contains($0.opaque.value) } ?? false
                items = reloaded
                lastPageKeys = Set(page.items.map(\.reference.key))
                pagesLoaded = loaded
                next = hasCursorCycle ? nil : page.next
                consumed = visited
                error = hasCursorCycle ? .parseMismatch : nil
            }
            firstPageBoundary = boundary
            acceptedWebsiteRevision = websiteRevision
            retryChildRefresh = false
            AppLog.shared.scheduleOperation(area: "favorites", phase: "loadWebsite", outcome: .succeeded, request: ticket.queryID)
        } catch {
            AppLog.shared.scheduleOperation(area: "favorites", phase: "loadWebsite",
                outcome: context == ticket && !Task.isCancelled ? .ended(with: error) : .cancelled, request: ticket.queryID)
            guard context == ticket, !Task.isCancelled,
                  !(error is CancellationError), error as? AppError != .cancelled else { return }
            self.error = error as? AppError ?? .parseMismatch
            retryChildRefresh = true
        }
    }

    private func checkedPage(group: String?, titleQuery: String?, ticket: RequestContext,
                             cursor: PageCursor? = nil) async throws -> PagedResult<GallerySummary> {
        let request = try FavoritesListRequest(groupID: group, titleQuery: titleQuery, context: ticket,
            cursor: cursor, prefersJapaneseTitles: prefersJapaneseTitles)
        let page = try await repository.list(request: request)
        try page.validate(current: ticket)
        for item in page.items { try item.reference.validate(scope: scope) }
        return page
    }
    public var retryNeedsRefresh: Bool { next == nil || retryChildRefresh }
    public func retry() async {
        guard !loading else { return }
        if retryChildRefresh {
            await refreshAcceptedPages(group: groupID, titleQuery: titleQuery)
        } else if retryNeedsRefresh {
            await refresh(group: groupID, titleQuery: titleQuery)
        } else {
            await more()
        }
    }
    public func loadMoreIfCurrent(queryID: UUID, afterPage page: Int, trigger: PaginationTrigger = .manual) async {
        guard self.queryID == queryID, pagesLoaded == page, error == nil else { return }
        await more(trigger: trigger)
    }

    public func more(trigger: PaginationTrigger = .manual) async {
        guard trigger.isAllowed, !loading, !retryChildRefresh, let cursor = next else { return }
        guard !consumed.contains(cursor.opaque.value) else { next = nil; error = .parseMismatch; return }
        guard trigger.beginRequest() else { return }
        let ticket = context; loading = true; error = nil; pageEntrance = nil
        defer { if context == ticket { loading = false } }
        do {
            let page = try await checkedPage(group: groupID, titleQuery: titleQuery, ticket: ticket, cursor: cursor)
            guard context == ticket else { return }
            try Task.checkCancellation()
            consumed.insert(cursor.opaque.value)
            let previousCount = items.count
            items = Self.merge(page.items, into: items)
            lastPageKeys = Set(page.items.map(\.reference.key))
            pagesLoaded += 1
            next = page.next
            if let next, consumed.contains(next.opaque.value) { self.next = nil; error = .parseMismatch }
            if trigger.isAutomatic, next != nil, previousCount < items.count {
                pageEntrance = PageEntranceBatch(items[previousCount...].map(\.reference.key))
            }
        } catch is CancellationError {
        } catch AppError.cancelled {
        } catch {
            if context == ticket, !Task.isCancelled { self.error = error as? AppError ?? .parseMismatch }
        }
    }
    private static func merge(_ values: [GallerySummary], into existing: [GallerySummary]) -> [GallerySummary] {
        var merged = existing
        var indices = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($0.element.reference.key, $0.offset) })
        for item in values {
            if let index = indices[item.reference.key] {
                if merged[index] != item { merged[index] = item }
            } else {
                indices[item.reference.key] = merged.count
                merged.append(item)
            }
        }
        return merged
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
            if case .updated = result {
                WebsiteFavoriteChanges.record(account: request.scope.storage.accountID)
            }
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
            if case FavoriteWriteFailure.unconfirmed = error {
                WebsiteFavoriteChanges.record(account: request.scope.storage.accountID)
            }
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
