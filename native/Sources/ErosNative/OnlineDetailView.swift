import SwiftUI
import UIKit
import ImageIO
import ErosCore
import ErosNetworking
import ErosServices

enum OnlineRoute: Hashable {
    case appLogs
    case comments(GalleryReference, SessionScope)
    case downloadFolder(DownloadLibraryTarget, SessionScope)
    case downloadDetail(DownloadDetailRoute)
    case searchResults(SearchResultsRoute)
    case favorites(SessionScope)
    case history(SessionScope)
    case detail(GalleryDetailRoute)

    var tabPageID: UUID? {
        switch self {
        case .searchResults(let search): search.id
        case .detail(let detail): detail.id
        case .downloadDetail(let detail): detail.id
        default: nil
        }
    }

    var transitionSource: DetailTransitionSource? {
        switch self {
        case .detail(let detail): detail.source
        case .downloadDetail(let detail): detail.source
        default: nil
        }
    }

    var scope: SessionScope? {
        switch self {
        case .appLogs: nil
        case .comments(_, let scope), .downloadFolder(_, let scope), .favorites(let scope), .history(let scope): scope
        case .downloadDetail(let detail): detail.scope
        case .detail(let detail): detail.scope
        case .searchResults(let search): search.scope
        }
    }
}

private struct DetailToolbarActions: View {
    let url: URL
    let showsTag: Bool
    let tagEnabled: Bool
    let onTag: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Match the library's native two-button group and keep the share center fixed as it expands.
    private let capsuleHeight: CGFloat = 44
    private let buttonWidth: CGFloat = 50
    private let buttonSpacing: CGFloat = 6
    private let symbolSize: CGFloat = 20

    var body: some View {
        ZStack(alignment: .trailing) {
            Color.clear
                .frame(width: showsTag ? buttonWidth * 2 + buttonSpacing : capsuleHeight, height: capsuleHeight)
                .accessibleGlass(in: Capsule())
                .padding(.trailing, showsTag ? 0 : (buttonWidth - capsuleHeight) / 2)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showsTag)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            HStack(spacing: buttonSpacing) {
                Button(action: onTag) {
                    Label("标签", systemImage: "tag")
                        .labelStyle(.iconOnly)
                        .frame(width: buttonWidth, height: capsuleHeight)
                        .contentShape(.rect)
                }
                .disabled(!tagEnabled)
                .opacity(showsTag ? (tagEnabled ? 1 : 0.45) : 0)
                .animation(!reduceMotion && showsTag ? .easeOut(duration: 0.10).delay(0.08) : nil, value: showsTag)
                .allowsHitTesting(showsTag && tagEnabled)
                .accessibilityHidden(!showsTag)

                ShareLink(item: url) {
                    Label("分享画廊", systemImage: "square.and.arrow.up")
                        .labelStyle(.iconOnly)
                        .frame(width: buttonWidth, height: capsuleHeight)
                        .contentShape(.rect)
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: symbolSize))
            .imageScale(.medium)
            .foregroundStyle(.primary)
        }
    }
}

struct OnlineDetailView: View {
    let services: AppContainer
    let previews: PreviewImageLoader
    let route: GalleryDetailRoute
    let downloads: DownloadCoordinator?
    let readOnly: Bool
    let websiteFavoritesAvailable: Bool
    private let readerPipeline: ImagePipeline?
    private var reference: GalleryReference { route.reference }
    private var scope: SessionScope { route.scope }
    @ObservedObject private var rules = LocalRulesCatalog.shared
    @ObservedObject private var preferences = PreferencesStore.shared
    @State private var temporarilyVisible = false
    @State private var websiteFavorites: RemoteFavoriteEditorModel?
    @State private var websiteFavoriteTask: Task<Void, Never>?
    private enum WebsiteFavoriteSheet: String, Identifiable {
        case edit, choose
        var id: Self { self }
    }
    @State private var websiteFavoriteSheet: WebsiteFavoriteSheet?
    @State private var selectedInformation: GalleryInformation?
    @State private var downloadState:DownloadJobState?
    @State private var archiveDownloadStatus = ArchiveDownloadStatus()
    @Environment(\.scenePhase) private var phase
    @Environment(\.openReader) private var openReader
    @Environment(\.openDetailSearch) private var openDetailSearch
    @State private var showMissingSimilarTitle = false
    @State private var uploaderFeedback: String?
    private enum DownloadSheet: String, Identifiable {
        case destination, archiveQuote
        var id:String { rawValue }
    }
    @State private var downloadSheet:DownloadSheet?
    @State private var model: GalleryDetailViewModel
    @State private var retry = UUID()
    @State private var detailIsVisible = false
    @State private var detailRefreshTask: (id: UUID, work: Task<Void, Never>)?
    @State private var thumbnailRefreshRevision = 0
    @State private var loadedTicket: UUID?
    @State private var prefersListCover = true
    @State private var nearThumbnailEnd = false
    @State private var detailScrolled = false
    @State private var thumbnailPagination = AutomaticPagination()
    @State private var firstSummaryEntrance: PageEntranceBatch<DetailEntrancePart>?
    @State private var firstContentEntrance: PageEntranceBatch<DetailEntrancePart>?
    @State private var hasPresentedSummary = false
    @State private var hasPresentedContent = false
    @State private var summaryEntrancePlayer = PageEntrancePlayer()
    @State private var bodyEntrancePlayer = PageEntrancePlayer()
    @State private var previewEntrancePlayer = PageEntrancePlayer()

    private enum DetailEntrancePart: Hashable, Sendable {
        case uploader, subtitle, rating, reading, information, actions, tag(Int), accessNote, previews, footer
    }
    @ScaledMetric(relativeTo: .footnote) private var footerMessageHeight: CGFloat = 36
    @ScaledMetric(relativeTo: .caption) private var tagFontSize = DetailTagMetrics.fontSize
    @State private var savedPage: PageIndex?
    @State private var interactionSheet: GalleryInteractionSheet.Destination?
    @State private var localFavorites: LocalFavoritesViewModel
    init(services: AppContainer, previews: PreviewImageLoader, route: GalleryDetailRoute,
        downloads: DownloadCoordinator? = nil, readOnly: Bool = false, router: GalleryDetailRouter? = nil,
        websiteFavoritesAvailable: Bool, readerPipeline: ImagePipeline? = nil) {
        self.route = route
        self.readerPipeline = readerPipeline
        self.readOnly = readOnly
        self.websiteFavoritesAvailable = websiteFavoritesAvailable && !readOnly
        self.downloads = downloads
        self.services = services
        self.previews = previews
        _model = State(initialValue: GalleryDetailViewModel(repository: services.galleries,
            downloadLibrary: DownloadDetailMetadataService(database: services.database, sessions: services.sessions), router: router))
        _localFavorites = State(initialValue: LocalFavoritesViewModel(database: services.database, sessions: services.sessions, scope: route.scope))
        let request = readOnly ? nil : try? GalleryRequest(reference: route.reference, scope: route.scope)
        _websiteFavorites = State(initialValue: request.map {
            RemoteFavoriteEditorModel(repository: services.remoteFavorites, sessions: services.sessions, request: $0)
        })
    }
    private var showsBlockedNotice: Bool {
        guard let detail = model.detail else { return false }
        return !temporarilyVisible && (rules.snapshots[scope.storage.accountID] == nil ||
            rules.decision(detail.summary, account: scope.storage.accountID, tags: detail.tags).hidden)
    }
    private var initialSummary: GallerySummary? {
        guard let summary = model.unavailableSummary ?? route.summary,
              summary.reference.key.galleryID == reference.key.galleryID,
              rules.snapshots[scope.storage.accountID] != nil,
              !rules.decision(summary, account: scope.storage.accountID).hidden else { return nil }
        return summary
    }

