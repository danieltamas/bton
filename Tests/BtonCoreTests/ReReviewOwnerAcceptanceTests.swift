@testable import BtonCore
import Foundation
import Testing

struct ReReviewOwnerAcceptanceTests {
    private typealias F = ReReviewOwnerFixture

    // R1: request order owns round 1, even when another request is newer.
    @Test(arguments: ["owner", "who"])
    func firstRoundUsesFirstRequestedReviewer(field: String) throws {
        let flow = try F.flow(field: field)
        var pr = F.pr()
        pr.requestedReviewers = ["danieltamas", "bogdanIuga"]
        pr.reviewRequestedAt = ["danieltamas": F.at(10), "bogdaniuga": F.at(20)]
        let move = try #require(FlowEngine.move(for: pr, flow: flow))
        #expect(move.name == "review")
        #expect(move.owner == "danieltamas")
        #expect(!move.ownerFromRotation)
        #expect(FlowEngine.ownerKind(for: pr, flow: flow) == "reviewer")
    }

    // R1: the author is excluded from the three-person rotation.
    @Test(arguments: ["owner", "who"], [1344, 1345])
    func firstRoundWithoutRequestsUsesRotation(field: String, number: Int) throws {
        let flow = try F.flow(field: field)
        let move = try #require(FlowEngine.move(for: F.pr(number: number), flow: flow))
        #expect(move.name == "review")
        #expect(move.owner == (number == 1344 ? "danieltamas" : "bogdanIuga"))
        #expect(move.ownerFromRotation)
    }

    // R2: test the closed move first, then each independent way to reopen it.
    @Test(arguments: ["owner", "who"], ["fixed", "new head"])
    func reopenedReviewStaysWithLatestReviewer(field: String, trigger: String) throws {
        let flow = try F.flow(field: field)
        let comments = [F.review("bogdanIuga", at: 10), F.review("danieltamas", at: 20)]
        let closed = F.pr(comments: comments)
        #expect(FlowEngine.move(for: closed, flow: flow) == nil)
        var reopened = F.pr(head: trigger == "new head" ? F.newHead : F.head,
                            comments: comments + (trigger == "fixed" ? [F.fixed(at: 30)] : []))
        reopened.requestedReviewers = ["bogdanIuga"]
        // An old, undated, or simultaneous request is not a request after the review.
        for requestTime in [F.at(5), nil, F.at(20)] as [Date?] {
            reopened.reviewRequestedAt = requestTime.map { ["bogdaniuga": $0] } ?? [:]
            let move = try #require(FlowEngine.move(for: reopened, flow: flow))
            #expect(move.name == "review")
            #expect(move.owner == "danieltamas")
            #expect(!move.ownerFromRotation)
        }
    }

    // R3: the map is keyed by lowercase login, even when the request is mixed case.
    @Test(arguments: ["owner", "who"])
    func newerPendingRequestMovesReReview(field: String) throws {
        let flow = try F.flow(field: field)
        var pr = F.reReview()
        pr.requestedReviewers = ["BoGdAnIuGa"]
        pr.reviewRequestedAt = ["bogdaniuga": F.at(25)]
        let move = try #require(FlowEngine.move(for: pr, flow: flow))
        #expect(move.name == "review")
        #expect(move.isMine("bogdanIuga"))
        #expect(!move.ownerFromRotation)
    }

    // R3: both requests are after the review; array order must not choose the winner.
    @Test(arguments: ["owner", "who"], [false, true])
    func newestPendingRequestWinsRegardlessOfOrder(field: String, reversed: Bool) throws {
        let flow = try F.flow(field: field)
        var pr = F.reReview()
        pr.requestedReviewers = reversed ? ["bogdanIuga", "danieltamas"] : ["danieltamas", "bogdanIuga"]
        pr.reviewRequestedAt = ["danieltamas": F.at(25), "bogdaniuga": F.at(26)]
        let move = try #require(FlowEngine.move(for: pr, flow: flow))
        #expect(move.owner == "bogdanIuga")
    }

