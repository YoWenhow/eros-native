import UIKit
import SwiftUI
import OSLog

private let transitionLogger = Logger(subsystem: "org.erosnative.zoomprobe", category: "transition")

struct CustomZoomRoot: UIViewControllerRepresentable {
    let hosting: Bool

    func makeUIViewController(context: Context) -> CustomNavigationController {
        if hosting {
            return CustomNavigationController(rootViewController: HostedFeedViewController())
        }
        return CustomNavigationController(rootViewController: FeedViewController())
    }

    func updateUIViewController(_ controller: CustomNavigationController, context: Context) {}
}

@MainActor
final class CustomNavigationController: UINavigationController, UINavigationControllerDelegate, UIGestureRecognizerDelegate, UITabBarDelegate {
    private let edgePan = UIPanGestureRecognizer()
    private let libraryTabBar = UITabBar()
    private var interaction: UIPercentDrivenInteractiveTransition?
    private var interactivePop = false
    private var pendingItem: Int?

    override func viewDidLoad() {
        super.viewDidLoad()
        delegate = self
        navigationBar.isHidden = true
        interactivePopGestureRecognizer?.isEnabled = false
        edgePan.addTarget(self, action: #selector(handleEdgePan(_:)))
        edgePan.delegate = self
        view.addGestureRecognizer(edgePan)
        libraryTabBar.items = [
            UITabBarItem(title: "Library", image: UIImage(systemName: "books.vertical"), tag: 0),
            UITabBarItem(title: "Other", image: UIImage(systemName: "gearshape"), tag: 1),
        ]
        libraryTabBar.delegate = self
        libraryTabBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(libraryTabBar)
        NSLayoutConstraint.activate([
            libraryTabBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            libraryTabBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            libraryTabBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        ])
        additionalSafeAreaInsets.bottom = 49
    }

    func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
        guard tabBar === libraryTabBar, item.tag == 0 else { return }
        if topViewController is any CoverZoomDetailViewController {
            popToRootViewController(animated: true)
        } else {
            (viewControllers.first as? HostedFeedViewController)?.reselectLibraryTab()
        }
    }

    func open(item: Int) {
        transitionLogger.error("open item \(item), has coordinator \(self.transitionCoordinator != nil)")
        if transitionCoordinator != nil {
            pendingItem = item
        } else {
            if viewControllers.first is HostedFeedViewController {
                pushViewController(HostedDetailViewController(item: item), animated: true)
            } else {
                pushViewController(DetailViewController(item: item), animated: true)
            }
        }
    }

    func sourceCover(item: Int, container: UIView) -> CoverAnchor? {
        viewControllers.compactMap { ($0 as? any CoverZoomFeedViewController)?.coverAnchor(item: item, container: container) }.first
    }

    func navigationController(_ navigationController: UINavigationController,
                              animationControllerFor operation: UINavigationController.Operation,
                              from fromVC: UIViewController,
                              to toVC: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        CoverZoomAnimator(operation: operation, navigation: self)
    }

    func navigationController(_ navigationController: UINavigationController,
                              interactionControllerFor animationController: any UIViewControllerAnimatedTransitioning)
        -> (any UIViewControllerInteractiveTransitioning)? {
        interactivePop ? interaction : nil
    }

    func navigationController(_ navigationController: UINavigationController,
                              didShow viewController: UIViewController, animated: Bool) {
        interaction = nil
        interactivePop = false
        if let pendingItem {
            self.pendingItem = nil
            Task { @MainActor [weak self] in
                self?.open(item: pendingItem)
            }
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer === edgePan && topViewController is any CoverZoomDetailViewController && edgePan.location(in: view).x <= 30
    }

    @objc private func handleEdgePan(_ recognizer: UIScreenEdgePanGestureRecognizer) {
        let progress = max(0, min(1, recognizer.translation(in: view).x / view.bounds.width))
        switch recognizer.state {
        case .began:
            interaction = UIPercentDrivenInteractiveTransition()
            interactivePop = true
            popViewController(animated: true)
        case .changed:
            interaction?.update(progress)
        case .ended:
            guard let interaction else { return }
            interaction.completionCurve = .easeInOut
            interaction.completionSpeed = 1
            if progress > 0.22 || recognizer.velocity(in: view).x > 900 {
                interaction.finish()
            } else {
                interaction.cancel()
            }
            interactivePop = false
        case .cancelled, .failed:
            interaction?.cancel()
            interactivePop = false
        default:
            break
        }
    }
}

@MainActor
private final class CoverZoomAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let operation: UINavigationController.Operation
    private weak var navigation: CustomNavigationController?

