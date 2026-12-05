import SwiftUI
import Network
import ErosCore
import ErosServices

enum GalleryTitleNetwork: Equatable, Sendable {
    case checking, online, offline
}

@MainActor final class GalleryTitleReachability: ObservableObject {
    @Published private(set) var availability: GalleryTitleNetwork = .checking
    private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let state: GalleryTitleNetwork = path.status == .unsatisfied ? .offline : .online
            Task { @MainActor [weak self] in
                guard let self, self.availability != state else { return }
                self.availability = state
            }
        }
        monitor.start(queue: DispatchQueue(label: "Eros.GalleryTitleReachability"))
    }

    deinit { monitor.cancel() }
}

extension EnvironmentValues {
    @Entry var galleryTitleLookup: GalleryTitleLookup? = nil
    @Entry var galleryTitleNetwork: GalleryTitleNetwork = .online
}

struct GalleryTitleView<Content: View>: View {
    let summary: GallerySummary
    let scope: SessionScope
    private let loadsMissingTitles: Bool
    private let waitsForJapaneseTitle: Bool
    private let waitingForExternalTitle: Bool
    @ViewBuilder var content: (String, GallerySourceTitles?) -> Content

    init(summary: GallerySummary, scope: SessionScope, waitsForJapaneseTitle: Bool = true,
         @ViewBuilder content: @escaping (String) -> Content) {
        self.init(summary: summary, scope: scope, waitsForJapaneseTitle: waitsForJapaneseTitle,
            titleAndSource: { title, _ in content(title) })
    }

    init(summary: GallerySummary, scope: SessionScope, loadsMissingTitles: Bool = true,
         waitsForJapaneseTitle: Bool = true, waitingForExternalTitle: Bool = false,
         @ViewBuilder titleAndSource: @escaping (String, GallerySourceTitles?) -> Content) {
        self.summary = summary
        self.scope = scope
        self.loadsMissingTitles = loadsMissingTitles
        self.waitsForJapaneseTitle = waitsForJapaneseTitle
        self.waitingForExternalTitle = waitingForExternalTitle
        content = titleAndSource
    }

    @ObservedObject private var preferences = PreferencesStore.shared
    @Environment(\.galleryTitleLookup) private var lookup
    @Environment(\.galleryTitleNetwork) private var network
    @State private var loaded: (request: Request, titles: GallerySourceTitles?)?

    private struct Request: Hashable {
        let lookup: ObjectIdentifier
        let scope: SessionScope
        let reference: GalleryReference
    }

    var body: some View {
        let request = lookup.map { Request(lookup: ObjectIdentifier($0), scope: scope, reference: summary.reference) }
        let resolved = loaded?.request == request
        let lookupRequest = loadsMissingTitles && summary.sourceTitles == nil && network != .checking ? request : nil
        let sourceTitles = summary.sourceTitles ?? (resolved ? loaded?.titles : nil)
        let preferred = preferences.value.galleryTitleStyle
        let mayWait = network != .offline && sourceTitles == nil && preferred == .japanese
        let waitsForLookup = waitsForJapaneseTitle && request != nil && !resolved
        let waiting = mayWait && (waitsForLookup || waitingForExternalTitle)
        let title = waiting ? String(localized: "正在获取标题…") : DetailTitlePresentation(
            sourceTitles: sourceTitles, fallbackTitle: summary.title, preferred: preferred, showsSubtitle: false).primary

        content(title, sourceTitles)
            .onChange(of: network, initial: true) { _, availability in
                // Once an offline row shows its saved title, reconnecting does not replace it in place.
                guard availability == .offline, waitsForJapaneseTitle, loadsMissingTitles, summary.sourceTitles == nil,
                      let request, loaded?.request != request else { return }
                loaded = (request, nil)
            }
            .task(id: lookupRequest) {
                guard let request = lookupRequest, let lookup, loaded?.request != request else { return }
                guard network == .online else {
                    if waitsForJapaneseTitle { loaded = (request, nil) }
                    return
                }
                let titles = await lookup.titles(for: request.reference, scope: request.scope)
                guard !Task.isCancelled, loaded?.request != request else { return }
                loaded = (request, titles)
            }
    }
}
