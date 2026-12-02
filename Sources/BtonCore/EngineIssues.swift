import Foundation

extension Engine {
    /// Load more never asks for more pages than this (500 issues).
    public static let issuePageCap = 10

    /// What Load more shows at once: the repo's issues to triage after the extra page, and
    /// whether GitHub holds more.
    public struct IssuePage: Sendable {
        public let triage: [TriageIssue]
        public let more: Bool
        /// The read these rows come from: a sync's snapshot from an earlier read does not replace them.
        public let revision: Int
    }

    /// A repo's open issues, as many pages as Load more asked for; a failure keeps the last read
    /// whole and never stops the repo's PR work. Answers whether the read went through. One read
    /// per repo at a time: a caller that finds one in flight waits for its answer, and reads again
    /// only when Load more asked for more pages since that read started.
    @discardableResult
    func readIssues(_ repo: String) async -> Bool {
        let slug = repo.lowercased()
        while let running = issueReads[slug] {
            let ok = await running.task.value
            if running.pages >= max(1, issuePages[slug] ?? 1) { return ok }
        }
        let id = UUID(), pages = max(1, issuePages[slug] ?? 1)
        let task = Task {
            let ok = await self.readIssuePages(repo, pages: pages)
            // Gone before the task ends, so no waiter wakes to a finished read and waits on it again.
            if self.issueReads[slug]?.id == id { self.issueReads[slug] = nil }
            return ok
        }
        issueReads[slug] = (id, pages, task)
        return await task.value
    }

    private func readIssuePages(_ repo: String, pages: Int) async -> Bool {
        let slug = repo.lowercased()
        let revision = (issueRevisions[slug] ?? 0) + 1
        issueRevisions[slug] = revision
        let started = Date.now
        var issues: [OpenIssue] = [], after: String?, untriaged: String?
        // The last full read had every open issue and is recent: only what changed since it is read.
        // A delta that fails, or none due, reads everything as before, in this same sync.
        if let full = fullIssueReads[slug], full.complete, pages <= full.pages,
           started.timeIntervalSince(full.at) < Self.fullIssueReadEvery,
           let from = issueDeltaFrom[slug], let cached = openIssues[slug],
           let changed = try? await github.changedIssues(repo: repo, since: from.addingTimeInterval(-Self.issueDeltaOverlap)),
           let stillOpen = try? await github.openIssueNumbers(repo: repo) {
            let replaced = Set(changed.open.map(\.number)).union(changed.closed)
            // A cached issue no longer open left without a CLOSED row (deleted, transferred): it goes too.
            issues = (changed.open + cached.filter { !replaced.contains($0.number) && stillOpen.contains($0.number) })
                .sorted { ($0.updatedAt ?? $0.createdAt) > ($1.updatedAt ?? $1.createdAt) }
            return await settleIssueRead(repo, issues: issues, revision: revision, started: started, pages: pages, more: false)
        }
        for page in 1...pages {
            do {
                let read = try await github.openIssues(repo: repo, after: after)
                issues += read.issues
                after = read.nextPage
                if page == 1 { untriaged = read.untriagedNext }
            } catch {
                log("\(repo): issues page \(page) not read: \(error.localizedDescription)")
                return false
            }
            if after == nil { break }
        }
        // The first page holds 100 issues to triage; a repo with more reads the rest, so the
        // Triage tab never misses an old one (bton #3).
        for page in 2...Self.issuePageCap {
            guard let cursor = untriaged else { break }
            do {
                let read = try await github.untriagedIssues(repo: repo, after: cursor)
                issues += read.issues
                untriaged = read.untriagedNext
            } catch {
                log("\(repo): issues to triage, page \(page) not read: \(error.localizedDescription)")
                return false
            }
        }
        guard await settleIssueRead(repo, issues: issues, revision: revision, started: started, pages: pages, more: after != nil) else { return false }
        // Every open issue was read (no page left): the next syncs read only what changed (`changedIssues`).
        fullIssueReads[slug] = (started, after == nil, pages)
        return true
    }