    // R3: a historical event is not a pending request.
    @Test(arguments: ["owner", "who"])
    func removedRequestCannotMoveReReview(field: String) throws {
        let flow = try F.flow(field: field)
        var pr = F.reReview()
        pr.requestedReviewers = ["danieltamas"]
        pr.reviewRequestedAt = ["danieltamas": F.at(5), "bogdaniuga": F.at(35)]
        #expect(FlowEngine.move(for: pr, flow: flow)?.owner == "danieltamas")
    }

    // R4: a decision does not erase the review before it or own the next round.
    @Test(arguments: ["owner", "who"], [false, true])
    func decisionNeverOwnsReReview(field: String, reviewAfterDecision: Bool) throws {
        let flow = try F.flow(field: field)
        var comments = [F.review(reviewAfterDecision ? "danieltamas" : "bogdanIuga", at: 10),
                        F.review("danieltamas", heading: "## Decision:", at: 20)]
        if reviewAfterDecision { comments.append(F.review("bogdanIuga", at: 30)) }
        comments.append(F.fixed(at: 40))
        let pr = F.pr(comments: comments)
        #expect(FlowEngine.reviews(of: pr, flow: flow).contains { $0.heading == "## Decision:" })
        let move = try #require(FlowEngine.move(for: pr, flow: flow))
        #expect(move.name == "review")
        #expect(move.owner == "bogdanIuga")
    }

    // R5: omit notByAuthor altogether so the author's review really counts.
    @Test(arguments: ["owner", "who"])
    func authorReviewCannotReplaceIndependentReviewer(field: String) throws {
        let flow = try F.flow(field: field, notByAuthor: false)
        let pr = F.pr(comments: [F.review("danieltamas", at: 10),
                                 F.review("VLADNEGREAN14", at: 20), F.fixed(at: 30)])
        #expect(FlowEngine.reviews(of: pr, flow: flow).last?.author == "VLADNEGREAN14")
        let move = try #require(FlowEngine.move(for: pr, flow: flow))
        #expect(move.name == "review")
        #expect(move.owner == "danieltamas")
        #expect(!move.ownerFromRotation)
    }

    // R5 + R1: with no independent review, fall back to requests or rotation.
    @Test(arguments: ["owner", "who"], [false, true])
    func authorOnlyReviewFallsBackToRoundOneOwner(field: String, requested: Bool) throws {
        let flow = try F.flow(field: field, notByAuthor: false)
        var pr = F.pr(comments: [F.review("vladnegrean14", at: 20), F.fixed(at: 30)])
        pr.requestedReviewers = requested ? ["danieltamas", "bogdanIuga"] : []
        pr.reviewRequestedAt = ["danieltamas": F.at(5), "bogdaniuga": F.at(6)]
        #expect(FlowEngine.reviews(of: pr, flow: flow).count == 1)
        let move = try #require(FlowEngine.move(for: pr, flow: flow))
        #expect(move.owner == (requested ? "danieltamas" : "bogdanIuga"))
        #expect(move.ownerFromRotation == !requested)
    }

    // R6 + R7: automatic refusal must not be explained by an ineligible manual take.
    @Test(arguments: ["owner", "who"])
    func reReviewCanBeTakenManuallyButNeverAutomatically(field: String) throws {
        let flow = try F.flow(field: field)
        var pr = F.reReview()
        pr.move = try #require(FlowEngine.move(for: pr, flow: flow))
        #expect(pr.move?.owner == "danieltamas")
        let taken = try #require(FlowEngine.takeover(of: pr, flow: flow, me: "bogdanIuga"))
        #expect(taken.name == "review")
        #expect(taken.owner == "bogdanIuga")
        #expect(taken.hasDispatch)
        #expect(Engine.autoTakeable([pr], flow: flow, me: "bogdanIuga", repo: pr.repo, tried: []).isEmpty)
        #expect(Engine.autoTakeable([pr], flow: flow, me: "danieltamas", repo: pr.repo, tried: []).isEmpty)
    }

