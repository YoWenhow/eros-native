import Foundation
import Testing
@testable import ErosCore

@Suite struct TagIllustrationTests {
    @Test func parsesDescriptionInOrderAndNeverTreatsUnknownMarkersAsAnImage() throws {
        let value = """
        前言 ![普通](https://ehgt.org/fixture.png)
        ![一级](# "https://ehgt.org/fixture-1.png") 附注
        ![二级](## "https://ehgt.org/fixture-2.png")
        ![无效](### "https://ehgt.org/fixture-3.png")
        ![外部](http://127.0.0.1/a.png) 结尾
        """
        let parsed = try TagIllustrationParser.parts(value)
        let images = parsed.compactMap { part -> TagIllustration? in
            if case .image(let image) = part { return image }
            return nil
        }
        #expect(images.map(\.rating) == [.general, .r18, .r18g])
        #expect(images.map(\.alternateText) == ["普通", "一级", "二级"])
        #expect(parsed.first == .text("前言") && parsed.last == .text("结尾"))
        #expect(images.filter { $0.rating.loadsAutomatically(directR18G: false) }.map(\.rating) == [.general])
        #expect(images.filter { $0.rating.loadsAutomatically(directR18G: true) }.map(\.rating) == [.general, .r18g])
        #expect(images.filter { $0.rating.loadsAutomatically(directR18: true, directR18G: false) }.map(\.rating) == [.general, .r18])
        #expect(images.allSatisfy { $0.rating.loadsAutomatically(directR18: true, directR18G: true) })
    }

    @Test func mixedUnicodeAndEscapesPreserveTheOriginalPathBytes() throws {
        let source = "![示例](https://ehgt.org/图%28A%29%2B%26%2C.png?size=2%2B3)"
        let parts = try TagIllustrationParser.parts(source)
        let url = try #require(parts.first.flatMap { part -> URL? in
            if case .image(let image) = part { return image.url }
            return nil
        })
        #expect(url.absoluteString == "https://ehgt.org/%E5%9B%BE%28A%29%2B%26%2C.png?size=2%2B3")
        #expect(try JSONDecoder().decode([TagDescriptionPart].self, from: JSONEncoder().encode(parts)) == parts)
    }

    @Test func encodedSeparatorsAndLiteralPercentRemainEscaped() throws {
        let parts = try TagIllustrationParser.parts(
            #"![保留](# "https://ehgt.org/图%2528%2F%3F%23.png") ![原样](https://ehgt.org/%2528.png)"#)
        let images = parts.compactMap { part -> TagIllustration? in
            if case .image(let image) = part { return image }
            return nil
        }
        #expect(images.map(\.url.absoluteString) == [
            "https://ehgt.org/%E5%9B%BE%2528%2F%3F%23.png",
            "https://ehgt.org/%2528.png"
        ])
        #expect(images.map(\.rating) == [.r18, .general])
    }

    @Test func mixedEncodingStillRequiresAPermittedImageURL() throws {
        let parts = try TagIllustrationParser.parts("""
        ![外部](https://example.invalid/图%29.png)
        ![用户](https://user@ehgt.org/图%29.png)
        ![片段](https://ehgt.org/图%29.png#x)
        ![明文](http://ehgt.org/图%29.png)
        """)
        #expect(parts == [.text("外部"), .text("用户"), .text("片段"), .text("明文")])
    }

    @Test func oldPreferenceDecodeKeepsOriginalValuesAndAppliesMissingDefaults() throws {
        var before = AppPreferences()
        before.cacheMiB = 64
        before.rightToLeft = true
        before.clearsClipboardAfterOpening = true
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(before)) as? [String: Any])
        legacy["directlyDisplaysR18TagImages"] = nil
        legacy["directlyDisplaysR18GTagImages"] = nil
        legacy["pageCacheMiB"] = nil
        let raw = try JSONSerialization.data(withJSONObject: legacy)
        let restored = try JSONDecoder().decode(AppPreferences.self, from: raw).validated()
        #expect(restored == before)
        #expect(!restored.directlyDisplaysR18TagImages && !restored.directlyDisplaysR18GTagImages)
        #expect(restored.pageCacheMiB == 256)
        legacy["directlyDisplaysR18GTagImages"] = true
        before.directlyDisplaysR18GTagImages = true
        #expect(try JSONDecoder().decode(AppPreferences.self, from: JSONSerialization.data(withJSONObject: legacy)) == before)
        before.directlyDisplaysR18TagImages = true
        before.pageCacheMiB = 512
        #expect(try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(before)) == before)
    }
}
