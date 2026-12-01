import Foundation

/// An open pull request as GitHub reports it. Who acts next is not decided here: the repo's
/// flow derives it (`FlowEngine`), and the app only displays it.
public struct PullRequest: Identifiable, Hashable, Sendable {
    public var id: String { "\(repo)#\(number)" }
    public let repo: String
    public let number: Int
    public let title: String
    /// "ghost" for a deleted account, as GitHub shows it.
    public let author: String
    /// OWNER, MEMBER, COLLABORATOR, CONTRIBUTOR, NONE…: only the first three are dispatched.
    public let authorAssociation: String
    public let url: URL
    public let headSha: String
    public let headRef: String
    public let baseRef: String
    public let body: String
    public let isDraft: Bool
    public var labels: [String]
    public var assignees: [String]
    /// The users GitHub shows as requested reviewers, in GitHub's order (teams are left out).
    /// A move with `who: reviewer` is owned through this field, never through `assignees`.
    public var requestedReviewers: [String] = []
    /// When each login was last asked for a review, by lowercased login, from the PR's latest
    /// review-request events: a request newer than the latest counting review moves a re-review.
    public var reviewRequestedAt: [String: Date] = [:]
    /// Oldest first, without Bton's own comments.
    public var comments: [PullRequestComment]
    public let updatedAt: Date
    /// When the PR was opened; nil where the read did not carry it.
    public var createdAt: Date?
    /// When the head commit was made; nil when GitHub did not say.
    public var headCommittedAt: Date?
    /// The keys of Bton's own marker comments on the PR (`stale-ping fix@<head>`), which are
    /// not in `comments`.
    public var btonMarkers: Set<String> = []
    /// GitHub says the PR conflicts with its base. False while GitHub is still working it out
    /// after a push, so nothing starts on a guess.
    public var conflicting = false
    /// The commits GitHub lists under the head's merge commits. It says there is a merge to look
    /// at and nothing more: which of them a review still counts for is `carriedHeads`.
    public var mergeOnlyAncestors: [String] = []
    /// The tip of the base branch at this read; nil when GitHub did not report it.
    public var baseSha: String?
    /// The commits whose review also counts for the head, nearest first: each merge commit
    /// between one and the head is git's own merge of the base, checked in this Mac's clone at
    /// the read that made this value (`MergeCarry`). Empty wherever that check did not run.
    public var carriedHeads: [String] = []
    /// Why that check stopped at a merge commit: what the commit is, or that it could not be
    /// checked. Nil when it stopped at an ordinary commit or did not run.
    public var carryRefusal: String?
    /// GitHub says the PR can merge into its base as it stands: what the panel's Merge needs
    /// beside a merge that is the flow's move.
    public var mergeable = false
    /// Set once the repo's flow has been evaluated; nil for a repo without a flow.
    public var move: Move?
    /// What a PR without a move waits for, set with `move` (`FlowEngine.judged`); nil when it has
    /// a move or no rule is one green check away.
    public var waiting: MoveWait?
    /// Why the latest approval does not count for the head (`FlowEngine.uncountedApproval`), set
    /// with `move` so a row says it for the read that gave its move; nil when the approval
    /// counts, there is none, or the repo has no flow. Shown, never decided on.
    public var uncountedApproval: String?
    /// What this Mac's jobs on the PR cost so far; nil without jobs or while a model has no price.
    public var cost: Decimal?
    /// One of this Mac's jobs is working on it now.
    public var isWorking = false
    /// Its move is mine and due, but held back for the session here that watches the PR
    /// (`bton watching`): the row says that session is on it rather than nothing.
    public var heldBySession = false
    /// The paths the PR changes, as far as one read gets (the first 100); empty when GitHub did not say.
    public var changedFiles: [String] = []
    /// The PR changes more files than were read: its tier counts as the highest.
    public var changedFilesTruncated = false
    /// The head lives in another repository (a fork): its branch names say nothing about this repo's.
    public var isCrossRepository = false
    /// GitHub's checks on the head commit (check runs and commit statuses), one per name: a
    /// re-run replaces the older run of the same name. Empty when the commit has none.
    public var checks: [CheckResult] = []
    /// GitHub listed more checks than were read: `checks_green` never holds on a guess.
    public var checksTruncated = false

