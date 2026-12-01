@testable import BtonCore
import Foundation
import Testing

@Suite(ProcessBound())
struct StandingChangesAcceptanceTests {
    private static let head = String(repeating: "1", count: 40)
    private static let oldHead = String(repeating: "2", count: 40)
    private static let epoch = Date(timeIntervalSince1970: 1792411200)
    private static let commentsCall = ["pr", "view", "7", "--repo", "synthetic/project", "--json", "comments"]
    /// The merge's last read: the comments and the labels, for a `hold`.
    private static let mergeReadCall = ["pr", "view", "7", "--repo", "synthetic/project", "--json", "comments,labels"]

    // Kazu's order is material: a fixed response requests review before merge is considered.
    private static func flow(predicate: String? = nil) throws -> Flow {
        let moves: [[String: Any]] = predicate.map {
            [["move": "matched", "when": [$0], "who": "author"]]
        } ?? [
            ["move": "review", "when": ["no_review_or_response_newer"], "who": "reviewer"],
            ["move": "merge", "when": ["approved_current_head"], "who": "author"],
            ["move": "fix", "when": ["latest_review_changes_or_blocked"], "who": "author"]
        ]
        let object: [String: Any] = ["version": 1, "base": "main",
            "tier": ["marker": "Tier:", "values": ["feature"], "default": "feature"],
            "reviews": ["feature": [["heading": "## Review:", "notByAuthor": true]]],
            "fixed": "## Fixed:",
            "decision": ["heading": "## Decision:", "move": "decide", "by": ["owner"]],
            "moves": moves,
            "dispatch": ["review": ["agent": "synthetic", "prompt": "Review"],
                         "fix": ["agent": "synthetic", "prompt": "Fix"],
                         "merge": ["command": ["/usr/bin/true"]]]]
        return try JSONDecoder().decode(Flow.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private static func comment(_ body: String, by author: String, at seconds: TimeInterval,
                                association: String = "MEMBER") -> PullRequestComment {
        PullRequestComment(author: author, authorAssociation: association, body: body,
            createdAt: epoch.addingTimeInterval(seconds))
    }

    private static func review(_ verdict: String, by author: String, at seconds: TimeInterval,
                               head: String = head, association: String = "MEMBER") -> PullRequestComment {
        comment("## Review: \(verdict) (head \(head))", by: author, at: seconds, association: association)
    }

    private static func pr(_ comments: [PullRequestComment]) -> PullRequest {
        var pr = PullRequest(repo: "synthetic/project", number: 7, title: "Standing findings", author: "author",
            authorAssociation: "MEMBER", url: URL(string: "https://example.invalid/pr/7")!, headSha: head,
            headRef: "feature", baseRef: "main", body: "", isDraft: false, labels: [], assignees: [],
            comments: comments, updatedAt: .distantPast)
        pr.mergeable = true
        return pr
    }

    private static func holds(_ predicate: String, for pr: PullRequest) throws -> Bool {
        FlowEngine.move(for: pr, flow: try flow(predicate: predicate))?.name == "matched"
    }

    @Test(arguments: ["changes", "blocked"])
    func anotherReviewersApproveLeavesTheAuthorsFix(verdict: String) throws {
        let pr = Self.pr([Self.review(verdict, by: "A", at: 0), Self.review("approve", by: "B", at: 60)])
        #expect(try !Self.holds("approved_current_head", for: pr))
        #expect(try Self.holds("latest_review_changes_or_blocked", for: pr))
        let move = try #require(FlowEngine.move(for: pr, flow: Self.flow()))
        #expect(move.name == "fix")
        #expect(move.owner == "author")
    }

    @Test(arguments: ["changes", "blocked"])
    func fixedReturnsReviewToTheReviewerWhoseFindingsStood(verdict: String) throws {
        let pr = Self.pr([Self.review(verdict, by: "A", at: 0), Self.review("approve", by: "B", at: 60),
            Self.comment("## Fixed: addressed the findings", by: "author", at: 120)])
        let move = try #require(FlowEngine.move(for: pr, flow: Self.flow()))
        #expect(move.name == "review")
        #expect(move.owner == "A")
        #expect(move.hasDispatch)
        #expect(try !Self.holds("latest_review_changes_or_blocked", for: pr))
    }

    @Test func authorizedApprovingDecisionClearsStandingFindings() throws {
        let pr = Self.pr([Self.review("changes", by: "A", at: 0), Self.review("approve", by: "B", at: 60),
            Self.comment("## Decision: approve (head \(Self.head))", by: "owner", at: 120, association: "OWNER")])
        #expect(try Self.holds("approved_current_head", for: pr))
        #expect(try !Self.holds("latest_review_changes_or_blocked", for: pr))
        #expect(try FlowEngine.move(for: pr, flow: Self.flow())?.name == "merge")
    }

    @Test func rejectionOfAnotherHeadDoesNotStand() throws {
        let pr = Self.pr([Self.review("changes", by: "A", at: 0, head: Self.oldHead),
            Self.review("approve", by: "B", at: 60)])
        #expect(try Self.holds("approved_current_head", for: pr))
        #expect(try !Self.holds("latest_review_changes_or_blocked", for: pr))
        #expect(try FlowEngine.move(for: pr, flow: Self.flow())?.name == "merge")
    }

    @Test(arguments: ["A", "a"])
    func theRejectingReviewersOwnApproveClearsTheirFindings(login: String) throws {
        let pr = Self.pr([Self.review("changes", by: "A", at: 0), Self.review("approve", by: login, at: 60)])
        #expect(try Self.holds("approved_current_head", for: pr))
        #expect(try !Self.holds("latest_review_changes_or_blocked", for: pr))
        #expect(try FlowEngine.move(for: pr, flow: Self.flow())?.name == "merge")
    }

    @Test(arguments: ["untrusted fixed", "earlier fixed", "unauthorized decision", "untrusted decision", "earlier decision"])
    func onlyATrustedLaterResponseOrAuthorizedDecisionClearsFindings(scenario: String) throws {
        let isFixed = scenario.contains("fixed")
        let response = Self.comment(isFixed ? "## Fixed: done" : "## Decision: approve (head \(Self.head))",
            by: scenario == "unauthorized decision" ? "B" : "owner",
            at: scenario.hasPrefix("earlier") ? -60 : 120,
            association: scenario.hasPrefix("untrusted") ? "NONE" : "OWNER")
        let pr = Self.pr([response, Self.review("changes", by: "A", at: 0), Self.review("approve", by: "B", at: 60)])
        #expect(try !Self.holds("approved_current_head", for: pr))
        #expect(try FlowEngine.move(for: pr, flow: Self.flow())?.name == "fix")
    }

    @Test func untrustedAndAuthorReviewsDoNotCreateStandingFindings() throws {
        let pr = Self.pr([Self.review("changes", by: "outsider", at: 0, association: "NONE"),
            Self.review("blocked", by: "author", at: 30), Self.review("approve", by: "B", at: 60)])
        #expect(try FlowEngine.move(for: pr, flow: Self.flow())?.name == "merge")
    }

    @Test func carriedHeadRejectionStillStands() throws {
        var pr = Self.pr([Self.review("changes", by: "A", at: 0, head: Self.oldHead),
            Self.review("approve", by: "B", at: 60)])
        pr.carriedHeads = [Self.oldHead]
        #expect(try !Self.holds("approved_current_head", for: pr))
        #expect(try FlowEngine.move(for: pr, flow: Self.flow())?.name == "fix")
    }

    @Test func reviewerOwnerIsTheNewestUnapprovedFindingsAuthor() throws {
        var comments = [Self.review("changes", by: "A", at: 0), Self.review("blocked", by: "C", at: 30),
            Self.review("approve", by: "B", at: 60), Self.comment("## Fixed: done", by: "author", at: 120)]
        #expect(try FlowEngine.move(for: Self.pr(comments), flow: Self.flow())?.owner == "C")
        comments += [Self.review("approve", by: "C", at: 180), Self.comment("## Fixed: checked again", by: "author", at: 240)]
        #expect(try FlowEngine.move(for: Self.pr(comments), flow: Self.flow())?.owner == "A")
        comments += [Self.review("approve", by: "A", at: 300), Self.comment("## Fixed: ready", by: "author", at: 360)]
        #expect(try FlowEngine.move(for: Self.pr(comments), flow: Self.flow())?.owner == "A", "No rejection remains: latest reviewer owns the re-review")
    }

    @Test(arguments: ["other changes", "other blocked", "none", "own", "read failure", "malformed"])
    func approveUsesLiveCommentsAndFailsClosed(scenario: String) async throws {
        let f = try await ReviewMirrorFixture.make()
        defer { f.remove() }
        let comments = scenario == "none" ? [] : [Self.review(scenario == "other blocked" ? "blocked" : "changes",
            by: scenario == "own" ? "poster" : "A", at: 0, head: f.head)]
        try ReviewCommentsFixture.write(comments, root: f.root)
        if scenario == "read failure" { try Data().write(to: f.root.appendingPathComponent("comments-fail")) }
        if scenario == "malformed" {
            try Data("not JSON".utf8).write(to: f.root.appendingPathComponent("comments-7.json"))
        }
        let job = try await f.run(move: "review", message: "## Review: approve (head \(f.head))\nReady.", poster: "poster")
        let allowed = scenario == "none" || scenario == "own"
        #expect(job.status == (allowed ? .succeeded : .failed))
        #expect(job.review?.poster == "poster")
        #expect(job.review?.rules != nil)
        let calls = try f.calls()
        #expect(calls.filter { $0 == Self.commentsCall }.count == 1)
        #expect(calls.contains { $0.starts(with: ["pr", "comment"]) } == allowed)
        #expect(calls.contains { $0.contains("repos/synthetic/project/pulls/7/reviews") } == allowed)
        #expect(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("posted-comment").path) == allowed)
        if allowed {
            #expect(try f.text("posted-comment") == "## Review: approve (head \(f.head))\nReady.")
            let read = try #require(calls.firstIndex(of: Self.commentsCall))
            let post = try #require(calls.firstIndex { $0.starts(with: ["pr", "comment"]) })
            #expect(read < post)
        } else if scenario == "read failure" || scenario == "malformed" {
            #expect(job.detail == "could not re-read the PR's reviews before posting an approve; nothing posted")
        } else {
            #expect(job.detail?.hasPrefix("reviews changed: ") == true)
        }
    }

    @Test(arguments: ["changes", "blocked", "decision approve"])
    func rejectionsAndDecisionsPostWithoutReadingComments(verdict: String) async throws {
        let f = try await ReviewMirrorFixture.make()
        defer { f.remove() }
        try Data().write(to: f.root.appendingPathComponent("comments-fail"))
        let decision = verdict == "decision approve"
        let message = "\(decision ? "## Decision: approve" : "## Review: \(verdict)") (head \(f.head))"
        let job = try await f.run(move: decision ? "decide" : "review", message: message)
        #expect(job.status == .succeeded)
        #expect(try f.text("posted-comment") == message)
        #expect(try !f.calls().contains(Self.commentsCall))
    }

    @Test func legacyReviewTargetHoldsItsApproveForRetry() async throws {
        let f = try await ReviewMirrorFixture.make()
        defer { f.remove() }
        try Data().write(to: f.root.appendingPathComponent("comments-fail"))
        let json = "{\"number\":7,\"head\":\"\(f.head)\",\"headings\":[\"## Review:\"]}"
        let target = try JSONDecoder().decode(ReviewTarget.self, from: Data(json.utf8))
        #expect(target.rules == nil)
        let job = Job(id: UUID(), key: JobKey(repo: "synthetic/project", item: "pr-7", move: "review", head: f.head),
            agent: "synthetic", startedAt: .now, status: .running, review: target)
        try f.store.save(job)
        let message = "## Review: approve (head \(f.head))"
        await f.dispatcher.postReview(job, text: message, review: target)
        let finished = try #require(f.store.all().first { $0.id == job.id })
        // Without rules no live read can judge it: the approve is held, never posted unchecked.
        #expect(finished.status == .failed)
        #expect(finished.detail == "an approve from a job started by an older Bton is not posted unchecked; press Retry to review again")
        #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("posted-comment").path))
        #expect(try !f.calls().contains(Self.commentsCall))
    }

    @Test func decisionOfAnotherHeadDoesNotClearFindings() throws {
        let pr = Self.pr([Self.review("changes", by: "A", at: 0),
            Self.comment("## Decision: approve (head \(Self.oldHead))", by: "owner", at: 30, association: "OWNER"),
            Self.review("approve", by: "B", at: 60)])
        #expect(try #require(FlowEngine.move(for: pr, flow: Self.flow())).name == "fix")
    }

    @Test func fixedInTheSameSecondAsFindingsDoesNotClearThem() throws {
        let pr = Self.pr([Self.comment("## Fixed: done", by: "author", at: 0),
            Self.review("changes", by: "A", at: 0), Self.review("approve", by: "B", at: 60)])
        #expect(try !Self.holds("approved_current_head", for: pr))
    }

    @Test func liveCommentWithoutAssociationFailsTheMergeRead() async throws {
        let f = try await MergeHeadPinFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try ReviewCommentsFixture.write([PullRequestComment(author: "A", authorAssociation: nil,
            body: "## Review: changes (head \(f.pr.headSha))", createdAt: Self.epoch),
            Self.review("approve", by: "B", at: 60, head: f.pr.headSha)], root: f.root)
        let id = try await f.start(checks: [], timeout: .seconds(5))
        let job = try await f.finished(id)
        #expect(job.status == .failed)
        #expect(job.detail?.contains("without its author's association") == true)
        #expect(!FileManager.default.fileExists(atPath: f.action.path))
    }

    @Test(arguments: ["changes", "blocked", "clear", "empty", "read failure", "malformed"])
    func mergeUsesLiveCommentsAndFailsClosed(scenario: String) async throws {
        let f = try await MergeHeadPinFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var comments = [Self.review("approve", by: "B", at: 60, head: f.pr.headSha)]
        if scenario == "changes" || scenario == "blocked" {
            comments.insert(Self.review(scenario, by: "A", at: 0, head: f.pr.headSha), at: 0)
        }
        if scenario == "empty" { comments = [] }
        try ReviewCommentsFixture.write(comments, root: f.root)
        if scenario == "read failure" { try Data().write(to: f.root.appendingPathComponent("comments-fail")) }
        if scenario == "malformed" { try Data("{}".utf8).write(to: f.root.appendingPathComponent("comments-7.json")) }
        let id = try await f.start(checks: [], timeout: .seconds(5))
        let job = try await f.finished(id)
        let allowed = scenario == "clear"
        #expect(job.status == (allowed ? .succeeded : .failed))
        #expect(FileManager.default.fileExists(atPath: f.action.path) == allowed)
        // The new comments read comes immediately after the final head read, before the command.
        #expect(f.reads.split(separator: "\n").map(String.init) == [
            "pr view 7 --repo synthetic/project --json headRefOid,state", Self.mergeReadCall.joined(separator: " ")])
        if scenario == "read failure" || scenario == "malformed" {
            #expect(job.detail == "could not read the PR's reviews and labels before merging; nothing was merged")
        } else if !allowed {
            #expect(job.detail?.hasPrefix("reviews changed: ") == true)
        }
    }

