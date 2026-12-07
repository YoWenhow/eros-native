import SwiftUI
import WebKit
import ErosCore
import ErosNetworking
import ErosSession

struct SiteConfigurationWebSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser: SiteConfigurationWebBrowser
    @State private var closing = false
    let onReturn: (String?) -> Void

    init(manager: SessionManager, scope: SessionScope, onReturn: @escaping (String?) -> Void) {
        _browser = StateObject(wrappedValue: SiteConfigurationWebBrowser(manager: manager, scope: scope))
        self.onReturn = onReturn
    }

    var body: some View {
        NavigationStack {
            SiteConfigurationWebView(webView: browser.webView)
                .overlay {
                    if let message = browser.message {
                        ContentUnavailableView("站点设置", systemImage: "globe", description: Text(verbatim: message))
                    } else if browser.loading {
                        ProgressView("正在打开网站设置…")
                    }
                }
                .navigationTitle("网站设置 · \(browser.scope.storage.site.rawValue.uppercased())")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            closing = true
                            Task {
                                if browser.loadedSettings {
                                    let selectedID = await browser.selectedID()
                                    onReturn(selectedID)
                                }
                                await browser.close()
                                dismiss()
                            }
                        } label: {
                            Text("完成").appAccentForeground()
                        }
                        .disabled(closing)
                    }
                }
        }
        .interactiveDismissDisabled()
        .task { await browser.run() }
        .onDisappear {
            browser.stop()
            Task { await browser.close() }
        }
    }
}

private struct SiteConfigurationWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView {
        webView.scrollView.topEdgeEffect.style = .soft
        return webView
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

@MainActor
private final class SiteConfigurationWebBrowser: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    let scope: SessionScope
    @Published private(set) var loading = true
    @Published private(set) var message: String?
    private(set) var loadedSettings = false
    private let manager: SessionManager
    private let url: URL
    private var registration: UUID?
    private var stopped = false

    init(manager: SessionManager, scope: SessionScope) {
        self.manager = manager
        self.scope = scope
        url = SiteConfigurationEndpoint.url(for: scope.storage.site)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.isInspectable = false
    }

    func run() async {
        defer {
            if Task.isCancelled { stop() }
        }
        do {
            let cookies = try await manager.siteConfigurationWebCookies(scope: scope)
            guard !stopped, !Task.isCancelled else { return }
            let configuration = webView.configuration
            registration = try WebSessionContexts.shared.register(store: configuration.websiteDataStore) { [weak self] in
                self?.stop()
            }
            guard let host = url.host?.replacingOccurrences(of: ".", with: "[.]") else { throw AppError.accessDenied }
            let rules = [
                ["trigger": ["url-filter": ".*"], "action": ["type": "block"]],
                ["trigger": ["url-filter": "^https://\(host)/"], "action": ["type": "ignore-previous-rules"]]
            ]
            let list = String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
            guard let ruleList = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "ErosSiteConfiguration-\(scope.storage.site.rawValue)", encodedContentRuleList: list)
            else { throw AppError.accessDenied }
            guard await authorized() else { return }
            configuration.userContentController.add(ruleList)
            for cookie in cookies {
                guard await authorized() else { return }
                await configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
            }
            guard await authorized() else { return }
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
            for await _ in await manager.changes() {
                if Task.isCancelled || stopped { return }
                guard await authorized() else {
                    loadedSettings = false
                    message = "当前账号或站点已变化。"
                    stop()
                    return
                }
            }
        } catch {
            guard !stopped, !Task.isCancelled else { return }
            fail("暂时无法打开当前站点的网页。")
        }
    }

    func selectedID() async -> String? {
        guard await authorized() else { return nil }
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        guard await authorized() else { return nil }
        let selections = cookies.filter {
            $0.name == "sp" && $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == url.host &&
                $0.path == "/" && SiteConfigurationEndpoint.isProfileID($0.value)
        }
        return selections.count == 1 ? selections.first?.value : nil
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        webView.stopLoading()
        webView.navigationDelegate = nil
    }

    func close() async {
        stop()
        guard let registration else { return }
        self.registration = nil
        let store = webView.configuration.websiteDataStore
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        WebSessionContexts.shared.unregister(registration)
    }

    private func authorized() async -> Bool {
        guard !stopped, !Task.isCancelled, let active = try? await manager.current() else { return false }
        return !stopped && !Task.isCancelled && active.scope == scope && active.permitsNetwork &&
            active.authentication == .authenticated
    }

    private func allowed(_ target: URL?) -> Bool {
        guard let target, var parts = URLComponents(url: target, resolvingAgainstBaseURL: false) else { return false }
        parts.fragment = nil
        return parts.url == url
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame == true, allowed(action.request.url),
              ["GET", "POST"].contains(action.request.httpMethod ?? "GET"), await authorized() else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.isForMainFrame, allowed(response.response.url), response.canShowMIMEType, await authorized(),
              let http = response.response as? HTTPURLResponse else { return .cancel }
        guard http.statusCode == 200, ["text/html", "application/xhtml+xml"].contains(http.mimeType ?? "") else {
            fail("网站未返回可显示的设置页面。")
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loading = true
        message = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadedSettings = allowed(webView.url)
        loading = false
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        guard (error as? URLError)?.code != .cancelled else { return }
        fail("网站页面暂时无法加载。")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        guard (error as? URLError)?.code != .cancelled else { return }
        fail("网站页面暂时无法加载。")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fail("网站页面已关闭。")
    }

    private func fail(_ message: String) {
        self.message = message
        loading = false
    }
}