    // R6: round 1 must remain automatically takeable, including a rotation pick.
    @Test(arguments: ["owner", "who"], [false, true])
    func roundOneRemainsAutomaticallyTakeable(field: String, requested: Bool) throws {
        let flow = try F.flow(field: field)
        var pr = F.pr(number: 1344)
        pr.requestedReviewers = requested ? ["danieltamas"] : []
        pr.move = try #require(FlowEngine.move(for: pr, flow: flow))
        let taken = try #require(FlowEngine.takeover(of: pr, flow: flow, me: "bogdanIuga"))
        #expect(taken.owner == "bogdanIuga")
        #expect(taken.hasDispatch)
        #expect(Engine.autoTakeable([pr], flow: flow, me: "bogdanIuga", repo: pr.repo, tried: [])
            .map(\.number) == [1344])
    }

    // R7: no clock waits; the fixed comment starts the 12-hour handover interval.
    @Test(arguments: ["owner", "who"])
    func staleReReviewCanBeHandedOverAfterThreshold(field: String) throws {
        let flow = try F.flow(field: field)
        let pr = F.reReview()
        let boundary = F.at(30).addingTimeInterval(12 * 3600)
        #expect(FlowEngine.move(for: pr, flow: flow)?.owner == "danieltamas")
        #expect(FlowEngine.handover(of: pr, flow: flow, me: "bogdanIuga", now: boundary.addingTimeInterval(-1)) == nil)
        #expect(FlowEngine.handover(of: pr, flow: flow, me: "bogdanIuga", now: boundary) == nil)
        let handed = try #require(FlowEngine.handover(of: pr, flow: flow, me: "bogdanIuga",
                                                     now: boundary.addingTimeInterval(1)))
        #expect(handed.name == "review")
        #expect(handed.owner == "bogdanIuga")
        #expect(handed.hasDispatch)
    }

    // R8: asking a new or already-requested login keeps every other request on re-review.
    @Test(arguments: ["owner", "who"], [false, true])
    func reReviewRequestPreservesOthersAndRecordsTime(field: String, alreadyRequested: Bool) throws {
        let flow = try F.flow(field: field)
        var pr = F.reReview()
        pr.requestedReviewers = ["danieltamas", "another-reviewer"] + (alreadyRequested ? ["BOGDANIUGA"] : [])
        pr.reviewRequestedAt = ["danieltamas": F.at(5), "another-reviewer": F.at(6), "bogdaniuga": F.at(7)]
        let original = pr
        let asked = FlowEngine.requesting("bogdanIuga", on: pr, flow: flow, now: F.at(40))
        #expect(asked.requestedReviewers == ["danieltamas", "another-reviewer", "bogdanIuga"])
        #expect(asked.reviewRequestedAt == ["danieltamas": F.at(5), "another-reviewer": F.at(6), "bogdaniuga": F.at(40)])
        #expect(FlowEngine.move(for: asked, flow: flow)?.owner == "bogdanIuga")
        #expect(asked.assignees == pr.assignees)
        #expect(pr == original)
    }

    // R8: round 1 still replaces all other requested reviewers.
    @Test(arguments: ["owner", "who"])
    func roundOneRequestReplacesOtherReviewers(field: String) throws {
        let flow = try F.flow(field: field)
        var pr = F.pr()
        pr.requestedReviewers = ["danieltamas", "another-reviewer"]
        let asked = FlowEngine.requesting("BOGDANIUGA", on: pr, flow: flow, now: F.at(40))
        #expect(asked.requestedReviewers == ["BOGDANIUGA"])
        #expect(asked.reviewRequestedAt["bogdaniuga"] == F.at(40))
        #expect(FlowEngine.move(for: asked, flow: flow)?.isMine("bogdanIuga") == true)
        #expect(asked.assignees == pr.assignees)
        #expect(pr.requestedReviewers == ["danieltamas", "another-reviewer"])
    }

    // R9: requests cannot move the merge away from the latest review or decision.
    @Test(arguments: ["owner", "who"], [false, true])
    func mergeStillBelongsToLatestReviewOrDecision(field: String, decisionLast: Bool) throws {
        let flow = try F.flow(field: field)
        let review = F.review("bogdanIuga", verdict: "approve", at: decisionLast ? 10 : 20)
        let decision = F.review("danieltamas", verdict: "approve", heading: "## Decision:", at: decisionLast ? 20 : 10)
        var pr = F.pr(comments: decisionLast ? [review, decision] : [decision, review])
        pr.requestedReviewers = [decisionLast ? "bogdanIuga" : "danieltamas"]
        pr.reviewRequestedAt = ["danieltamas": F.at(30), "bogdaniuga": F.at(30)]
        let move = try #require(FlowEngine.move(for: pr, flow: flow))
        #expect(move.name == "merge")
        #expect(move.owner == (decisionLast ? "danieltamas" : "bogdanIuga"))
        #expect(!move.ownerFromRotation)
    }

    // R10: hand-built GraphQL rows, including an absent field on a separate PR.
    @Test func decodesNewestRequestTimesPerLowercasedLoginAndIgnoresTeams() throws {
        let events: [[String: Any]] = [
            ["createdAt": "2026-11-27T09:25:00Z", "requestedReviewer": ["login": "BoGdAnIuGa"]],
            ["createdAt": "2026-11-27T09:19:57Z", "requestedReviewer": ["login": "danieltamas"]],
            ["createdAt": "2026-11-27T09:30:00Z", "requestedReviewer": [String: String]()],
            ["createdAt": "2026-11-27T09:19:58Z", "requestedReviewer": ["login": "bogdaniuga"]]
        ]
        let payload = try F.payload(rows: [F.row(number: 1345, events: events), F.row(number: 1346)])
        let decoded = try GitHubClient.decodeOpenPullRequests(payload, repo: F.repo)
        #expect(decoded.pullRequests.count == 2)
        let dated = try #require(decoded.pullRequests.first { $0.number == 1345 })
        #expect(dated.reviewRequestedAt == ["bogdaniuga": F.date("09:25:00"), "danieltamas": F.date("09:19:57")])
        #expect(dated.requestedReviewers == ["danieltamas", "bogdanIuga"])
        let undated = try #require(decoded.pullRequests.first { $0.number == 1346 })
        #expect(undated.reviewRequestedAt.isEmpty)
        #expect(undated.requestedReviewers == ["danieltamas", "bogdanIuga"])
    }

    // R11: replay #1345's times on the previous day so real-clock eligibility stays stable.
    @Test(arguments: ["owner", "who"])
    func kazu1345KeepsDanielsReReviewAndDisallowsAutomaticTake(field: String) throws {
        let flow = try F.flow(field: field)
        let head = "7709e0ab7" + String(repeating: "a", count: 31)
        var pr = F.pr(head: head, comments: [
            PullRequestComment(author: "danieltamas", authorAssociation: "MEMBER",
                body: "## Review: changes (head \(F.head))", createdAt: F.date("09:35:58")),
            PullRequestComment(author: "vladnegrean14", authorAssociation: "MEMBER",
                body: "## Fixed: R-4 (head 7709e0ab7)", createdAt: F.date("09:38:51"))
        ])
        pr.requestedReviewers = ["bogdanIuga"]
        pr.reviewRequestedAt = ["danieltamas": F.date("09:19:57"), "bogdaniuga": F.date("09:19:58")]
        let move = try #require(FlowEngine.move(for: pr, flow: flow))
        pr.move = move
        #expect(move.name == "review")
        #expect(move.owner == "danieltamas")
        #expect(move.isMine("danieltamas"))
        #expect(!move.isMine("bogdanIuga"))
        #expect(FlowEngine.isDispatchable(move, pr: pr, flow: flow, me: "danieltamas"))
        #expect(!FlowEngine.isDispatchable(move, pr: pr, flow: flow, me: "bogdanIuga"))
        #expect(Engine.autoTakeable([pr], flow: flow, me: "bogdanIuga", repo: pr.repo, tried: []).isEmpty)
        #expect(Engine.autoTakeable([pr], flow: flow, me: "danieltamas", repo: pr.repo, tried: []).isEmpty)
    }
}

