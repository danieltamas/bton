import Foundation

/// After each sync, per repo, at most one at a time: the search index follows the tip of the
/// branch PRs merge into (only the files whose git blob changed are read, about 1 s on kazu),
/// and graphify's code graph, which the index takes only the "used by" links from and the Module
/// map and Features registry take the modules from, is built once a day. Both run in
/// `.worktrees/bton-graph`, detached at that tip, with `graphify-out` linked to the store.
public actor CodeGraphBuilder {
    /// A full code rebuild of lexito takes minutes; Bton's sources take 2.5 s.
    public static let buildTimeout: Duration = .seconds(1800)
    public static let niceness = 10
    /// graphify's CLI has no build command: the code rebuild is a function of its `watch` module.
    /// Always in full: an update per base move cost 67-94 s of CPU on kazu on this Mac and made the
    /// search no better than the index's own per-file symbols (108 kazu issues, 2026-12-03: 65% vs
    /// 60% first hit, 80% vs 83% in the first six).
    public static let script = "from graphify.watch import _rebuild_code; from pathlib import Path; import sys; "
        + "sys.exit(0 if _rebuild_code(Path('.')) else 1)"
    static let item = "graph"
    static let missingPython = "graphify's Python not found; Bton is installing it (or set one in Settings > Agents)"

    /// The graph is built when there is none, its shape changed, a repair is due, or this long
    /// after the last build; never for a base move alone.
    public static let fullRebuildInterval: TimeInterval = 24 * 60 * 60
    /// The communities get names from the model this often, in the build that follows: a
    /// rebuild keeps the names it can match and names the rest after their biggest node.
    public static let labelInterval: TimeInterval = 24 * 60 * 60
    /// `graphify label` on lexito (49,500 nodes, 3,707 communities): 12 minutes, claude -p with
    /// haiku naming 100 communities a call, four calls at a time.
    public static let labelTimeout: Duration = .seconds(2400)
    /// The model `claude -p` names communities with: a name per community, nothing to reason about.
    public static let labelModel = "haiku"

    private let home: BtonHome
    private let runner: ProcessRunner
    /// Where the claude CLI is when `graphify label` runs, looked up then: nil skips the names.
    private let claude: @Sendable () -> String?
    /// Whose reports go into the memory; nil exports issues and PRs only.
    private let jobs: JobStore?
    private let log: @Sendable (String) -> Void
    private var running: [String: Task<Void, Never>] = [:]
    /// The last reason a repo's build was skipped, so the log says it once, not every sync.
    private var skipped: [String: String] = [:]
    /// The last reason a repo's memory was not refreshed, said once too.
    private var memoryProblems: [String: String] = [:]
    /// The last reason a repo's communities were not named, said once too.
    private var labelProblems: [String: String] = [:]
    /// One grammar check per Python a session, which every build with that Python awaits: a
    /// second repo's build does not start while the first is still installing the grammar.
    private var grammarChecks: [String: Task<Void, Never>] = [:]

    /// Makes Bton's own graphify venv; nil when it did, else the problem.
    private let install: @Sendable () async -> String?

    public init(home: BtonHome, runner: ProcessRunner = ProcessRunner(), jobs: JobStore? = nil,
                claude: @escaping @Sendable () -> String? = { Executables.resolve("claude") },
                install: @escaping @Sendable () async -> String? = { await CodeGraph.install(runner: ProcessRunner()) },
                log: @escaping @Sendable (String) -> Void) {
        self.home = home
        self.runner = runner
        self.jobs = jobs
        self.claude = claude
        self.install = install
        self.log = log
    }

    public func isBuilding(_ slug: String) -> Bool { running[slug.lowercased()] != nil }

    /// Awaits every build in flight.
    public func waitForBuilds() async {
        for task in running.values { await task.value }
        await installing?.value
    }

    /// Returns at once; the build, when one is due, runs on its own and logs how it ended.
    public func refresh(repo: WatchedRepo, branch: String, python: String?, ghPath: String) {
        let key = repo.slug.lowercased()
        guard repo.buildsGraph, let path = repo.path, running[key] == nil else { return }
        guard let python else {
            installGraphify(slug: repo.slug, fresh: true, reason: "no Python with graphify was found")
            return skip(key, slug: repo.slug, Self.missingPython)
        }
        skipped[key] = nil
        let clone = URL(fileURLWithPath: path, isDirectory: true)
        let store = CodeGraph.store(for: repo.slug, home: home)
        running[key] = Task { [runner, log, jobs, claude, slug = repo.slug, environment = repo.environment ?? [:]] in
            guard await self.usable(python, key: key, slug: slug) else { return await self.finished(key) }
            do {
                await self.checkSQLGrammar(python: python, slug: slug)
                try await Self.build(slug: slug, clone: clone, branch: branch, store: store, python: python, ghPath: ghPath,
                                     jobs: jobs, environment: environment, claude: claude, runner: runner, log: log,
                                     memoryProblem: { await self.memoryNotRefreshed(key, slug: slug, $0) },
                                     labelProblem: { await self.notLabeled(key, slug: slug, $0) },
                                     waiting: { await self.repairWaits(key, slug: slug, $0) })
            } catch {
                log("graph \(slug): build failed: \(error.localizedDescription)")
            }
            // A clean build that failed may be graphify's install: it is probed again before the next.
            if GraphRepair.state(of: store)?.last == .clean { await self.forgetRuntime(python) }
            await self.finished(key)
        }
    }

    private func finished(_ key: String) { running[key] = nil }

    /// graphify as a Python has it, probed once a session per Python and again after a clean build failed.
    enum Runtime: Equatable {
        case current
        case outdated(String)
        case broken(String)
    }

    private var runtimes: [String: Runtime] = [:]
    /// What was last said about a repo's graphify, so the log says it once.
    private var runtimeNotes: [String: String] = [:]
    private var installing: Task<Void, Never>?
    private var installTriedAt: Date?
    /// An install that failed (no network, no Python) is tried again this long after.
    static let installRetry: TimeInterval = 6 * 60 * 60

    /// False when this Python cannot build now: Bton's own venv is being installed or upgraded, or
    /// a person's graphify does not import. A person's older graphify builds as it is.
    private func usable(_ python: String, key: String, slug: String) async -> Bool {
        let runtime: Runtime
        if let known = runtimes[python] {
            runtime = known
        } else {
            // A probe that did not finish (a Mac under load) says nothing: no build this sync, and
            // never a reinstall that would delete a venv that works.
            guard let probed = await probe(python) else { return false }
            runtime = probed
            runtimes[python] = runtime
        }
        let own = CodeGraph.isOwnVenv(python)
        switch runtime {
        case .current:
            runtimeNotes[key] = nil
            return true
        case let .outdated(version) where own:
            installGraphify(slug: slug, fresh: false, reason: "graphify \(version) is older than \(GraphRepair.graphifyVersion)")
            return false
        case .outdated:
            runtimeNotes[key] = nil
            return true
        case let .broken(problem) where own:
            installGraphify(slug: slug, fresh: true, reason: "graphify does not run: \(problem)")
            return false
        case let .broken(problem):
            note(key, slug: slug, "graphify at \(python) does not run, no build: \(problem)")
            return false
        }
    }

    private func probe(_ python: String) async -> Runtime? {
        let result: ProcessOutput
        do {
            result = try await runner.run(python, ["-c", GraphRepair.versionProbe], timeout: .seconds(120))
        } catch ProcessRunner.Failure.timedOut {
            return nil
        } catch {
            return .broken(error.localizedDescription)
        }
        guard result.status == 0 else {
            return .broken(String(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(200)))
        }
        let version = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return GraphRepair.isCurrent(version) ? .current : .outdated(version)
    }

    private func forgetRuntime(_ python: String) { runtimes[python] = nil }

    private func note(_ key: String, slug: String, _ text: String) {
        guard runtimeNotes[key] != text else { return }
        runtimeNotes[key] = text
        log("graph \(slug): \(text)")
    }

    /// The pinned graphify into Bton's own venv, in the background; the sync after it builds.
    /// `fresh`: the venv does not run, so it is made again from nothing; else graphify is upgraded
    /// in place, and agents' queries keep running from it meanwhile. Builds in flight finish
    /// first. One install at a time, and at most one per `installRetry`, whether or not it worked.
    private func installGraphify(slug: String, fresh: Bool, reason: String) {
        guard installing == nil else { return }
        if let tried = installTriedAt, Date.now.timeIntervalSince(tried) < Self.installRetry { return }
        installTriedAt = .now
        log("graph \(slug): installing graphify \(GraphRepair.graphifyVersion) in ~/\(CodeGraph.installVenv) (\(reason))")
        let others = Array(running.values)
        installing = Task { [install, runner, log] in
            for build in others { await build.value }
            let started = Date.now
            let problem: String?
            if fresh {
                problem = await install()
            } else if let step = CodeGraph.sqlGrammarInstallStep(python: FileManager.default.homeDirectoryForCurrentUser
                                                                    .appendingPathComponent(CodeGraph.installVenv).path + "/bin/python") {
                let result = try? await runner.run(step[0], Array(step.dropFirst()), timeout: .seconds(600))
                problem = result?.status == 0 ? nil : "\(step.joined(separator: " ")) failed: \(String(result?.stderr.suffix(200) ?? "did not finish"))"
            } else {
                problem = await install()
            }
            if let problem {
                log("graph \(slug): graphify not installed, tried again in \(Int(Self.installRetry / 3600)) hours: \(problem)")
            } else {
                log("graph \(slug): graphify installed in \(Int(Date.now.timeIntervalSince(started)))s; the next sync builds")
                await self.installed()
            }
            await self.installDone()
        }
    }

    private func installed() {
        runtimes = [:]
        grammarChecks = [:]
    }

    private func installDone() { installing = nil }

    private func repairWaits(_ key: String, slug: String, _ reason: String) {
        note(key, slug: slug, reason)
    }

    private func skip(_ key: String, slug: String, _ reason: String) {
        guard skipped[key] != reason else { return }
        skipped[key] = reason
        log("graph \(slug): \(reason)")
    }

    /// graphify without its SQL grammar skips every `.sql` file with a warning per build. Once a
    /// session, before the first build with a Python: the grammar is probed, added to a venv Bton
    /// made itself, and for any other Python the log names the command once.
    private func checkSQLGrammar(python: String, slug: String) async {
        if let check = grammarChecks[python] { return await check.value }
        let check = Task { await self.probeSQLGrammar(python: python, slug: slug) }
        grammarChecks[python] = check
        await check.value
    }

    private func probeSQLGrammar(python: String, slug: String) async {
        let probe = try? await runner.run(python, ["-c", CodeGraph.sqlGrammarProbe], timeout: .seconds(60))
        guard probe?.status != 0 else { return }
        guard let step = CodeGraph.sqlGrammarInstallStep(python: python) else {
            log("graph \(slug): graphify at \(python) has no SQL grammar, .sql files stay out of the graph; "
                + "add it with: \(python) -m pip install '\(CodeGraph.installPackage)' (uv pip install --python for a uv venv)")
            return
        }
        log("graph \(slug): adding graphify's SQL grammar to ~/\(CodeGraph.installVenv)")
        do {
            let result = try await runner.run(step[0], Array(step.dropFirst()), timeout: .seconds(600))
            guard result.status == 0 else {
                log("graph \(slug): SQL grammar not installed (exit \(result.status)): \(String(result.stderr.suffix(200)))")
                return
            }
            log("graph \(slug): SQL grammar installed; .sql files join the graph at the next build")
        } catch {
            log("graph \(slug): SQL grammar not installed: \(error.localizedDescription)")
        }
    }

    private func memoryNotRefreshed(_ key: String, slug: String, _ reason: String?) {
        guard memoryProblems[key] != reason else { return }
        memoryProblems[key] = reason
        if let reason { log("graph \(slug): memory not refreshed: \(reason)") }
    }

    private func notLabeled(_ key: String, slug: String, _ reason: String?) {
        guard labelProblems[key] != reason else { return }
        labelProblems[key] = reason
        if let reason { log("graph \(slug): communities not named: \(reason)") }
    }

    /// The graph is built in a copy of the store and published by a swap, so a build that fails
    /// half-way, or is stopped, leaves the graph every job reads as it was.
    private static func build(slug: String, clone: URL, branch: String, store: URL, python: String, ghPath: String,
                              jobs: JobStore?, environment: [String: String], claude: @Sendable () -> String?,
                              runner: ProcessRunner, log: @escaping @Sendable (String) -> Void,
                              memoryProblem: @Sendable (String?) async -> Void,
                              labelProblem: @Sendable (String?) async -> Void,
                              waiting: @Sendable (String) async -> Void) async throws {
        let worktree = try await Worktrees.prepare(clone: clone, branch: branch, item: item, ghPath: ghPath, runner: runner)
        // The tree's own commit, not the remote ref: a dispatch fetching beside this build moves the ref.
        let tip = try await Worktrees.head(of: worktree, ghPath: ghPath, runner: runner)
        // First, while the store may still be empty: a graph the clone already has moves into it.
        switch try CodeGraph.link(into: clone, store: store) {
        case .moved: log("graph \(slug): moved \(clone.path)/\(CodeGraph.linkName) into \(store.path)")
        case let .kept(reason): log("graph \(slug): \(clone.path): \(reason)")
        case let .relinked(from): log("graph \(slug): \(clone.path)/\(CodeGraph.linkName) led to \(from), now to \(store.path)")
        case .linked, .alreadyLinked: break
        }
        // Every sync: what changed on GitHub since the last one goes into the memory's files now,
        // whether or not the graph is rebuilt, so a job's query lands on the current file.
        let memory = await refreshMemory(slug: slug, store: store, ghPath: ghPath, jobs: jobs, environment: environment,
                                         log: log, problem: memoryProblem)
        // The launcher is checked here, where the graphify Python is known. The search index follows
        // the tip at every sync, graph or not (a missing or outdated index rebuilds itself).
        if let problem = GraphSearch.installLauncher(python: python) { log("graph \(slug): \(GraphSearch.program) not installed: \(problem)") }
        // The index script finds its tree by the graphify-out above it: without the link here it
        // would find the clone's, and index the clone's branch.
        guard try point(worktree, at: store) else {
            log("graph \(slug): not built: \(worktree.path)/\(CodeGraph.linkName) is a file or directory of the tree")
            return
        }
        let indexed = await refreshIndex(slug: slug, worktree: worktree, tip: tip, store: store, python: python, runner: runner, log: log)
        var repair = GraphRepair.state(of: store)
        // An index that cannot be made even in full could not read the graph's links: the graph is
        // built again, from a clean copy if a build already failed.
        if repair == nil, case let .failed(problem) = indexed {
            repair = GraphRepair.failed(.full, after: nil, problem: problem, now: .now)
            GraphRepair.save(repair, of: store)
        }
        let due = repair.map { "repairing after \($0.failures) failed: \($0.problem)" }
            ?? GraphMemory.rebuildReason(marker: CodeGraph.marker(in: store), built: CodeGraph.isBuilt(store), now: .now)
        guard let reason = due else { return }
        guard let attempt = GraphRepair.attempt(after: repair, now: .now) else {
            if let repair {
                await waiting("graph not built since \(repair.failures) builds failed (\(repair.problem)); the next try is at "
                              + ISO8601DateFormatter().string(from: repair.at.addingTimeInterval(GraphRepair.wait(after: repair.cleanFailures))))
            }
            return
        }
        let staging = try stage(store, without: attempt == .clean ? GraphRepair.caches : [])
        guard try point(worktree, at: staging) else {
            log("graph \(slug): not built: \(worktree.path)/\(CodeGraph.linkName) is a file or directory of the tree")
            return
        }
        // graphify reads the memory as files of the tree, a real copy (a link would be one entry).
        try GraphMemory.copy(into: worktree, store: store)
        let started = Date.now
        let previousMarker = CodeGraph.marker(in: store)
        var published = false
        let buildLog = try BuildLog(at: staging.appendingPathComponent(CodeGraph.buildLogName))
        do {
            // Background priority: macOS runs it on the efficiency cores and throttles its disk use,
            // so a daily build never slows what the person is doing.
            let result = try await runner.run("/usr/sbin/taskpolicy", ["-b", python, "-c", script], in: worktree,
                                              environment: ["GIT_TERMINAL_PROMPT": "0"], timeout: buildTimeout,
                                              output: { buildLog.append($0) })
            guard result.status == 0, CodeGraph.isBuilt(staging) else {
                let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw BuildFailure.exited(result.status, String(stderr.suffix(200)))
            }
            let previous = previousMarker
            var labeledAt = previous?.labeledAt, labelTriedAt = previous?.labelTriedAt
            let labelsExist = FileManager.default.fileExists(atPath: staging.appendingPathComponent(CodeGraph.labelsName).path)
            if let why = CodeGraph.labelReason(marker: previous, labelsExist: labelsExist, now: .now) {
                switch await label(slug: slug, staging: staging, store: store, python: python, claude: claude(), reason: why,
                                   runner: runner, buildLog: buildLog, log: log, problem: labelProblem) {
                case let .named(at): labeledAt = at; labelTriedAt = at
                case let .failed(at): labelTriedAt = at
                case .skipped: break
                }
            }
            // The marker travels with its graph: a reader never sees one generation's graph with another's marker.
            try CodeGraph.writeMarker(.init(commit: tip, at: .now, shape: CodeGraph.shape, memoryAt: memory?.updatedAt,
                                            labeledAt: labeledAt, labelTriedAt: labelTriedAt,
                                            fullAt: started), in: staging)
            try publish(staging, as: store)
            published = true
            let kind = attempt == .clean ? "built from a clean copy" : "built"
            log("graph \(slug): \(kind) at \(tip.prefix(8)) in \(Int(Date.now.timeIntervalSince(started)))s (\(reason))")
        } catch ProcessRunner.Failure.timedOut {
            let problem = "build timed out after \(Int(buildTimeout.components.seconds / 60)) minutes"
            GraphRepair.save(GraphRepair.failed(attempt, after: repair, problem: problem, now: .now), of: store)
            log("graph \(slug): \(attempt.rawValue) \(problem)")
        } catch let BuildFailure.exited(status, stderr) {
            let problem = "exit \(status): \(stderr)"
            GraphRepair.save(GraphRepair.failed(attempt, after: repair, problem: problem, now: .now), of: store)
            log("graph \(slug): build failed (\(attempt.rawValue), \(problem))")
        }
        try? FileManager.default.removeItem(at: staging)
        // Whatever happened, the tree reads the published graph, like every other checkout.
        _ = try point(worktree, at: store)
        let relinked = await refreshIndex(slug: slug, worktree: worktree, tip: tip, store: store, python: python, runner: runner, log: log)
        // A published build ends the repair only with an index that read its links; a failed build
        // already said why.
        guard published else { return }
        if case let .failed(problem) = relinked {
            GraphRepair.save(GraphRepair.failed(attempt, after: repair, problem: problem, now: .now), of: store)
        } else {
            GraphRepair.save(nil, of: store)
        }
    }

    enum Indexed: Equatable {
        case made
        case failed(String)
    }

    /// The search index follows the tip: the files whose git blob changed since its last update are
    /// re-read, their symbols found line by line, and the "used by" links are read again from the
    /// graph when it was rebuilt. An index that cannot be made even in full could not read the
    /// graph: the caller sends it to a build.
    private static func refreshIndex(slug: String, worktree: URL, tip: String, store: URL, python: String,
                                     runner: ProcessRunner, log: @Sendable (String) -> Void) async -> Indexed {
        // Nothing to read when the tip, the graph and the index are the ones of the last update:
        // no Python, no copy of the index (kazu's: 6 s and 290 MB, at every sync, for nothing).
        let stampURL = CodeGraph.indexStampURL(of: store)
        if let stamp = indexStamp(tip: tip, store: store), (try? String(contentsOf: stampURL, encoding: .utf8)) == stamp { return .made }
        let indexed = await GraphSearch.refreshIndex(tree: worktree, store: store, python: python, runner: runner)
        if !indexed.summary.contains(": 0 read, 0 gone") { log("graph \(slug): index \(indexed.summary)") }
        guard indexed.ok else {
            // The index left in place is still of the last commit it reached: the stamp keeps that
            // commit for the jobs' line, and no longer matches, so the next sync tries again.
            if let last = CodeGraph.indexedCommit(of: store) {
                try? Data("\(last) failed".utf8).write(to: stampURL, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: stampURL)
            }
            return .failed("the index could not be made: \(indexed.summary)")
        }
        if let stamp = indexStamp(tip: tip, store: store) { try? Data(stamp.utf8).write(to: stampURL, options: .atomic) }
        return .made
    }

    /// The tip with the modification times of the graph, the index and the memory's state (written
    /// when an issue, PR or job report changed): any write to one (a publish, a repair, damage,
    /// a new comment) makes a new stamp.
    private static func indexStamp(tip: String, store: URL) -> String? {
        let time = { (name: String) -> String? in
            (try? FileManager.default.attributesOfItem(atPath: store.appendingPathComponent(name).path)[.modificationDate] as? Date)
                .map { String($0.timeIntervalSince1970) }
        }
        guard let index = time("index.sqlite") else { return nil }
        // The bundled script's own time: a Bton with a new index format runs it once to rebuild.
        let script = GraphSearch.script.flatMap { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date }
            .map { String($0.timeIntervalSince1970) } ?? "-"
        return "\(tip) \(time("graph.json") ?? "-") \(index) \(time(GraphMemory.folderName + "/" + GraphMemory.stateName) ?? "-") \(script)"
    }

    /// `graphify label` on the staging graph: claude -p names every community, and graphify
    /// rewrites graph.json, the report and the page with the names. Run from a directory that
    /// holds only a link to the staging, so claude reads no checkout's instructions, and its
    /// output goes to the build log. A run that fails counts as tried: the next one waits the
    /// interval (a 15-minute rebuild cadence must not repeat a 12-minute failure every time);
    /// a skip for a missing tool costs nothing and does not.
    private enum Labeling {
        case named(Date), failed(Date), skipped
    }

    private static func label(slug: String, staging: URL, store: URL, python: String, claude: String?, reason: String,
                              runner: ProcessRunner, buildLog: BuildLog, log: @escaping @Sendable (String) -> Void,
                              problem: @Sendable (String?) async -> Void) async -> Labeling {
        guard let claude else {
            await problem("the claude CLI is not on PATH")
            return .skipped
        }
        let cli = CodeGraph.cli(python: python)
        guard FileManager.default.isExecutableFile(atPath: cli) else {
            await problem("graphify's CLI not found at \(cli)")
            return .skipped
        }
        await problem(nil)
        let files = FileManager.default
        let room = URL(fileURLWithPath: store.path + ".label", isDirectory: true)
        defer { try? files.removeItem(at: room) }
        let started = Date.now
        do {
            try? files.removeItem(at: room)
            try files.createDirectory(at: room, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try files.createSymbolicLink(atPath: room.appendingPathComponent(CodeGraph.linkName).path, withDestinationPath: staging.path)
            buildLog.append(Data("\n\(CodeGraph.namingLine) (\(reason))\n".utf8))
            // The model goes on the command line: graphify's labeler reads no model from the
            // environment (its extraction does), and claude -p without one runs the account's default.
            let result = try await runner.run("/usr/bin/nice", ["-n", String(niceness), cli, "label", "--backend=claude-cli", "--model=\(labelModel)"],
                                              in: room, environment: ["GIT_TERMINAL_PROMPT": "0", "PATH": Executables.searchPath(for: claude)],
                                              timeout: labelTimeout, output: { buildLog.append($0) })
            guard result.status == 0 else {
                log("graph \(slug): communities not named (exit \(result.status)): \(String(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(200)))")
                return .failed(started)
            }
            log("graph \(slug): communities named in \(Int(Date.now.timeIntervalSince(started)))s (\(reason))")
            return .named(started)
        } catch ProcessRunner.Failure.timedOut {
            log("graph \(slug): naming the communities timed out after \(Int(labelTimeout.components.seconds / 60)) minutes")
        } catch {
            log("graph \(slug): communities not named: \(error.localizedDescription)")
        }
        return .failed(started)
    }

    /// GitHub's changes since the state's time into the store's memory, with this Mac's job
    /// reports; a read that fails keeps the previous files and time (the agent is told how far
    /// the memory goes) and is said once. Returns how far the memory goes now.
    private static func refreshMemory(slug: String, store: URL, ghPath: String, jobs: JobStore?, environment: [String: String],
                                      log: @escaping @Sendable (String) -> Void,
                                      problem: @Sendable (String?) async -> Void) async -> GraphMemory.State? {
        let since = GraphMemory.state(in: store)?.since
        do {
            let items = try await GitHubClient(ghPath: ghPath).memoryItems(repo: slug, since: since, now: .now)
            let outcome = try GraphMemory.export(items: items, jobs: jobs?.all() ?? [], reports: { id in
                jobs.flatMap { report(at: $0.outputURL(id)) }
            }, repo: slug, environment: environment, into: store, now: .now, log: { log("graph \(slug): \($0)") })
            if case let .written(files) = outcome {
                log("graph \(slug): memory refreshed: \(files) files for \(items.issues.count) issues and \(items.pullRequests.count) PRs changed")
            }
            await problem(nil)
        } catch {
            await problem(error.localizedDescription)
        }
        return GraphMemory.state(in: store)
    }

    /// The agent's final message, as the session page shows it.
    private static func report(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let text = String(decoding: data.prefix(16_000), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private enum BuildFailure: Error {
        case exited(Int32, String)
    }

    /// graphify's output as it comes, both pipes into one file the page reads for the progress.
    private final class BuildLog: Sendable {
        private let handle: FileHandle
        private let lock = NSLock()

        init(at url: URL) throws {
            try Data().write(to: url)
            handle = try FileHandle(forWritingTo: url)
        }

        func append(_ data: Data) {
            lock.withLock { try? handle.write(contentsOf: data) }
        }

        deinit { try? handle.close() }
    }

    /// A fresh copy of the store beside it (a clone on APFS, so no slower for a large one), for
    /// the build to write into; graphify's cache and memory come along.
    private static func stage(_ store: URL, without left: [String]) throws -> URL {
        let files = FileManager.default
        let staging = URL(fileURLWithPath: store.path + ".next", isDirectory: true)
        try? files.removeItem(at: staging)
        if files.fileExists(atPath: store.path) {
            try files.copyItem(at: store, to: staging)
            for name in left { try? files.removeItem(at: staging.appendingPathComponent(name)) }
        } else {
            try files.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        return staging
    }

    /// The staging takes the store's name in one rename, so there is no moment without a store
    /// (a job linking its worktree then would make an empty one in the way) and no moment with
    /// half of one; every checkout's link points at the name and sees the new graph at once.
    private static func publish(_ staging: URL, as store: URL) throws {
        let files = FileManager.default
        if files.fileExists(atPath: store.path) {
            _ = try files.replaceItemAt(store, withItemAt: staging)
        } else {
            try files.moveItem(at: staging, to: store)
        }
    }

    /// Makes the build tree's `graphify-out` a link to `target`, replacing a link of ours. False
    /// when the tree has a file or directory of its own there: the build would write elsewhere.
    private static func point(_ worktree: URL, at target: URL) throws -> Bool {
        let files = FileManager.default
        let path = worktree.appendingPathComponent(CodeGraph.linkName)
        if let type = try? files.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType {
            guard type == .typeSymbolicLink else { return false }
            try files.removeItem(at: path)
        }
        return try CodeGraph.link(into: worktree, store: target) == .linked
    }
}
