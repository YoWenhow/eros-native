import Foundation
import Testing
import ErosCore
import ErosNetworking
@testable import ErosSession

@Suite struct SiteConfigurationPresentationTests {
    @Test(arguments: [Site.eh, .ex])
    func localizedOptionsRetainWebsiteOrderAndValues(site: Site) throws {
        let parsed = try readSettings(site, """
        <label><input type=radio name=uh value=0 checked>Recommended client (long option)</label>
        <label><input type=radio name=uh value=3 disabled>Legacy no H@H</label>
        <select name=co><option value="" selected>Auto-Detect</option><option value=JP>Asia</option></select>
        <input type=radio name=xr value=0 checked><input type=radio name=xr value=4>
        <input type=radio name=tl value=1 checked>
        <input type=radio name=ar value=0 checked><input type=radio name=ar value=5>
        <input type=hidden name=opaque value=preserved>
        <input type=radio name=dm value=2 checked><input type=radio name=pp value=0 checked>
        <input type=checkbox name=xn_0><label>Artist <input type=checkbox name=xn_3 checked></label>
        <input name=favorite_0 value="Name &amp; +"><input name=favorite_9 value="Name nine">
        <input type=radio name=fs value=1 checked>
        <input type=radio name=rc value=0 checked><input type=radio name=rc value=2>
        <input type=radio name=lt value=0 checked><input type=radio name=ts value=2 checked>
        <input type=radio name=tr value=3 checked><input name=tp value=100>
        <input name=ru placeholder=RRGGB maxlength=5>
        <input name=wt value=0><input name=ft value=0><input type=radio name=tf value=0 checked>
        <div><textarea name=xu></textarea></div><p>Using <strong>0</strong> of <strong>100</strong></p>
        <input name=vp value=800>
        <input type=radio name=cs value=2 checked><input type=radio name=tb value=1 checked>
        <input type=radio name=pn value=2 checked><input type=radio name=pn value=1>
        <input type=radio name=qb value=1 checked><input type=radio name=ms value=2 checked>
        """)

        let fields = parsed.page.fields
        #expect(fields.map(\.id) == [
            "uh", "co", "xr", "tl", "ar", "dm", "pp", "xn_0", "xn_3", "favorite_0", "favorite_9", "fs", "rc",
            "lt", "ts", "tr", "tp", "ru", "wt", "ft", "tf", "xu", "vp", "cs", "tb", "pn", "qb", "ms"
        ])
        let galleryTitle = try #require(fields.first { $0.id == "tl" })
        let display = try #require(fields.first { $0.id == "dm" })
        let range = try #require(fields.first { $0.id == "pp" })
        let thumbnailSize = try #require(fields.first { $0.id == "ts" })
        let thumbnailRows = try #require(fields.first { $0.id == "tr" })
        #expect(galleryTitle.group == .galleryName)
        #expect(display.group == .frontPageSearch)
        #expect(range.group == display.group)
        #expect(thumbnailSize.group == thumbnailRows.group)
        #expect(thumbnailSize.group == .thumbnailSettings)
        #expect(fields.first { $0.id == "tp" }?.group == .coverScaling)
        #expect(fields.first { $0.id == "xn_0" }?.group == .optionalUI)
        #expect(fields.first { $0.id == "xn_3" }?.group.rawValue == "排除标签命名空间")
        let loading = try #require(fields.first { $0.id == "uh" })
        #expect(loading.editor == .choice([
            .init(id: "0", title: "任意客户端", enabled: true),
            .init(id: "3", title: "否（HTTP）", enabled: false)
        ], multiple: false))
        let region = try #require(fields.first { $0.id == "co" })
        #expect(region.values == [""])
        #expect(region.editor == .choice([
            .init(id: "", title: "自动检测", enabled: true),
            .init(id: "JP", title: "亚洲", enabled: true)
        ], multiple: false))
        #expect(fields.first { $0.id == "oi" } == nil)
        #expect(fields.first { $0.id == "xr" }?.help?.contains("1280") == true)
        #expect(fields.first { $0.id == "ru" }?.placeholder == "RRGGB")
        #expect(parsed.page.excludedUploaderLimit == 100)

        let form = try #require(parsed.settings)
        let before = try form.submission(edits: [:])
        let after = try form.submission(edits: ["co": ["JP"]])
        #expect(after.first { $0.name == "co" }?.value == "JP")
        #expect(before.filter { $0.name != "co" } == after.filter { $0.name != "co" })
        #expect(after.filter { ["tl", "dm", "pp", "xn_3", "lt", "ts", "tr", "tp", "tf", "vp", "pn"].contains($0.name) }.count == 11)
        let refreshed = try form.submission(edits: ["pn": ["1"], "xn_0": ["on"], "tp": ["125"]])
        #expect(refreshed.first { $0.name == "pn" }?.value == "1")
        #expect(refreshed.first { $0.name == "xn_0" }?.value == "on")
        #expect(refreshed.first { $0.name == "tp" }?.value == "125")
        #expect(throws: AppError.invalidInput) { try form.submission(edits: ["pn": ["9"]]) }
    }

    @Test(arguments: [Site.eh, .ex])
    func homepageCategoriesUseExactInvertedValuesAndPreserveUnrecognizedControls(site: Site) throws {
        let parsed = try readSettings(site, """
        <input name=uh value=0><input name=xr value=0>
        <div id=catsel>
          <div><input type=hidden name=ct_manga id=ct_manga value=0><div id=ct_manga_div class="cs ct3"
              onclick="toggle_catdefault('manga')">Manga</div></div>
          <div><input type=hidden name=ct_western id=ct_western value=1><div id=ct_western_div class="cs cta"
              onclick="toggle_catdefault('western')" data-disabled=1>Western</div></div>
          <div><input type=hidden name=ct_cosplay id=ct_cosplay value=1><div id=ct_cosplay_div class="cs ct7"
              onclick="toggle_catdefault('cosplay')" data-disabled=1>Cosplay</div></div>
          <div><input type=hidden name=ct_misc id=ct_misc value=unsupported><div id=ct_misc_div class="cs ct1"
              onclick="toggle_catdefault('misc')">Misc</div></div>
          <div><input type=hidden name=ct_future id=ct_future value=1><div id=ct_future_div
              onclick="toggle_catdefault('future')">Future</div></div>
        </div>
        <input type=hidden name=ct_artistcg value=0>
        <input type=radio name=dm value=2 checked>
        <input name=favorite_0 value=0><input name=favorite_9 value=9>
        """)
        let fields = parsed.page.fields.filter { $0.group == .frontPageSearch }
        #expect(fields.map(\.id) == ["ct_manga", "ct_western", "ct_cosplay", "dm"])
        let manga = try #require(fields.first { $0.id == "ct_manga" })
        let western = try #require(fields.first { $0.id == "ct_western" })
        #expect(manga.editor == .binaryToggle(on: "0", off: "1"))
        #expect(manga.values == ["0"])
        #expect(western.values == ["1"])

        let form = try #require(parsed.settings)
        let before = try form.submission(edits: [:])
        let after = try form.submission(edits: ["ct_manga": ["1"], "ct_western": ["0"]])
        let edited = ["ct_manga", "ct_western"]
        #expect(after.filter { edited.contains($0.name) }.compactMap(\.value) == ["1", "0"])
        #expect(before.filter { !edited.contains($0.name) } == after.filter { !edited.contains($0.name) })
        #expect(after.first { $0.name == "ct_cosplay" }?.value == "1")
        #expect(after.first { $0.name == "ct_misc" }?.value == "unsupported")
        #expect(after.first { $0.name == "ct_future" }?.value == "1")
        #expect(after.first { $0.name == "ct_artistcg" }?.value == "0")
        #expect(throws: AppError.invalidInput) { try form.submission(edits: ["ct_manga": []]) }
        #expect(throws: AppError.invalidInput) { try form.submission(edits: ["ct_manga": ["0", "1"]]) }
        #expect(throws: AppError.invalidInput) { try form.submission(edits: ["ct_manga": ["2"]]) }
        #expect(throws: AppError.invalidInput) { try form.submission(edits: ["ct_misc": ["0"]]) }
        #expect(throws: AppError.invalidInput) { try form.submission(edits: ["ct_artistcg": ["1"]]) }
    }

    @Test func websiteDisabledSettingsRemainVisibleWithoutBecomingEditable() throws {
        let parsed = try readSettings(.eh, """
        <input name=uh value=0><input name=xr value=0>
        <input name=favorite_0 value=0><input name=favorite_9 value=9>
        <input type=radio name=pp value=0 checked disabled>
        <input type=radio name=pp value=1 disabled>
        """)
        let field = try #require(parsed.page.fields.first { $0.id == "pp" })
        #expect(field.group == .frontPageSearch)
        #expect(!field.canEdit)
        guard case .choice(let choices, multiple: false) = field.editor else {
            Issue.record("Expected the website's disabled choices to remain visible.")
            return
        }
        #expect(choices.count == 2)
        #expect(choices.filter(\.enabled).isEmpty)
        let form = try #require(parsed.settings)
        #expect(try !form.submission(edits: [:]).contains { $0.name == "pp" })
        #expect(throws: AppError.invalidInput) { try form.submission(edits: ["pp": ["0"]]) }
    }

    @Test func excludedLanguageTableUsesItsOwnColumnsAndPreservesOtherRows() throws {
        let parsed = try readSettings(.ex, """
        <input name=uh value=0><input name=xr value=0>
        <input name=favorite_0 value=0><input name=favorite_9 value=9>
        <div id=xlasel><table>
          <tr><th></th><th>Original</th><th>Translated</th><th>Rewrite</th><th>All</th></tr>
          <tr><td>Japanese</td><td></td><td><input type=checkbox name=xl_1024 checked></td>
              <td><input type=checkbox name=xl_2048></td><td><input type=checkbox></td></tr>
          <tr><td>Thai</td><td><input type=checkbox name=xl_120 checked></td>
              <td><input type=checkbox name=xl_1144></td><td><input type=checkbox name=xl_2168></td>
              <td><input type=checkbox disabled></td></tr>
          <tr><td>Vietnamese</td><td><input type=checkbox name=xl_130></td>
              <td><input type=checkbox name=xl_1154 value=exclude></td><td><input type=checkbox name=xl_2178></td>
              <td><input type=checkbox></td></tr>
        </table></div>
        """)
        let languages = parsed.page.languages
        #expect(languages.map(\.title) == ["日语", "泰语", "越南语"])
        let japanese = try #require(languages.first)
        #expect(japanese.original == nil)
        #expect(japanese.translation?.id == "xl_1024")
        #expect(japanese.rewrite?.id == "xl_2048")
        #expect(japanese.canSelectAll)
        #expect(languages.first { $0.id == "Thai" }?.canSelectAll == false)

        let vietnamese = try #require(languages.last)
        #expect(vietnamese.fields.map(\.id) == ["xl_130", "xl_1154", "xl_2178"])
        #expect(vietnamese.canSelectAll)
        let form = try #require(parsed.settings)
        let before = try form.submission(edits: [:])
        let all = try form.submission(edits: ["xl_130": ["on"], "xl_1154": ["exclude"], "xl_2178": ["on"]])
        let ids = vietnamese.fields.map(\.id)
        #expect(all.filter { ids.contains($0.name) }.compactMap(\.value) == ["on", "exclude", "on"])
        #expect(before == all.filter { !ids.contains($0.name) })
    }

    private func readSettings(_ site: Site, _ inputs: String) throws -> ParsedSiteConfiguration {
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: site), generation: 1)
        let html = """
        <form id=profile_form method=post>
          <select name=profile_set><option value=1 selected>Default Profile</option></select>
        </form>
        <form method=post>\(inputs)<input type=submit name=apply value=Apply></form>
        """
        let response = try HTTPResponse(requestID: UUID(), scope: scope, status: 200,
            headers: ["Content-Type": "text/html"], body: Data(html.utf8),
            finalURL: SiteConfigurationEndpoint.url(for: site))
        return try SiteConfigurationParser.parse(response, scope: scope)
    }
}
