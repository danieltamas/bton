import CryptoKit
import Foundation

/// A repo's registry with every feature's standing, as the repo page shows it.
public struct FeatureReport: Sendable, Equatable {
    public let repo: String
    public let registry: RegistryStatus
    /// By feature id.
    public var standings: [String: FeatureStanding] = [:]
    /// The oldest commit on the base that the release branch lacks, and how many there are.
    public var unreleasedSince: Date?
    public var aheadCommits: Int?
    /// Where the release stands; nil without a `release` section.
    public var release: ReleaseStanding?
    /// The latest `live` date across features; nil without a `release` section.
    public var lastRelease: Date?
    public var hasRelease: Bool
    /// The registry job's PR the registry was read from, while the base has none and the PR is
    /// open: the page shows what the job made before the team merges it.
    public var previewPullRequest: Int?
    /// What GitHub said about the linked issues and PRs: the detail's titles and dates.
    public var facts = FeatureFacts()
    public var readAt: Date?
    /// Why the registry or its facts could not be read this time; the rest is from the last
    /// good read.
    public var problem: String?

    public init(repo: String, registry: RegistryStatus, hasRelease: Bool) {
        self.repo = repo
        self.registry = registry
        self.hasRelease = hasRelease
    }
}

/// What the engine keeps between ticks per repo: the facts cost one GitHub query per 50 links,
/// so they are read again only when something could have changed them.
struct FeatureState: Sendable {
    /// The registry file's SHA-256: it holds across launches, unlike Swift's `hashValue`.
    var registryHash = ""
    var facts = FeatureFacts()
    var factsAt: Date?
    /// When every linked number was last read, not only the unsettled ones.
    var allFactsAt: Date?
    var report: FeatureReport?
    var lastProblem: String?
}

extension Engine {
    /// Facts older than this are read again at the next sync, whatever happened.
    static let factsEvery: TimeInterval = 600
    /// Between these, a due read asks only for the unsettled numbers (`FeatureFacts.unsettled`):
    /// all 1,160 of kazu's links took 52 s a read (2026-12-02). The full read catches what the
    /// open lists cannot show, such as an issue reopened past the issue read's pages.
    static let allFactsEvery: TimeInterval = 6 * 3_600

    /// The repo's report for this tick: the registry from the branch PRs merge into, the facts
    /// when due, the standings always. Its own failure never marks the repo unread.
    func readFeatures(repo: WatchedRepo, flow: Flow?, defaultBranch: String, viewer: String, merged: [MergedPullRequest],
                      pullRequests: [PullRequest]) async -> FeatureReport {
        let key = repo.slug.lowercased()
        var state = featureStates[key] ?? FeatureState()
        let hasRelease = flow?.release != nil
        let base = flow?.base ?? defaultBranch
        let to = flow?.release?.to ?? defaultBranch
        var report: FeatureReport
        do {
            var data = try await github.file(repo: repo.slug, path: FeatureRegistry.relativePath, branch: repo.branch)
            var preview: Int?
            // The base has none yet and the job's PR is open: its branch's file, marked as such.
            if data == nil, let pr = FeatureJob.openPullRequest(pullRequests, repo: repo.slug, me: viewer) {
                data = try await github.file(repo: repo.slug, path: FeatureRegistry.relativePath, branch: pr.headRef)
                preview = data == nil ? nil : pr.number
            }
            let status = FeatureRegistry.load(data)
            report = FeatureReport(repo: repo.slug, registry: status, hasRelease: hasRelease)
            report.previewPullRequest = preview
            if let registry = status.registry {
                let hash = data.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? ""
                if Self.factsDue(state, hash: hash, merged: merged, issues: openIssues[key] ?? [], now: .now) {
                    let factsStarted = Date.now
                    // Every number now and then; otherwise only those whose facts can still change.
                    let full = state.allFactsAt.map { Date.now.timeIntervalSince($0) >= Self.allFactsEvery } ?? true
                    let numbers = full ? registry.linkedNumbers
                        : FeatureFacts.unsettled(registry.linkedNumbers, known: state.facts,
                                                 openIssues: Set((openIssues[key] ?? []).map(\.number)),
                                                 openPullRequests: Set(pullRequests.map(\.number)))
                    let fresh = try await github.featureFacts(repo: repo.slug, numbers: numbers)
                    if full {
                        state.facts = fresh
                        state.allFactsAt = .now
                    } else {
                        // A number asked and not answered is gone (deleted, transferred): its old facts go too.
                        for number in numbers {
                            state.facts.issues[number] = nil
                            state.facts.pullRequests[number] = nil
                        }
                        state.facts.merge(fresh)
                    }
                    timing.add("\(repo.slug.split(separator: "/").last ?? "") facts", Date.now.timeIntervalSince(factsStarted))
                    state.factsAt = .now
                    state.registryHash = hash
                }
                let commits = state.facts.pullRequests.values.compactMap(\.mergeCommit)
                var git = FeatureGit()
                if let path = repo.path {
                    let gitStarted = Date.now
                    defer { timing.add("\(repo.slug.split(separator: "/").last ?? "") release dates", Date.now.timeIntervalSince(gitStarted)) }
                    git = await FeatureGit.read(clone: URL(fileURLWithPath: path, isDirectory: true), base: base, to: to,
                                                from: flow?.release?.from, commits: commits)
                    // A clone that could not be read would turn every live feature into an idea.
                    if let problem = git.problem { throw FeatureGit.Failure(command: "", reason: problem) }
                }
                report = Self.report(repo: repo.slug, registry: registry, facts: state.facts, git: git, base: base, hasRelease: hasRelease)
                report.previewPullRequest = preview
                report.facts = state.facts
            }
            report.readAt = .now
            state.lastProblem = nil
        } catch {
            // The last good report stands, with the reason; said once per reason, not every sync.
            let reason = error.localizedDescription
            report = state.report ?? FeatureReport(repo: repo.slug, registry: .none, hasRelease: hasRelease)
            report.problem = reason
            if state.lastProblem != reason { log("\(repo.slug): features not read: \(reason)") }
            state.lastProblem = reason
        }
        if let release = flow?.release {
            report.release = Release.standing(release: release, report: report, pullRequests: pullRequests, now: .now)
        }
        state.report = report
        featureStates[key] = state
        return report
    }

