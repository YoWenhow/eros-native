import SwiftUI
import UIKit
import ErosCore
import ErosNetworking
import ErosSession

struct CurrentAccountView: View {
    let manager: SessionManager
    @ObservedObject var account: NativeProfileController
    @State private var siteConfigurations: SiteConfigurationViewModel
    @State private var loginRequest: ProfileLoginRequest?
    @State private var confirmSignOut = false
    @State private var verifying = false
    @State private var intervalEditor: VerificationIntervalRequest?
    @State private var savingInterval = false
    @State private var intervalFeedback: String?
    @State private var selectingSite = false
    @State private var savingRedirectPreference = false
    @State private var verificationMessage: String?
    @State private var forumVerification: ForumVerificationRequest?
    @State private var avatarRevision = UUID()

    init(manager: SessionManager, account: NativeProfileController) {
        self.manager = manager
        self.account = account
        _siteConfigurations = State(initialValue: SiteConfigurationViewModel(service: account.siteConfigurations))
    }

    private var settingsScope: SessionScope? {
        guard let snapshot = account.snapshot, snapshot.activeProfile != nil,
              snapshot.state.authentication == .authenticated, snapshot.state.permitsNetwork else { return nil }
        return snapshot.state.scope
    }

    var body: some View {
        Form {
            if let snapshot = account.snapshot {
                if let profile = snapshot.activeProfile {
                    Section {
                        HStack(alignment: .center, spacing: 10) {
                            AccountAvatar(profile: profile, scope: snapshot.state.scope, revision: avatarRevision)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: profile.profileName ?? (account.profileLoading ? "正在读取昵称…" : "昵称暂不可用"))
                                Text("EH \(accessLabel(snapshot, site: .eh)) · EX \(accessLabel(snapshot, site: .ex))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                                .appAccentTint()
                                .accessibilityLabel("已选中")
                        }
                        // Retain the previous 36-point row, gap and scaled caption height.
                        .frame(minHeight: 36 + 6 + UIFont.preferredFont(forTextStyle: .caption1).lineHeight)
                        .accessibilityElement(children: .combine)
                        .background(NativeMainScrollAnchor())

                        if snapshot.ehAuthenticated, let profileReadError = account.profileReadError {
                            Text(profileReadError).font(.footnote).foregroundStyle(.secondary)
                        }
                        if account.forumProfileScope != nil, profile.profileName == nil, !account.profileLoading {
                            Button {
                                Task { await account.loadForumProfile() }
                            } label: {
                                Text("重新读取用户资料").appAccentForeground()
                            }
                        }
                        if snapshot.ehAuthenticated, snapshot.state.permitsNetwork {
                            Button {
                                forumVerification = ForumVerificationRequest(profileID: profile.id, scope: snapshot.state.scope)
                            } label: {
                                Text("论坛验证").appAccentForeground()
                            }
                            .disabled(account.busy || account.profileLoading || verifying)
                        }
                        if !snapshot.ehAuthenticated {
                            loginMenu("重新登录", preferredSite: snapshot.state.scope.storage.site)
                        }
                    }
                    verificationSection(snapshot)
                        .id(profile.id)
                        .disabled(account.busy || selectingSite || snapshot.profileSwitching)
                } else {
                    Section {
                        LabeledContent("当前账号", value: "未登录").background(NativeMainScrollAnchor())
                        loginMenu("登录", preferredSite: .eh)
                    }
                }
                Section {
                    let selected = snapshot.state.scope.storage.site
                    Picker("浏览站点", selection: Binding(
                        get: { account.snapshot?.state.scope.storage.site ?? selected },
                        set: { site in Task { await selectSite(site) } }
                    )) {
                        Label("EH", systemImage: "globe").tag(Site.eh)
                        Label("EX", systemImage: "globe").tag(Site.ex)
                    }
                    .disabled(account.busy || verifying || selectingSite)
                    if let profile = snapshot.activeProfile {
                        SiteConfigurationRows(model: siteConfigurations, manager: manager,
                            disabled: account.busy || verifying || selectingSite)
                        Toggle("优先重定向至表站", isOn: Binding(
                            get: { account.snapshot?.activeProfile?.prefersEHDetails ?? profile.prefersEHDetails },
                            set: { enabled in Task { await saveRedirectPreference(enabled, scope: snapshot.state.scope) } }
                        ))
                        .disabled(account.busy || savingRedirectPreference || selectingSite)
                    }
                }
                if snapshot.activeProfile != nil {
                    let overviewScope = snapshot.ehAuthenticated && snapshot.state.permitsNetwork ? snapshot.downloadScope : nil
                    Section {
                        AccountOverviewRows(service: account.overview, scope: overviewScope)
                            .id(overviewScope)
                    }
                    Section {
                        NavigationLink("查看 Cookie") { AccountCookieView(manager: manager, account: account) }
                            .disabled(snapshot.cookieCount == 0)
                    }
                    Section {
                        Button("退出登录", role: .destructive) { confirmSignOut = true }
                    }
                }
            } else {
                Button {
                    Task { await account.retryStartup() }
                } label: {
                    Text("重新读取账号").appAccentForeground()
                }
                    .background(NativeMainScrollAnchor())
            }
            if let message = verificationMessage ?? account.message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("当前账号")
        .navigationBarTitleDisplayMode(.inline)
        .nativeTabPage()
        .onAppear { siteConfigurations.observe(settingsScope) }
        .onChange(of: settingsScope) { _, next in siteConfigurations.observe(next) }
        .onDisappear { siteConfigurations.stop() }
        .sheet(item: $loginRequest) { LoginView(manager: manager, request: $0, profiles: account) }
        .sheet(item: $intervalEditor) { request in
            VerificationIntervalEditor(interval: request.interval) { interval in
                saveInterval(interval, scope: request.scope)
            }
        }
        .onChange(of: account.snapshot?.state.scope) { _, scope in
            if intervalEditor?.scope != scope { intervalEditor = nil }
        }
        .onChange(of: account.snapshot?.activeProfile?.id) { _, _ in intervalFeedback = nil }
        .sheet(item: $forumVerification) { request in
            ForumVerificationView(manager: manager, request: request) {
                account.clearForumProfileError(for: request.scope)
                avatarRevision = UUID()
            }
        }
        .alert("退出当前账号？", isPresented: $confirmSignOut) {
            Button("取消", role: .cancel) {}
            Button("退出登录", role: .destructive) { Task { await account.signOut() } }
        } message: {
            Text("再次登录同一账号可查看原有收藏、历史和下载。")
        }
    }

    private func selectSite(_ site: Site) async {
        guard !selectingSite, site != account.snapshot?.state.scope.storage.site else { return }
        selectingSite = true
        verificationMessage = nil
        defer { selectingSite = false }
        do { try await account.selectBrowsingSite(site) }
        catch AppError.authenticationRequired { verificationMessage = "EX 尚未验证，请查看当前账号的验证状态。" }
        catch { verificationMessage = "暂时无法切换浏览站点，请重试。" }
    }

    private func saveRedirectPreference(_ enabled: Bool, scope: SessionScope) async {
        guard !savingRedirectPreference else { return }
        savingRedirectPreference = true
        verificationMessage = nil
        defer { savingRedirectPreference = false }
        do { try await account.setPrefersEHDetails(enabled, scope: scope) }
        catch { verificationMessage = "暂时无法保存优先重定向设置，请重试。" }
    }

    private func loginMenu(_ title: String, preferredSite: Site) -> some View {
        Menu {
            Button("网页登录", systemImage: "globe") { loginRequest = ProfileLoginRequest(method: .web, site: preferredSite) }
            Button("本机 Cookie 导入", systemImage: "square.and.arrow.down") { loginRequest = ProfileLoginRequest(method: .localImport, site: preferredSite) }
        } label: {
            Text(title).appAccentForeground()
        }
        .disabled(account.busy || verifying)
    }

    private func accessLabel(_ snapshot: SessionSnapshot, site: Site) -> String {
        if !snapshot.ehAuthenticated {
            if site == .eh && snapshot.status == .expired { return "已过期" }
            if site == .eh && snapshot.status == .rejected { return "验证失败" }
            return "待验证"
        }
        switch site == .eh ? ProfileSiteAccess.verified : snapshot.siteAccess?.ex ?? .unknown {
        case .verified: return "已验证"
        case .denied: return "无访问权限"
        case .unknown: return "待验证"
        }
    }
}

private extension AccountVerificationInterval {
    static let presets: [Self] = [.everyLaunch, .daily] + [3, 7, 15, 30].compactMap { Self(rawValue: $0 * 1440) }

