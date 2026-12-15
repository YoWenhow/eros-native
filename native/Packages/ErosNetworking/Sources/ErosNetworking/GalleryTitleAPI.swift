import Foundation
import ErosCore

/// The site's read-only gdata request, scoped to the originating site.
public enum GalleryTitleAPI {
    public static let batchSize = 25

    static func endpoint(for scope: SessionScope, parsing: ParsingPolicy) -> URL {
        let host = scope.storage.site == .eh ? "api.e-hentai.org" : parsing.host(for: .ex)
        return URL(string: "https://" + host + "/api.php")!
    }

    private struct Payload: Codable {
        let method: String
        let gidlist: [GalleryIdentifier]
        let namespace: Int?

        struct GalleryIdentifier: Codable {
            let id: Int64
            let token: String

            init(_ reference: GalleryReference) {
                id = reference.key.galleryID.value
                token = reference.token.value
            }

            init(from decoder: any Decoder) throws {
                var tuple = try decoder.unkeyedContainer()
                id = try tuple.decode(Int64.self)
                token = try tuple.decode(String.self)
                guard tuple.isAtEnd else { throw AppError.invalidInput }
            }

            func encode(to encoder: any Encoder) throws {
                var tuple = encoder.unkeyedContainer()
                try tuple.encode(id)
                try tuple.encode(token)
            }
        }
    }

    static func usesTitleMethod(_ request: HTTPRequest) -> Bool {
        guard let body = request.body,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        return object["method"] as? String == "gdata"
    }

    static func validate(_ request: HTTPRequest) throws {
        guard request.method == .post, let body = request.body, body.count <= 4096,
              request.headers.first(where: { $0.key.lowercased() == "content-type" })?.value == "application/json",
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              Set(object.keys).subtracting(["namespace"]) == ["method", "gidlist"],
              let payload = try? JSONDecoder().decode(Payload.self, from: body),
              !object.keys.contains("namespace") || payload.namespace == 1,
              payload.method == "gdata", (1...batchSize).contains(payload.gidlist.count),
              payload.gidlist.allSatisfy({ entry in
                  entry.id > 0 && entry.token.range(of: #"^[A-Za-z0-9_-]{1,128}$"#, options: .regularExpression) != nil
              }) else { throw AppError.accessDenied }
    }

    public static func load(_ references: [GalleryReference], scope: SessionScope,
                            client: HTTPClient) async throws -> [GalleryReference: GallerySourceTitles] {
        let reply = try await fetch(references, scope: scope, client: client, namespace: nil)
        return try GalleryTitleMetadataParser.parse(reply.body, requested: references)
    }

    public static func loadPageMetadata(_ references: [GalleryReference], scope: SessionScope,
                                        client: HTTPClient, includeTitles: Bool, includeTags: Bool,
                                        observe: (@Sendable (HTTPResponse, URL) -> Void)? = nil) async throws
        -> (titles: [GalleryReference: GallerySourceTitles], unavailable: Set<GalleryReference>,
            tags: [GalleryReference: [TagGroup]]) {
        let reply = try await fetch(references, scope: scope, client: client,
                                    namespace: includeTags ? 1 : nil, retryRateLimits: false)
        observe?(reply, endpoint(for: scope, parsing: client.classifier.policy.parsing))
        let result = includeTitles ? try GalleryTitleMetadataParser.pageTitles(reply.body, requested: references) : (titles: [:], unavailable: [])
        let tags = includeTags ? try GalleryTitleMetadataParser.completeTags(reply.body, requested: references) : [:]
        return (result.titles, result.unavailable, tags)
    }

    public static func unavailableSummary(_ reference: GalleryReference, scope: SessionScope,
                                          client: HTTPClient) async throws -> GallerySummary? {
        let reply = try await fetch([reference], scope: scope, client: client, namespace: 1)
        return try GalleryTitleMetadataParser.unavailableSummary(reply.body, requested: reference,
            baseURL: reply.finalURL, policy: client.classifier.policy.parsing)
    }

    private static func fetch(_ references: [GalleryReference], scope: SessionScope, client: HTTPClient,
                              namespace: Int?, retryRateLimits: Bool = true) async throws -> HTTPResponse {
        let policy = client.classifier.policy
        guard policy.allowGalleryTitleReads else { throw AppError.accessDenied }
        for reference in references { try reference.validate(scope: scope) }
        let payload = Payload(method: "gdata", gidlist: references.map(Payload.GalleryIdentifier.init), namespace: namespace)
        let request = HTTPRequest(id: UUID(), scope: scope, url: endpoint(for: scope, parsing: policy.parsing),
            method: .post, headers: ["Accept": "application/json", "Content-Type": "application/json"],
            body: try JSONEncoder().encode(payload))
        return try await client.send(request, expecting: .galleryTitlesJSON, retryRateLimits: retryRateLimits)
    }
}
