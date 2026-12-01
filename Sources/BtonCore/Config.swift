import Foundation

/// `$BTON_HOME/config.json`. Machine-level settings only; the rules of a team's flow live in
/// each repo (`.bton/flow.json`) so every teammate's Bton runs the same ones.
public struct BtonConfig: Codable, Sendable {
    public var repos: [WatchedRepo]
    public var pollSeconds: Int
    public var maxAgents: Int
    /// The agents this Mac starts unattended, keyed by name. Which tools run unattended is the
    /// Mac owner's call, so this never comes from a repo. An agent without an entry is
    /// never started.
    public var agents: [String: AgentTemplate]
    public var schedules: [ScheduleEntry]
    /// nil or not enabled: no supervisor agent runs; the watchdog's flags still show.
    public var supervisor: SupervisorSettings? = nil
    /// nil or not enabled: no microphone button in New issue.
    public var voice: VoiceSettings? = nil
    /// The Claude model that drafts replies to issue asks and writes new issues; nil: `defaultDraftModel`.
    /// Not the agent's own default: a draft is one read and one answer, and that default can be the dearest model.
    public var draftModel: String? = nil
    public static let defaultDraftModel = "claude-sonnet-5-5"
    /// The Python that has graphify installed, for the repos that build a code graph. Nil looks
    /// in the two places the venv is usually made (`CodeGraph.python`).
    public var graphifyPython: String? = nil
    /// Code graphs at all. Off: no repo builds, links or mentions one, whatever its own switch
    /// says. Absent in an older config file: on.
    @DefaultTrue public var codeGraphs = true
    /// What a job is told about its graph, with `{graph}`, `{base}` and `{commit}`; nil is
    /// `CodeGraph.defaultInstruction`.
    public var graphInstruction: String? = nil
    /// The owner starred Bton on GitHub from the footer (RepoStar): the offer never comes back.
    public var starredRepo: Bool? = nil
    /// This Mac's hats by role name (`Hat.rawValue`): how each role runs here and the operating
    /// defaults it works by. Absent, or a role left out: the flow's agent with Bton's playbook.
    public var hats: [String: HatSettings]? = nil
    /// The Pause switch in the menu's header: on, Bton reads nothing from GitHub, starts nothing
    /// and stops the jobs this Mac runs, until it is flipped back. Kept in the file so a restart
    /// stays paused and the CLI pauses with the app.
    public var paused: Bool? = nil
    /// GitHub points (REST and GraphQL each) under which a sync reads nothing and waits for the
    /// reset: every agent on the token shares the hour's quota, and a read that runs it dry
    /// strands the jobs that need GitHub to finish. Absent: 300; 0: no floor.
    public var rateLimitFloor: Int? = nil
    /// How long finished job records stay before the month ledger takes them (`CostSettings`).
    public var costs: CostSettings? = nil
    public static let defaultRateLimitFloor = 300

    public var isPaused: Bool { paused == true }
    public var rateFloor: Int { rateLimitFloor ?? Self.defaultRateLimitFloor }

    /// The hats as set, with no entry for a role left to Bton.
    public var hatSettings: [String: HatSettings] { hats ?? [:] }

    /// Whether Bton keeps and uses the repo's code graph: this switch and the repo's both on.
    public func buildsGraph(_ repo: WatchedRepo) -> Bool { codeGraphs && repo.buildsGraph }

    /// Where the skeleton kept its config; read once, moved to `$BTON_HOME`.
    public static let legacyURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/bton/config.json")

    public static let initial = BtonConfig(
        repos: [],
        pollSeconds: 60,
        maxAgents: 2,
        agents: ["claude": AgentTemplate(argv: [
            "claude", "-p", "{prompt}", "--session-id", "{session}", "--permission-mode", "acceptEdits",
            "--allowedTools", "Bash(git:*)", "Bash(gh:*)", "Bash(bun:*)", "Bash(bash scripts/*)",
        ])],
        schedules: []
    )

