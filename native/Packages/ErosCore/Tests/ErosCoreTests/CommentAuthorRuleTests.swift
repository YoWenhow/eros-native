import ErosCore
import Foundation
import Testing

@Suite struct CommentAuthorRuleTests {
    @Test func projectionKeepsOnlyExplicitAuthorMatchesAndPreservesOperationalEvidence() throws {
        let html = """
        <div id="cdiv">
          <div class="c1"><div class="c6" id="comment_0">uploader without a parsed author</div></div>
          <div class="c1"><div class="c3"><a> CAFÉ 名前 </a></div><div class="c6" id="comment_2">match</div></div>
          <div class="c1"><div class="c3"><a>Café 名前2</a></div><div class="c6" id="comment_3">mentions Café 名前</div></div>
          <div class="c1"><div class="c3"><a>café 名前</a></div><div class="c6" id="comment_4">another</div></div>
        </div>
        """
        let page = try GalleryCommentsParser().parse(html: html)
        let account = AccountID(UUID())
        let disabled = try LocalDisplayRule(account: account, enabled: false, kind: .commentAuthor, value: "café 名前")
        let rule = try LocalDisplayRule(account: account, kind: .commentAuthor, value: " cafe\u{301} 名前 ")
        let uploader = try LocalDisplayRule(account: account, kind: .uploader, value: "café 名前")
        let ids: ([GalleryComment]) -> [String] = { $0.map(\.id) }
        #expect(ids(LocalRuleEvaluator.visibleComments(page.items, rules: [rule, uploader], account: account)) == ["0", "3"])
        #expect(ids(LocalRuleEvaluator.visibleComments(page.items, rules: [rule], account: account, revealing: "2")) == ["0", "2", "3"])
        #expect(LocalRuleEvaluator.visibleComments(page.items, rules: [disabled, uploader], account: account) == page.items)
        #expect(LocalRuleEvaluator.visibleComments(page.items, rules: [rule], account: AccountID(UUID())) == page.items)
        let summary = try GallerySummary(reference: GalleryReference(key: GalleryKey(site: .eh, galleryID: GalleryID(1)),
            token: SensitiveText("synthetic")), title: "Fixture", uploader: "Café 名前")
        let galleryDecision = LocalRuleEvaluator.evaluate(summary, rules: [rule], account: account)
        #expect(!galleryDecision.hidden && !galleryDecision.hasUnknown)
        #expect(LocalRuleEvaluator.evaluate(summary, rules: [rule, uploader], account: account).matches == [uploader])
    }
}
