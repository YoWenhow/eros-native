import Foundation
import XCTest
import Synchronization
import ErosCore
import ErosNetworking
@testable import ErosSession

// Synthetic structural contract from profile_parser.dart, not a captured authenticated page.
private let configHTML = """
<html><body><form id="profile_form"><select name="profile_set"><option value="0">Default</option></select></form>
<form><input name="uh"><input name="xr"><input name="tl"><input name="favorite_0"><input name="favorite_9"></form></body></html>
"""
private actor VerificationTransport: HTTPTransport {
    var replies: [(Int, String, [String:String])]
    var requests: [HTTPRequest] = []
    init(_ replies: [(Int, String, [String:String])], cookies: VerificationCookies? = nil) {
        self.replies = replies
        self.cookies = cookies
    }
    let cookies: VerificationCookies?
    func send(request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        guard !replies.isEmpty else { throw AppError.transport(code: -1001) }
        let (status, html, headers) = replies.removeFirst()
        try await cookies?.receive(headers: headers, url: request.url, scope: request.scope)
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: status,
            headers: ["Content-Type":"text/html"].merging(headers) { _, new in new }, body: Data(html.utf8), finalURL: request.url)
    }
}
private struct IgneousRefreshTransport: HTTPTransport {
    let cookies: VerificationCookies
    let refreshed: [String: String]

    func send(request: HTTPRequest) async throws -> HTTPResponse {
        let first = request.url.path == "/"
        let header = try await cookies.cookieHeader(url: request.url, scope: request.scope)
        XCTAssertEqual(request.url.host, "exhentai.org")
        XCTAssertTrue(header?.contains("ipb_member_id=12345") == true)
        XCTAssertEqual(header?.contains("igneous="), !first)
        if first {
            XCTAssertEqual(Set((header ?? "").components(separatedBy: "; ").map { String($0.prefix { $0 != "=" }) }),
                ["ipb_member_id", "ipb_pass_hash"])
            try await cookies.receive(headers: refreshed, url: request.url, scope: request.scope)
        }
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: 200,
            headers: ["Content-Type": "text/html"], body: Data(configHTML.utf8), finalURL: request.url)
    }
}

