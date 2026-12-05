import Foundation
import SwiftSoup

public enum GalleryTitleMetadataParser {
    private struct Response: Decodable {
        struct Entry: Decodable {
            let gid: Int64
            let token: String?
            let title: String?
            let japaneseTitle: String?
            let error: String?

            private enum CodingKeys: String, CodingKey {
                case gid, token, title, error
                case japaneseTitle = "title_jpn"
            }
        }
        let gmetadata: [Entry]
    }

    public static func parse(_ body: Data, requested: [GalleryReference]) throws -> [GalleryReference: GallerySourceTitles] {
        try pageTitles(body, requested: requested).titles
    }

    public static func pageTitles(_ body: Data, requested: [GalleryReference]) throws
        -> (titles: [GalleryReference: GallerySourceTitles], unavailable: Set<GalleryReference>) {
        let response = try JSONDecoder().decode(Response.self, from: body)
        let byID = Dictionary(grouping: Set(requested), by: { $0.key.galleryID.value })
        var titles: [GalleryReference: GallerySourceTitles] = [:]
        var unavailable = Set<GalleryReference>()
        for entry in response.gmetadata {
            if entry.error == "Key missing, or incorrect key provided.",
               let candidates = byID[entry.gid], candidates.count == 1, let reference = candidates.first,
               entry.token == nil || entry.token == reference.token.value {
                unavailable.insert(reference)
            }
            guard entry.error == nil, let token = entry.token,
                  let reference = byID[entry.gid]?.first(where: { $0.token.value == token }),
                  titles[reference] == nil else { continue }
            let original = try decodedTitle(entry.title)
            let japanese = try decodedTitle(entry.japaneseTitle)
            guard original != nil || japanese != nil else { continue }
            titles[reference] = GallerySourceTitles(gn: original, gj: japanese)
        }
        return (titles, unavailable.subtracting(titles.keys))
    }

    public static func completeTags(_ body: Data, requested: [GalleryReference]) throws -> [GalleryReference: [TagGroup]] {
        let entries = try JSONDecoder().decode(SupplementalResponse.self, from: body).gmetadata
        let byID = Dictionary(grouping: requested, by: { $0.key.galleryID.value })
        var tags: [GalleryReference: [TagGroup]] = [:]
        for entry in entries {
            let identity = entry.identity
            guard identity.error == nil, let token = identity.token, let groups = entry.tags,
                  let reference = byID[identity.gid]?.first(where: { $0.token.value == token }),
                  tags[reference] == nil else { continue }
            tags[reference] = groups
        }
        return tags
    }

    /// A removed gallery may still have a read-only summary in the same site's gdata reply.
    public static func unavailableSummary(_ body: Data, requested: GalleryReference, baseURL: URL,
                                          policy: ParsingPolicy) throws -> GallerySummary? {
        let entries = try JSONDecoder().decode(SupplementalResponse.self, from: body).gmetadata
        for entry in entries {
            let identity = entry.identity
            guard identity.error == nil, identity.gid == requested.key.galleryID.value,
                  identity.token == requested.token.value else { continue }
            let original = try decodedTitle(identity.title)
            let japanese = try decodedTitle(identity.japaneseTitle)
            guard let title = original ?? japanese else { continue }
            return try GallerySummary(reference: requested, title: title,
                coverURL: policy.mediaURL(entry.thumbnail, base: baseURL), category: entry.category,
                uploader: entry.uploader, pageCount: entry.pages, rating: entry.rating,
                listTags: entry.tags, postedAt: entry.postedAt,
                sourceTitles: GallerySourceTitles(gn: original, gj: japanese))
        }
        return nil
    }

    private struct SupplementalResponse: Decodable {
        let gmetadata: [Entry]

        struct Entry: Decodable {
            let identity: Response.Entry
            let thumbnail: String?
            let category: String?
            let uploader: String?
            let pages: NonnegativeCount?
            let rating: Double?
            let tags: [TagGroup]?
            let postedAt: Date?

            private enum CodingKeys: String, CodingKey {
                case thumbnail = "thumb"
                case category, uploader, rating, tags
                case pages = "filecount"
                case postedAt = "posted"
            }

            init(from decoder: any Decoder) throws {
                identity = try Response.Entry(from: decoder)
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                thumbnail = try? fields.decode(String.self, forKey: .thumbnail)
                category = try? fields.decode(String.self, forKey: .category)
                uploader = try? fields.decode(String.self, forKey: .uploader)
                let count = (try? fields.decode(Int.self, forKey: .pages))
                    ?? (try? fields.decode(String.self, forKey: .pages)).flatMap(Int.init)
                pages = count.flatMap { try? NonnegativeCount($0) }
                rating = Self.number(fields, .rating).flatMap { (0...5).contains($0) ? $0 : nil }
                postedAt = Self.number(fields, .postedAt).map(Date.init(timeIntervalSince1970:))
                tags = (try? fields.decode([String].self, forKey: .tags)).map(Self.groups)
            }

            private static func number(_ fields: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Double? {
                let value = (try? fields.decode(Double.self, forKey: key))
                    ?? (try? fields.decode(String.self, forKey: key)).flatMap(Double.init)
                return value.flatMap { $0.isFinite ? $0 : nil }
            }

            private static func groups(_ tags: [String]) -> [TagGroup] {
                var groups: [String: [String]] = [:]
                for tag in tags {
                    let components = tag.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                    guard let value = components.last, !value.isEmpty else { continue }
                    let namespace = components.count == 2 ? String(components[0]) : ""
                    groups[namespace, default: []].append(String(value))
                }
                return groups.keys.sorted().map { TagGroup(namespace: $0.isEmpty ? nil : $0, tags: groups[$0] ?? []) }
            }
        }
    }

    private static func decodedTitle(_ value: String?) throws -> String? {
        guard let value else { return nil }
        let decoded = try Entities.unescape(value)
        return decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : decoded
    }
}
