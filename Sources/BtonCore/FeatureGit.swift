import Foundation

/// What the clone says about where merge commits went: on the release branch, on the base, and
/// when each reached the release branch. Read from `refs/remotes/origin/<branch>` as they are:
/// the app's LocalSync fetches both every sync; `bton watch` reads what the last fetch left.
public struct FeatureGit: Sendable, Equatable {
    /// Every commit on origin/<to> and on origin/<base>; empty when the ref is missing.
    public var onRelease: Set<String> = []
    public var onBase: Set<String> = []
    /// For each merge commit asked that is on <to>: the commit date of the oldest first-parent
    /// commit of <to> that contains it, which is when the branch was released. A merge commit
    /// that is itself first-parent on <to> dates itself.
    public var releasedAt: [String: Date] = [:]
    /// The oldest commit on origin/<base> that origin/<to> lacks: how long the release waits.
    public var unreleasedSince: Date?
    /// How many commits that is; nil without both branches.
    public var aheadCommits: Int?
    /// Why the clone could not be read: a git that failed or hung. A missing ref is not one;
    /// the branch has not been fetched, and its sets are empty.
    public var problem: String?

    public init() {}

    static let timeout: Duration = .seconds(60)

    /// `from`: the branch the release takes to `to`, for how far ahead it is; the base when nil.
    public static func read(clone: URL, base: String, to: String, from: String? = nil, commits: [String],
                            runner: ProcessRunner = ProcessRunner()) async -> FeatureGit {
        var git = FeatureGit()
        let from = from ?? base
        guard LocalBranches.isPlain(base), LocalBranches.isPlain(to), LocalBranches.isPlain(from) else { return git }
        let release = "refs/remotes/origin/\(to)", develop = "refs/remotes/origin/\(base)"
        do {
            let hasRelease = try await exists(release, clone: clone, runner: runner)
            let hasBase = try await exists(develop, clone: clone, runner: runner)
            if hasRelease {
                // Two reads of <to>'s history, dated in memory: one git per merge commit took 35 s
                // a sync on kazu (1,160 linked items, 2026-12-02); these take a tenth of a second.
                let graph = try await lines(["rev-list", "--parents", release], clone: clone, runner: runner)
                let chain = try await lines(["log", "--first-parent", "--format=%H %ct", release], clone: clone, runner: runner)
                git.onRelease = Set(graph.compactMap { $0.split(separator: " ").first.map(String.init) })
                let asked = Set(commits.filter { git.onRelease.contains($0) && Self.isSHA($0) })
                git.releasedAt = Self.releaseDates(graph: graph, firstParents: chain).filter { asked.contains($0.key) }
            }
            if hasBase {
                git.onBase = Set(try await lines(["rev-list", develop], clone: clone, runner: runner))
            }
            if from != to, hasRelease, from == base ? hasBase : try await exists("refs/remotes/origin/\(from)", clone: clone, runner: runner) {
                let ahead = try await lines(["log", "--format=%ct", "\(release)..refs/remotes/origin/\(from)"], clone: clone, runner: runner)
                git.unreleasedSince = ahead.last.flatMap { TimeInterval($0) }.map { Date(timeIntervalSince1970: $0) }
                git.aheadCommits = ahead.count
            }
        } catch {
            git.problem = error.localizedDescription
        }
        return git
    }

    struct Failure: Error, LocalizedError {
        let command: String
        let reason: String
        var errorDescription: String? { "git \(command): \(reason)" }
    }

    private static func exists(_ ref: String, clone: URL, runner: ProcessRunner) async throws -> Bool {
        let result = try await run(["rev-parse", "--verify", "--quiet", ref], clone: clone, runner: runner)
        // 1 is "no such ref"; anything else (no repository, ownership refused) is a failed read.
        switch result.status {
        case 0: return true
        case 1: return false
        default: throw Failure(command: "rev-parse", reason: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// Each commit of <to>, dated by the oldest first-parent commit of <to> that contains it: a
    /// merge made on <to> itself dates itself; one brought in by a later merge (develop into main)
    /// takes that merge's date. `graph` is `rev-list --parents` ("sha parent..."), `firstParents`
    /// is `log --first-parent --format="%H %ct"`, both newest first. Walking the first-parent chain
    /// oldest first, each step dates what it brought that no earlier step reached.
    static func releaseDates(graph: [String], firstParents: [String]) -> [String: Date] {
        var parents: [String: [String]] = [:]
        for line in graph {
            let fields = line.split(separator: " ").map(String.init)
            if let sha = fields.first { parents[sha] = Array(fields.dropFirst()) }
        }
        var dated: [String: Date] = [:]
        for line in firstParents.reversed() {
            let fields = line.split(separator: " ")
            guard fields.count == 2, let seconds = TimeInterval(fields[1]) else { continue }
            let date = Date(timeIntervalSince1970: seconds)
            var stack = [String(fields[0])]
            while let sha = stack.popLast() {
                guard dated[sha] == nil else { continue }
                dated[sha] = date
                stack += parents[sha] ?? []
            }
        }
        return dated
    }

    static func isSHA(_ text: String) -> Bool {
        text.count == 40 && text.allSatisfy { $0.isHexDigit }
    }

    private static func lines(_ arguments: [String], clone: URL, runner: ProcessRunner) async throws -> [String] {
        let result = try await run(arguments, clone: clone, runner: runner)
        guard result.status == 0 else {
            throw Failure(command: arguments.first ?? "", reason: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    private static func run(_ arguments: [String], clone: URL, runner: ProcessRunner) async throws -> ProcessOutput {
        do {
            return try await runner.run("/usr/bin/git", arguments, in: clone, environment: ["GIT_TERMINAL_PROMPT": "0"], timeout: timeout)
        } catch {
            throw Failure(command: arguments.first ?? "", reason: error.localizedDescription)
        }
    }
}
