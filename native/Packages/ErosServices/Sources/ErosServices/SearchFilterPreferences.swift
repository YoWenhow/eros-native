import Foundation
import ErosCore

@MainActor public final class SearchFilterPreferences {
    public enum Domain { case search, library }

    private let defaults: UserDefaults
    private let domain: Domain

    public init(defaults: UserDefaults = .standard, domain: Domain = .search) {
        self.defaults = defaults
        self.domain = domain
    }

    private func sharedKey(_ account: AccountID) -> String {
        let prefix = switch domain {
        case .search: "native.search.filters.v2."
        case .library: "native.library.filters.v1."
        }
        return prefix + account.value.uuidString
    }
    private func legacyKey(_ scope: StorageScope) -> String {
        "native.search.filters.v1." + scope.accountID.value.uuidString + "." + scope.site.rawValue
    }
    public func load(scope: StorageScope) throws -> SearchFilterSelection {
        let shared = sharedKey(scope.accountID)
        if let data = defaults.data(forKey: shared) {
            return try JSONDecoder().decode(SearchFilterSelection.self, from: data)
        }
        guard domain == .search else {
            if defaults.object(forKey: shared) != nil { throw AppError.parseMismatch }
            return SearchFilterSelection()
        }
        let otherSite: Site = scope.site == .eh ? .ex : .eh
        let other = StorageScope(accountID: scope.accountID, site: otherSite)
        var malformed = false
        for candidate in [scope, other] {
            guard let data = defaults.data(forKey: legacyKey(candidate)) else { continue }
            if let value = try? JSONDecoder().decode(SearchFilterSelection.self, from: data) {
                defaults.set(data, forKey: shared)
                return value
            }
            malformed = true
        }
        if malformed { throw AppError.parseMismatch }
        return SearchFilterSelection()
    }
    public func save(_ selection: SearchFilterSelection, scope: StorageScope) throws {
        defaults.set(try JSONEncoder().encode(selection), forKey: sharedKey(scope.accountID))
    }
}