final class LiveVerificationTests: XCTestCase, @unchecked Sendable {
    func setup(site: Site = .eh, exCookies: Bool = false, store: any CredentialStore = MemoryStore()) async throws -> (SessionManager, SessionScope, [SessionCookie]) {
        let manager = SessionManager(store: store); try await manager.restore()
        try await manager.select(site: site)
        let scope = try await manager.current().scope
        var cookies: [SessionCookie] = []
        for domain in exCookies ? ["e-hentai.org","exhentai.org"] : ["e-hentai.org"] {
            cookies.append(try SessionCookie(name: "ipb_member_id", value: "12345", domain: domain))
            cookies.append(try SessionCookie(name: "ipb_pass_hash", value: "synthetic-not-a-credential", domain: domain))
        }
        try await manager.merge(cookies, scope: scope)
        return (manager, scope, cookies)
    }
    func testAccountVerificationKeepsEHUsableOnEXDenialOrTimeout() async throws {
        let cases: [[(Int, String, [String: String])]] = [
            [(200, configHTML, [:]), (403, "", [:])],
            [(200, configHTML, [:])]
        ]
        for replies in cases {
            let (manager, scope, cookies) = try await setup(site: .ex)
            let verifier = LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies,
                transport: VerificationTransport(replies), accountWide: true)
            try await manager.verify(using: verifier)
            let checked = try await manager.snapshot()
            XCTAssertEqual(checked.state.scope.storage.site, .eh)
            XCTAssertEqual(checked.status, .authenticated)
            XCTAssertEqual(checked.siteAccess?.eh, .verified)
            XCTAssertEqual(checked.siteAccess?.ex, replies.count == 2 ? .denied : .unknown)
            do { try await manager.selectBrowsingSite(.ex); XCTFail("EX was not verified") }
            catch AppError.authenticationRequired {}
            let eh = try await AccountDownloadSession(manager: manager, site: .eh).current()
            let ex = try await AccountDownloadSession(manager: manager, site: .ex).current()
            XCTAssertTrue(eh.permitsNetwork)
            XCTAssertFalse(ex.permitsNetwork)
        }
    }

    func testLiveAccountVerificationRevokesOnlyTheSiteWhoseLoginExpires() async throws {
        final class Cancellations: Sendable { let sites = Mutex(Set<Site>()) }
        struct Case {
            let manager: SessionManager
            let expired: Set<Site>
            let selected: Site
            let cancellations: Cancellations
            let scope: SessionScope
        }
        let expires = Date().addingTimeInterval(4)
        var cases: [Case] = []
        for expired: Set<Site> in [[.eh], [.ex], [.eh, .ex], []] {
            for selected: Site in [.eh, .ex] {
                let (manager, scope, base) = try await setup(site: selected, exCookies: true)
                let cookies = try base.map { item in
                    let site: Site = item.domain == "e-hentai.org" ? .eh : .ex
                    return try SessionCookie(name: item.name, value: item.value, domain: item.domain,
                        expires: item.name == "ipb_pass_hash" && expired.contains(site) ? expires : nil)
                }
                // Unrelated forum and narrower-path credentials never authenticate /uconfig.php.
                let all = cookies + [try SessionCookie(name: "ipb_pass_hash", value: "fixture", domain: "forums.e-hentai.org", expires: expires),
                                     try SessionCookie(name: "ipb_pass_hash", value: "fixture", domain: "e-hentai.org", path: "/g", expires: expires)]
                try await manager.merge(all, scope: scope)
                let transport = VerificationTransport([(200, configHTML, [:]), (200, configHTML, [:])])
                try await manager.verify(using: LiveSessionVerifier(manager: manager, scope: scope, cookies: all,
                    transport: transport, accountWide: true))
                let checked = try await manager.snapshot()
                XCTAssertEqual(checked.status, .authenticated)
                let cancellations = Cancellations()
                for site: Site in [.eh, .ex] {
                    let session = AccountDownloadSession(manager: manager, site: site)
                    let initial = try await session.current()
                    XCTAssertTrue(initial.permitsNetwork)
                    try await session.register(id: UUID(), scope: initial.scope) {
                        _ = cancellations.sites.withLock { $0.insert(site) }
                    }
                }
                cases.append(Case(manager: manager, expired: expired, selected: selected,
                                  cancellations: cancellations, scope: checked.state.scope))
            }
        }
        try await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow)))
        for item in cases {
            let manager = item.manager
            let result = try await manager.snapshot()
            XCTAssertEqual(result.state.scope, item.scope)
            XCTAssertEqual(result.status, item.expired.contains(item.selected) ? .expired : .authenticated)
            XCTAssertEqual(result.ehAuthenticated, !item.expired.contains(.eh))
            XCTAssertEqual(item.cancellations.sites.withLock { $0 }, item.expired)
            let selectedURL = SiteConfigurationEndpoint.url(for: item.selected)
            let selectedHeader = try await manager.cookieHeader(url: selectedURL, scope: item.scope)
            XCTAssertEqual(selectedHeader != nil, !item.expired.contains(item.selected))
            // A preference response may prune expired cookies; this must not regrant that site.
            if !item.expired.contains(item.selected) {
                try await manager.merge([SessionCookie(name: "preference", value: "fixture", domain: selectedURL.host!)], scope: item.scope)
            }
            for site: Site in [.eh, .ex] {
                let downloads = AccountDownloadSession(manager: manager, site: site)
                let state = try await downloads.current()
                XCTAssertEqual(state.permitsNetwork, !item.expired.contains(site))
                if state.permitsNetwork {
                    let header = try await downloads.cookieHeader(url: SiteConfigurationEndpoint.url(for: site), scope: state.scope)
                    let offSite = try await downloads.cookieHeader(url: SiteConfigurationEndpoint.url(for: site == .eh ? .ex : .eh), scope: state.scope)
                    XCTAssertNotNil(header)
                    XCTAssertNil(offSite)
                } else {
                    do { _ = try await downloads.cookieHeader(url: SiteConfigurationEndpoint.url(for: site), scope: state.scope); XCTFail() }
                    catch AppError.authenticationRequired {}
                }
            }
            try await manager.logout()
            do { _ = try await manager.cookieHeader(url: selectedURL, scope: item.scope); XCTFail() }
            catch AppError.staleSession {}
            let guest = try await manager.current()
            let header = try await manager.cookieHeader(url: selectedURL, scope: guest.scope)
            XCTAssertNil(header)
            if item.expired == [.ex], item.selected == .eh {
                let secondPair = try ["e-hentai.org", "exhentai.org"].flatMap { domain in
                    [try SessionCookie(name: "ipb_member_id", value: "67890", domain: domain),
                     try SessionCookie(name: "ipb_pass_hash", value: "second-fixture", domain: domain)]
                }
                try await manager.merge(secondPair, scope: guest.scope)
                try await manager.verify(using: LiveSessionVerifier(manager: manager, scope: guest.scope, cookies: secondPair,
                    transport: VerificationTransport([(200, configHTML, [:]), (200, configHTML, [:])]), accountWide: true))
                let second = try await manager.snapshot()
                XCTAssertNotEqual(second.state.scope.storage.accountID, item.scope.storage.accountID)
                let available = await manager.availableDownloadSites(account: second.state.scope.storage.accountID)
                let former = await manager.availableDownloadSites(account: item.scope.storage.accountID)
                XCTAssertEqual(available, [.eh, .ex])
                XCTAssertTrue(former.isEmpty)
                let own = try await manager.cookieHeader(url: selectedURL, scope: second.state.scope)
                XCTAssertTrue(own?.contains("ipb_member_id=67890") == true)
                XCTAssertFalse(own?.contains("ipb_member_id=12345") == true)
            }
        }
    }

    func testBrowsingSwitchInvalidatesOldRoutesWhileActiveDownloadKeepsItsSiteAndScope() async throws {
        let (manager, scope, cookies) = try await setup()
        let verifier = LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies,
            transport: VerificationTransport([(200, configHTML, [:]), (200, configHTML, [:])]), accountWide: true)
        try await manager.verify(using: verifier)
        let start = try await manager.snapshot()
        let eh = AccountDownloadSession(manager: manager, site: .eh)
        let ex = AccountDownloadSession(manager: manager, site: .ex)
        let beforeEH = try await eh.current()
        let beforeEX = try await ex.current()
        let cancelled = expectation(description: "Old browsing request cancelled")
        let downloadCancelled = expectation(description: "Download cancelled only by logout")
        try await manager.register(id: UUID(), scope: start.state.scope) { cancelled.fulfill() }
        try await ex.register(id: UUID(), scope: beforeEX.scope) { downloadCancelled.fulfill() }

        try await manager.selectBrowsingSite(.ex)
        let browsingEX = try await manager.snapshot()
        XCTAssertEqual(browsingEX.state.scope.storage.site, .ex)
        XCTAssertEqual(browsingEX.state.scope.storage.accountID, start.state.scope.storage.accountID)
        XCTAssertEqual(browsingEX.downloadScope, start.downloadScope)
        let afterEH = try await eh.current()
        let afterEX = try await ex.current()
        XCTAssertEqual(beforeEH, afterEH)
        XCTAssertEqual(beforeEX, afterEX)
        let exHeader = try await ex.cookieHeader(url: URL(string: "https://exhentai.org/")!, scope: beforeEX.scope)
        let outside = try await ex.cookieHeader(url: URL(string: "https://e-hentai.org/")!, scope: beforeEX.scope)
        XCTAssertTrue(exHeader?.contains("ipb_member_id=12345") == true)
        XCTAssertNil(outside)
        await fulfillment(of: [cancelled], timeout: 1)

        try await manager.selectBrowsingSite(.eh)
        let back = try await manager.snapshot()
        XCTAssertNotEqual(back.state.scope, start.state.scope)
        XCTAssertEqual(back.downloadScope, start.downloadScope)
        try await manager.logout()
        await fulfillment(of: [downloadCancelled], timeout: 1)
        do {
            _ = try await ex.cookieHeader(url: URL(string: "https://exhentai.org/")!, scope: beforeEX.scope)
            XCTFail("Old owner still authorized")
        } catch AppError.staleSession {}
    }

    func testIgneousRefreshUsesOnlyMemberPairAndKeepsLastVerifiedTokenOnFailure() async throws {
        let (manager, scope, pair) = try await setup(exCookies: true)
        let old = try SessionCookie(name: "igneous", value: "synthetic-old", domain: "exhentai.org")
        try await manager.merge([old], scope: scope)
        try await manager.verify(using: LiveSessionVerifier(manager: manager, scope: scope, cookies: pair + [old],
            transport: VerificationTransport([(200, configHTML, [:]), (403, "", [:])]), accountWide: true))
        let snapshot = try await manager.snapshot()
        let expected = snapshot.state.scope
        let failed = ["Set-Cookie": "igneous=mystery; Path=/; Secure; HttpOnly"]
        do {
            try await manager.refreshIgneous(scope: expected, makeTransport: {
                VerificationTransport([(200, "", failed)], cookies: $0)
            })
            XCTFail("Unusable token was accepted")
        } catch AppError.accessDenied {}
        let retained = try await manager.accountCookies(scope: expected)
        XCTAssertEqual(retained.first(where: { $0.name == "igneous" })?.value, "synthetic-old")

        let refreshed = ["Set-Cookie": "igneous=synthetic-new; Path=/; Secure; HttpOnly"]
        try await manager.refreshIgneous(scope: expected, makeTransport: {
            IgneousRefreshTransport(cookies: $0, refreshed: refreshed)
        })
        let result = try await manager.snapshot()
        let visible = try await manager.accountCookies(scope: expected)
        XCTAssertEqual(visible.map(\.name), ["ipb_member_id", "ipb_pass_hash", "igneous"])
        XCTAssertEqual(visible.last?.value, "synthetic-new")
        XCTAssertEqual(result.siteAccess?.ex, .verified)
        XCTAssertEqual(result.downloadScope, snapshot.downloadScope)
    }

    func testForumNameLookupOnlySendsMemberPairToTheVerifiedOwnersProfile() async throws {
        let (manager, scope, cookies) = try await setup(exCookies: true)
        let token = try SessionCookie(name: "igneous", value: "synthetic-token", domain: "exhentai.org")
        let verifier = LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies + [token],
            transport: VerificationTransport([(200, configHTML, [:]), (200, configHTML, [:])]), accountWide: true)
        try await manager.verify(using: verifier)
        let checked = try await manager.current().scope
        let own = try XCTUnwrap(ForumAccountName.url(subject: "12345"))
        let other = try XCTUnwrap(ForumAccountName.url(subject: "54321"))
        let header = try await manager.cookieHeader(url: own, scope: checked)
        XCTAssertTrue(header?.contains("ipb_member_id=12345") == true)
        XCTAssertTrue(header?.contains("ipb_pass_hash=") == true)
        XCTAssertFalse(header?.contains("igneous") == true)
        let differentMember = try await manager.cookieHeader(url: other, scope: checked)
        let loginForm = try await manager.cookieHeader(url: LoginPolicy.startURL, scope: checked)
        XCTAssertNil(differentMember)
        XCTAssertNil(loginForm)
    }

    func testForumNameIsDisplayOnlyAndRequiresTheMatchingProfileResponse() throws {
        let url = URL(string: "https://forums.e-hentai.org/index.php?showuser=12345")!
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let request = HTTPRequest(id: UUID(), scope: scope, url: url, method: .get)
        let html = Data("<div id='profilename'>测试用户</div>".utf8)
        let response = try HTTPResponse(requestID: request.id, scope: scope, status: 200, headers: [:], body: html, finalURL: url)
        XCTAssertEqual(try ForumAccountName.parse(response, request: request)?.profileName, "测试用户")
        let wrong = try HTTPResponse(requestID: request.id, scope: scope, status: 200, headers: [:], body: html,
            finalURL: URL(string: "https://forums.e-hentai.org/index.php?showuser=7")!)
        XCTAssertNil(try ForumAccountName.parse(wrong, request: request))
    }

    func testForumAccountBarAndProfileAvatarMatchVerifiedMember() throws {
        let url = try XCTUnwrap(ForumAccountName.url(subject: "12345"))
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)
        let request = HTTPRequest(id: UUID(), scope: scope, url: url, method: .get)
        func result(member: Int, image: String) throws -> ForumAccountProfile? {
            let html = """
            <div id="userlinks"><p class="home"><b><a href="/index.php?showuser=\(member)">验证用户</a></b></p></div>
            <td class="row1">
            <div id="profilename">论坛资料</div><div>用户资料</div><div><img src="\(image)"></div>
            </td>
            """
            let response = try HTTPResponse(requestID: request.id, scope: scope, status: 200, headers: [:],
                body: Data(html.utf8), finalURL: url)
            return try ForumAccountName.parse(response, request: request)
        }
        let image = "https://forums.e-hentai.org/uploads/fixture/avatar.png"
        XCTAssertEqual(try result(member: 12345, image: image),
            ForumAccountProfile(username: "验证用户", profileName: "论坛资料", avatarURL: URL(string: image)))
        XCTAssertNil(try result(member: 98765, image: image))
        XCTAssertNil(try result(member: 12345, image: "https://other.invalid/uploads/avatar.png")?.avatarURL)
    }

    func testForumChallengeRequiresExplicitResponseMarker() throws {
        let url = try XCTUnwrap(ForumAccountName.url(subject: "12345"))
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let request = HTTPRequest(id: UUID(), scope: scope, url: url, method: .get)
        for headers in [["CF-Ray": "synthetic"], ["Cf-Mitigated": "challenge"]] {
            let response = try HTTPResponse(requestID: request.id, scope: scope, status: 403,
                headers: headers, body: Data(), finalURL: url)
            XCTAssertThrowsError(try ForumAccountName.result(response, request: request)) { error in
                if headers["Cf-Mitigated"] != nil {
                    XCTAssertEqual((error as? ForumChallenge)?.status, 403)
                    XCTAssertFalse(ForumAccountName.shouldLoadBrowserDocument(after: error))
                } else {
                    XCTAssertEqual(error as? AppError, .httpStatus(403))
                    XCTAssertTrue(ForumAccountName.shouldLoadBrowserDocument(after: error))
                }
            }
        }
    }

    func testVisibleForumAcceptsOnlyVerificationFramesAndOwnProfileNavigation() throws {
        let owner = try XCTUnwrap(ForumAccountName.url(subject: "12345"))
        let request = ForumProfileDocumentRequest(url: owner, cookies: [])
        func allow(_ value: String, method: String = "GET", main: Bool = true, active: Bool = false) throws -> Bool {
            try request.allowsVerificationNavigation(XCTUnwrap(URL(string: value)), method: method, isMainFrame: main,
                topLevelURL: owner, challengeActive: active)
        }
        let profile = owner.absoluteString
        let withChallenge = profile + "&__cf_chl_tk=synthetic"
        XCTAssertTrue(try allow(profile))
        XCTAssertTrue(try allow(withChallenge, method: "POST", active: true))
        XCTAssertFalse(try allow(withChallenge, method: "POST"))
        XCTAssertTrue(try allow("https://forums.e-hentai.org/cdn-cgi/challenge-platform/example", method: "POST", active: true))
        XCTAssertTrue(try allow("https://challenges.cloudflare.com/widget", main: false))
        XCTAssertTrue(try allow("about:blank", main: false))
        XCTAssertFalse(try allow("https://challenges.cloudflare.com/widget"))
        XCTAssertFalse(try allow(profile + "&act=Login&CODE=03"))
        XCTAssertFalse(try allow(profile + "&showuser=12345"))
        XCTAssertFalse(try allow(profile.replacingOccurrences(of: "12345", with: "54321")))
        XCTAssertFalse(try allow(profile.replacingOccurrences(of: "https:", with: "http:")))
        XCTAssertFalse(try allow("https://outside.invalid/index.php?showuser=12345"))
        XCTAssertFalse(try allow("https://e-hentai.org/index.php?showuser=12345", main: false))
    }

    func testVisibleForumSavesDisplayDataAndPreservesBothSiteIdentitiesAcrossRestore() async throws {
        let store = MemoryStore()
        let (manager, scope, cookies) = try await setup(site: .ex, exCookies: true, store: store)
        let igneous = try SessionCookie(name: "igneous", value: "synthetic-token", domain: "exhentai.org")
        try await manager.merge([igneous], scope: scope)
        let verifier = LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies + [igneous],
            transport: VerificationTransport([(200, configHTML, [:]), (200, configHTML, [:])]), accountWide: true)
        try await manager.verify(using: verifier)
        let before = try await manager.snapshot(), original = try XCTUnwrap(before.activeProfile)
        let beforeCookies = try await manager.accountCookies(scope: before.state.scope).map(\.headerField)
        let saved = try await manager.verifyForumProfile(profileID: original.id, scope: before.state.scope) { document in
            XCTAssertEqual(document.url, ForumAccountName.url(subject: "12345"))
            XCTAssertEqual(Set(document.cookies.map(\.name)), ["ipb_member_id", "ipb_pass_hash"])
            let finalURL = try XCTUnwrap(URL(string: document.url.absoluteString + "&s=synthetic&__cf_chl_tk=synthetic"))
            return ForumProfileBrowserDocument(url: finalURL, data: Data(Self.signedInForumProfile.utf8))
        }
        let after = try await manager.snapshot()
        let afterCookies = try await manager.accountCookies(scope: after.state.scope).map(\.headerField)
        XCTAssertEqual(before.state.scope, after.state.scope)
        XCTAssertEqual(before.downloadScope, after.downloadScope)
        XCTAssertEqual(before.siteAccess, after.siteAccess)
        XCTAssertEqual(beforeCookies, afterCookies)
        XCTAssertEqual(saved.id, original.id)
        XCTAssertEqual(saved.credentialReference, original.credentialReference)
        XCTAssertEqual(saved.username, "合成用户名")
        XCTAssertEqual(saved.profileName, "合成资料名")
        XCTAssertEqual(saved.avatarURL, URL(string: "https://forums.e-hentai.org/uploads/synthetic-avatar.png"))
        XCTAssertEqual(after.activeProfile, saved)

        let reopened = SessionManager(store: store)
        try await reopened.restore()
        let restored = try await reopened.snapshot()
        XCTAssertEqual(restored.activeProfile, saved)
    }

    func testForumChallengeKeepsCachedProfileUntilExplicitVerificationSucceeds() async throws {
        let (manager, scope, cookies) = try await setup()
        let verifier = LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies,
            transport: VerificationTransport([(200, configHTML, [:])]))
        try await manager.verify(using: verifier)
        let signedIn = try await manager.snapshot()
        let id = try XCTUnwrap(signedIn.activeProfile?.id)
        let current = signedIn.state.scope
        let cached = try await manager.verifyForumProfile(profileID: id, scope: current) { request in
            ForumProfileBrowserDocument(url: request.url, data: Data(Self.signedInForumProfile.utf8))
        }

        let challenge = VerificationTransport([(403, "", ["CF-Mitigated": "challenge"])])
        do {
            try await manager.refreshForumProfile(profileID: id, browser: { _ in
                XCTFail("A challenge must not open a browser during automatic sync")
                return Data()
            }, transport: challenge)
            XCTFail("Expected a separate forum challenge")
        } catch let error as ForumChallenge {
            XCTAssertEqual(error.status, 403)
        }
        let requests = await challenge.requests
        XCTAssertEqual(requests.count, 1)
        let challenged = try await manager.snapshot()
        XCTAssertEqual(challenged.activeProfile, cached)
        XCTAssertEqual(challenged.siteAccess, signedIn.siteAccess)

        do {
            _ = try await manager.verifyForumProfile(profileID: id, scope: current) { _ in
                throw CancellationError()
            }
            XCTFail("Cancelled verification must not commit")
        } catch is CancellationError {}
        let cancelled = try await manager.snapshot()
        XCTAssertEqual(cancelled.activeProfile, cached)

        let updated = try await manager.verifyForumProfile(profileID: id, scope: current) { request in
            let html = Self.signedInForumProfile
                .replacingOccurrences(of: "合成资料名", with: "更新后的资料名")
                .replacingOccurrences(of: "synthetic-avatar.png", with: "updated-avatar.png")
            return ForumProfileBrowserDocument(url: request.url, data: Data(html.utf8))
        }
        let final = try await manager.snapshot()
        XCTAssertEqual(final.activeProfile, updated)
        XCTAssertEqual(updated.profileName, "更新后的资料名")
        XCTAssertEqual(updated.avatarURL, URL(string: "https://forums.e-hentai.org/uploads/updated-avatar.png"))
        XCTAssertEqual(updated.id, id)
        XCTAssertEqual(final.state.scope, current)
        XCTAssertEqual(final.siteAccess, signedIn.siteAccess)
        XCTAssertEqual(final.downloadScope, signedIn.downloadScope)
    }

    func testVisibleForumRejectsGuestWrongMemberAndForeignDocuments() async throws {
        let (manager, scope, cookies) = try await setup()
        let verifier = LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies,
            transport: VerificationTransport([(200, configHTML, [:])]), accountWide: false)
        try await manager.verify(using: verifier)
        let before = try await manager.snapshot(), profile = try XCTUnwrap(before.activeProfile)
        let owner = try XCTUnwrap(ForumAccountName.url(subject: "12345"))
        let cases: [(URL, String, AppError)] = [
            (owner, "<div id='profilename'>Public profile</div>", .parseMismatch),
            (owner, Self.signedInForumProfile.replacingOccurrences(of: "id='profilename'", with: ""), .parseMismatch),
            (owner, Self.signedInForumProfile + "<div id='profilename'>重复资料</div>", .parseMismatch),
            (owner, "<div id='userlinksguest'></div>" + Self.signedInForumProfile, .parseMismatch),
            (owner, Self.signedInForumProfile.replacingOccurrences(of: "showuser=12345", with: "showuser=54321"), .parseMismatch),
            (try XCTUnwrap(ForumAccountName.url(subject: "54321")), Self.signedInForumProfile, .accessDenied),
            (try XCTUnwrap(URL(string: "https://outside.invalid/index.php?showuser=12345")), Self.signedInForumProfile, .accessDenied),
        ]
        for (url, html, expected) in cases {
            do {
                _ = try await manager.verifyForumProfile(profileID: profile.id, scope: before.state.scope) { _ in
                    ForumProfileBrowserDocument(url: url, data: Data(html.utf8))
                }
                XCTFail("Unexpected forum profile commit")
            } catch {
                XCTAssertEqual(error as? AppError, expected)
            }
        }
        let after = try await manager.snapshot()
        XCTAssertEqual(after.revision, before.revision)
        XCTAssertEqual(after.activeProfile, profile)
    }

    func testVisibleForumDiscardsLatePageAfterSignOut() async throws {
        let (manager, scope, cookies) = try await setup()
        let verifier = LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies,
            transport: VerificationTransport([(200, configHTML, [:])]), accountWide: false)
        try await manager.verify(using: verifier)
        let before = try await manager.snapshot(), profile = try XCTUnwrap(before.activeProfile)
        do {
            _ = try await manager.verifyForumProfile(profileID: profile.id, scope: before.state.scope) { document in
                try await manager.logout()
                return ForumProfileBrowserDocument(url: document.url, data: Data(Self.signedInForumProfile.utf8))
            }
            XCTFail("A late document must not overwrite the profile after sign-out")
        } catch {
            XCTAssertTrue(error is CancellationError || error as? AppError == .staleSession)
        }
        let saved = try await manager.profileRecords()
        XCTAssertEqual(saved.first { $0.id == profile.id }, profile)
    }

    private static let signedInForumProfile = """
        <div id='userlinks'><p class='home'><b><a href='/index.php?showuser=12345'>合成用户名</a></b></p></div>
        <div id='profilename'>合成资料名</div><div>资料</div>
        <div><img src='/uploads/synthetic-avatar.png'></div>
        """

    func testForumDenialCanReadSameMemberFromTheBrowserDocument() async throws {
        let (manager, initial, cookies) = try await setup()
        let verifier = LiveSessionVerifier(manager: manager, scope: initial, cookies: cookies,
            transport: VerificationTransport([(200, configHTML, [:])]), accountWide: false)
        try await manager.verify(using: verifier)
        let snapshot = try await manager.snapshot()
        let id = try XCTUnwrap(snapshot.activeProfile?.id)
        let transport = VerificationTransport([(403, "", [:])])
        try await manager.refreshForumProfile(profileID: id, browser: { document in
            XCTAssertEqual(document.url, ForumAccountName.url(subject: "12345"))
            XCTAssertEqual(Set(document.cookies.map(\.name)), ["ipb_member_id","ipb_pass_hash"])
            return Data("""
                <p class="home"><b><a href="?s=synthetic&amp;showuser=12345">同一用户</a></b></p>
                <div id="profilename">资料显示名</div><div>资料</div><div>
                    <img src="/style_images/placeholder.png"><img src="/uploads/synthetic-avatar.png">
                </div>
                <form hidden><input type="password"></form>
                """.utf8)
        }, transport: transport)
        let after = try await manager.snapshot()
        XCTAssertEqual(after.state.scope, snapshot.state.scope)
        XCTAssertEqual(after.activeProfile?.username, "同一用户")
        XCTAssertEqual(after.activeProfile?.profileName, "资料显示名")
        XCTAssertEqual(after.activeProfile?.avatarURL, URL(string: "https://forums.e-hentai.org/uploads/synthetic-avatar.png"))
    }

    func testProductionAdapterAcceptsOnlyProtectedConfiguration() async throws {
        let (manager, scope, cookies) = try await setup()
        let transport = VerificationTransport([(200, configHTML, [:])])
        try await manager.verify(using: LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies, transport: transport))
        let result = try await manager.snapshot()
        XCTAssertEqual(result.status, .authenticated); XCTAssertTrue(result.ehAuthenticated)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1); XCTAssertEqual(requests[0].url.absoluteString, "https://e-hentai.org/uconfig.php")
        XCTAssertEqual(requests[0].method, .get); XCTAssertNil(requests[0].body); XCTAssertNil(requests[0].headers["Cookie"])
    }
    func testPublicProfileGeneric200AndPartialSettingsNeverAuthenticate() async throws {
        for html in ["<html><div id=profilename>Public User</div></html>", "<html>OK</html>", "<form id=profile_form><select name=profile_set><option value=0>Default</option></select></form>"] {
            let (manager, scope, cookies) = try await setup()
            try await manager.verify(using: LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies, transport: VerificationTransport([(200,html,[:])])))
            let result = try await manager.snapshot(); XCTAssertEqual(result.status, .needsVerification)
        }
    }
    func testLoginRedirectAndPasswordFormExpireSession() async throws {
        for reply in [(302,"",["Location":"/bounce_login.php?b=d&bt=1-13"]), (200,"<input type=password>",[:]), (401,"",[:])] {
            let (manager, scope, cookies) = try await setup()
            try await manager.verify(using: LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies, transport: VerificationTransport([reply])))
            let result = try await manager.snapshot(); XCTAssertEqual(result.status, .expired)
            XCTAssertGreaterThan(result.state.scope.generation, scope.generation)
            do { _ = try await manager.cookieHeader(url: URL(string:"https://e-hentai.org/")!,scope:scope); XCTFail() } catch AppError.staleSession {} catch { XCTFail() }
        }
    }
    func testEHRejectedIsDistinctFromEXDenied() async throws {
        let (manager, scope, cookies) = try await setup(site: .ex, exCookies: true)
        try await manager.verify(using: LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies, transport: VerificationTransport([(403,"",[:])])))
        var result = try await manager.snapshot(); XCTAssertEqual(result.status, .rejected); XCTAssertFalse(result.ehAuthenticated)
        let fresh = try await manager.current().scope
        try await manager.verify(using: LiveSessionVerifier(manager: manager, scope: fresh, cookies: cookies, transport: VerificationTransport([(200,configHTML,[:]),(403,"",[:])])))
        result = try await manager.snapshot(); XCTAssertEqual(result.status, .exDenied); XCTAssertTrue(result.ehAuthenticated)
    }
    func testEXNeedsItsOwnSuccessfulResponse() async throws {
        let (manager, scope, cookies) = try await setup(site: .ex, exCookies: true)
        let transport = VerificationTransport([(200,configHTML,[:]),(200,configHTML,[:])])
        try await manager.verify(using: LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies, transport: transport))
        let result = try await manager.snapshot(); XCTAssertEqual(result.status, .authenticated)
        let hosts = await transport.requests.map { $0.url.host! }
        XCTAssertEqual(hosts, ["e-hentai.org","exhentai.org"])
    }
    func testMissingEXCookieIsUnverifiedNotPermissionDenied() async throws {
        let (manager, scope, cookies) = try await setup(site: .ex)
        let transport = VerificationTransport([(200,configHTML,[:])])
        try await manager.verify(using: LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies, transport: transport))
        let result = try await manager.snapshot(); XCTAssertEqual(result.status, .needsVerification); XCTAssertTrue(result.ehAuthenticated)
        let count = await transport.requests.count; XCTAssertEqual(count, 1)
    }
    func testGuestSettingsRequireLoginAndRejectStaleResponse() async throws {
        let scope = SessionScope(storage: StorageScope(accountID: SessionManager.guest, site: .eh), generation: 0)
        let request = HTTPRequest(id: UUID(), scope: scope, url: URL(string: "https://e-hentai.org/uconfig.php")!,
            method: .get, headers: ["Accept": "text/html"])
        let wire = VerificationTransport([(200, "<input type=password>", [:])])
        let response = try await wire.send(request: request)
        XCTAssertEqual(try ProtectedSettingsParser.parse(response, request: request), .loginRequired)
        let newer = HTTPRequest(id: request.id, scope: try scope.advanced(), url: request.url,
            method: .get, headers: [:])
        XCTAssertThrowsError(try ProtectedSettingsParser.parse(response, request: newer)) {
            XCTAssertEqual($0 as? AppError, .staleSession)
        }
        let requests = await wire.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testNoCredentialsDoesNotContactServer() async throws {
        let manager = SessionManager(store: MemoryStore()); try await manager.restore()
        let scope = try await manager.current().scope; let transport = VerificationTransport([])
        try await manager.verify(using: LiveSessionVerifier(manager:manager,scope:scope,cookies:[],transport:transport))
        let count = await transport.requests.count; XCTAssertEqual(count,0)
    }
    func testTemporaryNetworkErrorDoesNotEraseCredentialArchive() async throws {
        let (manager, scope, cookies) = try await setup()
        do { try await manager.verify(using: LiveSessionVerifier(manager:manager,scope:scope,cookies:cookies,transport:VerificationTransport([]))); XCTFail() } catch AppError.transport {} catch { XCTFail() }
        let retained = try await manager.webCookies(scope:scope); XCTAssertEqual(retained,cookies)
    }
    func testVerificationCookieWritesRemainStagedUntilCommit() async throws {
        let (manager, scope, cookies) = try await setup()
        let staged = VerificationCookies(cookies:cookies,manager:manager,expected:scope)
        let url = URL(string:"https://e-hentai.org/uconfig.php")!
        try await staged.receive(headers:["Set-Cookie":"ipb_pass_hash=rotated; Path=/; Secure; HttpOnly"],url:url,scope:scope)
        let original = try await manager.webCookies(scope:scope)
        XCTAssertEqual(original,cookies)
        let header = try await staged.cookieHeader(url:url,scope:scope); XCTAssertTrue(header?.contains("rotated") == true)
        try await manager.logout()
        do { try await staged.receive(headers:["Set-Cookie":"a=b"],url:url,scope:scope); XCTFail() } catch AppError.staleSession {} catch { XCTFail() }
    }
    func testInvalidMimeOrRedirectCannotCreateAuthentication() async throws {
        let (manager, scope, cookies) = try await setup()
        for headers in [["Content-Type":"image/gif"],["Content-Type":"application/json"]] {
            let verifier = LiveSessionVerifier(manager:manager,scope:scope,cookies:cookies,transport:VerificationTransport([(200,configHTML,headers)]))
            let result = try await verifier.verify(scope:scope)
            guard case .unknown = result else { XCTFail(); return }
        }
        let request = HTTPRequest(id:UUID(),scope:scope,url:URL(string:"https://e-hentai.org/uconfig.php")!,method:.get)
        let response = try HTTPResponse(requestID:request.id,scope:scope,status:200,headers:["Content-Type":"text/html"],body:Data(configHTML.utf8),finalURL:URL(string:"https://evil.invalid/uconfig.php")!)
        XCTAssertThrowsError(try ProtectedSettingsParser.parse(response,request:request))
    }
}

