import Foundation
import Testing
import ErosCore
import ErosNetworking
@testable import ErosSession

@Suite struct SiteConfigurationTests {
    @Test(arguments: [Site.eh, .ex])
    func builtInDefaultCanBeIdentifiedWithoutSelectingIt(site: Site) throws {
        let page = try readProfileOptions(site, """
        <option value="1">Default Profile</option>
        <option value="3" selected="selected">Work</option>
        <option value="2">Personal</option>
        """)
        #expect(page.scope.storage.site == site)
        #expect(page.profiles.map(\.id) == ["1", "3", "2"])
        #expect(page.profiles.first?.name == "Default Profile")
        #expect(page.defaultID == "1")
        #expect(page.selected.id == "3")
    }

    @Test func anExplicitDefaultOverridesTheBuiltInProfileLabel() throws {
        let page = try readProfileOptions(.ex, """
        <option value="1" selected>Default Profile</option>
        <option value="3">Work (Default)</option>
        <option value="2">Personal</option>
        """)
        #expect(page.defaultID == "3")
        #expect(page.selected.id == "1")
        #expect(page.profiles.first { $0.id == "3" }?.name == "Work")
    }

    @Test(arguments: [
        "<option value='1' selected>Work</option><option value='3'>Default Profile</option>",
        "<option value='1' selected>Default Profile</option><option value='3'>Work (Default)</option><option value='2'>Personal (Default)</option>"
    ])
    func anUnrecognizedOrAmbiguousDefaultRemainsAnUnknownForm(options: String) throws {
        #expect(throws: SiteConfigurationFailure.unknownForm) { try readProfileOptions(.eh, options) }
    }

