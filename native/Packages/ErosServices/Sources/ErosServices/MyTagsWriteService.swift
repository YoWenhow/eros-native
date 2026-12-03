import Foundation
import ErosCore
import ErosNetworking

public struct MyTagsWriteResult:Sendable {
    public let batch:MyTagsMutationBatch
    public let snapshot:MyTagsSnapshot?
    public let cacheSaveFailed:Bool
}
struct MyTagsTagSetWriteResult: Sendable {
    enum Status: Sendable {
        case confirmed
        case rejected(MyTagsTagSetRejection?)
        case unknown
    }

    let status: Status
    var readback: MyTagsReadResult? = nil
}

private enum MyTagsPreflight:Error { case changed(MyTagsEntry?),alreadyPresent(MyTagsEntry) }
public actor MyTagsWriteService {
    public let store:MyTagsMutationStore
    private let reader:LiveMyTagsRepository
    private let cache:MyTagsCache
    private let client:HTTPClient
    private let sessions:any SessionProvider
    private let signal:MyTagsChangeSignal
    private var pending:Set<AccountID>=[]
    private let storageLease: StorageLease?
    public init(store:MyTagsMutationStore,reader:LiveMyTagsRepository,cache:MyTagsCache,client:HTTPClient,sessions:any SessionProvider,signal:MyTagsChangeSignal, storageLease: StorageLease? = nil) {
        self.storageLease = storageLease
        self.store=store;self.reader=reader;self.cache=cache;self.client=client;self.sessions=sessions;self.signal=signal
    }
    private func check(_ scope:SessionScope) async throws {
        try Task.checkCancellation();let value=try await sessions.current();guard value.scope==scope else { throw AppError.staleSession }
        guard value.authentication == .authenticated else { throw AppError.authenticationRequired };try Task.checkCancellation()
        try storageLease?.check()
    }
    private func allEntries(_ page:MyTagsPage,scope:SessionScope) async throws->[MyTagsEntry] {
        guard page.sets.count<=20,page.matchesDeclaredCount == true else { throw AppError.unsupportedContent }
        var entries=page.entries
        for set in page.sets where set.id != page.selectedSetID {
            let (_,other)=try await reader.source(scope:scope,setID:set.id)
            guard other.matchesDeclaredCount == true,Set(other.sets.map(\.id))==Set(page.sets.map(\.id)) else { throw AppError.parseMismatch }
            entries += other.entries
        }
        guard Set(entries.map(\.tagID)).count==entries.count else {throw AppError.parseMismatch}
        return entries
    }
    public func read(scope:SessionScope,setID:String) async throws->MyTagsReadResult {
        let value=try await reader.fetch(scope:scope,setID:setID);var failed=value.cacheSaveFailed
        do { try await cache.promoteIfCurrent(value.snapshot,scope:scope) } catch { try await check(scope);failed=true }
        return MyTagsReadResult(snapshot:value.snapshot,cacheSaveFailed:failed)
    }
    public func perform(batchID:UUID,stepID:UUID,scope:SessionScope) async throws->MyTagsWriteResult {
        do {
            let result = try await performTagEdit(batchID: batchID, stepID: stepID, scope: scope)
            let step = result.batch.steps.first { $0.id == stepID }
            let outcome: AppOperationOutcome = switch step?.state {
            case .confirmed where result.cacheSaveFailed: .recovered(.init("MY_TAGS_CACHE_WRITE_FAILED"))
            case .confirmed: .succeeded
            case .draft, .cancelled: .cancelled
            case .submitting, .unknown, nil: .unknown(.init("MY_TAGS_WRITE_UNCONFIRMED"))
            case .conflict where step?.reason == .alreadyPresent: .failed(.init("MY_TAGS_ALREADY_PRESENT"))
            case .conflict: .failed(.init("MY_TAGS_EDIT_CONFLICT"))
            case .rejected where step?.reason == .unavailable: .failed(.init("MY_TAGS_WRITE_UNAVAILABLE"))
            case .rejected where step?.reason == .unconfirmed: .failed(.init("MY_TAGS_RECORD_WRITE_FAILED"))
            case .rejected: .failed(.init("MY_TAGS_WRITE_REFUSED"))
            }
            AppLog.shared.scheduleOperation(area: "myTags", phase: "editTag", outcome: outcome)
            return result
        } catch {
            AppLog.shared.scheduleOperation(area: "myTags", phase: "editTag", outcome: Self.failedWrite(error))
            throw error
        }
    }

    private static func failedWrite(_ error: any Error) -> AppOperationOutcome {
        if error as? CommentMutationError == .pending { return .failed(.init("MY_TAGS_WRITE_BUSY")) }
        return .ended(with: error)
    }

    private func performTagEdit(batchID: UUID, stepID: UUID, scope: SessionScope) async throws -> MyTagsWriteResult {
        try storageLease?.admit()
        defer { storageLease?.finish() }
        guard pending.insert(scope.storage.accountID).inserted else { throw CommentMutationError.pending };defer { pending.remove(scope.storage.accountID) }
        let step=try await store.begin(batchID:batchID,stepID:stepID,scope:scope),action=step.action
        var state:MyTagsMutationState = .unknown,reason:MyTagsMutationReason? = .unconfirmed,latest:MyTagsEntry?,snapshot:MyTagsSnapshot?,cacheFailed=false,dispatched=false
        do {
            try await check(scope)
            var (source,page)=try await reader.source(scope:scope,setID:action.setID)
            snapshot=MyTagsSnapshot(page:page,fetchedAt:Date())
            if let base=action.base {
                let current=page.entries.first{$0.tagID==base.tagID}
                guard current==base else { throw MyTagsPreflight.changed(current) }
            }
            var beforeIDs=Set<String>()
            if case .add=action {
                let entries=try await allEntries(page,scope:scope)
                if let existing=entries.first(where:{$0.canonicalName==action.canonical}) { throw MyTagsPreflight.alreadyPresent(existing) }
                beforeIDs=Set(entries.map(\.tagID))
                if page.sets.count>1 {
                    let catalog=Set(page.sets.map(\.id))
                    (source,page)=try await reader.source(scope:scope,setID:action.setID)
                    guard page.matchesDeclaredCount==true,Set(page.sets.map(\.id))==catalog else { throw MyTagsPreflight.changed(nil) }
                    if let existing=page.entries.first(where:{$0.canonicalName==action.canonical}) { throw MyTagsPreflight.alreadyPresent(existing) }
                    beforeIDs.formUnion(page.entries.map(\.tagID))
                }
            }
            let parser=MyTagsWriteParser(),builder=EndpointBuilder(policy:client.classifier.policy),post:HTTPRequest
            switch action {
            case .update(let base,_):
                guard try parser.allowsUpdate(source,scope:scope,tagID:base.tagID) else { throw AppError.accessDenied }
                post=try builder.myTagsUpdate(action,scope:scope,api:parser.api(source,scope:scope))
            case .add,.remove: post=try builder.myTagsForm(action,scope:scope,form:parser.form(source,scope:scope))
            }
            try client.classifier.policy.validate(post)
            try await check(scope)
            let baseline: Set<String>?
            if case .add = action { baseline = beforeIDs } else { baseline = nil }
            try await store.markDispatch(step, previousTagIDs: baseline, scope: scope)
            try await check(scope)
            dispatched=true
            let reply=try await client.transport.send(request:post)
            guard reply.requestID==post.id,reply.scope==scope,reply.finalURL==post.url else { throw AppError.staleSession }
            if [401,403,429].contains(reply.status) { state = .rejected;reason = .refused }
            else {
                var acknowledged=true
                switch action {
                case .update(let base,_):
                    try client.classifier.validate(reply,request:post,kind:.myTagsMutationJSON,now:await client.clock.now())
                    let object=try JSONSerialization.jsonObject(with:reply.body) as? [String:Any]
                    if object?["error"] != nil || object?["login"] != nil { state = .rejected;reason = .refused;acknowledged=false }
                    else { acknowledged=(try? parser.updateReceipt(reply.body,tagID:base.tagID))==true }
                case .add,.remove:
                    guard [200,302,303].contains(reply.status) else { throw AppError.httpStatus(reply.status) }
                    if let raw=ResponseClassifier.header("location",in:reply),let target=URL(string:raw,relativeTo:post.url)?.absoluteURL {
                        if client.classifier.policy.isLogin(target) { state = .rejected;reason = .refused }
                        else { try client.classifier.policy.validate(target,scope:scope);guard target.path=="/mytags" else { throw AppError.accessDenied } }
                    }
                }
                if state != .rejected {
                    let result=try await read(scope:scope,setID:action.setID);snapshot=result.snapshot;cacheFailed=result.cacheSaveFailed
                    let after=result.snapshot.page;let matches:Bool
                    switch action {
                    case .update(let base,let props):
                        matches=after.entries.first(where:{$0.tagID==base.tagID}).map{$0.canonicalName==base.canonicalName && (try? MyTagsProperties(entry:$0))==props} ?? false
                    case .add(_,_,_,let props):
                        let added=after.entries.filter{$0.canonicalName==action.canonical && !beforeIDs.contains($0.tagID) && (try? MyTagsProperties(entry:$0))==props}
                        matches=added.count==1
                    case .remove(let base): matches=try await !allEntries(after,scope:scope).contains(where:{$0.tagID==base.tagID})
                    }
                    if acknowledged && matches { state = .confirmed;reason=nil }
                }
            }
        } catch MyTagsPreflight.changed(let current) { state = .conflict;reason = .changed;latest=current }
        catch MyTagsPreflight.alreadyPresent(let current) { state = .conflict;reason = .alreadyPresent;latest=current }
        catch {
            if !dispatched { state=(error is CancellationError || error as? AppError == .cancelled) ? .draft : .rejected;reason=state == .draft ? .cancelled : .unavailable }
            else { state = .unknown;reason = .unconfirmed }
        }
        var batch=MyTagsMutationBatch(id:batchID,generation:scope.generation,steps:[step])
        do { batch=try await store.finish(batchID:batchID,step:step,state:state,reason:reason,latest:latest,scope:scope,dispatched:dispatched) }
        catch { if let i=batch.steps.firstIndex(where:{$0.id==stepID}) { batch.steps[i].state=dispatched ? .unknown : .rejected;batch.steps[i].reason = .unconfirmed } }
        if batch.steps.first(where:{$0.id==stepID})?.state == .confirmed,(try? await sessions.current().scope)==scope { await signal.confirmed(scope:scope.storage) }
        return MyTagsWriteResult(batch:batch,snapshot:snapshot,cacheSaveFailed:cacheFailed)
    }
    func reconcile(_ snapshot: MyTagsSnapshot, scope: SessionScope) async throws {
        try await check(scope)
        var allTagIDs: Set<String>?
        let owner = scope.storage.accountID
        if !pending.contains(owner), try await store.removalsNeedingReadback(snapshot, scope: scope),
           let entries = try? await allEntries(snapshot.page, scope: scope) {
            allTagIDs = Set(entries.map(\.tagID))
        }
        if try await store.reconcile(snapshot, scope: scope, allTagIDs: allTagIDs), (try? await sessions.current().scope) == scope {
            await signal.confirmed(scope: scope.storage)
        }
    }

    func changeTagSet(
        _ requestedAction: MyTagsTagSetAction, in snapshot: MyTagsSnapshot, scope: SessionScope
    ) async throws -> MyTagsTagSetWriteResult {
        let phase: StaticString = switch requestedAction {
        case .create: "createTagSet"
        case .rename: "renameTagSet"
        case .setEnabled: "setTagSetEnabled"
        }
        do {
            let result = try await performTagSetChange(requestedAction, in: snapshot, scope: scope)
            let outcome: AppOperationOutcome = switch result.status {
            case .confirmed where result.readback?.cacheSaveFailed == true: .recovered(.init("MY_TAGS_CACHE_WRITE_FAILED"))
            case .confirmed: .succeeded
            case .unknown: .unknown(.init("MY_TAG_SET_WRITE_UNCONFIRMED"))
            case .rejected(.collectionLimit): .failed(.init("MY_TAG_SET_LIMIT"))
            case .rejected(.invalidName): .failed(.init("MY_TAG_SET_INVALID_NAME"))
            case .rejected(.createUnavailable), .rejected(.actionUnavailable): .failed(.init("MY_TAG_SET_ACTION_UNAVAILABLE"))
            case .rejected(nil): .failed(.init("MY_TAG_SET_WRITE_REFUSED"))
            }
            AppLog.shared.scheduleOperation(area: "myTags", phase: phase, outcome: outcome)
            return result
        } catch {
            AppLog.shared.scheduleOperation(area: "myTags", phase: phase, outcome: Self.failedWrite(error))
            throw error
        }
    }

    private func performTagSetChange(
        _ requestedAction: MyTagsTagSetAction, in snapshot: MyTagsSnapshot, scope: SessionScope
    ) async throws -> MyTagsTagSetWriteResult {
        try storageLease?.admit()
        defer { storageLease?.finish() }
        let owner = scope.storage.accountID
        guard pending.insert(owner).inserted else { throw CommentMutationError.pending }
        defer { pending.remove(owner) }
        try await check(scope)

        let action = try requestedAction.normalized()
        let setID = snapshot.page.selectedSetID
        try await store.checkTagSetTarget(action, setID: setID, scope: scope)
        let (source, before) = try await reader.source(scope: scope, setID: setID)
        let attempt = MyTagsTagSetAttempt(action: action, page: before)
        if attempt.confirmedSetID(in: before) != nil {
            let readback = MyTagsReadResult(snapshot: MyTagsSnapshot(page: before, fetchedAt: Date()))
            return MyTagsTagSetWriteResult(status: .confirmed, readback: readback)
        }
        switch action {
        case .create: break
        case .rename:
            guard before.sets.first(where: { $0.id == setID })?.name
                    == snapshot.page.sets.first(where: { $0.id == setID })?.name else { throw AppError.staleSession }
        case .setEnabled:
            guard let enabled = before.enabled, enabled == snapshot.page.enabled else { throw AppError.staleSession }
        }
        let parser = MyTagsWriteParser()
        let builder = EndpointBuilder(policy: client.classifier.policy)
        let form: MyTagsTagSetForm
        do { form = try parser.tagSetForm(source, scope: scope, setID: setID, action: action) }
        catch let reason as MyTagsTagSetRejection { return MyTagsTagSetWriteResult(status: .rejected(reason)) }
        catch AppError.accessDenied {
            let reason = (try? parser.tagSetRejection(source, scope: scope)) ?? nil
            return MyTagsTagSetWriteResult(status: .rejected(reason))
        }
        let post = try builder.myTagsTagSet(action, scope: scope, setID: setID, form: form)
        try client.classifier.policy.validate(post)
        try await store.beginTagSet(attempt, scope: scope)
        var dispatched = false
        do {
            try await check(scope)
            dispatched = true
            let reply = try await client.transport.send(request: post)
            try await check(scope)
            guard reply.requestID == post.id, reply.scope == scope, reply.finalURL == post.url else { throw AppError.staleSession }
            if [401, 403, 429].contains(reply.status) {
                try await store.finishTagSet(attempt, resolved: true, scope: scope)
                return MyTagsTagSetWriteResult(status: .rejected(nil))
            }
            guard [200, 302, 303].contains(reply.status) else { throw AppError.httpStatus(reply.status) }
            if let raw = ResponseClassifier.header("location", in: reply),
               let target = URL(string: raw, relativeTo: post.url)?.absoluteURL {
                if client.classifier.policy.isLogin(target) {
                    try await store.finishTagSet(attempt, resolved: true, scope: scope)
                    return MyTagsTagSetWriteResult(status: .rejected(nil))
                }
                try client.classifier.policy.validate(target, scope: scope)
                guard target.path == "/mytags" else { throw AppError.accessDenied }
            }
            if reply.status == 200, let reason = try? parser.tagSetRejection(reply, scope: scope) {
                try await store.finishTagSet(attempt, resolved: true, scope: scope)
                return MyTagsTagSetWriteResult(status: .rejected(reason))
            }

            let after = try await read(scope: scope, setID: setID)
            guard let confirmedID = attempt.confirmedSetID(in: after.snapshot.page) else { throw AppError.parseMismatch }
            let result = confirmedID == setID ? after : try await read(scope: scope, setID: confirmedID)
            guard attempt.confirmedSetID(in: result.snapshot.page) == confirmedID else { throw AppError.parseMismatch }
            try await store.finishTagSet(attempt, resolved: true, scope: scope)
            if (try? await sessions.current().scope) == scope { await signal.confirmed(scope: scope.storage) }
            return MyTagsTagSetWriteResult(status: .confirmed, readback: result)
        } catch {
            try? await store.finishTagSet(attempt, resolved: !dispatched, scope: scope)
            if !dispatched { throw error }
            return MyTagsTagSetWriteResult(status: .unknown)
        }
    }
}
