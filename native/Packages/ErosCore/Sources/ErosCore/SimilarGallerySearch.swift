import Foundation

/// The legacy gallery action searches the site's original title field (#gn).
public enum SimilarGallerySearch {
    // Match Dart's ECMAScript dot behavior, including its four line terminators.
    private static let bracketedSegments = #"\[[^\r\n\u2028\u2029]*?\]|\([^\r\n\u2028\u2029]*?\)|\{[^\r\n\u2028\u2029]*?\}"#

    private static let trimCharacters: CharacterSet = {
        // Dart trim uses Unicode whitespace and also removes the byte order mark.
        var characters = CharacterSet(charactersIn: " \u{0085}\u{00A0}\u{1680}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}")
        characters.insert(charactersIn: "\u{0009}"..."\u{000D}")
        characters.insert(charactersIn: "\u{2000}"..."\u{200A}")
        return characters
    }()

    public static func terms(englishTitle: String?) -> String? {
        guard let englishTitle else { return nil }
        let cleaned = englishTitle.replacingOccurrences(of: bracketedSegments, with: "", options: .regularExpression)
            .trimmingCharacters(in: trimCharacters)
        let separator = cleaned.unicodeScalars.firstIndex(of: "|") ?? cleaned.endIndex
        guard separator != cleaned.startIndex else { return nil }
        // The split occurs after trimming. Spaces before a separator are part of the expression.
        return "title:\"\(cleaned[..<separator])\""
    }
}