    public init(repo: String, number: Int, title: String, author: String, authorAssociation: String, url: URL,
                headSha: String, headRef: String, baseRef: String, body: String, isDraft: Bool, labels: [String],
                assignees: [String], comments: [PullRequestComment], updatedAt: Date, move: Move? = nil) {
        self.repo = repo
        self.number = number
        self.title = title
        self.author = author
        self.authorAssociation = authorAssociation
        self.url = url
        self.headSha = headSha
        self.headRef = headRef
        self.baseRef = baseRef
        self.body = body
        self.isDraft = isDraft
        self.labels = labels
        self.assignees = assignees
        self.comments = comments
        self.updatedAt = updatedAt
        self.move = move
    }
}

/// One of GitHub's checks on a commit, reduced to what a gate needs.
/// GitHub's remaining quota for the token, as `gh api rate_limit` reports it.
public struct RateLimit: Hashable, Sendable {
    public let core: Int
    public let graphql: Int
    /// When the later of the two buckets fills again.
    public let resetsAt: Date

    public init(core: Int, graphql: Int, resetsAt: Date) {
        self.core = core
        self.graphql = graphql
        self.resetsAt = resetsAt
    }

    /// Nil when both buckets are at or above `floor`; else why the sync waits.
    public func hold(floor: Int) -> String? {
        guard floor > 0, core < floor || graphql < floor else { return nil }
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm"
        return "GitHub rate limit: core \(core), graphql \(graphql) left; reading again after \(clock.string(from: resetsAt))"
    }
}

public struct CheckResult: Hashable, Sendable {
    public let name: String
    public let state: State

    /// `success` is a completed check run that concluded SUCCESS, or a SUCCESS status; `pending`
    /// one still running (or an EXPECTED status); anything else, including neutral, skipped and
    /// cancelled, is `failure`: a gate that reads SKIPPED as green would pass a check that never ran.
    public enum State: String, Hashable, Sendable { case success, pending, failure }

    /// It ran and failed (failure, error, cancelled, timed out, startup failure): what a row
    /// shows red and a re-run can repeat. A skipped or neutral check is `failure` to a gate but
    /// never failed.
    public let failed: Bool
    /// It failed on its own (failure, error, timed out, startup failure): the only red a flake
    /// starts from. A cancelled run was stopped, and a neutral, skipped or stale one never ran
    /// red, so a green after either is not a flake (bton #4: CodeQL read non-success mid-upload).
    public let failedOnItsOwn: Bool

    public init(name: String, state: State, failed: Bool? = nil, failedOnItsOwn: Bool? = nil) {
        self.name = name
        self.state = state
        self.failed = failed ?? (state == .failure)
        self.failedOnItsOwn = failedOnItsOwn ?? self.failed
    }
}

public struct PullRequestComment: Hashable, Sendable {
    /// nil for a deleted account.
    public let author: String?
    /// GitHub's `authorAssociation` (OWNER, MEMBER, COLLABORATOR, CONTRIBUTOR, NONE…); nil when unknown.
    public let authorAssociation: String?
    public let body: String
    public let createdAt: Date

    public init(author: String?, authorAssociation: String? = nil, body: String, createdAt: Date) {
        self.author = author
        self.authorAssociation = authorAssociation
        self.body = body
        self.createdAt = createdAt
    }
}

/// One tick's read of a repo: who this Mac is, and what is open.
public struct OpenPullRequests: Sendable {
    public let viewer: String
    public let defaultBranch: String
    public let pullRequests: [PullRequest]
    /// The cursor of the next 100 PRs; nil on the last page.
    public var nextPage: String? = nil
}

public struct MergedPullRequest: Identifiable, Hashable, Sendable {
    public var id: String { "\(repo)#\(number)" }
    public let repo: String
    public let number: Int
    public let title: String
    public let author: String
    public let url: URL
    public let mergedAt: Date
    /// Sum of every agent session attributed to this PR; nil until the cost reader exists.
    public var totalCost: Decimal?
    /// The branch and the commit that merged: what a leftover worktree must be at to go.
    public var headRef = ""
    public var headSha = ""
}

