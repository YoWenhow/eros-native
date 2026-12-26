import SwiftUI
import UIKit
import ErosCore
import ErosServices

struct GalleryMosaicLayout: Layout {
    let style: GalleryMosaicStyle
    let columns: Int

    struct Cache {
        var width: CGFloat = 0
        var plan: GalleryMosaicGeometry?
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    private func plan(width: CGFloat, subviews: Subviews) -> GalleryMosaicGeometry {
        let columnWidth = GalleryMosaicGeometry.columnWidth(in: width, columns: columns, style: style)
        let proposedItem = ProposedViewSize(width: columnWidth, height: nil)
        return GalleryMosaicGeometry(width: width, columns: columns, style: style,
            itemHeights: subviews.map { $0.sizeThatFits(proposedItem).height })
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let fallback = CGFloat(columns) * 120 + CGFloat(max(0, columns - 1)) * style.spacing
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? fallback
        let plan = plan(width: width, subviews: subviews)
        cache.width = width
        cache.plan = plan
        return CGSize(width: width, height: plan.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let measured = cache.width == bounds.width ? cache.plan : nil
        let plan = measured ?? plan(width: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, plan.frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(width: frame.width, height: nil))
        }
    }
}

enum GalleryCollectionRowID: Hashable {
    case artwork
}

struct GalleryCollectionList<Source: Equatable, Content: View>: View {
    let source: Source
    var searching = false
    var didAppear: (@MainActor () -> Void)? = nil
    @ViewBuilder let content: (GalleryFeedPresentation, GalleryFeedViewport) -> Content
    @ObservedObject private var preferences = PreferencesStore.shared
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var presented: GalleryFeedPresentation?
    @State private var viewport = GalleryFeedViewport()

    private var preferred: GalleryFeedPresentation {
        guard let style = GalleryMosaicStyle(preferences.value.galleryListLayout) else { return .list }
        return .mosaic(style, columns: verticalSizeClass == .compact ? 6 : 3)
    }

    var body: some View {
        let presentation = presented ?? preferred
        ScrollViewReader { proxy in
            List { content(presentation, viewport) }
                .onAppear { restore(presentation, with: proxy) }
                .onChange(of: searching) { _, active in
                    viewport.searchChanged(active: active, in: presentation)
                    if !active { restore(presentation, with: proxy) }
                }
                .task(id: presentation) { restore(presentation, with: proxy) }
                .background {
                    if let didAppear {
                        GalleryReturnAppearance {
                            viewport.resumeDetailReturn(in: presentation)
                            didAppear()
                        }.frame(width: 0, height: 0)
                    }
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .tracking || phase == .interacting { viewport.discardRestore() }
                }
        }
        .onChange(of: preferred, initial: true) { _, next in
            if let presented, presented != next { viewport.capture(from: presented, to: next) }
            presented = next
        }
        .onChange(of: source) { viewport.clear() }
    }

    private func restore(_ presentation: GalleryFeedPresentation, with proxy: ScrollViewProxy) {
        guard let gallery = viewport.keyToRestore(in: presentation),
              !viewport.alignIfReady(in: presentation) else { return }
        if presentation == .list {
            proxy.scrollTo(gallery, anchor: .top)
        } else {
            proxy.scrollTo(GalleryCollectionRowID.artwork, anchor: .top)
        }
    }
}

struct GalleryMosaicTile<Menu: View>: View {
    let summary: GallerySummary
    let scope: SessionScope
    let previews: PreviewImageLoader
    let style: GalleryMosaicStyle
    let source: DetailTransitionSource?
    let downloadStatus: GalleryDownloadStatus?
    let accessibilityDetails: String?
    let loadsMissingTitles: Bool
    let waitingForExternalTitle: Bool
    let openDetail: () -> Void
    let openTitle: (() -> Void)?
    let openResolvedDetail: ((GallerySummary) -> Void)?
    let menu: () -> Menu
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var visible = false
    @State private var measuredCover: MeasuredCover?

    private struct MeasuredCover: Equatable {
        let key: PreviewBitmapKey
        let size: PixelSize
    }

    private let previewKey: PreviewBitmapKey
    private let initialSize: PixelSize?