    var displayUnit: Int {
        if rawValue == Self.daily.rawValue { return 60 }
        if rawValue.isMultiple(of: 1440) { return 1440 }
        return rawValue.isMultiple(of: 60) ? 60 : 1
    }

    var title: String {
        if self == .everyLaunch { return "每次冷启动" }
        if self == .disabled { return "关闭" }
        let unit = displayUnit == 1440 ? "天" : displayUnit == 60 ? "小时" : "分钟"
        return "\(rawValue / displayUnit) \(unit)"
    }
}

private struct VerificationIntervalRequest: Identifiable {
    let scope: SessionScope
    let interval: AccountVerificationInterval
    var id: SessionScope { scope }
}

private extension CurrentAccountView {
    func verificationSection(_ snapshot: SessionSnapshot) -> some View {
        let selected = snapshot.verificationInterval
        let scope = snapshot.state.scope
        return Section {
            LabeledContent("账号复验周期") {
                HStack(spacing: 5) {
                    Text(selected.title)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            }
            .accessibilityHidden(true)
            .overlay {
                VerificationIntervalMenu(selected: selected) { option in
                    if let option {
                        saveInterval(option, scope: scope)
                    } else {
                        intervalEditor = VerificationIntervalRequest(scope: scope, interval: selected)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .disabled(verifying || savingInterval)
            LabeledContent("上次验证") {
                if let evidence = snapshot.siteAccess, evidence.eh == .verified {
                    Text(evidence.checkedAt, format: Date.FormatStyle(date: .numeric, time: .shortened))
                } else {
                    Text("暂无记录")
                }
            }
            Button { Task { await verify(snapshot) } } label: {
                Text(verifying ? "正在验证…" : "立即验证").appAccentForeground()
            }
            .disabled(verifying || savingInterval || snapshot.cookieCount == 0)
            if let intervalFeedback {
                Text(intervalFeedback).font(.footnote).foregroundStyle(.secondary)
            }
        } footer: {
            if selected == .disabled {
                Text("仅关闭定期复验。登录失效或权限变化时仍需验证。")
            }
        }
    }

    private func saveInterval(_ interval: AccountVerificationInterval, scope: SessionScope) {
        guard !savingInterval, !verifying else { return }
        savingInterval = true
        intervalFeedback = nil
        Task {
            defer { savingInterval = false }
            guard account.snapshot?.state.scope == scope else { return }
            do { try await manager.setVerificationInterval(interval, scope: scope) }
            catch AppError.staleSession { intervalFeedback = "账号状态已变化，请重新选择。" }
            catch { intervalFeedback = "暂时无法保存复验周期，请重试。" }
        }
    }

    private func verify(_ snapshot: SessionSnapshot) async {
        guard !verifying, !savingInterval else { return }
        verifying = true
        intervalFeedback = nil
        defer { verifying = false }
        do {
            let result = try await manager.verifyAccountNow(scope: snapshot.state.scope)
            guard account.snapshot?.activeProfile?.id == snapshot.activeProfile?.id else { return }
            if result.ehAuthenticated {
                switch result.siteAccess?.ex {
                case .verified: intervalFeedback = "账号验证成功。"
                case .denied: intervalFeedback = "EH 已验证，EX 无访问权限。"
                default: intervalFeedback = "EH 已验证，EX 暂时无法确认，请稍后重试。"
                }
            } else if result.status == .expired || result.status == .rejected {
                intervalFeedback = "登录已失效，请重新登录。"
            } else {
                intervalFeedback = "暂时无法确认登录状态，请稍后重试。"
            }
        } catch ProfileError.identityMismatch { intervalFeedback = "验证出的身份与当前账号不同，请重新登录原账号。" }
        catch ProfileError.busy { intervalFeedback = "账号正在验证，请稍后重试。" }
        catch AppError.staleSession { intervalFeedback = "账号状态已变化，请重试。" }
        catch { intervalFeedback = "暂时无法验证，请检查网络后重试。" }
    }
}

/// Keep the entire row tappable while anchoring the system menu at the value.
/// Only the clear button participates in the transition, never the form text.
private struct VerificationIntervalMenu: UIViewRepresentable {
    let selected: AccountVerificationInterval
    let choose: (AccountVerificationInterval?) -> Void

    final class RowButton: UIButton {
        override func menuAttachmentPoint(for configuration: UIContextMenuConfiguration) -> CGPoint {
            let trailing = effectiveUserInterfaceLayoutDirection == .rightToLeft ? bounds.minX : bounds.maxX
            return CGPoint(x: trailing, y: bounds.maxY)
        }
    }

    func makeUIView(context: Context) -> RowButton {
        let button = RowButton(type: .custom)
        button.showsMenuAsPrimaryAction = true
        button.accessibilityLabel = "账号复验周期"
        return button
    }

    func updateUIView(_ button: RowButton, context: Context) {
        button.isEnabled = context.environment.isEnabled
        button.accessibilityValue = selected.title
        let presets = AccountVerificationInterval.presets
        func item(_ title: String, _ value: AccountVerificationInterval?) -> UIAction {
            let checked = value.map { $0 == selected } ?? (selected != .disabled && !presets.contains(selected))
            return UIAction(title: title, state: checked ? .on : .off) { _ in choose(value) }
        }
        var actions = presets.map { item($0 == .daily ? "24 小时（默认）" : $0.title, $0) }
        actions.append(item("自定义时间…", nil))
        actions.append(item("关闭", .disabled))
        button.menu = UIMenu(children: actions)
    }
}

private struct VerificationIntervalEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var amount: String
    @State private var unit: Int
    let save: (AccountVerificationInterval) -> Void

    init(interval: AccountVerificationInterval, save: @escaping (AccountVerificationInterval) -> Void) {
        let initial = interval.rawValue > 0 ? interval : .daily
        _amount = State(initialValue: String(initial.rawValue / initial.displayUnit))
        _unit = State(initialValue: initial.displayUnit)
        self.save = save
    }

    private var maximum: Int { AccountVerificationInterval.allowedMinutes.upperBound / unit }
    private var interval: AccountVerificationInterval? {
        guard let number = Int(amount), (1...maximum).contains(number) else { return nil }
        return AccountVerificationInterval(rawValue: number * unit)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("时间", text: $amount).keyboardType(.numberPad)
                    Picker("单位", selection: $unit) {
                        Text("分钟").tag(1)
                        Text("小时").tag(60)
                        Text("天").tag(1440)
                    }
                } footer: {
                    Text("请输入 1 至 \(maximum) 的整数。周期从上次成功验证时开始计算。")
                }
            }
            .navigationTitle("自定义复验周期")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard let interval else { return }
                        save(interval)
                        dismiss()
                    }
                    .disabled(interval == nil)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct AccountAvatar: View {
    private struct Lookup: Hashable {
        let profile: ProfileID
        let url: URL?
        let revision: UUID
    }
    let profile: ProfileRecord
    let scope: SessionScope
    let revision: UUID
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "person.crop.circle").resizable().scaledToFit().foregroundStyle(.secondary)
            }
        }
        .frame(width: 52, height: 52)
        .clipShape(Circle())
        .accessibilityHidden(true)
        .task(id: Lookup(profile: profile.id, url: profile.avatarURL, revision: revision)) {
            image = ForumAvatarThumbnail.image(for: profile)
            guard image == nil, let url = profile.avatarURL else { return }
            let request = HTTPRequest(id: UUID(), scope: scope, url: url, method: .get,
                headers: ["Accept": "image/*", "Referer": "https://forums.e-hentai.org/"])
            let transport = BoundedImageTransport(policy: NetworkPolicy(allowForumAvatarRead: true), maximumBytes: 2_000_000)
            if let response = try? await transport.send(request: request), !Task.isCancelled,
               response.status == 200, response.finalURL == url,
               ResponseClassifier.header("content-type", in: response)?.lowercased().hasPrefix("image/") == true {
                image = UIImage(data: response.body)
            }
        }
    }
}

