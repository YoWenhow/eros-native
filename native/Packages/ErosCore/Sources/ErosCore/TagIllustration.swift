import Foundation

public struct TagIllustration: Codable, Hashable, Sendable {
    public enum Rating: String, Codable, Hashable, Sendable {
        case general, r18, r18g

        public func loadsAutomatically(directR18: Bool = false, directR18G: Bool) -> Bool {
            switch self {
            case .general: true
            case .r18: directR18
            case .r18g: directR18G
            }
        }
    }

    public let url: URL
    public let alternateText: String
    public let rating: Rating

    public static func permits(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
              url.absoluteString.utf8.count <= 4096 else { return false }
        // Image hosts used by the official lexicon. Keep redirected requests
        // within the same public resource policy and away from local services.
        return hosts.contains(host) || host.hasSuffix(".hdslb.com") || host.hasSuffix(".wiki.gg")
    }

    private static let hosts: Set<String> = [
        "ehgt.org", "static.wikia.nocookie.net", "patchwiki.biligame.com", "lain.bgm.tv",
        "img.moegirl.org.cn", "storage.moegirl.org.cn", "pbs.twimg.com", "bkimg.cdn.bcebos.com",
        "huiji-public.huijistatic.com", "i.pixiv.cat", "azurlane.netojuu.com", "s1.52poke.com",
        "upload.wikimedia.org", "t.vndb.org", "static.wikitide.net", "p.sda1.dev",
        "hololive.hololivepro.com", "iopwiki.com", "act-upload.mihoyo.com", "thumbsnap.com",
        "imgsa.baidu.com", "moegirl.icu", "i.imgur.com", "images.unsplash.com",
        "raw.githubusercontent.com", "user-images.githubusercontent.com", "private-user-images.githubusercontent.com"
    ]
}

public enum TagDescriptionPart: Codable, Equatable, Sendable {
    case text(String)
    case image(TagIllustration)
}

enum TagIllustrationParser {
    private static let imagePattern = try! NSRegularExpression(
        pattern: #"!\[((?:\\.|[^\]\\]){0,1024})\]\(\s*(?:(#{1,2})\s+"([^"\r\n]{1,4096})"|(<[^>\r\n]{1,4096}>|[^\s)]{1,4096})(?:\s+"[^"\r\n]*")?)\s*\)"#)

    private static let ascii = CharacterSet(charactersIn: "\u{0}"..."\u{7f}")

    private static func imageURL(_ target: String) -> URL? {
        // Encoding Unicode and existing %HH escapes together can turn %28 into %2528.
        // Leave the original ASCII bytes intact, including separators and literal %25.
        if target.contains("%"), target.utf8.contains(where: { $0 >= 0x80 }),
           let encoded = target.addingPercentEncoding(withAllowedCharacters: ascii),
           let url = URL(string: encoded, encodingInvalidCharacters: false) {
            return url
        }
        return URL(string: target)
    }

    static func parts(_ value: String) throws -> [TagDescriptionPart] {
        guard value.utf8.count <= 65_536, value.contains("![") else { return [] }
        let source = value as NSString
        let matches = imagePattern.matches(in: value, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty, matches.count <= 32 else { return [] }
        var result: [TagDescriptionPart] = []
        var offset = 0

        func text(_ raw: String) throws {
            let plain = try TranslationImporter.plainText(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if !plain.isEmpty { result.append(.text(plain)) }
        }

        for match in matches {
            try Task.checkCancellation()
            try text(source.substring(with: NSRange(location: offset, length: match.range.location - offset)))
            offset = NSMaxRange(match.range)
            let alt = source.substring(with: match.range(at: 1))
            let marker = match.range(at: 2)
            let rating: TagIllustration.Rating
            let target: String
            if marker.location == NSNotFound {
                rating = .general
                target = source.substring(with: match.range(at: 4)).trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            } else {
                rating = marker.length == 2 ? .r18g : .r18
                target = source.substring(with: match.range(at: 3))
            }
            if let url = imageURL(target), TagIllustration.permits(url) {
                result.append(.image(TagIllustration(url: url, alternateText: alt, rating: rating)))
            } else {
                try text(alt)
            }
        }
        try text(source.substring(from: offset))
        return result
    }
}
