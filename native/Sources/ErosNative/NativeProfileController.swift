import SwiftUI
import ImageIO
import ErosCore
import ErosSession
import ErosNetworking
import ErosServices

@MainActor private final class NativeProfileEffects:ProfileSwitchEffects {
    private weak var online:OnlineLibraryModel?
    init(online:OnlineLibraryModel){self.online=online}
    func pauseNewRequests() async throws {guard let online else{throw AppError.staleSession};await online.suspendForProfileSwitch()}
    func clearWebContexts() async throws {try await WebSessionContexts.shared.clearAll()}
    func resume(snapshot:SessionSnapshot) async {await online?.finishProfileSwitch(snapshot)}
}
@MainActor final class NativeProfileController: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var snapshot: SessionSnapshot?
    @Published private var forumLookup: ForumLookup?
    private struct ForumLookup {
        let scope: SessionScope
        let id = UUID()
        var loading = true
        var error: String?
    }

    var forumProfileScope: SessionScope? {
        guard let snapshot, snapshot.ehAuthenticated, snapshot.state.permitsNetwork,
              snapshot.activeProfile != nil else { return nil }
        return snapshot.state.scope
    }

    var profileLoading: Bool {
        forumLookup?.scope == forumProfileScope && forumLookup?.loading == true
    }

    var profileReadError: String? {
        forumLookup?.scope == forumProfileScope ? forumLookup?.error : nil
    }

    let overview: AccountOverviewService
    let siteConfigurations: SiteConfigurationService
    private let manager: SessionManager
    private let switcher: ProfileSwitchCoordinator
    private weak var online: OnlineLibraryModel?
    private var listener: Task<Void, Never>?

    init(manager: SessionManager, online: OnlineLibraryModel) {
        self.manager = manager
        siteConfigurations = SiteConfigurationService(manager: manager)
        let eh = AccountDownloadSession(manager: manager, site: .eh)
        let transport = URLSessionTransport(policy: NetworkPolicy(allowImageQuotaReset: true), credentials: eh)
        overview = AccountOverviewService(sessions: eh, transport: transport,
            journalRoot: StorageLayout.production.library.appendingPathComponent("QuotaReset-v1"))
        self.online = online
        switcher = ProfileSwitchCoordinator(manager: manager, effects: NativeProfileEffects(online: online))
    }

    func start() {
        guard listener == nil else { return }
        listener = Task { [weak self, manager] in
            for await _ in await manager.changes() {
                let snapshot = try? await manager.snapshot()
                guard !Task.isCancelled, let self else { return }
                self.snapshot = snapshot
            }
        }
    }

    private var automaticRead: Task<Void, Never>?
    private var failedAvatar: (SessionScope, URL)?
    private var avatarFlight: (id: UUID, scope: SessionScope, url: URL, task: Task<HTTPResponse?, Never>)?

    func loadForumProfileIfNeeded() async {
        guard !profileLoading, let scope = forumProfileScope, let profile = snapshot?.activeProfile else { return }
        guard forumLookup?.scope != scope else { return }
        let lookup = ForumLookup(scope: scope)
        forumLookup = lookup
        defer {
            if forumLookup?.id == lookup.id { forumLookup?.loading = false }
        }
        do {
            try await manager.refreshForumProfile(profileID: profile.id) { request in
                try await ForumProfileBrowser(request: request).read()
            }
            guard forumLookup?.id == lookup.id, forumProfileScope == scope, !Task.isCancelled,
                  let updated = try await manager.snapshot().activeProfile, updated.id == profile.id else { return }
            _ = await cachedAvatar(for: updated, scope: scope)
        } catch is CancellationError {
        } catch AppError.staleSession {
        } catch is ForumChallenge {
            // Keep cached details. Only the user-initiated forum sheet handles a challenge.
        } catch {
            guard forumLookup?.id == lookup.id, forumProfileScope == scope, !Task.isCancelled else { return }
            forumLookup?.error = switch error as? AppError {
            case .httpStatus(let status): "论坛暂时无法读取用户资料（HTTP \(status)）。"
            case .parseMismatch: "论坛返回的资料暂时无法识别。"
            default: "暂时无法读取论坛资料，请检查网络后重试。"
            }
        }
    }

    func cachedAvatar(for profile: ProfileRecord, scope: SessionScope) async -> UIImage? {
        if let cached = ForumAvatarThumbnail.image(for: profile) { return cached }
        guard let url = profile.avatarURL, forumProfileScope == scope, profile.id == snapshot?.activeProfile?.id,
              !Task.isCancelled, !(failedAvatar?.0 == scope && failedAvatar?.1 == url) else { return nil }
        if avatarFlight?.scope != scope || avatarFlight?.url != url {
            avatarFlight?.task.cancel()
            let id = UUID()
            let task = Task<HTTPResponse?, Never> {
                let request = HTTPRequest(id: id, scope: scope, url: url, method: .get,
                    headers: ["Accept": "image/*", "Referer": "https://forums.e-hentai.org/"])
                let transport = BoundedImageTransport(policy: NetworkPolicy(allowForumAvatarRead: true), maximumBytes: 2_000_000)
                return try? await transport.send(request: request)
            }
            avatarFlight = (id, scope, url, task)
        }
        guard let flight = avatarFlight else { return nil }
        let response = await flight.task.value
        guard !Task.isCancelled, let response, response.finalURL == url, response.scope == scope,
              let live = try? await manager.snapshot(), live.state.scope == scope, live.activeProfile == profile,
              forumProfileScope == scope, !Task.isCancelled else {
            if avatarFlight?.id == flight.id { avatarFlight = nil }
            return nil
        }
        if avatarFlight?.id == flight.id { avatarFlight = nil }
        if response.status == 404 {
            guard failedAvatar?.0 != scope else { return nil }
            failedAvatar = (scope, url)
            do {
                try await manager.refreshForumProfile(profileID: profile.id)
                let current = try await manager.snapshot()
                guard current.state.scope == scope, let fresh = current.activeProfile, fresh.id == profile.id,
                      fresh.avatarURL != url, !Task.isCancelled else { return nil }
                return await cachedAvatar(for: fresh, scope: scope)
            } catch { return nil }
        }
        guard response.status == 200,
              ResponseClassifier.header("content-type", in: response)?.lowercased().hasPrefix("image/") == true,
              let source = CGImageSourceCreateWithData(response.body as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 112,
                kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
        let image = UIImage(cgImage: cg)
        if let png = image.pngData() { ForumAvatarThumbnail.save(png, profile: profile) }
        return image
    }

    func clearForumProfileError(for scope: SessionScope) {
        if forumLookup?.scope == scope { forumLookup?.error = nil }
    }

    func retryStartup() async { await online?.start() }

    func selectBrowsingSite(_ site: Site) async throws {
        guard let online else { throw AppError.staleSession }
        try await online.selectBrowsingSite(site)
        snapshot = try await manager.snapshot()
    }

    func setPrefersEHDetails(_ enabled: Bool, scope: SessionScope) async throws {
        try await manager.setPrefersEHDetails(enabled, scope: scope)
        snapshot = try await manager.snapshot()
    }

    func signIn(_ candidate: VerifiedProfileCandidate, preview: () -> LoginForumPreview? = { nil }) async throws {
        try await activate(.candidate(candidate))
        guard let scope = forumProfileScope, scope.storage.accountID == candidate.accountID else { return }
        let staged = preview()
        automaticRead?.cancel()
        automaticRead = Task { [weak self] in
            guard let self, self.forumProfileScope == scope else { return }
            if let staged, (try? await self.manager.acceptLoginForumProfile(staged, scope: scope)) != nil {
                guard let current = try? await self.manager.snapshot(), current.state.scope == scope,
                      let profile = current.activeProfile else { return }
                self.forumLookup = ForumLookup(scope: scope, loading: false)
                _ = await self.cachedAvatar(for: profile, scope: scope)
            } else if self.forumProfileScope == scope, !Task.isCancelled {
                await self.loadForumProfileIfNeeded()
            }
        }
    }

    func signOut() async {
        try? await activate(.guest(clearCurrentCredentials: true))
    }

    private func activate(_ target: ProfileSwitchTarget) async throws {
        guard !busy, online?.preparing != true else { throw ProfileError.busy }
        automaticRead?.cancel()
        avatarFlight?.task.cancel()
        avatarFlight = nil
        busy = true
        message = nil
        online?.profileSwitching = true
        PrivacyController.shared.setProfileTransitioning(true)
        defer {
            busy = false
            PrivacyController.shared.setProfileTransitioning(false)
        }
        // The app owns the transaction once the login sheet has produced a verified candidate.
        let task = Task { try await switcher.activate(target) }
        do {
            snapshot = try await task.value.snapshot
        } catch {
            snapshot = try? await manager.snapshot()
            if online?.profileSwitching == true, let snapshot { await online?.finishProfileSwitch(snapshot) }
            if online?.profileSwitching == true { online?.failProfileSwitchStorage() }
            message = "账号操作未完成。请确认设备已解锁后重试。"
            throw error
        }
    }
}

struct ProfileLoginRequest: Identifiable {
    let id = UUID()
    let method: LoginMethod
    let site: Site
}
