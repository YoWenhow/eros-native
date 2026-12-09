import Foundation
import Testing
import ErosCore
import ErosServices

private actor PositionedSearchRepository: GalleryRepository {
    var requests: [GalleryListRequest] = []

    func list(request: GalleryListRequest) async throws -> PagedResult<GallerySummary> {
        requests.append(request)
        let second = request.cursor != nil
        let site = request.context.scope.storage.site
        let host = site == .eh ? "e-hentai.org" : "exhentai.org"
        let key = try GalleryKey(site: site, galleryID: GalleryID(second ? 20 : 10))
        let item = try GallerySummary(reference: GalleryReference(key: key, token: SensitiveText("synthetic")),
            title: second ? "second page" : "first page")
        let next = try PageCursor(context: request.context,
            opaque: SensitiveText("url-v1:https://\(host)/?next=\(second ? 22 : 11)"))
        let previous = try PageCursor(context: request.context,
            opaque: SensitiveText("url-v1:https://\(host)/?prev=19"))
        return try PagedResult(items: [item], context: request.context, next: next, previous: second ? previous : nil)
    }

    func detail(request: GalleryRequest) async throws -> GalleryDetail { throw AppError.notFound }
    func readerPages(request: ReaderPagesRequest) async throws -> PagedResult<ReaderPage> { throw AppError.notFound }
}

@MainActor
struct SearchPositionTests {
    @Test func rootProbesOnceAndTheScrolledPageUsesItsOwnDirectionalAnchors() async throws {
        let suite = "p6-position-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (repo, model, history, scope) = makeModel(defaults: defaults)
        model.activate(scope: scope)
        model.draft = "  title:\"辰 + 星\" "
        let position = try await model.rootPosition(target: .offset(2, .weeks), direction: .older,
            terms: model.draft, filters: model.appliedFilters, scope: scope)
        #expect(history.load(scope: scope.storage).isEmpty)
        #expect(model.submittedQuery == nil)
        #expect(position.anchor?.opaque.value.hasSuffix("next=11") == true)
        model.resetForScopeChange()
        model.startResults(terms: "title:\"辰 + 星\"", scope: scope, filters: SearchFilterSelection(), position: position)
        await model.refresh(scope: scope)
        await model.results.loadMore()

        let first = try #require(model.results.items.first?.reference.key)
        let second = try #require(model.results.items.last?.reference.key)
        #expect(model.results.searchAnchor(for: first, toward: .newer) == nil)
        #expect(model.results.searchAnchor(for: second, toward: .older)?.opaque.value.hasSuffix("next=22") == true)
        #expect(model.results.searchAnchor(for: second, toward: .newer)?.opaque.value.hasSuffix("prev=19") == true)
        model.draft = "still editing"
        let submission = try await model.jump(target: .offset(1, .months), direction: .newer, visibleGallery: second, scope: scope)
        await model.refresh(scope: scope, submission: submission)
        await model.refresh(scope: scope)
        await model.results.loadMore()

        let requests = await repo.requests
        #expect(requests.count == 6)
        #expect(requests[0].position == nil)
        #expect(requests[1].position == position)
        #expect(requests[2].position == nil)
        #expect(requests[3].position?.anchor?.opaque.value.hasSuffix("prev=19") == true)
        #expect(requests[3].position == requests[4].position)
        #expect(requests[5].position == nil && requests[5].cursor != nil)
        #expect(model.submittedTerms == "title:\"辰 + 星\"")
        #expect(model.draft == "still editing")
        #expect(history.load(scope: scope.storage) == ["title:\"辰 + 星\""])
    }