    @Test func rejectionArrivingDuringChecksPreventsMerge() async throws {
        let f = try await MergeHeadPinFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let late = f.root.appendingPathComponent("late")
        try FileManager.default.createDirectory(at: late, withIntermediateDirectories: true)
        try ReviewCommentsFixture.write([Self.review("changes", by: "A", at: 0, head: f.pr.headSha),
            Self.review("approve", by: "B", at: 60, head: f.pr.headSha)], root: late)
        let id = try await f.start(checks: [["/bin/sh", "-c", "cp \"$LATE_REVIEWS\" \"$LIVE_REVIEWS\""]],
            timeout: .seconds(5), environment: ["LATE_REVIEWS": late.appendingPathComponent("comments-7.json").path,
                "LIVE_REVIEWS": f.root.appendingPathComponent("comments-7.json").path])
        let job = try await f.finished(id)
        #expect(job.status == .failed)
        #expect(job.detail?.hasPrefix("reviews changed: ") == true)
        #expect(!FileManager.default.fileExists(atPath: f.action.path))
    }

    @Test func holdLabelTurnsAnApprovedMergeIntoAHoldMoveUntilRemoved() throws {
        var pr = Self.pr([Self.review("approve", by: "B", at: 60)])
        #expect(try #require(FlowEngine.move(for: pr, flow: Self.flow())).name == "merge")
        pr.labels = ["hold"]
        let move = try #require(FlowEngine.move(for: pr, flow: Self.flow()))
        #expect(move.name == "hold")
        #expect(move.owner == "author")
        #expect(!move.hasDispatch)
        #expect(move.labels == ["hold"])
    }

