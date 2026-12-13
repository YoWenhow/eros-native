import ErosCore
import ErosNetworking
import Foundation
import Testing

@Suite struct UploaderQueryTests {
    @Test(arguments: ["Alice Smith", "测试 サンプル 한글", "A&B #1", "Name+Part"])
    func oneQuotedTermSurvivesNormalRequestConstruction(_ name: String) throws {
        let terms = try #require(UploaderSearch.terms(for: name))
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let context = RequestContext(scope: scope, queryID: UUID())
        let wire = try EndpointBuilder().list(GalleryListRequest(query: GalleryQuery(terms: terms), context: context))
        let parts = try #require(URLComponents(url: wire.url, resolvingAgainstBaseURL: false))
        #expect(parts.fragment == nil)
        #expect(parts.queryItems?.filter { $0.name == "f_search" }.map(\.value) == ["uploader:\"\(name)\""])
    }

    @Test(arguments: ["", " ", "A\" B", "A*", "A%", "A\nB"])
    func ambiguousNamesNeverProduceAQuery(_ name: String) {
        #expect(UploaderSearch.terms(for: name) == nil)
    }
}
