import Foundation
import XCTest
import ErosCore
import ErosNetworking
@testable import ErosServices
import ErosOfflineDemo

private actor FavoriteTransport: HTTPTransport {
    var group: String?
    var note = ""
    var ambiguous = false
    var unreadable = false
    var rejectsReads = false
    var appliesPost = true
    var unavailableGroup: String?
    var renamedGroup: String?
    var initialGroup = "0"
    private(set) var lastPostScope: SessionScope?
    var hold = false
    var gate: CheckedContinuation<Void, Never>?
    func holdPosts() { hold = true }
    func release() { hold = false; gate?.resume(); gate = nil }
    var posts = 0
    var reads = 0
    var body: String?
    func configure(ambiguous: Bool, unreadable: Bool, appliesPost: Bool = true) {
        self.ambiguous = ambiguous
        self.unreadable = unreadable
        self.appliesPost = appliesPost
    }

    func configureForm(group: String? = nil, note: String = "", initial: String = "0",
                       unavailable: String? = nil, renamed: String? = nil, rejectsReads: Bool = false) {
        self.group = group
        self.note = note
        initialGroup = initial
        unavailableGroup = unavailable
        renamedGroup = renamed
        self.rejectsReads = rejectsReads
    }
    func counters() -> (Int, Int) { (posts, reads) }
    func postedBody() -> String? { body }
    func send(request: HTTPRequest) async throws -> HTTPResponse {
        if request.method == .post {
            posts += 1
            lastPostScope = request.scope
            if hold { await withCheckedContinuation { gate = $0 } }
            body = request.body.flatMap { String(data: $0, encoding: .utf8) }
            if appliesPost {
                let pairs = URLComponents(string: "https://eh.example.invalid/?" + (body ?? ""))?.queryItems ?? []
                group = pairs.first { $0.name == "favcat" }?.value
                if group == "favdel" { group = nil }
                note = pairs.first { $0.name == "favnote" }?.value ?? ""
            }
            if ambiguous { throw AppError.httpStatus(503) }
        } else {
            reads += 1
            if rejectsReads { throw AppError.httpStatus(503) }
        }
        if unreadable && posts > 0 { throw AppError.parseMismatch }
        func escape(_ value: String) -> String { value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;") }
        let rows = (0...9).map { number in
            let id = String(number)
            let selected = id == (group ?? initialGroup) ? "checked" : ""
            let disabled = id == unavailableGroup ? "disabled" : ""
            let title = id == renamedGroup ? "Renamed group" : "Group \(id)"
            return "<div><div><input type=radio name=favcat value=\"\(id)\" \(selected) \(disabled)></div><div></div><div>\(title)</div></div>"
        }.joined()
        let html = "<form id=galpop method=post action=\"\">" + rows + (group == nil ? "" : "<input type=radio name=favcat value=favdel>") + "<textarea name=favnote>\(escape(note))</textarea><input type=hidden name=update value=7><input type=submit name=apply value=Save></form>"
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: 200, headers: ["Content-Type":"text/html"], body: Data(html.utf8), finalURL: request.url)
    }
}

@MainActor final class RemoteFavoritesTests: XCTestCase {
    private let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
    private func reference(site: Site = .eh, gallery: Int64 = 42) throws -> GalleryReference {
        GalleryReference(key: GalleryKey(site: site, galleryID: try GalleryID(gallery)), token: try SensitiveText("synthetictoken"))
    }

    private func preferences() throws -> (WebsiteFavoritePreferences, String) {
        let name = "eros.tests.websiteFavorite." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return (WebsiteFavoritePreferences(defaults: defaults), name)
    }

