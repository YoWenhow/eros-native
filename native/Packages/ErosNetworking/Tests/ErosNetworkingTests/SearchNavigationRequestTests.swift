import Foundation
import Testing
import ErosCore
@testable import ErosNetworking

struct SearchNavigationRequestTests {
    @Test(arguments: [Site.eh, .ex])
    func dateAndOffsetUseExactlyOneParameterAndKeepTheQuery(_ site: Site) throws {
        let builder = EndpointBuilder()
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: site), generation: 1)
        let anchorScope = RequestContext(scope: scope, queryID: UUID())
        let context = RequestContext(scope: scope, queryID: UUID())
        let host = builder.policy.parsing.host(for: site)
        let query = try GalleryQuery(terms: "title:\"星 + 海\"", excludedCategories: ["Misc"], filters: SearchFilters(requireTorrent: true))
        let leapDay = GallerySearchPosition(target: .date(year: 2024, month: 2, day: 29), direction: .older)
        let monthEnd = GallerySearchPosition(target: .date(year: 2025, month: 4, day: 30), direction: .newer)
        for (position, day) in [(leapDay, "2024-02-29"), (monthEnd, "2025-04-30")] {
            let request = try builder.list(GalleryListRequest(query: query, context: context, position: position))
            let values = try queryItems(request.url)
            #expect(values["seek"] == day)
            #expect(values["jump"] == nil)
            #expect(values[position.direction.rawValue] == "")
            #expect(values["f_search"] == query.terms)
            #expect(values["f_cats"] == "1")
            #expect(values["f_sto"] == "on")
            #expect(request.url.host == host)
            #expect(request.url.absoluteString.contains("%2B"))
        }
        for direction in GallerySearchPosition.Direction.allCases {
            let name = direction.rawValue
            let cursor = try PageCursor(context: anchorScope, opaque: SensitiveText("url-v1:https://\(host)/?f_cats=1&\(name)=125-3"))
            for unit in GallerySearchPosition.Unit.allCases {
                let offset = GallerySearchPosition(target: .offset(2, unit), direction: direction, anchor: cursor)
                let result = try builder.list(GalleryListRequest(query: query, context: context, position: offset))
                let values = try queryItems(result.url)
                #expect(values["jump"] == "2" + unit.rawValue)
                #expect(values["seek"] == nil)
                #expect(values[name] == "125-3")
                #expect(values[direction == .older ? "prev" : "next"] == nil)
            }
        }
        let next = try PageCursor(context: context, opaque: SensitiveText("url-v1:https://\(host)/?f_search=title%3A%22a%2Bb%22&next=124"))
        let continuation = try builder.list(GalleryListRequest(query: query, context: context, cursor: next))
        #expect(try queryItems(continuation.url)["next"] == "124")
        #expect(try queryItems(continuation.url)["f_search"] == "title:\"a+b\"")
        #expect(try queryItems(continuation.url)["jump"] == nil)
    }

    @Test func rejectsMissingWrongAndForeignAnchors() throws {
        let builder = EndpointBuilder()
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 2)
        let context = RequestContext(scope: scope, queryID: UUID())
        let previousGeneration = RequestContext(scope: SessionScope(storage: scope.storage, generation: 1), queryID: UUID())
        let cursor = try PageCursor(context: context, opaque: SensitiveText("url-v1:https://e-hentai.org/?prev=123"))
        let oldCursor = PageCursor(context: previousGeneration, opaque: cursor.opaque)
        let target = GallerySearchPosition.Target.offset(2, .months)
        #expect(throws: AppError.scopeMismatch) {
            try GalleryListRequest(query: GalleryQuery(), context: context,
                position: GallerySearchPosition(target: target, direction: .newer, anchor: oldCursor))
        }
        #expect(throws: AppError.parseMismatch) {
            try builder.list(GalleryListRequest(query: GalleryQuery(), context: context,
                position: GallerySearchPosition(target: target, direction: .older, anchor: cursor)))
        }
        for target in [GallerySearchPosition.Target.offset(0, .days), .offset(Int.max, .years), .date(year: 2025, month: 2, day: 29)] {
            #expect(throws: AppError.invalidInput) {
                try builder.list(GalleryListRequest(query: GalleryQuery(), context: context,
                    position: GallerySearchPosition(target: target, direction: .newer, anchor: cursor)))
            }
        }
        #expect(throws: AppError.invalidInput) {
            try builder.list(GalleryListRequest(query: GalleryQuery(), context: context,
                position: GallerySearchPosition(target: target, direction: .newer)))
        }
    }

    @Test(arguments: [Site.eh, .ex])
    func imageUploadAndReadStayInTheirExactScope(_ site: Site) throws {
        let policy = NetworkPolicy(allowImageSearchUpload: true)
        let builder = EndpointBuilder(policy: policy)
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: site), generation: 1)
        let context = RequestContext(scope: scope, queryID: UUID())
        let host = policy.parsing.host(for: site)
        let bytes = Data([0xff, 0xd8, 0xff, 0x11, 0x21, 0xff, 0xd9])
        let upload = try builder.imageSearchUpload(ImageSearchUpload(bytes: bytes), scope: scope)
        #expect(upload.url.host == (site == .eh ? "upload.e-hentai.org" : "upld.exhentai.org"))
        #expect(upload.url.path == "/image_lookup.php")
        #expect(upload.method == .post)
        let body = try #require(upload.body)
        #expect(body.range(of: bytes) != nil)
        for field in ["name=\"sfile\"; filename=\"search.jpg\"", "name=\"fs_similar\"", "name=\"f_sfile\""] {
            #expect(body.range(of: Data(field.utf8)) != nil)
        }
        #expect(throws: AppError.accessDenied) { try NetworkPolicy().validate(upload) }
        let other = SessionScope(storage: StorageScope(accountID: scope.storage.accountID, site: site == .eh ? .ex : .eh), generation: 1)
        #expect(throws: AppError.accessDenied) { try policy.validate(upload.url, scope: other) }
        let retiredEHUpload = URL(string: "https://upld.e-hentai.org/image_lookup.php")!
        #expect(throws: AppError.accessDenied) { try policy.validate(retiredEHUpload, scope: scope) }
        let hash = String(repeating: "0", count: 40) + ";" + String(repeating: "a", count: 40)
        let redirect = "https://\(host)/?f_shash=\(hash)&fs_from=search.jpg&fs_similar=on"
        let response = try HTTPResponse(requestID: upload.id, scope: scope, status: 302, headers: ["Location": redirect],
            body: Data(), finalURL: upload.url)
        try ResponseClassifier(policy: policy).validate(response, request: upload, kind: .imageSearchRedirect, now: Date())
        let image = try builder.imageSearchResult(response, scope: scope)
        let position = GallerySearchPosition(target: .date(year: 2024, month: 12, day: 31), direction: .older)
        let query = GalleryQuery(excludedCategories: ["Misc"])
        let located = try EndpointBuilder().list(GalleryListRequest(query: query, context: context, position: position, imageSearch: image))
        #expect(located.method == .get)
        #expect(located.body == nil)
        #expect(try queryItems(located.url) == [
            "f_shash": hash, "fs_from": "search.jpg", "fs_similar": "on", "inline_set": "dm_l",
            "f_cats": "1", "seek": "2024-12-31", "next": "",
        ])
        // Some position links omit file-search fields; the request carries the original upload context.
        let cursor = try PageCursor(context: context, opaque: SensitiveText("url-v1:https://\(host)/?next=42"))
        let next = try EndpointBuilder().list(GalleryListRequest(query: query, context: context, cursor: cursor, imageSearch: image))
        #expect(try queryItems(next.url)["f_shash"] == hash)
        #expect(try queryItems(next.url)["next"] == "42")
        #expect(try queryItems(next.url)["seek"] == nil)
        let replacement = try PageCursor(context: context, opaque: SensitiveText("url-v1:https://\(host)/?next=42&act=logout"))
        #expect(throws: AppError.parseMismatch) {
            try EndpointBuilder().list(GalleryListRequest(query: query, context: context, cursor: replacement, imageSearch: image))
        }
        let invalid = try HTTPResponse(requestID: upload.id, scope: scope, status: 302,
            headers: ["Location": "https://example.test/?f_shash=\(hash)"], body: Data(), finalURL: upload.url)
        #expect(throws: AppError.accessDenied) { try builder.imageSearchResult(invalid, scope: scope) }
    }

    @Test(arguments: [Site.eh, .ex])
    func imageResultRedirectOnlyConsumesTheDisplayParameter(_ site: Site) throws {
        let policy = NetworkPolicy()
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: site), generation: 1)
        let host = policy.parsing.host(for: site)
        let hash = String(repeating: "a", count: 40)
        let path = "https://\(host)/?f_shash=\(hash)&fs_from=search.jpg&next=42"
        let source = try #require(URL(string: path + "&inline_set=dm_l"))
        let canonical = try #require(URL(string: path))
        #expect(ImageSearchEndpoint.isCanonicalResultRedirect(from: source, to: canonical, scope: scope, policy: policy))
        #expect(!ImageSearchEndpoint.isCanonicalResultRedirect(from: canonical, to: canonical, scope: scope, policy: policy))
        for changed in [path + "&act=logout", path + "&next=7",
                        path.replacingOccurrences(of: "search.jpg", with: "other.jpg"),
                        path.replacingOccurrences(of: hash, with: String(repeating: "b", count: 40)),
                        path.replacingOccurrences(of: host, with: "example.test"),
                        "https://\(host)/?f_shash=\(hash)&fs_from=search.jpg"] {
            let target = try #require(URL(string: changed))
            #expect(!ImageSearchEndpoint.isCanonicalResultRedirect(from: source, to: target, scope: scope, policy: policy))
        }
    }

    @Test(arguments: [ImageSearchUpload.Format.jpeg, .png])
    func galleryImageKeepsItsBytesAndTheSitesSimilarityForm(_ format: ImageSearchUpload.Format) throws {
        let policy = NetworkPolicy(allowImageSearchUpload: true)
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let signature: [UInt8] = format == .jpeg
            ? [0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]
            : [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
        let bytes = Data(signature + [0x00, 0xff, 0x0d, 0x0a, 0x2d])
        let upload = try EndpointBuilder(policy: policy).imageSearchUpload(ImageSearchUpload(bytes: bytes), scope: scope)
        let body = try #require(upload.body)
        let contentType = try #require(upload.headers["Content-Type"])
        let boundary = try #require(contentType.split(separator: "=").last)
        let header = Data(("--\(boundary)\r\n" +
            "Content-Disposition: form-data; name=\"sfile\"; filename=\"search.\(format.fileExtension)\"\r\n" +
            "Content-Type: image/\(format.rawValue)\r\n\r\n").utf8)
        let controls = Data(("\r\n--\(boundary)\r\n" +
            "Content-Disposition: form-data; name=\"f_sfile\"\r\n\r\nFile Search\r\n--\(boundary)\r\n" +
            "Content-Disposition: form-data; name=\"fs_similar\"\r\n\r\non\r\n--\(boundary)--\r\n").utf8)
        #expect(body == header + bytes + controls)
        try policy.validate(upload)
    }

    @Test func webPCarriesOriginalBytesInTheVerifiedMultipartRequest() throws {
        let policy = NetworkPolicy(allowImageSearchUpload: true)
        let builder = EndpointBuilder(policy: policy)
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let size: [UInt8] = [8, 0, 0, 0]
        let data = Data(Array("RIFF".utf8) + size + Array("WEBPVP8 ".utf8))
        let request = try builder.imageSearchUpload(ImageSearchUpload(bytes: data), scope: scope)
        let body = try #require(request.body)
        #expect(body.range(of: Data("filename=\"search.webp\"\r\nContent-Type: image/webp\r\n\r\n".utf8) + data) != nil)
        try policy.validate(request)
        let unrelatedContainer = Data(Array("RIFF".utf8) + size + Array("WAVEfmt ".utf8))
        #expect(throws: ImageSearchError.unsupportedFormat) {
            try ImageSearchUpload(bytes: unrelatedContainer)
        }
    }

    private func queryItems(_ url: URL) throws -> [String: String] {
        let values = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(Set(values.map(\.name)).count == values.count)
        return Dictionary(values.compactMap { item in item.value.map { (item.name, $0) } },
            uniquingKeysWith: { first, _ in first })
    }
}
