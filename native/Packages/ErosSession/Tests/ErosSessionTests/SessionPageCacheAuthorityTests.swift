import ErosCore
import Foundation
import Testing
@testable import ErosSession

@Suite struct SessionPageCacheAuthorityTests {
    private let subject = "synthetic-page-cache-account"

    @Test func guestRestorePreservesOnlyPageCacheAuthority() async throws {
        let store = MemoryStore()
        // A pre-feature archive decodes without a cache field.
        let legacy = try JSONEncoder().encode(SessionArchive())
        try store.save(legacy)
        let first = try await restore(store)
        let before = try await first.current()

        let second = try await restore(store)
        let after = try await second.current()

        #expect(after.scope.generation > before.scope.generation)
        #expect(after.scope.storage == before.scope.storage)
        #expect(try authority(before) == authority(after))
    }

    @Test func verifiedAccountRestoresSameAuthorityOnlyAfterProof() async throws {
        let store = MemoryStore()
        let first = try await authenticated(store)
        let before = try await first.current()

        let second = try await restore(store)
        let awaitingProof = try await second.current()
        #expect(awaitingProof.scope.generation > before.scope.generation)
        #expect(awaitingProof.pageCacheAuthority == .unavailable)
        try await verify(second)
        let after = try await second.current()

        #expect(after.scope.generation > awaitingProof.scope.generation)
        #expect(after.scope.storage == before.scope.storage)
        #expect(try authority(before) == authority(after))
    }

    @Test func coldVerifiedProfileOffersOfflineAuthorityOnlyAfterConnectionLoss() async throws {
        let store = MemoryStore()
        let first = try await authenticated(store)
        let before = try await first.current()
        let verified = try authority(before)
        let second = try await restore(store)
        let awaiting = try await second.current()
        #expect(awaiting.pageCacheAuthority == .unavailable)
        let offline = AppError.transport(code: URLError.notConnectedToInternet.rawValue)
        await #expect(throws: offline) { try await second.verify(using: UnavailableVerifier(error: offline)) }
        let cached = try await second.current()
        #expect(cached.scope == awaiting.scope && cached.authentication == .needsVerification)
        #expect(cached.permitsNetwork == awaiting.permitsNetwork)
        #expect(cached.pageCacheAuthority == .offline(verified))

        let timedOut = AppError.transport(code: URLError.timedOut.rawValue)
        await #expect(throws: timedOut) { try await second.verify(using: UnavailableVerifier(error: timedOut)) }
        #expect(try await second.current().pageCacheAuthority == .unavailable)
        try await verify(second)
        #expect(try authority(await second.current()) == verified)
    }

