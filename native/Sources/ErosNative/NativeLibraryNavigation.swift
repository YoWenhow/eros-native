import SwiftUI
import UIKit

private struct LibraryNativeDetailKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    var libraryNativeDetailID: UUID? {
        get { self[LibraryNativeDetailKey.self] }
        set { self[LibraryNativeDetailKey.self] = newValue }
    }
}

@MainActor private final class LibraryDetailInput: ObservableObject {
    @Published var isEnabled = false
}

private struct LibraryDetailContent<Content: View>: View {
    @ObservedObject var input: LibraryDetailInput
    let content: Content

    var body: some View {
        content.allowsHitTesting(input.isEnabled)
    }
}

/// UIKit owns sourced Zoom steps. SwiftUI keeps the ordinary path between those
/// steps, including the actual source page and its scroll position.
struct NativeLibraryNavigation<Root: View, Destination: View>: View {
    @ObservedObject var navigation: NativeNavigationModel
    let tab: Int
    @ViewBuilder let root: () -> Root
    @ViewBuilder let destination: (OnlineRoute) -> Destination
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sources = LibraryZoomSources()

    var body: some View {
        if reduceMotion {
            NavigationStack(path: navigation.path(tab)) {
                root().navigationDestination(for: OnlineRoute.self, destination: destination)
            }
        } else {
            LibraryRouteContainer(navigation: navigation, tab: tab, sources: sources,
                root: AnyView(segment(after: nil, content: root)), detail: { route, input in
                    AnyView(segment(after: route) {
                        LibraryDetailContent(input: input, content: destination(route))
                            .environment(\.libraryNativeDetailID, route.tabPageID)
                            .toolbar {
                                ToolbarItem(placement: .topBarLeading) {
                                    Button {
                                        navigation.returnFromPathPage(route, in: tab)
                                    } label: {
                                        Image(systemName: "chevron.left")
                                    }
                                    .accessibilityLabel("返回")
                                }
                            }
                    })
                })
                .ignoresSafeArea()
        }
    }

    private func segment<Content: View>(after anchor: OnlineRoute?, @ViewBuilder content: () -> Content) -> some View {
        NavigationStack(path: navigation.zoomSegmentPath(in: tab, after: anchor)) {
            content().navigationDestination(for: OnlineRoute.self, destination: destination)
        }
        .environment(\.libraryZoomSources, sources)
    }
}

private struct LibraryRouteContainer: UIViewControllerRepresentable {
    let navigation: NativeNavigationModel
    let tab: Int
    let sources: LibraryZoomSources
    let root: AnyView
    let detail: (OnlineRoute, LibraryDetailInput) -> AnyView

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = UINavigationController()
        controller.setNavigationBarHidden(true, animated: false)
        context.coordinator.install(controller, input: self, environment: context.environment)
        return controller
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {
        context.coordinator.update(controller, input: self, environment: context.environment)
    }

    static func dismantleUIViewController(_ controller: UINavigationController, coordinator: Coordinator) {
        controller.delegate = nil
        coordinator.invalidate()
    }