    init(summary: GallerySummary, scope: SessionScope, previews: PreviewImageLoader, style: GalleryMosaicStyle,
         source: DetailTransitionSource? = nil, downloadStatus: GalleryDownloadStatus? = nil,
         accessibilityDetails: String? = nil, loadsMissingTitles: Bool = true,
         waitingForExternalTitle: Bool = false, openDetail: @escaping () -> Void, openTitle: (() -> Void)? = nil,
         openResolvedDetail: ((GallerySummary) -> Void)? = nil,
         @ViewBuilder menu: @escaping () -> Menu) {
        self.summary = summary
        self.scope = scope
        self.previews = previews
        self.style = style
        self.source = source
        self.downloadStatus = downloadStatus
        self.accessibilityDetails = accessibilityDetails
        self.loadsMissingTitles = loadsMissingTitles
        self.waitingForExternalTitle = waitingForExternalTitle
        self.openDetail = openDetail
        self.openTitle = openTitle
        self.openResolvedDetail = openResolvedDetail
        self.menu = menu
        let key = PreviewBitmapKey(url: summary.coverURL, scope: scope, size: nil, offset: nil, imagePageURL: nil)
        previewKey = key
        initialSize = GalleryMosaicCoverSizes.shared.sizes.value(for: key)
    }

    private var language: String? { GalleryLanguageBadge.code(for: summary.listTags ?? []) }
    @Environment(\.readingList) private var reading
    private var readingLabel: String? {
        guard openTitle == nil, let count = summary.pageCount?.value,
              let page = reading?.page(summary.reference.key.galleryID, scope: scope, total: count) else { return nil }
        return "\(page)/\(count)"
    }
    private var pages: Int? { summary.pageCount?.value }
    private var knownCoverSize: PixelSize? {
        measuredCover?.key == previewKey ? measuredCover?.size : initialSize
    }
    private var isTaggedWebtoon: Bool { summary.knownWebtoon == true }