    /// A read's issues made the list: one copy each, whole rereads of what a job waits on, the
    /// label edits made here since, and the read's marks.
    private func settleIssueRead(_ repo: String, issues: [OpenIssue], revision: Int, started: Date, pages: Int, more: Bool) async -> Bool {
        let slug = repo.lowercased()
        var issues = issues
        // One copy per issue, the first, before the rereads: a second copy would outlive a reread that found it closed.
        var seen = Set<Int>()
        issues = issues.filter { seen.insert($0.number).inserted }
        // What an earlier read on its own said of an issue's timeline stands while the issue has not changed.
        var reads = wholeReads[slug] ?? [:]
        issues = issues.map { WholeRead.carried(reads, into: $0) }
        // A failed read keeps the page's copy: the card stays rather than vanishing on a hiccup.
        let rereadsStarted = Date.now
        for held in IssueIntake.heldByEvents(issues, jobs: jobs.all()) where !WholeRead.holds(reads, for: held) {
            let read: OpenIssue?
            do { read = try await github.openIssue(repo: repo, number: held.number) } catch { continue }
            guard let index = issues.firstIndex(where: { $0.number == held.number }) else { continue }
            // Closed since the page was read: gone from the list like any closed issue.
            if let read { issues[index] = read; reads[held.number] = WholeRead(of: read) ?? reads[held.number] } else { issues.remove(at: index) }
        }
        timing.add("\(repo.split(separator: "/").last ?? "") issue rereads", Date.now.timeIntervalSince(rereadsStarted))
        // A read started later (a Load more during a sync, or the reverse) owns the list now.
        guard issueRevisions[slug] == revision else { return false }
        openIssues[slug] = issues
        wholeReads[slug] = reads.filter { number, _ in issues.contains { $0.number == number && WholeRead.holds(reads, for: $0) } }
        // An edit made here after this read began is not in what GitHub answered: it stays on
        // top until a read that started after it; one this read already saw is done with.
        let kept = (labelEdits[slug] ?? []).filter { $0.at > started && $0.at > .now - Self.labelEditTTL }
        labelEdits[slug] = kept.isEmpty ? nil : kept
        for edit in kept { applyLabelEdit(edit, in: slug) }
        issuesReadThisTick.insert(slug)
        lastIssueReads[slug] = (.now, pages)
        issueDeltaFrom[slug] = started
        if more { issuesMore.insert(slug) } else { issuesMore.remove(slug) }
        return true
    }

    /// A label edit made on this Mac, as the engine keeps it until a read sees it on GitHub.
    public struct LabelEdit: Sendable {
        public let number: Int
        public let add: [String]
        public let remove: [String]
        /// The login the edit took off the issue (a give-back), if any.
        public let unassign: String?
        public let at: Date
    }

    /// An edit the reads never confirm (a repo gone from the config, a read failing for long) is
    /// forgotten after this.
    public static let labelEditTTL: TimeInterval = 600

    /// A label edit this Mac just made on GitHub: the issue shows it at once, and a read that
    /// started before the edit (a sync in flight when the owner pressed) cannot put the old
    /// labels back. The edit is dropped by the first read that started after it.
    public func noteLabelEdit(repo: String, number: Int, add: [String], remove: [String], unassign: String? = nil) {
        let slug = repo.lowercased()
        let edit = LabelEdit(number: number, add: add, remove: remove, unassign: unassign, at: .now)
        labelEdits[slug, default: []].append(edit)
        applyLabelEdit(edit, in: slug)
    }

    private func applyLabelEdit(_ edit: LabelEdit, in slug: String) {
        // The edit is not in any whole read's timeline, and GitHub's updatedAt may not show it yet:
        // the issue is read on its own again before a rule leans on its history.
        wholeReads[slug]?[edit.number] = nil
        guard let index = openIssues[slug]?.firstIndex(where: { $0.number == edit.number }) else { return }
        let issue = openIssues[slug]![index]
        let assignees = issue.assignees.filter { assignee in
            edit.unassign.map { $0.caseInsensitiveCompare(assignee) != .orderedSame } ?? true
        }
        openIssues[slug]![index] = issue.with(labels: RepoLabels.apply((add: edit.add, remove: edit.remove), to: issue.labels),
                                              assignees: assignees, stateChangedAt: edit.at)
    }

    /// Load more: the next sync reads one page more of the repo's issues, and keeps doing so.
    public func loadMoreIssues(repo: String) {
        let slug = repo.lowercased()
        issuePages[slug] = min(Self.issuePageCap, (issuePages[slug] ?? 1) + 1)
    }

    /// Load more, pressed: the extra page is read now, not at the next sync, and the rows to
    /// show come back. Nil when the read failed: the last list stands and the next sync reads
    /// the extra page again.
    public func readMoreIssues(repo: String) async -> IssuePage? {
        loadMoreIssues(repo: repo)
        guard await readIssues(repo) else { return nil }
        let slug = repo.lowercased()
        return IssuePage(triage: IssueTriage.pending(openIssues[slug] ?? []), more: issuesMore.contains(slug),
                         revision: issueRevisions[slug] ?? 0)
    }

