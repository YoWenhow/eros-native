import Foundation
import ErosCore
import ErosNetworking

/// The website selection belongs to (account, site). Every operation still requires
/// the exact authenticated browsing generation that opened the page.
public actor SiteConfigurationService {
    private let manager: SessionManager
    private let policy = NetworkPolicy(allowSiteConfigurationWrite: true)
    private let makeTransport: @Sendable (any RequestCredentials) -> any HTTPTransport
    private var active: Set<StorageScope> = []
    private var unconfirmed: Set<StorageScope> = []

    public init(manager: SessionManager) {
        self.manager = manager
        makeTransport = { URLSessionTransport(policy: NetworkPolicy(allowSiteConfigurationWrite: true), credentials: $0) }
    }

    init(manager: SessionManager, makeTransport: @escaping @Sendable (any RequestCredentials) -> any HTTPTransport) {
        self.manager = manager
        self.makeTransport = makeTransport
    }

    public func load(scope: SessionScope) async throws -> SiteConfigurationPage {
        try await report(scope: scope, phase: "load") { try await loadPage(scope: scope) }
    }

    private func loadPage(scope: SessionScope) async throws -> (SiteConfigurationPage, AppOperationOutcome) {
        try begin(scope)
        defer { active.remove(scope.storage) }

        let saved = try await manager.siteConfigurationSelection(scope: scope)
        let form = try await effectiveForm(scope: scope, selectedID: saved)
        let page = try await publish(form, settingsChanged: unconfirmed.contains(scope.storage))
        let verified = unconfirmed.remove(scope.storage) != nil
        return (page, Self.readOutcome(verified: verified, requestedID: saved, page: page))
    }

    /// The isolated WebKit store can propose a selection. Only a fresh scoped
    /// form can confirm it for native browsing.
    public func refreshAfterWeb(scope: SessionScope, selectedID: String?) async throws -> SiteConfigurationPage {
        try await report(scope: scope, phase: "readWebSettings") {
            try await readWebSettings(scope: scope, selectedID: selectedID)
        }
    }

    private func readWebSettings(scope: SessionScope, selectedID: String?) async throws -> (SiteConfigurationPage, AppOperationOutcome) {
        try begin(scope)
        defer { active.remove(scope.storage) }

        let candidate = selectedID.flatMap { SiteConfigurationEndpoint.isProfileID($0) ? $0 : nil }
        let form = try await effectiveForm(scope: scope, selectedID: candidate)
        let page = try await publish(form, settingsChanged: true)
        let verified = unconfirmed.remove(scope.storage) != nil
        return (page, Self.readOutcome(verified: verified, requestedID: candidate, page: page))
    }

    private static func readOutcome(verified: Bool, requestedID: String?, page: SiteConfigurationPage) -> AppOperationOutcome {
        if verified { return .recovered(.init("SITE_CONFIGURATION_READBACK_VERIFIED")) }
        if let requestedID, requestedID != page.selected.id { return .recovered(.init("SITE_CONFIGURATION_DEFAULT_FALLBACK")) }
        return .succeeded
    }

    public func change(_ change: SiteConfigurationChange, page: SiteConfigurationPage) async throws -> SiteConfigurationPage {
        let phase: StaticString = switch change {
        case .select: "selectConfiguration"
        case .create: "createConfiguration"
        case .rename: "renameConfiguration"
        case .makeDefault: "setDefaultConfiguration"
        case .delete: "deleteConfiguration"
        case .save: "saveSettings"
        }
        return try await report(scope: page.scope, phase: phase, writesSettings: true) {
            try await performChange(change, page: page)
        }
    }

    private func performChange(_ change: SiteConfigurationChange, page: SiteConfigurationPage) async throws -> (SiteConfigurationPage, AppOperationOutcome) {
        let scope = page.scope
        try begin(scope)
        defer { active.remove(scope.storage) }
        guard !unconfirmed.contains(scope.storage) else { throw SiteConfigurationFailure.unconfirmed }

        let saved = try await manager.siteConfigurationSelection(scope: scope)
        let fresh = try await effectiveForm(scope: scope, selectedID: saved ?? page.selected.id)
        guard fresh.page.selected.id == page.selected.id else { throw SiteConfigurationFailure.staleForm }

        let mutation = try submission(for: change, page: page, fresh: fresh)
        guard let mutation else { return (try await publish(fresh, settingsChanged: false), .succeeded) }
        let request = try request(scope: scope, fields: mutation.fields)
        try Task.checkCancellation()
        // Mark the attempt before sending. A lost response never generates a second POST.
        unconfirmed.insert(scope.storage)
        let credentials = SiteConfigurationCredentials(manager: manager, scope: scope, selectedID: mutation.cookieID)
        let missingResponse: Bool
        do {
            _ = try await makeTransport(credentials).send(request: request)
            missingResponse = false
        } catch {
            missingResponse = true
        }

        do {
            try Task.checkCancellation()
            let actual = try await readback(mutation, before: fresh.page)
            let confirmed = try await publish(actual, settingsChanged: true)
            unconfirmed.remove(scope.storage)
            return (confirmed, missingResponse ? .recovered(.init("SITE_CONFIGURATION_READBACK_VERIFIED")) : .succeeded)
        } catch is CancellationError {
            throw CancellationError()
        } catch AppError.staleSession {
            throw AppError.staleSession
        } catch {
            throw SiteConfigurationFailure.unconfirmed
        }
    }

    private func report(scope: SessionScope, phase: StaticString, writesSettings: Bool = false,
                        operation: () async throws -> (SiteConfigurationPage, AppOperationOutcome)) async throws -> SiteConfigurationPage {
        let wasUnconfirmed = unconfirmed.contains(scope.storage)
        do {
            let (page, outcome) = try await operation()
            AppLog.shared.scheduleOperation(area: "siteSettings", phase: phase, outcome: outcome)
            return page
        } catch {
            let outcome: AppOperationOutcome = switch error {
            case SiteConfigurationFailure.challenge: .failed(.init("SITE_CONFIGURATION_CHALLENGE"))
            case SiteConfigurationFailure.unknownForm: .failed(.init("SITE_CONFIGURATION_FORM_UNKNOWN"))
            case SiteConfigurationFailure.staleForm: .failed(.init("SITE_CONFIGURATION_FORM_CHANGED"))
            case SiteConfigurationFailure.busy: .failed(.init("SITE_CONFIGURATION_BUSY"))
            case SiteConfigurationFailure.unconfirmed: .unknown(.init("SITE_CONFIGURATION_WRITE_UNCONFIRMED"))
            case _ where writesSettings && !wasUnconfirmed && unconfirmed.contains(scope.storage):
                .unknown(.init("SITE_CONFIGURATION_WRITE_UNCONFIRMED"))
            default: .profileEnded(with: error)
            }
            AppLog.shared.scheduleOperation(area: "siteSettings", phase: phase, outcome: outcome)
            throw error
        }
    }

    private func begin(_ scope: SessionScope) throws {
        try Task.checkCancellation()
        guard active.insert(scope.storage).inserted else { throw SiteConfigurationFailure.busy }
    }

    private func publish(_ form: ParsedSiteConfiguration, settingsChanged: Bool) async throws -> SiteConfigurationPage {
        let scope = try await manager.confirmSiteConfiguration(form.page.selected.id, scope: form.page.scope,
                                                               settingsChanged: settingsChanged)
        return form.page.at(scope)
    }

    private func effectiveForm(scope: SessionScope, selectedID: String?) async throws -> ParsedSiteConfiguration {
        let pulled = try await fetch(scope: scope, selectedID: selectedID)
        guard let selectedID, pulled.page.selected.id != selectedID else { return pulled }
        guard !pulled.page.profiles.contains(where: { $0.id == selectedID }) else {
            throw SiteConfigurationFailure.staleForm
        }
        let fallback = pulled.page.defaultID
        let defaults = pulled.page.selected.id == fallback ? pulled : try await fetch(scope: scope, selectedID: fallback)
        guard defaults.page.selected.id == defaults.page.defaultID else { throw SiteConfigurationFailure.staleForm }
        return defaults
    }

    private func fetch(scope: SessionScope, selectedID: String?) async throws -> ParsedSiteConfiguration {
        _ = try await manager.siteConfigurationSelection(scope: scope)
        let request = try request(scope: scope)
        let credentials = SiteConfigurationCredentials(manager: manager, scope: scope, selectedID: selectedID)
        let response = try await makeTransport(credentials).send(request: request)
        try Task.checkCancellation()
        _ = try await manager.siteConfigurationSelection(scope: scope)
        guard response.requestID == request.id, response.scope == scope else { throw AppError.staleSession }
        if response.finalURL == request.url, GallerySiteNotice.responseError(response) == .gallerySite(.browserChallenge) {
            throw SiteConfigurationFailure.challenge
        }
        do {
            try ResponseClassifier(policy: policy).validate(response, request: request, kind: .html, now: Date())
            return try SiteConfigurationParser.parse(response, scope: scope)
        } catch AppError.parseMismatch {
            throw SiteConfigurationFailure.unknownForm
        } catch AppError.unsupportedContent {
            throw SiteConfigurationFailure.unknownForm
        } catch let error as AppError {
            throw error
        } catch let error as SiteConfigurationFailure {
            throw error
        } catch {
            throw SiteConfigurationFailure.unknownForm
        }
    }

    private func request(scope: SessionScope, fields: [URLQueryItem]? = nil) throws -> HTTPRequest {
        let url = SiteConfigurationEndpoint.url(for: scope.storage.site)
        guard let fields else {
            return HTTPRequest(id: UUID(), scope: scope, url: url, method: .get, headers: ["Accept": "text/html"])
        }
        var components = URLComponents()
        components.queryItems = fields
        guard let encoded = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B") else {
            throw AppError.invalidInput
        }
        let request = HTTPRequest(id: UUID(), scope: scope, url: url, method: .post, headers: [
            "Accept": "text/html", "Content-Type": SiteConfigurationEndpoint.contentType, "Referer": url.absoluteString
        ], body: Data(encoded.utf8))
        try policy.validate(request)
        return request
    }

    private enum Expectation {
        case selected(String)
        case created(String)
        case renamed(String)
        case madeDefault
        case deleted
        case saved([String: [String]])
    }

    private struct Submission {
        let fields: [URLQueryItem]
        let cookieID: String
        let expectation: Expectation
    }

    private func submission(for change: SiteConfigurationChange, page: SiteConfigurationPage, fresh: ParsedSiteConfiguration) throws -> Submission? {
        let original = fresh.page.selected
        if case .save(let edits) = change {
            guard let form = fresh.settings, !edits.isEmpty else { throw AppError.invalidInput }
            let latest = form.fields.map(\.value)
            guard latest.count == page.fields.count,
                  zip(latest, page.fields).allSatisfy({ $0.hasSameCapability(as: $1) }) else {
                throw SiteConfigurationFailure.staleForm
            }
            let baseline = Dictionary(uniqueKeysWithValues: page.fields.map { ($0.id, $0.values) })
            let current = Dictionary(uniqueKeysWithValues: latest.map { ($0.id, $0.values) })
            guard edits.keys.allSatisfy({ baseline[$0] == current[$0] }) else {
                throw SiteConfigurationFailure.staleForm
            }
            let fields = try form.submission(edits: edits)
            return Submission(fields: fields, cookieID: original.id, expectation: .saved(edits))
        }

        guard fresh.page.canManage else { throw AppError.accessDenied }
        var fields = fresh.profileFields
        var cookieID = original.id
        let action: String
        let expectation: Expectation

        switch change {
        case .select(let id):
            guard fresh.page.profiles.contains(where: { $0.id == id && $0.canSelect }) else {
                throw SiteConfigurationFailure.staleForm
            }
            guard id != original.id else { return nil }
            action = ""
            fields.append(URLQueryItem(name: "profile_set", value: id))
            cookieID = id
            expectation = .selected(id)
        case .create(let name):
            let name = try profileName(name)
            action = "create"
            fields.append(URLQueryItem(name: "profile_name", value: name))
            expectation = .created(name)
        case .rename(let name):
            guard original.canSelect, original.name == page.selected.name else { throw SiteConfigurationFailure.staleForm }
            let name = try profileName(name)
            guard name != original.name else { return nil }
            action = "rename"
            fields += [URLQueryItem(name: "profile_name", value: name), URLQueryItem(name: "profile_set", value: original.id)]
            expectation = .renamed(name)
        case .makeDefault:
            guard original.canSelect else { throw AppError.accessDenied }
            guard original.id != fresh.page.defaultID else { return nil }
            action = "default"
            fields.append(URLQueryItem(name: "profile_set", value: original.id))
            expectation = .madeDefault
        case .delete:
            guard original.canSelect, original.id != fresh.page.defaultID else { throw AppError.accessDenied }
            guard original.name == page.selected.name else { throw SiteConfigurationFailure.staleForm }
            action = "delete"
            fields.append(URLQueryItem(name: "profile_set", value: original.id))
            expectation = .deleted
        case .save:
            throw AppError.invalidInput
        }
        fields.append(URLQueryItem(name: "profile_action", value: action))
        return Submission(fields: fields, cookieID: cookieID, expectation: expectation)
    }

    private func profileName(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 512,
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw AppError.invalidInput }
        return name
    }

    private func readback(_ mutation: Submission, before: SiteConfigurationPage) async throws -> ParsedSiteConfiguration {
        let scope = before.scope
        let currentID = before.selected.id
        let actual: ParsedSiteConfiguration
        let matches: Bool
        switch mutation.expectation {
        case .selected(let id):
            actual = try await fetch(scope: scope, selectedID: id)
            matches = actual.page.selected.id == id
        case .created(let name):
            let latest = try await fetch(scope: scope, selectedID: currentID)
            let known = Set(before.profiles.map(\.id))
            let added = latest.page.profiles.filter { !known.contains($0.id) && $0.name == name && $0.canSelect }
            guard added.count == 1, let id = added.first?.id else { throw SiteConfigurationFailure.unconfirmed }
            actual = latest.page.selected.id == id ? latest : try await fetch(scope: scope, selectedID: id)
            matches = actual.page.selected.id == id && actual.page.selected.name == name
        case .renamed(let name):
            actual = try await fetch(scope: scope, selectedID: currentID)
            matches = actual.page.selected.id == currentID && actual.page.selected.name == name
        case .madeDefault:
            actual = try await fetch(scope: scope, selectedID: currentID)
            matches = actual.page.selected.id == currentID && actual.page.defaultID == currentID
        case .deleted:
            actual = try await effectiveForm(scope: scope, selectedID: currentID)
            matches = actual.page.selected.id == actual.page.defaultID && !actual.page.profiles.contains { $0.id == currentID }
        case .saved(let edits):
            actual = try await fetch(scope: scope, selectedID: currentID)
            guard let form = actual.settings else { throw SiteConfigurationFailure.unconfirmed }
            // Disabled choices may be visible and selected without contributing to the submitted value.
            let read = Dictionary(uniqueKeysWithValues: form.fields.filter(\.value.canEdit).map { field in
                (field.value.id, field.indices.flatMap { form.controls[$0].values })
            })
            matches = actual.page.selected.id == currentID && edits.allSatisfy { id, expected in
                guard let values = read[id] else { return false }
                return values.map(SiteConfigurationForm.lineEndings).sorted() ==
                    expected.map(SiteConfigurationForm.lineEndings).sorted()
            }
        }
        guard matches else { throw SiteConfigurationFailure.unconfirmed }
        return actual
    }
}

