import Foundation

public enum UploaderSearch {
    public static func terms(for name: String) -> String? {
        // The query language has no documented escaping for embedded quotes
        // or wildcards in this qualifier. An unrepresentable name must stay local.
        let unsupported = CharacterSet(charactersIn: "\"\\*%:$")
            .union(.controlCharacters).union(.newlines)
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= 1024, name.rangeOfCharacter(from: unsupported) == nil else { return nil }
        return "uploader:\"\(name)\""
    }
}