    /// `flows` as read this tick: a repo's Decisions table makes its open rows for me asks too.
    func issueAsks(in repos: [WatchedRepo], me: String?, flows: [String: FlowStatus]) -> [IssueAsk] {
        guard let me else { return [] }
        return repos.flatMap { repo in
            IssueAsks.asks(openIssues[repo.slug.lowercased()] ?? [], me: me, table: flows[repo.slug]?.flow?.decide?.table)
        }.sorted { $0.askedAt > $1.askedAt }
    }

    /// Drafts the owner's reply to an ask at the next sync, first in line.
    public func requestDraft(_ ask: IssueAsk) {
        draftRequests.removeAll { $0.id == ask.id }
        draftRequests.append(ask)
        runNext(repo: ask.repo, item: "issue-\(ask.number)")
    }

    /// The draft jobs this repo's requests ask for, from the issues as read this tick. A request
    /// whose ask is gone or changed, or whose draft already ran, ends here; one whose issues were
    /// not read this tick waits for a read, rather than start on a thread that may be answered.
    func draftCandidates(repo: String, defaultBranch: String, me: String, agents: [String: AgentTemplate],
                         model: String, table: Flow.DecisionTable?) -> [DispatchCandidate] {
        guard issuesReadThisTick.contains(repo.lowercased()) else { return [] }
        let issues = openIssues[repo.lowercased()] ?? []
        let all = jobs.all()
        let ran = Set(all.map(\.key))
        // A draft I pressed Retry on asks again, as long as its comment is still the ask.
        for ask in IssueAsks.asks(issues, me: me, table: table)
        where DispatchPlanner.isRetry(IssueDrafts.key(for: ask), jobs: all) && !draftRequests.contains(where: { $0.id == ask.id }) {
            draftRequests.append(ask)
        }
        var made: [DispatchCandidate] = []
        draftRequests.removeAll { ask in
            guard ask.repo.caseInsensitiveCompare(repo) == .orderedSame else { return false }
            guard let issue = issues.first(where: { $0.number == ask.number }),
                  let candidate = IssueDrafts.candidate(ask: ask, issue: issue, agents: agents, defaultBranch: defaultBranch,
                                                        me: me, model: model, table: table),
                  !ran.contains(candidate.key) || DispatchPlanner.isRetry(candidate.key, jobs: all) else { return true }
            made.append(candidate)
            return false
        }
        return made
    }

    /// The decide jobs of the asks this repo's owner is away from: one per asking comment, when the
    /// repo starts its moves, from the issues as read this tick. An ask already decided (or being
    /// decided) waits for the sync that reads the decision and clears it; a failed one runs again on Retry.
    /// An issue Bton already ruled on `IssueDecisions.maxRulings` times since a person last spoke
    /// gets no further decide: its ask stays in Waiting on you, for the owner or whoever comes.
    func decideCandidates(repo: String, flow: Flow, defaultBranch: String, me: String, agents: [String: AgentTemplate]) -> [DispatchCandidate] {
        guard flow.decide != nil, issuesReadThisTick.contains(repo.lowercased()) else { return [] }
        let issues = openIssues[repo.lowercased()] ?? []
        let all = jobs.all()
        let ran = Set(all.filter { $0.retry != true }.map(\.key))
        return IssueAsks.asks(issues, me: me, table: flow.decide?.table).compactMap { ask in
            guard let issue = issues.first(where: { $0.number == ask.number }),
                  IssueDecisions.rulingsSinceHuman(issue: issue, me: me, jobs: all) < flow.maxRulings,
                  let candidate = IssueDecisions.candidate(ask: ask, issue: issue, flow: flow, agents: agents, defaultBranch: defaultBranch, me: me),
                  !ran.contains(candidate.key) else { return nil }
            return candidate
        }
    }

    /// The repo's next issue move (triage, stage, restage), when the repo starts its moves and
    /// its issues were read this tick: one new per sync, after the PRs, the intake and the decisions.
    /// A rule that asks whether a person demoted the issue reads its label events, which a page of
    /// 50 cuts to the oldest few: the issue it picks is read again on its own and the pick made
    /// again, until the pick stands on a whole read (or `wholeReadsPerPick` reads are spent and
    /// nothing starts this sync).
    func issueMoveCandidates(repo: String, flow: Flow, pullRequests: [PullRequest], me: String,
                             agents: [String: AgentTemplate]) async -> [DispatchCandidate] {
        let slug = repo.lowercased()
        guard flow.issues?.isEmpty == false, issuesReadThisTick.contains(slug) else { return [] }
        var reads = 0
        while true {
            guard let candidate = IssueMoves.candidate(issues: openIssues[slug] ?? [], flow: flow, pullRequests: pullRequests,
                                                       jobs: jobs.all(), repo: repo, me: me, agents: agents, ranElsewhere: issueMovesRanElsewhere),
                  let plan = candidate.issueMove else { return [] }
            guard IssueMoves.readsLabelEvents(plan.when), !isWhole(plan.number, in: slug) else { return [candidate] }
            guard reads < Self.wholeReadsPerPick, await readWhole(plan.number, in: repo) else { return [] }
            reads += 1
        }
    }