private enum ReReviewOwnerFixture {
    static let repo = "synthetic/kazu"
    static let head = String(repeating: "a", count: 40)
    static let newHead = String(repeating: "b", count: 40)

    static func date(_ time: String) -> Date {
        ISO8601DateFormatter().date(from: "2026-11-27T\(time)Z")!
    }

    static func at(_ seconds: TimeInterval) -> Date { date("09:00:00").addingTimeInterval(seconds) }

    static func flow(field: String, notByAuthor: Bool = true) throws -> Flow {
        var reviewRule: [String: Any] = ["move": "review", "when": ["no_review_or_response_newer"], "who": "assignee"]
        reviewRule[field] = "reviewer"
        var mergeRule: [String: Any] = ["move": "merge", "when": ["approved_current_head"], "who": "assignee"]
        mergeRule[field] = "approver"
        var counting: [String: Any] = ["heading": "## Review:"]
        if notByAuthor { counting["notByAuthor"] = true }
        let object: [String: Any] = [
            "version": 1, "base": "develop",
            "tier": ["marker": "Tier:", "values": ["feature"], "default": "feature"],
            "reviews": ["feature": [counting]], "fixed": "## Fixed:",
            "decision": ["heading": "## Decision:", "move": "decide", "by": ["danieltamas"]],
            "reviewers": ["danieltamas", "bogdanIuga", "vladnegrean14"],
            "stale": ["pingHours": 24, "escalateHours": 48, "escalateTo": "danieltamas", "handOverHours": 12],
            "moves": [reviewRule, mergeRule],
            "dispatch": ["review": ["agent": "synthetic", "prompt": "Review"],
                         "merge": ["agent": "synthetic", "prompt": "Merge"]]
        ]
        return try JSONDecoder().decode(Flow.self, from: JSONSerialization.data(withJSONObject: object))
    }