    private var canPresentSummary: Bool {
        !showsBlockedNotice && (model.detail != nil || initialSummary != nil)
    }

    private var canPresentContent: Bool { model.detail != nil && !showsBlockedNotice }
    private var showsTagAction: Bool {
        if model.detail != nil { return canPresentContent }
        let account = scope.storage.accountID
        guard model.error == nil, model.unavailableSummary == nil, let summary = initialSummary,
              summary.reference == reference, rules.snapshots[account] != nil else { return false }
        return !rules.decision(summary, account: account).hasUnknown
    }

    private var galleryURL: URL? {
        guard let request = try? GalleryRequest(reference: reference, scope: scope) else { return nil }
        return try? EndpointBuilder().detail(request).url
    }

    var body: some View {
        Group {
            if let detail = model.detail, showsBlockedNotice {
                LocalRuleDetailNotice(summary: detail.summary, tags: detail.tags, account: scope.storage.accountID,
                    revealed: $temporarilyVisible)
            } else if let summary = model.detail?.summary ?? initialSummary {
                let detail = hasPresentedContent ? model.detail : nil
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        detailHeader(summary, detail: detail)
                        if let detail {
                            if let error = model.error {
                                HStack {
                                    Text(detailError(error)).font(.footnote).foregroundStyle(.secondary)
                                    Spacer()
                                    Button("重试刷新") { Task { await refreshVisibleDetail() } }
                                }
                            }
                            detailContent(detail)
                        } else {
                            loadStatus
                        }
                    }
                    .padding().background(NativeMainScrollAnchor())
                }.background(Color(uiColor:.systemGroupedBackground)).refreshable { await refreshVisibleDetail() }
                .onScrollPhaseChange { _, phase in
                    if phase == .tracking || phase == .interacting { detailScrolled = true; loadThumbnailsNearEnd() }
                }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y > 0 &&
                        geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 350
                } action: { _, nearEnd in
                    nearThumbnailEnd = nearEnd
                    if nearEnd { loadThumbnailsNearEnd() }
                }
            } else {
                loadStatus
            }
        }
        .sheet(item: $selectedInformation) { information in
            GalleryInfoView(information: information, websiteFavorites: websiteFavoritesAvailable ? websiteFavorites : nil)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(item:$downloadSheet) { selected in
            switch selected {
            case .destination:
                if let downloads,let detail=model.detail {
                    DownloadDestinationSheet(summary:detail.summary,metadata:model.downloadMetadata ?? .unknown,galleryInfo:model.downloadGalleryInfo,coordinator:downloads,database:services.database,sessions:services.sessions,scope:scope)
                }
            case .archiveQuote:
                if let request=try? GalleryRequest(reference:reference,scope:scope),let detail=model.detail {
                    ArchiveQuoteSheet(services:services,request:request,summary:detail.summary,
                                      metadata:model.downloadMetadata ?? .unknown,galleryInfo:model.downloadGalleryInfo)
                }
            }
        }
        .sheet(item: $interactionSheet) { destination in
            if let request = try? GalleryRequest(reference: reference, scope: scope) {
                GalleryInteractionSheet(destination: destination, request: request, services: services,
                    detail: model.detail, ratingSnapshot: model.ratingSnapshot, ratingPreparation: model.ratingPreparation,
                    onReadback: { readback in model.acceptInteractionReadback(readback, scope: scope) },
                    onRating: { update in model.acceptRating(update) },
                    onRatingRead: { readback in model.acceptRatingRead(readback, request: request) })
            }
        }
        .onChange(of: preferences.value.automaticallyLoadsNextPage) { _, enabled in
            if enabled { loadThumbnailsNearEnd() }
            else { thumbnailPagination.cancelPending() }
        }
        .onAppear { detailIsVisible = true }
        .onDisappear {
            detailIsVisible = false
            cancelDetailRefresh()
            thumbnailPagination.cancel()
            summaryEntrancePlayer.discard(firstSummaryEntrance)
            bodyEntrancePlayer.discard(firstContentEntrance)
            firstSummaryEntrance = nil
            firstContentEntrance = nil
            previewEntrancePlayer.discard(model.thumbnailEntrance)
            cancelWebsiteFavoriteAction()
        }
        .task(id: scope.storage.accountID) { await LocalRulesCatalog.shared.load(scope.storage.accountID) }
        .navigationTitle("画廊详情").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let url = galleryURL {
                if readOnly {
                    ToolbarItem(placement: .topBarTrailing) {
                        ShareLink(item: url) {
                            Label("分享画廊", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
                        }
                    }
                } else {
                    ToolbarItem(placement: .topBarTrailing) {
                        DetailToolbarActions(url: url, showsTag: showsTagAction, tagEnabled: canPresentContent) {
                            interactionSheet = .tags
                        }
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            } else if canPresentContent && !readOnly {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { interactionSheet = .tags } label: {
                        Label("标签", systemImage: "tag").labelStyle(.iconOnly)
                    }
                }
            }
        }
        .task(id: retry) {
            guard loadedTicket != retry else { return }
            let ticket = retry
            await model.load(reference: reference, scope: scope)
            if !Task.isCancelled && ticket == retry { loadedTicket = ticket }
        }
        .onChange(of: model.detail) { _, detail in
            guard let detail, model.context?.scope == scope, detail.summary.reference == reference else { return }
            route.detailReadback?(detail)
        }
        .onChange(of: canPresentSummary, initial: true) { _, ready in
            guard ready, !hasPresentedSummary else { return }
            firstSummaryEntrance = PageEntranceBatch([.uploader, .subtitle, .rating])
            hasPresentedSummary = true
        }
        .onChange(of: canPresentContent, initial: true) { _, ready in
            guard ready, !hasPresentedContent, let detail = model.detail else { return }
            let tagParts = preferences.value.showsGalleryTags ? detail.tags.indices.map(DetailEntrancePart.tag) : []
            let accessNote: [DetailEntrancePart] = readOnly ? [.accessNote] : []
            firstContentEntrance = PageEntranceBatch(
                [.reading, .information, .actions] + tagParts + accessNote + [.previews, .footer], staggerLimit: 6)
            hasPresentedContent = true
        }
        .task(id: activeRatingContext) {
            guard let context = activeRatingContext else { return }
            await loadActiveRating(context)
        }
        .task { await observeReadingProgress() }
        .task { await localFavorites.load() }
        .task(id: websiteFavoritesAvailable) {
            if websiteFavoritesAvailable { await websiteFavorites?.loadStatus() }
        }
        .onChange(of: websiteFavoritesAvailable) { _, available in
            if !available {
                cancelWebsiteFavoriteAction()
                websiteFavoriteSheet = nil
            }
        }
        .task(id:phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                do {
                    guard try await services.sessions.current().scope == scope else { return }
                    let states = try await services.database.galleryDetailDownloadStates(
                        galleryID: reference.key.galleryID, account: scope.storage.accountID)
                    guard !Task.isCancelled, try await services.sessions.current().scope == scope else { return }
                    downloadState = states.pages
                    archiveDownloadStatus = states.archives
                    try await Task.sleep(for:.seconds(2))
                } catch { return }
            }
        }
        .sheet(item: $websiteFavoriteSheet) { destination in
            if let websiteFavorites {
                RemoteFavoriteEditorView(model: websiteFavorites, reuseForm: destination == .choose)
            }
        }
        .alert("暂无可搜索标题", isPresented: $showMissingSimilarTitle) {
            Button("好", role: .cancel) {}
        }
        .alert("上传者", isPresented: Binding(
            get: { uploaderFeedback != nil }, set: { if !$0 { uploaderFeedback = nil } }
        )) {
            Button("好", role: .cancel) { uploaderFeedback = nil }
        } message: {
            Text(uploaderFeedback ?? "")
        }
        .nativeTabPage(routeID: route.id, nonScrolling: model.detail == nil || showsBlockedNotice)
    }
    private var activeRatingContext: RequestContext? {
        guard !readOnly, websiteFavoritesAvailable, let site = model.detailSite, site != scope.storage.site else { return nil }
        return model.context
    }

    private func loadActiveRating(_ context: RequestContext) async {
        guard let request = try? GalleryRequest(reference: reference, scope: context.scope),
              let read = try? await services.galleryInteractions.prepareRating(request: request, reuseRecent: false),
              !Task.isCancelled, activeRatingContext == context,
              (try? await services.sessions.current().scope) == request.scope,
              !Task.isCancelled, activeRatingContext == context else { return }
        model.acceptRatingRead(read, request: request)
    }

    private func observeReadingProgress() async {
        let galleryID = reference.key.galleryID
        let updates = await services.database.watchAccountProgress(galleryID: galleryID, account: scope.storage.accountID)
        for await _ in updates {
            do {
                let progress = try await services.history.load(galleryID: galleryID, scope: scope.storage)
                guard try await services.sessions.current().scope == scope, !Task.isCancelled else { return }
                savedPage = progress?.index
            } catch {
                if Task.isCancelled { return }
            }
        }
    }

    private func refreshVisibleDetail() async {
        guard detailIsVisible else { return }
        if let running = detailRefreshTask {
            await running.work.value
            return
        }

        // The refresh control can cancel its action while the detail is still visible.
        let id = UUID()
        let work = Task { @MainActor in
            guard detailIsVisible, detailRefreshTask?.id == id else { return }
            await refreshDetail()
        }
        detailRefreshTask = (id, work)
        await work.value
        if detailRefreshTask?.id == id { detailRefreshTask = nil }
    }

    private func cancelDetailRefresh() {
        let work = detailRefreshTask?.work
        detailRefreshTask = nil
        work?.cancel()
    }

    private func retryDetailLoad() {
        cancelDetailRefresh()
        retry = UUID()
    }

    private func refreshDetail() async {
        let previous = model.detail
        await model.refresh(reference: reference, scope: scope)
        guard !Task.isCancelled, detailIsVisible else { return }
        thumbnailRefreshRevision += 1
        if let previous, let current = model.detail, previous.summary.coverURL != current.summary.coverURL {
            prefersListCover = false
        }
    }

    @ViewBuilder private var loadStatus: some View {
        if let error = model.error {
            NativeStateView(title: "无法打开画廊", message: detailError(error), symbol: "book.closed",
                action: { retryDetailLoad() })
        } else {
            GalleryListLoadingStatus(title: "正在加载详情…")
        }
    }

    private var cachedDownloadCover: UIImage? {
        guard let item = route.download, let downloads, item.owner == scope.storage.accountID,
              item.completedPages.value > 0 else { return nil }
        let key = LocalDownloadCoverKey(item: item, coordinator: downloads, scope: scope)
        return PreviewBitmaps.shared.downloadCovers.entry(for: key).value
    }

    private func detailCover(_ summary: GallerySummary) -> some View {
        let listURL = route.download == nil ? initialSummary?.coverURL : nil
        let listImage = listURL.flatMap { url in
            let key = PreviewBitmapKey(url: url, scope: scope, size: nil, offset: nil, imagePageURL: nil)
            return PreviewBitmaps.shared.memory.entry(for: key).value
        }
        let url = prefersListCover && listImage != nil ? listURL : summary.coverURL
        return OnlinePreview(url: url, loader: previews, scope: scope,
            showsCachedBitmap: route.summary != nil, placeholder: listImage ?? cachedDownloadCover)
            .frame(width: 108, height: 156)
    }

    @ViewBuilder private func uploaderName(_ name: String) -> some View {
        let label = Text(verbatim: name).font(.caption).foregroundStyle(.secondary)
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            label
        } else {
            Button {
                guard let terms = UploaderSearch.terms(for: name) else {
                    uploaderFeedback = "此姓名含有站点搜索无法准确匹配的字符。"
                    return
                }
                openDetailSearch(terms, scope)
            } label: { label }
            .buttonStyle(.plain)
            .accessibilityHint("搜索这位上传者的画廊")
            .contextMenu {
                Button("屏蔽此上传者", systemImage: "person.crop.circle.badge.minus") {
                    Task {
                        let saved = await LocalRulesCatalog.shared.enableName(name, as: .uploader,
                            scope: scope, sessions: services.sessions)
                        if !saved { uploaderFeedback = "无法保存本地屏蔽规则，请刷新规则后重试。" }
                    }
                }
            }
        }
    }

    private func detailHeader(_ summary: GallerySummary, detail: GalleryDetail?) -> some View {
        let preferred = preferences.value.galleryTitleStyle
        let sourceTitles = detail?.sourceTitles ?? summary.sourceTitles
        let waitingForTitle = route.waitsForInitialJapaneseTitle && preferred == .japanese &&
            detail == nil && sourceTitles == nil && model.error == nil
        let titles = DetailTitlePresentation(sourceTitles: sourceTitles, fallbackTitle: summary.title,
            preferred: preferred, showsSubtitle: preferences.value.showsGallerySubtitle)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                detailCover(summary)
                VStack(alignment: .leading, spacing: 6) {
                    if !waitingForTitle {
                        Text(verbatim: titles.primary).font(.subheadline).foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    if hasPresentedSummary, let uploader = summary.uploader {
                        uploaderName(uploader)
                            .detailSectionEntrance(firstSummaryEntrance?.cue(for: .uploader), player: summaryEntrancePlayer)
                    }
                    Spacer(minLength: 8)
                    if let detail {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) { favoriteButtons(detail); readButton }
                            VStack(alignment: .trailing, spacing: 8) { HStack { favoriteButtons(detail) }; readButton }
                        }.frame(maxWidth: .infinity, alignment: .trailing)
                            .detailSectionEntrance(firstContentEntrance?.cue(for: .reading), player: bodyEntrancePlayer)
                    }
                }.frame(minHeight: 156, alignment: .topLeading).frame(maxWidth: .infinity, alignment: .leading)
            }
            websiteFavoriteFeedback
            if hasPresentedSummary, let secondary = titles.secondary {
                Text(verbatim: secondary).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    .detailSectionEntrance(firstSummaryEntrance?.cue(for: .subtitle), player: summaryEntrancePlayer)
            }
            if let detail {
                let information = GalleryInformation(detail: detail, url: galleryURL)
                GalleryInfoBar(information: information) { selectedInformation = information }
                    .detailSectionEntrance(firstContentEntrance?.cue(for: .information), player: bodyEntrancePlayer)
            }
            if hasPresentedSummary {
                ratingRow(summary)
                    .detailSectionEntrance(firstSummaryEntrance?.cue(for: .rating), player: summaryEntrancePlayer)
            }
        }.padding(10)
    }

    private func ratingRow(_ summary: GallerySummary) -> some View {
        let snapshot = model.ratingSnapshot
        let average = snapshot?.averageRating ?? summary.rating
        let rating = VStack(alignment: .leading, spacing: 3) {
            if let personal = snapshot?.personalRating {
                HStack {
                    GalleryStars(rating: personal)
                    Text(String(format: "我的评分 %.1f", personal))
                }.accessibilityElement(children: .combine)
                if let average { Text(String(format: "网站平均分 %.2f", average)).foregroundStyle(.secondary) }
            } else {
                if snapshot?.hasPersonalRating == true { Text("已评分") }
                if let average {
                    HStack {
                        GalleryStars(rating: average)
                        Text(String(format: "%.1f", average)).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(String(format: "网站平均分 %.1f", average)))
                }
            }
        }
        let dateAndCategory = HStack {
            if let postedAt = summary.postedAt {
                let date = postedAt.formatted(.iso8601.year().month().day())
                Text(date).monospacedDigit()
                    .accessibilityLabel("发布日期 \(date)")
            }
            if let category = summary.category {
                GalleryCategoryBadge(category: category, fontSize: tagFontSize, shape: TagNamespaceColor.tagShape)
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack {
                rating
                Spacer(minLength: 8)
                dateAndCategory
            }
            VStack(alignment: .leading, spacing: 8) {
                rating
                dateAndCategory
            }
        }
        .font(.system(size: tagFontSize))
    }

    private func detailActions(_ detail: GalleryDetail) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 8) {
                ratingAndDownloadActions
                similarAndCommentActions(detail)
            }
            VStack(alignment: .leading, spacing: 8) {
                if !readOnly || downloads != nil {
                    HStack(alignment: .top, spacing: 8) { ratingAndDownloadActions }
                }
                HStack(alignment: .top, spacing: 8) { similarAndCommentActions(detail) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        .appAccentTint()
    }

    @ViewBuilder private var ratingAndDownloadActions: some View {
        if !readOnly {
            let rated = model.ratingSnapshot?.hasPersonalRating == true
            Button { interactionSheet = .rating } label: {
                actionLabel(rated ? "已评分" : "评分", icon: rated ? "star.fill" : "star")
            }
            .accessibilityLabel(rated ? "已评分，打开评分" : "评分")
        }
        if downloads != nil {
            Button { if downloadSheet == nil { downloadSheet = .destination } } label: {
                actionLabel(downloadAppearance.title, icon: downloadAppearance.icon)
            }
            Button { if downloadSheet == nil { downloadSheet = .archiveQuote } } label: {
                actionLabel(archiveDownloadStatus.indicator.actionTitle, icon: "archivebox", badge: archiveDownloadBadge)
            }
            .accessibilityLabel(archiveDownloadAccessibility)
        }
    }

    private var archiveDownloadBadge: String? {
        switch archiveDownloadStatus.indicator {
        case .idle: nil
        case .active: "arrow.down.circle.fill"
        case .completed: "checkmark.circle.fill"
        case .needsAttention: "exclamationmark.circle.fill"
        }
    }

    private var archiveDownloadAccessibility: String {
        var parts: [String] = []
        if archiveDownloadStatus.activeCount > 0 {
            parts.append("\(archiveDownloadStatus.activeCount) 项归档下载中或排队")
        }
        if archiveDownloadStatus.completedCount > 0 {
            parts.append("\(archiveDownloadStatus.completedCount) 项归档下载已完成")
        }
        if archiveDownloadStatus.needsAttentionCount > 0 {
            parts.append("\(archiveDownloadStatus.needsAttentionCount) 项归档下载待处理")
        }
        return parts.isEmpty ? "归档下载" : parts.joined(separator: "，")
    }

    @ViewBuilder private func similarAndCommentActions(_ detail: GalleryDetail) -> some View {
        Button {
            let sourceTitles = detail.sourceTitles ?? detail.summary.sourceTitles
            guard let terms = SimilarGallerySearch.terms(englishTitle: sourceTitles?.gn) else {
                showMissingSimilarTitle = true
                return
            }
            openDetailSearch(terms, scope)
        } label: {
            actionLabel("相似", icon: "photo.on.rectangle.angled")
        }
        .accessibilityLabel("相似画廊")

        NavigationLink(value: OnlineRoute.comments(reference, scope)) {
            actionLabel("评论", icon: "text.bubble")
        }
    }

    private func actionLabel(_ title: String, icon: String, badge: String? = nil) -> some View {
        VStack(spacing: 7) {
            Image(systemName: icon)
                .font(.title2)
                .overlay(alignment: .bottomTrailing) {
                    if let badge {
                        Image(systemName: badge)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .systemBlue))
                            .background(Color(uiColor: .systemBackground), in: Circle())
                            .offset(x: 3, y: 2)
                    }
                }
                .accessibilityHidden(true)
            Text(title).font(.caption).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: 44, maxWidth: 88, minHeight: 60)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func detailContent(_ detail: GalleryDetail) -> some View {
        detailActions(detail)
            .detailSectionEntrance(firstContentEntrance?.cue(for: .actions), player: bodyEntrancePlayer)
        if model.metadataSaveFailed { Text("下载标签未能保存，稍后可刷新详情重试。").font(.footnote).foregroundStyle(.secondary) }
        if localFavorites.error != nil { Text("本地收藏保存或读取失败，请重试。").font(.footnote).foregroundStyle(.secondary) }
        if preferences.value.showsGalleryTags {
            VStack(alignment:.leading,spacing:8) {
                ForEach(Array(detail.tags.enumerated()), id: \.offset) { index, group in
                    TranslatedTagGroupView(group: group, scope: scope)
                        .detailSectionEntrance(firstContentEntrance?.cue(for: .tag(index)), player: bodyEntrancePlayer)
                }
            }.padding(10)
        }
        if readOnly {
            Text("跨站浏览。可在「设置 → 当前账号」切换至此站点，再进行网站操作或下载。")
                .font(.footnote).foregroundStyle(.secondary)
                .detailSectionEntrance(firstContentEntrance?.cue(for: .accessNote), player: bodyEntrancePlayer)
        }
        Text("页面预览").font(.title3.bold())
            .detailSectionEntrance(firstContentEntrance?.cue(for: .previews), player: bodyEntrancePlayer)
        thumbnailGrid
            .matchImageBlockThumbnails(scope: scope) {
                guard let service = services.storage?.imageBlocks else { return ImageBlockMatcher([]) }
                try await previews.validate(scope: scope)
                let matcher = try await service.matcher(owner: scope.storage.accountID)
                try await previews.validate(scope: scope)
                return matcher
            }
        thumbnailFooter
            .detailSectionEntrance(firstContentEntrance?.cue(for: .footer), player: bodyEntrancePlayer)
    }

    private func loadThumbnailsNearEnd() {
        guard detailScrolled, nearThumbnailEnd, !model.loading, !model.loadingMore,
              let context = model.context, let cursor = model.next, model.thumbnailError == nil else { return }
        let trigger = PaginationTrigger.automatic(when: {
            preferences.value.automaticallyLoadsNextPage && detailScrolled && nearThumbnailEnd &&
                !showsBlockedNotice && model.context == context && model.next == cursor && model.thumbnailError == nil
        })
        thumbnailPagination.schedule(trigger) { await model.loadMore(trigger: $0) }
    }
    private var thumbnailFooter: some View {
        VStack(spacing: 8) {
            ZStack {
                if model.loading || model.loadingMore { GalleryListLoadingStatus(title: "正在加载页面预览…") }
                else if model.thumbnailError != nil {
                    Button {
                        if model.next == nil && !model.thumbnails.isEmpty {
                            retryDetailLoad()
                        } else {
                            Task { await model.loadMore() }
                        }
                    } label: {
                        Text("重试页面预览").appAccentForeground()
                    }
                } else if model.next != nil {
                    Button("加载更多页面预览") { Task { await model.loadMore() } }
                } else if !model.thumbnails.isEmpty {
                    Text("已加载全部页面预览").font(.footnote).foregroundStyle(.secondary)
                }
            }.frame(minHeight: 44)
            Text(model.thumbnailError.map(detailError) ?? " ")
                .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                .frame(height: footerMessageHeight)
        }
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
    }
    private var thumbnailGrid: some View {
        let items = model.thumbnails // Immutable snapshot captured by delayed SwiftUI row closures.
        let refreshRevision = thumbnailRefreshRevision
        let rows = (items.count + 2) / 3
        return GeometryReader { geometry in
            let width = max(0, (geometry.size.width - 28) / 3)
            LazyVStack(spacing: 14) {
                ForEach(Array(stride(from: 0, to: items.count, by: 3)), id: \.self) { start in
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(Array(items[start..<min(start + 3, items.count)]), id: \.page.index.value) { item in
                            thumbnailCell(item, refreshRevision: refreshRevision)
                                .frame(width: width, height: DetailPageThumbnail.height)
                        }
                        ForEach(0..<max(0, 3 - (items.count - start)), id: \.self) { _ in
                            Color.clear.frame(width: width, height: DetailPageThumbnail.height)
                        }
                    }
                }
            }
        }.frame(height: CGFloat(rows) * DetailPageThumbnail.height + CGFloat(max(0, rows - 1) * 14))
    }
    private func thumbnailCell(_ item: GalleryThumbnail, refreshRevision: Int) -> some View {
        let allowsBlocking = !readOnly && readerPipeline != nil && services.storage?.imageBlocks != nil
        return DetailPageThumbnail(item: item, scope: scope, previews: previews, refreshRevision: refreshRevision, open: {
            openReader(.online(reference, item.page.index, scope, webtoonHint: readerWebtoonHint))
        }, block: allowsBlocking ? { blockThumbnail(item) } : nil)
        .pageEntrance(model.thumbnailEntrance?.cue(for: item.page.index.value), player: previewEntrancePlayer)
    }

    private func blockThumbnail(_ item: GalleryThumbnail) {
        guard phase == .active, !showsBlockedNotice, !readOnly,
              let readerPipeline, let imageBlocks = services.storage?.imageBlocks else { return }
        let document = ReaderDocument(reference: reference, scope: scope, repository: services.galleries)
        let reader = ReaderViewModel(document: document, pipeline: readerPipeline, database: services.database,
            sessions: services.sessions, index: item.page.index, imageBlocks: imageBlocks)
        let thumbnail = PreviewBitmapKey(url: item.thumbnailURL, scope: scope,
            size: item.thumbnailSize, offset: item.horizontalOffset,
            imagePageURL: item.page.reference.key.site == scope.storage.site ? item.page.pageURL : nil)
        ThumbnailImageBlockActions.shared.submit(item.page, summary: model.detail?.summary,
            reader: reader, thumbnail: thumbnail, previews: previews)
    }

    private var websiteFavoriteActionEnabled: Bool {
        websiteFavoritesAvailable && websiteFavoriteSheet == nil && websiteFavoriteTask == nil && websiteFavorites?.busy == false
    }

    private func activateWebsiteFavorite() {
        guard websiteFavoriteActionEnabled else { return }
        if preferences.value.quickWebsiteFavorite {
            performWebsiteFavorite { model in
                if await model.quickAdd(), !Task.isCancelled { websiteFavoriteSheet = .choose }
            }
        } else {
            websiteFavoriteSheet = .edit
        }
    }

    private func chooseWebsiteFavorite() {
        guard websiteFavoriteActionEnabled else { return }
        websiteFavoriteSheet = .edit
    }

    private func performWebsiteFavorite(_ action: @escaping @MainActor (RemoteFavoriteEditorModel) async -> Void) {
        guard websiteFavoriteActionEnabled, let websiteFavorites else { return }
        websiteFavoriteTask = Task {
            defer { if !Task.isCancelled { websiteFavoriteTask = nil } }
            await action(websiteFavorites)
        }
    }

    private func cancelWebsiteFavoriteAction() {
        websiteFavoriteTask?.cancel()
        websiteFavoriteTask = nil
    }

    @ViewBuilder private var websiteFavoriteFeedback: some View {
        if websiteFavoritesAvailable, let websiteFavorites, let message = websiteFavorites.message {
            VStack(alignment: .leading, spacing: 4) {
                Text(message).foregroundStyle(.secondary)
                if websiteFavorites.canVerify {
                    Button {
                        performWebsiteFavorite { model in _ = await model.load() }
                    } label: {
                        Text("刷新核验").appAccentForeground()
                    }
                    .disabled(!websiteFavoriteActionEnabled)
                }
            }
            .font(.footnote)
        }
    }
    private var downloadAppearance:(icon:String,title:String) {
        switch downloadState {
        case .completed: ("checkmark.circle.fill","已下载")
        case .queued,.resolving,.downloading: ("arrow.down.circle.fill","下载中")
        case .paused: ("pause.circle","已暂停")
        case .waitingForNetwork: ("wifi.exclamationmark","等待网络")
        case .authenticationRequired: ("person.crop.circle.badge.exclamationmark","等待验证")
        case .failed: ("exclamationmark.circle","下载失败")
        case .cancelled: ("xmark.circle","已取消")
        case nil: ("arrow.down.circle","下载画廊")
        }
    }
    @ViewBuilder private func favoriteButtons(_ detail:GalleryDetail) -> some View {
        Button { Task { await localFavorites.set(detail.summary,saved:!localFavorites.contains(reference.key.galleryID)) } } label: {
            VStack(spacing:2) { Image(systemName:localFavorites.contains(reference.key.galleryID) ? "heart.fill" : "heart"); Text("本地").font(.caption2) }.frame(minWidth:38,minHeight:44)
        }.buttonStyle(.plain).foregroundStyle(.orange)
            .accessibilityLabel(localFavorites.contains(reference.key.galleryID) ? "移除本地收藏" : "加入本地收藏")
            .disabled(localFavorites.loading || localFavorites.pending.contains(reference.key.galleryID))
        if websiteFavoritesAvailable, let websiteFavorites {
            WebsiteFavoriteButton(isFavorite: websiteFavorites.form?.isFavorite == true, busy: websiteFavoriteTask != nil,
                enabled: websiteFavoriteActionEnabled, activate: activateWebsiteFavorite, chooseGroup: chooseWebsiteFavorite)
        }
    }
    private var readerWebtoonHint: Bool? {
        guard let detail = model.detail, detail.summary.reference == reference else { return nil }
        return detail.summary.knownWebtoon ?? (WebtoonTag.matches(detail.tags) ? true : nil)
    }

    @ViewBuilder private var readButton:some View {
        if let savedPage {
            Button { openReader(.online(reference, nil, scope, webtoonHint: readerWebtoonHint, prefersDownload: true)) } label: {
                Label("继续 \(savedPage.displayNumber)", systemImage: "book.fill")
            }.buttonStyle(.borderedProminent).appAccentTint()
        } else if let first = try? PageIndex(0) {
            Button { openReader(.online(reference, first, scope, webtoonHint: readerWebtoonHint, prefersDownload: true)) } label: {
                Label("阅读", systemImage: "book.fill")
            }.buttonStyle(.borderedProminent).appAccentTint()
        }
    }

}

