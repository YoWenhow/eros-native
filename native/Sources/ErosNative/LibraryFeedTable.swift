import SwiftUI
import UIKit
import Observation
import ErosCore
import ErosServices

/// A root points only to the currently selected source's concrete table.
@MainActor final class LibraryRootListActions: ObservableObject {
    private weak var table: LibraryFeedTableController?

    func attach(_ candidate: LibraryFeedTableController) {
        if candidate.ownsCurrentSource { table = candidate }
    }
    func detach(_ candidate: LibraryFeedTableController) {
        if table === candidate { table = nil }
    }
    var isAvailable: Bool { table?.isAvailable == true }
    func perform(_ input: LibraryListRefreshCycle.Input,
        while eligible: @escaping @MainActor () -> Bool = { true }) {
        table?.receive(input, while: eligible)
    }
    func prepareNavigation() { table?.prepareNavigationViewport() }
    func applyRulesAfterDetailReturn(_ readback: @escaping @MainActor () -> Void) {
        table?.applyRulesAfterDetailReturn(readback)
    }
    func restoreNavigationScroll() { table?.connectNavigationScroll(reasserting: true) }
    func cancel() { table?.retire() }
    func cancelObsoleteSource() {
        if let table, !table.ownsCurrentSource { table.retire() }
    }
}

struct LibraryPaginationRow: Equatable {
    let pages: Int
    let items: Int
    let loading: Bool
    let refreshing: Bool
    let needsRefresh: Bool
    let hasNext: Bool
    let canLoad: Bool
    let offersContinue: Bool
    let error: AppError?
}

struct LibraryFeedRow: Identifiable, Equatable {
    enum ID: Hashable { case empty, initialError, refreshError, rules, rulesLoading, titlesLoading, downloadUnavailable, gallery(GalleryKey), mosaic, footer }
    enum Value: Equatable {
        case empty
        case error(AppError, busy: Bool)
        case rules(AccountID, error: String)
        case rulesLoading
        case titlesLoading
        case downloadUnavailable
        case gallery(GallerySummary, SessionScope, GalleryDownloadStatus?, showsSeparator: Bool)
        case mosaic([GallerySummary], SessionScope, [GalleryID: GalleryDownloadStatus], GalleryMosaicStyle, columns: Int)
        case footer(LibraryPaginationRow)
    }
    let id: ID
    let value: Value
}


/// A presentation change keeps the top visible gallery instead of keeping a
/// pixel offset that refers to a different row after a column count changes.
enum GalleryFeedPresentation: Equatable {
    case list
    case mosaic(GalleryMosaicStyle, columns: Int)

    init(layout: GalleryListLayout, compact: Bool) {
        if let style = GalleryMosaicStyle(layout) {
            self = .mosaic(style, columns: compact ? 6 : 3)
        } else {
            self = .list
        }
    }
}

@MainActor final class GalleryFeedViewport {
    private struct Marker {
        weak var view: UIView?
        let presentation: GalleryFeedPresentation
    }
    private struct Restore {
        let key: GalleryKey
        let fraction: CGFloat
        let presentation: GalleryFeedPresentation
    }
    private struct VisibleAnchor {
        let key: GalleryKey
        let view: UIView
        let scroll: UIScrollView
        let frame: CGRect
        let top: CGFloat

        var distance: CGFloat { frame.minY - top }
    }

    private struct DetailReturn {
        let key: GalleryKey
        let presentation: GalleryFeedPresentation
        let windowY: CGFloat
    }

    private var markers: [GalleryKey: Marker] = [:]
    private var beforeSearch: Restore?
    func searchChanged(active: Bool, in presentation: GalleryFeedPresentation) {
        if active {
            if let anchor = visibleAnchor(in: presentation, requiresScroll: true) {
                beforeSearch = Restore(key: anchor.key, fraction: -anchor.distance / anchor.frame.height, presentation: presentation)
            }
        } else if let saved = beforeSearch {
            restore = Restore(key: saved.key, fraction: saved.fraction, presentation: presentation)
            beforeSearch = nil
        }
    }

    private var restore: Restore?
    private var detailReturn: DetailReturn?
    private var returnFrames: CADisplayLink?
    private var returnSamples = 0
    private var settledReturnSamples = 0

    func clear() {
        markers = [:]
        beforeSearch = nil
        discardRestore()
    }