    static func pr(number: Int = 1345, head: String = ReReviewOwnerFixture.head,
                   comments: [PullRequestComment] = []) -> PullRequest {
        PullRequest(repo: repo, number: number, title: "Re-review ownership", author: "vladnegrean14",
            authorAssociation: "MEMBER", url: URL(string: "https://example.invalid/pr/\(number)")!,
            headSha: head, headRef: "feature", baseRef: "develop", body: "Tier: feature", isDraft: false,
            labels: [], assignees: ["vladnegrean14"], comments: comments, updatedAt: date("10:00:00"))
    }

    static func review(_ author: String, verdict: String = "changes", heading: String = "## Review:",
                       at seconds: TimeInterval) -> PullRequestComment {
        PullRequestComment(author: author, authorAssociation: "MEMBER",
            body: "\(heading) \(verdict) (head \(head))", createdAt: at(seconds))
    }

    static func fixed(at seconds: TimeInterval) -> PullRequestComment {
        PullRequestComment(author: "vladnegrean14", authorAssociation: "MEMBER",
            body: "## Fixed: R-4 (head \(head))", createdAt: at(seconds))
    }

    static func reReview() -> PullRequest {
        pr(comments: [review("danieltamas", at: 20), fixed(at: 30)])
    }

    static func row(number: Int, events: [[String: Any]]? = nil) -> [String: Any] {
        var row: [String: Any] = [
            "number": number, "title": "Re-review ownership", "url": "https://example.invalid/pr/\(number)",
            "isDraft": false, "headRefOid": head, "headRefName": "feature", "baseRefName": "develop",
            "body": "Tier: feature", "createdAt": "2026-11-26T09:00:00Z", "updatedAt": "2026-11-27T10:00:00Z",
            "authorAssociation": "MEMBER", "mergeable": "MERGEABLE", "isCrossRepository": false,
            "baseRef": ["target": ["oid": newHead]], "author": ["login": "vladnegrean14"],
            "labels": ["nodes": []], "assignees": ["nodes": [["login": "vladnegrean14"]]],
            "reviewRequests": ["nodes": [["requestedReviewer": ["login": "danieltamas"]],
                                          ["requestedReviewer": ["login": "bogdanIuga"]]]],
            "comments": ["nodes": []],
            "commits": ["nodes": [["commit": ["oid": head, "committedDate": "2026-11-27T09:00:00Z",
                                                "parents": ["nodes": [["oid": newHead]]]]]]],
            "headCommit": ["nodes": [["commit": ["statusCheckRollup": NSNull()]]]],
            "files": ["totalCount": 0, "nodes": []]
        ]
        if let events { row["reviewRequestEvents"] = ["nodes": events] }
        return row
    }

    static func payload(rows: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["data": ["viewer": ["login": "danieltamas"],
            "repository": ["defaultBranchRef": ["name": "develop"], "pullRequests": ["nodes": rows,
                "pageInfo": ["hasNextPage": false, "endCursor": NSNull()]]]]])
    }
}
