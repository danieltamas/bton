import Foundation

/// Which agent runs a move, by hat: the repo's own pick for the role over the hat's pick over the
/// flow's agent, and the hat's fallback in place of any of them that is unavailable.
extension Engine {
    /// An agent move run under its hat. The repo's Issue work pick stands over the coder hat for the
    /// issue work it names (intake, the registry), never for a PR's fix or resolve, which it never
    /// ran; the repo's Reviewer stands over the reviewer hat, and its review rules follow every
    /// review here, both reviewers' prompts. A move no hat owns, a command move and a review the
    /// agent posts itself keep the flow's agent. A job with tools denied (a decision under the
    /// owner's login) takes no agent but Claude, the only one that enforces them.
    static func hatted(_ candidate: DispatchCandidate, repo: WatchedRepo, hats: [String: HatSettings],
                       agents: [String: AgentTemplate], unavailable: Set<String> = []) -> DispatchCandidate {
        guard candidate.agent != nil, let hat = Hats.hat(for: candidate.key.move) else { return candidate }
        if hat == .reviewer, !candidate.postComment { return candidate }
        var made = candidate
        let own: String? = switch hat {
        case .coder: [IssueIntake.move, FeatureJob.move].contains(candidate.key.move) ? repo.work : nil
        case .reviewer: repo.reviewer
        case .triager, .decider: nil
        }
        let pick = own.flatMap(AgentPick.init).flatMap { agents[$0.agent] != nil ? $0 : nil } ?? Hats.pick(for: hat, settings: hats, agents: agents)
        if let pick, mayRun(pick, candidate, agents: agents) { made.run(as: pick) }
        if hat == .reviewer, let rules = repo.reviewRules?.trimmingCharacters(in: .whitespacesAndNewlines), !rules.isEmpty {
            let suffix = "\n\nReview rules from the reviewer:\n" + rules
            made.prompt = made.prompt.map { $0 + suffix }
            made.secondPrompt = made.secondPrompt.map { $0 + suffix }
        }
        // The same agent under another model has the same account and login: no fallback for itself.
        guard let usual = made.agent, let fallback = Hats.fallback(for: hat, settings: hats, agents: agents),
              fallback.agent != usual, mayRun(fallback, candidate, agents: agents) else { return made }
        made.fallback = fallback
        guard unavailable.contains(usual) else { return made }
        made.fallback = AgentPick(agent: usual, model: made.model, effort: made.effort)
        made.run(as: fallback)
        made.standsInFor = usual
        // Both out: the move waits for the first one back rather than fail under either.
        made.waitsForAgent = unavailable.contains(fallback.agent)
        if hat == .reviewer { made.prompt = made.prompt.map { $0 + Hats.fallbackNote(usual: usual, fallback: fallback) } }
        return made
    }

    /// Tools denied to a job are enforced by Claude alone.
    private static func mayRun(_ pick: AgentPick, _ candidate: DispatchCandidate, agents: [String: AgentTemplate]) -> Bool {
        candidate.denied.isEmpty || agents[pick.agent]?.argv.first.map(AgentHardening.isClaude) == true
    }

    /// The agents that can run nothing here now: logged out, out of credits, or not installed.
    func unavailableAgents(_ config: BtonConfig) -> Set<String> {
        let missing = config.agents.filter { $0.value.argv.first.flatMap { Executables.resolve($0) } == nil }.keys
        return heldAgents().union(AgentCredits.spent(jobs: jobs.all())).union(missing)
    }

    /// How the repo's issue work runs here: its own Issue work pick, else the coder hat's.
    static func coderPick(_ repo: WatchedRepo, config: BtonConfig) -> AgentPick? {
        repo.work.flatMap(AgentPick.init).flatMap { config.agents[$0.agent] != nil ? $0 : nil }
            ?? Hats.pick(for: .coder, settings: config.hatSettings, agents: config.agents)
    }
}

private extension DispatchCandidate {
    mutating func run(as pick: AgentPick) {
        agent = pick.agent
        model = pick.model
        effort = pick.effort
    }
}
