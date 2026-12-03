import Foundation
import XCTest
@testable import ErosCore

final class GalleryInteractionTests:XCTestCase {
    private func snapshot(_ html:String) throws -> GalleryInteractionSnapshot {
        let scope=SessionScope(storage:StorageScope(accountID:AccountID(UUID()),site:.ex),generation:1)
        let ref=GalleryReference(key:GalleryKey(site:.ex,galleryID:try GalleryID(42)),token:try SensitiveText("synthetic"))
        let response=try HTTPResponse(requestID:UUID(),scope:scope,status:200,headers:["Content-Type":"text/html"],body:Data(html.utf8),finalURL:URL(string:"https://exhentai.org/g/42/synthetic/")!)
        return try GalleryInteractionParser().snapshot(response,request:GalleryRequest(reference:ref,scope:scope))
    }
    func testRatingBoundsAndSingleTagCanonicalValuesArePreserved() throws {
        XCTAssertEqual(try RatingMutation(steps:1).stars,0.5);XCTAssertEqual(try RatingMutation(steps:10).stars,5)
        for n in [0,11,-1] { XCTAssertThrowsError(try RatingMutation(steps:n)) }
        let value=try TagMutation(namespace:"artist",original:"  Original Name-2.0  ",direction:1)
        XCTAssertEqual(value.canonical,"artist:Original Name-2.0")
        for text in ["", "a,b", "artist:name", "\"name$\"", "a;b", "a\nb",String(repeating:"x",count:200)] {
            XCTAssertThrowsError(try TagMutation(namespace:"artist",original:text,direction:1))
        }
        XCTAssertThrowsError(try TagMutation(namespace:"temp",original:"new",direction:1))
        XCTAssertThrowsError(try TagMutation(namespace:"artist",original:"new",direction:0))
    }
    func testPersonalRatingMustHaveOwnColorNotAverageOnly() throws {
        let html="<script>var average_rating = 4.25; var display_rating = 3.5;</script><div id='rating_image' class='irg'></div><map name='rating'><area onclick='rating_set(7)'></map>"
        let rated=try snapshot(html);XCTAssertEqual(rated.personalRating,3.5);XCTAssertEqual(rated.averageRating,4.25);XCTAssertEqual(rated.ratingSteps,[7])
        let average=try snapshot(html.replacingOccurrences(of:"class='irg'",with:"class='ir'"));XCTAssertEqual(average.hasPersonalRating,false);XCTAssertNil(average.personalRating)
        let unknown=try snapshot(html.replacingOccurrences(of:"class='irg'",with:"class='future'"));XCTAssertNil(unknown.hasPersonalRating);XCTAssertNil(unknown.personalRating)
    }
    func testMultipleRatingClassesAndPersonalSpriteNeverUseTheAverageAsOwn() throws {
        let html = """
        <script>var average_rating = 4.25;</script>
        <div id="rating_image" class="ir irr" style="background-position:-64px -21px;opacity:1"></div>
        """
        let rated = try snapshot(html)
        XCTAssertEqual(rated.hasPersonalRating, true)
        XCTAssertEqual(rated.personalRating, 0.5)
        XCTAssertEqual(rated.averageRating, 4.25)
        for style in ["ir", "ir unknown", "ir irr irg"] {
            let value = try snapshot(html.replacingOccurrences(of: "ir irr", with: style))
            XCTAssertNil(value.personalRating)
        }
    }