    func capture(from current: GalleryFeedPresentation, to next: GalleryFeedPresentation) {
        cancelDetailReturn()
        // Keep the original gallery if the layout changes again before the first restoration.
        if let restore {
            self.restore = Restore(key: restore.key, fraction: restore.fraction, presentation: next)
            return
        }
        if let anchor = visibleAnchor(in: current, requiresScroll: true) {
            let fraction = max(0, min(1, -anchor.distance / anchor.frame.height))
            restore = Restore(key: anchor.key, fraction: fraction, presentation: next)
        }
    }

    var restoringDetail: Bool { returnFrames != nil }

    func preservePosition(in presentation: GalleryFeedPresentation, before: [GalleryKey], after: [GalleryKey]) {
        guard restore == nil, before != after,
              let anchor = visibleAnchor(in: presentation, requiresScroll: true),
              let index = before.firstIndex(of: anchor.key) else { return }
        let survivors = Set(after)
        guard let nearest = before.indices.filter({ survivors.contains(before[$0]) })
            .min(by: { abs($0 - index) < abs($1 - index) }) else { return }
        restore = Restore(key: before[nearest], fraction: -anchor.distance / anchor.frame.height,
                          presentation: presentation)
    }

    private func visibleAnchor(in presentation: GalleryFeedPresentation, requiresScroll: Bool,
                               excluding excluded: GalleryKey? = nil) -> VisibleAnchor? {
        markers = markers.filter { $0.value.view != nil }
        var anchor: VisibleAnchor?
        for (key, marker) in markers where marker.presentation == presentation && key != excluded {
            guard let view = marker.view, let scroll = scrollView(containing: view) else { continue }
            let inset = scroll.adjustedContentInset
            if requiresScroll && scroll.contentOffset.y <= -inset.top + 1 { continue }
            let top = scroll.bounds.minY + inset.top
            let frame = view.convert(view.bounds, to: scroll)
            guard frame.height > 0, frame.maxY > top, frame.minY < scroll.bounds.maxY - inset.bottom else { continue }
            let candidate = VisibleAnchor(key: key, view: view, scroll: scroll, frame: frame, top: top)
            if let anchor {
                let belowTop = candidate.distance > 0
                let currentBelowTop = anchor.distance > 0
                if belowTop && !currentBelowTop { continue }
                if belowTop == currentBelowTop,
                   (abs(candidate.distance), frame.minX) >= (abs(anchor.distance), anchor.frame.minX) { continue }
            }
            anchor = candidate
        }
        return anchor
    }

    func seek(_ key: GalleryKey, in presentation: GalleryFeedPresentation) {
        restore = Restore(key: key, fraction: 0, presentation: presentation)
    }

    func firstVisibleGallery(in presentation: GalleryFeedPresentation) -> GalleryKey? {
        visibleAnchor(in: presentation, requiresScroll: false)?.key
    }

    func prepareDetailReturn(in presentation: GalleryFeedPresentation, excluding excluded: GalleryKey? = nil) {
        cancelDetailReturn()
        guard let anchor = visibleAnchor(in: presentation, requiresScroll: false, excluding: excluded),
              let window = anchor.scroll.window else { return }
        detailReturn = DetailReturn(key: anchor.key, presentation: presentation,
            windowY: anchor.view.convert(anchor.view.bounds, to: window).minY)
    }

    func resumeDetailReturn(in presentation: GalleryFeedPresentation) {
        guard detailReturn?.presentation == presentation, returnFrames == nil else { return }
        returnSamples = 0
        settledReturnSamples = 0
        // SwiftUI may reconcile the search drawer or remeasure a hosted row after
        // the native pop. Use the gallery's window position for those layout updates.
        returnFrames = NativeScrollFrames.observe(self) { owner, _ in owner.restoreDetailReturnFrame() }
    }