    private func editor(_ transport: FavoriteTransport, _ sessions: MutableSessionProvider,
                        _ preferences: WebsiteFavoritePreferences, scope: SessionScope? = nil,
                        gallery: Int64 = 42) throws -> RemoteFavoriteEditorModel {
        let scope = scope ?? self.scope
        let request = try GalleryRequest(reference: reference(site: scope.storage.site, gallery: gallery), scope: scope)
        return RemoteFavoriteEditorModel(repository: repository(transport, sessions), sessions: sessions, request: request,
                                         preferences: preferences)
    }
    private func repository(_ transport: FavoriteTransport, _ provider: MutableSessionProvider) -> LiveFavoritesRepository {
        LiveFavoritesRepository(client: HTTPClient(transport: transport, policy: FixtureTransport.policy), sessions: provider, policy: FixtureTransport.policy)
    }
    func testConfirmedAddRemoveAndFormEncoding() async throws {
        let transport = FavoriteTransport(), provider = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let repo = repository(transport, provider), ref = try reference()
        let note = "中文 + & = note\n第二行  双空格"
        try await repo.mutate(request: FavoriteMutation(reference: ref, scope: scope, action: .add(groupID: "2", note: note)))
        let form = try await repo.popup(request: GalleryRequest(reference: ref, scope: scope))
        XCTAssertEqual(form.selectedGroup, "2"); XCTAssertEqual(form.note, note)
        let body = await transport.postedBody()
        XCTAssertTrue(body?.contains("%2B") == true); XCTAssertTrue(body?.contains("update=7") == true)
        try await repo.mutate(request: FavoriteMutation(reference: ref, scope: scope, action: .remove))
        let after = try await repo.popup(request: GalleryRequest(reference: ref, scope: scope))
        XCTAssertFalse(after.isFavorite)
        let counts = await transport.counters(); XCTAssertEqual(counts.0, 2)
    }
    func testAmbiguousPostReadsBackWithoutReplay() async throws {
        let transport = FavoriteTransport(), provider = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        await transport.configure(ambiguous: true, unreadable: false)
        try await repository(transport, provider).mutate(request: FavoriteMutation(reference: reference(), scope: scope, action: .add(groupID: "1", note: nil)))
        let counts = await transport.counters(); XCTAssertEqual(counts.0, 1); XCTAssertEqual(counts.1, 2)
    }
    func testEditorReportsSuccessOnlyAfterVerifiedWrite() async throws {
        let transport = FavoriteTransport(), provider = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let (preferences, _) = try preferences()
        let editor = try editor(transport, provider, preferences)
        let beforeLoad = await editor.save(.add(groupID: "3", note: "")); XCTAssertFalse(beforeLoad)
        await editor.load()
        let success = await editor.save(.add(groupID: "3", note: ""))
        XCTAssertTrue(success); XCTAssertEqual(editor.form?.selectedGroup, "3"); XCTAssertFalse(editor.unconfirmed)
        XCTAssertEqual(preferences.lastGroup(account: scope.storage.accountID), "3")
        let removed = await editor.save(.remove)
        XCTAssertTrue(removed)
        XCTAssertEqual(editor.form?.isFavorite, false)
        XCTAssertEqual(preferences.lastGroup(account: scope.storage.accountID), "3")
        await provider.update(SessionState(scope: try scope.advanced(), authentication: .authenticated))
        let stale = await editor.save(.add(groupID: "2", note: "")); XCTAssertFalse(stale)
    }
    func testUnknownOutcomeLocksEditorUntilExplicitRead() async throws {
        let transport = FavoriteTransport(), provider = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let (preferences, _) = try preferences()
        let editor = try editor(transport, provider, preferences)
        await editor.load(); XCTAssertFalse(try XCTUnwrap(editor.form).isFavorite)
        await transport.configure(ambiguous: true, unreadable: true)
        let success = await editor.save(.add(groupID: "3", note: "")); XCTAssertFalse(success); XCTAssertTrue(editor.unconfirmed)
        XCTAssertFalse(try XCTUnwrap(editor.form).isFavorite)
        await editor.save(.add(groupID: "3", note: ""))
        let counts = await transport.counters(); XCTAssertEqual(counts.0, 1)
        await transport.configure(ambiguous: false, unreadable: false)
        await editor.load(); XCTAssertFalse(editor.unconfirmed); XCTAssertEqual(editor.form?.selectedGroup, "3")
        XCTAssertNil(preferences.lastGroup(account: scope.storage.accountID))
    }