    @Test func coldPreferredEHLeaseUsesStoredAuthorityAndCannotSendRequests() async throws {
        let store = MemoryStore()
        let first = try await authenticated(store)
        let initial = try await first.current().scope
        try await first.merge([
            SessionCookie(name: "ipb_member_id", value: "1", domain: "exhentai.org"),
            SessionCookie(name: "ipb_pass_hash", value: "fixture-password", domain: "exhentai.org"),
        ], scope: initial)
        try await verify(first)
        try await first.setPrefersEHDetails(true, scope: first.current().scope)
        try await first.selectBrowsingSite(.ex)
        let original = try await first.current()
        let expectedAuthority = try authority(original)
        let live = try #require(await first.preferredEHDetailsSession(origin: original.scope))
        #expect(try await live.current().pageCacheAuthority == .persistent(expectedAuthority))

        let restored = try await restore(store)
        let offline = AppError.transport(code: URLError.notConnectedToInternet.rawValue)
        await #expect(throws: offline) { try await restored.verify(using: UnavailableVerifier(error: offline)) }
        let active = try await restored.current()
        #expect(try await restored.preferredEHDetailsSession(origin: active.scope) == nil)
        let snapshot = try #require(await restored.preferredEHDetailsSession(origin: active.scope, allowsOfflinePages: true))
        let state = try await snapshot.current()
        #expect(state.scope.storage.site == .eh && state.scope.storage.accountID == active.scope.storage.accountID)
        #expect(state.pageCacheAuthority == .offline(expectedAuthority) && !state.permitsNetwork)
        let url = try #require(URL(string: "https://e-hentai.org/g/42/abcdef1234/"))
        await #expect(throws: AppError.authenticationRequired) {
            _ = try await snapshot.cookieHeader(url: url, scope: state.scope)
        }
        try await verify(restored)
        await #expect(throws: AppError.staleSession) { _ = try await snapshot.current() }
    }

    @Test func preferenceCookiesKeepAuthorityButCredentialReplacementDoesNot() async throws {
        let manager = try await authenticated(MemoryStore())
        let before = try await manager.current()
        let preference = try SessionCookie(name: "nw", value: "1", domain: "e-hentai.org")
        try await manager.merge([preference], scope: before.scope)
        #expect(try await manager.current().pageCacheAuthority == before.pageCacheAuthority)

        let replacement = try SessionCookie(name: "ipb_pass_hash", value: "fixture-replacement", domain: "e-hentai.org")
        try await manager.merge([replacement], scope: before.scope)
        #expect(try await manager.current().pageCacheAuthority == .unavailable)
        try await verify(manager)
        let after = try await manager.current()
        #expect(after.scope.storage == before.scope.storage)
        #expect(try authority(before) != authority(after))
    }

    @Test func expiryOnColdRestorePreventsReuseAfterRenewingSameCredential() async throws {
        let store = MemoryStore()
        let first = try await authenticated(store)
        let before = try await first.current()
        let archivedBytes = try store.load()
        var archive = try JSONDecoder().decode(SessionArchive.self, from: #require(archivedBytes))
        let expired = try SessionCookie(name: "ipb_pass_hash", value: "fixture-password",
                                        domain: "e-hentai.org", expires: .distantPast)
        archive.cookies.removeAll { $0.key == expired.key }
        archive.cookies.append(expired)
        try archive.prepareForSaving()
        try store.save(JSONEncoder().encode(archive))

        let second = try await restore(store)
        let unverified = try await second.current()
        #expect(unverified.pageCacheAuthority == .unavailable)
        try await second.merge(loginCookies(), scope: unverified.scope)
        try await verify(second)
        let after = try await second.current()
        #expect(after.scope.storage == before.scope.storage)
        #expect(try authority(before) != authority(after))
    }

    @Test(arguments: [SessionVerification.expired, .rejected, .unknown])
    func refusedProofRevokesAuthorityEvenIfTheCookieBytesReturnUnchanged(result: SessionVerification) async throws {
        let store = MemoryStore()
        let first = try await authenticated(store)
        let before = try await first.current()
        try await first.verify(using: Verifier(result: result))
        #expect(try await first.current().pageCacheAuthority == .unavailable)

        let restored = try await restore(store)
        try await verify(restored)
        let after = try await restored.current()
        #expect(after.scope.storage == before.scope.storage)
        #expect(try authority(before) != authority(after))
    }

    @Test func mismatchedOwnerProofCannotReuseOldAuthority() async throws {
        let store = MemoryStore()
        let manager = try await authenticated(store)
        let before = try await manager.current()
        await #expect(throws: ProfileError.self) {
            try await manager.verify(using: Verifier(result: .verifiedAccount(subject: "different-fixture-owner", ex: .verified)))
        }
        #expect(try await manager.current().pageCacheAuthority == .unavailable)

        let restored = try await restore(store)
        try await verify(restored)
        let after = try await restored.current()
        #expect(after.scope.storage == before.scope.storage)
        #expect(try authority(before) != authority(after))
    }

    @Test func logoutAndIdenticalSignInKeepAccountsIsolated() async throws {
        let manager = try await authenticated(MemoryStore())
        let before = try await manager.current()
        try await manager.logout()
        let guest = try await manager.current()
        #expect(guest.scope.storage.accountID == ProfileIdentity.guestAccount)
        #expect(try authority(guest) != authority(before))

        try await manager.merge(loginCookies(), scope: guest.scope)
        try await verify(manager)
        let after = try await manager.current()
        #expect(after.scope.storage == before.scope.storage)
        #expect(try authority(before) != authority(after))
    }

    @Test func siteSwitchKeepsAuthorityButSameSelectionSettingsChangeRevokesIt() async throws {
        let manager = try await authenticated(MemoryStore())
        let before = try await manager.current()
        try await manager.selectBrowsingSite(.ex)
        let onEX = try await manager.current()
        #expect(onEX.scope.generation > before.scope.generation)
        #expect(onEX.scope.storage.site == .ex)
        #expect(try authority(before) == authority(onEX))

        _ = try await manager.confirmSiteConfiguration("1", scope: onEX.scope, settingsChanged: false)
        let selected = try await manager.current()
        #expect(try authority(onEX) != authority(selected))
        _ = try await manager.confirmSiteConfiguration("1", scope: selected.scope, settingsChanged: false)
        #expect(try await manager.current().pageCacheAuthority == selected.pageCacheAuthority)

        _ = try await manager.confirmSiteConfiguration("1", scope: selected.scope, settingsChanged: true)
        let changed = try await manager.current()
        #expect(changed.scope.generation > selected.scope.generation)
        #expect(try authority(selected) != authority(changed))
    }

    @Test func losingEXAccessDoesNotReusePriorAuthorizedPages() async throws {
        let manager = try await authenticated(MemoryStore())
        try await manager.selectBrowsingSite(.ex)
        let before = try await manager.current()

        try await manager.verify(using: Verifier(result: .verifiedAccount(subject: subject, ex: .denied)))
        let after = try await manager.current()
        #expect(after.scope.storage.site == .eh)
        #expect(try authority(before) != authority(after))
        await #expect(throws: AppError.authenticationRequired) {
            try await manager.selectBrowsingSite(.ex)
        }
    }

    private func restore(_ store: MemoryStore) async throws -> SessionManager {
        let manager = SessionManager(store: store)
        try await manager.restore()
        return manager
    }

    private func authenticated(_ store: MemoryStore) async throws -> SessionManager {
        let manager = try await restore(store)
        let scope = try await manager.current().scope
        try await manager.merge(loginCookies(), scope: scope)
        try await verify(manager)
        return manager
    }

    private func loginCookies() throws -> [SessionCookie] {
        [
            try SessionCookie(name: "ipb_member_id", value: "1", domain: "e-hentai.org"),
            try SessionCookie(name: "ipb_pass_hash", value: "fixture-password", domain: "e-hentai.org"),
            try SessionCookie(name: "igneous", value: "fixture-ex", domain: "exhentai.org"),
        ]
    }

    private func verify(_ manager: SessionManager) async throws {
        try await manager.verify(using: Verifier(result: .verifiedAccount(subject: subject, ex: .verified)))
    }

    private func authority(_ state: SessionState) throws -> UUID {
        let approval: UUID? = if case .persistent(let value) = state.pageCacheAuthority { value } else { nil }
        return try #require(approval)
    }
}


private struct UnavailableVerifier: SessionVerifier {
    let error: AppError
    func verify(scope: SessionScope) async throws -> SessionVerification { throw error }
}
