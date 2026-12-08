import SwiftUI
import UIKit

@MainActor final class LibraryZoomSources {
    private final class Entry {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    private var entries: [DetailTransitionSource: Entry] = [:]

    func register(_ view: UIView, for source: DetailTransitionSource) {
        if entries[source]?.view !== view {
            entries[source] = Entry(view)
        }
    }

    func remove(_ view: UIView, for source: DetailTransitionSource) {
        if entries[source]?.view === view {
            entries.removeValue(forKey: source)
        }
    }

    func view(for source: DetailTransitionSource) -> UIView? {
        let view = entries[source]?.view
        let resolved = view.flatMap { candidate in
            candidate.window != nil && candidate.bounds.width > 1 && candidate.bounds.height > 1
                ? candidate : nil
        }
        #if DEBUG
        NativeUITrace.shared.event("library.zoom.source", [
            "resolved": resolved != nil, "width": resolved?.bounds.width ?? 0,
            "height": resolved?.bounds.height ?? 0,
        ])
        #endif
        return resolved
    }
}

extension EnvironmentValues {
    @Entry var libraryZoomSources: LibraryZoomSources? = nil
}

/// The native transition snapshots the artwork's live view at its fitted size.
struct LibraryUIKitCover<Content: View>: UIViewRepresentable {
    let source: DetailTransitionSource
    let registry: LibraryZoomSources
    let size: CGSize
    var alternateSource: DetailTransitionSource? = nil
    let content: Content

    func makeUIView(context: Context) -> CoverView {
        CoverView()
    }

    func updateUIView(_ view: CoverView, context: Context) {
        let environment = context.environment
        let configuration = UIHostingConfiguration {
            content
                .environment(\.self, environment)
                .frame(width: size.width, height: size.height)
        }.margins(.all, 0)
        var sources = [source]
        if let alternateSource, alternateSource != source {
            sources.append(alternateSource)
        }
        view.update(configuration: configuration, registry: registry, sources: sources)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: CoverView, context: Context) -> CGSize? {
        size
    }

    static func dismantleUIView(_ view: CoverView, coordinator: ()) {
        view.detach()
    }

    @MainActor final class CoverView: UIView {
        private var artwork: (UIView & UIContentView)?
        private weak var registry: LibraryZoomSources?
        private var sources: [DetailTransitionSource] = []

        init() {
            super.init(frame: .zero)
            clipsToBounds = true
            isOpaque = false
            isUserInteractionEnabled = false
            accessibilityElementsHidden = true
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        func update(configuration: any UIContentConfiguration, registry: LibraryZoomSources,
                    sources: [DetailTransitionSource]) {
            if self.registry !== registry || self.sources != sources {
                detach()
                self.registry = registry
                self.sources = sources
            }
            if let artwork {
                artwork.configuration = configuration
            } else {
                let view = configuration.makeContentView()
                view.isOpaque = false
                view.backgroundColor = .clear
                view.frame = bounds
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                addSubview(view)
                artwork = view
            }
            registerIfAttached()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            registerIfAttached()
        }

        func detach() {
            for source in sources {
                registry?.remove(self, for: source)
            }
            sources.removeAll()
            registry = nil
        }

        private func registerIfAttached() {
            guard let registry else { return }
            if window != nil {
                for source in sources {
                    registry.register(self, for: source)
                }
            } else {
                for source in sources {
                    registry.remove(self, for: source)
                }
            }
        }
    }
}

/// Register the fitted cover while its artwork loads, fails, or is evicted.
struct GalleryCoverSource<Content: View>: View {
    let source: DetailTransitionSource
    var nativeSize: CGSize? = nil
    @ViewBuilder let content: () -> Content
    @Environment(\.libraryZoomSources) private var registry

    var body: some View {
        Group {
            if let registry, let nativeSize {
                LibraryUIKitCover(source: source, registry: registry, size: nativeSize, content: content())
            } else {
                content()
            }
        }.matchedTransitionSource(id: source.item, in: source.namespace)
    }
}

struct GalleryRouteTransition: ViewModifier {
    let route: OnlineRoute
    let reduceMotion: Bool
    var outerOwnsTransition = false

    func body(content: Content) -> some View {
        content.navigationTransition(
            outerOwnsTransition ? AnyNavigationTransition(.automatic)
                : route.transitionSource?.transition(reduceMotion: reduceMotion) ?? AnyNavigationTransition(.automatic)
        )
    }
}