private struct DetailPageThumbnail: View {
    private static let imageHeight: CGFloat = 150
    private static let labelHeight: CGFloat = 20
    private static let spacing: CGFloat = 6
    static let height = imageHeight + labelHeight + spacing

    let item: GalleryThumbnail
    let scope: SessionScope
    let previews: PreviewImageLoader
    let refreshRevision: Int
    let open: () -> Void
    let block: (() -> Void)?
    @State private var artworkSize: PixelSize?

    var body: some View {
        Button(action: open) {
            VStack(spacing: Self.spacing) {
                OnlinePreview(url: item.thumbnailURL, loader: previews, scope: scope,
                    size: item.thumbnailSize, offset: item.horizontalOffset, deferUntilVisible: true,
                    imagePageURL: item.page.reference.key.site == scope.storage.site ? item.page.pageURL : nil,
                    fadesWhenReady: true, preparesThumbnailBlockHash: true, refreshRevision: refreshRevision,
                    onBitmapSize: { artworkSize = $0 })
                    .frame(height: Self.imageHeight)
                Text("第 \(item.page.index.displayNumber) 页")
                    .font(.caption).lineLimit(1).frame(height: Self.labelHeight)
                    .pageEntranceDrawing()
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .frame(height: Self.height)
        }
        .buttonStyle(.plain)
        .contentShape(.contextMenuPreview, ArtworkShape(size: artworkSize ?? item.thumbnailSize))
        .contextMenu {
            if let block { Button("加入图像屏蔽", systemImage: "hand.raised", action: block) }
        }
    }

    private struct ArtworkShape: Shape {
        let size: PixelSize?

        func path(in rect: CGRect) -> Path {
            let imageBounds = CGRect(x: rect.minX, y: rect.minY,
                width: rect.width, height: min(rect.height, DetailPageThumbnail.imageHeight))
            guard let size, !imageBounds.isEmpty else { return Path(imageBounds) }
            let fitted = GalleryMosaicGeometry.fittedImageSize(size, within: imageBounds.size)
            return Path(roundedRect: CGRect(x: imageBounds.midX - fitted.width / 2,
                y: imageBounds.midY - fitted.height / 2, width: fitted.width, height: fitted.height),
                cornerRadius: 4)
        }
    }
}

struct OnlinePreview: View {
    let url: URL?
    let loader: PreviewImageLoader
    let scope: SessionScope
    let deferUntilVisible: Bool
    let showsCachedBitmap: Bool
    let fadesWhenReady: Bool
    let placeholder: UIImage?
    private let preparesThumbnailBlockHash: Bool
    private let refreshRevision: Int
    private let mosaicArtwork: GalleryMosaicArtwork?
    private let libraryCoverSource: DetailTransitionSource?
    @Environment(\.libraryZoomSources) private var libraryZoomSources
    @Environment(\.pageThumbnailImageRules) private var pageThumbnailImageRules
    private let onBitmapSize: ((PixelSize) -> Void)?
    private let key: PreviewBitmapKey
    private let bitmap: PreviewRenderMemory<PreviewBitmapKey, UIImage>.Entry
    @State private var isVisible = false
    @State private var validated = false
    @State private var lastRequest: PreviewBitmapKey?
    @State private var failure: String?
    @State private var retryRevision = 0
    @State private var thumbnailHash: ThumbnailHash?