    private func readProfileOptions(_ site: Site, _ options: String) throws -> SiteConfigurationPage {
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: site), generation: 1)
        let html = """
        <form id="profile_form" action="" method="post">
            <input type="hidden" name="profile_action" value="">
            <input type="hidden" name="profile_name" value="">
            <select name="profile_set">\(options)</select>
        </form>
        <form action="" method="post">
            <input type="radio" name="uh" value="0" checked>
            <input type="radio" name="xr" value="0" checked>
            <input type="radio" name="tl" value="1" checked>
            <input type="text" name="favorite_0" value="Favorites A">
            <input type="text" name="favorite_9" value="Favorites J">
            <input type="submit" name="apply" value="Apply">
        </form>
        """
        let response = try HTTPResponse(requestID: UUID(), scope: scope, status: 200,
            headers: ["Content-Type": "text/html"], body: Data(html.utf8),
            finalURL: SiteConfigurationEndpoint.url(for: site))
        return try SiteConfigurationParser.parse(response, scope: scope).page
    }

    @Test func websiteSelectionsSurviveSiteChangesRestartAndAccountSwitch() async throws {
        let store = ProfileCredentialStore(legacy: MemoryStore(), first: MemoryStore(),
                                           second: MemoryStore(), pointer: MemoryStore())
        let manager = SessionManager(store: store)
        let signIn = try await authenticate(manager, subject: "synthetic-configuration-owner")
        let website = SettingsWebsite()
        let service = service(manager, website)
        let eh = try await service.load(scope: signIn)
        #expect(eh.selected.name == "EH Default")
        #expect(eh.defaultID == "0")
        let download = try await manager.snapshot().downloadScope
        let alternate = try await service.change(.select("1"), page: eh)
        #expect(alternate.selected.name == "EH Work")
        #expect(alternate.scope.generation == eh.scope.generation + 1)
        #expect(try await manager.snapshot().downloadScope == download)
        await #expect(throws: AppError.staleSession) {
            try await manager.cookieHeader(url: URL(string: "https://e-hentai.org/")!, scope: eh.scope)
        }
        #expect(try await selectionCookie(manager, alternate.scope) == "1")
        #expect(try await manager.cookieHeader(url: URL(string: "https://exhentai.org/")!, scope: alternate.scope) == nil)
        let ehSaved = try await service.change(.save(["fs": ["1"]]), page: alternate)

        try await manager.selectBrowsingSite(.ex)
        let exScope = try await manager.current().scope
        let ex = try await service.load(scope: exScope)
        #expect(ex.selected.name == "EX Default")
        #expect(ex.fields.first { $0.id == "fs" }?.values == ["2"])
        let exSaved = try await service.change(.save(["fs": ["0"]]), page: ex)
        #expect(try await selectionCookie(manager, exSaved.scope) == "0")

        let reopened = SessionManager(store: store)
        try await reopened.restore()
        try await reopened.verify(using: Verifier(result: .verifiedAccount(subject: "synthetic-configuration-owner", ex: .verified)))
        let newService = self.service(reopened, website)
        let afterRestart = try await newService.load(scope: reopened.current().scope)
        #expect(afterRestart.selected.id == "0")
        #expect(afterRestart.fields.first { $0.id == "fs" }?.values == ["0"])
        try await reopened.selectBrowsingSite(.eh)
        let restoredEH = try await newService.load(scope: reopened.current().scope)
        #expect(restoredEH.selected.id == ehSaved.selected.id)
        #expect(restoredEH.fields.first { $0.id == "fs" }?.values == ["1"])
        #expect(await website.calls.allSatisfy { $0.url == SiteConfigurationEndpoint.url(for: $0.scope.storage.site) })

        try await reopened.logout()
        let second = try await authenticate(reopened, subject: "synthetic-second-owner")
        #expect(second.storage.accountID != signIn.storage.accountID)
        #expect(try await selectionCookie(reopened, second) == nil)
        let secondPage = try await newService.load(scope: second)
        #expect(secondPage.selected.id == "0")
        #expect(secondPage.fields.first { $0.id == "fs" }?.values == ["0"])
    }

    @Test func configurationManagementVerifiesStableIdentityAndProtectsDefault() async throws {
        let manager = SessionManager(store: MemoryStore())
        let scope = try await authenticate(manager)
        let website = SettingsWebsite()
        let service = service(manager, website)
        let start = try await service.load(scope: scope)

        let new = try await service.change(.create("实验 + 测试"), page: start)
        #expect(new.selected.name == "实验 + 测试")
        #expect(new.selected.id != start.selected.id)
        let renamed = try await service.change(.rename("已更名"), page: new)
        #expect(renamed.selected.id == new.selected.id)
        #expect(renamed.selected.name == "已更名")
        let madeDefault = try await service.change(.makeDefault, page: renamed)
        #expect(madeDefault.defaultID == renamed.selected.id)
        await #expect(throws: AppError.accessDenied) { try await service.change(.delete, page: madeDefault) }
        #expect(await website.posts.count == 3)

        await website.setDefault("0", storage: scope.storage)
        let deleted = try await service.change(.delete, page: madeDefault)
        #expect(deleted.selected.id == "0")
        #expect(deleted.defaultID == "0")
        #expect(!deleted.profiles.contains { $0.id == new.selected.id })
        let posts = await website.posts
        #expect(posts.compactMap { $0.field("profile_action") } == ["create", "rename", "default", "delete"])
        #expect(posts.map { $0.field("profile_token") } == ["synthetic+profile&token", "synthetic+profile&token",
                                                         "synthetic+profile&token", "synthetic+profile&token"])
    }

    @Test func disappearingConfigurationFallsBackToWebsiteDefault() async throws {
        let manager = SessionManager(store: MemoryStore())
        let scope = try await authenticate(manager)
        let website = SettingsWebsite()
        let service = service(manager, website)
        let initial = try await service.load(scope: scope)
        let active = try await service.change(.select("1"), page: initial)
        await website.remove("1", storage: scope.storage)
        let reloaded = try await service.load(scope: active.scope)
        #expect(reloaded.selected.id == "0")
        #expect(try await selectionCookie(manager, reloaded.scope) == "0")
        #expect(await website.posts.count == 1)
    }

    @Test func nativeSaveUsesLatestBrowserControlsWithIndependentSortAndCategories() async throws {
        let manager = SessionManager(store: MemoryStore())
        let scope = try await authenticate(manager)
        let website = SettingsWebsite()
        let service = service(manager, website)
        let initial = try await service.load(scope: scope)
        await website.setValue("2", for: "dm", storage: scope.storage, id: "0")
        let saved = try await service.change(.save(["fs": ["1"], "xl_2": [], "rc": ["50", "100"]]), page: initial)

        let calls = await website.posts
        let post = try #require(calls.first)
        #expect(calls.count == 1)
        #expect(post.fields.filter { $0.name == "rc" }.map(\.value) == ["50", "100"])
        #expect(post.fields.filter { $0.name == "opaque[]" }.map(\.value) == ["a&b+c", "汉字"])
        #expect(post.field("fs") == "1")
        #expect(post.field("dm") == "2")
        #expect(post.field("ct_cosplay") == "1")
        #expect(post.field("ct_doujinshi") == "0")
        #expect(post.field("xl_2") == nil)
        #expect(post.field("xn_3") == "on")
        #expect(post.field("favorite_0") == "Keep & +")
        #expect(post.field("favorite_9") == "Keep nine")
        #expect(post.field("external_pref") == "keep")
        #expect(post.field("disabled_value") == nil)
        #expect(post.field("locked") == nil)
        #expect(post.field("legend_value") == "included")
        #expect(post.field("apply") == "Apply Settings")
        #expect(saved.selected.id == initial.selected.id)
        #expect(saved.fields.first { $0.id == "fs" }?.values == ["1"])
        #expect(saved.fields.first { $0.id == "dm" }?.values == ["2"])
        #expect(saved.fields.first { $0.id == "xl_2" }?.values == [])
        #expect(saved.fields.first { $0.id == "rc" }?.values == ["50", "100"])
    }

    @Test func siteHomeDisplayPreferenceStillUsesTheNativeCompactListContract() async throws {
        let manager = SessionManager(store: MemoryStore())
        let scope = try await authenticate(manager)
        let website = SettingsWebsite()
        let service = service(manager, website)
        let initial = try await service.load(scope: scope)
        #expect(initial.fields.first { $0.id == "dm" }?.values == ["0"])
        let page = try await service.change(.save(["dm": ["2"]]), page: initial)
        let context = RequestContext(scope: page.scope, queryID: UUID())
        let list = try EndpointBuilder().list(GalleryListRequest(query: GalleryQuery(), context: context))
        let query = URLComponents(url: list.url, resolvingAgainstBaseURL: false)?.queryItems
        #expect(query?.contains(URLQueryItem(name: "inline_set", value: "dm_l")) == true)
        #expect(query?.contains(where: { $0.name == "f_cats" }) == false)
        #expect(try await selectionCookie(manager, page.scope) == page.selected.id)
        let html = """
        <html><body><table class=itg><tbody><tr>
          <td class="gl1c glcat"><div>Manga</div></td>
          <td class="gl3c glname"><a href="/g/123/abcdef0123/"><div class=glink>Compact test row</div></a></td>
        </tr></tbody></table></body></html>
        """
        let response = try HTTPResponse(requestID: list.id, scope: page.scope, status: 200,
            headers: ["Content-Type": "text/html"], body: Data(html.utf8), finalURL: list.url)
        let result = try GalleryListParser().parse(response, context: context)
        #expect(result.items.first?.title == "Compact test row")
        #expect(page.fields.first { $0.id == "dm" }?.values == ["2"])
        let posts = await website.posts
        #expect(posts.count == 1)
        #expect(posts.first?.field("dm") == "2")
    }

    @Test func categoryChangesStayWithTheCurrentSiteAndRejectConcurrentEdits() async throws {
        let manager = SessionManager(store: MemoryStore())
        let ehScope = try await authenticate(manager)
        let website = SettingsWebsite()
        let service = service(manager, website)
        let eh = try await service.load(scope: ehScope)
        #expect(eh.fields.first { $0.id == "ct_doujinshi" }?.values == ["0"])
        #expect(eh.fields.first { $0.id == "ct_cosplay" }?.values == ["1"])

        let saved = try await service.change(.save(["ct_doujinshi": ["1"], "ct_cosplay": ["0"]]), page: eh)
        #expect(saved.fields.first { $0.id == "ct_doujinshi" }?.values == ["1"])
        #expect(saved.fields.first { $0.id == "ct_cosplay" }?.values == ["0"])

        try await manager.selectBrowsingSite(.ex)
        let exScope = try await manager.current().scope
        let ex = try await service.load(scope: exScope)
        #expect(ex.fields.first { $0.id == "ct_doujinshi" }?.values == ["0"])
        #expect(ex.fields.first { $0.id == "ct_cosplay" }?.values == ["0"])

        await website.setValue("1", for: "ct_doujinshi", storage: ex.scope.storage, id: ex.selected.id)
        await #expect(throws: SiteConfigurationFailure.staleForm) {
            try await service.change(.save(["ct_doujinshi": ["1"]]), page: ex)
        }

        try await manager.selectBrowsingSite(.eh)
        let restoredScope = try await manager.current().scope
        let restored = try await service.load(scope: restoredScope)
        #expect(restored.fields.first { $0.id == "ct_doujinshi" }?.values == ["1"])
        let posts = await website.posts
        #expect(posts.count == 1)
        #expect(posts.first?.scope.storage == ehScope.storage)
        #expect(posts.first?.field("ct_doujinshi") == "1")
        #expect(posts.first?.field("ct_cosplay") == "0")
    }

    @Test func disabledSelectedChoicesRemainVisibleAndAreExcludedFromSaveVerification() async throws {
        let manager = SessionManager(store: MemoryStore())
        let scope = try await authenticate(manager)
        let website = SettingsWebsite()
        let service = service(manager, website)
        _ = try await service.load(scope: scope)
        await website.showDisabledResultSize(storage: scope.storage)

        let page = try await service.load(scope: scope)
        let results = try #require(page.fields.first { $0.id == "rc" })
        #expect(results.values == ["25", "75"])
        guard case .choice(let options, multiple: true) = results.editor else {
            Issue.record("Expected a multiple select in the website form.")
            return
        }
        #expect(options.first { $0.id == "75" }?.enabled == false)

        let saved = try await service.change(.save(["rc": ["50"]]), page: page)
        #expect(saved.fields.first { $0.id == "rc" }?.values == ["50", "75"])
        let posts = await website.posts
        #expect(posts.count == 1)
        #expect(posts.first?.fields.filter { $0.name == "rc" }.compactMap(\.value) == ["50"])
    }

    @Test func changedOptionsAndConcurrentFieldUpdatesNeverPostAnOldForm() async throws {
        let manager = SessionManager(store: MemoryStore())
        let scope = try await authenticate(manager)
        let website = SettingsWebsite()
        let service = service(manager, website)
        let page = try await service.load(scope: scope)
        await website.setValue("1", for: "fs", storage: scope.storage, id: "0")
        await #expect(throws: SiteConfigurationFailure.staleForm) {
            try await service.change(.save(["fs": ["2"]]), page: page)
        }
        let fresh = try await service.load(scope: scope)
        await website.restrictSort(to: ["0", "1"], storage: scope.storage)
        await #expect(throws: SiteConfigurationFailure.staleForm) {
            try await service.change(.save(["fs": ["2"]]), page: fresh)
        }
        #expect(await website.posts.isEmpty)
    }

    @Test func uncertainPostOnlyAllowsAReadUntilStatusIsReconciled() async throws {
        let manager = SessionManager(store: MemoryStore())
        let scope = try await authenticate(manager)
        let website = SettingsWebsite()
        let service = service(manager, website)
        let page = try await service.load(scope: scope)
        await website.dropNextPost()
        await #expect(throws: SiteConfigurationFailure.unconfirmed) {
            try await service.change(.save(["fs": ["1"]]), page: page)
        }
        let count = await website.calls.count
        await #expect(throws: SiteConfigurationFailure.unconfirmed) {
            try await service.change(.save(["fs": ["1"]]), page: page)
        }
        #expect(await website.calls.count == count)
        let actual = try await service.load(scope: page.scope)
        #expect(actual.fields.first { $0.id == "fs" }?.values == ["0"])
        #expect(await website.posts.count == 1)
        let after = try await service.change(.save(["fs": ["1"]]), page: actual)
        #expect(after.fields.first { $0.id == "fs" }?.values == ["1"])
        #expect(await website.posts.count == 2)
    }

    @Test func aLateResponseFromAnOldSiteCannotPublishItsProposedSelection() async throws {
        let manager = SessionManager(store: MemoryStore())
        let scope = try await authenticate(manager)
        let website = SettingsWebsite()
        let service = service(manager, website)
        let before = try await service.load(scope: scope)
        let gate = PostGate()
        await website.holdNextPost(at: gate)
        let switching = Task { try await service.change(.select("1"), page: before) }
        for await _ in gate.arrived { break }
        await #expect(throws: SiteConfigurationFailure.busy) { try await service.load(scope: scope) }
        try await manager.selectBrowsingSite(.ex)
        let ex = try await service.load(scope: manager.current().scope)
        await gate.release()
        await #expect(throws: AppError.staleSession) { try await switching.value }
        #expect(ex.selected.name == "EX Default")
        try await manager.selectBrowsingSite(.eh)
        let after = try await service.load(scope: manager.current().scope)
        #expect(after.selected.id == "0")
        #expect(await website.posts.count == 1)
    }

    @Test func cancellationAfterPostKeepsTheUnknownOutcomeUntilReadBack() async throws {
        let manager = SessionManager(store: MemoryStore())
        let scope = try await authenticate(manager)
        let website = SettingsWebsite()
        let service = service(manager, website)
        let before = try await service.load(scope: scope)
        let gate = PostGate()
        await website.holdNextPost(at: gate)
        let pending = Task { try await service.change(.save(["fs": ["1"]]), page: before) }
        for await _ in gate.arrived { break }
        pending.cancel()
        await gate.release()
        await #expect(throws: CancellationError.self) { try await pending.value }
        await #expect(throws: SiteConfigurationFailure.unconfirmed) {
            try await service.change(.save(["fs": ["1"]]), page: before)
        }
        let checked = try await service.load(scope: scope)
        #expect(checked.scope.generation == scope.generation + 1)
        #expect(checked.fields.first { $0.id == "fs" }?.values == ["1"])
        #expect(await website.posts.count == 1)
    }

    @Test func websiteActionRefreshCanAdoptAChoiceAndRestoreDefaultAfterCookieRemoval() async throws {
        let manager = SessionManager(store: MemoryStore())
        let scope = try await authenticate(manager)
        let website = SettingsWebsite()
        let service = service(manager, website)
        _ = try await service.load(scope: scope)
        let web = try await service.refreshAfterWeb(scope: scope, selectedID: "1")
        #expect(web.selected.id == "1")
        #expect(try await selectionCookie(manager, web.scope) == "1")
        let cleared = try await service.refreshAfterWeb(scope: web.scope, selectedID: nil)
        #expect(cleared.selected.id == "0")
        #expect(await website.posts.isEmpty)
    }

    @Test func status200LoginDenialChallengeAndPartialFormsStayDistinct() async throws {
        let manager = SessionManager(store: MemoryStore())
        let scope = try await authenticate(manager)
        let website = SettingsWebsite()
        let service = service(manager, website)
        await website.overrideNextGET("<form><input type=password></form>")
        await #expect(throws: AppError.authenticationRequired) { try await service.load(scope: scope) }
        await website.overrideNextGET("<html><body>You do not have access to this area.</body></html>")
        await #expect(throws: AppError.accessDenied) { try await service.load(scope: scope) }
        await website.overrideNextGET("<html><title>Just a moment...</title></html>")
        await #expect(throws: SiteConfigurationFailure.challenge) { try await service.load(scope: scope) }
        await website.overrideNextGET("<form id=profile_form method=post><select name=profile_set><option value=0>Default</option></select></form>")
        await #expect(throws: SiteConfigurationFailure.unknownForm) { try await service.load(scope: scope) }
        #expect(try await selectionCookie(manager, scope) == nil)
        #expect(await website.posts.isEmpty)
    }

    @Test func unconfirmedOrCrossHostPreferenceCookiesCannotReplaceTheVerifiedChoice() async throws {
        let manager = SessionManager(store: MemoryStore())
        let scope = try await authenticate(manager)
        let website = SettingsWebsite()
        let service = service(manager, website)
        let before = try await service.load(scope: scope)
        let url = SiteConfigurationEndpoint.url(for: scope.storage.site)
        try await manager.receive(headers: ["Set-Cookie": "sp=99; Path=/; Secure"], url: url, scope: before.scope)
        #expect(try await selectionCookie(manager, before.scope) == "0")
        let written = try await service.change(.select("1"), page: before)
        #expect(try await selectionCookie(manager, written.scope) == "1")
        try await manager.selectBrowsingSite(.ex)
        let origin = try await manager.current().scope
        let read = try #require(try await manager.preferredEHDetailsSession(origin: origin))
        let readScope = try await read.current().scope
        let gallery = URL(string: "https://e-hentai.org/g/123/abcdef0123/")!
        #expect(try await read.cookieHeader(url: gallery, scope: readScope)?.contains("sp=1") == true)
        try await read.receive(headers: ["Set-Cookie": "sp=88; Path=/"], url: gallery, scope: readScope)
        #expect(try await read.cookieHeader(url: gallery, scope: readScope)?.contains("sp=1") == true)
    }

    private func service(_ manager: SessionManager, _ website: SettingsWebsite) -> SiteConfigurationService {
        SiteConfigurationService(manager: manager) { SettingsTransport(website: website, credentials: $0) }
    }

    private func authenticate(_ manager: SessionManager, subject: String = "synthetic-member") async throws -> SessionScope {
        try await manager.restore()
        let current = try await manager.current().scope
        let cookies = try ["e-hentai.org", "exhentai.org"].flatMap { host in
            try [
                SessionCookie(name: "ipb_member_id", value: "42", domain: host),
                SessionCookie(name: "ipb_pass_hash", value: "synthetic", domain: host)
            ]
        }
        try await manager.merge(cookies, scope: current)
        try await manager.verify(using: Verifier(result: .verifiedAccount(subject: subject, ex: .verified)))
        return try await manager.current().scope
    }

    private func selectionCookie(_ manager: SessionManager, _ scope: SessionScope) async throws -> String? {
        let host = ParsingPolicy().host(for: scope.storage.site)
        let list = URL(string: "https://\(host)/?inline_set=dm_l")!
        return selection(in: try await manager.cookieHeader(url: list, scope: scope))
    }
}