    init(operation: UINavigationController.Operation, navigation: CustomNavigationController) {
        self.operation = operation
        self.navigation = navigation
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval { 0.35 }

    func animateTransition(using transitionContext: any UIViewControllerContextTransitioning) {
        guard let fromView = transitionContext.view(forKey: .from),
              let toView = transitionContext.view(forKey: .to),
              let detail = (operation == .push ? transitionContext.viewController(forKey: .to) : transitionContext.viewController(forKey: .from)) as? any CoverZoomDetailViewController else {
            transitionContext.completeTransition(false)
            return
        }
        guard let sourceCover = navigation?.sourceCover(item: detail.item, container: transitionContext.containerView) else {
            transitionLogger.error("missing source cover \(detail.item)")
            transitionContext.completeTransition(false)
            return
        }
        let container = transitionContext.containerView
        container.layoutIfNeeded()
        toView.frame = container.bounds
        toView.layoutIfNeeded()
        detail.view.frame = container.bounds
        detail.view.layoutIfNeeded()
        let sourceRect = sourceCover.rect
        if UIAccessibility.isReduceMotionEnabled {
            sourceCover.view?.alpha = 1
            if operation == .push {
                container.addSubview(toView)
                toView.alpha = 0
            } else {
                container.insertSubview(toView, belowSubview: fromView)
                toView.isUserInteractionEnabled = true
            }
            UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseInOut]) {
                if self.operation == .push {
                    toView.alpha = 1
                } else {
                    fromView.alpha = 0
                }
            } completion: { _ in
                let cancelled = transitionContext.transitionWasCancelled
                if self.operation == .pop && cancelled {
                    fromView.alpha = 1
                }
                transitionContext.completeTransition(!cancelled)
            }
            return
        }
        let finalCenter = CGPoint(x: container.bounds.midX, y: container.bounds.midY)
        let sourceCenter = CGPoint(x: sourceRect.midX, y: sourceRect.midY)
        let zoom = CGAffineTransform(
            a: sourceRect.width / container.bounds.width,
            b: 0,
            c: 0,
            d: sourceRect.height / container.bounds.height,
            tx: sourceCenter.x - finalCenter.x,
            ty: sourceCenter.y - finalCenter.y
        )
        sourceCover.view?.alpha = 1
        detail.view.clipsToBounds = true
        if operation == .push {
            container.addSubview(toView)
            toView.transform = zoom
            toView.layer.cornerRadius = 8
            toView.alpha = 0
            detail.setAccessoryAlpha(0)
        } else {
            container.insertSubview(toView, belowSubview: fromView)
            toView.isUserInteractionEnabled = true
            fromView.layer.cornerRadius = 0
            detail.setAccessoryAlpha(1)
            detail.hideCustomBarForTransition()
        }
        let duration = transitionDuration(using: transitionContext)
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseInOut]) {
            if self.operation == .push {
                toView.transform = .identity
                toView.layer.cornerRadius = 0
                toView.alpha = 1
                sourceCover.view?.alpha = 0
                detail.setAccessoryAlpha(1)
            } else {
                fromView.transform = zoom
                fromView.layer.cornerRadius = 8
                fromView.alpha = 0
                detail.setAccessoryAlpha(0)
            }
        } completion: { _ in
            let cancelled = transitionContext.transitionWasCancelled
            sourceCover.view?.alpha = 1
            if self.operation == .push || cancelled {
                detail.view.transform = .identity
                detail.view.layer.cornerRadius = 0
                detail.setAccessoryAlpha(1)
            }
            if self.operation == .pop && cancelled {
                fromView.alpha = 1
            }
            transitionContext.completeTransition(!cancelled)
        }
    }
}

@MainActor
final class FeedViewController: UITableViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Library"
        tableView.register(FeedCell.self, forCellReuseIdentifier: "feed")
        tableView.separatorStyle = .none
        tableView.rowHeight = 156
        tableView.contentInsetAdjustmentBehavior = .always
        let header = UIView(frame: CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 72))
        header.autoresizingMask = .flexibleWidth
        let title = UILabel()
        title.translatesAutoresizingMaskIntoConstraints = false
        title.text = "Library"
        title.font = .boldSystemFont(ofSize: 34)
        header.addSubview(title)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 20),
            title.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ])
        tableView.tableHeaderView = header
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { 40 }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "feed", for: indexPath) as! FeedCell
        cell.item = indexPath.row + 1
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        (navigationController as? CustomNavigationController)?.open(item: indexPath.row + 1)
    }

    func coverAnchor(item: Int, container: UIView) -> CoverAnchor? {
        guard let cover = (tableView.cellForRow(at: IndexPath(row: item - 1, section: 0)) as? FeedCell)?.cover else { return nil }
        return CoverAnchor(view: cover, rect: cover.convert(cover.bounds, to: container))
    }
}

