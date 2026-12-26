import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import ErosNetworking

final class ApplicationReleaseClientTests: XCTestCase, @unchecked Sendable {
    func testNumericalBuildAcrossShortVersionsAndWithinPointForty() throws {
        let firstPointForty = try response(build: "301", name: "0.40 (Build301)")
        XCTAssertEqual(try ApplicationReleaseClient.compare(firstPointForty, installedBuild: 300),
                       .updateAvailable(build: 301, page: releasePage(301)))
        let nextPointForty = try response(build: "302", name: "0.40 (Build302)")
        XCTAssertEqual(try ApplicationReleaseClient.compare(nextPointForty, installedBuild: 301),
                       .updateAvailable(build: 302, page: releasePage(302)))
        XCTAssertEqual(try ApplicationReleaseClient.compare(nextPointForty, installedBuild: 302), .current)
        XCTAssertEqual(try ApplicationReleaseClient.compare(nextPointForty, installedBuild: 1000), .installedBuildIsNewer)
        XCTAssertEqual(try ApplicationReleaseClient.compare(response(build: "1000"), installedBuild: 999),
                       .updateAvailable(build: 1000, page: releasePage(1000)))
    }

    func testPreReleaseAndDraftNeverOfferAnUpdate() throws {
        for release in [try response(prerelease: true), try response(draft: true)] {
            assertError(.noOfficialRelease, response: release)
        }
        let noRelease = PublicDataResponse(status: 404, headers: [:], body: Data(), url: ApplicationReleaseClient.endpoint)
        assertError(.noOfficialRelease, response: noRelease)
    }

    func testMalformedTagsAndUnsafeReleasePageAreRejected() throws {
        for build in ["", "+303", "303x", "3.03", " 303", "３０３", String(repeating: "9", count: 40)] {
            assertError(.invalidRelease, response: try response(build: build))
        }
        let canonical = releasePage(303).absoluteString
        let invalidURLs = [
            "http://github.com/YoWenhow/eros-native/releases/tag/build303",
            "https://evil.invalid/YoWenhow/eros-native/releases/tag/build303",
            "https://user@github.com/YoWenhow/eros-native/releases/tag/build303",
            "https://github.com:443/YoWenhow/eros-native/releases/tag/build303",
            "https://github.com/someoneelse/eros-native/releases/tag/build303",
            "https://github.com/YoWenhow/eros-native/releases/tag/build300",
            "https://github.com/YoWenhow/eros-native/releases/download/build303/release.ipa",
            canonical + "?redirect=example",
            canonical + "#download"
        ]
        for page in invalidURLs { assertError(.invalidRelease, response: try response(page: page)) }
        assertError(.invalidRelease, response: PublicDataResponse(status: 200, headers: [:],
            body: Data("{}".utf8), url: ApplicationReleaseClient.endpoint))
    }

    func testUnexpectedEndpointAndRateLimitedResponsesAreDistinguished() throws {
        for (status, headers, error) in [
            (302, ["Location": ApplicationReleaseClient.endpoint.absoluteString], ApplicationReleaseCheckError.unexpectedRedirect),
            (403, ["X-RateLimit-Remaining": "0"], .rateLimited),
            (403, ["Retry-After": "5"], .rateLimited),
            (429, [:], .rateLimited),
            (403, [:], .httpStatus(403)),
            (503, [:], .httpStatus(503))
        ] {
            assertError(error, response: PublicDataResponse(status: status, headers: headers,
                body: Data(), url: ApplicationReleaseClient.endpoint))
        }
        assertError(.unexpectedRedirect, response: PublicDataResponse(status: 200, headers: [:],
            body: Data(), url: URL(string: "https://api.github.com/repos/other/other/releases/latest")!))
    }