private actor DelayedSiteVerification: HTTPTransport {
    private(set) var sites: [Site] = []
    private var gate: CheckedContinuation<Void, Never>?
    var waiting: Bool { gate != nil }
    func finish() { gate?.resume(); gate = nil }
    func send(request: HTTPRequest) async throws -> HTTPResponse {
        sites.append(request.scope.storage.site)
        if sites.count == 2 { await withCheckedContinuation { gate = $0 } }
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: 200,
            headers: ["Content-Type": "text/html"], body: Data(configHTML.utf8), finalURL: request.url)
    }
}

extension LiveVerificationTests {
    func testDelayedSecondSiteCannotPublishPartialAccountOrAuthorizeDownloads() async throws {
        for site in [Site.eh, .ex] {
            let (manager, scope, cookies) = try await setup(site: site, exCookies: true)
            let transport = DelayedSiteVerification()
            let verifier = LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies,
                transport: transport, accountWide: true)
            let verification = Task { try await manager.verify(using: verifier) }
            for _ in 0..<1000 {
                if await transport.waiting { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            let requests = await transport.sites
            XCTAssertEqual(requests, [.eh, .ex])
            let pending = try await manager.snapshot()
            XCTAssertFalse(pending.ehAuthenticated)
            XCTAssertEqual(pending.state.scope, scope)
            let ex = try await AccountDownloadSession(manager: manager, site: .ex).current()
            XCTAssertFalse(ex.permitsNetwork)
            await transport.finish()
            try await verification.value
            let settled = try await manager.snapshot()
            XCTAssertTrue(settled.ehAuthenticated)
            XCTAssertEqual(settled.state.scope.storage.site, site)
            XCTAssertEqual(settled.state.scope.generation, scope.generation + 1)
        }
    }
}

extension LiveVerificationTests {
    private func savedAccount(_ store: MemoryStore, site: Site = .eh) async throws -> SessionManager {
        let (manager, scope, _) = try await setup(site: site, exCookies: true, store: store)
        try await manager.merge([SessionCookie(name: "igneous", value: "fixture-token", domain: "exhentai.org")], scope: scope)
        try await manager.verify(using: Verifier(result: .verifiedAccount(subject: "12345", ex: .verified)))
        return manager
    }