    /// Reads the config. On first launch it migrates the skeleton's file, or writes the initial
    /// config so the user has a file to edit.
    public static func loadOrCreate(home: BtonHome = BtonHome(), legacyURL: URL = legacyURL) throws -> BtonConfig {
        try home.prepare()
        let files = FileManager.default
        if files.fileExists(atPath: home.configURL.path) {
            return try JSONDecoder().decode(BtonConfig.self, from: Data(contentsOf: home.configURL))
        }
        guard files.fileExists(atPath: legacyURL.path) else {
            try initial.save(to: home.configURL)
            return initial
        }
        let legacy = try JSONDecoder().decode(LegacyConfig.self, from: Data(contentsOf: legacyURL))
        var config = initial
        config.repos = legacy.repos.map { WatchedRepo(slug: $0, path: nil) }
        config.pollSeconds = legacy.pollSeconds
        config.schedules = legacy.schedules
        try config.save(to: home.configURL)
        // The new file is what counts from here on; a legacy file that cannot be removed is
        // never read again.
        try? files.removeItem(at: legacyURL)
        return config
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    public static let pollSecondsRange = 15...3_600
    public static let maxAgentsRange = 0...16

    /// An agent name as config keys and schedules spell it.
    public static func isAgentName(_ text: String) -> Bool {
        text.wholeMatch(of: /[a-z][a-z0-9-]{0,31}/) != nil
    }

    /// `owner/name` as GitHub spells it; anything else is refused before `gh` is called.
    public static func isRepoSlug(_ text: String) -> Bool {
        text.wholeMatch(of: /[A-Za-z0-9-]+\/[A-Za-z0-9._-]+/) != nil
    }

    /// The skeleton's shape: repos were bare slugs.
    private struct LegacyConfig: Decodable {
        let repos: [String]
        let pollSeconds: Int
        let schedules: [ScheduleEntry]
    }
}

/// A repo this Bton watches and the local clone its worktrees are made in.
public struct WatchedRepo: Codable, Hashable, Sendable {
    public var slug: String
    /// Absolute path of the clone; nil until the user chooses one (repos migrated from the
    /// skeleton). Nothing is dispatched for a repo without a clone.
    public var path: String?
    /// The branch PRs merge into: where Bton reads the flow and starts schedules. Nil is GitHub's
    /// default branch, which is not the working branch everywhere (a team may merge into develop).
    public var branch: String?
    /// Variables this Mac's checks, merge commands and agents get in this repo (a test database
    /// that only exists here, for one). This Mac's, never the repo's; never logged.
    public var environment: [String: String]?
    /// false: my PRs that conflict with their base wait for Fix conflicts instead of being
    /// resolved on their own. Nil is on.
    public var resolveConflicts: Bool?
    /// true: every sync starts the flow's moves that are this Mac's. Otherwise a sync only reads
    /// the repo's PRs, and an agent starts there only from a schedule or a move the owner asked
    /// for (Run now, Merge, Fix conflicts, Retry). Nil is off.
    public var startMoves: Bool?
    /// true, with `startMoves`: a sync takes a teammate's move that Take it could take (assigns the
    /// PR to me on GitHub) once per PR, owner and head, then starts it. Nil is off.
    public var takeMoves: Bool?
    /// Whether this Mac works the repo's issues (triage, specs, builds, decisions, their stale
    /// notices) when it starts the flow's moves. Nil is the default: on for the repo's owner,
    /// off for a teammate, so one team's issues run on one Mac unless someone chooses otherwise.
    public var workIssues: Bool?
    /// A label on each PR while a Bton, on any Mac, holds its lease: teammates without Bton see
    /// which PRs an agent works on. Display only; nothing reads it back. Nil is off.
    public var workLabel: String?
    /// How this Mac runs the repo's issue work (a ready issue, the registry), as `AgentPick` text
    /// (`claude:sonnet medium`), over the coder hat's pick there; a PR's fix and resolve are the
    /// hat's alone. Nil runs the hat's pick, else the flow's intake agent with its own model.
    public var work: String?
    /// How this Mac runs the repo's reviews (`codex:gpt-5 high`), over the reviewer hat's pick, and
    /// the rules it adds to every review prompt here. Nil runs the hat's pick, else the flow's.
    public var reviewer: String?
    public var reviewRules: String?
    /// true: after a sync, Bton keeps a graphify graph of the branch PRs merge into under
    /// `~/.bton/graphs` and links it into every checkout it makes, so agents query it before
    /// searching. Nil is off.
    public var codeGraph: Bool?
    /// Whether a flaky check puts its `flaky:<check>` label on the PR, a label every teammate
    /// sees and this Mac writes under my login. Nil is the default: on for the repo's owner, off
    /// for a teammate. Off still records the flake here and tells the fix move.
    public var flakeLabels: Bool?

    /// The clone as a URL; nil until the user chooses one.
    public var clone: URL? { path.map { URL(fileURLWithPath: $0) } }
    public var resolvesConflicts: Bool { resolveConflicts != false }
    public var startsMoves: Bool { startMoves == true }
    public var takesMoves: Bool { startsMoves && takeMoves == true }
    public var buildsGraph: Bool { codeGraph == true }
    /// Whether `me` works the repo's issues here: `workIssues` when set, else only the slug's owner.
    public func worksIssues(me: String?) -> Bool {
        guard startsMoves else { return false }
        return workIssues ?? isOwned(by: me)
    }
    /// Whether this Mac labels the repo's PRs `flaky:<check>`: `flakeLabels` when set, else only the slug's owner.
    public func labelsFlakes(me: String?) -> Bool { flakeLabels ?? isOwned(by: me) }

