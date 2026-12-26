import SwiftUI
import UIKit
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
                    AppAccentLabel("GitHub", systemImage: "arrow.up.right")
                }
                Button(action: checkForUpdate) {
                    HStack {
                        AppAccentLabel("检查更新", systemImage: "arrow.clockwise")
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
                    Label {
                        Text("致谢")
                    } icon: {
                        Image(systemName: "heart").appAccentForeground()
                    }
                }
            }
        }
        .navigationTitle("关于 Ehako（えはこ）").navigationBarTitleDisplayMode(.inline)
        .background {
            UpdateAlertPresenter(prompt: prompt) { update, opensRelease in
                guard prompt?.id == update.id else { return }
                prompt = nil
                if opensRelease { openURL(update.page) }
            }
            .frame(width: 0, height: 0)
        }
        .onDisappear {
            if updates.busy { AppLog.shared.scheduleOperation(area: "distribution", phase: "checkUpdate", outcome: .cancelled) }
            updates.cancel()
            prompt = nil
        }
        .nativeTabPage()
    }

    // Set the tint on this native alert only.
    private struct UpdateAlertPresenter: UIViewControllerRepresentable {
        @Environment(\.appAccent) private var accent
        let prompt: UpdatePrompt?
        let finish: (UpdatePrompt, Bool) -> Void

        func makeUIViewController(context: Context) -> Presenter { Presenter() }

        func updateUIViewController(_ controller: Presenter, context: Context) {
            controller.update(prompt, tint: accent.uiColor, finish: finish)
        }

        static func dismantleUIViewController(_ controller: Presenter, coordinator: Void) {
            controller.update(nil, tint: nil, finish: nil)
        }

        final class Presenter: UIViewController {
            private weak var alert: UIAlertController?
            private var prompt: UpdatePrompt?
            private var tint: UIColor?
            private var finish: ((UpdatePrompt, Bool) -> Void)?

            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                presentIfNeeded()
            }

            func update(_ prompt: UpdatePrompt?, tint: UIColor?, finish: ((UpdatePrompt, Bool) -> Void)?) {
                self.prompt = prompt
                self.tint = tint
                self.finish = finish
                if let alert {
                    if prompt == nil {
                        self.alert = nil
                        alert.dismiss(animated: false)
                    } else {
                        alert.view.tintColor = tint
                    }
                } else {
                    presentIfNeeded()
                }
            }

            private func presentIfNeeded() {
                guard alert == nil, viewIfLoaded?.window != nil, presentedViewController == nil,
                      let prompt else { return }
                let dialog = UIAlertController(title: "发现新版本",
                    message: "Build \(prompt.build) 已发布。要打开该版本的 GitHub 发布页面吗？",
                    preferredStyle: .alert)
                dialog.view.tintColor = tint
                let complete: (Bool) -> Void = { [weak self] opensRelease in
                    guard let self, self.prompt?.id == prompt.id else { return }
                    self.prompt = nil
                    self.alert = nil
                    self.finish?(prompt, opensRelease)
                }
                dialog.addAction(UIAlertAction(title: "前往 GitHub", style: .default) { _ in complete(true) })
                dialog.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in complete(false) })
                alert = dialog
                present(dialog, animated: true)
            }
        }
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
        case .noOfficialRelease: "暂未找到正式版。可从关于页的 GitHub 进入原项目的 Releases，核对作者 YoWenhow 和 Build。"
        case .rateLimited: "GitHub 请求次数已达上限，请稍后重试。"
        case .offline: "当前没有网络连接，联网后可以重试。"
        case .unexpectedRedirect: "已停止意外跳转。请从关于页的 GitHub 进入 Releases，核对作者 YoWenhow 和 Build 后手动更新。"
        case .invalidRelease: "无法识别公开发行信息，请稍后重试。"
        case let .httpStatus(status): "GitHub 返回 HTTP \(status)，请稍后重试。"
        case .networkUnavailable, nil: "暂时无法连接 GitHub。联网后可重试或从关于页的 GitHub 查看 Releases。"
        }
    }
}