    func testFirstUseAndCancelledChoiceOnlyReadThenConfirmedChoiceSharesSitesWithinAccount() async throws {
        let transport = FavoriteTransport(), sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let (preferences, suite) = try preferences()
        await transport.configureForm(initial: "2")
        let first = try editor(transport, sessions, preferences)
        let needsPicker = await first.quickAdd()
        XCTAssertTrue(needsPicker)
        XCTAssertEqual(first.form?.initialGroupID, "2")
        XCTAssertNil(preferences.lastGroup(account: scope.storage.accountID))
        let beforeSave = await transport.counters()
        XCTAssertEqual(beforeSave.0, 0)

        let reopenedPicker = try editor(transport, sessions, preferences)
        let stillNeedsPicker = await reopenedPicker.quickAdd()
        XCTAssertTrue(stillNeedsPicker)
        let saved = await reopenedPicker.save(.add(groupID: "2", note: ""))
        XCTAssertTrue(saved)

        let reopenedPreferences = try WebsiteFavoritePreferences(defaults: XCTUnwrap(UserDefaults(suiteName: suite)))
        let ex = SessionScope(storage: StorageScope(accountID: scope.storage.accountID, site: .ex), generation: 2)
        await sessions.update(SessionState(scope: ex, authentication: .authenticated))
        let exTransport = FavoriteTransport()
        let anotherGallery = try editor(exTransport, sessions, reopenedPreferences, scope: ex, gallery: 43)
        let exPicker = await anotherGallery.quickAdd()
        XCTAssertFalse(exPicker)
        XCTAssertEqual(anotherGallery.form?.selectedGroup, "2")
        let postedScope = await exTransport.lastPostScope
        XCTAssertEqual(postedScope, ex)

        let editorOpened = await anotherGallery.loadEditor()
        XCTAssertTrue(editorOpened)
        let moved = await anotherGallery.save(.add(groupID: "3", note: ""))
        XCTAssertTrue(moved)
        XCTAssertEqual(preferences.lastGroup(account: scope.storage.accountID), "3")

        let thirdTransport = FavoriteTransport()
        let thirdGallery = try editor(thirdTransport, sessions, reopenedPreferences, scope: ex, gallery: 44)
        let thirdPicker = await thirdGallery.quickAdd()
        XCTAssertFalse(thirdPicker)
        XCTAssertEqual(thirdGallery.form?.selectedGroup, "3")

        let different = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 3)
        await sessions.update(SessionState(scope: different, authentication: .authenticated))
        let isolated = try editor(thirdTransport, sessions, reopenedPreferences, scope: different)
        let isolatedNeedsPicker = await isolated.quickAdd()
        XCTAssertTrue(isolatedNeedsPicker)
        XCTAssertNil(preferences.lastGroup(account: different.storage.accountID))
        let thirdCounts = await thirdTransport.counters()
        XCTAssertEqual(thirdCounts.0, 1)
    }

    func testQuickMovePreservesLiveNoteAndRapidTapsAndSameGroupDoNotSubmitAgain() async throws {
        let transport = FavoriteTransport(), sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let (preferences, _) = try preferences()
        preferences.record("2", account: scope.storage.accountID)
        let note = "保留 + & = note\n第二行  双空格"
        await transport.configureForm(group: "1", note: note, renamed: "2")
        await transport.configure(ambiguous: true, unreadable: false)
        await transport.holdPosts()
        let model = try editor(transport, sessions, preferences)
        let tap = Task { await model.quickAdd() }
        while (await transport.counters()).0 == 0 { await Task.yield() }
        let duplicate = await model.quickAdd()
        XCTAssertFalse(duplicate)
        await transport.release()
        let picker = await tap.value
        XCTAssertFalse(picker)
        XCTAssertEqual(model.form?.selectedGroup, "2")
        XCTAssertEqual(model.form?.selectedGroupTitle, "Renamed group")
        XCTAssertEqual(model.form?.note, note)
        let posted = await transport.postedBody()
        let fields = URLComponents(string: "https://eh.example.invalid/?" + (posted ?? ""))?.queryItems
        XCTAssertEqual(fields?.first { $0.name == "favnote" }?.value, note)
        XCTAssertEqual(fields?.first { $0.name == "favcat" }?.value, "2")
        let repeatPicker = await model.quickAdd()
        XCTAssertFalse(repeatPicker)
        XCTAssertEqual(model.message, "已收藏到此分类。")
        let counts = await transport.counters()
        XCTAssertEqual(counts.0, 1)
    }

    func testUnavailableGroupOpensPickerAndFailedEditPreservesRememberedGroup() async throws {
        let transport = FavoriteTransport(), sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let (preferences, _) = try preferences()
        preferences.record("2", account: scope.storage.accountID)
        await transport.configureForm(group: "2", unavailable: "2")
        let model = try editor(transport, sessions, preferences)
        let needsPicker = await model.quickAdd()
        XCTAssertTrue(needsPicker)
        XCTAssertEqual(model.form?.selectedGroup, "2")
        XCTAssertEqual(model.form?.selectedGroupTitle, "Group 2")
        XCTAssertEqual(model.form?.initialGroupID, "0")
        XCTAssertFalse(try XCTUnwrap(model.form).groups.contains { $0.id == "2" })

        await transport.configureForm(group: "2", rejectsReads: true)
        let failedSave = await model.save(.add(groupID: "4", note: ""))
        XCTAssertFalse(failedSave)
        XCTAssertTrue(model.canVerify)
        let failedTap = await model.quickAdd()
        XCTAssertFalse(failedTap)
        XCTAssertTrue(model.canVerify)
        XCTAssertEqual(preferences.lastGroup(account: scope.storage.accountID), "2")
        let counts = await transport.counters()
        XCTAssertEqual(counts.0, 0)
    }

    func testUnknownQuickPostRequiresReadOnlyRecoveryEvenAfterReopening() async throws {
        let transport = FavoriteTransport(), sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let (preferences, _) = try preferences()
        preferences.record("2", account: scope.storage.accountID)
        let repo = repository(transport, sessions)
        let request = try GalleryRequest(reference: reference(), scope: scope)
        let first = RemoteFavoriteEditorModel(repository: repo, sessions: sessions, request: request, preferences: preferences)
        await transport.configure(ambiguous: true, unreadable: true, appliesPost: false)
        let firstTap = await first.quickAdd()
        XCTAssertFalse(firstTap)
        XCTAssertTrue(first.unconfirmed)
        let secondTap = await first.quickAdd()
        XCTAssertFalse(secondTap)
        XCTAssertTrue(first.unconfirmed)

        await transport.configure(ambiguous: false, unreadable: false)
        let reopened = RemoteFavoriteEditorModel(repository: repo, sessions: sessions, request: request, preferences: preferences)
        await reopened.loadStatus()
        XCTAssertEqual(reopened.form?.isFavorite, false)
        let verifyTap = await reopened.quickAdd()
        XCTAssertFalse(verifyTap)
        XCTAssertEqual(reopened.form?.isFavorite, false)
        XCTAssertEqual(reopened.message, "已刷新网站收藏状态。")
        let beforeIntentionalRetry = await transport.counters()
        XCTAssertEqual(beforeIntentionalRetry.0, 1)
        let retryTap = await reopened.quickAdd()
        XCTAssertFalse(retryTap)
        XCTAssertEqual(reopened.form?.selectedGroup, "2")
        let afterRetry = await transport.counters()
        XCTAssertEqual(afterRetry.0, 2)
    }

    func testLateWebsiteSaveCannotPublishAfterSiteAccountOrTaskChange() async throws {
        let (preferences, _) = try preferences()
        let account = scope.storage.accountID
        preferences.record("2", account: account)
        let otherAccount = AccountID(UUID())
        for replacement in [StorageScope(accountID: account, site: .ex),
                            StorageScope(accountID: otherAccount, site: .eh), nil] {
            let transport = FavoriteTransport(), sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
            let model = try editor(transport, sessions, preferences)
            await model.load()
            await transport.holdPosts()
            let write = Task { await model.save(.add(groupID: "4", note: "")) }
            while (await transport.counters()).0 == 0 { await Task.yield() }
            if let replacement {
                await sessions.update(SessionState(scope: SessionScope(storage: replacement, generation: 2), authentication: .authenticated))
            } else {
                write.cancel()
            }
            await transport.release()
            let saved = await write.value
            XCTAssertFalse(saved)
            XCTAssertEqual(model.form?.isFavorite, false)
            XCTAssertEqual(preferences.lastGroup(account: account), "2")
            XCTAssertNil(preferences.lastGroup(account: otherAccount))
            let counts = await transport.counters()
            XCTAssertEqual(counts.0, 1)
            XCTAssertEqual(counts.1, 2)
        }
    }

    func testConcurrentMutationUsesOnePost() async throws {
        let transport = FavoriteTransport(), provider = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let repo = repository(transport, provider)
        let mutation = try FavoriteMutation(reference: reference(), scope: scope, action: .add(groupID: "1", note: nil))
        await transport.holdPosts()
        let first = Task { try await repo.mutate(request: mutation) }
        while (await transport.counters()).0 == 0 { await Task.yield() }
        do { try await repo.mutate(request: mutation); XCTFail() }
        catch FavoriteWriteFailure.pending {} catch { XCTFail("Unexpected error") }
        await transport.release(); try await first.value
        let counts = await transport.counters(); XCTAssertEqual(counts.0, 1)
    }
    func testGuestAndStaleScopeSendNoRequests() async throws {
        let transport = FavoriteTransport(), provider = MutableSessionProvider(SessionState(scope: scope, authentication: .guest))
        let repo = repository(transport, provider), request = try GalleryRequest(reference: reference(), scope: scope)
        do { _ = try await repo.popup(request: request); XCTFail() } catch { XCTAssertEqual(error as? AppError, .authenticationRequired) }
        await provider.update(SessionState(scope: try scope.advanced(), authentication: .authenticated))
        do { _ = try await repo.popup(request: request); XCTFail() } catch { XCTAssertEqual(error as? AppError, .staleSession) }
        let counts = await transport.counters(); XCTAssertEqual(counts.0 + counts.1, 0)
    }
}
