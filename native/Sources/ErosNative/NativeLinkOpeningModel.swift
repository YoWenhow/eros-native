import SwiftUI
import Observation
import ErosCore
import ErosNetworking
import ErosServices
import ErosSession

@MainActor struct NativeClipboardProvider:ClipboardLinkProvider {
    func snapshot() async -> ClipboardLinkSnapshot {
        let board=UIPasteboard.general;let before=board.changeCount
        let value:String?
        if board.hasStrings {value=board.string}
        else if board.hasURLs {value=board.url?.absoluteString}
        else {value=nil}
        return ClipboardLinkSnapshot(text: value, changed: board.changeCount != before, changeCount: before)
    }

    func clear(ifUnchanged changeCount: Int) {
        let board = UIPasteboard.general
        guard board.changeCount == changeCount else { return }
        board.items = []
    }
}
/// Each entrance owns navigation from its visible source page and Tab.
@MainActor @Observable final class NativeLinkOpeningModel {
    private struct Intent {
        let logID = UUID()
        let target: ExternalLinkTarget
        let clipboardChangeCount: Int?
        let scope: SessionScope
        let ticket: NavigationIntentGate.Ticket
    }

    private let online: OnlineLibraryModel
    private let navigation: NativeNavigationModel
    private let tab: Int
    private let coordinator = LinkOpenCoordinator<GalleryRequest>()
    private var intent: Intent?
    private(set) var message: String?

    var busy: Bool { coordinator.busy }
    var canRetry: Bool {
        guard let intent, !busy, message != nil else { return false }
        return current(intent)
    }

    init(online: OnlineLibraryModel, navigation: NativeNavigationModel, tab: Int) {
        self.online = online
        self.navigation = navigation
        self.tab = tab
    }

    func cancel() {
        if busy, let intent {
            AppLog.shared.scheduleOperation(area: "galleryLink", phase: "resolve", outcome: .cancelled, request: intent.logID)
        }
        coordinator.cancel()
        if let intent { navigation.cancel(intent.ticket) }
        intent = nil
        message = nil
    }

    func url(_ value: String) {
        guard !busy, !PrivacyController.shared.locked else { return }
        do {
            open(try ExternalLinkParser.parse(value))
        } catch {
            cancel()
            message = "链接无效，仅支持完整 EH/EX 画廊或图片页面链接。"
            AppLog.shared.scheduleOperation(area: "galleryLink", phase: "parse",
                outcome: .failed(AppDiagnosticCode("LINK_INVALID_INPUT")))
        }
    }

    func open(_ target: ExternalLinkTarget, clipboardChangeCount: Int? = nil) {
        guard !busy, !PrivacyController.shared.locked else { return }
        cancel()
        guard let scope = online.state?.scope, online.canRequestNetwork,
              let ticket = navigation.begin(tab: tab, scope: scope) else {
            message = "当前会话尚未准备好，请完成验证后重试。"
            return
        }
        let intent = Intent(target: target, clipboardChangeCount: clipboardChangeCount, scope: scope, ticket: ticket)
        self.intent = intent
        launch(intent)
    }

    func retry() {
        guard canRetry, let intent else { return }
        AppLog.shared.scheduleOperation(area: "galleryLink", phase: "retry",
            outcome: .recovered(AppDiagnosticCode("LINK_RETRY")), request: intent.logID)
        launch(intent)
    }

    private func current(_ intent: Intent) -> Bool {
        !PrivacyController.shared.locked && online.state?.scope == intent.scope && online.canRequestNetwork &&
            navigation.current(intent.ticket, scope: intent.scope)
    }

