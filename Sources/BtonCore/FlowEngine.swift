import Foundation

/// Bton marks every comment it posts with this, so its own comments are never read as facts.
public enum BtonMarker {
    public static let prefix = "<!-- bton:"

    public static func line(_ key: String) -> String { "\(prefix)\(key) -->" }

    /// The keys of every marker line in a comment Bton wrote.
    static func keys(in body: String) -> [String] {
        body.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix(prefix), line.hasSuffix(" -->") else { return nil }
            return String(line.dropFirst(prefix.count).dropLast(" -->".count))
        }
    }
}

public enum Verdict: String, Hashable, Sendable {
    case approve, changes, blocked
}

/// A comment that counts as a review for the PR's tier.
public struct Review: Hashable, Sendable {
    public let heading: String
    public let verdict: Verdict
    /// The commit id as the first line gives it, lower case: 7 to 40 hex digits.
    public let head: String
    public let author: String?
    public let createdAt: Date
}

/// Whose move a PR is, and whether Bton could start something for it.
public struct Move: Hashable, Sendable {
    public let name: String
    /// nil when nobody is assigned and the flow has no rotation for it.
    public let owner: String?
    /// The owner is the rotation's pick and not yet assigned on GitHub.
    public let ownerFromRotation: Bool
    public let tier: String
    /// A move without a `dispatch` entry is a human's.
    public let hasDispatch: Bool
    /// The labels only this move's rule waits on (`label:` conditions): removing one is how a
    /// person says the move is done.
    public let labels: [String]
    /// The move waits on a review its owner wrote the PR for, on a tier that counts no review
    /// from the PR's author: the owner's review can never clear it, so it is never started.
    public let ownerWroteIt: Bool
    /// What raised the tier above the PR body's: a changed file that matches `tier.paths`.
    public let tierReason: String?
    /// The `checks_green:` checks that are red on the head, when they are all that holds the
    /// move: nobody's agent runs it, its owner re-runs the check or fixes the base.
    public let redChecks: [String]
    /// The checks on the head that have not completed (running, or named by the flow and not yet
    /// registered), when they are all that holds an agent's review: no agent reads a PR whose CI
    /// is still judging it, the review starts at the sync that reads them complete.
    public let pendingChecks: [String]

    public init(name: String, owner: String?, ownerFromRotation: Bool, tier: String, hasDispatch: Bool, labels: [String] = [],
                ownerWroteIt: Bool = false, tierReason: String? = nil, redChecks: [String] = [], pendingChecks: [String] = []) {
        self.tierReason = tierReason
        self.redChecks = redChecks
        self.pendingChecks = pendingChecks
        self.name = name
        self.owner = owner
        self.ownerFromRotation = ownerFromRotation
        self.tier = tier
        self.hasDispatch = hasDispatch
        self.labels = labels
        self.ownerWroteIt = ownerWroteIt
    }

    public func isMine(_ me: String) -> Bool {
        owner?.caseInsensitiveCompare(me) == .orderedSame
    }
}

/// Evaluates a flow (`docs/FLOW.md`) against one PR. Pure: every Mac computes the same answer.
public enum FlowEngine {
    static let trustedAssociations: Set<String> = ["OWNER", "MEMBER", "COLLABORATOR"]

    public static func tier(of body: String, rule: TierRule) -> String {
        namedTier(of: body, rule: rule) ?? rule.defaultTier
    }