private func selection(in cookieHeader: String?) -> String? {
    cookieHeader?.components(separatedBy: "; ").first { $0.hasPrefix("sp=") }.map { String($0.dropFirst(3)) }
}

private struct SettingsTransport: HTTPTransport {
    let website: SettingsWebsite
    let credentials: any RequestCredentials

    func send(request: HTTPRequest) async throws -> HTTPResponse {
        try await credentials.authorize(request)
        let header = try await credentials.cookieHeader(url: request.url, scope: request.scope)
        return try await website.reply(to: request, selection: selection(in: header))
    }
}

private actor PostGate {
    nonisolated let arrived: AsyncStream<Void>
    private let arrival: AsyncStream<Void>.Continuation
    private var waiting: CheckedContinuation<Void, Never>?

    init() {
        (arrived, arrival) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func pause() async {
        await withCheckedContinuation { continuation in
            waiting = continuation
            arrival.yield(())
            arrival.finish()
        }
    }

    func release() {
        waiting?.resume()
        waiting = nil
    }
}

private actor SettingsWebsite {
    struct Call: Sendable {
        let scope: SessionScope
        let method: HTTPMethod
        let url: URL
        let fields: [URLQueryItem]

        func field(_ key: String) -> String? { fields.first { $0.name == key }?.value }
    }

    private struct Profile {
        var name: String
        var fields: [String: [String]]
    }

    private struct Partition {
        var profiles: [String: Profile]
        var defaultID = "0"
        var sort = ["0", "1", "2"]
        var hasDisabledResultSize = false
    }

    private(set) var calls: [Call] = []
    var posts: [Call] { calls.filter { $0.method == .post } }
    private var partitions: [StorageScope: Partition] = [:]
    private var failPost = false
    private var gate: PostGate?
    private var override: String?

    func dropNextPost() { failPost = true }
    func holdNextPost(at gate: PostGate) { self.gate = gate }
    func overrideNextGET(_ html: String) { override = html }

    func setDefault(_ id: String, storage: StorageScope) { partitions[storage]?.defaultID = id }
    func setValue(_ value: String, for name: String, storage: StorageScope, id: String) {
        partitions[storage]?.profiles[id]?.fields[name] = [value]
    }
    func remove(_ id: String, storage: StorageScope) { partitions[storage]?.profiles.removeValue(forKey: id) }
    func restrictSort(to options: [String], storage: StorageScope) { partitions[storage]?.sort = options }
    func showDisabledResultSize(storage: StorageScope) { partitions[storage]?.hasDisabledResultSize = true }

    func reply(to request: HTTPRequest, selection: String?) async throws -> HTTPResponse {
        let storage = request.scope.storage
        var partition = partitions[storage] ?? Self.initial(storage.site)
        let initialID = selection.flatMap { partition.profiles[$0] == nil ? nil : $0 } ?? partition.defaultID
        var selected = initialID
        var components = URLComponents()
        components.percentEncodedQuery = request.body.map { String(decoding: $0, as: UTF8.self) }
        let call = Call(scope: request.scope, method: request.method, url: request.url, fields: components.queryItems ?? [])
        calls.append(call)

        if request.method == .post {
            if failPost {
                failPost = false
                throw AppError.transport(code: -1001)
            }
            switch call.field("profile_action") {
            case "create":
                let nextID = String((partition.profiles.keys.compactMap(Int.init).max() ?? 0) + 1)
                let copied = try #require(partition.profiles[selected])
                partition.profiles[nextID] = Profile(name: call.field("profile_name") ?? "", fields: copied.fields)
                selected = nextID
            case "rename": partition.profiles[selected]?.name = call.field("profile_name") ?? ""
            case "default": partition.defaultID = selected
            case "delete":
                partition.profiles.removeValue(forKey: selected)
                selected = partition.defaultID
            case nil where call.field("apply") != nil:
                for name in ["dm", "fs", "rc", "xl_2", "ct_doujinshi", "ct_cosplay"] {
                    partition.profiles[selected]?.fields[name] = call.fields.filter { $0.name == name }.compactMap(\.value)
                }
            default: break
            }
        }
        partitions[storage] = partition
        if request.method == .post, let gate {
            self.gate = nil
            await gate.pause()
        }
        let html: String
        if request.method == .get, let override {
            html = override
            self.override = nil
        } else {
            html = try Self.html(partition: partition, selected: selected)
        }
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: 200,
            headers: ["Content-Type": "text/html"], body: Data(html.utf8), finalURL: request.url)
    }

    private static func initial(_ site: Site) -> Partition {
        let prefix = site.rawValue.uppercased()
        let fields = [
            "dm": ["0"], "fs": [site == .eh ? "0" : "2"], "rc": ["25"], "xl_2": ["on"],
            "ct_doujinshi": ["0"], "ct_cosplay": [site == .eh ? "1" : "0"]
        ]
        return Partition(profiles: [
            "0": Profile(name: "\(prefix) Default", fields: fields),
            "1": Profile(name: "\(prefix) Work", fields: fields)
        ])
    }

    private static func html(partition: Partition, selected: String) throws -> String {
        let profile = try #require(partition.profiles[selected])
        let profileRows = partition.profiles.keys.sorted().compactMap { id -> String? in
            guard let item = partition.profiles[id] else { return nil }
            let name = escape(item.name) + (id == partition.defaultID ? " (Default)" : "")
            return "<option value=\"\(id)\"\(id == selected ? " selected" : "")>\(name)</option>"
        }.joined()
        let sortOptions = partition.sort.map { id in
            "<input type=radio name=fs id=fs_\(id) value=\(id)\(profile.fields["fs"]?.contains(id) == true ? " checked" : "")><label for=fs_\(id)>Sort \(id)</label>"
        }.joined()
        let displayOptions = ["0", "2"].map { id in
            "<option value=\(id)\(profile.fields["dm"]?.contains(id) == true ? " selected" : "")>View \(id)</option>"
        }.joined()
        let selectableSizes = ["25", "50", "100"].map { id in
            "<option value=\(id)\(profile.fields["rc"]?.contains(id) == true ? " selected" : "")>\(id)</option>"
        }.joined()
        let unavailableSize = partition.hasDisabledResultSize ? "<option value=75 selected disabled>75</option>" : ""
        let sizes = selectableSizes + unavailableSize
        return """
        <html><body>
        <form id=profile_form action="/uconfig.php" method=post>
          <select name=profile_set>\(profileRows)</select>
          <input type=hidden name=profile_action value="">
          <input type=hidden name=profile_token value="synthetic+profile&amp;token">
        </form>
        <form id=settings_form action="/uconfig.php" method="post">
          <input type=hidden name="opaque[]" value="a&amp;b+c">
          <input type=hidden name="opaque[]" value="汉字">
          <select name=uh><option value=0>Default loading</option></select>
          <input type=radio name=xr value=1 checked>
          <input type=radio name=xr value=2 disabled>
          <input type=radio name=tl value=0 checked>
          <div id=catsel>
            <div>
              <input type=hidden name=ct_doujinshi id=ct_doujinshi value="\(profile.fields["ct_doujinshi"]?.first ?? "")">
              <div id=ct_doujinshi_div class="cs ct2" onclick="toggle_catdefault('doujinshi')">Doujinshi</div>
            </div>
            <div>
              <input type=hidden name=ct_cosplay id=ct_cosplay value="\(profile.fields["ct_cosplay"]?.first ?? "")">
              <div id=ct_cosplay_div class="cs ct7" onclick="toggle_catdefault('cosplay')">Cosplay</div>
            </div>
          </div>
          <select name=dm>\(displayOptions)</select>
          \(sortOptions)
          <input type=text name=favorite_0 value="Keep &amp; +"><input type=text name=favorite_9 value="Keep nine">
          <label>Test language <input type=checkbox name=xl_2 \(profile.fields["xl_2"]?.isEmpty == false ? "checked" : "")></label>
          <label>Test namespace <input type=checkbox name=xn_3 checked></label>
          <select name=rc multiple>\(sizes)</select>
          <fieldset disabled><input name=locked value=excluded></fieldset>
          <fieldset disabled><legend><input name=legend_value value=included></legend><input name=disabled_value value=excluded></fieldset>
          <button type=submit name=apply value="Apply Settings">Apply</button>
        </form>
        <input form=settings_form name=external_pref value=keep>
        </body></html>
        """
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
    }
}