    private func restoreDetailReturnFrame() {
        returnSamples += 1
        guard returnSamples <= 18, let detailReturn else { cancelDetailReturn(); return }
        guard let marker = markers[detailReturn.key], marker.presentation == detailReturn.presentation,
              let view = marker.view, let window = view.window, !view.bounds.isEmpty,
              let scroll = scrollView(containing: view),
              let page = nativeNavigationPage(containing: view) else { return }
        guard page.navigation.topViewController === page.owner, page.owner.transitionCoordinator == nil else { return }
        guard !scroll.isTracking, !scroll.isDragging, !scroll.hasActivePan else { cancelDetailReturn(); return }
        let delta = view.convert(view.bounds, to: window).minY - detailReturn.windowY
        let inset = scroll.adjustedContentInset
        let top = -inset.top
        let bottom = max(top, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
        let offset = min(bottom, max(top, scroll.contentOffset.y + delta))
        if abs(offset - scroll.contentOffset.y) > 0.25 {
            settledReturnSamples = 0
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: offset), animated: false)
        } else {
            settledReturnSamples += 1
            if settledReturnSamples >= 3 { cancelDetailReturn() }
        }
    }

    private func cancelDetailReturn() {
        returnFrames?.invalidate()
        returnFrames = nil
        detailReturn = nil
    }

    func keyToRestore(in presentation: GalleryFeedPresentation) -> GalleryKey? {
        guard let restore, restore.presentation == presentation else { return nil }
        return restore.key
    }

    func register(_ view: UIView, key: GalleryKey, presentation: GalleryFeedPresentation) {
        markers[key] = Marker(view: view, presentation: presentation)
        guard keyToRestore(in: presentation) == key, view.window != nil else { return }
        // Hosting cells can report their marker during UIKit layout. Apply
        // the anchor when that layout is complete to avoid mutating it recursively.
        Task { @MainActor [weak self] in
            _ = self?.alignIfReady(in: presentation)
        }
    }

    @discardableResult func alignIfReady(in presentation: GalleryFeedPresentation) -> Bool {
        guard let restore, restore.presentation == presentation,
              let marker = markers[restore.key], marker.presentation == presentation,
              let view = marker.view, view.window != nil, let scroll = scrollView(containing: view),
              scroll.contentSize.height > 0, view.bounds.height > 0 else { return false }
        let frame = view.convert(view.bounds, to: scroll)
        let top = -scroll.adjustedContentInset.top
        let bottom = max(top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        let offset = frame.minY + frame.height * restore.fraction - scroll.adjustedContentInset.top
        self.restore = nil
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: min(bottom, max(top, offset))), animated: false)
        return true
    }

    func discardRestore() {
        restore = nil
        cancelDetailReturn()
    }

    private func scrollView(containing view: UIView) -> UIScrollView? {
        var ancestor = view.superview
        while let current = ancestor {
            if let scroll = current as? UIScrollView { return scroll }
            ancestor = current.superview
        }
        return nil
    }
}

struct GalleryFeedScrollAnchor: UIViewRepresentable {
    let viewport: GalleryFeedViewport
    let key: GalleryKey
    let presentation: GalleryFeedPresentation

    func makeUIView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        return view
    }

    func updateUIView(_ view: MarkerView, context: Context) {
        view.register = { [weak viewport] marker in
            viewport?.register(marker, key: key, presentation: presentation)
        }
        view.resolve()
    }

    @MainActor final class MarkerView: UIView {
        var register: ((UIView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            resolve()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            resolve()
        }

        func resolve() {
            guard bounds.height > 0, superview != nil else { return }
            register?(self)
        }
    }
}

struct LibraryFeedTable: UIViewControllerRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appAccent) private var accent

    let actions: LibraryRootListActions
    let safeAreaInsets: EdgeInsets
    let rows: [LibraryFeedRow]
    let presentation: GalleryFeedPresentation
    let galleryViewport: GalleryFeedViewport
    let feed: LibraryViewModel
    let currentRows: @MainActor () -> [LibraryFeedRow]
    let ownsSource: @MainActor () -> Bool
    let enabled: Bool
    let canRefresh: @MainActor () -> Bool
    let refresh: @MainActor () async -> Void
    let render: @MainActor (LibraryFeedRow) -> AnyView
    let didDrag: @MainActor (Bool) -> Void
    let nearEndChanged: @MainActor (Bool) -> Void

    func makeUIViewController(context: Context) -> LibraryFeedTableController {
        LibraryFeedTableController()
    }
    func updateUIViewController(_ controller: LibraryFeedTableController, context: Context) {
        controller.update(self, environment: context.environment, colorScheme: colorScheme, accent: accent)
    }
    static func dismantleUIViewController(_ controller: LibraryFeedTableController, coordinator: ()) {
        controller.detach()
    }
}

@MainActor @Observable
private final class LibraryFeedAppearance {
    var colorScheme: ColorScheme = .light
    var accent: AppAccentColor = .preset(.systemBlue)
}

private struct LibraryFeedHostedRow: View {
    let content: AnyView
    let environment: EnvironmentValues
    let appearance: LibraryFeedAppearance

    var body: some View {
        // UIHostingConfiguration owns a separate SwiftUI root. Keep its color
        // scheme live even when the row data and its environment snapshot are unchanged.
        content.environment(\.colorScheme, appearance.colorScheme)
            .environment(\.appAccent, appearance.accent)
            .environment(\.self, environment)
    }
}

