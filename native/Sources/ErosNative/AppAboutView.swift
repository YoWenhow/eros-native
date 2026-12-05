import SwiftUI
import ErosCore
import ErosNetworking
import ErosServices

struct AppAboutView: View {
    private struct UpdatePrompt: Identifiable {
        let build: Int
        let page: URL
        var id: Int { build }
    }

    @Environment(\.openURL) private var openURL
    @State private var updates = LinkOpenCoordinator<ApplicationReleaseComparison>()
    @State private var feedback: String?
    @State private var prompt: UpdatePrompt?
    private let version: String?
    private let build: String?
    private let checkRelease: @MainActor (String?) async throws -> ApplicationReleaseComparison

    init(bundle: Bundle = .main, checkRelease: @escaping @MainActor (String?) async throws -> ApplicationReleaseComparison = {
        try await ApplicationReleaseClient().check(installedBuild: $0)
    }) {
        version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        self.checkRelease = checkRelease
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("应用版本", value: version ?? "未知")
                    .background(NativeMainScrollAnchor())
                LabeledContent("Build", value: build ?? "未知")
            }
            Section {
                Link(destination: ApplicationReleaseClient.repository) {
                    Label("GitHub", systemImage: "arrow.up.right")
                }.appAccentTint()
                Button(action: checkForUpdate) {
                    HStack {
                        Label("检查更新", systemImage: "arrow.clockwise")
                        if updates.busy {
                            Spacer()
                            ProgressView().accessibilityLabel("正在检查更新")
                        }
                    }
                }.disabled(updates.busy)
                if let feedback {
                    Text(feedback).font(.footnote).foregroundStyle(.secondary)
                }
                NavigationLink {
                    AppAcknowledgementsView()
                } label: {
                    Label("致谢", systemImage: "heart")
                }
            }
        }
        .navigationTitle("关于应用").navigationBarTitleDisplayMode(.inline)
        .alert("发现新版本", item: $prompt) { update in
            Button("前往 GitHub") { openURL(update.page) }
            Button("取消", role: .cancel) {}
        } message: { update in
            Text("Build \(update.build) 已发布。要打开该版本的 GitHub 发布页面吗？")
        }
        .onDisappear {
            if updates.busy { AppLog.shared.scheduleOperation(area: "distribution", phase: "checkUpdate", outcome: .cancelled) }
            updates.cancel()
            prompt = nil
        }
        .nativeTabPage()
    }

    private func checkForUpdate() {
        guard !updates.busy else { return }
        feedback = nil
        updates.start(resolve: { try await checkRelease(build) }, current: { true }, commit: { result in
            AppLog.shared.scheduleOperation(area: "distribution", phase: "checkUpdate", outcome: .succeeded)
            switch result {
            case .current: feedback = "已是最新版本。"
            case .installedBuildIsNewer: feedback = "本机 Build 高于最新公开版，目前无可用更新。"
            case let .updateAvailable(build, page): prompt = UpdatePrompt(build: build, page: page)
            }
        }, failed: { error in
            let code: AppDiagnosticCode = switch error as? ApplicationReleaseCheckError {
            case .invalidInstalledBuild: AppDiagnosticCode("UPDATE_BUILD_INVALID")
            case .noOfficialRelease: AppDiagnosticCode("UPDATE_NO_OFFICIAL_RELEASE")
            case .rateLimited: AppDiagnosticCode("UPDATE_RATE_LIMITED")
            case .offline: AppDiagnosticCode("UPDATE_OFFLINE")
            case .unexpectedRedirect: AppDiagnosticCode("UPDATE_REDIRECT")
            case .invalidRelease: AppDiagnosticCode("UPDATE_INVALID_RESPONSE")
            case .httpStatus(let status): AppDiagnosticCode.from(AppError.httpStatus(status))
            case .networkUnavailable, nil: AppDiagnosticCode("UPDATE_NETWORK_FAILED")
            }
            AppLog.shared.scheduleOperation(area: "distribution", phase: "checkUpdate", outcome: .failed(code))
            feedback = message(for: error)
        })
    }

    private func message(for error: any Error) -> String {
        switch error as? ApplicationReleaseCheckError {
        case .invalidInstalledBuild: "无法读取本机 Build 编号。"
        case .noOfficialRelease: "目前没有可用的正式发布版本。"
        case .rateLimited: "GitHub 请求次数已达上限，请稍后重试。"
        case .offline: "当前没有网络连接，联网后可以重试。"
        case .unexpectedRedirect: "GitHub 返回了意外的跳转地址，请稍后重试。"
        case .invalidRelease: "无法识别公开发行信息，请稍后重试。"
        case let .httpStatus(status): "GitHub 返回 HTTP \(status)，请稍后重试。"
        case .networkUnavailable, nil: "暂时无法连接 GitHub，请检查网络后重试。"
        }
    }
}
