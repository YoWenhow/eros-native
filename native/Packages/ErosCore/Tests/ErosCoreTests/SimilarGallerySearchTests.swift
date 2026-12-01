import Testing
@testable import ErosCore

struct SimilarGallerySearchTests {
    struct Example: Sendable {
        let englishTitle: String?
        let shortTitle: String?
    }

    @Test(arguments: [
        Example(englishTitle: "[Group] Blue Moon{HD}サンプル", shortTitle: "Blue Moonサンプル"),
        Example(englishTitle: "(Expo) [Circle] A+B{HQ}|別名", shortTitle: "A+B"),
        Example(englishTitle: "One (A) Two", shortTitle: "One  Two"),
        Example(englishTitle: " A | B ", shortTitle: "A "),
        Example(englishTitle: "A [group|copy] | B", shortTitle: "A  "),
        Example(englishTitle: "A|\u{0301}B", shortTitle: "A"),
        Example(englishTitle: "[outer[inner]] Title", shortTitle: "] Title"),
        Example(englishTitle: "(outer(inner)) Title", shortTitle: ") Title"),
        Example(englishTitle: "A ［square］（round）｛curly｝", shortTitle: "A ［square］（round）｛curly｝"),
        Example(englishTitle: "A [x\u{0085}y] Z", shortTitle: "A  Z"),
        Example(englishTitle: "A [x\n y] Z", shortTitle: "A [x\n y] Z"),
        Example(englishTitle: "A {x\u{2028}y} Z", shortTitle: "A {x\u{2028}y} Z"),
        Example(englishTitle: "\u{FEFF}\u{2007}[group] A\u{3000}", shortTitle: "A"),
        Example(englishTitle: #"A+B & "引用" 🧪"#, shortTitle: #"A+B & "引用" 🧪"#),
        Example(englishTitle: "[Group](Event){HD}", shortTitle: nil),
        Example(englishTitle: " \t\u{FEFF}", shortTitle: nil),
        Example(englishTitle: "| Other", shortTitle: nil),
        Example(englishTitle: "", shortTitle: nil),
        Example(englishTitle: nil, shortTitle: nil)
    ])
    func legacyTitleRule(_ example: Example) {
        #expect(SimilarGallerySearch.terms(englishTitle: example.englishTitle) ==
            example.shortTitle.map { "title:\"\($0)\"" })
    }
}
