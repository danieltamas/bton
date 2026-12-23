import Foundation

/// The side-effecting half of dispatch: claims the lease, prepares the worktree, runs the checks and
/// the agent or command, keeps the lease renewed, and records the job. One per Bton instance.
actor Dispatcher {
    @TaskLocal static var agentPollInterval: Duration = .seconds(2)

    static let renewEvery: Duration = .seconds(300)
    static let renewRetry: Duration = .seconds(30)
    static let renewMargin: TimeInterval = 120

    let github: GitHubClient
    let leases: LeaseStore
    let jobs: JobStore
    let home: BtonHome
    let log: @Sendable (String) -> Void
    let runner = ProcessRunner()
    /// Agents this instance started; Foundation reaps a child only while its Process lives.
    private var processes: [UUID: Process] = [:]
    /// A review job's second reviewer, by job.
    private var secondProcesses: [UUID: Process] = [:]
    /// Per job this instance runs, from the claim to `finish`: the lease as last written, the task
    /// renewing it, the lock that keeps other instances on this home from adopting the job, and
    /// the work before the agent starts (cancelled when the lease is lost).
    private var held: [UUID: Lease] = [:]
    private var renewals: [UUID: Task<Void, Never>] = [:]
    private var expiryWatches: [UUID: Task<Void, Never>] = [:]
    /// When each held lease was last renewed, for the late-renewal log line.
    private var renewedAt: [UUID: Date] = [:]
    /// The jobs whose lease has a renewal push in flight.
    private var renewing: Set<UUID> = []
    private var locks: [UUID: LocalLock] = [:]
    private var work: [UUID: Task<Void, Never>] = [:]
    /// The poll of each agent this instance runs, from its spawn to the job's end.
    private var watches: [UUID: Task<Void, Never>] = [:]
    /// The stop reason of the Pause switch: the job it ends is dispatched again after play.
    static let pausedReason = "paused"
    var lost: [UUID: String] = [:]
    var stopping: Set<UUID> = []
    /// Why Bton itself stopped a job (a review of a head that moved): the detail in place of "stopped".
    private var stopReasons: [UUID: String] = [:]
    /// Each watched repo's environment, by lowercased slug, to redact what a job posts.
    var environments: [String: [String: String]] = [:]
    /// What each running job's proof ran with before its agent, so the run after the push sees
    /// the same inputs: a setting changed meanwhile, or the pressed marker, must not turn a red
    /// proof green on its own.
    var proofRuns: [UUID: (environment: [String: String], timeout: Duration)] = [:]
    /// Each watched repo's work label, by lowercased slug.
    private(set) var workLabels: [String: String] = [:]
    /// The code graph store of each repo that builds one, by lowercased slug.
    private(set) var graphStores: [String: URL] = [:]
    /// Settings > Agents' line about the graph; nil is the default.
    private(set) var graphInstruction: String?
    /// This Mac's hats, for the playbook each job's agent reads first.
    private(set) var hats: [String: HatSettings] = [:]
    /// Called after every job ends, so the next one starts without waiting for the next tick.
    private var jobEnded: (@Sendable () -> Void)?

    func onJobEnded(_ handler: @escaping @Sendable () -> Void) { jobEnded = handler }

    /// `graphs` off: no job gets a graph, whatever the repos say.
    func useRepos(_ repos: [WatchedRepo], graphs: Bool = true, graphInstruction: String? = nil, hats: [String: HatSettings] = [:]) {
        self.hats = hats
        environments = Dictionary(repos.map { ($0.slug.lowercased(), $0.environment ?? [:]) }) { first, _ in first }
        workLabels = Dictionary(repos.compactMap { repo in repo.workLabel.map { (repo.slug.lowercased(), $0) } }) { first, _ in first }
        graphStores = graphs
            ? Dictionary(repos.filter(\.buildsGraph).map { ($0.slug.lowercased(), CodeGraph.store(for: $0.slug, home: home)) }) { first, _ in first }
            : [:]
        self.graphInstruction = graphInstruction
    }

    /// `home` is where the repos' graph stores live; the job store's home unless given.
    init(github: GitHubClient, leases: LeaseStore, jobs: JobStore, home: BtonHome? = nil, log: @escaping @Sendable (String) -> Void) {
        self.github = github
        self.leases = leases
        self.jobs = jobs
        self.home = home ?? jobs.home
        self.log = log
    }

    /// Picks up jobs a previous run of Bton left running: their agents outlive the app. A job
    /// whose lock another instance holds is that instance's.
    func adopt() async {
        for running in jobs.all() where running.status == .running && locks[running.id] == nil {
            var job = running
            guard let lock = LocalLock(jobs.lockURL(job.id)) else { continue }
            locks[job.id] = lock
            guard let pid = job.pid else {
                jobs.stopChecks(job.id)
                // The dead run's lease is still live for up to 15 minutes and keeps the PR from
                // starting again: `finish` releases what it holds, so hold it first.
                if let item = LeaseItem(job.key.item),
                   let current = try? await leases.current(item, in: job.key.repo, job: job.id, anyHost: true) {
                    held[job.id] = current
                }
                job.retry = resumesAfterDeath(job)
                await finish(job, status: .failed, detail: "Bton stopped before the job started its agent")
                continue
            }
            // Renewed at once: while Bton was down the lease may have run out, and the CAS on its
            // sha proves nobody took it meanwhile.
            guard let item = LeaseItem(job.key.item),
                  let current = try? await leases.current(item, in: job.key.repo, job: job.id, anyHost: true),
                  let lease = try? await leases.renew(current), lease.isLive(at: .now + Self.renewMargin) else {
                await terminateAll(job)
                job.retry = resumesAfterDeath(job)
                await finish(job, status: .failed, detail: "lease lost while Bton was not running")
                continue
            }
            // An agent that ended meanwhile goes through `watch` too, so its review is still posted.
            hold(lease, for: job.id)
            startWatching(job)
        }
    }

    /// `flow` is nil for a schedule, which has no checks and posts nothing. Returns once the job is
    /// recorded, or why it never started.
    @discardableResult
    func dispatch(_ candidate: DispatchCandidate, clone: URL, flow: Flow?, agents: [String: AgentTemplate],
                  environment: [String: String] = [:]) async -> DispatchOutcome {
        guard let item = LeaseItem(candidate.key.item) else { return .busy }
        var candidate = candidate
        let id = UUID()
        let rerun = DispatchPlanner.isRetry(candidate.key, jobs: jobs.all(), anyRound: candidate.answersChecks)
        // A check move's key has no round: its run under one, on any Mac, is the same run. A
        // person's press starts it all the same, like a retry.
        let anyRound = candidate.answersChecks && !candidate.pressed
        let key = candidate.key.description
        let lease: Lease
        do {
            var claim = try await leases.claim(item, in: candidate.key.repo, job: id, key: key, rerun: rerun, anyRound: anyRound)
            if case let .notClaimed(holder?) = claim, await freeOrphan(holder, item: item, repo: candidate.key.repo) {
                claim = try await leases.claim(item, in: candidate.key.repo, job: id, key: key, rerun: rerun, anyRound: anyRound)
            }
            switch claim {
            case let .claimed(claimed) where claimed.isLive(): lease = claimed
            case let .notClaimed(holder) where !rerun && (holder?.hasRun(key) == true || (anyRound && holder?.hasRunUnderRound(key) == true)):
                return .ran
            default: return .busy
            }
        } catch {
            log("\(candidate.key): lease not held (\(error.localizedDescription))")
            return .busy
        }
        // Under the lease, its history is the team's: another Mac may have started this move
        // between this sync's plan and the claim.
        if let cooldown = candidate.cooldown, let last = lease.record.lastStart(of: candidate.key.move, includingKey: false),
           Date.now.timeIntervalSince(last) < cooldown {
            log("\(candidate.key): not started, another run began \(Int(Date.now.timeIntervalSince(last) / 60)) min ago")
            try? await leases.release(lease, ran: false)
            return .busy
        }
        // Under the lease, the mark as it is now: a session that marked the PR after this sync's plan
        // checks the lease before it touches the branch, so one of the two always sees the other.
        if let me = candidate.move.owner, !candidate.pressed || candidate.pressInherited, SessionWatch.holds(candidate, me: me), let pr = candidate.pr,
           SessionWatch(home: home).isWatched(pr, repo: candidate.key.repo) {
            log("\(candidate.key): not started, the session watching it answers it")
            try? await leases.release(lease, ran: false)
            return .busy
        }
        // Under the lease, so no other Mac is reading the same issue: it must still be free.
        if case var .issue(plan) = candidate.target, let me = candidate.move.owner {
            switch await intakeStanding(plan, repo: candidate.key.repo, me: me) {
            case .claim:
                plan.resumes = false
                candidate.target = .issue(plan)
            case .resume:
                plan.resumes = true
                candidate.target = .issue(plan)
            case let .refuse(reason):
                log("\(candidate.key): not taken, \(reason)")
                try? await leases.release(lease, ran: false)
                return .busy
            }
        }
        // Under the lease, the issue as it is now: a decision in the owner's place does not start on
        // an issue closed, excepted or commented on since the read, nor on one that cannot be read.
        if let plan = candidate.decide {
            let live = try? await github.issueLive(repo: candidate.key.repo, number: plan.number)
            if let reason = live.map({ IssueDecisions.refusal($0, plan: plan) }) ?? "the issue could not be read again" {
                log("\(candidate.key): not decided, \(reason)")
                try? await leases.release(lease, ran: false)
                return .busy
            }
        }
        // Under the lease, the issue as it is now: an issue move does not start on an issue closed,
        // moved on or commented on since the read.
        if let plan = candidate.issueMove, let reason = await issueMoveRefusal(plan, repo: candidate.key.repo) {
            log("\(candidate.key): not started, \(reason)")
            try? await leases.release(lease, ran: false)
            return .busy
        }
        // Under the lease, the review as it is now: still the same teammate's, still waiting.
        // Then GitHub names me, and the PR says so, before the review runs.
        if let plan = candidate.handover, let flow,
           let reason = await takeOver(plan, candidate: candidate, clone: clone, flow: flow, lease: lease) {
            log("\(candidate.key): not taken over, \(reason)")
            try? await leases.release(lease, ran: false)
            return .busy
        }
        var job = Job(id: id, key: candidate.key, agent: candidate.agent, startedAt: .now, status: .running,
                      supervises: candidate.supervises, steered: candidate.steered ? true : nil)
        job.pressed = candidate.pressed ? true : nil
        job.pushes = candidate.pushes ? true : nil
        job.costCap = candidate.costCap ?? flow?.costPerJob
        job.fallback = candidate.fallback?.text
        job.issueMove = candidate.issueMove
        job.queueHeads = candidate.queueHeads
        job.proof = candidate.proof.isEmpty ? nil : candidate.proof
        // The agent may have logged out while the lease was claimed: its job waits with the others.
        guard !isLoggedOut(candidate.agent), let lock = LocalLock(jobs.lockURL(id)) else {
            try? await leases.release(lease, ran: false)
            return .busy
        }
        guard (try? jobs.save(job)) != nil else {
            lock.release()
            try? await leases.release(lease, ran: false)
            return .busy
        }
        locks[id] = lock
        hold(lease, for: id)
        log("\(candidate.key): started job \(id.uuidString)")
        jobs.note(id, "started \(candidate.key)")
        if let usual = candidate.standsInFor, let agent = candidate.agent {
            jobs.note(id, "\(usual) is unavailable: \(AgentPick(agent: agent, model: candidate.model, effort: candidate.effort).text) runs in its place")
        }
        // Not awaited: checks and a merge command run for minutes, and the sync that started them
        // would hold every refresh and button behind them. The saved job already counts as running.
        work[id] = Task { [candidate] in
            let job = await self.addWorkLabel(to: job)
            await self.run(job, candidate, clone: clone, flow: flow, agents: agents, environment: environment)
            self.work[id] = nil
        }
        return .started
    }

    /// Stops a job; the lease is released as the job finishes. A job another instance on this
    /// home runs is stopped through its agent, and that instance finishes it; an orphan is
    /// adopted first. `reason` is Bton's own (a head that moved), kept as the job's detail and
    /// noted in its log, where a press leaves "stopped".
    func stop(_ id: UUID, reason: String? = nil) async {
        if locks[id] == nil, LocalLock(jobs.lockURL(id)).map({ $0.release() }) != nil { await adopt() }
        let job = jobs.all().first(where: { $0.id == id })
        if let reason { jobs.note(id, reason) }
        guard locks[id] != nil else {
            // Another instance owns the job: it reads the request before it spawns or posts anything more.
            jobs.requestStop(id)
            for pid in [job?.pid, job?.second?.pid].compactMap({ $0 }) { signal(pid, SIGTERM) }
            return
        }
        stopping.insert(id)
        if let reason { stopReasons[id] = reason }
        work[id]?.cancel()
        if let job { await terminateAll(job) }
    }

    /// `stop`, then the job's end, whether its checks or its agent were running: the caller (the
    /// Pause switch) reports nothing running once it returns. A job another instance runs is only
    /// asked to stop, as in `stop`.
    func stopAndWait(_ id: UUID, reason: String) async {
        await stop(id, reason: reason)
        if let task = work[id] { await task.value }
        if let task = watches[id] { await task.value }
    }

    /// Links the repo's built graph into the job's worktree and says what the agent is told about
    /// it; nil when the repo has no graph yet. A name the tree already uses is left alone and
    /// noted: the graph is a help, never what fails a job.
    /// `tool` is the graph tool's name for a job without a shell, which asks the graph through it.
    private func graphLine(for repo: String, in worktree: URL, base: String, job: UUID, tool: String? = nil) -> String? {
        guard let store = graphStores[repo.lowercased()], CodeGraph.isBuilt(store), let marker = CodeGraph.marker(in: store) else { return nil }
        do {
            switch try CodeGraph.link(into: worktree, store: store) {
            case let .kept(reason):
                jobs.note(job, "\(CodeGraph.linkName) kept: \(reason)")
                return nil
            case let .relinked(from):
                jobs.note(job, "\(CodeGraph.linkName) led to \(from), now to the repo's graph")
            case .linked, .alreadyLinked, .moved:
                break
            }
        } catch {
            jobs.note(job, "\(CodeGraph.linkName) kept: \(error.localizedDescription)")
            return nil
        }
        // The search follows the base at every sync and the memory with it, while the graph is
        // rebuilt daily: the line names where the search and the memory are, not the graph's last build.
        var current = marker
        current.commit = CodeGraph.indexedCommit(of: store) ?? marker.commit
        current.memoryAt = GraphMemory.state(in: store)?.updatedAt ?? marker.memoryAt
        // The memory's files beside the graph, so a query's hit on memory/... opens in this tree.
        if current.memoryAt != nil {
            do { try GraphMemory.link(into: worktree, store: store) } catch { jobs.note(job, "\(GraphMemory.folderName) not linked: \(error.localizedDescription)") }
        }
        return CodeGraph.instructionLine(base: base, marker: current, template: graphInstruction, tool: tool)
    }

    /// Worktree, checks, then the command, or the agent's spawn: `watch` takes the agent from there.
    private func run(_ job: Job, _ candidate: DispatchCandidate, clone: URL, flow: Flow?,
                     agents: [String: AgentTemplate], environment: [String: String]) async {
        var job = job
        var candidate = candidate
        do {
            // A hand-edited config is checked here too: a bad variable fails the job before anything runs.
            if let problem = WatchedRepo.environmentProblem(environment) { throw DispatchError.environment(problem) }
            if !environment.isEmpty { try jobs.saveEnvironment(environment, for: job.id) }
            if !environment.isEmpty { jobs.note(job.id, "environment: \(environment.keys.sorted().joined(separator: ", "))") }
            let base: String, worktree: URL
            switch candidate.target {
            case let .pullRequest(pr):
                base = flow?.base ?? pr.baseRef
                worktree = try await Worktrees.prepare(clone: clone, pr: pr, base: base, ghPath: github.ghPath, runner: runner,
                                                       claimedBy: { await self.claimedByAnotherAgent($0) },
                                                       note: { [jobs, id = job.id] in jobs.note(id, $0) })
            case let .branch(branch):
                base = branch
                worktree = try await Worktrees.prepare(clone: clone, branch: branch, item: candidate.key.item,
                                                       ghPath: github.ghPath, runner: runner, note: { [jobs, id = job.id] in jobs.note(id, $0) })
            case let .issue(plan):
                base = plan.base
                worktree = try await prepareIssue(plan, clone: clone, job: job, environment: environment, timeout: candidate.timeout)
            }
            job.worktree = worktree.path
            // What a resolve starts from: the paths in conflict, for the repo page's hotspots.
            if candidate.key.move == "resolve", case .pullRequest = candidate.target {
                job.conflicts = await Worktrees.conflicts(in: worktree, base: base, ghPath: github.ghPath, runner: runner)
                if job.conflicts == nil { jobs.note(job.id, "git merge-tree could not list the conflicts") }
            }
            try jobs.save(job)
            jobs.note(job.id, "worktree \(worktree.path)")
            if candidate.agent != nil, candidate.prompt != nil, let pr = candidate.pr,
               candidate.key.move != Supervision.move, candidate.attachments[PREvidence.file] == nil {
                // What Bton read already, as data, so the agent fetches none of it again.
                let local = await PREvidence.read(worktree: worktree, base: base, ghPath: github.ghPath, runner: runner)
                let receipts = jobs.all().filter { $0.key.repo == candidate.key.repo && $0.key.head == pr.headSha }.compactMap(\.checked)
                var previous = flow.flatMap { PREvidence.previousReview(pr: pr, flow: $0) }
                if let review = previous?.review {
                    previous?.delta = await PREvidence.delta(worktree: worktree, base: base, reviewed: review.head,
                                                             ghPath: github.ghPath, runner: runner)
                }
                candidate.attachments[PREvidence.file] = PREvidence.text(pr: pr, local: local, receipts: receipts, previous: previous,
                                                                         reviewHeadings: flow?.allReviewHeadings ?? [], now: .now)
                candidate.prompt = Supervision.adding(PREvidence.promptLine(), to: candidate)
                if let secondPrompt = candidate.secondPrompt { candidate.secondPrompt = secondPrompt + "\n\n" + PREvidence.promptLine() }
            }
            // A fix agent learns the one ending without a push that Bton does not run again.
            if candidate.pushes, candidate.prompt != nil {
                candidate.prompt = Supervision.adding(DispatchPlanner.fixLine(fixed: flow?.fixed), to: candidate)
            }
            // A red check the move is sent to fix that is a known flake: rerun before changing code.
            if !candidate.move.redChecks.isEmpty,
               let line = Flakes.line(redChecks: candidate.move.redChecks,
                                      known: Flakes.known(FlakeStore.load(home: home), repo: candidate.key.repo)) {
                candidate.prompt = Supervision.adding(line, to: candidate)
            }
            let graphLine = graphLine(for: candidate.key.repo, in: worktree, base: base, job: job.id,
                                      tool: candidate.denied.isEmpty ? nil : Helpers.graphTool)
            if candidate.needsGraph, graphLine == nil { throw DispatchError.graphNotLinked }
            let values = try DispatchPlanner.repoValues(repo: candidate.key.repo, base: base, clone: clone)
            let checks = candidate.pr == nil || candidate.skipsChecks ? nil
                : candidate.checks ?? (candidate.key.move == "merge" ? flow?.checks?.beforeMerge : flow?.checks?.beforeSession)
            // Not in the saved environment: a posted "1" must not be redacted.
            let runEnvironment = candidate.pressed ? environment.merging(["BTON_PRESSED": "1"]) { $1 } : environment
            // The cache only around checks that run: a move without them neither restores nor saves.
            let cache = (checks?.isEmpty == false) ? flow?.checks?.cache : nil
            let cacheKey = cache.map { CheckCache.key(for: $0, in: worktree) }
            if let cache, let cacheKey {
                await CheckCache.restore(cache, key: cacheKey, into: worktree, home: home, repo: candidate.key.repo,
                                         note: { [jobs, id = job.id] in jobs.note(id, $0) })
            }
            if let checks, !checks.isEmpty,
               let failure = try await runChecks(checks, fresh: candidate.fresh ?? flow?.checks?.fresh ?? [],
                                                 together: candidate.together ?? flow?.checks?.together ?? [], job: &job, in: worktree, clone: clone, base: candidate.commandBase ?? base,
                                                 environment: runEnvironment, timeout: candidate.timeout) {
                // Unposted, the failure is not the known kind: nobody on the PR can read it.
                let posted = await postFailure(candidate, text: failure)
                return await finish(job, status: .failed,
                                    detail: (posted ? "check " : "posting the check failure failed: check ") + failure.prefix(300))
            }
            if let cache, let cacheKey {
                await CheckCache.save(cache, key: cacheKey, from: worktree, home: home, repo: candidate.key.repo,
                                      note: { [jobs, id = job.id] in jobs.note(id, $0) })
            }
            // Red before the work, or the move proves nothing: a proof that passes already is refused,
            // and one that could not run is never read as red.
            if !candidate.proof.isEmpty { proofRuns[job.id] = (runEnvironment, candidate.timeout) }
            for argv in candidate.proof {
                let status: Int32
                do {
                    status = try await runLogged(argv, in: worktree, job: job.id, environment: runEnvironment, timeout: candidate.timeout)
                } catch {
                    return await finish(job, status: .failed, detail: Proof.unrunDetail(argv, reason: error.localizedDescription))
                }
                if let detail = Proof.beforeDetail(argv, status: status, head: candidate.key.head) {
                    return await finish(job, status: .failed, detail: detail)
                }
                jobs.note(job.id, "proof `\(argv.joined(separator: " "))` exited \(status) before the agent: red, as it must be")
            }
            if let command = candidate.command, candidate.agent == nil {
                // The repo's scripts as merged into the base, never the PR's copy: a PR that edits its
                // merge script can't have Bton run the edit. Checks above test the PR, so they run its code.
                let base = candidate.commandBase ?? base
                guard WatchedRepo.isBranchName(base) else { throw DispatchError.worktree("invalid base branch \(base)") }
                // Made anew each time, so nothing an earlier run left (ignored files included) is run.
                let trusted = try await Worktrees.prepare(clone: clone, branch: base, item: "base-\(candidate.key.item)",
                                                          ghPath: github.ghPath, runner: runner, fresh: true,
                                                          note: { [jobs, id = job.id] in jobs.note(id, $0) })
                jobs.note(job.id, "command runs in \(trusted.path), \(base) as merged")
                // Last, so only seconds separate the read from the command; the command pins `{head}`
                // to close those.
                if let pr = candidate.pr {
                    var refusal = try await headRefusal(repo: candidate.key.repo, pr: pr.number, expected: candidate.key.head, job: job.id)
                    if refusal == nil, candidate.move.name == "merge", let flow {
                        refusal = try await reviewsRefusal(pr, move: candidate.move.name, flow: flow, job: job.id)
                    }
                    if refusal == nil {
                        refusal = try await checksRefusal(candidate.requiredChecks, repo: candidate.key.repo, head: candidate.key.head, job: job.id)
                    }
                    if refusal == nil, candidate.move.name == "merge", let labels = flow?.keepOpen?.labels {
                        refusal = try await keepOpenRefusal(labels, repo: candidate.key.repo, pr: pr.number, job: job.id)
                    }
                    if let refusal {
                        _ = await Worktrees.removeClean(trusted, clone: clone, ghPath: github.ghPath, runner: runner)
                        return await finish(job, status: .failed, detail: refusal)
                    }
                }
                job.review = reviewTarget(for: candidate, flow: flow)
                let out = jobs.outputURL(job.id).appendingPathExtension("post")
                let status = try await runLogged(command, in: trusted, job: job.id,
                                                 environment: job.review == nil ? runEnvironment : runEnvironment.merging(["BTON_OUT": out.path]) { $1 },
                                                 timeout: candidate.timeout)
                if await !Worktrees.removeClean(trusted, clone: clone, ghPath: github.ghPath, runner: runner) {
                    jobs.note(job.id, "kept \(trusted.path): the command left changes in it")
                }
                return await finishCommand(job, status: status, command: command, out: out)
            }
            guard let agent = candidate.agent, let template = agents[agent], var prompt = candidate.prompt else {
                return await finish(job, status: .failed, detail: "no agent or prompt for \(candidate.move.name)")
            }
            // The graph asked for the agent before it starts: it begins at the files the graph ranks
            // first, and the answer counts as its graph query for the graph-first gate.
            if graphLine != nil, let question = candidate.graphQuestion, let answer = await GraphSearch.preRun(question, in: worktree) {
                prompt += "\n\n" + answer
                FileManager.default.createFile(atPath: jobs.graphAskedURL(job.id).path,
                                               contents: Data(GraphSearch.rankedFiles(in: answer).joined(separator: "\n").utf8))
                jobs.note(job.id, "graph asked before the agent")
            }
            try Task.checkCancellation()
            if let holder = await claimedByAnotherAgent(worktree) {
                return await finish(job, status: .failed, detail: "another live agent has claimed this worktree, so none was started: \(holder)")
            }
            job.deadline = .now + candidate.timeout.timeInterval
            job.review = reviewTarget(for: candidate, flow: flow)
            let isClaude = template.argv.first.map(AgentHardening.isClaude) == true
            var instructions = isClaude ? try await TeamInstructions.read(clone: clone, base: base, runner: runner) : nil
            let helpers = isClaude ? try offerHelpers(candidate.helpers, graph: graphLine != nil, agents: agents, to: job.id, in: worktree) : nil
            // The hat's file that cannot be read fails the job here, before anything starts.
            let onIssue = candidate.issue != nil
            var playbook = candidate.key.move == Supervision.move ? nil : try Hats.text(for: candidate.key.move, onIssue: onIssue, settings: hats)
            if let helpers, !helpers.names.isEmpty {
                instructions = [instructions, Helpers.instructions(helpers.names)].compactMap { $0 }.joined(separator: "\n\n")
            } else if !candidate.helpers.isEmpty {
                // Named helpers that cannot be offered: the agent hears it, since its task may say to ask one.
                let note = Helpers.unavailable(agent: agent, helpers: candidate.helpers)
                if isClaude { instructions = [instructions, note].compactMap { $0 }.joined(separator: "\n\n") }
                else { playbook = [playbook, note].compactMap { $0 }.joined(separator: "\n\n") }
                jobs.note(job.id, "no ask tool for \(agent): told to do the helper's checks itself")
            }
            var scratch: String?
            if isClaude || !candidate.attachments.isEmpty {
                // Made anew and private: a path already there, a link above all, fails the job.
                try FileManager.default.createDirectory(at: Self.scratch(job.id), withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                try Self.attach(candidate.attachments, in: Self.scratch(job.id))
                scratch = Self.scratch(job.id).path
            }
            // In the task, never the system prompt: a per-job value there makes every job's system
            // prompt new, so none is read from the prompt cache (bton#7: about 26,000 tokens a job).
            // Filled before Bton's lines go after it: a `{...}` in a path or the graph line stays as written.
            let task = Self.told(DispatchPlanner.fill(prompt, values), scratch: scratch, graphLine: graphLine)
            var secondTemplate: AgentTemplate?
            if let secondAgent = candidate.second {
                // The independent reviewer beside the first: same worktree and data, its own prompt,
                // session and files. A Mac without its program leaves the review to one that has it.
                guard let template = agents[secondAgent], let first = template.argv.first, Executables.resolve(first) != nil else {
                    job.retry = true
                    return await finish(job, status: .failed,
                                        detail: "waiting: \(secondAgent) is unavailable on this Mac; the review runs where it is installed")
                }
                secondTemplate = template
                // Recorded before either agent starts: a restart in between adopts a job that still
                // owes a second verdict, and posts blocked without one.
                job.second = SecondRun(agent: secondAgent, session: UUID())
            }
            // A Stop from another instance while the prompt was prepared: neither agent starts.
            if stopRequested(job.id) { return await finish(job, status: .cancelled, detail: "stopped") }
            job.pid = try spawn(DispatchPlanner.argv(template.argv, prompt: task, session: job.id,
                                                     instructions: instructions, values: values, model: candidate.model, effort: candidate.effort,
                                                     helpersConfig: helpers?.config, scratch: scratch,
                                                     playbook: playbook,
                                                     denying: candidate.denied, worktree: worktree.path),
                                in: worktree, job: job.id,
                                repoEnvironment: environment,
                                environment: helpers == nil ? [:] : ["MCP_TOOL_TIMEOUT": String(Helpers.toolTimeoutMilliseconds)])
            // Saved at once: a Stop or a restart in the next awaits must find the pid.
            try jobs.save(job)
            if let secondTemplate, let first = secondTemplate.argv.first, let secondPrompt = candidate.secondPrompt, var second = job.second {
                let secondIsClaude = AgentHardening.isClaude(first)
                let secondInstructions = secondIsClaude ? try await TeamInstructions.read(clone: clone, base: base, runner: runner) : nil
                let secondTask = Self.told(DispatchPlanner.fill(secondPrompt, values), scratch: scratch, graphLine: graphLine)
                if stopRequested(job.id) {
                    await terminateAll(job)
                    return await finish(job, status: .cancelled, detail: "stopped")
                }
                second.pid = try spawn(DispatchPlanner.argv(secondTemplate.argv, prompt: secondTask, session: second.session,
                                                            instructions: secondInstructions, values: values, scratch: scratch,
                                                            playbook: try Hats.text(for: candidate.key.move, onIssue: onIssue, settings: hats), denying: candidate.denied,
                                                            worktree: worktree.path),
                                       in: worktree, job: job.id, repoEnvironment: environment, second: true)
                job.second = second
            }
            try jobs.save(job)
            jobs.note(job.id, "\(agent) (\(template.argv.first ?? "?")) running, pid \(job.pid.map(String.init) ?? "?"), \(Hats.describe(move: candidate.key.move, settings: hats))")
            if let second = job.second { jobs.note(job.id, "second reviewer \(second.agent) running, pid \(second.pid.map(String.init) ?? "?")") }
            let started = job
            startWatching(started)
        } catch {
            // An agent whose job could not be recorded must not run on without its lease.
            await terminateAll(job)
            if stopRequested(job.id) { return await finish(job, status: .cancelled, detail: "stopped") }
            await finish(job, status: .failed, detail: lost[job.id].map { "lease lost: \($0)" } ?? error.localizedDescription)
        }
    }

    /// Not awaited by the dispatch: the agent runs for minutes. Kept, so a stop can wait for the
    /// job's end.
    private func startWatching(_ job: Job) {
        watches[job.id] = Task {
            await self.watch(job)
            self.watches[job.id] = nil
        }
    }

    /// Polls the agent until it exits, refreshing the cost meanwhile; stops it at its deadline or
    /// when the lease is lost. A review job then posts the final message.
    private func watch(_ job: Job) async {
        var job = job
        let clock = ContinuousClock()
        var lastCost = clock.now
        // An issue's work runs as long as it makes progress: the limit counts from the last change in
        // its worktree, up to a ceiling, so a long job is not killed while it is still writing.
        let idleWindow = job.deadline.map { $0.timeIntervalSince(job.startedAt) }
        let ceiling = job.startedAt.addingTimeInterval(Self.intakeCeiling)
        var activity = ""
        while isAlive(job) {
            try? await Task.sleep(for: Self.agentPollInterval)
            if lost[job.id] != nil {
                await terminateAll(job)
                return await finish(job, status: .failed, detail: nil)
            }
            if stopRequested(job.id) {
                await terminateAll(job)
                return await finish(job, status: .cancelled, detail: "stopped")
            }
            if clock.now - lastCost >= .seconds(30) {
                await refreshCost(&job)
                if let overrun = JobBudget.overrun(cost: job.cost, cap: job.costCap) {
                    try? jobs.save(job)
                    await terminateAll(job)
                    return await finish(job, status: .failed, detail: overrun)
                }
                if job.key.move == IssueIntake.move, let idleWindow {
                    let seen = await worktreeActivity(of: job)
                    if seen != activity {
                        activity = seen
                        job.deadline = min(Date.now.addingTimeInterval(idleWindow), ceiling)
                    }
                }
                try? jobs.save(job)
                lastCost = clock.now
            }
            // One that exited during the sleep is judged below, by when it exited.
            if let deadline = job.deadline, Date.now >= deadline, isAlive(job) {
                // The first still running is the job timing out; only the second running leaves
                // the first's timely answer to post, with the second's absence as blocked.
                guard let pid = job.pid, !isAlive(job.id, pid: pid) else {
                    await terminateAll(job)
                    return await finish(job, status: .failed, detail: "timed out")
                }
                await terminateAll(job)
            }
        }
        processes[job.id] = nil
        secondProcesses[job.id] = nil
        // What the agents left running in the background (a dev server, a watcher) goes with them.
        await terminateAll(job)
        if stopRequested(job.id) { return await finish(job, status: .cancelled, detail: "stopped") }
        // By the exit file's time, not the poll's: an agent that exited inside its limit while this
        // slept passes, and one that ran past it while Bton was down does not.
        if let deadline = job.deadline, let exited = exitTime(job.id), exited > deadline {
            return await finish(job, status: .failed, detail: "timed out")
        }
        guard exitStatus(job.id) == 0 else {
            // No exit status at all: the agent was killed with its Mac or its session, not by its own failure.
            if exitStatus(job.id) == nil { job.retry = resumesAfterDeath(job) }
            let detail = AgentFailure.detail(
                status: exitStatus(job.id), output: AgentFailure.tail(of: jobs.outputURL(job.id)), log: AgentFailure.tail(of: jobs.logURL(job.id)))
            // The next sync gives the move to whichever of the hat's two agents is available, or holds it.
            if AgentFailure.isUnavailable(detail: detail), await rerunsOnFallback(job) {
                job.retry = true
                job.steer = steerNote(of: job)
            }
            return await finish(job, status: .failed, detail: detail)
        }
        if job.key.move == "resolve" {
            let outcome = await proved(job, outcome: await resolveOutcome(of: job))
            // A Stop pressed while GitHub was read stands over what it said.
            if stopRequested(job.id) { return await finish(job, status: .cancelled, detail: "stopped") }
            return await finish(job, status: outcome.status, detail: outcome.detail)
        }
        if job.key.move == IssueIntake.move {
            let outcome = await proved(job, outcome: await intakeOutcome(of: job))
            if stopRequested(job.id) { return await finish(job, status: .cancelled, detail: "stopped") }
            return await finish(job, status: outcome.status, detail: outcome.detail)
        }
        if job.key.move == IssueDecisions.move, job.key.item.hasPrefix("issue-") {
            let outcome = await decideOutcome(of: job)
            if stopRequested(job.id) { return await finish(job, status: .cancelled, detail: "stopped") }
            return await finish(job, status: outcome.status, detail: outcome.detail)
        }
        if let plan = job.issueMove, job.key.item.hasPrefix("issue-") {
            let outcome = await issueMoveOutcome(of: job, plan: plan)
            if stopRequested(job.id) { return await finish(job, status: .cancelled, detail: "stopped") }
            return await finish(job, status: outcome.status, detail: outcome.detail)
        }
        let output = (try? String(contentsOf: jobs.outputURL(job.id), encoding: .utf8)) ?? ""
        if job.key.move == Supervision.move {
            job.verdict = Supervision.verdict(fromFinalMessage: output)
            return await finish(job, status: job.verdict == nil ? .failed : .succeeded,
                                detail: job.verdict == nil ? "final message names no supervisor verdict" : nil)
        }
        if job.pushes == true, job.review == nil {
            let outcome = await proved(job, outcome: await pushOutcome(of: job, report: output))
            if stopRequested(job.id) { return await finish(job, status: .cancelled, detail: "stopped") }
            return await finish(job, status: outcome.status, detail: outcome.detail)
        }
        guard let review = job.review else { return await finish(job, status: .succeeded, detail: nil) }
        guard let second = job.second else { return await postReview(job, text: output, review: review) }
        let (text, reason) = secondResult(of: job)
        let judged = text.flatMap { ReviewMerge.table(of: $0, headings: review.headings, head: review.head) } != nil
        guard let merged = ReviewMerge.merged(first: output, second: text, reason: reason, headings: review.headings,
                                              head: review.head, agent: second.agent) else {
            return await finish(job, status: .failed, detail: "the review's first line names no review heading for the current head")
        }
        if !judged { jobs.note(job.id, "second reviewer \(second.agent): no result: \(text == nil ? reason : "no verdict")") }
        await postReview(job, text: merged, review: review,
                         detail: judged ? nil : "posted blocked: the second reviewer (\(second.agent)) \(text == nil ? reason : "gave no verdict")")
    }

    /// The second reviewer's final message, or why there is none.
    private func secondResult(of job: Job) -> (text: String?, reason: String) {
        guard let status = exitStatus(job.id, second: true) else {
            return (nil, job.deadline.map { Date.now >= $0 } == true ? "timed out" : "did not finish")
        }
        // By its exit file's time, as for the first: one that ran past the deadline while Bton was down is late.
        if let deadline = job.deadline, let exited = exitTime(job.id, second: true), exited > deadline { return (nil, "timed out") }
        guard status == 0 else { return (nil, "exited \(status)") }
        return ((try? String(contentsOf: jobs.secondOutputURL(job.id), encoding: .utf8)) ?? "", "")
    }

    /// Stopped here, or asked to stop by another instance that could only signal.
    func stopRequested(_ id: UUID) -> Bool {
        stopping.contains(id) || jobs.stopRequested(id)
    }

    /// The first agent or the second still runs.
    private func isAlive(_ job: Job) -> Bool {
        (job.pid.map { isAlive(job.id, pid: $0) } ?? false)
            || (job.second?.pid.map { isAlive(job.id, pid: $0, second: true) } ?? false)
    }

    /// Both agents' process groups, and whatever they left behind.
    private func terminateAll(_ job: Job) async {
        if let pid = job.pid, isAlive(job.id, pid: pid) || kill(-pid, 0) == 0 { await terminate(job.id, pid: pid) }
        if let pid = job.second?.pid, isAlive(job.id, pid: pid, second: true) || kill(-pid, 0) == 0 { await terminate(job.id, pid: pid, second: true) }
    }

    private func hold(_ lease: Lease, for id: UUID) {
        held[id] = lease
        renewals[id] = Task { await self.keepRenewing(id) }
        expiryWatches[id] = Task { await self.watchExpiry(id) }
    }

    /// What the expiry watch does with a lease: nothing while it has more than a minute left;
    /// a renewal now when it is that close or past (a Mac that slept through its renewal wakes
    /// with the lease at or past expiry, and nobody else holds it until someone claims it: the
    /// ref unmoved, the renewal's compare-and-swap continues the same lease); lost only when
    /// another holder wrote the ref, or `failedRenewals` late renewals in a row failed.
    enum ExpiryAction: Equatable { case wait, renewNow, lose(String) }
    static let lateRenewals = 2

    static func expiryAction(lease: Lease, now: Date, failedRenewals: Int) -> ExpiryAction {
        if lease.isLive(at: now + 60) { return .wait }
        if failedRenewals >= lateRenewals {
            return .lose("expired and \(failedRenewals) late renewals failed")
        }
        return .renewNow
    }

    /// Renews the job's lease when it nears expiry, also while the renewal loop is still waiting
    /// on GitHub or slept through its turn; stops the job only when the lease is another's.
    private func watchExpiry(_ id: UUID) async {
        var failed = 0
        while (try? await Task.sleep(for: .seconds(5))) != nil, let lease = held[id] {
            switch Self.expiryAction(lease: lease, now: .now, failedRenewals: failed) {
            // Live again, by whichever loop renewed it: the count starts over at the next brink.
            case .wait: failed = 0
            case .lose(let reason): return loseLease(id, reason: reason)
            case .renewNow:
                switch await renew(id, lease) {
                case .renewed: failed = 0
                case .failed: failed += 1
                case .lost: return
                }
            }
        }
    }

    private enum Renewal { case renewed, failed, lost }

    /// One renewal of the job's lease, late or on time, of the lease as held now. The two loops
    /// (the timer and the expiry watch) wake together after a sleep: the second finds the first's
    /// push in flight and reports it as its own, so one lease never gets two pushes naming the
    /// same sha, the loser of which would read as taken over. A push that fails is reported for a
    /// retry; a ref another holder moved loses the lease.
    private func renew(_ id: UUID, _ lease: Lease) async -> Renewal {
        guard let lease = held[id] else { return .lost }
        guard renewing.insert(id).inserted else { return .renewed }
        defer { renewing.remove(id) }
        let leases = leases
        let due = (renewedAt[id] ?? lease.record.expires - leases.ttl.timeInterval) + Self.renewEvery.timeInterval
        do {
            // Unstructured, so a cancel from `finish` never kills a push halfway.
            let renewed = try await Task { try await leases.renew(lease) }.value
            guard held[id] != nil else { return .lost }
            held[id] = renewed
            renewedAt[id] = .now
            let late = Date.now.timeIntervalSince(due)
            if late > 60 { log("\(lease.repo)#\(lease.item): lease renewed late (\(Int(late)) s after it was due)") }
            return .renewed
        } catch let LeaseError.failed(reason) {
            log("\(lease.repo)#\(lease.item): renewing the lease failed, retrying (\(reason))")
            return .failed
        } catch {
            loseLease(id, reason: error.localizedDescription)
            return .lost
        }
    }

    /// Renews the job's lease every `renewEvery` until `finish` cancels this; a failed push is
    /// retried sooner. A sleep that overshot (the Mac slept) renews at once on waking, and a
    /// lease found at or past expiry is renewed rather than dropped: whether it is still this
    /// Mac's is what the renewal's compare-and-swap answers.
    private func keepRenewing(_ id: UUID) async {
        var wait = Self.renewEvery
        while true {
            let before = Date.now
            guard (try? await Task.sleep(for: wait)) != nil, let lease = held[id] else { return }
            let overshoot = Date.now.timeIntervalSince(before) - wait.timeInterval
            if overshoot > 60 { log("\(lease.repo)#\(lease.item): the Mac slept \(Int(overshoot)) s past the renewal; renewing now") }
            switch await renew(id, lease) {
            case .renewed: wait = Self.renewEvery
            case .failed: wait = Self.renewRetry
            case .lost: return
            }
        }
    }

    private func loseLease(_ id: UUID, reason: String) {
        held[id] = nil
        lost[id] = reason
        work[id]?.cancel()
    }

    func finish(_ job: Job, status: Job.Status, detail: String?) async {
        var job = job
        try? FileManager.default.removeItem(at: Self.scratch(job.id))
        jobs.clearStopRequest(job.id)
        proofRuns[job.id] = nil
        // Both loops are waited out: a renewal push still in flight would land after the release
        // and leave the lease held until it expired.
        for loop in [expiryWatches.removeValue(forKey: job.id), renewals.removeValue(forKey: job.id)].compactMap({ $0 }) {
            loop.cancel()
            await loop.value
        }
        if let reason = lost[job.id] {
            job.status = .failed
            job.detail = "lease lost: \(reason)"
        } else {
            job.status = status
            job.detail = status == .cancelled ? stopReasons[job.id] ?? detail : detail
            // Paused, not stopped: the work is wanted again once play is pressed.
            if status == .cancelled, stopReasons[job.id] == Self.pausedReason { job.retry = true }
        }
        stopReasons[job.id] = nil
        job.endedAt = .now
        await refreshCost(&job)
        if let count = await graphQueries(of: job) { jobs.note(job.id, "graph queries: \(count)") }
        let flags = Watchdog.flags(for: job, among: jobs.all())
        job.flags = flags.isEmpty ? nil : flags
        if !flags.isEmpty, job.verdict == nil, let known = Supervision.knownAnswer(for: job) {
            job.verdict = known
            jobs.note(job.id, "known failure: \(known.note)")
        }
        try? jobs.save(job)
        jobs.note(job.id, job.status.rawValue + (job.detail.map { ": \($0)" } ?? "")
                  + (job.cost.map { ", cost $\($0)" } ?? ""))
        // Before the trim: the export is the one whole account of the job. Without it the output
        // and log stay whole instead.
        let exported = await SessionExport.write(job, in: jobs) {
            ClaudeSessions.sessionFile(id: $0.id, worktree: $0.worktree)
        }
        if !exported { jobs.note(job.id, "session file not written: the output and log are kept whole") }
        jobs.stopHelpers(job.id)
        // Only once nothing of the agent is left: a survivor would go on writing to the old file.
        if job.pid.map({ kill(-$0, 0) != 0 }) ?? true, exported { jobs.trim(job.id) }
        renewedAt[job.id] = nil
        if let lease = held.removeValue(forKey: job.id) {
            // Not in a stopped job's cancelled task, which kills each process as it starts: the
            // label and the lease would stay until the lease expired, and the PR read as busy.
            await Task { [job] in
                await self.removeWorkLabel(from: job)
                // A review that waited for a missing tool did not run: another Mac may take it.
                try? await self.leases.release(lease, ran: job.detail?.hasPrefix("waiting:") != true)
            }.value
        }
        lost[job.id] = nil
        stopping.remove(job.id)
        locks.removeValue(forKey: job.id)?.release()
        try? FileManager.default.removeItem(at: jobs.lockURL(job.id))
        try? FileManager.default.removeItem(at: jobs.environmentURL(job.id))
        log("\(job.key): job \(job.id.uuidString) \(job.status.rawValue)\(job.detail.map { " (\($0))" } ?? "")")
        jobEnded?()
    }

    /// How often the agent asked the code graph, for a job whose worktree had one: Claude's own
    /// transcript or the codex sessions of the worktree. "unknown" when neither can be read, so
    /// a missing transcript never reads as an agent that searched the tree instead. A command
    /// job (a merge, a check) has no agent and nothing to count: no line.
    private func graphQueries(of job: Job) async -> String? {
        guard job.agent != nil, let worktree = job.worktree,
              FileManager.default.fileExists(atPath: URL(fileURLWithPath: worktree).appendingPathComponent(CodeGraph.linkName).path)
        else { return nil }
        let (id, start, end) = (job.id, job.startedAt, job.endedAt ?? .now)
        let count = await Task.detached(priority: .utility) { () -> Int? in
            if let file = ClaudeSessions.sessionFile(id: id, worktree: worktree), let count = GraphUse.queries(inClaudeSessionFile: file) { return count }
            return GraphUse.queries(inCodexWorktree: worktree, from: start, to: end)
        }.value
        // Bton's own query before the agent started counts as one: the agent began from it.
        let preRun = FileManager.default.fileExists(atPath: jobs.graphAskedURL(id).path) ? 1 : 0
        if let count { return String(count + preRun) }
        return preRun > 0 ? "1" : "unknown"
    }

    /// The agent's own session plus every codex run inside its worktree, so a Claude agent that
    /// asks codex for a review pays for it in the same job. Parsed off the actor: the transcripts
    /// grow for as long as the agent works, and lease renewals must not wait on them.
    private func refreshCost(_ job: inout Job) async {
        let (id, worktree, start, end, home) = (job.id, job.worktree, job.startedAt, job.endedAt ?? .now, jobs.home)
        let secondSession = job.second.map { [$0.session] } ?? []
        let helperSessions = ((try? String(contentsOf: jobs.helperSessionsURL(id), encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline).compactMap { UUID(uuidString: String($0)) }
        let (sources, cost) = await Task.detached(priority: .utility) { () -> ([String: [String: TokenUsage]], Decimal?) in
            // By bucket, so the Costs pane can say what the agent itself, its second, its helpers
            // and codex each spent; `usage` stays the sum.
            var sources: [String: [String: TokenUsage]] = [:]
            let add = { (bucket: String, found: [String: TokenUsage]) in
                guard !found.isEmpty else { return }
                sources[bucket, default: [:]].merge(found, uniquingKeysWith: +)
            }
            for (bucket, sessions) in [("agent", [id]), ("second", secondSession), ("helpers", helperSessions)] {
                for session in sessions {
                    if let file = ClaudeSessions.sessionFile(id: session, worktree: worktree), let found = try? ClaudeSessions.usage(ofSessionFile: file) {
                        add(bucket, found)
                    }
                }
            }
            if let worktree {
                add("codex", CodexSessions.usage(inWorktree: worktree, from: start, to: end))
            }
            let usage = sources.values.reduce(into: [String: TokenUsage]()) { $0.merge($1, uniquingKeysWith: +) }
            return (sources, PriceList.cost(of: usage, prices: PriceList.load(home: home)))
        }.value
        guard !sources.isEmpty else { return }
        job.sources = sources
        job.usage = sources.values.reduce(into: [:]) { $0.merge($1, uniquingKeysWith: +) }
        job.cost = cost
    }

    /// Writes the job's server file for the helpers that can run here, and for the graph tool
    /// when the job has a graph; one note for each helper that cannot, so a missing program is
    /// said once instead of timing out on every ask.
    private func offerHelpers(_ names: [String], graph: Bool, agents: [String: AgentTemplate], to id: UUID,
                              in worktree: URL) throws -> (names: [String], config: String)? {
        guard !names.isEmpty || graph else { return nil }
        let (usable, missing) = Helpers.usable(names, agents: agents, resolve: Executables.resolve)
        for name in missing { jobs.note(id, "helper \(name) skipped: not an agent here or its program is not installed") }
        guard !usable.isEmpty || graph else { return nil }
        guard let server = Helpers.serverPath else {
            jobs.note(id, "helpers skipped: this build has no ask server")
            return nil
        }
        let url = jobs.helpersConfigURL(id)
        try Helpers.serverConfig(server: server, job: id, home: jobs.home.url, cwd: worktree, helpers: usable, graph: graph).write(to: url)
        if !usable.isEmpty { jobs.note(id, "can ask \(usable.joined(separator: ", "))") }
        return (usable, url.path)
    }

    /// Runs the agent under `/bin/sh` only to record its exit status in a file, so the status
    /// survives a Bton restart. The argv reaches the agent as `"$@"`, never parsed by the shell.
    private func spawn(_ argv: [String], in worktree: URL, job id: UUID, repoEnvironment: [String: String] = [:],
                       environment: [String: String] = [:], second: Bool = false) throws -> Int32 {
        guard let first = argv.first, let executable = Executables.resolve(first) else {
            throw DispatchError.agentNotFound(argv.first ?? "")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "\"$@\"; echo $? > \"$BTON_EXIT_FILE\"", "bton-agent", executable] + argv.dropFirst()
        process.currentDirectoryURL = worktree
        let bton = [
            "PATH": Executables.searchPath(for: executable), "BTON_EXIT_FILE": (second ? jobs.secondExitURL(id) : jobs.exitURL(id)).path,
            "BTON_JOB": id.uuidString,
        ].merging(Self.agentEnvironment) { $1 }.merging(Self.gitOverHTTPS(ghPath: github.ghPath)) { $1 }.merging(environment) { $1 }
        process.environment = ProcessRunner.inheritedEnvironment
            .merging(DispatchPlanner.processEnvironment(repo: repoEnvironment, bton: bton)) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = try FileHandle.appending(to: second ? jobs.secondOutputURL(id) : jobs.outputURL(id))
        process.standardError = try FileHandle.appending(to: second ? jobs.secondLogURL(id) : jobs.logURL(id))
        if !second { jobs.note(id, AgentFailure.startNote) }
        try process.run()
        if second { secondProcesses[id] = process } else { processes[id] = process }
        return process.processIdentifier
    }

    private func isAlive(_ id: UUID, pid: Int32, second: Bool = false) -> Bool {
        if let process = second ? secondProcesses[id] : processes[id] { return process.isRunning }
        return kill(pid, 0) == 0
    }

    /// SIGTERM, then SIGKILL after 5 s, and returns once the agent is gone: its lease is released
    /// only after that.
    private func terminate(_ id: UUID, pid: Int32, second: Bool = false) async {
        for sent in [SIGTERM, SIGKILL] {
            signal(pid, sent)
            for _ in 0..<25 {
                // The whole group: the wrapper shell can be gone while the agent it ran lives on.
                guard isAlive(id, pid: pid, second: second) || kill(-pid, 0) == 0 else { return }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    /// The agent leads its own process group, so this reaches everything it started.
    private nonisolated func signal(_ pid: Int32, _ signal: Int32) {
        kill(-pid, signal)
    }

    private func exitTime(_ id: UUID, second: Bool = false) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: (second ? jobs.secondExitURL(id) : jobs.exitURL(id)).path))?[.modificationDate] as? Date
    }

    private func exitStatus(_ id: UUID, second: Bool = false) -> Int32? {
        (try? String(contentsOf: second ? jobs.secondExitURL(id) : jobs.exitURL(id), encoding: .utf8))
            .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

extension Dispatcher {
    /// A decision counts as posted when the owner has a comment on the issue since the job started;
    /// otherwise the job is done but the ask is the owner's, with the agent's last line as the reason.
    /// A GitHub that cannot be read back is reported the same way, never as a decision.
    func decideOutcome(of job: Job) async -> (status: Job.Status, detail: String?) {
        let report = (try? String(contentsOf: jobs.outputURL(job.id), encoding: .utf8)) ?? ""
        guard let number = Int(job.key.item.dropFirst("issue-".count)),
              let me = try? await github.viewer(),
              let comments = try? await github.issueComments(repo: job.key.repo, number: number)
        else { return (.succeeded, "left to you: the issue could not be read back; check it on GitHub") }
        return IssueDecisions.outcome(comments: comments, me: me, since: job.startedAt, report: report)
    }
}