    @Test func holdLabelSetDuringChecksPreventsMerge() async throws {
        let f = try await MergeHeadPinFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try ReviewCommentsFixture.write([Self.review("approve", by: "B", at: 60, head: f.pr.headSha)], labels: ["hold"], root: f.root)
        let id = try await f.start(checks: [], timeout: .seconds(5))
        let job = try await f.finished(id)
        #expect(job.status == .failed)
        #expect(job.detail?.hasPrefix("reviews changed: ") == true)
        #expect(!FileManager.default.fileExists(atPath: f.action.path))
    }

    @Test func reviewChangeFailureNeedsNoSupervisorRetry() throws {
        let job = Job(id: UUID(), key: JobKey(repo: "synthetic/project", item: "pr-7", move: "merge", head: Self.head),
            agent: nil, startedAt: Self.epoch, endedAt: Self.epoch.addingTimeInterval(60), status: .failed,
            detail: "reviews changed: another reviewer's findings stand")
        let answer = try #require(Supervision.knownAnswer(for: job))
        #expect(answer.action == .none)
    }

    @Test func liveCommentDecodingPreservesTrustAssociation() throws {
        let json = #"{"comments":[{"id":"IC_1","author":{"login":"A"},"authorAssociation":"MEMBER","body":"Review","createdAt":"2026-10-19T12:00:00Z","url":"https://example.invalid/comments/1"},{"id":"IC_2","author":{"login":"owner"},"authorAssociation":"OWNER","body":"Decision","createdAt":"2026-10-19T12:01:00Z","url":"https://example.invalid/comments/2"},{"id":"IC_3","author":{"login":"outsider"},"authorAssociation":"NONE","body":"Untrusted","createdAt":"2026-10-19T12:02:00Z","url":"https://example.invalid/comments/3"}]}"#
        let comments = try IssueDecisions.decodeComments(Data(json.utf8))
        #expect(comments.map(\.authorAssociation) == ["MEMBER", "OWNER", "NONE"])
        #expect(comments.map(\.author) == ["A", "owner", "outsider"])
    }
}
