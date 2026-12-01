import Foundation
import Testing
import ErosCore
@testable import ErosNetworking

@Suite struct SiteConfigurationPolicyTests {
    @Test func profileWritesRequireTheExactSiteAndDedicatedPermission() throws {
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let eh = SiteConfigurationEndpoint.url(for: .eh)
        let allowed = NetworkPolicy(allowSiteConfigurationWrite: true)
        let request = HTTPRequest(id: UUID(), scope: scope, url: eh, method: .post,
            headers: ["Content-Type": SiteConfigurationEndpoint.contentType], body: Data("profile_action=&profile_set=1".utf8))
        try allowed.validate(request)
        #expect(throws: AppError.accessDenied) { try NetworkPolicy().validate(request) }
        for url in [URL(string: eh.absoluteString + "?profile_set=1")!, SiteConfigurationEndpoint.url(for: .ex)] {
            let request = HTTPRequest(id: request.id, scope: scope, url: url, method: .post,
                                      headers: request.headers, body: request.body)
            #expect(throws: AppError.accessDenied) { try allowed.validate(request) }
        }
        let read = HTTPRequest(id: UUID(), scope: scope, url: eh, method: .get)
        try NetworkPolicy().validate(read)
    }
}
