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
        return ClipboardLinkSnapshot(text:value,changed:board.changeCount != before)
    }
}
/// Each entrance owns navigation from its visible source page and Tab.
@MainActor @Observable final class NativeLinkOpeningModel {
    private struct Intent {
        let logID = UUID()
        let target: ExternalLinkTarget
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

    func open(_ target: ExternalLinkTarget) {
        guard !busy, !PrivacyController.shared.locked else { return }
        cancel()
        guard let scope = online.state?.scope, online.canRequestNetwork,
              let ticket = navigation.begin(tab: tab, scope: scope) else {
            message = "当前会话尚未准备好，请完成验证后重试。"
            return
        }
        let intent = Intent(target: target, scope: scope, ticket: ticket)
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
                let route = GalleryDetailRoute(reference: request.reference, scope: request.scope)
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

struct LinkOpeningFeedback:View {
    let model:NativeLinkOpeningModel
    var body:some View {
        if model.busy || model.message != nil {
            VStack(alignment:.leading,spacing:8) {
                if model.busy {
                    HStack {ProgressView();Text("正在打开链接…");Spacer();Button("取消"){model.cancel()}}
                }
                if let message=model.message {Text(message).font(.footnote).foregroundStyle(.secondary)}
                if !model.busy {
                    ViewThatFits(in:.horizontal) {
                        HStack {recoveryButtons}.fixedSize(horizontal:true,vertical:false)
                        VStack(alignment:.leading,spacing:8) {recoveryButtons}
                    }.font(.footnote)
                }
            }.padding().background(.regularMaterial).buttonStyle(.borderless)
        }
    }
    @ViewBuilder private var recoveryButtons:some View {
        if model.canRetry {Button("重试"){model.retry()}}
        Button("关闭"){model.cancel()}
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