    @MainActor final class DetailHost: UIHostingController<AnyView> {
        var inspectTransition: (() -> Void)?

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            inspectTransition?()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            inspectTransition?()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            inspectTransition?()
        }
    }

    @MainActor final class Coordinator: NSObject, UINavigationControllerDelegate {
        private final class MountedDetail {
            let number: Int
            let route: OnlineRoute
            let host: DetailHost
            let sourceHost: UIViewController
            let contentInput: LibraryDetailInput
            var returned = false

            init(number: Int, route: OnlineRoute, host: DetailHost, sourceHost: UIViewController,
                 contentInput: LibraryDetailInput) {
                self.number = number
                self.route = route
                self.host = host
                self.sourceHost = sourceHost
                self.contentInput = contentInput
            }
        }

        private var input: LibraryRouteContainer?
        private var environment: EnvironmentValues?
        private var rootHost: UIHostingController<AnyView>?
        private var mounted: [MountedDetail] = []
        private weak var observedTransition: AnyObject?
        private weak var issuingPush: DetailHost?
        private var transitionInFlight = false
        private var settlement: UUID?
        private var nextNumber = 0

        func invalidate() {
            input = nil
            environment = nil
            rootHost = nil
            retireDetails(after: 0)
            settlement = nil
            observedTransition = nil
        }

        func install(_ controller: UINavigationController, input: LibraryRouteContainer, environment: EnvironmentValues) {
            let host = UIHostingController(rootView: AnyView(input.root.environment(\.self, environment)))
            host.view.backgroundColor = .systemBackground
            rootHost = host
            controller.setViewControllers([host], animated: false)
            controller.delegate = self
            update(controller, input: input, environment: environment)
        }

        func update(_ controller: UINavigationController, input: LibraryRouteContainer, environment: EnvironmentValues) {
            self.input = input
            self.environment = environment
            rootHost?.rootView = AnyView(input.root.environment(\.self, environment))
            let desired = input.navigation.zoomRoutes(in: input.tab)
            for (detail, route) in zip(mounted, desired) {
                guard !detail.returned, detail.route == route else { break }
                detail.host.rootView = AnyView(input.detail(route, detail.contentInput).environment(\.self, environment))
            }
            observeTransition(in: controller)
            reconcile(controller, desired: desired)
        }

        private func reconcile(_ controller: UINavigationController, desired: [OnlineRoute], afterDidShow: Bool = false) {
            guard issuingPush == nil, let input, let environment, let rootHost else { return }
            let shared = zip(mounted, desired).prefix { $0.0.route == $0.1 }.count
            // UIKit can start the next push while it animates the tail of a
            // confirmed pop. Require the outgoing controller to be off-stack.
            let replacingReturn = mounted.last.map { outgoing in
                outgoing.returned && shared == mounted.count - 1 && desired.count > shared
                    && controller.topViewController === outgoing.sourceHost
                    && controller.viewControllers.count == mounted.count
            } ?? false
            guard replacingReturn
                    || (!transitionInFlight && (afterDidShow || controller.transitionCoordinator == nil)) else { return }

            let animated = controller.view.window != nil && !UIAccessibility.isReduceMotionEnabled
            if replacingReturn {
                retireDetails(after: shared)
                observedTransition = nil
                settlement = nil
            } else if let top = mounted.last, shared < mounted.count {
                guard controller.topViewController === top.host else { return }
                for detail in mounted.dropFirst(shared) {
                    detail.host.view.isUserInteractionEnabled = false
                }
                transitionInFlight = true
                if shared == mounted.count - 1 {
                    controller.popViewController(animated: animated)
                } else {
                    let target: UIViewController = shared == 0 ? rootHost : mounted[shared - 1].host
                    controller.popToViewController(target, animated: animated)
                }
                observeTransition(in: controller)
                return
            }

            let predecessor: UIViewController = mounted.last.map { $0.host as UIViewController } ?? rootHost
            guard desired.indices.contains(shared), controller.topViewController === predecessor,
                  let source = desired[shared].transitionSource else { return }
            push(desired[shared], from: predecessor, source: source, in: controller, input: input,
                 environment: environment, animated: animated, replacingReturn: replacingReturn)
        }

        private func push(_ route: OnlineRoute, from predecessor: UIViewController, source: DetailTransitionSource,
                          in controller: UINavigationController, input: LibraryRouteContainer,
                          environment: EnvironmentValues, animated: Bool, replacingReturn: Bool) {
            let contentInput = LibraryDetailInput()
            let host = DetailHost(rootView: AnyView(input.detail(route, contentInput).environment(\.self, environment)))
            host.view.backgroundColor = .systemBackground
            nextNumber += 1
            let detail = MountedDetail(number: nextNumber, route: route, host: host,
                                       sourceHost: predecessor, contentInput: contentInput)
            mounted.append(detail)
            host.inspectTransition = { [weak self, weak controller] in
                guard let controller else { return }
                self?.observeTransition(in: controller)
            }
            let tab = input.tab
            let options = UIViewController.Transition.ZoomOptions()
            options.interactiveDismissShouldBegin = { [weak self, weak detail] context in
                guard let self, let detail, self.mounted.last === detail, let input = self.input else { return false }
                return context.willBegin && input.navigation.canDismissUIKitZoom(detail.route, in: tab)
            }
            host.preferredTransition = .zoom(options: options) { [weak sources = input.sources] _ in
                let view = sources?.view(for: source)
                #if DEBUG
                NativeUITrace.shared.event("library.uikit.source", [
                    "tab": tab, "matched": view != nil,
                    "width": Double(view?.bounds.width ?? 0),
                    "height": Double(view?.bounds.height ?? 0)
                ])
                #endif
                return view
            }
            #if DEBUG
            NativeUITrace.shared.event("library.uikit.push", [
                "tab": tab, "host": detail.number, "animated": animated, "interruptsReturn": replacingReturn
            ])
            #endif
            transitionInFlight = true
            issuingPush = host
            controller.pushViewController(host, animated: animated)
            issuingPush = nil
            observeTransition(in: controller)
        }

        func navigationController(_ controller: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
            guard issuingPush == nil || viewController === issuingPush else { return }
            settlement = nil
            transitionInFlight = true
            observeTransition(in: controller)
        }

        private func observeTransition(in controller: UINavigationController) {
            guard let detail = mounted.last,
                  let transition = controller.transitionCoordinator,
                  let from = transition.viewController(forKey: .from),
                  let to = transition.viewController(forKey: .to),
                  (from === detail.sourceHost && to === detail.host)
                    || (from === detail.host && to === detail.sourceHost) else { return }
            let object = transition as AnyObject
            guard observedTransition !== object else { return }
            observedTransition = object
            let identity = ObjectIdentifier(object)
            let decide: (UIViewControllerTransitionCoordinatorContext) -> Void = { [weak self, weak detail] context in
                guard let self, let detail, self.mounted.last === detail,
                      let observedTransition, ObjectIdentifier(observedTransition) == identity else { return }
                let destination = context.viewController(forKey: context.isCancelled ? .from : .to)
                let returnsToSource = destination === detail.sourceHost
                #if DEBUG
                NativeUITrace.shared.event("library.uikit.decision", [
                    "tab": self.input?.tab ?? -1, "host": detail.number, "cancelled": context.isCancelled,
                    "root": destination === rootHost, "returnsToSource": returnsToSource
                ])
                #endif
                if returnsToSource { commitReturn(detail) }
            }
            transition.notifyWhenInteractionChanges(decide)
            transition.animate(alongsideTransition: nil, completion: decide)
        }

        private func commitReturn(_ detail: MountedDetail) {
            guard !detail.returned, mounted.contains(where: { $0 === detail }), let input else { return }
            detail.returned = true
            // Disable outgoing hit testing before accepting taps on the source.
            detail.host.view.isUserInteractionEnabled = false
            let accepted = input.navigation.finishUIKitZoomReturn(detail.route, in: input.tab)
            #if DEBUG
            NativeUITrace.shared.event("library.uikit.commit", ["tab": input.tab, "host": detail.number, "accepted": accepted])
            #else
            _ = accepted
            #endif
        }

        private func retireDetails(after count: Int) {
            for detail in mounted.dropFirst(count) {
                detail.host.inspectTransition = nil
            }
            mounted.removeLast(mounted.count - count)
        }

        func navigationController(_ controller: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
            guard controller.topViewController === viewController,
                  issuingPush == nil || viewController === issuingPush else { return }
            let shownIndex = mounted.firstIndex { $0.host === viewController }
            guard shownIndex != nil || viewController === rootHost else { return }
            let shown = shownIndex.map { mounted[$0] }
            let visibleDepth = shownIndex.map { $0 + 1 } ?? 0
            let returned = mounted.dropFirst(visibleDepth).first
            for detail in mounted.dropFirst(visibleDepth) {
                detail.host.view.isUserInteractionEnabled = false
            }
            let token = UUID()
            settlement = token
            #if DEBUG
            let hostNumber = mounted.last?.number ?? 0
            #endif
            Task { @MainActor [weak self, weak controller, weak viewController, weak shown, weak returned] in
                guard let self, let controller, let viewController, controller.topViewController === viewController,
                      settlement == token, let input else { return }
                if let returned, mounted.indices.contains(visibleDepth), mounted[visibleDepth] === returned {
                    commitReturn(returned)
                    retireDetails(after: visibleDepth)
                    observedTransition = nil
                }
                if let shown, mounted.last === shown, !shown.returned,
                   input.navigation.zoomRoutes(in: input.tab).last == shown.route,
                   !shown.contentInput.isEnabled {
                    // The host stays interactive for UIKit to reverse the push.
                    // Only the entering detail's controls wait for settlement.
                    shown.contentInput.isEnabled = true
                    #if DEBUG
                    NativeUITrace.shared.event("library.uikit.detailInput", [
                        "tab": input.tab, "host": shown.number, "enabled": true
                    ])
                    #endif
                }
                #if DEBUG
                NativeUITrace.shared.event("library.uikit.didShow", [
                    "tab": input.tab, "host": hostNumber, "root": visibleDepth == 0, "zoomDepth": visibleDepth,
                    "pathDepth": input.navigation.paths[input.tab].count
                ])
                #endif
                settlement = nil
                transitionInFlight = false
                reconcile(controller, desired: input.navigation.zoomRoutes(in: input.tab), afterDidShow: true)
            }
        }
    }
}
