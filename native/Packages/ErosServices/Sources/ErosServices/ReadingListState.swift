import Foundation
import Observation
import ErosCore
import ErosPersistence

@MainActor @Observable public final class ReadingListState {
    private var scope: SessionScope?
    private var loaded: Set<GalleryID> = []
    private var pages: [GalleryID: Int] = [:]
    private var request = UUID()
    public private(set) var failed = false
    public init() {}

    public func hasRecord(_ id: GalleryID, scope: SessionScope) -> Bool? {
        guard scope == self.scope, loaded.contains(id) else { return nil }
        return pages[id] != nil
    }

    public func page(_ id: GalleryID, scope: SessionScope, total: Int?) -> Int? {
        guard hasRecord(id, scope: scope) == true, let index = pages[id], let total, index < total else { return nil }
        return index + 1
    }

    public func observe(_ ids: Set<GalleryID>, scope: SessionScope, database: SQLiteDatabase,
                        sessions: any SessionProvider) async {
        guard !Task.isCancelled else { return }
        let token = UUID()
        request = token
        if self.scope != scope { self.scope = scope; loaded = []; pages = [:] }
        loaded.formIntersection(ids)
        failed = false
        guard !ids.isEmpty else { return }
        let updates = await database.watchAccountProgress(account: scope.storage.accountID)
        for await _ in updates {
            guard !Task.isCancelled, request == token else { return }
            do {
                let latest = try await database.latestProgress(account: scope.storage.accountID, ids: ids)
                let current = try await sessions.current()
                guard !Task.isCancelled, request == token else { return }
                guard current.scope == scope else { loaded = []; pages = [:]; return }
                let next = latest.mapValues { $0.index.value }
                if next != pages { pages = next }
                if loaded != ids { loaded = ids }
                failed = false
            } catch {
                guard !Task.isCancelled, request == token else { return }
                loaded = []; pages = [:]; failed = true
            }
        }
    }
}

public struct DownloadFilters: Equatable, Sendable {
    public var source: DownloadSourceKind?
    public var variant: DownloadVariant?
    public var hasRecord: Bool?
    public init() {}

    public func includes(_ item: DownloadLibraryItem, read: Bool?, query: String,
                         names: [TagTranslationKey: String]) -> Bool {
        guard source == nil || item.sourceKind == source, variant == nil || item.variant == variant,
              hasRecord == nil || read == hasRecord else { return false }
        if item.summary.titleContains(query) { return true }
        return item.searchableGroups.contains { group in
            group.tags.contains { tag in
                if tag.localizedStandardContains(query) { return true }
                guard let ns = group.namespace else { return false }
                if "\(ns):\(tag)".localizedStandardContains(query) { return true }
                guard let key = try? TagTranslationKey(namespace: ns, original: tag),
                      let name = names[key] else { return false }
                return name.localizedStandardContains(query) || "\(ns):\(name)".localizedStandardContains(query)
            }
        }
    }
}

extension DownloadLibraryItem {
    fileprivate var searchableGroups: [TagGroup] {
        (summary.listTags ?? []) + (summary.completeRuleTags ?? []) +
            [TagGroup(namespace: "artist", tags: metadata.artists), TagGroup(namespace: "group", tags: metadata.groups)]
    }

    public var searchKeys: [TagTranslationKey] {
        searchableGroups.flatMap { group -> [TagTranslationKey] in
            guard let ns = group.namespace else { return [] }
            return group.tags.compactMap { try? TagTranslationKey(namespace: ns, original: $0) }
        }
    }
}