    var body: some View {
        GalleryTitleView(summary: summary, scope: scope, loadsMissingTitles: loadsMissingTitles && visible,
                         waitsForJapaneseTitle: loadsMissingTitles, waitingForExternalTitle: waitingForExternalTitle,
                         titleAndSource: { title, sourceTitles in
            let activateDetail = {
                if let openResolvedDetail {
                    let resolved = sourceTitles.flatMap { try? summary.withSourceTitles($0) } ?? summary
                    openResolvedDetail(resolved)
                } else {
                    openDetail()
                }
            }

            if style == .grid, let openTitle {
                VStack(alignment: .leading, spacing: 4) {
                    coverButton(title: title, action: activateDetail)
                    Button(action: openTitle) {
                        caption(title)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(accessibilityLabel("继续阅读：" + title, details: accessibilityDetails))
                    .galleryDownloadAccessibility(downloadStatus)
                }
            } else if style == .grid {
                Button(action: activateDetail) {
                    VStack(alignment: .leading, spacing: 4) {
                        cover
                        caption(title)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(coverAccessibilityLabel(title))
                .galleryDownloadAccessibility(downloadStatus)
                .contextMenu { menu() }
            } else {
                coverButton(title: title, action: activateDetail)
            }
        })
        .onGeometryChange(for: Bool.self) { geometry in
            let frame = geometry.frame(in: .global)
            return frame.maxY > 0 && frame.minY < UIScreen.main.bounds.height
        } action: { isVisible in
            if loadsMissingTitles { visible = isVisible }
        }
    }

    private func coverButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { cover.contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityLabel(coverAccessibilityLabel(title))
            .galleryDownloadAccessibility(downloadStatus)
            .contextMenu { menu() }
    }

    private func coverAccessibilityLabel(_ title: String) -> String {
        let pageLabel = readingLabel.map { "阅读 \($0) 页" } ?? pages.map { "\($0) 页" }
        let details = [language, pageLabel, style == .waterfall ? accessibilityDetails : nil]
            .compactMap { $0 }.joined(separator: "，")
        return accessibilityLabel("打开画廊详情：" + title, details: details)
    }

    private func accessibilityLabel(_ title: String, details: String?) -> String {
        guard let details, !details.isEmpty else { return title }
        return title + "，" + details
    }

    private func caption(_ title: String) -> some View {
        Text(verbatim: title).font(.subheadline)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .pageEntranceDrawing()
    }

    private var cover: some View {
        let ratio = GalleryMosaicGeometry.coverAspectRatio(
            knownCoverSize, style: style, isTaggedWebtoon: isTaggedWebtoon
        )
        return Color.clear.aspectRatio(ratio, contentMode: .fit)
            .overlay {
                OnlinePreview(url: summary.coverURL, loader: previews, scope: scope,
                              deferUntilVisible: true, showsCachedBitmap: true, fadesWhenReady: true,
                              mosaicArtwork: GalleryMosaicArtwork(category: summary.category, language: language,
                                  pageCount: style == .grid ? pages : nil, readingLabel: readingLabel, source: source,
                                  knownSize: knownCoverSize, isTaggedWebtoon: isTaggedWebtoon),
                              onBitmapSize: rememberCover)
                    .id(previewKey)
            }
            .accessibilityHidden(true)
    }

    private func rememberCover(_ size: PixelSize) {
        let measured = MeasuredCover(key: previewKey, size: size)
        guard measuredCover != measured else { return }
        measuredCover = measured
        GalleryMosaicCoverSizes.shared.sizes.insert(size, for: previewKey, cost: 1)
    }
}

/// Reuse footprints when returning to an alternate layout after a mode switch. No bitmaps are retained here.
@MainActor private final class GalleryMosaicCoverSizes {
    static let shared = GalleryMosaicCoverSizes()
    var sizes = ReaderMemoryCache<PreviewBitmapKey, PixelSize>(maximumCost: 512, maximumCount: 512)
}

@MainActor
struct GalleryMosaicArtwork {
    let category: String?
    let language: String?
    let pageCount: Int?
    let readingLabel: String?
    let source: DetailTransitionSource?
    let knownSize: PixelSize?
    let isTaggedWebtoon: Bool

    @ViewBuilder func content<Placeholder: View>(
        image: UIImage?,
        pixelSize: PixelSize?,
        in bounds: CGSize,
        opacity: Double,
        hostsNativeCover: Bool,
        @ViewBuilder placeholder: () -> Placeholder
    ) -> some View {
        let size = GalleryMosaicGeometry.coverSourceSize(pixelSize, knownSize: knownSize, within: bounds)
        let artwork = ZStack {
            if let image {
                if pixelSize != nil {
                    Image(uiImage: image).resizable()
                        .frame(width: size.width, height: size.height)
                        .previewImageOpacity(opacity)
                        .pageEntranceDrawing()
                        .overlay {
                            GalleryMosaicCornerBadges(category: category, language: language, pageCount: pageCount, readingLabel: readingLabel, size: size)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            } else {
                // Keep the existing placeholder layout even when the source
                // footprint uses a previously measured image aspect ratio.
                placeholder().frame(width: bounds.width, height: bounds.height).pageEntranceDrawing()
            }
        }
        .frame(width: size.width, height: size.height)

        Group {
            // The source stays mounted while the bitmap loads, fails, or is evicted.
            if let source {
                GalleryCoverSource(source: source, nativeSize: hostsNativeCover ? size : nil) { artwork }
            } else {
                artwork
            }
        }
        .background {
            if size.width < bounds.width,
               GalleryMosaicGeometry.usesWebtoonCoverSlot(pixelSize ?? knownSize, isTaggedWebtoon: isTaggedWebtoon) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.primary.opacity(0.10))
                    .frame(width: bounds.width, height: bounds.height)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct GalleryMosaicCornerBadges: View {
    let category: String?
    let language: String?
    let pageCount: Int?
    let readingLabel: String?
    let size: CGSize
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if let language, size.height >= 17 {
                badge(language, color: category.flatMap { GalleryCategoryPalette.color(for: $0, scheme: scheme) })
            }
            if (pageCount != nil || readingLabel != nil), size.height >= (language == nil ? 17 : 34) {
                Group {
                    if let readingLabel, size.width >= CGFloat(readingLabel.count * 7 + 10) {
                        badge(readingLabel, color: nil)
                    } else if let pageCount { badge(String(pageCount), color: nil) }
                }
                    .frame(maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .padding(2)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func badge(_ text: String, color: Color?) -> some View {
        ViewThatFits(in: .horizontal) {
            Text(verbatim: text).font(.system(size: 10, weight: .semibold).monospacedDigit())
                .fixedSize().foregroundStyle(.white)
                .padding(.horizontal, 3).padding(.vertical, 1)
                .background {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(contrast == .increased ? .black : (color ?? .black))
                        .overlay { RoundedRectangle(cornerRadius: 3).fill(.black.opacity(0.64)) }
                }
            Color.clear.frame(width: 0, height: 0)
        }
    }
}

/// didAppear is delivered after a completed native return, and is not delivered
/// to the source when an interactive return is cancelled.
struct GalleryReturnAppearance: UIViewControllerRepresentable {
    let appeared: @MainActor () -> Void
    func makeUIViewController(context: Context) -> Controller { Controller(appeared: appeared) }
    func updateUIViewController(_ controller: Controller, context: Context) { controller.appeared = appeared }
    @MainActor final class Controller: UIViewController {
        var appeared: @MainActor () -> Void
        init(appeared: @escaping @MainActor () -> Void) {
            self.appeared = appeared
            super.init(nibName: nil, bundle: nil)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        override func loadView() { view = UIView(); view.isUserInteractionEnabled = false }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            appeared()
        }
    }
}
