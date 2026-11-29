import SwiftUI
import UIKit
import Combine
import ErosCore
import ErosServices

struct CoverAnchor {
    let view: UIView?
    let rect: CGRect
}

@MainActor
protocol CoverZoomFeedViewController: AnyObject {
    func coverAnchor(item: Int, container: UIView) -> CoverAnchor?
}

@MainActor
protocol CoverZoomDetailViewController: AnyObject {
    var item: Int { get }
    var view: UIView! { get }
    func setAccessoryAlpha(_ alpha: CGFloat)
    func hideCustomBarForTransition()
}

extension FeedViewController: CoverZoomFeedViewController {}
extension DetailViewController: CoverZoomDetailViewController {}

private extension UIView {
    func firstSubview(accessibilityIdentifier identifier: String) -> UIView? {
        if accessibilityIdentifier == identifier { return self }
        for subview in subviews {
            if let match = subview.firstSubview(accessibilityIdentifier: identifier) {
                return match
            }
        }
        return nil
    }
}

@Observable @MainActor
private final class HostedLibraryModel {
    let scope: SessionScope
    let navigationGeneration = UUID()
    var rows: [LibraryFeedRow] = []
    var refreshing = false

    init() {
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        self.scope = scope
        rows = (1...40).map { Self.row(item: $0, scope: scope) }
    }

    private static func row(item: Int, scope: SessionScope) -> LibraryFeedRow {
        do {
            let reference = try GalleryReference(
                key: GalleryKey(site: .eh, galleryID: GalleryID(Int64(item))),
                token: SensitiveText("synthetic-token")
            )
            let summary = try GallerySummary(
                reference: reference,
                title: "Synthetic gallery \(item)",
                pageCount: NonnegativeCount(10),
                rating: 4.5
            )
            return LibraryFeedRow(id: .gallery(reference.key), value: .gallery(summary, scope, nil))
        } catch {
            preconditionFailure("Invalid synthetic gallery: \(error)")
        }
    }

    func refresh() async {
        refreshing = true
        defer { refreshing = false }
        do { try await Task.sleep(for: .milliseconds(200)) } catch {}
    }
}

@MainActor
final class HostedFeedViewController: UIViewController, CoverZoomFeedViewController {
    private let model = HostedLibraryModel()
    private let rootActions = LibraryRootListActions()
    private let tabActions = LibraryTabActions(selectedTab: { 0 })
    private let rootID = UUID()
    private var requestSubscription: AnyCancellable?
    private var host: UIHostingController<HostedFeedView>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        let host = UIHostingController(rootView: HostedFeedView(model: model, rootActions: rootActions) { [weak self] item in
            (self?.navigationController as? CustomNavigationController)?.open(item: item)
        })
        self.host = host
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        requestSubscription = tabActions.$request.sink { [weak self] request in
            guard let self, let request, self.tabActions.isCurrent(request) else { return }
            self.rootActions.perform(.refresh)
            self.tabActions.acknowledge(request)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        tabActions.rootAppeared(id: rootID, scroll: rootActions)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        tabActions.rootDisappeared(id: rootID)
    }

    @discardableResult
    func reselectLibraryTab() -> Bool {
        tabActions.receive(tab: 0, reselected: true, enabled: true, scope: model.scope,
            source: .browse, navigationGeneration: model.navigationGeneration)
    }

    func coverAnchor(item: Int, container: UIView) -> CoverAnchor? {
        guard let cover = view.firstSubview(accessibilityIdentifier: "cover-\(item)") else { return nil }
        return CoverAnchor(view: cover, rect: cover.convert(cover.bounds, to: container))
    }
}

private struct HostedFeedView: View {
    let model: HostedLibraryModel
    let rootActions: LibraryRootListActions
    let open: @MainActor (Int) -> Void
    @Namespace private var namespace

    var body: some View {
        VStack(spacing: 0) {
            Text("Library")
                .font(.largeTitle.bold())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            GeometryReader { geometry in
                LibraryFeedTable(
                    actions: rootActions,
                    safeAreaInsets: geometry.safeAreaInsets,
                    rows: model.rows,
                    currentRows: { model.rows },
                    ownsSource: { true },
                    enabled: true,
                    canRefresh: { !model.refreshing },
                    refresh: { await model.refresh() },
                    render: render,
                    didDrag: {},
                    nearEndChanged: { _ in }
                )
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private func render(_ row: LibraryFeedRow) -> AnyView {
        guard case .gallery(let summary, _, _) = row.value else { return AnyView(EmptyView()) }
        let item = Int(summary.reference.key.galleryID.value)
        return AnyView(
            Button {
                rootActions.prepareNavigation()
                open(item)
            } label: {
                FeedRow(item: item, namespace: namespace)
            }
            .buttonStyle(.plain)
        )
    }
}

@Observable @MainActor
private final class HostedDetailModel {
    var accessoryOpacity = 1.0
}

private struct HostedDetailContent: View {
    let item: Int
    let model: HostedDetailModel

    var body: some View {
        DetailView(
            item: item,
            modeLabel: "SwiftUI hosting · custom zoom",
            hardEdge: false,
            accessoryOpacity: model.accessoryOpacity
        )
    }
}

@MainActor
final class HostedDetailViewController: UIViewController, CoverZoomDetailViewController {
    let item: Int
    private let model = HostedDetailModel()
    private let customBar = UINavigationBar()
    private var host: UIHostingController<HostedDetailContent>?

    init(item: Int) {
        self.item = item
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        customBar.translatesAutoresizingMaskIntoConstraints = false
        let barItem = UINavigationItem(title: "Detail")
        barItem.leftBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "chevron.left"),
            style: .plain,
            target: self,
            action: #selector(returnToLibrary)
        )
        barItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .action, target: nil, action: nil)
        customBar.setItems([barItem], animated: false)
        view.addSubview(customBar)
        NSLayoutConstraint.activate([
            customBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            customBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            customBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            customBar.heightAnchor.constraint(equalToConstant: 44),
        ])
        customBar.isHidden = false

        let host = UIHostingController(rootView: HostedDetailContent(item: item, model: model))
        self.host = host
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .systemGroupedBackground
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: customBar.bottomAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        customBar.alpha = 1
    }

    func setAccessoryAlpha(_ alpha: CGFloat) {
        model.accessoryOpacity = alpha
        customBar.alpha = alpha
    }

    func hideCustomBarForTransition() {
        customBar.alpha = 0
    }

    @objc private func returnToLibrary() {
        navigationController?.popViewController(animated: true)
    }
}