/// A temporary selection can reach only the settings endpoint for the original session.
/// Other callers, archives and browser requests still see the confirmed selection.
private struct SiteConfigurationCredentials: RequestCredentials {
    let manager: SessionManager
    let scope: SessionScope
    let selectedID: String?

    private func check(_ url: URL, scope expected: SessionScope) async throws {
        guard expected == scope else { throw AppError.staleSession }
        guard url == SiteConfigurationEndpoint.url(for: scope.storage.site) else { throw AppError.accessDenied }
        _ = try await manager.siteConfigurationSelection(scope: scope)
        try Task.checkCancellation()
    }

    func authorize(_ request: HTTPRequest) async throws { try await check(request.url, scope: request.scope) }

    func register(id: UUID, scope expected: SessionScope, cancel: @escaping @Sendable () -> Void) async throws {
        guard expected == scope else { throw AppError.staleSession }
        _ = try await manager.siteConfigurationSelection(scope: scope)
        try await manager.register(id: id, scope: scope, cancel: cancel)
    }

    func unregister(id: UUID) async { await manager.unregister(id: id) }

    func cookieHeader(url: URL, scope: SessionScope) async throws -> String? {
        try await check(url, scope: scope)
        return try await manager.siteConfigurationCookieHeader(scope: scope, selectedID: selectedID)
    }

    func receive(headers: [String: String], url: URL, scope: SessionScope) async throws {
        try await check(url, scope: scope)
        try await manager.receive(headers: headers, url: url, scope: scope)
    }
}
