import Foundation

/// Run on macOS: swiftc app/ConnectorAPI.swift app/ConnectionStore.swift app/OAuthCredentials.swift app/RepositoryWorkflow.swift app/ProductionRuntime.swift tests/ConnectorChecks.swift -o /tmp/hermes-connector-checks && /tmp/hermes-connector-checks
private final class Stub: URLProtocol, @unchecked Sendable {
    static var calls = 0
    static var race = false
    static var created = 0
    static var checkAccess = true
    static var statusCode = 200
    static var reviewDecision: String? = "APPROVED"
    static var mergeState = "CLEAN"
    static var pendingReviews = 0
    static var isDraft = false
    static var historyFixture = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let token = request.value(forHTTPHeaderField: "Authorization")
        let url = request.url!
        var payload: Any
        var headers = [String: String]()
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                data.append(contentsOf: buf.prefix(n))
            }
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if url.host == "slack.com" {
            precondition(token == "Bearer xoxp-test")
        } else {
            precondition(url.host == "api.github.com" && token == "Bearer github_pat_test")
        }
        var status = 200
        let pull: [String: Any] = ["number": 3, "title": "Review this", "head": ["sha":"expected","ref":"new","repo":["full_name":"demo/project"]], "base":["ref":"main","sha":"base"]]
        let promotion: [String: Any] = ["number": 4, "title":"Release", "head":["sha":"mainsha","ref":"main","repo":["full_name":"demo/project"]], "base":["ref":"prod","sha":"prodsha"]]
        switch (request.httpMethod, url.path) {
        case ("POST", "/api/auth.test"):
            headers["X-OAuth-Scopes"] = "chat:write"
            payload = ["ok": true, "user": "test-user", "user_id": "U123", "team": "Workspace", "team_id": "T123"]
        case ("POST", "/api/chat.postMessage"):
            if body["channel"] as? String == "D123" {
                precondition(body["text"] as? String == "https://github.com/demo/project/pull/3")
            } else { precondition(body["channel"] as? String == "C123" && body["text"] as? String == "hello") }
            precondition(body["username"] == nil)
            payload = ["ok": true]
        case ("POST", "/api/conversations.open"):
            precondition(body["users"] as? String == "U123")
            payload = ["ok":true,"channel":["id":"D123"]]
        case ("GET", "/repos/demo/project/commits/expected/check-runs"):
            payload = ["check_runs":[["id":1,"status":"completed","conclusion":"success"],["id":2,"status":"in_progress"]]]
            if !Self.checkAccess { status = 403; payload = ["message":"Resource not accessible by integration"] }
        case ("GET", "/repos/demo/project/commits/expected/statuses"):
            payload = [["context":"lint","state":"failure"],["context":"lint","state":"pending"]]
            status = Self.statusCode
            if status != 200 { payload = ["message": status == 403 ? "Resource not accessible by integration" : "Try later"] }
        case ("GET", "/user"): payload = ["login": "test-user"]
        case ("GET", "/user/installations"):
            payload = ["installations": [["id": 42, "account": ["type":"Organization","login":"demo"]], ["id":43,"account":["type":"User","login":"other"]]]]
        case ("GET", "/user/installations/42/repositories"):
            payload = ["repositories":[["name":"project","full_name":"demo/project"],["name":"outside","full_name":"other/outside"]]]
        case ("GET", "/user/installations/43/repositories"):
            payload = ["repositories":[["name":"personal","full_name":"other/personal"]]]
        case ("GET", "/api/users.conversations"):
            payload = ["ok": true, "channels":[["id":"C123","name":"general","is_archived":false]]]
        case ("POST", "/graphql"):
            if (body["query"] as? String)?.contains("pullRequest(number:") == true {
                let vars = body["variables"] as! [String: Any]
                precondition(vars["number"] as? Int == 3 && vars["repo"] as? String == "project")
                let info: [String: Any] = [
                    "state": "OPEN", "baseRefName": "main", "headRefOid": "expected", "isDraft": Self.isDraft, "mergeable": "MERGEABLE",
                    "mergeStateStatus": Self.mergeState, "reviewDecision": Self.reviewDecision as Any,
                    "reviewRequests": ["totalCount": Self.pendingReviews], "comments": ["totalCount": 0],
                    "latestOpinionatedReviews": ["totalCount": 1, "nodes": [["state": "APPROVED"]]]
                ]
                payload = ["data": ["repository": ["pullRequest": info]]]
                break
            }
            let vars = body["variables"] as! [String: String]
            precondition(vars["repo"] == "project" && vars["org"] == "demo")
            let first = vars["after"] == nil
            if Self.historyFixture {
                let now = ISO8601DateFormatter().string(from: Date())
                if (body["query"] as? String)?.contains("states:MERGED") == true {
                    let nodes = [["headRefOid": first ? "old-tip" : "squashed", "updatedAt": now]]
                    let info: [String: Any] = ["hasNextPage": first, "endCursor": "page2"]
                    payload = ["data": ["repository": ["pullRequests": ["nodes": nodes, "pageInfo": info]]]]
                } else {
                    let names = ["main", "squashed", "contained", "pushed-again", "fresh"]
                    let refs = names.map { ["name": $0, "target": ["oid": $0, "committedDate": now]] as [String: Any] }
                    payload = ["data": ["repository": ["refs": ["nodes": refs, "pageInfo": ["hasNextPage": false]]]]]
                }
                break
            }
            let branch = ["name": first ? "old" : "new", "target": ["oid": first ? "old-tip" : "expected", "committedDate": first ? "2024-01-01T00:00:00Z" : "2025-02-01T00:00:00Z"]] as [String: Any]
            let page: [String: Any] = ["hasNextPage": first, "endCursor": "next"]
            payload = ["data": ["repository": ["refs": ["pageInfo": page, "nodes": [branch]]]]]
        case ("GET", "/repos/demo/project/compare/main...contained"): payload = ["ahead_by": 0]
        case ("GET", "/repos/demo/project/compare/main...pushed-again"),
             ("GET", "/repos/demo/project/compare/main...fresh"): payload = ["ahead_by": 2]
        case ("GET", "/repos/demo/project/pulls"): payload = Self.race && Self.created > 1 ? [pull, promotion] : [pull]
        case ("POST", "/repos/demo/project/pulls"):
            Self.created += 1
            if Self.race {
                precondition(body["head"] as? String == "main" && body["base"] as? String == "prod")
                status = 422; payload = ["message":"Already open"]
            } else {
                precondition(body["head"] as? String == "new" && body["base"] as? String == "main")
                payload = pull
            }
        case ("POST", "/repos/demo/project/pulls/3/requested_reviewers"):
            precondition(body["reviewers"] as? [String] == ["reviewer"])
            payload = pull
        case ("PUT", "/repos/demo/project/pulls/3/merge"):
            precondition(body["sha"] as? String == "expected" && body["merge_method"] as? String == "squash")
            payload = ["merged": true, "message": "Merged"]
        default: fatalError("Unexpected request")
        }
        Self.calls += 1
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: payload))
        client!.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main enum ConnectorChecks {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        let api = ConnectorAPI(session: URLSession(configuration: config))
        do { _ = try await api.connectSlack(token: "xoxb-test", workspace: "T123"); fatalError("Accepted bot token") } catch is ConnectorError {}
        do { _ = try await api.connectSlack(token: "xoxp-test", workspace: "T999"); fatalError("Accepted different workspace") } catch is ConnectorError {}
        let slack = try await api.connectSlack(token: "xoxp-test", workspace: "T123")
        try await api.send("hello", channel: "C123", using: slack)
        let channels = try await api.channels(slack)
        precondition(channels.map(\.id) == ["C123"])
        let token = "github_pat_test"
        let installs = try await api.installations(token)
        precondition(installs.map(\.id) == [42, 43])
        let repos = try await api.repositories(installs[0], token: token)
        precondition(repos == ["project"])
        let personalRepos = try await api.repositories(installs[1], token: token)
        precondition(personalRepos == ["personal"])
        let github = Connection(user: try await api.githubUser(token), scope: "demo", scopeID: "demo", repos: repos, token: token)
        let previous = Stub.calls
        do { _ = try await api.openPulls("another", github); fatalError("Accepted unselected repo") } catch is ConnectorError {}
        precondition(previous == Stub.calls)
        let branches = try await api.recentBranches("project", github)
        precondition(branches.map(\.name) == ["new","old"])
        let pulls = try await api.openPulls("project", github)
        precondition(pulls.map(\.number) == [3])
        let p = try await api.createPull(repo: "project", head: "new", base: "main", title: "Review this", connection: github)
        try await api.requestReview(repo: "project", pull: p, users: ["reviewer"], connection: github)
        try await api.merge(repo: "project", pull: p, method: "squash", connection: github)

        let reused = try await api.ensurePull(repo: "project", head: "new", base: "main", connection: github)
        precondition(reused.number == 3 && Stub.created == 1)
        Stub.race = true
        let promotion = try await api.ensurePull(repo: "project", head: "main", base: "prod", connection: github)
        precondition(promotion.number == 4 && Stub.created == 2)
        let checks = try await api.checks(repo:"project", pull:p, connection:github)
        precondition(checks.passed == 1 && checks.pending == 1 && checks.failed == 1)
        Stub.statusCode = 403
        let partial = try await api.checks(repo: "project", pull: p, connection: github)
        precondition(partial.passed == 1 && partial.pending == 1 && partial.missingPermissions == ["Commit statuses"])
        Stub.checkAccess = false
        let denied = try await api.checks(repo: "project", pull: p, connection: github)
        precondition(denied.summary == "Read access needed · Checks, Commit statuses")
        Stub.statusCode = 503
        let outage = try await api.checks(repo: "project", pull: p, connection: github)
        precondition(outage.summary.contains("Commit statuses unavailable"))
        precondition(CheckCounts().summary == "No checks reported")

        func readiness() async throws -> PullReadiness { try await api.pullReadiness(repo: "project", pull: p, connection: github) }
        let approved = try await readiness()
        precondition(approved.review == .approved && approved.merge == .ready)
        let green = CheckCounts(passed: 2)
        precondition(approved.readyForPrimaryMerge(checks: green))
        precondition(approved.readyForPrimaryMerge(checks: CheckCounts(passed: 2, skipped: 1)))
        for incomplete in [nil, CheckCounts(), CheckCounts(skipped: 1), checks, partial, denied, outage,
                           CheckCounts(passed: 1, pending: 1), CheckCounts(passed: 1, failed: 1),
                           CheckCounts(passed: 1, missingPermissions: ["Checks"]), CheckCounts(passed: 1, unavailable: ["Checks"])] {
            precondition(!approved.readyForPrimaryMerge(checks: incomplete))
        }
        Stub.pendingReviews = 1
        let requested = try await readiness()
        precondition(!requested.readyForPrimaryMerge(checks: green))
        Stub.pendingReviews = 0
        Stub.mergeState = "BLOCKED"; Stub.reviewDecision = "REVIEW_REQUIRED"
        let required = try await readiness()
        precondition(required.review == .required && required.merge == .blocked)
        Stub.reviewDecision = "CHANGES_REQUESTED"; Stub.mergeState = "DIRTY"
        let conflicts = try await readiness()
        precondition(conflicts.review == .changes && conflicts.merge == .conflicts)
        Stub.reviewDecision = nil; Stub.mergeState = "UNKNOWN"; Stub.pendingReviews = 1
        let rerequested = try await readiness()
        precondition(rerequested.review == .requested && rerequested.merge == .unknown)
        Stub.pendingReviews = 0; Stub.isDraft = true
        let draft = try await readiness()
        precondition(draft.review == .approved && draft.merge == .draft)
        for status in [required, conflicts, rerequested, draft] { precondition(!status.readyForPrimaryMerge(checks: green)) }
        let boundary = ISO8601DateFormatter().date(from: "2025-02-03T00:00:00Z")!
        let activity = RepoActivity(branches: branches, pulls: pulls)
        precondition(activity.recent(at: boundary).map(\.name) == ["new"])
        precondition(activity.recent(at: boundary.addingTimeInterval(1)).isEmpty)
        precondition(activity.pull(head:"new", base:"main", fullName:"another/project") == nil)
        let mixed = RepoActivity(branches: branches, pulls: [p, promotion])
        let queue = mixed.queue(fullName: "DEMO/project", at: boundary)
        precondition(queue.map(\.id) == ["section:open", "head:new", "section:branches"])
        let unmatched = RepoActivity(branches: branches, pulls: [promotion])
        precondition(unmatched.queue(fullName: "demo/project", at: boundary).map(\.id) == ["section:open", "section:branches", "head:new"])
        precondition(mixed.queue(fullName: "demo/project", at: boundary.addingTimeInterval(1)).map(\.id) == queue.map(\.id))
        func pr(_ number: Int, _ head: String, _ base: String, _ owner: String = "demo/project") -> Pull {
            Pull(number: number, title: head, head: .init(sha: head, ref: head, repo: .init(full_name: owner)),
                 base: .init(sha: base, ref: base, repo: .init(full_name: "demo/project")))
        }
        let tower = [pr(13, "grandchild", "child"), pr(12, "sibling", "new"), pr(11, "child", "new"),
                     pr(14, "new", "release", "fork/project"), p, promotion, pr(15, "unrelated", "release")]
        let tree = RepoActivity(branches: branches, pulls: tower).queue(fullName: "demo/project", at: boundary)
        let levels = tree.compactMap { item -> String? in
            guard case let .work(_, _, pull?, _, pos?) = item else { return nil }
            return "\(pull.number)/\(pos.depth)/\(pos.parent ?? 0)"
        }
        precondition(levels == ["3/0/0","12/1/3","11/1/3","13/2/11","14/0/0","15/0/0"])
        precondition(Set(tree.map(\.id)).count == tree.count)
        let cycle = RepoActivity(branches: [], pulls: [pr(1, "a", "b"), pr(2, "b", "a")])
        precondition(cycle.queue(fullName: "demo/project").count == 4)
        let forks = RepoActivity(branches: branches, pulls: [pr(7, "new", "release", "fork/project")])
        precondition(forks.unrepresentedBranches(fullName: "demo/project", at: boundary).map(\.name) == ["new"])
        Stub.historyFixture = true
        let filtered = try await api.activity("project", github)
        precondition(filtered.landedTips == ["squashed", "contained"] && filtered.historyWarning == nil)
        precondition(Set(filtered.unrepresentedBranches(fullName: "demo/project").map(\.name)) == ["pushed-again", "fresh"])
        Stub.historyFixture = false
        let link = URL(string:"https://github.com/demo/project/pull/3")!
        try await api.sendPR(link, recipient:"U123", connection:slack)
        try await api.sendPR(link, recipient:"https://app.slack.com/client/T1/D123", connection:slack)
        precondition(ConnectorAPI.recipientID("C123") == nil)
        let digest = String(repeating: "a", count: 64)
        let log = "pushing manifest for registry/project:prod-123@sha256:" + digest
        precondition(ConnectorAPI.publishedReferences(in: log) == ["project:prod-123"])
        precondition(ConnectorAPI.publishedReferences(in: "build --tag project:wrong").isEmpty)
        precondition(ProductionRuntime.images(for:"project", in:"registry/project-api:live\nregistry/unrelated:wrong") == ["project-api:live"])

        let store = ConnectionStore(serviceName: "hermes.connector-test." + UUID().uuidString)
        defer { try? store.forget(.slack); try? store.forget(.github) }
        let account = Connection(user: github.user, scope: "", scopeID: "", repos: [], token: token,
                                 grant: OAuthGrant(), installURL: URL(string: "https://github.com/apps/test/installations/new"))
        try store.save(account, for: .github)
        let reopened = ConnectionStore(serviceName: store.serviceName)
        let restored = try reopened.read(.github)
        precondition(restored?.grant?.id == account.grant?.id && restored?.installURL == account.installURL && restored?.repos == [])
        var configured = account
        configured.scopeID = "demo"; configured.scope = "demo"; configured.repos = repos
        try reopened.save(configured, for: .github)
        let selected = try store.read(.github)
        precondition(selected?.repos == ["project"] && selected?.grant?.id == account.grant?.id)
        try store.save(slack, for: .slack)
        let saved = try store.read(.slack)
        precondition(saved?.token == slack.token)
        try store.forget(.slack)
        let removed = try store.read(.slack)
        precondition(removed == nil)
        print("Connector requests, identity and repository guards, and Keychain round trip passed.")
    }
}