    private struct ThumbnailHashRequest: Equatable {
        let key: PreviewBitmapKey
        let image: ObjectIdentifier
    }
    private struct ThumbnailHash {
        let request: ThumbnailHashRequest
        let value: ImagePerceptualHash?
    }

    private struct PreviewTask: Hashable {
        let key: PreviewBitmapKey
        let visible: Bool
        let needsBitmap: Bool
        let retryRevision: Int
    }
    init(url: URL?, loader: PreviewImageLoader, scope: SessionScope, size: PixelSize? = nil,
         offset: NonnegativeCount? = nil, deferUntilVisible: Bool = false, imagePageURL: URL? = nil,
         showsCachedBitmap: Bool = false, placeholder: UIImage? = nil, fadesWhenReady: Bool = false,
         preparesThumbnailBlockHash: Bool = false, refreshRevision: Int = 0,
         libraryCoverSource: DetailTransitionSource? = nil,
         mosaicArtwork: GalleryMosaicArtwork? = nil, onBitmapSize: ((PixelSize) -> Void)? = nil) {
        self.url = url; self.loader = loader; self.scope = scope; self.deferUntilVisible = deferUntilVisible
        self.showsCachedBitmap = showsCachedBitmap
        self.fadesWhenReady = fadesWhenReady
        self.preparesThumbnailBlockHash = preparesThumbnailBlockHash
        self.refreshRevision = refreshRevision
        self.placeholder = placeholder
        self.mosaicArtwork = mosaicArtwork
        self.libraryCoverSource = libraryCoverSource
        self.onBitmapSize = onBitmapSize
        key = PreviewBitmapKey(url: url, scope: scope, size: size, offset: offset, imagePageURL: imagePageURL)
        bitmap = PreviewBitmaps.shared.memory.entry(for: key)
    }
    var body: some View {
        let mayShowCached = (showsCachedBitmap || fadesWhenReady) && failure == nil
        let loadedImage = (lastRequest == key && validated || mayShowCached) ? bitmap.value : nil
        let hashRequest = thumbnailHashRequest(for: loadedImage)
        let (renderedImage, blocked) = visibleImage(loadedImage, request: hashRequest)
        let needsSize = mosaicArtwork != nil || onBitmapSize != nil || (libraryCoverSource != nil && libraryZoomSources != nil)
        let renderedSize = needsSize ? renderedImage?.cgImage.flatMap {
            try? PixelSize(width: $0.width, height: $0.height)
        } : nil
        Group {
            if blocked {
                VStack(spacing: 3) {
                    Image(systemName: "eye.slash")
                    Text("已屏蔽")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .combine)
                .pageEntranceDrawing()
            } else if fadesWhenReady {
                PreviewImageArrival(key: key, ready: renderedImage != nil, memory: PreviewBitmaps.shared.memory) { opacity in
                    artwork(renderedImage, size: renderedSize, opacity: opacity)
                }
            } else {
                artwork(renderedImage, size: renderedSize, opacity: 1)
            }
        }
        .clipped()
        .onChange(of: renderedSize, initial: true) { _, size in
            if let size { onBitmapSize?(size) }
        }
        .onGeometryChange(for: Bool.self) { geometry in
            let frame = geometry.frame(in: .global)
            return frame.maxY > -700 && frame.minY < UIScreen.main.bounds.height + 700
        } action: { nearViewport in
            if deferUntilVisible { isVisible = nearViewport }
        }
        .task(id: hashRequest) {
            guard let hashRequest, let loadedImage, thumbnailHash?.request != hashRequest else { return }
            let value = await ReaderImageDecoder.perceptualHash(loadedImage)
            guard !Task.isCancelled, bitmap.value === loadedImage else { return }
            thumbnailHash = ThumbnailHash(request: hashRequest, value: value)
        }
        .onChange(of: refreshRevision) { _, revision in
            guard lastRequest == key, failure != nil, bitmap.value == nil else { return }
            failure = nil
            retryRevision = revision
        }
        .task(id: PreviewTask(key: key, visible: !deferUntilVisible || isVisible,
                              needsBitmap: bitmap.value == nil, retryRevision: retryRevision)) {
            // Offscreen cells keep a lightweight observable slot. Its image is
            // owned/evicted by the shared byte-bounded LRU, not unbounded State.
            if lastRequest != key { lastRequest = key; validated = false; failure = nil }
            guard !deferUntilVisible || isVisible, url != nil else { return }
            do {
                try await loader.validate(scope: scope)
                try Task.checkCancellation(); validated = true
                if bitmap.value != nil { PreviewBitmaps.shared.memory.touch(key); return }
                guard failure == nil else { return }
                let decoded = try await PreviewRasterDecoder.shared.image(for: key, loader: loader)
                try await loader.validate(scope: scope)
                try Task.checkCancellation()
                PreviewBitmaps.shared.memory.insert(UIImage(cgImage: decoded), for: key, cost: decoded.bytesPerRow * decoded.height)
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                switch error as? AppError {
                case .accessDenied: failure = "P_FETCH_DENIED"
                case .imageExpired: failure = "P_FETCH_EXPIRED"
                case .unsupportedContent: failure = "P_FORMAT_OR_SIZE"
                case .parseMismatch: failure = "P_CROP"
                case .transport(let code): failure = "P_NETWORK_\(code)"
                case .httpStatus(let status): failure = "P_HTTP_\(status)"
                case .staleSession: validated = false; failure = "P_SESSION"
                default: failure = "P_FETCH_FAILED"
                }
                if let failure, let code = AppDiagnosticCode.existingReaderCode(failure) {
                    AppLog.shared.scheduleOperation(area: "reader", phase: "preview", outcome: .failed(code))
                }
            }
        }
    }