    func testColdProofHasFixedDayBoundaryAndNoSlidingExtension() async throws {
        for site in [Site.eh, .ex] {
            let store = MemoryStore()
            let first = try await savedAccount(store, site: site)
            let before = try await first.snapshot()
            let checked = try XCTUnwrap(before.siteAccess?.checkedAt)
            for (age, expected) in [(86399.0, LibrarySessionPlan.reuse), (86400, .renew), (-1, .verify)] {
                let next = SessionManager(store: store)
                try await next.restore()
                let restored = try await next.snapshot()
                XCTAssertEqual(restored.state.pageCacheAuthority, .unavailable)
                let plan = try await next.prepareLibrarySession(restored, now: checked.addingTimeInterval(age))
                XCTAssertEqual(plan, expected)
                let state = try await next.snapshot()
                XCTAssertEqual(state.siteAccess?.checkedAt, checked)
                XCTAssertEqual(state.state.scope, restored.state.scope)
                XCTAssertEqual(state.ehAuthenticated, expected == .reuse)
                XCTAssertEqual(state.state.pageCacheAuthority, expected == .reuse ? before.state.pageCacheAuthority : .unavailable)
                let download = try await AccountDownloadSession(manager: next, site: site).current()
                XCTAssertEqual(download.permitsNetwork, expected == .reuse)
            }
        }
    }

