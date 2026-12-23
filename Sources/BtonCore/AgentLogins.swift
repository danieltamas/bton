import Foundation

/// Why an agent exited non-zero, in one line from what it printed, and whether its CLI login
/// expired: such a job fails in seconds, and every job queued behind it would fail the same way.
public enum AgentFailure {
    static let reasonLimit = 200
    /// Read from the end of each file: the reason is in the agent's last lines.
    static let tailBytes = 16_384
    /// How many of the agent's last error lines are searched for a login failure: earlier ones may
    /// be a tool's output the agent read (codex logs its whole transcript), not why it stopped.
    static let loginLines = 3
    /// Bton's note right before the agent starts: what its log holds after it is the agent's own.
    static let startNote = "agent starts"
    static let loginPhrases = ["failed to authenticate", "oauth session expired", "invalid api key", "please run /login",
                               "not logged in"]
    /// How codex and Claude say the account cannot pay for or take another run now: a whole line of
    /// the CLI's own, since codex's log ends with whatever text the agent last read.
    static let creditLine = #"^((api )?error: )?("#
        + #"your workspace is out of credits|you['\u2019]ve (hit|reached) your [a-z0-9 ]*limit\b|"#
        + #"you['\u2019]re out of [a-z ]*(credits|usage)\b|claude (ai )?usage limit reached|credit balance is too low|quota exceeded\b)"#
    static let creditPrefix = "agent out of credits"

    /// The last line the agent printed, else the last line of its log that is not one of Bton's notes.
    /// It may quote a contributor, so escapes and invisible characters are dropped before it is shown.
    public static func reason(output: String, log: String) -> String? {
        let line = (lines(output).last ?? lines(log).last).map(plain)
        return line.flatMap { $0.isEmpty ? nil : String($0.prefix(reasonLimit)) }
    }

    public static func isLoginFailure(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return loginPhrases.contains { lowered.contains($0) }
    }

    public static func isCreditFailure(_ text: String) -> Bool {
        plain(text).range(of: creditLine, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Whether a job's detail says its agent could not run at all, whatever the work: another
    /// agent can still do it.
    static func isUnavailable(detail: String) -> Bool {
        detail.hasPrefix(creditPrefix) || detail.hasPrefix("agent logged out")
    }

    public static func detail(status: Int32?, output: String, log: String) -> String {
        let reason = reason(output: output, log: log)
        // The agent's own errors only: what it last said, and its stderr since it started, never a
        // setup command's output logged before.
        let all = log.components(separatedBy: .newlines)
        let start = all.lastIndex { isNote($0) && $0.hasSuffix("bton: \(startNote)") }
        let stderr = start.map { all[($0 + 1)...].joined(separator: "\n") } ?? log
        let recent = lines(output).suffix(1) + lines(stderr).suffix(loginLines)
        if recent.contains(where: isLoginFailure) { return "agent logged out: \(reason ?? "")" }
        // The line itself, not the last one: codex prints its token count after it.
        if let line = recent.last(where: isCreditFailure) {
            return "\(creditPrefix): \(plain(line).prefix(reasonLimit))"
        }
        // No status: most often the wrapper that writes it died with the agent (a kill from outside
        // Bton, the Mac restarting), but a status file that could not be written or read looks the same.
        return "agent exited \(status.map(String.init) ?? "without a status (killed, or its exit was not recorded)")"
            + (reason.map { ": \($0)" } ?? "")
    }

    /// Claude's line for an exit hook cut off by the kill ("SessionEnd hook [cmd] failed: Hook
    /// cancelled"): it names whichever hook ran last, never why the agent stopped (2026-11-11, a
    /// killed job read as if the owner's closed axon had failed it).
    private static func isCancelledHook(_ line: String) -> Bool {
        line.hasSuffix("] failed: Hook cancelled") && line.split(separator: " ", maxSplits: 2).dropFirst().first == "hook"
    }

    /// The end of a job's file; empty when it is missing.
    static func tail(of url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0)
        return String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
    }

    /// Non-empty trimmed lines, without Bton's own notes or an exit hook the kill cut off.
    private static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !isNote($0) && !isCancelledHook($0) }
    }

    /// A line of Bton's own: "<ISO date> bton: ...".
    private static func isNote(_ line: String) -> Bool {
        let words = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 2)
        return words.count >= 2 && words[1] == "bton:" && (try? Date(String(words[0]), strategy: .iso8601)) != nil
    }

    /// Without terminal escapes, control characters and invisible ones (bidi marks, zero-width).
    static func plain(_ line: String) -> String {
        let unescaped = line.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        let scalars = unescaped.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(scalars).trimmingCharacters(in: .whitespaces)
    }
}

/// Agents whose account ran out of credits or hit its usage limit. Nothing says when they are
/// back, so one is tried again `retryAfter` after its last such failure.
public enum AgentCredits {
    static let retryAfter: TimeInterval = 30 * 60

    /// The agents that failed for credits within `retryAfter` and have not finished a job since.
    public static func spent(jobs: [Job], now: Date = .now) -> Set<String> {
        var failed: [String: Date] = [:], succeeded: [String: Date] = [:]
        for job in jobs {
            guard let agent = job.agent, let ended = job.endedAt, now.timeIntervalSince(ended) < retryAfter else { continue }
            if job.status == .succeeded {
                succeeded[agent] = max(ended, succeeded[agent] ?? ended)
            } else if job.status == .failed, job.detail?.hasPrefix(AgentFailure.creditPrefix) == true {
                failed[agent] = max(ended, failed[agent] ?? ended)
            }
        }
        return Set(failed.filter { agent, at in at > succeeded[agent] ?? .distantPast }.keys)
    }
}

/// Agents whose CLI login expired: their jobs wait, rather than fail one after another, until
/// the owner logs in again and says so, or one of its jobs ends without that failure (or is stopped).
public enum AgentLogins {
    public static func held(jobs: [Job], loggedInAt: [String: Date]) -> Set<String> {
        var newest: [String: Job] = [:]
        for job in jobs where job.status != .running {
            guard let agent = job.agent, let ended = job.endedAt else { continue }
            if ended > newest[agent]?.endedAt ?? .distantPast { newest[agent] = job }
        }
        return Set(newest.filter { agent, job in
            job.flags?.contains(.loggedOut) == true && job.endedAt.map { $0 > loggedInAt[agent] ?? .distantPast } == true
        }.keys)
    }

    /// When the owner last said they logged each agent in again; empty when unreadable.
    public static func load(home: BtonHome) -> [String: Date] {
        guard let data = try? Data(contentsOf: url(home)) else { return [:] }
        return (try? decoder.decode([String: Date].self, from: data)) ?? [:]
    }

    public static func markLoggedIn(_ agent: String, at date: Date, home: BtonHome) throws {
        var marks = load(home: home)
        marks[agent] = date
        try FileManager.default.createDirectory(at: home.url, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(marks).write(to: url(home), options: .atomic)
    }

    private static func url(_ home: BtonHome) -> URL { home.url.appendingPathComponent("agent-logins.json") }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
