import Foundation

/// Whether an agent asked the code graph, read from its own record of commands after the job:
/// the graph line only tells the agent to; the count in the job log shows whether it did.
public enum GraphUse {
    /// One move's agent jobs since a date that had a graph: how many asked it at least once.
    public struct Share: Equatable, Sendable {
        public let move: String
        public let asked: Int
        public let jobs: Int
    }

    /// Per move, from each job's `graph queries: N` log line (written when it ends; a job with no
    /// graph in its worktree has none and is not counted). Most jobs first.
    public static func shares(in store: JobStore, since: Date) -> [Share] {
        var counts: [String: (asked: Int, jobs: Int)] = [:]
        for job in store.all() where job.agent != nil && job.startedAt >= since {
            guard let log = try? String(contentsOf: store.logURL(job.id), encoding: .utf8),
                  let line = log.split(separator: "\n").last(where: { $0.contains("graph queries: ") }),
                  let count = Int(line.split(separator: " ").last ?? "") else { continue }
            var entry = counts[job.key.move] ?? (0, 0)
            entry.jobs += 1
            if count > 0 { entry.asked += 1 }
            counts[job.key.move] = entry
        }
        return counts.map { Share(move: $0.key, asked: $0.value.asked, jobs: $0.value.jobs) }
            .sorted { ($0.jobs, $1.move) > ($1.jobs, $0.move) }
    }

    /// The commands that query the graph: `graphify-src` (also by path) and graphify's own
    /// readers. `graphify` alone is the builder, and reading `graphify-out/` by hand is not a query.
    public static func isQuery(_ command: String) -> Bool {
        command.range(of: #"(^|[^A-Za-z0-9_.-])graphify-src($|[^A-Za-z0-9_-])"#, options: .regularExpression) != nil
            || command.range(of: #"(^|[^A-Za-z0-9_.-])graphify\s+(explain|query|path|affected)($|[^A-Za-z0-9_-])"#, options: .regularExpression) != nil
    }

    /// The Bash calls of a Claude Code transcript that query the graph, and its calls of Bton's
    /// graph tool; nil for a file that cannot be read.
    public static func queries(inClaudeSessionFile url: URL) -> Int? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SessionTranscript.entries(in: data, limit: .max).filter { entry in
            switch entry.kind {
            case .tool(name: "Bash"): return isQuery(entry.text)
            case .tool(name: Helpers.graphTool): return true
            default: return false
            }
        }.count
    }

    /// The command executions of the worktree's codex sessions in the window that query the
    /// graph, each `cmd:"..."` fragment of a script counted on its own; nil when the window has
    /// no session of the worktree.
    public static func queries(inCodexWorktree worktree: String, from start: Date, to end: Date,
                               sessionsRoot: URL = CodexSessions.sessionsRoot) -> Int? {
        CodexSessions.commands(inWorktree: worktree, from: start, to: end, sessionsRoot: sessionsRoot)?
            .reduce(0) { $0 + queries(inCall: $1) }
    }

    /// A script of several `cmd:"..."` fragments is several commands; a call without the
    /// fragments is one.
    static func queries(inCall text: String) -> Int {
        let fragment = try! NSRegularExpression(pattern: #"cmd:\s*"((?:[^"\\]|\\.)*)""#)
        let fragments = fragment.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range(at: 1), in: text) }.map { String(text[$0]) }
        return fragments.isEmpty ? (isQuery(text) ? 1 : 0) : fragments.filter(isQuery).count
    }
}