    func testColdProofRequiresBoundAccountAndUnchangedCredentials() async throws {
        for change in ["noProof", "hash", "wrongOwner", "local", "expired", "exDenied", "exCookie"] {
            let store = MemoryStore()
            _ = try await savedAccount(store, site: .ex)
            var saved = try JSONDecoder().decode(SessionArchive.self, from: XCTUnwrap(store.load()))
            switch change {
            case "noProof": saved.libraryProof = nil
            case "local": saved.localOnly = true
            case "exDenied":
                let key = try XCTUnwrap(saved.activeProfileID?.value.uuidString)
                saved.accessEvidence[key] = ProfileAccessEvidence(eh: .verified, ex: .denied, checkedAt: Date())
            default:
                let name = change == "wrongOwner" ? "ipb_member_id" : change == "exCookie" ? "igneous" : "ipb_pass_hash"
                let domain = change == "exCookie" ? "exhentai.org" : "e-hentai.org"
                saved.cookies.removeAll { $0.name == name && $0.domain == domain }
                saved.cookies.append(try SessionCookie(name: name, value: "923", domain: domain,
                    expires: change == "expired" ? .distantPast : nil))
            }
            try saved.prepareForSaving()
            try store.save(JSONEncoder().encode(saved))
            let next = SessionManager(store: store)
            try await next.restore()
            let plan = try await next.prepareLibrarySession(next.snapshot(), now: Date())
            XCTAssertEqual(plan, .verify, change)
            let download = try await AccountDownloadSession(manager: next, site: .ex).current()
            XCTAssertFalse(download.permitsNetwork, change)
        }
    }