/// The table, system refresh control, row snapshot and motion belong to the
/// same source. The table extends under the bars; UIKit keeps resting content
/// within the safe area even while the refresh control adjusts its own inset.
@MainActor final class LibraryFeedTableController: UIViewController, UITableViewDelegate, LibraryRefreshSurface {
    private let table = UITableView(frame: .zero, style: .plain)
    private let control = UIRefreshControl()
    private weak var navigationScrollOwner: UIViewController?
    private let cycle = LibraryListRefreshCycle()
    private var input: LibraryFeedTable?
    private var rowEnvironment: EnvironmentValues?
    private let rowAppearance = LibraryFeedAppearance()
    private var dataSource: UITableViewDiffableDataSource<Int, LibraryFeedRow.ID>!
    private var rowSnapshot = LibraryFeedSnapshot<LibraryFeedRow>()
    private enum ScrollPurpose {
        case top
        case reveal(height: CGFloat)
    }
    private struct ScrollCompletion {
        let id = UUID()
        let purpose: ScrollPurpose
        let corrected: Bool
        let action: @MainActor () -> Void
    }
    private var pendingScroll: ScrollCompletion?
    private var scrollPresentationObserver: CADisplayLink?
    private var returningControl: UUID?
    private var nearEnd = false

    private struct NavigationViewport {
        let id: UUID
        let contentInset: UIEdgeInsets
        let adjustedInset: UIEdgeInsets
        let offset: CGPoint
        var restorationRequested = false
    }
    private var navigationViewport: NavigationViewport?
    private var updatingNavigationViewport = false
    private var scheduledViewportRestore: UUID?
    private var pendingRuleReadback: (@MainActor () -> Void)?
    private var ruleReadbackScheduled = false

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard let transition = navigationScrollOwner?.transitionCoordinator,
              let viewport = navigationViewport else { return }
        transition.animate(alongsideTransition: nil) { [weak self, weak transition] _ in
            self?.restoreNavigationViewportIfVisible(id: viewport.id, completing: transition)
        }
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard let transition = navigationScrollOwner?.transitionCoordinator,
              let viewport = navigationViewport else { return }
        transition.animate(alongsideTransition: nil) { [weak self, weak transition] _ in
            self?.restoreNavigationViewportIfVisible(id: viewport.id, completing: transition)
        }
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let id = navigationViewport?.id { restoreNavigationViewportIfVisible(id: id) }
        restoreGalleryViewport()
        scheduleRuleReadback()
        retryReplacement()
    }

    func applyRulesAfterDetailReturn(_ readback: @escaping @MainActor () -> Void) {
        pendingRuleReadback = readback
        scheduleRuleReadback()
    }

    private func scheduleRuleReadback() {
        guard pendingRuleReadback != nil, !ruleReadbackScheduled else { return }
        ruleReadbackScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.ruleReadbackScheduled = false
            guard let readback = self.pendingRuleReadback, self.ownsCurrentSource, self.navigationViewport == nil,
                  let owner = self.navigationScrollOwner, owner.transitionCoordinator == nil,
                  owner.navigationController?.topViewController === owner, self.viewIfLoaded?.window != nil else { return }
            self.pendingRuleReadback = nil
            readback()
            self.retryReplacement()
        }
    }

    func prepareNavigationViewport() {
        guard isAvailable, cycle.phase == .idle, returningControl == nil, !control.isRefreshing else { return }
        // A new accepted push owns a new lease even if an old return is settling.
        let saved = navigationViewport
        navigationViewport = NavigationViewport(id: UUID(), contentInset: saved?.contentInset ?? table.contentInset,
            adjustedInset: saved?.adjustedInset ?? table.adjustedContentInset, offset: saved?.offset ?? table.contentOffset)
        #if DEBUG
        NativeUITrace.shared.event("library.viewport.hold", ["top": table.adjustedContentInset.top, "y": table.contentOffset.y])
        #endif
    }
    private func restoreNavigationViewportIfVisible(id: UUID,
        completing: (any UIViewControllerTransitionCoordinator)? = nil) {
        guard let saved = navigationViewport, saved.id == id,
              let owner = navigationScrollOwner, owner.navigationController?.topViewController === owner,
              viewIfLoaded?.window != nil else { return }
        if let current = owner.transitionCoordinator, current !== completing { return }
        if !saved.restorationRequested {
            let needsTitleScrollUpdate = table.contentInset.top < saved.contentInset.top - 0.5
            navigationViewport?.restorationRequested = true
            UIView.performWithoutAnimation {
                maintainNavigationViewport()
                if needsTitleScrollUpdate {
                    refreshRestoredTitle(in: owner.navigationController?.navigationBar)
                    maintainNavigationViewport()
                }
            }
        }
        scheduleNavigationViewportRestoration()
    }
    private func scheduleNavigationViewportRestoration() {
        guard let saved = navigationViewport, saved.restorationRequested,
              scheduledViewportRestore != saved.id, automaticInsetsMatch(saved) else { return }
        scheduledViewportRestore = saved.id
        // UIKit may adjust contentOffset after its adjusted-inset callback.
        // Finish after that layout transaction, with the lease still protecting
        // any offset callbacks. This is not an animation timer or a touch gate.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.scheduledViewportRestore == saved.id { self.scheduledViewportRestore = nil }
            guard self.navigationViewport?.id == saved.id, self.automaticInsetsMatch(saved),
                  let owner = self.navigationScrollOwner,
                  owner.navigationController?.topViewController === owner else { return }
            self.maintainNavigationViewport()
            self.navigationViewport = nil
            self.scheduleRuleReadback()
            self.retryReplacement()
            #if DEBUG
            NativeUITrace.shared.event("library.viewport.restore", ["top": self.table.adjustedContentInset.top,
                "y": self.table.contentOffset.y])
            #endif
        }
    }
    private func refreshRestoredTitle(in bar: UINavigationBar?) {
        guard let bar, !table.isTracking, !table.isDragging else { return }
        let offset = table.contentOffset
        let step = 1 / max(1, table.traitCollection.displayScale)
        let inset = table.adjustedContentInset
        let lower = -inset.top
        let upper = max(lower, table.contentSize.height - table.bounds.height + inset.bottom)
        let nearbyY = offset.y + step <= upper ? offset.y + step : offset.y - step
        guard nearbyY >= lower, nearbyY <= upper else { return }
        // Reevaluate the title before waiting for UIKit's inset to settle.
        // Restore the exact offset before this layout pass can be displayed.
        updatingNavigationViewport = true
        defer { updatingNavigationViewport = false }
        table.setContentOffset(CGPoint(x: offset.x, y: nearbyY), animated: false)
        bar.layoutIfNeeded()
        table.setContentOffset(offset, animated: false)
        bar.setNeedsLayout()
        bar.layoutIfNeeded()
        #if DEBUG
        NativeUITrace.shared.event("library.viewport.refreshTitle", ["y": table.contentOffset.y])
        #endif
    }

    private func automaticInsetsMatch(_ saved: NavigationViewport) -> Bool {
        let current = table.adjustedContentInset, base = table.contentInset
        return abs(current.top - base.top - saved.adjustedInset.top + saved.contentInset.top) < 0.5
            && abs(current.bottom - base.bottom - saved.adjustedInset.bottom + saved.contentInset.bottom) < 0.5
    }

    var ownsCurrentSource: Bool { input?.ownsSource() == true }
    var isAvailable: Bool { ownsCurrentSource && viewIfLoaded?.window != nil }
    private var restingTopY: CGFloat { -table.adjustedContentInset.top }
    private var visibleScrollY: CGFloat { table.layer.presentation()?.bounds.minY ?? table.contentOffset.y }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            table.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            table.topAnchor.constraint(equalTo: view.topAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        table.contentInsetAdjustmentBehavior = .always
        setContentScrollView(table, for: [.top, .bottom])
        table.topEdgeEffect.style = .soft
        table.alwaysBounceVertical = true
        table.keyboardDismissMode = .onDrag
        table.backgroundColor = .systemGroupedBackground
        table.separatorStyle = .none
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 172
        table.delegate = self
        table.register(UITableViewCell.self, forCellReuseIdentifier: "feed")
        dataSource = UITableViewDiffableDataSource(tableView: table) { [weak self] table, path, id in
            let cell = table.dequeueReusableCell(withIdentifier: "feed", for: path)
            guard let self, let row = self.rowSnapshot[id], let input = self.input, let environment = self.rowEnvironment else {
                cell.contentConfiguration = nil
                return cell
            }
            cell.selectionStyle = .none
            cell.backgroundColor = .clear
            let content = LibraryFeedHostedRow(content: input.render(row), environment: environment,
                appearance: self.rowAppearance)
            cell.contentConfiguration = UIHostingConfiguration { content.id(row.id) }.margins(.all, 0)
            return cell
        }
        table.refreshControl = control
        control.addTarget(self, action: #selector(pulled), for: .valueChanged)
    }

    func update(_ input: LibraryFeedTable, environment: EnvironmentValues, colorScheme: ColorScheme, accent: AppAccentColor) {
        loadViewIfNeeded()
        if let previous = self.input, previous.presentation != input.presentation {
            navigationViewport = nil
            scheduledViewportRestore = nil
        }
        self.input = input
        updateContentSafeArea()
        rowEnvironment = environment
        if rowAppearance.colorScheme != colorScheme { rowAppearance.colorScheme = colorScheme }
        if rowAppearance.accent != accent { rowAppearance.accent = accent }
        input.actions.attach(self)
        connectNavigationScroll()
        if !input.enabled || !ownsCurrentSource {
            if cycle.phase != .idle { retire() }
        }
        control.isEnabled = input.enabled && (cycle.phase != .idle || input.canRefresh())
        if cycle.phase == .idle { applyRows(input.rows) }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        connectNavigationScroll()
        maintainNavigationViewport()
        scheduleNavigationViewportRestoration()
        scheduleRuleReadback()
    }

    fileprivate func connectNavigationScroll(reasserting: Bool = false) {
        guard ownsCurrentSource, let tableView = viewIfLoaded, tableView.window != nil,
              let page = nativeNavigationPage(containing: tableView),
              page.navigation.topViewController === page.owner, page.owner !== self else { return }

        let newOwner = navigationScrollOwner !== page.owner
        if newOwner {
            disconnectNavigationScroll()
            navigationScrollOwner = page.owner
        }
        // The bar observes the hosting navigation page while the table keeps its refresh control.
        if reasserting || newOwner || page.owner.contentScrollView(for: .top) !== table {
            page.owner.setContentScrollView(table, for: .top)
        }
        #if DEBUG
        if reasserting {
            NativeUITrace.shared.event("library.scroll.afterFilterSheet",
                ["observesTable": page.owner.contentScrollView(for: .top) === table])
        }
        #endif
    }

    private func disconnectNavigationScroll() {
        let owner = navigationScrollOwner
        navigationScrollOwner = nil
        if let owner, owner.contentScrollView(for: .top) === table {
            owner.setContentScrollView(nil, for: .top)
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateContentSafeArea()
    }

    private func maintainNavigationViewport() {
        guard let saved = navigationViewport, !updatingNavigationViewport else { return }
        updatingNavigationViewport = true
        defer { updatingNavigationViewport = false }
        let automatic = UIEdgeInsets(top: table.adjustedContentInset.top - table.contentInset.top,
            left: table.adjustedContentInset.left - table.contentInset.left,
            bottom: table.adjustedContentInset.bottom - table.contentInset.bottom,
            right: table.adjustedContentInset.right - table.contentInset.right)
        // Hold the visual inset during Zoom. Once back, restore the base
        // inset before waiting for UIKit to settle the large title.
        let needed = saved.restorationRequested ? saved.contentInset : UIEdgeInsets(
            top: saved.adjustedInset.top - automatic.top,
            left: saved.adjustedInset.left - automatic.left,
            bottom: saved.adjustedInset.bottom - automatic.bottom,
            right: saved.adjustedInset.right - automatic.right)
        if table.contentInset != needed { table.contentInset = needed }
        if table.contentOffset != saved.offset { table.setContentOffset(saved.offset, animated: false) }
    }

    private func updateContentSafeArea() {
        guard let insets = input?.safeAreaInsets else { return }
        // Preserve SwiftUI's status/error banners without counting UIKit's bars twice.
        let system = view.safeAreaInsets
        let additional = additionalSafeAreaInsets
        let top = max(0, insets.top - max(0, system.top - additional.top))
        let bottom = max(0, insets.bottom - max(0, system.bottom - additional.bottom))
        let needed = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        if needed != additional { additionalSafeAreaInsets = needed }
    }

    private var previewContext: RequestContext?
    private var previewKeys: [GalleryKey] = []
    private var pendingReplacement = false

    private func galleryKeys(_ rows: [LibraryFeedRow]) -> [GalleryKey] {
        rows.flatMap { row -> [GalleryKey] in
            switch row.value {
            case .gallery(let summary, _, _, _): [summary.reference.key]
            case .mosaic(let items, _, _, _, _): items.map(\.reference.key)
            default: []
            }
        }
    }

    private func retryReplacement() {
        guard pendingReplacement else { return }
        pendingReplacement = false
        applyRows()
    }

    private func prepareReplacement(_ rows: [LibraryFeedRow], input: LibraryFeedTable) -> Bool {
        let feed = input.feed
        if feed.showingSnapshot {
            previewContext = feed.context
            previewKeys = galleryKeys(rows)
            return true
        }
        guard let previewContext else { return true }
        if previewContext == feed.context, feed.pagesLoaded == 1 {
            guard isAvailable, navigationViewport == nil, pendingRuleReadback == nil,
                  !table.isTracking, !table.isDragging, !table.isDecelerating, !table.isScrollAnimating,
                  navigationScrollOwner?.transitionCoordinator == nil, !input.galleryViewport.restoringDetail
            else {
                pendingReplacement = true
                if isAvailable && navigationViewport == nil && !table.isDragging && !table.isDecelerating {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.retryReplacement() }
                }
                return false
            }
            input.galleryViewport.preservePosition(in: input.presentation, before: previewKeys, after: galleryKeys(rows))
        }
        self.previewContext = nil
        previewKeys = []
        pendingReplacement = false
        return true
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { retryReplacement() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { retryReplacement() }

    private func applyRows(_ observed: [LibraryFeedRow]? = nil) {
        guard cycle.phase == .idle, returningControl == nil, !control.isRefreshing,
              ownsCurrentSource, let input, !rowSnapshot.isApplying else { return }
        let rows = observed ?? input.currentRows()
        guard prepareReplacement(rows, input: input), let changed = rowSnapshot.begin(rows) else { return }
        var snapshot = NSDiffableDataSourceSnapshot<Int, LibraryFeedRow.ID>()
        snapshot.appendSections([0])
        snapshot.appendItems(rows.map(\.id))
        snapshot.reconfigureItems(changed)
        dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
            guard let self else { return }
            self.rowSnapshot.finish()
            self.restoreGalleryViewport()
            self.applyRows()
        }
    }

    private func restoreGalleryViewport() {
        guard isAvailable, table.window != nil, let input,
              let gallery = input.galleryViewport.keyToRestore(in: input.presentation) else { return }
        if input.galleryViewport.alignIfReady(in: input.presentation) { return }
        let row: LibraryFeedRow.ID = input.presentation == .list ? .gallery(gallery) : .mosaic
        guard let indexPath = dataSource.indexPath(for: row),
              indexPath.row < table.numberOfRows(inSection: indexPath.section) else { return }
        table.scrollToRow(at: indexPath, at: .top, animated: false)
        table.layoutIfNeeded()
        input.galleryViewport.alignIfReady(in: input.presentation)
    }

    @objc private func pulled() {
        guard control.isRefreshing, cycle.phase != .refreshing else { return }
        guard isAvailable, input?.enabled == true, input?.canRefresh() == true,
              !LibraryTabActions.hasPresentedModal else {
            finishRefresh()
            return
        }
        receive(.pull)
    }

    func receive(_ kind: LibraryListRefreshCycle.Input,
        while eligible: @escaping @MainActor () -> Bool = { true }) {
        guard let input else { return }
        cycle.receive(kind, on: self, isCurrent: { [weak self] in
            guard let self, let current = self.input, self.isAvailable, current.enabled, eligible(),
                  !LibraryTabActions.hasPresentedModal else { return false }
            return kind == .scrollToTop || current.canRefresh()
        }, refresh: input.refresh)
    }

    func moveToRestingTop(completion: @escaping @MainActor () -> Void) {
        guard pendingScroll == nil else { completion(); return }
        table.interruptUserScrollForTab()
        scroll(to: .top) { [weak self] in
            completion()
            self?.applyRows()
        }
    }

    func showRefresh(completion: @escaping @MainActor () -> Void) {
        // UIKit already presented the same control when the gesture triggered it.
        guard !control.isRefreshing else { completion(); return }
        let initialHeight = control.bounds.height
        control.beginRefreshing()
        table.layoutIfNeeded()
        let fittedHeight = control.sizeThatFits(CGSize(width: table.bounds.width, height: 0)).height
        let height = max(initialHeight, control.bounds.height, fittedHeight)
        scroll(to: .reveal(height: height), completion: completion)
    }

    func finishRefresh() {
        guard control.isRefreshing else { applyRows(); return }
        let id = UUID()
        returningControl = id
        // Commit the next row snapshot after the system has closed the inset.
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.returningControl == id else { return }
            self.returningControl = nil
            self.applyRows()
        }
        control.endRefreshing()
        CATransaction.commit()
    }

    private func scrollTarget(for purpose: ScrollPurpose) -> CGFloat {
        switch purpose {
        case .top:
            return restingTopY
        case .reveal(let height):
            return CGFloat(LibraryListRefreshCycle.programmaticRevealY(
                adjustedTopInset: Double(table.adjustedContentInset.top),
                safeAreaTop: Double(table.safeAreaInsets.top),
                controlHeight: Double(height)
            ))
        }
    }

    private func layoutScrollHierarchy() {
        // The navigation bar can still be expanding after the table reaches its old top.
        navigationScrollOwner?.navigationController?.viewIfLoaded?.layoutIfNeeded()
        table.layoutIfNeeded()
    }

    private func scroll(to purpose: ScrollPurpose, corrected: Bool = false,
        completion: @escaping @MainActor () -> Void) {
        layoutScrollHierarchy()
        let y = scrollTarget(for: purpose)
        if abs(table.contentOffset.y - y) <= 0.5, abs(visibleScrollY - y) <= 0.5 {
            completion()
            return
        }
        pendingScroll = ScrollCompletion(purpose: purpose, corrected: corrected, action: completion)
        if abs(table.contentOffset.y - y) > 0.5 {
            let offset = CGPoint(x: table.contentOffset.x, y: y)
            table.setContentOffset(offset, animated: !UIAccessibility.isReduceMotionEnabled)
        }
        if !table.isScrollAnimating { completeScroll() }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        completeScroll()
    }

    func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        maintainNavigationViewport()
        scheduleNavigationViewportRestoration()
        if !scrollView.isScrollAnimating { completeScroll() }
    }

    private func completeScroll() {
        guard let id = pendingScroll?.id else { return }
        // Let UIKit finish its callback before starting the next scroll.
        Task { @MainActor [weak self] in
            guard let self, let pending = self.pendingScroll, pending.id == id,
                  !self.table.isScrollAnimating else { return }
            self.layoutScrollHierarchy()
            let arrival = LibraryListRefreshCycle.scrollArrival(
                contentY: Double(self.table.contentOffset.y), visibleY: Double(self.visibleScrollY),
                targetY: Double(self.scrollTarget(for: pending.purpose)), corrected: pending.corrected
            )
            if arrival == .waitForPresentation {
                self.observeScrollPresentation()
                return
            }
            self.stopObservingScrollPresentation()
            self.pendingScroll = nil
            if arrival == .correct {
                self.scroll(to: pending.purpose, corrected: true, completion: pending.action)
            } else {
                pending.action()
            }
        }
    }

    private func observeScrollPresentation() {
        guard scrollPresentationObserver == nil else { return }
        scrollPresentationObserver = NativeScrollFrames.observe(self) { owner, _ in
            guard owner.isAvailable else { owner.retire(); return }
            guard abs(owner.visibleScrollY - owner.table.contentOffset.y) <= 0.5 else { return }
            owner.stopObservingScrollPresentation()
            owner.completeScroll()
        }
    }

    private func stopObservingScrollPresentation() {
        scrollPresentationObserver?.invalidate()
        scrollPresentationObserver = nil
    }

    func cancelRefreshMotion() {
        stopObservingScrollPresentation()
        if pendingScroll != nil {
            pendingScroll = nil
            if table.isScrollAnimating { table.stopScrollingAndZooming() }
        }
        finishRefresh()
    }

    func retire() { cycle.cancel(on: self) }

    func detach() {
        pendingReplacement = false
        pendingRuleReadback = nil
        input?.actions.detach(self)
        retire()
        input = nil
        disconnectNavigationScroll()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // The user's drag takes over from the saved navigation viewport.
        let savedInset = navigationViewport?.contentInset
        navigationViewport = nil
        scheduledViewportRestore = nil
        if let savedInset, table.contentInset != savedInset {
            let offset = table.contentOffset
            UIView.performWithoutAnimation {
                table.contentInset = savedInset
                if table.contentOffset != offset { table.setContentOffset(offset, animated: false) }
            }
        }
        input?.galleryViewport.discardRestore()

        if let pending = pendingScroll {
            stopObservingScrollPresentation()
            pendingScroll = nil
            switch pending.purpose {
            case .top:
                cycle.interruptReturnToTop()
                applyRows()
            case .reveal:
                pending.action()
            }
        }
        input?.didDrag(isNearEnd(table))
    }

    private func isNearEnd(_ scrollView: UIScrollView) -> Bool {
        let visibleBottom = scrollView.bounds.maxY - scrollView.safeAreaInsets.bottom
        return scrollView.contentOffset.y > restingTopY && visibleBottom >= scrollView.contentSize.height - 600
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        maintainNavigationViewport()
        let next = isNearEnd(scrollView)
        guard next != nearEnd else { return }
        nearEnd = next
        Task { @MainActor [weak self] in
            guard let self, self.nearEnd == next, self.ownsCurrentSource else { return }
            self.input?.nearEndChanged(next)
        }
    }
}