    /// The one tier the body's marker line names; nil when there is no line, no value or several.
    public static func namedTier(of body: String, rule: TierRule) -> String? {
        guard let line = body.split(whereSeparator: \.isNewline)
            .first(where: { $0.range(of: rule.marker, options: .caseInsensitive) != nil }),
            let marker = line.range(of: rule.marker, options: .caseInsensitive) else { return nil }
        let rest = line[marker.upperBound...]
        let named = rule.values.filter { value in
            let pattern = "(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: value) + "(?![A-Za-z0-9])"
            return rest.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        return named.count == 1 ? named[0] : nil
    }

    /// Rules 1–3 of "Reviews": heading, verdict word, then a named head.
    public static func review(fromFirstLine line: String, headings: [String]) -> (heading: String, verdict: Verdict, head: String)? {
        namedReview(in: line[...], headings: headings).map { ($0.heading, $0.verdict, line[$0.head].lowercased()) }
    }

    /// The same reading, with where the head's digits stand in the line: Bton writes the whole id
    /// there when it posts a review (`DispatchPlanner.reviewComment`).
    static func namedReview(in line: Substring, headings: [String]) -> (heading: String, verdict: Verdict, head: Range<String.Index>)? {
        for heading in headings where line.hasPrefix(heading) {
            let rest = line.dropFirst(heading.count)
            guard let verdict = rest.firstMatch(of: /^\s*(?i)(approve|changes|blocked)(?![A-Za-z0-9_])/),
                  let head = rest[verdict.range.upperBound...].firstMatch(of: /\(head\s+`?([0-9a-fA-F]{7,40})(?![0-9a-fA-F])/)
            else { continue }
            return (heading, Verdict(rawValue: verdict.1.lowercased())!, head.1.startIndex..<head.1.endIndex)
        }
        return nil
    }

    /// A review or a `## Fixed:` reply counts only from someone with write access: on a repo anyone
    /// can comment on, an outsider's approval would otherwise merge. Unknown counts as an outsider.
    static func isTrusted(_ comment: PullRequestComment) -> Bool {
        comment.authorAssociation.map(trustedAssociations.contains) ?? false
    }

    /// The PR's counting reviews for its tier, and its decisions, oldest first.
    public static func reviews(of pr: PullRequest, flow: Flow) -> [Review] {
        reviews(in: pr.comments, rules: ReviewRules(pr: pr, flow: flow))
    }

    /// `comments`' counting reviews and decisions under `rules`, oldest first: a sync's read or a
    /// live one right before a post judge them alike.
    static func reviews(in comments: [PullRequestComment], rules: ReviewRules) -> [Review] {
        comments.filter(isTrusted).compactMap { comment in
            if let decision = rules.decisionHeading, let author = comment.author,
               rules.decisionBy.contains(where: { $0.caseInsensitiveCompare(author) == .orderedSame }),
               let parsed = review(fromFirstLine: firstLine(of: comment.body), headings: [decision]) {
                return Review(heading: parsed.heading, verdict: parsed.verdict, head: parsed.head,
                              author: author, createdAt: comment.createdAt)
            }
            guard let parsed = review(fromFirstLine: firstLine(of: comment.body), headings: rules.counting.map(\.heading)),
                  let entry = rules.counting.first(where: { $0.heading == parsed.heading }) else { return nil }
            // An unknown author (a deleted account) can't be shown not to be the PR's.
            if entry.notByAuthor, comment.author.map({ $0.caseInsensitiveCompare(rules.author) == .orderedSame }) ?? true { return nil }
            return Review(heading: parsed.heading, verdict: parsed.verdict, head: parsed.head,
                          author: comment.author, createdAt: comment.createdAt)
        }.sorted { $0.createdAt < $1.createdAt }
    }

    /// When a trusted comment last said the findings are fixed.
    static func latestFixed(in comments: [PullRequestComment], fixed: String) -> Date? {
        comments.filter { isTrusted($0) && firstLine(of: $0.body).hasPrefix(fixed) }.map(\.createdAt).max()
    }

    /// The newest changes or blocked that still stands against an approve: each reviewer's latest
    /// review, a rejection of this head (`countsForHead`), with no `fixed` and no approving decision
    /// of this head strictly after it (one in the same second does not clear it). One approve never
    /// overrules another reviewer's findings (bton #5: kazu #968 merged over two blocking
    /// findings). `except` leaves out the reviewer about to post.
    static func standingRejection(in reviews: [Review], fixedAt: Date?, decisionHeading: String?, except: String? = nil,
                                  countsForHead: (Review) -> Bool) -> Review? {
        let decisions = reviews.filter { $0.heading == decisionHeading && $0.verdict == .approve && countsForHead($0) }
        let cleared = ([fixedAt] + decisions.map(\.createdAt)).compactMap { $0 }.max()
        var latestByAuthor: [String: Review] = [:]
        for review in reviews where review.heading != decisionHeading { latestByAuthor[review.author?.lowercased() ?? ""] = review }
        if let except { latestByAuthor[except.lowercased()] = nil }
        return latestByAuthor.values.filter { review in
            review.verdict != .approve && countsForHead(review) && cleared.map { review.createdAt >= $0 } ?? true
        }.max { $0.createdAt < $1.createdAt }
    }

    /// Whether `review` counts for a head whose ids are `heads` (the head, then the commits it
    /// carries): an approval by its whole id, a rejection by the digits it gives (`Facts.countsForHead`).
    static func counts(_ review: Review, heads: [String]) -> Bool {
        let ids = heads.map { $0.lowercased() }
        return review.verdict == .approve ? ids.contains(review.head) : ids.contains { $0.hasPrefix(review.head) }
    }

    /// Comments read live for a gate, or nil when one lacks its author's association: an
    /// association GitHub left out cannot be shown untrusted, so the read says nothing.
    static func gateComments(_ comments: [IssueComment]) -> [PullRequestComment]? {
        guard comments.allSatisfy({ $0.authorAssociation != nil }) else { return nil }
        return comments.map {
            PullRequestComment(author: $0.author, authorAssociation: $0.authorAssociation, body: $0.body, createdAt: $0.createdAt)
        }
    }

    /// The PR's review round for me: the newest counting review or decision by someone else, as
    /// the seconds of its time, or "" before any. My own posts never open a round for me, so a
    /// job's own review or decision cannot start it again.
    public static func round(of pr: PullRequest, flow: Flow, me: String) -> String {
        reviews(of: pr, flow: flow).last { $0.author?.caseInsensitiveCompare(me) != .orderedSame }
            .map { String(Int($0.createdAt.timeIntervalSince1970)) } ?? ""
    }

    static let redPredicate = "checks_red"
    /// The predicates a review or a decision changes on an unchanged head.
    static let reviewPredicates: Set<String> = ["no_review_or_response_newer", "approved_current_head",
                                                "latest_review_changes_or_blocked", "changes_rounds_at_least"]

    private static func name(of predicate: String) -> String {
        String(predicate.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)[0])
    }

    /// The move answers the head's red checks and no review: each of its rules waits on
    /// `checks_red` and on nothing a review changes. Its input is the check on the head, so it
    /// runs once per head, whatever is reviewed meanwhile: kazu #1083 (2026-11-16) paid for the
    /// same CI diagnosis again when a teammate approved the unchanged commit.
    public static func answersChecks(_ move: String, flow: Flow) -> Bool {
        let rules = flow.moves.filter { $0.move == move }
        return !rules.isEmpty && rules.allSatisfy { rule in
            let names = Set(rule.when.map(name))
            return names.contains(redPredicate) && names.isDisjoint(with: reviewPredicates)
        }
    }

    /// The first rule whose conditions all hold for the PR.
    static func rule(for pr: PullRequest, flow: Flow) -> MoveRule? {
        let facts = Facts(pr: pr, flow: flow, reviews: reviews(of: pr, flow: flow))
        return flow.moves.first { $0.when.allSatisfy(facts.holds) }
    }

    /// The rules that hold but for their `checks_green:` predicates, in the flow's order, each
    /// with the checks it names, and whether the head's check list was read whole. One reading
    /// for the red hold and for the wait (`wait`), so they never disagree on what a check holds.
    static func rulesHeldByChecks(for pr: PullRequest, flow: Flow) -> (rules: [(rule: MoveRule, names: [String])], readable: Bool) {
        let facts = Facts(pr: pr, flow: flow, reviews: reviews(of: pr, flow: flow))
        let rules = flow.moves.compactMap { rule -> (rule: MoveRule, names: [String])? in
            let names = requiredChecks(of: rule)
            guard !names.isEmpty, rule.when.filter({ !$0.hasPrefix(checksPredicate + ":") }).allSatisfy(facts.holds) else { return nil }
            return (rule, names)
        }
        return (rules, facts.checksReadable)
    }

    /// The first rule that holds but for its `checks_green:` predicates, every named check done
    /// on the head and at least one red, with the red names. A check still pending or not there
    /// may yet turn green; a red one does not, and a move held only by it is a person's: re-run
    /// it, or fix the base.
    static func blockedRule(for pr: PullRequest, flow: Flow) -> (rule: MoveRule, red: [String])? {
        let held = rulesHeldByChecks(for: pr, flow: flow)
        guard held.readable else { return nil }
        for (rule, names) in held.rules {
            let states = names.map { name in pr.checks.first { $0.name == name }?.state }
            guard states.allSatisfy({ $0 == .success || $0 == .failure }) else { continue }
            let red = zip(names, states).filter { $0.1 == .failure }.map(\.0)
            if !red.isEmpty { return (rule, red) }
        }
        return nil
    }

    /// `now` only tells a head pushed moments ago, whose checks GitHub has not registered yet,
    /// from one that has none.
    public static func move(for pr: PullRequest, flow: Flow, now: Date = .now) -> Move? {
        let verdict = tierVerdict(of: pr, rule: flow.tier)
        let tier = verdict.tier
        guard !Release.isRelease(pr, flow: flow) else { return nil }
        guard let rule = rule(for: pr, flow: flow) else {
            guard let blocked = blockedRule(for: pr, flow: flow) else { return nil }
            let (owner, fromRotation) = resolve(blocked.rule.who.value(for: tier), pr: pr, flow: flow)
            return Move(name: blocked.rule.move, owner: owner, ownerFromRotation: fromRotation, tier: tier, hasDispatch: false,
                        tierReason: verdict.reason, redChecks: blocked.red)
        }
        let who = rule.who.value(for: tier)
        var (owner, fromRotation) = resolve(who, pr: pr, flow: flow)
        // A person's `hold` label stops a merge however approved the PR is (bton #5: a teammate
        // asked to hold kazu #968 three minutes before Bton merged it). The row says so, and
        // removing the label lets the merge run.
        if rule.when.contains("approved_current_head"), pr.labels.contains(where: { $0.caseInsensitiveCompare(holdLabel) == .orderedSame }) {
            return Move(name: holdLabel, owner: owner, ownerFromRotation: fromRotation, tier: tier, hasDispatch: false,
                        labels: [holdLabel], tierReason: verdict.reason)
        }
        // A review the tier never counts from the author is not the author's to hold: an author
        // in the Assignees field passes it to the next assignee, else the rotation's pick (lexito
        // #956 sat on its author). With nobody else to take it, it stays flagged on the author.
        let counting = flow.reviews[tier] ?? []
        let authorCannotCount = who.map(takableKinds.contains) ?? false && rule.when.contains("no_review_or_response_newer")
            && !counting.isEmpty && counting.allSatisfy(\.notByAuthor)
        let isAuthor = { (login: String?) in login?.caseInsensitiveCompare(pr.author) == .orderedSame }
        if authorCannotCount, who == "assignee", isAuthor(owner) {
            let other = resolve(who, pr: pr, flow: flow, skippingAuthor: true)
            if other.owner != nil { (owner, fromRotation) = other }
        }
        let ownerWroteIt = authorCannotCount && isAuthor(owner)
        let hasDispatch = flow.dispatch[rule.move] != nil
        // An agent's review waits for the head's CI: a review of a head its checks reject is
        // paid for twice, once now and once on the push that fixes it. A person's review is theirs
        // to time, and a red check is complete: the review still says what the code needs.
        let pending = rule.move == reviewMove && hasDispatch ? pendingChecks(of: pr, flow: flow, now: now) : []
        return Move(name: rule.move, owner: owner, ownerFromRotation: fromRotation, tier: tier,
                    hasDispatch: hasDispatch && pending.isEmpty,
                    labels: completionLabels(of: rule, in: flow), ownerWroteIt: ownerWroteIt, tierReason: verdict.reason,
                    pendingChecks: pending)
    }

    static let reviewMove = "review"
    /// The label that holds an approved PR's merge until a person removes it.
    public static let holdLabel = "hold"

    /// The head's checks still running, in GitHub's order, then the checks the flow's
    /// `checks_green:` predicates name that the head has none of: a workflow GitHub has queued but
    /// not yet registered as a run shows as nothing for some seconds after a push. A flow that
    /// names no check cannot tell that gap from a repo without CI, so a head with no checks is
    /// held as `checks to register` for `registration` after the PR last changed, and judged
    /// complete after that.
    static func pendingChecks(of pr: PullRequest, flow: Flow, now: Date) -> [String] {
        var names: [String] = []
        for check in pr.checks where check.state == .pending && !names.contains(check.name) { names.append(check.name) }
        let present = Set(pr.checks.map(\.name))
        var named = false
        for rule in flow.moves {
            for name in requiredChecks(of: rule) {
                named = true
                if !present.contains(name), !names.contains(name) { names.append(name) }
            }
        }
        if !named, pr.checks.isEmpty, now.timeIntervalSince(pr.updatedAt) < registration { names.append(unregistered) }
        return names
    }

    /// How long after a push GitHub may still be registering the head's workflow runs.
    static let registration: TimeInterval = 120
    static let unregistered = "checks to register"

    static let checksPredicate = "checks_green"

    /// The names of the head's checks that ended red, in the rollup's order: `checks_red` and
    /// the `{red_checks}` placeholder of a repo's prompt.
    public static func redChecks(of pr: PullRequest) -> [String] {
        pr.checks.filter { $0.state == .failure }.map(\.name)
    }

    /// The head's checks that ran and failed, for the row: a skipped or neutral check holds a
    /// gate but is no failure to show or re-run.
    public static func failedChecks(of pr: PullRequest) -> [String] {
        pr.checks.filter(\.failed).map(\.name)
    }

    /// The names of a `checks_green:` predicate, comma-separated and trimmed; nil when any is
    /// empty, so `checks_green:` gates nothing open.
    static func checkNames(_ list: String) -> [String]? {
        let names = list.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return names.isEmpty || names.contains("") ? nil : names
    }

    /// Whether each `checks_green:` predicate of the rule names its checks. One that does not
    /// (`checks_green:`, `checks_green:a,`) never holds, whatever the head's checks say.
    static func namesItsChecks(_ rule: MoveRule) -> Bool {
        rule.when.filter { $0.hasPrefix(checksPredicate + ":") }
            .allSatisfy { checkNames(String($0.dropFirst(checksPredicate.count + 1))) != nil }
    }

    /// The checks a rule's `checks_green:` predicates name, in order of first appearance.
    static func requiredChecks(of rule: MoveRule) -> [String] {
        var names: [String] = []
        for predicate in rule.when where predicate.hasPrefix(checksPredicate + ":") {
            for name in checkNames(String(predicate.dropFirst(checksPredicate.count + 1))) ?? [] where !names.contains(name) {
                names.append(name)
            }
        }
        return names
    }

    /// The GitHub checks the PR's move waits on: the command re-reads them on the exact head right
    /// before it runs. Empty when the producing rule has no `checks_green:` or no rule matches.
    public static func requiredChecks(for pr: PullRequest, flow: Flow) -> [String] {
        rule(for: pr, flow: flow).map(requiredChecks(of:)) ?? []
    }

    /// The checks every rule for `move` names: the owner's Merge is gated by all of the flow's
    /// merge rules, not only by the one that holds.
    public static func requiredChecks(ofMove move: String, flow: Flow) -> [String] {
        var names: [String] = []
        for rule in flow.moves where rule.move == move {
            for name in requiredChecks(of: rule) where !names.contains(name) { names.append(name) }
        }
        return names
    }

    /// The rule's `label:` conditions that no other rule names: removing one ends this move and
    /// can't skip or start another.
    static func completionLabels(of rule: MoveRule, in flow: Flow) -> [String] {
        let others = Set(flow.moves.filter { $0.move != rule.move || $0.when != rule.when }.flatMap(\.when))
        return rule.when.filter { $0.hasPrefix("label:") && !others.contains($0) }.map { String($0.dropFirst("label:".count)) }
    }

    public static func isDispatchable(_ move: Move, pr: PullRequest, flow: Flow, me: String) -> Bool {
        move.hasDispatch && !move.ownerWroteIt && move.isMine(me) && pr.baseRef == flow.base
            && !Release.isRelease(pr, flow: flow) && trustedAssociations.contains(pr.authorAssociation)
    }

    /// The `who` kinds a GitHub field owns, which Take it can move to me: `assignee` through the
    /// PR's assignees, `reviewer` through its requested reviewers.
    static let takableKinds: Set<String> = ["assignee", "reviewer"]

    /// The producing rule's `who` for the PR's tier: `author`, `assignee`, `reviewer` or a login.
    public static func ownerKind(for pr: PullRequest, flow: Flow) -> String? {
        rule(for: pr, flow: flow)?.who.value(for: tier(of: pr, rule: flow.tier))
    }

    /// Take it: the PR's move once its owning field names me alone, when that makes it mine to
    /// start. Only an `assignee` or `reviewer` move moves this way; an `author` or named one stays
    /// with its person.
    public static func takeover(of pr: PullRequest, flow: Flow, me: String) -> Move? {
        guard let current = move(for: pr, flow: flow), current.hasDispatch, !current.isMine(me),
              let kind = ownerKind(for: pr, flow: flow), takableKinds.contains(kind) else { return nil }
        // GitHub refuses a review request to the PR's author: no dead button.
        if kind == "reviewer", pr.author.caseInsensitiveCompare(me) == .orderedSame { return nil }
        var taken = pr
        if kind == "reviewer" { taken = requesting(me, on: pr, flow: flow) } else { taken.assignees = [me] }
        guard let after = move(for: taken, flow: flow), after.name == current.name, after.isMine(me),
              isDispatchable(after, pr: taken, flow: flow, me: me) else { return nil }
        return after
    }

    /// `pr` once `login` is asked for a review now, as `GitHub.handReview` writes it: the only
    /// requested reviewer before the first counting review, one more request after it.
    public static func requesting(_ login: String, on pr: PullRequest, flow: Flow, now: Date = .now) -> PullRequest {
        var asked = pr
        let others = isReReview(pr, flow: flow)
            ? pr.requestedReviewers.filter { $0.caseInsensitiveCompare(login) != .orderedSame } : []
        asked.requestedReviewers = others + [login]
        asked.reviewRequestedAt[login.lowercased()] = now
        return asked
    }

    /// A `reviewer` move after the PR's first counting review: its reviewer keeps it, and only a
    /// review request newer than that review (Take it, Give to, a handover, a person) moves it.
    /// The sync's own take never does.
    public static func isReReview(_ pr: PullRequest, flow: Flow) -> Bool {
        ownerKind(for: pr, flow: flow) == "reviewer" && latestReview(of: pr, flow: flow) != nil
    }

    /// Give to: the reviewers a PR of mine can be handed to, in the flow's order. Only a move a
    /// GitHub field owns moves this way, and only off someone else (or the rotation): the
    /// author never reviews their own PR, and the current owner is already there.
    public static func giveTargets(for pr: PullRequest, flow: Flow, me: String) -> [String] {
        let same = { (a: String, b: String) in a.caseInsensitiveCompare(b) == .orderedSame }
        guard same(pr.author, me), let current = move(for: pr, flow: flow), !current.isMine(me),
              let kind = ownerKind(for: pr, flow: flow), takableKinds.contains(kind) else { return [] }
        return (flow.reviewers ?? []).filter { login in !same(login, me) && current.owner.map { !same(login, $0) } ?? true }
    }

    /// Handover: a `review` another reviewer has left for longer than the flow's `handOverHours`
    /// becomes mine to run, once its owning field names me. Only a reviewer of the flow who is
    /// not the author, only a review someone else owns, and once per head: the comment the
    /// takeover leaves carries `handoverMarker`, and no Mac takes the same head twice.
    public static func handover(of pr: PullRequest, flow: Flow, me: String, now: Date = .now) -> Move? {
        let same = { (a: String, b: String) in a.caseInsensitiveCompare(b) == .orderedSame }
        guard let hours = flow.handOverHours, let current = move(for: pr, flow: flow), current.name == reviewMove,
              !same(pr.author, me), (flow.reviewers ?? []).contains(where: { same($0, me) }),
              !pr.btonMarkers.contains(handoverMarker(head: pr.headSha)),
              let since = Staleness.since(pr), now.timeIntervalSince(since) > hours * 3600 else { return nil }
        return takeover(of: pr, flow: flow, me: me)
    }

    /// The marker of the handover comment on a head.
    public static func handoverMarker(head: String) -> String { "handover review@\(head.prefix(12))" }

    /// `author`, `assignee` (the first assignee; with `skippingAuthor`, the first who is not the
    /// PR's author), `reviewer` (who wrote the latest counting review, else the first requested
    /// reviewer), each of the last two with the rotation when nobody is left, `approver` (whoever
    /// wrote the latest counting review or decision: GitHub ends a reviewer's request once they
    /// review, so "merge, by whoever approved" cannot be said with `reviewer`), or a literal login.
    static func resolve(_ who: String?, pr: PullRequest, flow: Flow,
                        skippingAuthor: Bool = false) -> (owner: String?, fromRotation: Bool) {
        switch who {
        case nil: return (nil, false)
        case "author": return (pr.author, false)
        case "assignee":
            return pr.assignees.first { !skippingAuthor || $0.caseInsensitiveCompare(pr.author) != .orderedSame }
                .map { ($0, false) } ?? rotation(for: pr, flow: flow)
        case "reviewer":
            // GitHub ends a reviewer's request when Bton files their review, so after round 1 the
            // requested reviewers no longer say who wrote the findings the re-review checks: only
            // a request made after that review does, the newest one first.
            if let review = findingsOwner(of: pr, flow: flow) ?? latestReview(of: pr, flow: flow) {
                let askedAt = { (login: String) in pr.reviewRequestedAt[login.lowercased()] ?? .distantPast }
                let newer = pr.requestedReviewers.filter { askedAt($0) > review.createdAt }
                return (newer.max { askedAt($0) < askedAt($1) } ?? review.author, false)
            }
            return pr.requestedReviewers.first.map { ($0, false) } ?? rotation(for: pr, flow: flow)
        case "approver": return (reviews(of: pr, flow: flow).last?.author, false)
        case let login?: return (login, false)
        }
    }

    /// The rejection of the head its own author has not approved since, nor a decision: a `fixed`
    /// sends it back to that reviewer, never to whoever approved over it (bton #5).
    static func findingsOwner(of pr: PullRequest, flow: Flow) -> Review? {
        let facts = Facts(pr: pr, flow: flow, reviews: reviews(of: pr, flow: flow))
        return standingRejection(in: facts.reviews, fixedAt: nil, decisionHeading: flow.decision?.heading,
                                 countsForHead: facts.countsForHead)
            .flatMap { $0.author?.caseInsensitiveCompare(pr.author) == .orderedSame ? nil : $0 }
    }

    /// The PR's latest counting review by someone other than its author: a decision rules on a
    /// review and owns no round, and a review by the author (a tier that counts one) never hands
    /// the author a review.
    static func latestReview(of pr: PullRequest, flow: Flow) -> Review? {
        let decision = flow.decision?.heading
        return reviews(of: pr, flow: flow).last { review in
            review.heading != decision && review.author.map { $0.caseInsensitiveCompare(pr.author) != .orderedSame } ?? false
        }
    }

    /// `reviewers` without the author, indexed by the PR number: the same pick on every Mac, for
    /// a `reviewer` move before its first counting review.
    private static func rotation(for pr: PullRequest, flow: Flow) -> (owner: String?, fromRotation: Bool) {
        let pool = (flow.reviewers ?? []).filter { $0.caseInsensitiveCompare(pr.author) != .orderedSame }
        guard !pool.isEmpty else { return (nil, false) }
        return (pool[pr.number % pool.count], true)
    }

    static func firstLine(of body: String) -> String {
        String(body.prefix { !$0.isNewline })
    }

    /// The facts one PR's predicates are judged on.
    struct Facts {
        let pr: PullRequest
        let flow: Flow
        let reviews: [Review]

        var latest: Review? { reviews.max { $0.createdAt < $1.createdAt } }

        /// More checks on the head than were read is a guess, and a gate never passes on a guess.
        /// A PR that edits a workflow is not one: its check ran the PR's copy of the workflow as
        /// it ran the PR's copy of every script the workflow calls, and the review vouches for
        /// both. A flow that wants another reader on CI changes raises their tier (`tier.paths`).
        var checksReadable: Bool { !pr.checksTruncated }

        /// The reviews since the latest decision; a decision itself is never a round.
        var rounds: [Review] {
            guard let heading = flow.decision?.heading else { return reviews }
            let decided = reviews.filter { $0.heading == heading }.map(\.createdAt).max()
            return reviews.filter { review in review.heading != heading && decided.map { review.createdAt > $0 } ?? true }
        }

        var latestFixed: Date? { FlowEngine.latestFixed(in: pr.comments, fixed: flow.fixed) }

        var standingRejection: Review? {
            FlowEngine.standingRejection(in: reviews, fixedAt: latestFixed, decisionHeading: flow.decision?.heading,
                                         countsForHead: countsForHead)
        }

        /// The review names the head, or a commit the head only adds git's own merges of the base
        /// to (`PullRequest.carriedHeads`). GitHub's list of merge parents is never enough.
        /// An approval names that commit by its whole id: a commit whose id starts with eight
        /// chosen digits takes minutes to make, so the start of an id could pass a commit nobody
        /// read. A rejection counts by the digits it gives, as it always did: one taken for the
        /// wrong commit holds the PR or sends it to its fix or its decision and approves nothing,
        /// and whoever can push to a PR can bring a rejection on it anyway.
        func countsForHead(_ review: Review) -> Bool { FlowEngine.counts(review, heads: [pr.headSha] + pr.carriedHeads) }

        func holds(_ predicate: String) -> Bool {
            // Empty parts are kept, so "draft:" is malformed rather than "draft", and "" cannot trap.
            let parts = predicate.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            switch (parts[0], parts.count > 1 ? parts[1] : nil) {
            case let ("label", name?):
                return pr.labels.contains(name)
            case ("draft", nil):
                return pr.isDraft
            case ("conflicting", nil):
                return pr.conflicting
            case ("no_review_or_response_newer", nil):
                guard let latest else { return true }
                return !countsForHead(latest) || (latestFixed.map { $0 > latest.createdAt } ?? false)
            case ("approved_current_head", nil):
                guard let latest else { return false }
                return latest.verdict == .approve && countsForHead(latest) && standingRejection == nil
            case ("latest_review_changes_or_blocked", nil):
                // A standing rejection under an approve is still the author's to answer.
                return latest.map { $0.verdict != .approve } ?? false || standingRejection != nil
            case let ("changes_rounds_at_least", count?):
                guard let latest, latest.verdict != .approve, let needed = Int(count) else { return false }
                return rounds.filter { $0.verdict != .approve }.count >= needed
            case let ("checks_green", names?):
                guard let names = FlowEngine.checkNames(names), checksReadable else { return false }
                return names.allSatisfy { name in pr.checks.contains { $0.name == name && $0.state == .success } }
            case ("checks_red", nil):
                // A red check on the head: the author's to fix, where a pending one may yet turn green.
                return checksReadable && !FlowEngine.redChecks(of: pr).isEmpty
            case let ("checks_red", names?):
                guard let names = FlowEngine.checkNames(names), checksReadable else { return false }
                let red = FlowEngine.redChecks(of: pr)
                return names.contains { red.contains($0) }
            default:
                // An unknown predicate never holds, so a typo in a flow never starts anything.
                return false
            }
        }
    }
}