    func testRatingPreparationExpiresAndIsBoundToTheDetailWithoutSerialization() throws {
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)
        let ref = GalleryReference(key: GalleryKey(site: .ex, galleryID: try GalleryID(42)), token: try SensitiveText("synthetic"))
        let request = try GalleryRequest(reference: ref, scope: scope)
        let html = """
        <h1 id='gn'>Synthetic gallery</h1><div id='gdd'></div>
        <map name='rating'><area onclick='rating_set(1)'></map>
        <script>var api_url = 'https://s.exhentai.org/api.php'; var apiuid = 7; var apikey = 'RATING_MEMORY_ONLY';</script>
        """
        let response = try HTTPResponse(requestID: UUID(), scope: scope, status: 200,
            headers: ["Content-Type": "text/html"], body: Data(html.utf8),
            finalURL: URL(string: "https://exhentai.org/g/42/synthetic/")!)
        let detail = try GalleryDetailParser().parse(response, reference: ref)
        let preparation = try XCTUnwrap(detail.ratingPreparation)
        XCTAssertNotNil(preparation.api(for: request))
        XCTAssertNil(preparation.api(for: request, now: ContinuousClock.now.advanced(by: .seconds(61))))
        XCTAssertNil(preparation.api(for: try GalleryRequest(reference: ref, scope: scope.advanced())))
        let bytes = try JSONEncoder().encode(detail)
        XCTAssertNil(bytes.range(of: Data("RATING_MEMORY_ONLY".utf8)))
        XCTAssertNil(try JSONDecoder().decode(GalleryDetail.self, from: bytes).ratingPreparation)
    }

    func testTagVoteStatesComeFromCanonicalCallbackAndClassNotTranslatedText() throws {
        let html="<div id='taglist'><a class='tup' onclick=\"return toggle_tagmenu(42,'artist:raw name',this)\">中文翻译</a><a class='tdn' onclick=\"return toggle_tagmenu(43,'group:circle',this)\">x</a><a onclick=\"return toggle_tagmenu(44,'other:tag',this)\">y</a></div>"
        let value=try snapshot(html);XCTAssertEqual(value.tags.map(\.id),["artist:raw name","group:circle","other:tag"]);XCTAssertEqual(value.tags.map(\.vote),[1,-1,0])
        let unknown=try snapshot(html.replacingOccurrences(of:"class='tup'",with:"class='future'"));XCTAssertNil(unknown.tags[0].vote)
    }
    func testCommentContentCannotForgeRatingOrTagPermissions() throws {
        let html="<div id='cdiv'><script>var display_rating = 5; var average_rating = 5;</script><div id='rating_image' class='irr'></div><map name='rating'><area onclick='rating_set(10)'></map><button id='newtagbutton' onclick='tag_from_field(); return false'></button><div id='taglist'><a onclick=\"return toggle_tagmenu(1,'artist:fake',this)\">fake</a></div></div>"
        let value=try snapshot(html);XCTAssertTrue(value.ratingSteps.isEmpty);XCTAssertNil(value.personalRating);XCTAssertFalse(value.canAddTag);XCTAssertTrue(value.tags.isEmpty)
    }
    func testRatingReceiptRequiresRecognizedPersonalClassAndTypedMatchingValues() throws {
        let parser = GalleryInteractionParser(), target = try RatingMutation(steps: 1)
        let documented = #"{"rating_avg":0.93000000000000005,"rating_usr":0.5,"rating_cnt":21,"rating_cls":"ir irr"}"#
        let value = try parser.ratingReceipt(Data(documented.utf8), expected: target)
        XCTAssertEqual(value.personalRating, 0.5)
        XCTAssertEqual(value.averageRating, 0.93, accuracy: 0.000001)
        XCTAssertEqual(value.ratingCount.value, 21)
        let invalid = [
            "{}",
            documented.replacingOccurrences(of: #""ir irr""#, with: #""ir""#),
            documented.replacingOccurrences(of: #""ir irr""#, with: #""ir future""#),
            documented.replacingOccurrences(of: #""rating_usr":0.5"#, with: #""rating_usr":true"#),
            documented.replacingOccurrences(of: #""rating_usr":0.5"#, with: #""rating_usr":1.5"#),
            documented.replacingOccurrences(of: #""rating_cnt":21"#, with: #""rating_cnt":-1"#),
            documented.replacingOccurrences(of: #""rating_cnt":21,"#, with: ""),
            String(documented.dropLast()) + #","redirect":"https://evil.invalid"}"#
        ]
        for raw in invalid {
            XCTAssertThrowsError(try parser.ratingReceipt(Data(raw.utf8), expected: target))
        }
    }
    func testTagPaneIsNotSuccessfulJustBecauseNoErrorExists() throws {
        let parser=GalleryInteractionParser()
        XCTAssertThrowsError(try parser.tagPane(Data("{}".utf8)))
        XCTAssertThrowsError(try parser.tagPane(Data(#"{"tagpane":"","redirect":"https://evil.invalid"}"#.utf8)))
        XCTAssertTrue(try parser.tagPane(Data(#"{"tagpane":"<table></table>"}"#.utf8)).isEmpty)
    }
}