    /// Facts are read when none were, the registry changed, they are older than `factsEvery`,
    /// or a PR merged or an issue appeared since they were read.
    static func factsDue(_ state: FeatureState, hash: String, merged: [MergedPullRequest], issues: [OpenIssue], now: Date) -> Bool {
        guard let at = state.factsAt else { return true }
        if hash != state.registryHash || now.timeIntervalSince(at) >= factsEvery { return true }
        return merged.contains { $0.mergedAt > at } || issues.contains { $0.createdAt > at }
    }

    static func report(repo: String, registry: FeatureRegistry, facts: FeatureFacts, git: FeatureGit,
                       base: String, hasRelease: Bool) -> FeatureReport {
        var report = FeatureReport(repo: repo, registry: .ready(registry), hasRelease: hasRelease)
        for feature in registry.features {
            let areaPaths = registry.areas.first { $0.id == feature.area }?.paths ?? []
            report.standings[feature.id] = FeatureStatuses.standing(of: feature, facts: facts, git: git, base: base,
                                                                    hasRelease: hasRelease, areaPaths: areaPaths)
        }
        report.unreleasedSince = git.unreleasedSince
        report.aheadCommits = git.aheadCommits
        if hasRelease {
            report.lastRelease = report.standings.values.filter { $0.status == .live }.compactMap(\.since).max()
        }
        return report
    }
}

extension Engine {
    /// The registry job when due and the repo's code graph is built; a press made before that
    /// waits in line with the reason. An automatic run also asks the item's lease when the last
    /// run started on any Mac, so two Btons keep one nightly clock; a lease that cannot be read
    /// means no automatic run this tick.
    func featureJob(_ read: RepoRead, config: BtonConfig, leases: LeaseStore) async -> DispatchCandidate? {
        let agents = config.agents
        let slug = read.repo.slug
        let pick = Self.pick(repo: slug, item: FeatureJob.item)
        let pressed = next.contains(pick)
        // The areas come from the graph: without one, the job would draw them from the tree's layout.
        if let hold = CodeGraph.readiness(of: read.repo, python: CodeGraph.python(configured: config.graphifyPython), home: home,
                                          enabled: config.codeGraphs).hold {
            if pressed { deferred[pick] = hold }
            return nil
        }
        let make = { (teamLast: Date?) -> DispatchCandidate? in
            FeatureJob.candidate(jobs: self.jobs.all(), repo: slug, flow: read.flow,
                                 defaultBranch: read.repo.branch ?? read.defaultBranch, me: read.viewer,
                                 agents: agents, work: Self.coderPick(read.repo, config: config),
                                 registry: self.featureStates[slug.lowercased()]?.report?.registry ?? .none,
                                 pullRequests: read.pullRequests, startsMoves: read.repo.startsMoves, pressed: pressed, teamLast: teamLast)
        }
        guard let local = make(nil) else { return nil }
        if pressed { return local }
        guard let item = LeaseItem(FeatureJob.item), let state = try? await leases.state(of: item, in: slug) else { return nil }
        return make(FeatureJob.lastStart(state))
    }
}

extension Engine {
    /// The moves that get no feature context: the one that builds the registry, and the drafts
    /// of the owner's own words, which read the code map instead. A decision gets it: what the
    /// registry knows of the issue or PR in question is evidence for the ruling.
    static let movesWithoutContext: Set = [FeatureJob.move, NewIssues.move, IssueDrafts.move]

    /// The candidate with the registry's knowledge of its work attached, for an agent job of a
    /// repo whose registry loads. The prompt gains Bton's line naming the file and, for a job that
    /// edits the PR, the `Feature:` line the body carries.
    static func withFeatureContext(_ candidate: DispatchCandidate, report: FeatureReport?) -> DispatchCandidate {
        guard candidate.agent != nil, let prompt = candidate.prompt, !Self.movesWithoutContext.contains(candidate.key.move),
              candidate.attachments[FeatureContext.file] == nil,
              let report, let context = FeatureContext.make(for: candidate.target, issue: candidate.issue, report: report) else { return candidate }
        var made = candidate
        made.attachments[FeatureContext.file] = context.text
        // The `Feature:` line is for a job that edits a PR: not a comment-posting move, not the
        // supervisor, not a decision (which edits nothing, on a PR or an issue) and not a move
        // that works an issue from the base (a triage).
        let atBase = if case .branch = candidate.target { candidate.issue != nil } else { false }
        let writes = !candidate.postComment && ![Supervision.move, IssueDecisions.move].contains(candidate.key.move) && !atBase
        made.prompt = prompt + "\n\n" + FeatureContext.promptLine(feature: context.feature, writes: writes)
        return made
    }
}