    private func thumbnailHashRequest(for image: UIImage?) -> ThumbnailHashRequest? {
        guard let rules = pageThumbnailImageRules, let image else { return nil }
        if !preparesThumbnailBlockHash {
            guard case .ready(let matcher) = rules, matcher.hasPerceptualRules else { return nil }
        }
        return ThumbnailHashRequest(key: key, image: ObjectIdentifier(image))
    }

    private func visibleImage(_ image: UIImage?, request: ThumbnailHashRequest?) -> (UIImage?, Bool) {
        guard let rules = pageThumbnailImageRules else { return (image, false) }
        guard case .ready(let matcher) = rules else { return (nil, false) }
        // Prepare detail thumbnails before displaying them so the first rule can be applied without blanking the grid.
        guard preparesThumbnailBlockHash || matcher.hasPerceptualRules else { return (image, false) }
        guard let request, let thumbnailHash, thumbnailHash.request == request else { return (nil, false) }
        let blocked = matcher.match(.init(perceptualHash: thumbnailHash.value)) != nil
        return (blocked ? nil : image, blocked)
    }

    private func artwork(_ image: UIImage?, size: PixelSize?, opacity: Double) -> some View {
        GeometryReader { geometry in
            Group {
                if let mosaicArtwork {
                    mosaicArtwork.content(image: image, pixelSize: size, in: geometry.size, opacity: opacity,
                                          hostsNativeCover: !deferUntilVisible || isVisible) {
                        placeholderContent
                    }
                } else if let libraryCoverSource, let libraryZoomSources {
                    let fitted = size.map { GalleryMosaicGeometry.fittedImageSize($0, within: geometry.size) }
                        ?? geometry.size
                    LibraryUIKitCover(source: libraryCoverSource, registry: libraryZoomSources, size: fitted,
                                     content: standardArtwork(image, opacity: opacity))
                } else {
                    standardArtwork(image, opacity: opacity)
                }
            }.frame(width: geometry.size.width, height: geometry.size.height)
        }
    }

