import Foundation
import XCTest
import ErosCore
import ErosNetworking
@testable import ErosSession

extension SessionTests {
    func testImageSearchOnlySendsApplicableLoginCookiesToTheExactUploadAddress() async throws {
        let manager = try await make()
        let guest = try await manager.current()
        let setup = [
            try SessionCookie(name: "ipb_pass_hash", value: "synthetic-domain", domain: "e-hentai.org", hostOnly: false),
            try SessionCookie(name: "ipb_member_id", value: "synthetic-host", domain: "e-hentai.org"),
            try SessionCookie(name: "theme", value: "synthetic-preference", domain: "e-hentai.org", hostOnly: false),
            try SessionCookie(name: "igneous", value: "synthetic-other-site", domain: "exhentai.org", hostOnly: false),
        ]
        try await manager.merge(setup, scope: guest.scope)
        try await manager.verify(using: Verifier(result: .authenticated(subject: "synthetic-member")))
        let scope = try await manager.current().scope
        let upload = try await manager.cookieHeader(url: ImageSearchEndpoint.uploadURL(for: .eh), scope: scope)
        XCTAssertEqual(upload, "ipb_pass_hash=synthetic-domain")
        for url in [ImageSearchEndpoint.uploadURL(for: .ex),
                    URL(string: "https://upld.e-hentai.org/image_lookup.php")!,
                    URL(string: "https://upload.e-hentai.org/image_lookup.php?extra=1")!,
                    URL(string: "https://upload.e-hentai.org/other")!] {
            let header = try await manager.cookieHeader(url: url, scope: scope)
            XCTAssertNil(header)
        }
    }

    func testCrossSiteReadAllowsSearchPositionOnlyAtTheSearchRoot() {
        XCTAssertTrue(SiteReadTransport.allows(URL(string: "https://exhentai.org/?seek=2024-02-29&next=")!))
        XCTAssertTrue(SiteReadTransport.allows(URL(string: "https://exhentai.org/?jump=2w&prev=42")!))
        XCTAssertFalse(SiteReadTransport.allows(URL(string: "https://exhentai.org/g/42/0123456789/?seek=2024-02-29")!))
        XCTAssertFalse(SiteReadTransport.allows(ImageSearchEndpoint.uploadURL(for: .ex)))
    }
}
