import Foundation
import XCTest
import ErosCore
import ErosNetworking
@testable import ErosServices

private struct TagWriteRow:Sendable {
    var id="42";var namespace="other";var name="private synthetic";var watch=false;var hide=false;var color="";var weight=10
}
private struct TagWriteReply:Sendable {var body:String;var status=200;var error:Int?=nil;var location:String?=nil}
private actor TagWriteWire:HTTPTransport {
    var replies:[TagWriteReply];var requests:[HTTPRequest]=[];let hold:Int?;var gate:CheckedContinuation<Void,Never>?
    init(_ replies:[TagWriteReply],hold:Int?=nil){self.replies=replies;self.hold=hold}
    func waiting()->Bool{gate != nil};func release(){gate?.resume();gate=nil}
    func send(request:HTTPRequest) async throws->HTTPResponse {
        requests.append(request);guard !replies.isEmpty else{throw AppError.transport(code:-9)};let reply=replies.removeFirst()
        if requests.count==hold{await withCheckedContinuation{gate=$0}}
        if let code=reply.error{throw AppError.transport(code:code)}
        var headers=["Content-Type":"text/html"];if let location=reply.location{headers["Location"]=location}
        return try HTTPResponse(requestID:request.id,scope:request.scope,status:reply.status,headers:headers,body:Data(reply.body.utf8),finalURL:request.url)
    }
}
private actor TagsWatchedRepo:GalleryRepository {
    var calls=0
    func list(request:GalleryListRequest) throws->PagedResult<GallerySummary>{calls+=1;return try PagedResult(items:[],context:request.context)}
    func detail(request:GalleryRequest) throws->GalleryDetail{throw AppError.notFound}
    func readerPages(request:ReaderPagesRequest) throws->PagedResult<ReaderPage>{throw AppError.notFound}
    func thumbnails(request:ReaderPagesRequest) throws->PagedResult<GalleryThumbnail>{throw AppError.notFound}
}
@MainActor final class MyTagsWriteTests:XCTestCase {
    private struct Context {
        let root:URL;let scope:SessionScope;let sessions:MutableSessionProvider;let wire:TagWriteWire;let cache:MyTagsCache;let store:MyTagsMutationStore;let signal:MyTagsChangeSignal;let service:MyTagsWriteService
    }
    private func html(_ rows:[TagWriteRow]=[.init()],set:String="1",catalog:[(String,Int)]?=nil)->String {
        let catalog=catalog ?? [(set,rows.count)],options=catalog.map{"<option value='\($0.0)' \($0.0==set ? "selected" : "")>Set \($0.0) (\($0.1))</option>"}.joined()
        let body=rows.map{r in "<div id='usertag_\(r.id)'><a href='/tag/\(r.namespace):\(r.name.replacingOccurrences(of:" ",with:"+"))'>translated</a><input id='tagwatch_\(r.id)' type='checkbox' \(r.watch ? "checked" : "")><input id='taghide_\(r.id)' type='checkbox' \(r.hide ? "checked" : "")><input id='tagcolor_\(r.id)' value='\(r.color)'><input id='tagweight_\(r.id)' value='\(r.weight)'><div id='selector_\(r.id)'><input type='checkbox' name='modify_usertags[]' value='\(r.id)'></div></div>"}.joined()
        return "<script>var api_url='https://s.exhentai.org/api.php';var apiuid=7;var apikey='DO_NOT_PERSIST_PRIVATE_KEY';</script><div id='tagset_outer'><select onchange='change_tagset(this.value)'>\(options)</select></div><form id='usertag_form' method='post' action=''><input type='hidden' name='usertag_action' value=''><input type='hidden' name='csrf' value='SYNTHETIC'><div id='usertags_outer'><div id='usertag_0'><input id='tagname_new'><input id='tagwatch_0' type='checkbox'><input id='taghide_0' type='checkbox'><input id='tagcolor_0'><input id='tagweight_0'><input id='tagsave_0' onclick=\"do_usertags_post('add'); return false\" disabled></div>\(body)</div><select id='usertag_target'><option value='0'>Delete</option></select></form>"
    }
    private func context(_ replies:[TagWriteReply],hold:Int?=nil,cacheIsFile:Bool=false) throws->Context {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("tag-write-"+UUID().uuidString);try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let scope=SessionScope(storage:StorageScope(accountID:AccountID(UUID()),site:.ex),generation:1),sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated)),wire=TagWriteWire(replies,hold:hold)
        let cacheRoot=root.appendingPathComponent("cache");if cacheIsFile{try Data("file".utf8).write(to:cacheRoot)}
        let cache=MyTagsCache(root:cacheRoot,sessions:sessions),store=MyTagsMutationStore(root:root.appendingPathComponent("operations"),sessions:sessions),signal=MyTagsChangeSignal()
        let reader=LiveMyTagsRepository(client:HTTPClient(transport:wire),sessions:sessions,cache:cache)
        let service=MyTagsWriteService(store:store,reader:reader,cache:cache,client:HTTPClient(transport:wire,policy:NetworkPolicy(allowMyTagsWrite:true)),sessions:sessions,signal:signal)
        return Context(root:root,scope:scope,sessions:sessions,wire:wire,cache:cache,store:store,signal:signal,service:service)
    }
    private func page(_ c:Context,rows:[TagWriteRow]=[.init()],set:String="1",catalog:[(String,Int)]?=nil) throws->MyTagsPage {
        let url=URL(string:"https://exhentai.org/mytags"+(set=="1" ? "" : "?tagset="+set))!
        let response=try HTTPResponse(requestID:UUID(),scope:c.scope,status:200,headers:["Content-Type":"text/html"],body:Data(html(rows,set:set,catalog:catalog).utf8),finalURL:url)
        return try MyTagsParser().parse(response,scope:c.scope,requestedSetID:set)
    }
    private func action(_ c:Context,row:TagWriteRow = .init(),weight:Int=20) throws->MyTagsMutation {
        .update(base:try XCTUnwrap(page(c,rows:[row]).entries.first),properties:try MyTagsProperties(watched:false,hidden:false,color:"",weight:weight))
    }
    private func perform(_ c:Context,_ action:MyTagsMutation) async throws->MyTagsWriteResult {
        let batch=try await c.store.stage([action],scope:c.scope)
        return try await c.service.perform(batchID:batch.id,stepID:batch.steps[0].id,scope:c.scope)
    }
    private func wait(_ wire:TagWriteWire) async throws {for _ in 0..<1000{if await wire.waiting(){return};try await Task.sleep(for:.milliseconds(1))};throw AppError.transport(code:-1001)}
    func testUpdateConfirmsOnlyAfterStableReceiptAndMatchingReadbackAndPromotesCache() async throws {
        let after=TagWriteRow(weight:20),c=try context([.init(body:html()),.init(body:#"{"tagid":42}"#),.init(body:html([after]))]);defer{try? FileManager.default.removeItem(at:c.root)}
        try await c.cache.save(MyTagsSnapshot(page:page(c),fetchedAt:Date()),scope:c.scope,setID:nil)
        let result=try await perform(c,action(c));XCTAssertEqual(result.batch.steps[0].state,.confirmed)
        let cached=try await c.cache.load(scope:c.scope,setID:nil);XCTAssertEqual(cached?.page.entries.first?.weight,20)
        let revision=await c.signal.revision(scope:c.scope.storage);XCTAssertEqual(revision,1)
        let requests=await c.wire.requests;XCTAssertEqual(requests.filter{$0.method == .post}.count,1)
        let files=FileManager.default.enumerator(at:c.root,includingPropertiesForKeys:nil)!.allObjects.compactMap{$0 as? URL}.filter{$0.pathExtension=="json"}
        for file in files{XCTAssertFalse(try String(contentsOf:file,encoding:.utf8).contains("DO_NOT_PERSIST_PRIVATE_KEY"))}
    }

    func testLegacyPendingTagMutationSurvivesCrossSiteMigrationAndOnlyBlocksItsTarget() async throws {
        let c = try context([])
        defer { try? FileManager.default.removeItem(at: c.root) }
        let owner = c.scope.storage.accountID
        let original = try action(c)
        let other = try action(c, row: TagWriteRow(id: "43", name: "second"))
        var batch = try MyTagsMutationBatch(actions: [original, other], generation: c.scope.generation)
        let attempt = UUID()
        batch.steps[0].attemptID = attempt
        batch.steps[0].state = .submitting
        let ownerFolder = c.root.appendingPathComponent("operations").appendingPathComponent(owner.value.uuidString)
        let legacy = ownerFolder.appendingPathComponent("ex/current.json")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(batch).write(to: legacy)

        let eh = SessionScope(storage: StorageScope(accountID: owner, site: .eh), generation: 2)
        await c.sessions.update(SessionState(scope: eh, authentication: .authenticated))
        try await c.store.prepare(scope: eh)
        let journal = try String(contentsOf: ownerFolder.appendingPathComponent("pending.json"), encoding: .utf8)
        XCTAssertTrue(journal.contains(attempt.uuidString))
        XCTAssertTrue(journal.contains(batch.id.uuidString))
        XCTAssertFalse(journal.contains("second"))
        do {
            _ = try await c.store.stage([original], scope: eh)
            XCTFail("Expected same-target barrier")
        } catch CommentMutationError.pending {}
        _ = try await c.store.stage([other], scope: eh)
        let requests = await c.wire.requests
        XCTAssertTrue(requests.isEmpty)
        let independent = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 2)
        await c.sessions.update(SessionState(scope: independent, authentication: .authenticated))
        _ = try await c.store.stage([original], scope: independent)
    }

    func testChangedBaseConflictsBeforeWriteAndFreshEditorUsesChangedBase() async throws {
        let changed=TagWriteRow(weight:11),after=TagWriteRow(weight:20)
        let c=try context([.init(body:html([changed])),.init(body:html([changed])),.init(body:#"{"tagid":42}"#),.init(body:html([after]))]);defer{try? FileManager.default.removeItem(at:c.root)}
        let first=try await perform(c,action(c));XCTAssertEqual(first.batch.steps[0].state,.conflict);XCTAssertEqual(first.batch.steps[0].latest?.weight,11)
        let pre=await c.wire.requests;XCTAssertTrue(pre.allSatisfy{$0.method == .get})
        let result=try await perform(c,action(c,row:changed));XCTAssertEqual(result.batch.steps[0].state,.confirmed)
        XCTAssertNotEqual(result.batch.steps[0].attemptID,first.batch.steps[0].attemptID)
    }
    func testMissingTargetIsConflictRatherThanPretendedRemovalSuccess() async throws {
        let c=try context([.init(body:html([]))]);defer{try? FileManager.default.removeItem(at:c.root)}
        let base=try XCTUnwrap(page(c).entries.first),result=try await perform(c,.remove(base:base))
        XCTAssertEqual(result.batch.steps[0].state,.conflict);XCTAssertNil(result.batch.steps[0].latest)
        let requests=await c.wire.requests;XCTAssertTrue(requests.allSatisfy{$0.method == .get})
    }
    func testAddFormRequiresNewIDAndDesiredPropertiesOnReadback() async throws {
        let row=TagWriteRow(id:"99",name:"new tag",weight:5),c=try context([.init(body:html([])),.init(body:"",status:303,location:"/mytags"),.init(body:html([row]))]);defer{try? FileManager.default.removeItem(at:c.root)}
        let result=try await perform(c,.add(setID:"1",namespace:"other",original:"new tag",properties:MyTagsProperties(watched:false,hidden:false,color:"",weight:5)))
        XCTAssertEqual(result.batch.steps[0].state,.confirmed)
        let requests=await c.wire.requests;XCTAssertEqual(requests.filter{$0.method == .post}.count,1);XCTAssertTrue(requests.allSatisfy{$0.url.path=="/mytags"})
    }
    func testCrossSetDuplicateAndNewlyAppearingTargetPreventAddPOST() async throws {
        let cat=[("1",0),("2",1)],other=TagWriteRow(id:"77",name:"new tag")
        let c=try context([.init(body:html([],catalog:cat)),.init(body:html([other],set:"2",catalog:cat))]);defer{try? FileManager.default.removeItem(at:c.root)}
        let add=MyTagsMutation.add(setID:"1",namespace:"other",original:"new tag",properties:try MyTagsProperties(watched:false,hidden:false,color:"",weight:10))
        let result=try await perform(c,add);XCTAssertEqual(result.batch.steps[0].reason,.alreadyPresent);XCTAssertEqual(result.batch.steps[0].latest?.setID,"2")
        let requests=await c.wire.requests;XCTAssertTrue(requests.allSatisfy{$0.method == .get})
        let emptyCat=[("1",0),("2",0)],newCat=[("1",1),("2",0)]
        let second=try context([.init(body:html([],catalog:emptyCat)),.init(body:html([],set:"2",catalog:emptyCat)),.init(body:html([other],catalog:newCat))]);defer{try? FileManager.default.removeItem(at:second.root)}
        let appeared=try await perform(second,add);XCTAssertEqual(appeared.batch.steps[0].state,.conflict)
        let requests2=await second.wire.requests;XCTAssertEqual(requests2.count,3);XCTAssertTrue(requests2.allSatisfy{$0.method == .get})
    }
    func testRemovalRequiresAbsenceAcrossAllCollectionsNotJustCurrentView() async throws {
        let before=[("1",1),("2",0)],after=[("1",0),("2",0)]
        let c=try context([.init(body:html(catalog:before)),.init(body:"",status:303,location:"/mytags"),.init(body:html([],catalog:after)),.init(body:html([],set:"2",catalog:after))]);defer{try? FileManager.default.removeItem(at:c.root)}
        let result=try await perform(c,.remove(base:XCTUnwrap(page(c,catalog:before).entries.first)));XCTAssertEqual(result.batch.steps[0].state,.confirmed)
        let movedCat=[("1",0),("2",1)],moved=try context([.init(body:html(catalog:before)),.init(body:"",status:303,location:"/mytags"),.init(body:html([],catalog:movedCat)),.init(body:html([.init()],set:"2",catalog:movedCat))]);defer{try? FileManager.default.removeItem(at:moved.root)}
        let missingOnlyHere=try await perform(moved,.remove(base:XCTUnwrap(page(moved,catalog:before).entries.first)));XCTAssertEqual(missingOnlyHere.batch.steps[0].state,.unknown)
        let revision=await moved.signal.revision(scope:moved.scope.storage);XCTAssertEqual(revision,0)
    }
    func testExplicitJSONRefusalIsRejectedWithoutOptimisticStateOrWatchedSignal() async throws {
        let c=try context([.init(body:html()),.init(body:#"{"error":"SYNTHETIC refusal"}"#)]);defer{try? FileManager.default.removeItem(at:c.root)}
        let result=try await perform(c,action(c));XCTAssertEqual(result.batch.steps[0].state,.rejected);XCTAssertEqual(result.snapshot?.page.entries.first?.weight,10)
        let revision=await c.signal.revision(scope:c.scope.storage);XCTAssertEqual(revision,0)
    }
    func testWeakWrongAndMismatchedUpdateReceiptsRemainUnknown() async throws {
        for (ack,weight) in [("{}",20),(#"{"tagid":43}"#,20),(#"{"tagid":true}"#,20),(#"{"tagid":42}"#,11)] {
            let c=try context([.init(body:html()),.init(body:ack),.init(body:html([.init(weight:weight)]))]);defer{try? FileManager.default.removeItem(at:c.root)}
            let result=try await perform(c,action(c));XCTAssertEqual(result.batch.steps[0].state,.unknown)
            let revision=await c.signal.revision(scope:c.scope.storage);XCTAssertEqual(revision,0)
        }
    }
    func testTimeoutPersistsUnknownAndPreventsAutomaticResendAfterRestart() async throws {
        let c=try context([.init(body:html()),.init(body:"",error:-1001)]);defer{try? FileManager.default.removeItem(at:c.root)}
        let result=try await perform(c,action(c));XCTAssertEqual(result.batch.steps[0].state,.unknown)
        let reopened=MyTagsMutationStore(root:c.root.appendingPathComponent("operations"),sessions:c.sessions)
        do{_=try await reopened.stage([action(c)],scope:c.scope);XCTFail()}catch{XCTAssertEqual(error as? CommentMutationError,.pending)}
        let requests=await c.wire.requests;XCTAssertEqual(requests.filter{$0.method == .post}.count,1)
    }
    func testCancellationBeforeAndAfterHandoffHasDifferentOutcome() async throws {
        for hold in [1,2] {
            let c=try context([.init(body:html()),.init(body:#"{"tagid":42}"#)],hold:hold);defer{try? FileManager.default.removeItem(at:c.root)}
            let batch=try await c.store.stage([action(c)],scope:c.scope),task=Task{try await c.service.perform(batchID:batch.id,stepID:batch.steps[0].id,scope:c.scope)}
            try await wait(c.wire);task.cancel();await c.wire.release();let result=try await task.value
            XCTAssertEqual(result.batch.steps[0].state,hold==1 ? .draft : .unknown)
            let requests=await c.wire.requests;XCTAssertEqual(requests.filter{$0.method == .post}.count,hold==1 ? 0 : 1)
        }
    }
    func testDuplicateAttemptCannotSendSecondWriteWhileFirstWaits() async throws {
        let c=try context([.init(body:html()),.init(body:#"{"tagid":42}"#),.init(body:html([.init(weight:20)]))],hold:2);defer{try? FileManager.default.removeItem(at:c.root)}
        let batch=try await c.store.stage([action(c)],scope:c.scope),task=Task{try await c.service.perform(batchID:batch.id,stepID:batch.steps[0].id,scope:c.scope)};try await wait(c.wire)
        do{_=try await c.service.perform(batchID:batch.id,stepID:batch.steps[0].id,scope:c.scope);XCTFail()}catch{XCTAssertEqual(error as? CommentMutationError,.pending)}
        await c.wire.release();_=try await task.value;let requests=await c.wire.requests;XCTAssertEqual(requests.filter{$0.method == .post}.count,1)
    }
    func testBatchStopDoesNotSendUnsentRowsEvenAfterReopening() async throws {
        let a=TagWriteRow(),b=TagWriteRow(id:"43",name:"second"),a20=TagWriteRow(weight:20),b20=TagWriteRow(id:"43",name:"second",weight:20)
        let c=try context([.init(body:html([a,b])),.init(body:#"{"tagid":42}"#),.init(body:html([a20,b])),.init(body:html([a20,b])),.init(body:#"{"tagid":43}"#),.init(body:html([a20,b20]))],hold:2);defer{try? FileManager.default.removeItem(at:c.root)}
        let actions=try [action(c,row:a),action(c,row:b)],model=MyTagsWriteModel(service:c.service,sessions:c.sessions,scope:c.scope)
        await model.load();let task=Task{await model.submit(actions)};try await wait(c.wire);model.stopAfterCurrent();await c.wire.release();await task.value
        XCTAssertEqual(model.batch?.steps.map(\.state),[.confirmed,.draft]);let firstCount=await c.wire.requests.filter{$0.method == .post}.count;XCTAssertEqual(firstCount,1)
        let reopened = MyTagsWriteModel(service: c.service, sessions: c.sessions, scope: c.scope)
        await reopened.load()
        XCTAssertNil(reopened.batch)
        let total = await c.wire.requests.filter { $0.method == .post }.count
        XCTAssertEqual(total, 1)
    }

    func testUnknownStopsCurrentBatchAndUnrelatedTagCanBeSubmitted() async throws {
        let a=TagWriteRow(),b=TagWriteRow(id:"43",name:"second"),third=TagWriteRow(id:"44",name:"third")
        let a20=TagWriteRow(weight:20), third20=TagWriteRow(id:"44",name:"third",weight:20)
        let c=try context([.init(body:html([a,b,third])),.init(body:#"{"tagid":42}"#),.init(body:html([a20,b,third])),.init(body:html([a20,b,third])),.init(body:"",error:-1001),.init(body:html([a20,b,third])),.init(body:#"{"tagid":44}"#),.init(body:html([a20,b,third20]))])
        defer{try? FileManager.default.removeItem(at:c.root)}
        let model=MyTagsWriteModel(service:c.service,sessions:c.sessions,scope:c.scope);await model.load()
        let blocked = try action(c,row:b)
        await model.submit(try [action(c,row:a),blocked,action(c,row:third)])
        XCTAssertEqual(model.batch?.steps.map(\.state),[.confirmed,.unknown,.draft])
        await model.submit([blocked])
        let count=await c.wire.requests.count;XCTAssertEqual(count,5)
        await model.submit(try [action(c,row:third)])
        let total=await c.wire.requests.filter{$0.method == .post}.count
        XCTAssertEqual(total,3)
        XCTAssertEqual(model.batch?.steps.first?.state,.confirmed)
    }


    func testFreshMatchingSnapshotReconcilesUnknownAcrossSiteWithoutPosting() async throws {
        let c = try context([.init(body: html()), .init(body: "", error: -1001)])
        defer { try? FileManager.default.removeItem(at: c.root) }
        let mutation = try action(c)
        _ = try await perform(c, mutation)
        let eh = SessionScope(storage: StorageScope(accountID: c.scope.storage.accountID, site: .eh), generation: 2)
        await c.sessions.update(SessionState(scope: eh, authentication: .authenticated))
        let matching = try MyTagsParser().parse(HTTPResponse(
            requestID: UUID(), scope: eh, status: 200, headers: ["Content-Type": "text/html"],
            body: Data(html([.init(weight: 20)]).utf8), finalURL: URL(string: "https://e-hentai.org/mytags")!
        ), scope: eh, requestedSetID: "1")
        try await c.service.reconcile(MyTagsSnapshot(page: matching, fetchedAt: Date()), scope: eh)
        let signal = await c.signal.revision(scope: eh.storage)
        XCTAssertEqual(signal, 1)
        _ = try await c.store.stage([mutation], scope: eh)
        let total = await c.wire.requests.filter { $0.method == .post }.count
        XCTAssertEqual(total, 1)
    }

    func testScopeChangeAfterWriteDoesNotPublishOrNotifyNewUI() async throws {
        let c=try context([.init(body:html()),.init(body:#"{"tagid":42}"#)],hold:2);defer{try? FileManager.default.removeItem(at:c.root)}
        let model=MyTagsWriteModel(service:c.service,sessions:c.sessions,scope:c.scope);await model.load();let action=try action(c),task=Task{await model.submit([action])};try await wait(c.wire)
        await c.sessions.update(SessionState(scope:try c.scope.advanced(),authentication:.authenticated));await c.wire.release();await task.value
        XCTAssertNil(model.batch);XCTAssertNil(model.snapshot);let revision=await c.signal.revision(scope:c.scope.storage);XCTAssertEqual(revision,0)
        await c.sessions.update(SessionState(scope:c.scope,authentication:.authenticated))
        do { _ = try await c.store.stage([action], scope: c.scope); XCTFail("Expected unresolved target") }
        catch CommentMutationError.pending {}
    }
    func testCacheWriteFailureDoesNotResendConfirmedRemoteWrite() async throws {
        let c=try context([.init(body:html()),.init(body:#"{"tagid":42}"#),.init(body:html([.init(weight:20)]))],cacheIsFile:true);defer{try? FileManager.default.removeItem(at:c.root)}
        let result=try await perform(c,action(c));XCTAssertEqual(result.batch.steps[0].state,.confirmed);XCTAssertTrue(result.cacheSaveFailed)
        let requests=await c.wire.requests;XCTAssertEqual(requests.filter{$0.method == .post}.count,1)
    }



    func testRestartBlocksSubmittingTargetAndLeavesUnsentTargetAvailable() async throws {
        let c = try context([])
        defer { try? FileManager.default.removeItem(at: c.root) }
        let first = try action(c)
        let second = try action(c, row: TagWriteRow(id: "43", name: "second"))
        let batch = try await c.store.stage([first, second], scope: c.scope)
        _ = try await c.store.begin(batchID: batch.id, stepID: batch.steps[0].id, scope: c.scope)
        let reopened = MyTagsMutationStore(root: c.root.appendingPathComponent("operations"), sessions: c.sessions)
        do { _ = try await reopened.stage([first], scope: c.scope); XCTFail("Expected in-flight target protection") }
        catch CommentMutationError.pending {}
        _ = try await reopened.stage([second], scope: c.scope)
        let requests = await c.wire.requests
        XCTAssertTrue(requests.isEmpty)
    }

    private func abandonAddDuringPreflight(_ mutation: MyTagsMutation, in c: Context) async throws {
        let writer = MyTagsMutationStore(root: c.root.appendingPathComponent("operations"), sessions: c.sessions)
        let batch = try await writer.stage([mutation], scope: c.scope)
        _ = try await writer.begin(batchID: batch.id, stepID: batch.steps[0].id, scope: c.scope)
        // Releasing the last owner of this store closes its OS lock without finishing the attempt.
    }

    func testNewEditorManuallySubmitsInterruptedPreflightWithoutReplayingOnOpen() async throws {
        let row = TagWriteRow(id: "99", name: "new tag", weight: 5)
        let c = try context([.init(body: html([])), .init(body: "", status: 303, location: "/mytags"), .init(body: html([row]))])
        defer { try? FileManager.default.removeItem(at: c.root) }
        let mutation = MyTagsMutation.add(setID: "1", namespace: "other", original: "new tag",
                                        properties: try MyTagsProperties(watched: false, hidden: false, color: "", weight: 5))
        try await abandonAddDuringPreflight(mutation, in: c)
        let model = MyTagsWriteModel(service: c.service, sessions: c.sessions, scope: c.scope)
        await model.load()
        let before = await c.wire.requests
        XCTAssertTrue(model.canStage)
        XCTAssertTrue(before.isEmpty)
        await model.submit([mutation])
        XCTAssertEqual(model.batch?.steps.first?.state, .confirmed)
        let methods = await c.wire.requests.map(\.method)
        XCTAssertEqual(methods, [.get, .post, .get])
    }

    func testLegacyPendingAddWithoutDispatchMetadataCannotBeRetriedAfterRefresh() async throws {
        let c = try context([])
        defer { try? FileManager.default.removeItem(at: c.root) }
        let mutation = MyTagsMutation.add(setID: "1", namespace: "other", original: "new tag",
                                        properties: try MyTagsProperties(watched: false, hidden: false, color: "", weight: 5))
        try await abandonAddDuringPreflight(mutation, in: c)
        let file = c.root.appendingPathComponent("operations").appendingPathComponent(c.scope.storage.accountID.value.uuidString)
            .appendingPathComponent("pending.json")
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var tags = try XCTUnwrap(old["tags"] as? [[String: Any]])
        tags[0].removeValue(forKey: "preflightOnly")
        old["tags"] = tags
        try JSONSerialization.data(withJSONObject: old).write(to: file, options: .atomic)
        let model = MyTagsWriteModel(service: c.service, sessions: c.sessions, scope: c.scope)
        await model.load()
        await model.reconcile(try snapshot(c, html: html([])))
        await model.submit([mutation])
        let requests = await c.wire.requests
        XCTAssertTrue(model.canStage)
        XCTAssertNil(model.batch)
        XCTAssertTrue(requests.isEmpty)
    }

    func testIndependentStoreCannotRecoverLivePreflightOrReconcileLiveDispatch() async throws {
        for hold in [1, 2] {
            let c = try context([.init(body: html()), .init(body: "", error: -1001)], hold: hold)
            defer { try? FileManager.default.removeItem(at: c.root) }
            let other = MyTagsMutationStore(root: c.root.appendingPathComponent("operations"), sessions: c.sessions)
            let mutation = try action(c)
            let competing = try await other.stage([mutation], scope: c.scope)
            let batch = try await c.store.stage([mutation], scope: c.scope)
            let task = Task { try await c.service.perform(batchID: batch.id, stepID: batch.steps[0].id, scope: c.scope) }
            try await wait(c.wire)
            try await other.prepare(scope: c.scope)
            let matching = try snapshot(c, html: html([.init(weight: 20)]))
            let retired = try await other.reconcile(matching, scope: c.scope)
            XCTAssertFalse(retired)
            do {
                _ = try await other.begin(batchID: competing.id, stepID: competing.steps[0].id, scope: c.scope)
                XCTFail("Expected the live writer to retain its target")
            } catch CommentMutationError.pending {}
            do { _ = try await other.stage([mutation], scope: c.scope); XCTFail("Expected same-target protection") }
            catch CommentMutationError.pending {}
            _ = try await other.stage([action(c, row: .init(id: "43", name: "independent"))], scope: c.scope)
            await c.wire.release()
            let result = try await task.value
            XCTAssertEqual(result.batch.steps[0].state, .unknown)
            do { _ = try await other.stage([mutation], scope: c.scope); XCTFail("Expected unresolved dispatched attempt") }
            catch CommentMutationError.pending {}
            let methods = await c.wire.requests.map(\.method)
            XCTAssertEqual(methods, [.get, .post])
        }
    }

    func testScopeChangeDuringPreflightReleasesOriginalTargetWithoutPosting() async throws {
        let c = try context([.init(body: html())], hold: 1)
        defer { try? FileManager.default.removeItem(at: c.root) }
        let mutation = try action(c)
        let model = MyTagsWriteModel(service: c.service, sessions: c.sessions, scope: c.scope)
        await model.load()
        let task = Task { await model.submit([mutation]) }
        try await wait(c.wire)
        let next = try c.scope.advanced()
        await c.sessions.update(SessionState(scope: next, authentication: .authenticated))
        await c.wire.release()
        await task.value
        XCTAssertNil(model.batch)
        _ = try await c.store.stage([mutation], scope: next)
        let methods = await c.wire.requests.map(\.method)
        XCTAssertEqual(methods, [.get])
    }

    func testWatchedRefreshesOncePerNewConfirmedRevisionAndNoOtherScope() async throws {
        let repo=TagsWatchedRepo(),scope=SessionScope(storage:StorageScope(accountID:AccountID(UUID()),site:.ex),generation:1),model=LibrarySourcesViewModel(repository:repo)
        model.activate(scope:scope,authenticated:true);try await model.select(.watched,scope:scope)
        try await model.refreshWatchedAfterMyTags(revision:0,scope:scope);let original=await repo.calls;XCTAssertEqual(original,1)
        try await model.refreshWatchedAfterMyTags(revision:1,scope:scope);try await model.refreshWatchedAfterMyTags(revision:1,scope:scope)
        let refreshed=await repo.calls;XCTAssertEqual(refreshed,2)
        do{try await model.refreshWatchedAfterMyTags(revision:2,scope:scope.advanced());XCTFail()}catch{XCTAssertEqual(error as? AppError,.scopeMismatch)}
    }

    func testRefreshCannotClearAnAttemptInFlight() async throws {
        let c = try context([])
        defer { try? FileManager.default.removeItem(at: c.root) }
        let original = try action(c)
        let batch = try await c.store.stage([original], scope: c.scope)
        let step = try await c.store.begin(batchID: batch.id, stepID: batch.steps[0].id, scope: c.scope)
        try await c.store.markDispatch(step, previousTagIDs: nil, scope: c.scope)
        let matching = try page(c, rows: [.init(weight: 20)])
        let early = try await c.store.reconcile(MyTagsSnapshot(page: matching, fetchedAt: Date()), scope: c.scope)
        XCTAssertFalse(early)
        _ = try await c.store.finish(batchID: batch.id, step: step, state: .unknown, reason: .unconfirmed, latest: nil, scope: c.scope)
        let later = try await c.store.reconcile(MyTagsSnapshot(page: matching, fetchedAt: Date()), scope: c.scope)
        XCTAssertTrue(later)
    }

    private func setHTML(
        _ rows: [TagWriteRow] = [.init()], set: String = "1", catalog: [(String, String, Int)]? = nil, enabled: Bool = true
    ) -> String {
        let collectionList = catalog ?? [(set, "Set " + set, rows.count)]
        let options = collectionList.map { "<option value='\($0.0)' \($0.0 == set ? "selected" : "")>\($0.1) (\($0.2))</option>" }.joined()
        let simple = html(rows, set: set, catalog: collectionList.map { ($0.0, $0.2) })
        return simple.replacingOccurrences(of: "<select[^>]*>.*?</select>", with: """
        <form id='tagset_form' method='post' action=''>
          <select onchange='change_tagset(this.value)'>\(options)</select>
          <input type='hidden' id='tagset_action' name='tagset_action' value=''>
          <input type='hidden' id='tagset_name' name='tagset_name' value=''>
          <input type='checkbox' id='tagset_enable' name='tagset_enable' \(enabled ? "checked" : "")>
          <button type='button' onclick='do_tagset_update()'>Save</button>
          <button type='button' onclick='do_tagset_rename()'>Rename</button>
          <button type='button' onclick='do_tagset_create()'>Create</button>
        </form>
        """, options: .regularExpression)
    }

    private func snapshot(_ c: Context, html: String, set: String = "1") throws -> MyTagsSnapshot {
        let url = try EndpointBuilder().myTags(scope: c.scope, setID: set).url
        let response = try HTTPResponse(requestID: UUID(), scope: c.scope, status: 200, headers: ["Content-Type": "text/html"], body: Data(html.utf8), finalURL: url)
        return MyTagsSnapshot(page: try MyTagsParser().parse(response, scope: c.scope, requestedSetID: set), fetchedAt: Date())
    }

    func testCreateSelectsUniqueNewIDAndRenameKeepsThatIDAndTagRows() async throws {
        let before = setHTML()
        let catalog = [("1", "Set 1", 1), ("7", "Set 1", 1)]
        let added = setHTML(catalog: catalog)
        let newTarget = setHTML([.init(id: "99")], set: "7", catalog: catalog)
        let renamed = setHTML([.init(id: "99")], set: "7", catalog: [("1", "Set 1", 1), ("7", "Renamed", 1)])
        let c = try context([.init(body: before), .init(body: "", status: 303, location: "/mytags?tagset=7"), .init(body: added), .init(body: newTarget),
                             .init(body: newTarget), .init(body: "", status: 303), .init(body: renamed)])
        defer { try? FileManager.default.removeItem(at: c.root) }
        let model = MyTagsWriteModel(service: c.service, sessions: c.sessions, scope: c.scope)
        await model.load()
        await model.changeTagSet(.create(name: " Set 1 "), in: try snapshot(c, html: before))
        let created = try XCTUnwrap(model.snapshot)
        XCTAssertEqual(created.page.selectedSetID, "7")
        await model.changeTagSet(.rename(name: " Renamed "), in: created)
        XCTAssertEqual(model.snapshot?.page.selectedSetID, "7")
        XCTAssertEqual(model.snapshot?.page.sets.first { $0.id == "7" }?.name, "Renamed")
        XCTAssertEqual(model.snapshot?.page.entries.map(\.tagID), ["99"])
        let posts = await c.wire.requests.filter { $0.method == .post }
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(posts.last?.url.query, "tagset=7")
    }

    func testAmbiguousCreateRemainsUnknownAndDifferentCollectionCanStillToggle() async throws {
        let before = setHTML()
        let ambiguous = setHTML(catalog: [("1", "Set 1", 1), ("7", "Duplicate", 0), ("8", "Duplicate", 0)])
        let off = setHTML(enabled: false)
        let c = try context([.init(body: before), .init(body: "", status: 303), .init(body: ambiguous),
                             .init(body: before), .init(body: "", status: 303), .init(body: off)])
        defer { try? FileManager.default.removeItem(at: c.root) }
        let model = MyTagsWriteModel(service: c.service, sessions: c.sessions, scope: c.scope)
        let baseline = try snapshot(c, html: before)
        await model.load()
        await model.changeTagSet(.create(name: "Duplicate"), in: baseline)
        XCTAssertNil(model.snapshot)
        await model.reconcile(try snapshot(c, html: ambiguous))
        await model.changeTagSet(.create(name: "Duplicate"), in: baseline)
        XCTAssertNil(model.snapshot)
        await model.changeTagSet(.setEnabled(false), in: baseline)
        XCTAssertEqual(model.snapshot?.page.enabled, false)
        XCTAssertEqual(model.snapshot?.page.entries.map(\.tagID), ["42"])
        let posts = await c.wire.requests.filter { $0.method == .post }
        XCTAssertEqual(posts.count, 2)
    }

    func testRefreshReadsOtherCollectionToRetireUnknownRemoval() async throws {
        let before = [("1", 1), ("2", 0)]
        let after = [("1", 0), ("2", 0)]
        let c = try context([.init(body: html(catalog: before)), .init(body: "", error: -1001),
                             .init(body: html([], set: "2", catalog: after))])
        defer { try? FileManager.default.removeItem(at: c.root) }
        let removal = try MyTagsMutation.remove(base: XCTUnwrap(page(c, catalog: before).entries.first))
        let result = try await perform(c, removal)
        XCTAssertEqual(result.batch.steps[0].state, .unknown)
        let fresh = try snapshot(c, html: html([], catalog: after))
        try await c.service.reconcile(fresh, scope: c.scope)
        _ = try await c.store.stage([removal], scope: c.scope)
        let requests = await c.wire.requests
        XCTAssertEqual(requests.filter { $0.method == .post }.count, 1)
        XCTAssertEqual(requests.last?.url.query, "tagset=2")
    }

    func testOlderSnapshotCannotRetireNewerUnknownAttempt() async throws {
        let c = try context([.init(body: html()), .init(body: "", error: -1001)])
        defer { try? FileManager.default.removeItem(at: c.root) }
        let old = try snapshot(c, html: html([.init(weight: 20)]))
        let mutation = try action(c)
        _ = try await perform(c, mutation)
        try await c.service.reconcile(old, scope: c.scope)
        do { _ = try await c.store.stage([mutation], scope: c.scope); XCTFail("Expected same-target protection") }
        catch CommentMutationError.pending {}
    }

    func testToggleUsesCurrentSiteFormAndReadsEnabledStateFromCurrentSet() async throws {
        let off = setHTML(enabled: false), on = setHTML(enabled: true)
        let c = try context([.init(body: off), .init(body: "", status: 303), .init(body: on)])
        defer { try? FileManager.default.removeItem(at: c.root) }
        let cachedOnEX = try snapshot(c, html: off)
        let eh = SessionScope(storage: StorageScope(accountID: c.scope.storage.accountID, site: .eh), generation: 2)
        await c.sessions.update(SessionState(scope: eh, authentication: .authenticated))
        let model = MyTagsWriteModel(service: c.service, sessions: c.sessions, scope: eh)
        await model.load()
        await model.changeTagSet(.setEnabled(true), in: cachedOnEX)
        XCTAssertEqual(model.snapshot?.page.site, .eh)
        XCTAssertEqual(model.snapshot?.page.enabled, true)
        XCTAssertEqual(model.snapshot?.page.entries.map(\.tagID), ["42"])
        let requests = await c.wire.requests
        XCTAssertEqual(requests.map(\.method), [.get, .post, .get])
        XCTAssertTrue(requests.allSatisfy { $0.url.host == "e-hentai.org" })
    }

}