    func testColdProofRefusalSurvivesRelaunch() async throws {
        for result in [SessionVerification.expired, .unknown, .rejected] {
            let store = MemoryStore()
            let current = try await savedAccount(store)
            try await current.verify(using: Verifier(result: result))
            let next = SessionManager(store: store)
            try await next.restore()
            let plan = try await next.prepareLibrarySession(next.snapshot(), now: Date())
            XCTAssertEqual(plan, .verify)
        }
    }
}

extension LiveVerificationTests {
    func testColdProofRenewalPreservesScopeLiveCookieAndList() async throws {
        let store = MemoryStore()
        _ = try await savedAccount(store)
        let manager = SessionManager(store: store)
        try await manager.restore()
        let entry = try await manager.snapshot()
        let plan = try await manager.prepareLibrarySession(entry, now: Date().addingTimeInterval(86410))
        XCTAssertEqual(plan, .renew)
        let scope = entry.state.scope
        let cookies = try await manager.webCookies(scope: scope)
        let transport = DelayedSiteVerification()
        let verifier = LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies, transport: transport, accountWide: true)
        let check = Task { try await manager.verify(using: verifier, renewing: true) }
        for _ in 0..<500 {
            if await transport.waiting { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        let pending = try await manager.snapshot()
        XCTAssertFalse(pending.ehAuthenticated)
        XCTAssertEqual(pending.state.pageCacheAuthority, .unavailable)
        let cancelled = Mutex(false)
        let id = UUID()
        try await manager.register(id: id, scope: scope) { cancelled.withLock { $0 = true } }
        let pref = try SessionCookie(name: "nw", value: "1", domain: "e-hentai.org")
        try await manager.merge([pref], scope: scope)
        await transport.finish()
        try await check.value
        let result = try await manager.snapshot()
        XCTAssertTrue(result.ehAuthenticated)
        XCTAssertEqual(result.state.scope, scope)
        XCTAssertEqual(result.downloadScope, entry.downloadScope)
        XCTAssertFalse(cancelled.withLock { $0 })
        let after = try await manager.webCookies(scope: scope)
        XCTAssertTrue(after.contains(pref))
        await manager.unregister(id: id)
    }

    func testColdProofLateRenewalCannotReviveLogoutOrChangedCredentials() async throws {
        for logout in [true, false] {
            let store = MemoryStore()
            _ = try await savedAccount(store)
            let manager = SessionManager(store: store)
            try await manager.restore()
            let scope = try await manager.current().scope
            let cookies = try await manager.webCookies(scope: scope)
            let transport = DelayedSiteVerification()
            let verifier = LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies, transport: transport, accountWide: true)
            let check = Task { try await manager.verify(using: verifier, renewing: true) }
            for _ in 0..<500 {
                if await transport.waiting { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            if logout { try await manager.logout() }
            else { try await manager.merge([SessionCookie(name: "ipb_pass_hash", value: "changed", domain: "e-hentai.org")], scope: scope) }
            await transport.finish()
            do { try await check.value; XCTFail("Obsolete renewal committed") }
            catch AppError.staleSession {}
            let next = try await manager.snapshot()
            XCTAssertFalse(next.ehAuthenticated)
            let second = SessionManager(store: store)
            try await second.restore()
            let plan = try await second.prepareLibrarySession(second.snapshot(), now: Date())
            XCTAssertEqual(plan, .verify)
        }
    }

    func testColdProofLoginRedirectRevokesOnlyCurrentOwnerAndSite() async throws {
        for site in [Site.eh, .ex] {
            let store = MemoryStore()
            _ = try await savedAccount(store, site: site)
            let manager = SessionManager(store: store)
            try await manager.restore()
            let entry = try await manager.snapshot()
            let plan = try await manager.prepareLibrarySession(entry)
            XCTAssertEqual(plan, .reuse)
            let scope = entry.state.scope
            let url = SiteConfigurationEndpoint.url(for: site)
            let sent = try await manager.cookieHeader(url: url, scope: scope)
            try await manager.loginRequired(at: url, scope: scope, sentCookie: "different")
            let stillLive = try await manager.snapshot()
            XCTAssertTrue(stillLive.ehAuthenticated)
            try await manager.loginRequired(at: url, scope: scope, sentCookie: XCTUnwrap(sent))
            let changed = try await manager.snapshot()
            XCTAssertEqual(changed.ehAuthenticated, site == .ex)
            XCTAssertNotEqual(changed.state.scope, scope)
            let ex = try await AccountDownloadSession(manager: manager, site: .ex).current()
            XCTAssertFalse(ex.permitsNetwork)
            let cold = SessionManager(store: store)
            try await cold.restore()
            let next = try await cold.prepareLibrarySession(cold.snapshot())
            XCTAssertEqual(next, .verify)
        }
    }

    func testColdProofRepairsOnlyMissingIgneousAndPreservesPreferences() async throws {
        for missing in [true, false] {
            let (manager, scope, initial) = try await setup(exCookies: true)
            let pref = try SessionCookie(name: "nw", value: "1", domain: "exhentai.org")
            let token = try SessionCookie(name: "igneous", value: "current", domain: "exhentai.org")
            let calls = StartupPaths()
            let cookies = initial + [pref] + (missing ? [] : [token])
            let verifier = LiveSessionVerifier(manager: manager, scope: scope, cookies: cookies, accountWide: true,
                recoverMissingIgneous: true, makeTransport: { jar in
                    StartupSettingsTransport(jar: jar, paths: calls)
                })
            try await manager.verify(using: verifier)
            let checked = try await manager.snapshot()
            let stored = try await manager.webCookies(scope: checked.state.scope)
            XCTAssertTrue(stored.contains(pref))
            XCTAssertEqual(stored.filter { $0.name == "igneous" }.count, 1)
            XCTAssertEqual(checked.siteAccess?.ex, .verified)
            XCTAssertEqual(calls.paths.withLock { $0 }, missing ? ["/uconfig.php", "/", "/uconfig.php"] : ["/uconfig.php", "/uconfig.php"])
        }
    }
}

private final class StartupPaths: Sendable { let paths = Mutex<[String]>([]) }

private struct StartupSettingsTransport: HTTPTransport {
    let jar: VerificationCookies
    let paths: StartupPaths
    func send(request: HTTPRequest) async throws -> HTTPResponse {
        paths.paths.withLock { $0.append(request.url.path) }
        if request.url.path == "/" {
            XCTAssertEqual(request.scope.storage.site, .ex)
            try await jar.receive(headers: ["Set-Cookie": "igneous=renewed; Path=/; Secure; HttpOnly"],
                                  url: request.url, scope: request.scope)
        }
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: 200,
            headers: ["Content-Type": "text/html"], body: Data(configHTML.utf8), finalURL: request.url)
    }
}

private struct AccountCheckTimeout: SessionVerifier {
    func verify(scope: SessionScope) throws -> SessionVerification { throw AppError.transport(code: -1001) }
}

extension LiveVerificationTests {
    func testVerificationIntervalsUseLastSuccessAndNeverChangeLiveAuthority() async throws {
        XCTAssertNil(AccountVerificationInterval(rawValue: -2))
        XCTAssertNil(AccountVerificationInterval(rawValue: 525_601))
        for minutes in [-1, 0, 1, 75, 1440, 4320, 10080, 21600, 43200, 525600] {
            let interval = try XCTUnwrap(AccountVerificationInterval(rawValue: minutes))
            let store = MemoryStore()
            let manager = try await savedAccount(store)
            let before = try await manager.snapshot()
            XCTAssertEqual(before.verificationInterval, .daily)
            try await manager.setVerificationInterval(interval, scope: before.state.scope)
            let after = try await manager.snapshot()
            XCTAssertEqual(after.state.scope, before.state.scope)
            XCTAssertEqual(after.downloadScope, before.downloadScope)
            XCTAssertEqual(after.state.pageCacheAuthority, before.state.pageCacheAuthority)
            XCTAssertEqual(after.siteAccess, before.siteAccess)
            let checked = try XCTUnwrap(after.siteAccess?.checkedAt)
            let boundary = Double(minutes > 0 ? minutes * 60 : 63_072_000)
            for age in [-1, boundary - 1, boundary] {
                let restored = SessionManager(store: store)
                try await restored.restore()
                let cold = try await restored.snapshot()
                XCTAssertEqual(cold.verificationInterval, interval)
                let result = try await restored.prepareLibrarySession(cold, now: checked.addingTimeInterval(age))
                let expected: LibrarySessionPlan = age < 0 || minutes == -1 ? .verify :
                    minutes > 0 && age == boundary ? .renew : .reuse
                XCTAssertEqual(result, expected, "\(minutes) minutes at \(age) seconds")
                let download = try await AccountDownloadSession(manager: restored, site: .eh).current()
                XCTAssertEqual(download.permitsNetwork, expected == .reuse)
            }
        }
    }