    @ViewBuilder private func standardArtwork(_ image: UIImage?, opacity: Double) -> some View {
        if let image {
            Image(uiImage: image).resizable().scaledToFit()
                .previewImageOpacity(opacity)
                .pageEntranceDrawing()
        } else {
            placeholderContent.pageEntranceDrawing()
        }
    }

    @ViewBuilder private var placeholderContent: some View {
        if let placeholder {
            Image(uiImage: placeholder).resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 4))
        } else if let failure {
            VStack {
                Image(systemName: "photo.badge.exclamationmark")
                Text(failure).font(.caption2).multilineTextAlignment(.center)
            }
            .foregroundStyle(.secondary)
        } else if url == nil {
            Image(systemName: "photo").foregroundStyle(.secondary)
        } else {
            ProgressView()
        }
    }
}

private func detailError(_ error: AppError) -> String {
    switch error {
    case .notFound, .httpStatus(404), .httpStatus(410): "当前站点无法找到该画廊，可能仅在另一站点可用，或已被删除。"
    case .accessDenied: "当前账号或站点不允许访问该画廊。"
    case .authenticationRequired, .staleSession: "会话已变化或需要验证，请返回账号设置检查。"
    case .parseMismatch, .unsupportedContent: "暂时无法识别该详情或页面预览结构，请重试。"
    case .rateLimited: "请求较频繁，请稍后重试。"
    case .quotaExceeded: "图片配额已用完，请稍后重试。"
    case .gallerySite(let issue):
        switch issue {
        case .contentWarning: "网站仍显示内容警告，暂时无法加载这部画廊。"
        case .removed: "网站已移除这部画廊。"
        case .copyrightRestricted: "这部画廊因版权限制无法访问。"
        case .emptyResponse: "网站返回了空页面，请检查账号的站点访问权限。"
        case .ipRestricted: "网站限制了当前网络的访问，请稍后重试。"
        case .browserChallenge: "网站要求在浏览器中完成访问验证。"
        case .serverError: "网站处理详情时发生错误，请稍后重试。"
        }
    default: "网络请求未完成，请检查连接后重试。"
    }
}

