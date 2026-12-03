import Foundation
import Testing
import ErosCore

struct FrameRatePreferencesTests {
    @Test func newAndOlderPreferencesDefaultToSystemFrameRatePolicy() throws {
        #expect(!AppPreferences().prefer120Hz)

        let oldData = Data("""
            {"theme":"dark","galleryTitleStyle":"original","showsGallerySubtitle":false,
             "rightToLeft":true,"vertical":false,"cacheMiB":128,"downloadConcurrency":2,
             "readerPrefetchPages":4}
            """.utf8)
        let restored = try JSONDecoder().decode(AppPreferences.self, from: oldData).validated()
        #expect(!restored.prefer120Hz)
        #expect(restored.theme == .dark)
        #expect(restored.galleryTitleStyle == .original)
        #expect(!restored.showsGallerySubtitle)
        #expect(restored.readerPrefetchPages == 4)
    }

    @Test(arguments: [true, false]) func frameRateChoiceSurvivesReload(_ prefer120Hz: Bool) throws {
        var preferences = AppPreferences()
        preferences.prefer120Hz = prefer120Hz
        let saved = try JSONEncoder().encode(preferences.validated())
        let restored = try JSONDecoder().decode(AppPreferences.self, from: saved).validated()
        #expect(restored == preferences)
    }
}

struct PhaseFourAppearancePreferencesTests {
    @Test(arguments: [false, true])
    func olderAppearancePreferencesKeepTheirThemeAndFrameRate(_ hasHighRefreshRateKey: Bool) throws {
        let settings = """
            {"theme":"dark","galleryTitleStyle":"original","showsGallerySubtitle":false,
             "rightToLeft":true,"vertical":false,"cacheMiB":128,"downloadConcurrency":2}
            """
        var object = try #require(JSONSerialization.jsonObject(with: Data(settings.utf8)) as? [String: Any])
        if hasHighRefreshRateKey { object["prefer120Hz"] = true }
        let saved = try JSONSerialization.data(withJSONObject: object)
        let restored = try JSONDecoder().decode(AppPreferences.self, from: saved).validated()

        #expect(restored.galleryListLayout == .list)
        #expect(restored.showsGalleryTags)
        #expect(!restored.keepsScreenAwake)
        #expect(!restored.detectsWebtoon)
        #expect(restored.theme == .dark)
        #expect(restored.galleryTitleStyle == .original)
        #expect(!restored.showsGallerySubtitle)
        #expect(restored.prefer120Hz == hasHighRefreshRateKey)
    }

    @Test(arguments: GalleryListLayout.allCases)
    func appearanceSettingsSurviveReload(_ layout: GalleryListLayout) throws {
        var settings = AppPreferences()
        settings.galleryListLayout = layout
        settings.showsGalleryTags = false
        settings.keepsScreenAwake = true
        settings.detectsWebtoon = true
        let saved = try JSONEncoder().encode(settings)

        #expect(try JSONDecoder().decode(AppPreferences.self, from: saved).validated() == settings)
    }
}