    private func launch(_ intent: Intent) {
        let started = coordinator.start(resolve: { try await self.resolve(intent) },
            current: { self.current(intent) }, commit: { request in
                let routeID = UUID()
                let readback = self.clipboardReadback(changeCount: intent.clipboardChangeCount,
                    routeID: routeID, scope: request.scope)
                let route = GalleryDetailRoute(reference: request.reference, scope: request.scope,
                    detailReadback: readback, id: routeID)
                let finished = self.navigation.finish(intent.ticket, scope: intent.scope, route: .detail(route), context: nil)
                AppLog.shared.scheduleOperation(area: "galleryLink", phase: "resolve",
                    outcome: finished ? .succeeded : .cancelled, request: intent.logID)
                self.intent = nil
                self.message = nil
            }, failed: { error in
                AppLog.shared.scheduleOperation(area: "galleryLink", phase: "resolve",
                    outcome: .ended(with: error), request: intent.logID)
                self.message = "无法打开链接，请检查当前站点权限和网络后重试。原页面已保留。"
            })
        if started { message = nil }
    }

    private func clipboardReadback(changeCount: Int?, routeID: UUID, scope: SessionScope)
        -> (@MainActor @Sendable (GalleryDetail) -> Void)? {
        guard let changeCount else { return nil }
        var pending = true
        return { [weak self] _ in
            guard pending else { return }
            pending = false
            let preferences = PreferencesStore.shared.value
            guard let self, preferences.readsClipboard, preferences.clearsClipboardAfterOpening,
                  UIApplication.shared.applicationState == .active, !PrivacyController.shared.locked,
                  self.online.state?.scope == scope, self.navigation.selectedTab == self.tab,
                  self.navigation.reader == nil, self.navigation.paths[self.tab].last?.tabPageID == routeID else { return }
            NativeClipboardProvider().clear(ifUnchanged: changeCount)
        }
    }

    private func resolve(_ intent: Intent) async throws -> GalleryRequest {
        guard current(intent), let services = online.services else { throw CancellationError() }
        let origin = intent.scope
        let manager = online.sessions
        let resolver = ExternalLinkResolver(client: services.client, sessions: services.sessions)
        let request = try await resolver.resolveActiveDetail(intent.target, scope: origin, preferredEH: {
            guard let session = try await manager.preferredEHDetailsSession(origin: origin) else { return nil }
            return try await ExternalLinkResolver.ReadSource(session: session)
        }, sourceSite: { site in
            let session = try await manager.readSession(site: site, origin: origin)
            return try await ExternalLinkResolver.ReadSource(session: session)
        })
        try Task.checkCancellation()
        guard current(intent) else { throw CancellationError() }
        return request
    }
}

private extension ExternalLinkResolver.ReadSource {
    init(session: SiteReadSession) async throws {
        let scope = try await session.current().scope
        let resolver = ExternalLinkResolver(client: session.readClient(policy: NetworkPolicy()), sessions: session)
        self.init(resolver: resolver, scope: scope)
    }
}

struct LinkOpeningFeedback: View {
    let model: NativeLinkOpeningModel

    var body: some View {
        if model.busy || model.message != nil {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    if model.busy {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityHidden(true)
                            Text("正在打开链接…")
                                .font(.subheadline)
                        }
                        .frame(minHeight: 44, alignment: .leading)
                    } else if let message = model.message {
                        Label(message, systemImage: "exclamationmark.circle")
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 10)
                    }
                    Spacer(minLength: 0)
                    Button(model.busy ? "取消" : "关闭", systemImage: "xmark", action: model.cancel)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.circle)
                        .tint(.primary)
                        .controlSize(.large)
                }
                if model.canRetry {
                    Button("重试", systemImage: "arrow.clockwise", action: model.retry)
                        .buttonStyle(.borderedProminent)
                        .appAccentTint()
                        .buttonBorderShape(.capsule)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .accessibleGlass(in: RoundedRectangle(cornerRadius: 24), interactive: false)
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
            .accessibilityElement(children: .contain)
        }
    }
}
private struct OpenGalleryLinkKey:EnvironmentKey {
    static let defaultValue:@MainActor @Sendable (URL) -> Void={_ in}
}
extension EnvironmentValues {
    var openGalleryLink:@MainActor @Sendable (URL) -> Void {
        get{self[OpenGalleryLinkKey.self]}
        set{self[OpenGalleryLinkKey.self]=newValue}
    }
}