/// An agent this Mac starts on a timer (Settings → Schedules): the owner's own prompt in one
/// watched repo, in a clean worktree of its default branch. An entry without repo, agent or
/// prompt (the skeleton's "Poll GitHub") runs nothing.
public struct ScheduleEntry: Identifiable, Hashable, Sendable, Codable {
    public var id: String { name }
    public var name: String
    public var everyMinutes: Int
    public var enabled: Bool
    public var lastRun: Date?
    public var repo: String?
    public var agent: String?
    public var prompt: String?
    /// The lease item's number (`schedule-<number>`), fixed when the entry is created.
    public var number: Int?
    public var timeoutMinutes: Int?
    /// Runs only when one of the repo's PRs was opened, updated or merged since the last
    /// successful run started, so a queue with nothing new costs nothing.
    public var onlyOnChange: Bool?
    /// The model every run uses (`--model`); nil leaves it to the agent's template.
    public var model: String?
    /// Other agents the run's Claude may ask through Bton's `ask` tool.
    public var helpers: [String]?

    public init(name: String, everyMinutes: Int, enabled: Bool, lastRun: Date? = nil, repo: String? = nil,
                agent: String? = nil, prompt: String? = nil, number: Int? = nil, timeoutMinutes: Int? = nil,
                onlyOnChange: Bool? = nil, model: String? = nil, helpers: [String]? = nil) {
        self.name = name
        self.everyMinutes = everyMinutes
        self.enabled = enabled
        self.lastRun = lastRun
        self.repo = repo
        self.agent = agent
        self.prompt = prompt
        self.number = number
        self.timeoutMinutes = timeoutMinutes
        self.onlyOnChange = onlyOnChange
        self.model = model
        self.helpers = helpers
    }

    /// A model name as `claude --model` and `codex --model` take it, never a flag or shell text.
    public static func isValidModel(_ model: String) -> Bool {
        model.count <= 100 && model.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._:\[\]-]*/) != nil
    }

    public static let everyMinutesRange = 5...10_080
    public static let timeoutMinutesRange = 1...480

    public func nextRun(after now: Date) -> Date {
        guard let lastRun else { return now }
        return max(now, lastRun.addingTimeInterval(TimeInterval(everyMinutes * 60)))
    }

    /// The lease item and job item; nil while the entry has nothing to run.
    public var item: String? {
        guard repo != nil, agent != nil, prompt?.isEmpty == false, let number else { return nil }
        return "schedule-\(number)"
    }

    /// What keeps the entry from saving, in the words the Schedules pane shows; nil when it can.
    /// `resolve` finds a program on this Mac, so a helper that is not installed is refused here
    /// instead of failing every run.
    public func problem(among others: [ScheduleEntry], agents: [String: AgentTemplate],
                        resolve: (String) -> String? = { Executables.resolve($0) }) -> String? {
        let name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return "Give the schedule a name." }
        if others.contains(where: { $0.number != number && $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            return "Another schedule is called \(name)."
        }
        if !Self.everyMinutesRange.contains(everyMinutes) { return "Run it every 5 minutes to 7 days." }
        if repo == nil { return "Choose the repo it runs in." }
        guard let agent, agents[agent] != nil else { return "Choose an agent from Settings → Agents." }
        if let model, !Self.isValidModel(model) { return "The model name has a character the agent would not accept." }
        if let problem = helpersProblem(agents: agents, resolve: resolve) { return problem }
        if prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true { return "Write the prompt." }
        if let timeoutMinutes, !Self.timeoutMinutesRange.contains(timeoutMinutes) { return "The time limit is 1 to 480 minutes." }
        return nil
    }

    private func helpersProblem(agents: [String: AgentTemplate], resolve: (String) -> String?) -> String? {
        guard let helpers, !helpers.isEmpty else { return nil }
        guard let agent, agents[agent]?.argv.first.map(AgentHardening.isClaude) == true else {
            return "Only a Claude agent can ask other agents."
        }
        if helpers.count > 3 { return "Pick up to three agents to ask." }
        var seen = Set<String>()
        for helper in helpers {
            if !seen.insert(helper).inserted { return "\(helper) is listed twice." }
            if helper == agent { return "\(helper) already runs the schedule." }
            guard let program = agents[helper]?.argv.first else { return "\(helper) is not an agent in Settings → Agents." }
            if resolve(program) == nil { return "\(helper) needs \(program), which is not installed on this Mac." }
        }
        return nil
    }

    /// A lease item number no other entry uses.
    public static func newNumber(avoiding others: [ScheduleEntry]) -> Int {
        let used = Set(others.compactMap(\.number))
        var number: Int
        repeat { number = Int.random(in: 1...999_999_999) } while used.contains(number)
        return number
    }
}
