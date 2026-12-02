import Foundation

/// The graph-first gate: a Claude Code PreToolUse hook (`bton graph-first`) in every agent's
/// settings. In a worktree with a code graph, the agent's first search of the tree (Grep, Glob,
/// or grep/rg/find/fd/ag/git grep in Bash) is refused until it has asked the graph. The graph
/// line in the prompt alone was not enough: from 2026-11-25 to 12-02 only decide jobs asked it
/// (78 of 100); review 16 of 54, stage 10 of 64, implement 1 of 12, draft, compose and fix none.
/// Anything the gate cannot read lets the call through: the graph is a help, never what fails a job.
public enum GraphFirst {
    public struct Verdict: Equatable, Sendable {
        public let allowed: Bool
        public let message: String?
        static let allow = Verdict(allowed: true, message: nil)
    }

    static let refusal = """
        Ask the code graph first: run graphify-src "<what you look for, in plain words or code names>" \
        (no shell: the mcp__bton__graph tool). It ranks this repo's source files for the question \
        and shows each at its best symbol. Then search only for what it did not answer.
        """

    /// The hook's stdin (Claude Code's PreToolUse JSON) to a verdict.
    public static func verdict(hookInput: Data, home: BtonHome = BtonHome()) -> Verdict {
        guard let input = (try? JSONSerialization.jsonObject(with: hookInput)) as? [String: Any],
              let tool = input["tool_name"] as? String, let cwd = input["cwd"] as? String,
              let transcript = input["transcript_path"] as? String else { return .allow }
        guard searchesTree(tool: tool, input: input["tool_input"] as? [String: Any] ?? [:]),
              hasGraph(above: cwd) else { return .allow }
        // A transcript that cannot be read lets the search through.
        // Bton asked the graph for this session before it started (`GraphSearch.preRun`): its own
        // file in the job store says so, never text in the transcript, which carries issue bodies.
        if let session = (input["session_id"] as? String).flatMap(UUID.init(uuidString:)),
           let store = try? JobStore(home: home), FileManager.default.fileExists(atPath: store.graphAskedURL(session).path) {
            return .allow
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: transcript)) else { return .allow }
        let asked = SessionTranscript.entries(in: data, limit: .max).contains { entry in
            switch entry.kind {
            case .tool(name: "Bash"): return asksGraph(entry.text)
            case .tool(name: Helpers.graphTool): return true
            default: return false
            }
        }
        return asked ? .allow : Verdict(allowed: false, message: refusal)
    }

    /// A command that runs a graph query, not one that only names it (`echo graphify-src`,
    /// `command -v graphify-src`): the program at a command's start, also by path, after `cd`.
    static func asksGraph(_ command: String) -> Bool {
        let start = #"(^|[;&|(]\s*|\bcd\s+\S+\s*(&&|;)\s*)\s*"#
        let program = #"(\S*/)?(graphify-src|graphify\s+(explain|query|path|affected))(\s|$)"#
        return command.range(of: start + program, options: .regularExpression) != nil
    }

    /// Grep and Glob, and a Bash command that starts with a tree search.
    static func searchesTree(tool: String, input: [String: Any]) -> Bool {
        switch tool {
        case "Grep", "Glob": return true
        case "Bash":
            guard let command = input["command"] as? String else { return false }
            return command.range(of: #"^\s*(cd\s+\S+\s*(&&|;)\s*)?(grep|egrep|rg|find|fd|ag|git\s+grep)\b"#,
                                 options: .regularExpression) != nil
        default: return false
        }
    }

    /// The worktree (or a folder above the cwd) holds the graph Bton linked in.
    static func hasGraph(above cwd: String) -> Bool {
        var url = URL(fileURLWithPath: cwd, isDirectory: true).standardizedFileURL
        while url.path != "/" {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(CodeGraph.linkName).appendingPathComponent("graph.json").path) {
                return true
            }
            url.deleteLastPathComponent()
        }
        return false
    }
}