    func testOldOrInvalidIntervalRestoresDefaultWithoutDiscardingProof() async throws {
        let store = MemoryStore()
        let manager = try await savedAccount(store)
        let snapshot = try await manager.snapshot()
        let key = try XCTUnwrap(snapshot.activeProfile?.id.value.uuidString)
        let original = try XCTUnwrap(store.load())
        for value in [nil, [key: -2], [key: 999_999], [key: "wrong"]] as [Any?] {
            var archive = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
            archive["verificationMinutes"] = value
            try store.save(JSONSerialization.data(withJSONObject: archive))
            let cold = SessionManager(store: store)
            try await cold.restore()
            let state = try await cold.snapshot()
            XCTAssertEqual(state.verificationInterval, .daily)
            let plan = try await cold.prepareLibrarySession(state, now: Date().addingTimeInterval(86500))
            XCTAssertEqual(plan, .renew)
        }
    }

    func testIntervalIsProfileBoundTransactionalAndRemovedWithProfile() async throws {
        let store = MemoryStore()
        let manager = try await savedAccount(store)
        let first = try await manager.snapshot()
        let profile = try XCTUnwrap(first.activeProfile)
        store.setFailure(true)
        do {
            try await manager.setVerificationInterval(.disabled, scope: first.state.scope)
            XCTFail("Failed save must not become live")
        } catch CredentialStoreError.keychain {}
        store.setFailure(false)
        let unchanged = try await manager.snapshot()
        XCTAssertEqual(unchanged.verificationInterval, .daily)
        try await manager.setVerificationInterval(.disabled, scope: first.state.scope)
        let attempt = try await manager.beginLogin()
        let pair = try [SessionCookie(name: "ipb_member_id", value: "76543", domain: "e-hentai.org"),
                        SessionCookie(name: "ipb_pass_hash", value: "synthetic", domain: "e-hentai.org")]
        _ = try await manager.performLogin(cookies: pair, site: .eh, attempt: attempt,
            verifier: Verifier(result: .authenticated(subject: "76543")))
        let second = try await manager.snapshot()
        XCTAssertNotEqual(first.activeProfile?.id, second.activeProfile?.id)
        XCTAssertEqual(second.verificationInterval, .daily)
        do {
            try await manager.setVerificationInterval(.everyLaunch, scope: first.state.scope)
            XCTFail("Stale preference crossed profiles")
        } catch AppError.staleSession {}
        try await manager.setVerificationInterval(.everyLaunch, scope: second.state.scope)
        let archive = try JSONDecoder().decode(SessionArchive.self, from: XCTUnwrap(store.load()))
        XCTAssertEqual(archive.verificationMinutes[profile.id.value.uuidString], 0)
        XCTAssertEqual(archive.verificationMinutes.count, 2)
        try await manager.removeInactiveProfile(profile.id)
        let active = try XCTUnwrap(second.activeProfile)
        let removal = try await manager.prepareProfileSwitch(.removeActive(active.id))
        _ = try await manager.commitProfileSwitch(removal)
        _ = try await manager.finishProfileSwitch(removal)
        let cleaned = try JSONDecoder().decode(SessionArchive.self, from: XCTUnwrap(store.load()))
        XCTAssertTrue(cleaned.verificationMinutes.isEmpty)
    }