private struct AccountCookieView: View {
    let manager: SessionManager
    @ObservedObject var account: NativeProfileController
    @Environment(\.scenePhase) private var scenePhase
    @State private var cookies: [AccountCookie] = []
    @State private var refreshRequest: UUID?
    @State private var message: String?

    var body: some View {
        List {
            Section {
                ForEach(cookies.filter { $0.name != "igneous" }) { cookie in
                    cookieRow(name: cookie.name, cookie: cookie)
                }
                cookieRow(name: "igneous", cookie: cookies.first { $0.name == "igneous" })
                    .background(NativeMainScrollAnchor())
                Button {
                    refreshRequest = UUID()
                } label: {
                    Text(refreshRequest == nil ? "刷新 Igneous" : "正在刷新 Igneous…")
                        .appAccentForeground()
                }
                .disabled(refreshRequest != nil || account.snapshot?.ehAuthenticated != true)
            }
            Section {
                Button {
                    copy(cookies.map(\.headerField).joined(separator: "; "))
                } label: {
                    Text("复制 Cookie").appAccentForeground()
                }
                    .disabled(cookies.isEmpty)
                if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Cookie")
        .navigationBarTitleDisplayMode(.inline)
        .nativeTabPage(returnsToParent: true)
        .privacySensitive()
        .overlay {
            if scenePhase != .active { Color(uiColor: .systemGroupedBackground).ignoresSafeArea() }
        }
        .accessibilityHidden(scenePhase != .active)
        .task(id: scenePhase == .active ? account.snapshot?.revision : nil) {
            if scenePhase == .active, let scope = account.snapshot?.state.scope { await load(scope) }
        }
        .task(id: refreshRequest) {
            guard let request = refreshRequest, scenePhase == .active,
                  let scope = account.snapshot?.state.scope else { return }
            await refresh(scope, request: request)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { cookies = []; refreshRequest = nil }
        }
        .onDisappear { cookies = []; refreshRequest = nil }
    }

    private func cookieRow(name: String, cookie: AccountCookie?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: name)
                Text(verbatim: cookie?.value ?? "暂无")
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let cookie {
                Button { copy(cookie.headerField) } label: { Image(systemName: "doc.on.doc") }
                    .accessibilityLabel("复制 \(name)")
                    .buttonStyle(.borderless)
            }
        }
    }

    private func load(_ scope: SessionScope) async {
        do {
            let current = try await manager.accountCookies(scope: scope)
            guard !Task.isCancelled, account.snapshot?.state.scope == scope, scenePhase == .active else { return }
            cookies = current
        } catch {
            guard !Task.isCancelled, account.snapshot?.state.scope == scope else { return }
            cookies = []
            message = "暂时无法读取 Cookie。"
        }
    }

    private func refresh(_ scope: SessionScope, request: UUID) async {
        message = nil
        defer { if refreshRequest == request { refreshRequest = nil } }
        do {
            try await manager.refreshIgneous(scope: scope)
            await load(scope)
            if !Task.isCancelled, refreshRequest == request { message = "Igneous 已刷新。" }
        } catch {
            if !Task.isCancelled, refreshRequest == request { message = "未取得有效的 Igneous，请稍后重试。" }
        }
    }

    private func copy(_ value: String) {
        UIPasteboard.general.setItems([["public.utf8-plain-text": value]], options: [.localOnly: true])
        message = "已复制到剪贴板。"
    }
}