struct OnlineDestination: View {
    let route: OnlineRoute
    @ObservedObject var model: OnlineLibraryModel
    var context:LinkBrowseContext? = nil
    var searchNavigation: NativeSearchPage.Navigation? = nil
    let isCoveredByChild: @MainActor () -> Bool
    let isCurrentSearchResult: @MainActor () -> Bool
    let openDownloadDetail: @MainActor (DownloadLibraryItem, DetailTransitionSource?) -> Void
    let onDownloadSelectionChange: @MainActor (Bool) -> Void
    private var activeScope:SessionScope? { context?.scope ?? model.state?.scope }
    private var services:AppContainer? {context?.services ?? model.services}
    private var previews:PreviewImageLoader {context?.previews ?? model.previews}
    var body: some View {
        Group {
            switch route {
            case .appLogs:
                AppLogSettingsView()
            case .comments(let reference,let scope):
                if let services=self.services,activeScope==scope,model.canRequestNetwork {
                    GalleryCommentsView(services:services,reference:reference,scope:scope,page:nil,readOnly:context != nil)
                } else {NativeStateView(title:"会话已变化",message:"请返回后重新打开评论。",symbol:"text.bubble")}

            case .downloadFolder(let target, let scope):
                if let services = self.services, let coordinator = model.downloads, activeScope == scope {
                    DownloadsView(coordinator: coordinator, database: services.database, repository: services.downloadLibrary,
                        scope: scope, sessions: services.sessions, target: target, metadataRefresh: services.downloadMetadataRefresh,
                        openDownloadDetail: openDownloadDetail, onSelectionModeChange: onDownloadSelectionChange)
                } else { Text("会话已变化，请重新打开下载。") }
            case .downloadDetail(let detail):
                if let services, let coordinator = model.downloads, activeScope == detail.scope {
                    DownloadDetailView(route: detail, coordinator: coordinator, database: services.database,
                        sessions: services.sessions, openDownloadDetail: { item in openDownloadDetail(item, nil) }).id(detail.id)
                } else {
                    NativeStateView(title: "会话已变化", message: "请返回下载列表重新打开。", symbol: "info.circle")
                        .nativeTabPage(routeID: detail.id, nonScrolling: true)
                }
            case .searchResults(let search):
                if let services, let searchNavigation, activeScope == search.scope, model.canRequestNetwork {
                    SearchResultsView(services: services, previews: previews, route: search,
                        searchNavigation: searchNavigation, isCurrent: isCurrentSearchResult).id(search.id)
                } else {
                    NativeStateView(title: "会话已变化", message: "请返回后重新搜索。", symbol: "magnifyingglass")
                        .nativeTabPage(routeID: search.id, nonScrolling: true)
                }
            case .favorites(let scope):
                if let services, activeScope == scope {
                    FavoritesView(services: services, scope: scope, previews: previews,
                        websiteAvailable: model.canRequestNetwork && model.state?.authentication == .authenticated,
                        isCoveredByChild: isCoveredByChild).id(scope)
                } else {
                    NativeStateView(title: "会话已变化", message: "请返回后重新打开收藏夹。", symbol: "star")
                }
            case .history(let scope):
                if let services = self.services, activeScope == scope {
                    OnlineHistoryView(services: services, scope: scope, previews: previews)
                } else { NativeStateView(title: "会话已变化", message: "请返回后重新打开历史。", symbol: "clock") }
            case .detail(let detail):
                if let services, activeScope == detail.scope, model.canRequestNetwork {
                    OnlineDetailView(services: services, previews: previews, route: detail,
                        downloads: context == nil ? model.downloads : nil, readOnly: context != nil,
                        router: context == nil ? model.detailRouter : nil,
                        websiteFavoritesAvailable: model.state?.authentication == .authenticated,
                        readerPipeline: context == nil ? model.readerPipeline : nil).id(detail.id)
                } else {
                    NativeStateView(title: "会话已变化", message: "请返回列表重新打开。", symbol: "person.crop.circle")
                        .nativeTabPage(routeID: detail.id, nonScrolling: true)
                }
            }
        }
    }
}