    private func isOwned(by me: String?) -> Bool {
        guard let me, !me.isEmpty, let owner = slug.split(separator: "/").first else { return false }
        return owner.caseInsensitiveCompare(me) == .orderedSame
    }

    public init(slug: String, path: String?, branch: String? = nil, environment: [String: String]? = nil) {
        self.slug = slug
        self.path = path
        self.branch = branch
        self.environment = environment
    }

    public enum EnvironmentError: Error, LocalizedError {
        case invalid(String)
        public var errorDescription: String? { if case let .invalid(message) = self { message } else { nil } }
    }

    /// The Settings editor's text: one `KEY=VALUE` per line, the value verbatim after the first
    /// `=`; blank lines and `#` comments are skipped.
    public static func parseEnvironment(_ text: String) throws -> [String: String] {
        var environment: [String: String] = [:]
        // Split on the scalar: Swift's String treats "\r\n" as one Character, not a "\n".
        let lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, scalars) in lines.enumerated() {
            let raw = String(String.UnicodeScalarView(scalars))
            let line = raw.unicodeScalars.last == "\r" ? String(String.UnicodeScalarView(raw.unicodeScalars.dropLast())) : raw
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let number = index + 1
            guard let equals = line.firstIndex(of: "=") else {
                throw EnvironmentError.invalid("line \(number): write it as NAME=value")
            }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: equals)...])
            if key.isEmpty { throw EnvironmentError.invalid("line \(number): the name is missing") }
            if let problem = environmentProblem([key: value]) { throw EnvironmentError.invalid("line \(number): \(problem)") }
            guard environment[key] == nil else { throw EnvironmentError.invalid("line \(number): \(key) is set twice") }
            environment[key] = value
        }
        return environment
    }

    public static func environmentText(_ environment: [String: String]) -> String {
        environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
    }

    /// Bton sets PATH, git's credential config and its own variables itself; a repo's
    /// environment never replaces them.
    public static func environmentProblem(_ environment: [String: String]) -> String? {
        for (key, value) in environment.sorted(by: { $0.key < $1.key }) {
            guard key.count <= 100, key.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else {
                return "\(key) is not a variable name"
            }
            if ["PATH", "HOME", "MCP_TOOL_TIMEOUT"].contains(key) || key.hasPrefix("BTON_") || key.hasPrefix("GIT_") {
                return "\(key) is set by Bton"
            }
            if value.contains("\0") { return "\(key) has a NUL character" }
            // One line per variable in Settings: a newline in a value would split it there.
            if value.unicodeScalars.contains("\n") { return "\(key) has a line break" }
        }
        return nil
    }

    /// A label GitHub takes as one name: `gh` splits `--add-label` on commas.
    public static func isLabelName(_ name: String) -> Bool {
        // A leading dash would read as an option to `gh label create`.
        (1...50).contains(name.count) && !name.contains(",") && !name.hasPrefix("-")
            && name.trimmingCharacters(in: .whitespacesAndNewlines) == name
            && !name.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    /// A plain branch name: it goes into a GitHub API query and a git ref, so nothing either
    /// could read as an option, a range or a parameter.
    public static func isBranchName(_ name: String) -> Bool {
        name.count <= 100 && name.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9._\/-]*/) != nil
            && !name.contains("..") && !name.contains("//") && !name.hasSuffix("/") && !name.hasSuffix(".lock")
    }
}

/// The argv that starts one agent. `{prompt}` and `{session}` are filled in per job; the
/// array is passed to the process as is, never through a shell.
public struct AgentTemplate: Codable, Hashable, Sendable {
    public var argv: [String]

    public init(argv: [String]) {
        self.argv = argv
    }

    /// What keeps the template from saving; nil when it can. Without `{prompt}` the agent would
    /// start with no task. `{session}` is optional: only Claude takes a session id, and without
    /// one the job's cost cannot be found.
    public var problem: String? {
        guard let first = argv.first, !first.trimmingCharacters(in: .whitespaces).isEmpty else {
            return "The first line is the program to run."
        }
        if !argv.contains(where: { $0.contains("{prompt}") }) { return "Pass {prompt} as one of the arguments." }
        return nil
    }
}

/// A Bool an older config file may lack: absent reads as true.
@propertyWrapper
public struct DefaultTrue: Codable, Hashable, Sendable {
    public var wrappedValue: Bool

    public init(wrappedValue: Bool = true) { self.wrappedValue = wrappedValue }

    public init(from decoder: Decoder) throws {
        wrappedValue = try decoder.singleValueContainer().decode(Bool.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    public func decode(_ type: DefaultTrue.Type, forKey key: Key) throws -> DefaultTrue {
        try decodeIfPresent(DefaultTrue.self, forKey: key) ?? DefaultTrue()
    }
}