    func testVerifiedRepositoryIDAndExactReleaseURLsAcrossRename() throws {
        XCTAssertEqual(ApplicationReleaseClient.repository.absoluteString, "https://github.com/YoWenhow/Ehako")
        XCTAssertEqual(ApplicationReleaseClient.endpoint.absoluteString, "https://api.github.com/repositories/1450887509/releases/latest")
        for name in ["Ehako", "eros-native"] {
            let page = "https://github.com/YoWenhow/" + name + "/releases/tag/build398"
            let result = try ApplicationReleaseClient.compare(response(build: "398", page: page), installedBuild: 397)
            XCTAssertEqual(result, .updateAvailable(build: 398, page: try XCTUnwrap(URL(string: page))))
            for invalid in [page + "?next=other", page + "#other", page.replacingOccurrences(of: "YoWenhow", with: "other"),
                            page.replacingOccurrences(of: "/tag/build398", with: "/tag/build399")] {
                assertError(.invalidRelease, response: try response(build: "398", page: invalid))
            }
        }
        assertError(.invalidRelease, response: try response(build: "0398"))
        assertError(.unexpectedRedirect, response: PublicDataResponse(status: 301, headers: ["Location": "https://api.github.com/repos/YoWenhow/Ehako/releases/latest"], body: Data(), url: ApplicationReleaseClient.endpoint))
    }

    func testGETUsesOnlyOfficialEndpointAndNoInheritedCredentials() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ApplicationReleaseSuccessProtocol.self]
        configuration.httpAdditionalHeaders = ["Cookie": "fixture-cookie", "Authorization": "fixture-token"]
        let client = ApplicationReleaseClient(configuration: configuration)
        let result = try await client.check(installedBuild: "302")
        XCTAssertEqual(result, .updateAvailable(build: 303, page: releasePage(303)))
    }

    func testResponseRedirectIsRejectedByTheRealTransport() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ApplicationReleaseRedirectProtocol.self]
        let client = ApplicationReleaseClient(configuration: configuration)
        await assertCheckError(.unexpectedRedirect) { try await client.check(installedBuild: "301") }
    }

    func testOfflineAndInvalidInstalledBuildHaveDifferentOutcomes() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ApplicationReleaseOfflineProtocol.self]
        let client = ApplicationReleaseClient(configuration: configuration)
        for invalid in [nil, "", "+301", "301.0", "invalid"] {
            await assertCheckError(.invalidInstalledBuild) { try await client.check(installedBuild: invalid) }
        }
        await assertCheckError(.offline) { try await client.check(installedBuild: "301") }
    }

    private func releasePage(_ build: Int) -> URL {
        ApplicationReleaseClient.repository.appending(path: "releases/tag/build\(build)")
    }

    private func response(build: String = "303", name: String = "0.40", page: String? = nil,
                          draft: Bool = false, prerelease: Bool = false) throws -> PublicDataResponse {
        let data = try JSONSerialization.data(withJSONObject: [
            "name": name, "tag_name": "build" + build, "draft": draft, "prerelease": prerelease,
            "html_url": page ?? ApplicationReleaseClient.repository.absoluteString + "/releases/tag/build" + build
        ])
        return PublicDataResponse(status: 200, headers: [:], body: data, url: ApplicationReleaseClient.endpoint)
    }

    private func assertError(_ expected: ApplicationReleaseCheckError, response: PublicDataResponse) {
        XCTAssertThrowsError(try ApplicationReleaseClient.compare(response, installedBuild: 300)) {
            XCTAssertEqual($0 as? ApplicationReleaseCheckError, expected)
        }
    }

    private func assertCheckError(_ expected: ApplicationReleaseCheckError,
                                  check: () async throws -> ApplicationReleaseComparison) async {
        do {
            _ = try await check()
            XCTFail("Expected \(expected)")
        } catch {
            XCTAssertEqual(error as? ApplicationReleaseCheckError, expected)
        }
    }
}

private class ApplicationReleaseFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
}

private final class ApplicationReleaseSuccessProtocol: ApplicationReleaseFixtureProtocol {
    override func startLoading() {
        XCTAssertEqual(request.url, ApplicationReleaseClient.endpoint)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let response = HTTPURLResponse(url: ApplicationReleaseClient.endpoint, statusCode: 200,
                                       httpVersion: nil, headerFields: [:])!
        let body = """
           {"tag_name":"build303","html_url":"https://github.com/YoWenhow/Ehako/releases/tag/build303",
            "draft":false,"prerelease":false,"name":"0.40 (Build303)"}
           """
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class ApplicationReleaseOfflineProtocol: ApplicationReleaseFixtureProtocol {
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
}

private final class ApplicationReleaseRedirectProtocol: ApplicationReleaseFixtureProtocol {
    override func startLoading() {
        XCTAssertEqual(request.url, ApplicationReleaseClient.endpoint)
        let response = HTTPURLResponse(url: ApplicationReleaseClient.endpoint, statusCode: 302,
            httpVersion: nil, headerFields: ["Location": "https://example.invalid/other"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}
