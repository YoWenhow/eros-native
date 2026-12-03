import Foundation
import Testing
import ErosCore

struct WebtoonTagTests {
    @Test func exactOriginalTagAndLegacyNamespace() {
        #expect(WebtoonTag.matches([TagGroup(namespace: "other", tags: ["webtoon"])]))
        #expect(WebtoonTag.matches([TagGroup(namespace: nil, tags: ["webtoon"])]))
        #expect(!WebtoonTag.matches([TagGroup(namespace: "female", tags: ["webtoon"])]))
        #expect(!WebtoonTag.matches([TagGroup(namespace: "other", tags: ["web toons", "webtoon parody", "条漫"])]))
    }

    @Test func unknownSparseTagsAndConfirmedAbsenceRemainDistinct() throws {
        let reference = try GalleryReference(key: GalleryKey(site: .eh, galleryID: GalleryID(42)), token: SensitiveText("synthetic"))
        let old = try GallerySummary(reference: reference, title: "Title containing webtoon")
        let restored = try JSONDecoder().decode(GallerySummary.self, from: JSONEncoder().encode(old))
        #expect(restored.knownWebtoon == nil)
        let legacyPositive = try GallerySummary(reference: reference, title: "Fixture",
            listTags: [TagGroup(namespace: nil, tags: ["webtoon"])])
        #expect(legacyPositive.knownWebtoon == true)
        #expect(try legacyPositive.withWebtoonTag(false).knownWebtoon == false)
    }
}