    static let wholeReadsPerPick = 5

    /// The issue read on its own, in place of its page copy: its label events and state change
    /// whole. False when the read failed; a closed issue leaves the list.
    func readWhole(_ number: Int, in repo: String) async -> Bool {
        let slug = repo.lowercased()
        let revision = issueRevisions[slug]
        let whole: OpenIssue?
        do { whole = try await github.openIssue(repo: repo, number: number) } catch {
            log("\(repo)#\(number): not read on its own: \(error.localizedDescription)")
            return false
        }
        // A page read that landed during this one owns the list: its copy stays, read again next time.
        guard issueRevisions[slug] == revision, var issues = openIssues[slug],
              let index = issues.firstIndex(where: { $0.number == number }) else { return false }
        if let whole { issues[index] = whole } else { issues.remove(at: index) }
        openIssues[slug] = issues
        if let whole, let read = WholeRead(of: whole) { wholeReads[slug, default: [:]][number] = read }
        // A label edit made here that GitHub may not answer with yet stays on top, as after a page read.
        for edit in labelEdits[slug] ?? [] where edit.number == number { applyLabelEdit(edit, in: slug) }
        return whole != nil
    }

    /// The issue's timeline as held now is a whole read's.
    func isWhole(_ number: Int, in slug: String) -> Bool {
        openIssues[slug]?.first { $0.number == number }.map { WholeRead.holds(wholeReads[slug] ?? [:], for: $0) } ?? false
    }

    /// What an issue's timeline said when it was read on its own, and GitHub's `updatedAt` then.
    /// A label, an assignment or a comment moves `updatedAt`, so while it is the same nothing the
    /// timeline holds has changed, and the page's cut copy takes the whole one's place.
    struct WholeRead: Codable, Equatable {
        let updatedAt: Date
        let stateChangedAt: Date?
        let labelEvents: [LabelEvent]

        init?(of issue: OpenIssue) {
            guard let updatedAt = issue.updatedAt else { return nil }
            self.updatedAt = updatedAt
            stateChangedAt = issue.stateChangedAt
            labelEvents = issue.labelEvents
        }

        static func holds(_ reads: [Int: WholeRead], for issue: OpenIssue) -> Bool {
            issue.updatedAt != nil && reads[issue.number]?.updatedAt == issue.updatedAt
        }

        static func carried(_ reads: [Int: WholeRead], into issue: OpenIssue) -> OpenIssue {
            guard holds(reads, for: issue), let read = reads[issue.number] else { return issue }
            return issue.with(stateChangedAt: read.stateChangedAt, labelEvents: read.labelEvents)
        }
    }

    /// Asks the agent for the next turn of a new issue, first in line at the next sync.
    public func requestCompose(_ request: NewIssues.Request) {
        composeRequests.removeAll { $0.key == request.key }
        composeRequests.append(request)
        runNext(repo: request.repo, item: request.key.item)
    }

    /// The turns this repo's requests ask for. A turn that already ran ends its request; one whose
    /// issues are not fresh (`issuesFresh`: read this sync, or kept from one under a poll old)
    /// waits for a read, so the agent never works from a stale list.
    func composeCandidates(repo: String, defaultBranch: String, me: String, agents: [String: AgentTemplate],
                           merged: [MergedPullRequest], issuesFresh: Bool,
                           clone: URL, codeGraph: Bool, model: String) -> [DispatchCandidate] {
        guard issuesFresh else { return [] }
        let issues = openIssues[repo.lowercased()] ?? []
        let all = jobs.all()
        let ran = Set(all.map(\.key))
        let codeMap = codeGraph ? NewIssues.codeMap(inClone: clone) : nil
        var made: [DispatchCandidate] = []
        composeRequests.removeAll { request in
            guard request.repo.caseInsensitiveCompare(repo) == .orderedSame else { return false }
            guard let candidate = NewIssues.candidate(request, issues: issues, merged: merged, codeMap: codeMap, agents: agents,
                                                      defaultBranch: defaultBranch, me: me, model: model),
                  !ran.contains(candidate.key) || DispatchPlanner.isRetry(candidate.key, jobs: all) else { return true }
            made.append(candidate)
            return false
        }
        return made
    }
}