    @Test func dateStartUsesTheAdjacentPagesRealPreviousCursor() async throws {
        let suite = "p6-date-start-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (repo, model, history, scope) = makeModel(defaults: defaults)
        model.activate(scope: scope)
        let date = GallerySearchPosition.Target.date(year: 2024, month: 2, day: 29)
        let start = try await model.rootPosition(target: date, direction: .newer,
            terms: "", filters: SearchFilterSelection(), scope: scope)
        #expect(start.anchor?.opaque.value.hasSuffix("prev=19") == true)
        let end = try await model.rootPosition(target: date, direction: .older,
            terms: "", filters: SearchFilterSelection(), scope: scope)
        #expect(end.anchor == nil)
        let rootRequests = await repo.requests
        #expect(rootRequests.count == 2 && rootRequests.last?.cursor?.opaque.value.hasSuffix("next=11") == true)
        model.resetForScopeChange()
        model.startResults(terms: "", scope: scope, filters: SearchFilterSelection(), position: end)
        await model.refresh(scope: scope)
        _ = try await model.jump(target: date, direction: .newer, visibleGallery: nil, scope: scope)
        await model.refresh(scope: scope)
        let allRequests = await repo.requests
        #expect(allRequests.dropFirst(2).count == 3)
        #expect(allRequests.last?.position?.anchor?.opaque.value.hasSuffix("prev=19") == true)
        #expect(history.load(scope: scope.storage).isEmpty)
    }

    @Test func dateStartCannotReplaceResultsAfterItsSheetBecomesInvalid() async throws {
        let suite = "p6-date-dismissed-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (repo, model, history, scope) = makeModel(defaults: defaults)
        model.startResults(terms: "original search", scope: scope, filters: SearchFilterSelection())
        await model.refresh(scope: scope)
        let originalSubmission = model.submissionID
        let originalItems = model.results.items.map(\.reference.key)
        history.record("newer history", scope: scope.storage)

        var validityChecks = 0
        do {
            try await model.jump(target: .date(year: 2024, month: 2, day: 29), direction: .newer,
                                 visibleGallery: nil, scope: scope, canApply: {
                validityChecks += 1
                return validityChecks == 1
            })
            Issue.record("The closed sheet must not commit a date jump")
        } catch {
            #expect(error as? AppError == .scopeMismatch)
        }

        #expect(validityChecks == 2)
        #expect(await repo.requests.last?.cursor?.opaque.value.hasSuffix("next=11") == true)
        #expect(model.submissionID == originalSubmission)
        #expect(model.results.items.map(\.reference.key) == originalItems)
        #expect(history.load(scope: scope.storage) == ["newer history", "original search"])
    }

    @Test func imageReadsKeepContextUntilExplicitTextOrPresetSubmission() async throws {
        let suite = "p6-position-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (repo, model, history, scope) = makeModel(defaults: defaults)
        let image = try GalleryImageSearch(scope: scope, location: SensitiveText("https://exhentai.org/?f_shash=synthetic"))
        model.startResults(terms: "", scope: scope, filters: SearchFilterSelection(), imageSearch: image)
        await model.refresh(scope: scope)
        await model.results.loadMore()
        model.draft = "unsubmitted terms"
        var filter = SearchFilterDraft()
        filter.requireTorrent = true
        let filtered = try model.applyFilters(filter, scope: scope)
        await model.refresh(scope: scope, submission: filtered)
        let located = try await model.jump(target: .date(year: 2024, month: 2, day: 29), direction: .older, visibleGallery: nil, scope: scope)
        await model.refresh(scope: scope, submission: located)
        #expect(history.load(scope: scope.storage).isEmpty)
        #expect(model.draft == "unsubmitted terms")

        let preset = try QuickSearchPreset(terms: "next text search", filters: SearchFilterSelection())
        let substitution = try model.replay(preset, scope: scope)
        await model.refresh(scope: scope, submission: substitution)
        let requests = await repo.requests
        #expect(requests.count == 5)
        #expect(requests.dropLast().allSatisfy { $0.imageSearch == image && $0.query.terms.isEmpty })
        #expect(requests[1].cursor != nil)
        #expect(requests[2].query.filters?.requireTorrent == true)
        #expect(requests[3].position != nil)
        #expect(requests.last?.imageSearch == nil && requests.last?.position == nil)
        #expect(history.load(scope: scope.storage) == [preset.terms])
    }

    private func makeModel(defaults: UserDefaults) -> (PositionedSearchRepository, SearchViewModel, SearchHistoryStore, SessionScope) {
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)
        let repository = PositionedSearchRepository()
        let history = SearchHistoryStore(defaults: defaults)
        return (repository, SearchViewModel(repository: repository, history: history), history, scope)
    }
}