    func testDisabledScheduleCannotOverrideInvalidCredentialsOrExplicitDenial() async throws {
        for site in [Site.eh, .ex] {
            let store = MemoryStore()
            let manager = try await savedAccount(store, site: site)
            let state = try await manager.snapshot()
            try await manager.setVerificationInterval(.disabled, scope: state.state.scope)
            let url = SiteConfigurationEndpoint.url(for: site)
            let header = try await manager.cookieHeader(url: url, scope: state.state.scope)
            try await manager.loginRequired(at: url, scope: state.state.scope, sentCookie: XCTUnwrap(header))
            let revoked = try await manager.snapshot()
            XCTAssertEqual(revoked.ehAuthenticated, site == .ex)
            XCTAssertEqual(revoked.siteAccess?.checkedAt, state.siteAccess?.checkedAt)
            let download = try await AccountDownloadSession(manager: manager, site: site).current()
            XCTAssertFalse(download.permitsNetwork)
            let cold = SessionManager(store: store)
            try await cold.restore()
            let plan = try await cold.prepareLibrarySession(cold.snapshot())
            XCTAssertEqual(plan, .verify)
        }
        let store = MemoryStore()
        let manager = try await savedAccount(store, site: .ex)
        let scope = try await manager.snapshot().state.scope
        try await manager.setVerificationInterval(.disabled, scope: scope)
        try await manager.merge([SessionCookie(name: "igneous", value: "removed", domain: "exhentai.org",
            expires: .distantPast)], scope: scope)
        let cold = SessionManager(store: store)
        try await cold.restore()
        let plan = try await cold.prepareLibrarySession(cold.snapshot())
        XCTAssertEqual(plan, .verify)
    }

    func testManualVerificationIgnoresScheduleAndTimeoutPreservesActiveWork() async throws {
        let store = MemoryStore()
        let manager = try await savedAccount(store)
        let before = try await manager.snapshot()
        let scope = before.state.scope
        let cancelled = Mutex(false)
        try await manager.register(id: UUID(), scope: scope) { cancelled.withLock { $0 = true } }
        try await manager.setVerificationInterval(.disabled, scope: scope)
        do {
            _ = try await manager.verifyAccountNow(scope: scope, using: AccountCheckTimeout())
            XCTFail("Expected a transport error")
        } catch AppError.transport(-1001) {}
        let failed = try await manager.snapshot()
        XCTAssertTrue(failed.ehAuthenticated)
        XCTAssertEqual(failed.siteAccess, before.siteAccess)
        let verified = try await manager.verifyAccountNow(scope: scope,
            using: Verifier(result: .verifiedAccount(subject: "12345", ex: .verified)))
        XCTAssertEqual(verified.verificationInterval, .disabled)
        XCTAssertEqual(verified.state.scope, scope)
        XCTAssertEqual(verified.downloadScope, before.downloadScope)
        XCTAssertEqual(verified.state.pageCacheAuthority, before.state.pageCacheAuthority)
        XCTAssertGreaterThan(try XCTUnwrap(verified.siteAccess?.checkedAt), try XCTUnwrap(before.siteAccess?.checkedAt))
        XCTAssertFalse(cancelled.withLock { $0 })
        let expired = try await manager.verifyAccountNow(scope: scope, using: Verifier(result: .expired))
        XCTAssertFalse(expired.ehAuthenticated)
        XCTAssertTrue(cancelled.withLock { $0 })
        do {
            _ = try await manager.verifyAccountNow(scope: scope, using: Verifier(result: .verifiedAccount(subject: "12345", ex: .verified)))
            XCTFail("Stale button restored revoked scope")
        } catch AppError.staleSession {}
    }
}
