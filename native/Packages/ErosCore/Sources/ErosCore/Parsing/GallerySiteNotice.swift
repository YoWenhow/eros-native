import Foundation
import SwiftSoup

/// Known error responses from a gallery page, before interpreting it as a detail.
public enum GallerySiteNotice {
    /// Call after checking the request, response scope and expected gallery address.
    public static func responseError(_ response: HTTPResponse) -> AppError? {
        if [200, 403, 503].contains(response.status),
           HTMLParsing.header("cf-mitigated", response)?.trimmingCharacters(in: .whitespaces).lowercased() == "challenge" {
            return .gallerySite(.browserChallenge)
        }
        guard [200, 404, 410].contains(response.status) else { return nil }
        if response.status == 200, response.body.isEmpty { return .gallerySite(.emptyResponse) }

        let mime = HTMLParsing.mimeType(response)
        guard mime == "text/plain" || HTMLParsing.isHTML(mime) else { return nil }
        // The detail parser already inspects the DOM of ordinary HTTP 200 HTML.
        if response.status == 200, response.body.first(where: { $0 > 0x20 }) == 0x3C { return nil }
        guard let body = String(data: response.body, encoding: .utf8) else { return nil }
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if response.status == 200 {
            if text.isEmpty { return .gallerySite(.emptyResponse) }
            return text.hasPrefix("<") ? nil : messageError(text)
        }

        guard HTMLParsing.isHTML(mime), let document = try? SwiftSoup.parse(body) else {
            return removalError(text)
        }
        return (try? siteMessages(in: document))?.lazy.compactMap(removalError).first
    }

    static func documentError(_ document: Document, response: HTTPResponse, reference: GalleryReference,
                              policy: ParsingPolicy) throws -> AppError? {
        for message in try siteMessages(in: document) {
            if let error = messageError(message) { return error }
        }

        let headings = try document.select("h1").array()
        guard try headings.contains(where: { try HTMLParsing.text($0)?.lowercased() == "content warning" }) else { return nil }
        let links = try document.select("a[href]").array()
        let canContinue = links.contains { link in
            guard let href = try? HTMLParsing.attr(link, "href"),
                  let url = try? policy.siteURL(href, base: response.finalURL, site: reference.key.site),
                  url.fragment == nil,
                  (try? HTMLParsing.reference(url, site: reference.key.site)) == reference else { return false }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
                $0.name == "nw" && ($0.value == "session" || $0.value == "always")
            } == true
        }
        return canContinue ? .gallerySite(.contentWarning) : nil
    }

    private static func siteMessages(in document: Document) throws -> [String] {
        let paragraphs = try document.select(".d > p, body > div > p").array().map { try $0.text() }
        return paragraphs + [try document.body()?.text() ?? ""]
    }

    private static func removalError(_ message: String) -> AppError? {
        let text = message.lowercased()
        if text.hasPrefix("this gallery is unavailable due to a copyright claim") {
            return .gallerySite(.copyrightRestricted)
        }
        if text.hasPrefix("this gallery has been removed") { return .gallerySite(.removed) }
        return nil
    }

    private static func messageError(_ message: String) -> AppError? {
        if let error = removalError(message) { return error }
        let text = message.lowercased()
        if text.hasPrefix("this gallery is not available on e-hentai") ||
            text.hasPrefix("this gallery is no longer available") { return .notFound }
        if text.hasPrefix("your ip address") || text.hasPrefix("this ip address") {
            return .gallerySite(.ipRestricted)
        }
        if text.hasPrefix("you have exceeded your image") { return .quotaExceeded }
        if text.contains("page load has been aborted due to a fatal error") { return .gallerySite(.serverError) }
        return nil
    }
}
