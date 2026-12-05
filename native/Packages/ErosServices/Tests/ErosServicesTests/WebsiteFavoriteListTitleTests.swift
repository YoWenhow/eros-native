import Foundation
import Testing
import ErosCore
import ErosNetworking
import ErosServices

private actor WebsiteFavoriteTitleTransport: HTTPTransport {
    static let parsing = ParsingPolicy(ehHost: "eh.example.invalid", exHost: "ex.example.invalid")
    private(set) var lists: [HTTPRequest] = []
    private(set) var metadata: [HTTPRequest] = []
    private var omitNextMetadata = false
    private var hold = false
    private var held: CheckedContinuation<Void, Never>?
    private var checkpoint: CheckedContinuation<Bool, Never>?
    private var finished = false

    func omitMetadataOnce() { omitNextMetadata = true }

    func holdNextMetadata() {
        hold = true
        finished = false
    }

    func waitForHeldMetadata() async -> Bool {
        if held != nil { return true }
        if finished { return false }
        return await withCheckedContinuation { checkpoint = $0 }
    }

    func finishOperation() {
        finished = true
        checkpoint?.resume(returning: false)
        checkpoint = nil
    }

    func releaseMetadata() {
        held?.resume()
        held = nil
    }

    func send(request: HTTPRequest) async throws -> HTTPResponse {
        let content: (String, Data)
        switch request.url.path {
        case "/favorites.php":
            lists.append(request)
            let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems
            let continuation = query?.contains(URLQueryItem(name: "next", value: "43")) == true
            content = ("text/html", Data(Self.list(continuation: continuation).utf8))
        case "/api.php":
            metadata.append(request)
            guard let body = request.body,
                  let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  json["method"] as? String == "gdata",
                  let entries = json["gidlist"] as? [[Any]] else { throw AppError.invalidInput }
            if hold {
                hold = false
                await withCheckedContinuation { continuation in
                    held = continuation
                    checkpoint?.resume(returning: true)
                    checkpoint = nil
                }
            }
            if omitNextMetadata {
                omitNextMetadata = false
                content = ("application/json", Data(#"{"gmetadata":[]}"#.utf8))
            } else {
                let records: [[String: Any]] = try entries.map { entry in
                    guard entry.count == 2, let id = entry[0] as? Int, let token = entry[1] as? String
                    else { throw AppError.invalidInput }
                    let japanese = switch id {
                    case 42: "最初の作品"
                    case 44: "次の作品"
                    default: ""
                    }
                    return ["gid": id, "token": token, "title": "Original \(id)", "title_jpn": japanese]
                }
                content = ("application/json", try JSONSerialization.data(withJSONObject: ["gmetadata": records]))
            }
        default:
            throw AppError.notFound
        }
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: 200,
            headers: ["Content-Type": content.0], body: content.1, finalURL: request.url)
    }

    private static func list(continuation: Bool) -> String {
        let groups = (0...9).map { group in
            "<div class='fp' onclick=\"document.location='/favorites.php?favcat=\(group)'\"><div>3</div><div></div><div>Group \(group)</div></div>"
        }.joined()
        let ids = continuation ? [44] : [42, 43]
        let rows = ids.map { id in
            "<tr><td class='gl1c glcat'><div>Non-H</div></td><td class='gl3c glname'><a href='/g/\(id)/synthetic\(id)/'><div class='glink'>List title \(id)</div></a></td></tr>"
        }.joined()
        let navigation = continuation ? "" : "<div class='searchnav'><a id='unext' href='/favorites.php?next=43'>Next</a></div>"
        return "<html><body><div class='ido'><div class='nosel'>\(groups)</div><table class='itg'><tbody>\(rows)</tbody></table>\(navigation)</div></body></html>"
    }
}

@MainActor struct WebsiteFavoriteListTitleTests {
    private let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)

    private func makeModel() -> (RemoteFavoritesViewModel, MutableSessionProvider, WebsiteFavoriteTitleTransport) {
        let transport = WebsiteFavoriteTitleTransport()
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let policy = NetworkPolicy(parsing: WebsiteFavoriteTitleTransport.parsing)
        let titlePolicy = NetworkPolicy(parsing: WebsiteFavoriteTitleTransport.parsing, allowGalleryTitleReads: true)
        let repo = LiveFavoritesRepository(client: HTTPClient(transport: transport, policy: policy), sessions: sessions,
            policy: policy, titleClient: HTTPClient(transport: transport, policy: titlePolicy))
        return (RemoteFavoritesViewModel(repository: repo, scope: scope), sessions, transport)
    }

    @Test func publishesJapaneseOrConfirmedOriginalOnFirstAndContinuationPages() async throws {
        let (model, _, transport) = makeModel()
        await transport.holdNextMetadata()
        let first = Task {
            await model.loadOnAppearance(group: "3", titleQuery: "test", prefersJapaneseTitles: true)
            await transport.finishOperation()
        }
        #expect(await transport.waitForHeldMetadata())
        #expect(model.loading)
        #expect(model.items.isEmpty)
        #expect(model.pagesLoaded == 0)
        await transport.releaseMetadata()
        await first.value

        #expect(model.items.map { $0.displayTitle(preferred: .japanese) } == ["最初の作品", "Original 43"])
        #expect(model.items.allSatisfy { $0.sourceTitles != nil })
        #expect(model.items.map(\.title) == ["List title 42", "List title 43"])
        let cursor = try #require(model.next)
        let firstItems = model.items

        await transport.omitMetadataOnce()
        await model.more()
        #expect(model.error == .parseMismatch)
        #expect(model.items == firstItems)
        #expect(model.next == cursor)

        await transport.holdNextMetadata()
        let next = Task {
            await model.retry()
            await transport.finishOperation()
        }
        #expect(await transport.waitForHeldMetadata())
        #expect(model.items == firstItems)
        #expect(model.next == cursor)
        await transport.releaseMetadata()
        await next.value
        #expect(model.items.map { $0.displayTitle(preferred: .japanese) } == ["最初の作品", "Original 43", "次の作品"])
        #expect(model.pagesLoaded == 2)
        #expect(model.next == nil)
        let requests = await transport.metadata
        #expect(requests.count == 3)
        #expect(requests.allSatisfy { $0.scope == scope && $0.url.host == "ex.example.invalid" })
        let lists = await transport.lists
        let continued = lists.suffix(2).map { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems }
        #expect(continued.allSatisfy { $0?.contains(URLQueryItem(name: "next", value: "43")) == true })
        #expect(continued.allSatisfy { $0?.contains(URLQueryItem(name: "favcat", value: "3")) == true })
        #expect(continued.allSatisfy { $0?.contains(URLQueryItem(name: "f_search", value: "title:\"test\"")) == true })
    }

    @Test func oldTitleReplyDoesNotReplaceNewSelectionInOriginalMode() async {
        let (model, _, transport) = makeModel()
        await transport.holdNextMetadata()
        let old = Task {
            await model.loadOnAppearance(group: "3", titleQuery: "old", prefersJapaneseTitles: true)
            await transport.finishOperation()
        }
        #expect(await transport.waitForHeldMetadata())
        await model.refresh(group: "4", titleQuery: "new", prefersJapaneseTitles: false)
        let current = model.queryID
        let original = model.items
        #expect(original.map(\.title) == ["List title 42", "List title 43"])
        #expect(original.allSatisfy { $0.sourceTitles == nil })
        await transport.releaseMetadata()
        await old.value

        #expect(model.queryID == current)
        #expect(model.groupID == "4")
        #expect(model.titleQuery == "new")
        #expect(model.items == original)
        #expect(model.error == nil)
        #expect(await transport.metadata.count == 1)
    }

    @Test func offlineSessionDoesNotReadWebsiteFavoritesOrTitles() async {
        let (model, sessions, transport) = makeModel()
        await sessions.update(SessionState(scope: scope, authentication: .authenticated, permitsNetwork: false))
        await model.loadOnAppearance(group: "3", prefersJapaneseTitles: true)
        #expect(model.error == .authenticationRequired)
        #expect(model.items.isEmpty)
        #expect(await transport.lists.isEmpty)
        #expect(await transport.metadata.isEmpty)
    }
}