@MainActor
private final class FeedCell: UITableViewCell {
    let cover = CoverView(frame: .zero)
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    var item = 0 {
        didSet {
            cover.item = item
            titleLabel.text = "Synthetic gallery \(item)"
        }
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        contentView.backgroundColor = .secondarySystemGroupedBackground
        contentView.layer.cornerRadius = 12
        cover.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        subtitleLabel.font = .preferredFont(forTextStyle: .subheadline)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.text = "Custom cover zoom · fixed finish"
        contentView.addSubview(cover)
        contentView.addSubview(titleLabel)
        contentView.addSubview(subtitleLabel)
        NSLayoutConstraint.activate([
            cover.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            cover.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            cover.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
            cover.widthAnchor.constraint(equalToConstant: 96),
            cover.heightAnchor.constraint(equalToConstant: 120),
            titleLabel.leadingAnchor.constraint(equalTo: cover.trailingAnchor, constant: 16),
            titleLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            titleLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor, constant: -14),
            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
}

@MainActor
final class DetailViewController: UIViewController {
    let item: Int
    private let cover = CoverView(frame: .zero)
    private let titleLabel = UILabel()
    private let modeLabel = UILabel()
    private let cards = UIStackView()
    private let customBar = UINavigationBar()

    init(item: Int) {
        self.item = item
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Detail"
        view.backgroundColor = .systemGroupedBackground
        customBar.translatesAutoresizingMaskIntoConstraints = false
        let barItem = UINavigationItem(title: "Detail")
        barItem.leftBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "chevron.left"), style: .plain, target: self, action: #selector(returnToLibrary))
        barItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .action, target: nil, action: nil)
        customBar.setItems([barItem], animated: false)
        view.addSubview(customBar)
        NSLayoutConstraint.activate([
            customBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            customBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            customBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
        ])
        cover.item = item
        cover.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        modeLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.text = "Synthetic gallery \(item)"
        modeLabel.font = .preferredFont(forTextStyle: .caption1)
        modeLabel.textColor = .secondaryLabel
        modeLabel.text = "Custom UIKit zoom · percent driven"

        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: customBar.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        let header = UIView()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.backgroundColor = .secondarySystemGroupedBackground
        header.layer.cornerRadius = 12
        scroll.addSubview(header)
        header.addSubview(cover)
        header.addSubview(titleLabel)
        header.addSubview(modeLabel)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -16),
            cover.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 12),
            cover.topAnchor.constraint(equalTo: header.topAnchor, constant: 12),
            cover.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -12),
            cover.widthAnchor.constraint(equalToConstant: 96),
            cover.heightAnchor.constraint(equalToConstant: 120),
            titleLabel.leadingAnchor.constraint(equalTo: cover.trailingAnchor, constant: 16),
            titleLabel.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -16),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor, constant: -14),
            modeLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            modeLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            modeLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
        ])

        cards.translatesAutoresizingMaskIntoConstraints = false
        cards.axis = .vertical
        cards.spacing = 20
        scroll.addSubview(cards)
        NSLayoutConstraint.activate([
            cards.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 20),
            cards.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 16),
            cards.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -16),
            cards.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),
        ])
        for index in 1...12 {
            let card = UILabel()
            card.text = "Synthetic detail section \(index)"
            card.textAlignment = .center
            card.textColor = .secondaryLabel
            card.backgroundColor = .secondarySystemGroupedBackground
            card.layer.cornerRadius = 12
            card.clipsToBounds = true
            card.heightAnchor.constraint(equalToConstant: 100).isActive = true
            cards.addArrangedSubview(card)
        }
    }

    func setAccessoryAlpha(_ alpha: CGFloat) {
        titleLabel.alpha = alpha
        modeLabel.alpha = alpha
        cards.alpha = alpha
        customBar.alpha = alpha
    }

    func hideCustomBarForTransition() {
        customBar.alpha = 0
    }

    @objc private func returnToLibrary() {
        navigationController?.popViewController(animated: true)
    }
}

@MainActor
final class CoverView: UIView {
    var item = 0 {
        didSet { updateColors() }
    }
    private let gradient = CAGradientLayer()
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.addSublayer(gradient)
        layer.cornerRadius = 8
        clipsToBounds = true
        isUserInteractionEnabled = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .preferredFont(forTextStyle: .caption1)
        label.textColor = .white
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func layoutSubviews() {
        super.layoutSubviews()
        gradient.frame = bounds
        label.text = item > 0 ? "COVER \(item)" : nil
    }

    private func updateColors() {
        let hue = CGFloat(item * 37 % 100) / 100
        gradient.colors = [
            UIColor(hue: hue, saturation: 0.65, brightness: 0.85, alpha: 1).cgColor,
            UIColor.systemIndigo.cgColor,
        ]
        gradient.startPoint = CGPoint(x: 0, y: 0)
        gradient.endPoint = CGPoint(x: 1, y: 1)
    }
}
