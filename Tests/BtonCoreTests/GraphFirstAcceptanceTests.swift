@testable import BtonCore
import Foundation
import Testing

struct GraphFirstAcceptanceTests {
    @Test(arguments: ["Grep", "Glob", "rg x", "git grep x"])
    func firstSearchIsRefused(search: String) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let tool = ["Grep", "Glob"].contains(search) ? search : "Bash"
        let verdict = try fixture.verdict(tool: tool, command: search)
        #expect(!verdict.allowed)
        #expect(verdict.message?.contains("graphify-src") == true)
    }

    @Test(arguments: ["Bash", "mcp__bton__graph"])
    func recordedGraphQueryAllowsSearch(tool: String) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let input = tool == "Bash"
            ? ["command": "graphify-src \"where is auth?\""]
            : ["question": "where is auth?"]
        // Claude Code JSONL: an assistant message contains tool_use content blocks.
        let line: [String: Any] = [
            "type": "assistant", "uuid": UUID().uuidString,
            "sessionId": fixture.session, "timestamp": "2026-10-19T09:00:00Z",
            "message": ["role": "assistant", "content": [
                ["type": "tool_use", "id": "toolu_graph", "name": tool, "input": input]
            ]]
        ]
        var transcript = try JSONSerialization.data(withJSONObject: line)
        transcript.append(UInt8(ascii: "\n"))
        try transcript.write(to: fixture.transcript)
        for search in ["Grep", "Glob", "Bash"] {
            let verdict = try fixture.verdict(tool: search, command: "rg x")
            #expect(verdict.allowed)
            #expect(verdict.message == nil)
        }
    }

    @Test func nonSearchCommandIsAllowedBeforeQuery() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        #expect(try fixture.verdict(tool: "Bash", command: "npm test").allowed)
    }

    @Test(arguments: ["Grep", "Glob", "Bash", "Read", "mcp__bton__graph"])
    func noGraphAllowsAnyTool(tool: String) throws {
        let fixture = try Fixture(graph: false)
        defer { fixture.remove() }
        #expect(try fixture.verdict(tool: tool, command: "rg x").allowed)
    }

    @Test(arguments: ["missing", "directory"])
    func unreadableTranscriptAllowsSearch(kind: String) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let unreadable = kind == "missing" ? fixture.root.appendingPathComponent("missing.jsonl") : fixture.root
        #expect(try fixture.verdict(tool: "Grep", transcript: unreadable).allowed)
    }

    @Test(arguments: ["", "{", "not JSON", "[]", "{}"])
    func malformedHookInputAllowsCall(input: String) {
        let verdict = GraphFirst.verdict(hookInput: Data(input.utf8))
        #expect(verdict.allowed)
        #expect(verdict.message == nil)
    }

    @Test func aSessionThatCannotAskTheGraphGetsNoGateAndHooksStayOnWhenItDoes() throws {
        let off = try #require(JSONSerialization.jsonObject(with: Data(AgentHardening.lockedSandbox(#"{"disableAllHooks":true}"#).utf8)) as? [String: Any])
        #expect(off["hooks"] == nil)
        let on = try #require(JSONSerialization.jsonObject(with: Data(AgentHardening.lockedSandbox(#"{"disableAllHooks":true}"#, graphFirst: "/Applications/Bton Test's.app/Contents/MacOS/BtonCLI").utf8)) as? [String: Any])
        #expect(on["disableAllHooks"] as? Bool == false)
    }

    @Test func onlyARunNotAMentionOfTheGraphCounts() {
        #expect(GraphFirst.asksGraph(#"graphify-src "cui signup""#))
        #expect(GraphFirst.asksGraph(#"cd gateway && /Users/x/.local/bin/graphify-src "auth""#))
        #expect(GraphFirst.asksGraph("graphify explain lookupCui"))
        #expect(!GraphFirst.asksGraph("echo graphify-src"))
        #expect(!GraphFirst.asksGraph("command -v graphify-src"))
    }

    @Test func hardeningTwiceAddsExactlyOneGateAndKeepsTemplateHooks() throws {
        let own: [[String: Any]] = [
            ["matcher": "Read", "hooks": [["type": "command", "command": "echo template-read"]]],
            ["matcher": "Grep|Glob|Bash", "hooks": [["type": "command", "command": "echo template-search"]]]
        ]
        let original = try JSONSerialization.data(withJSONObject: ["hooks": ["PreToolUse": own]])
        let once = AgentHardening.lockedSandbox(String(decoding: original, as: UTF8.self), graphFirst: "/Applications/Bton Test's.app/Contents/MacOS/BtonCLI")
        let twice = AgentHardening.lockedSandbox(once, graphFirst: "/Applications/Bton Test's.app/Contents/MacOS/BtonCLI")
        #expect(once == twice)
        let object = try #require(JSONSerialization.jsonObject(with: Data(twice.utf8)) as? [String: Any])
        let hooks = try #require(object["hooks"] as? [String: Any])
        let entries = try #require(hooks["PreToolUse"] as? [[String: Any]])
        for entry in own {
            #expect(entries.filter { NSDictionary(dictionary: $0).isEqual(to: entry) }.count == 1)
        }
        let added = entries.filter { candidate in
            !own.contains { NSDictionary(dictionary: candidate).isEqual(to: $0) }
        }
        #expect(entries.count == own.count + 1)
        #expect(added.count == 1)
        let gate = try #require(added.first)
        #expect(gate["matcher"] as? String == "Grep|Glob|Bash")
        let commands = try #require(gate["hooks"] as? [[String: Any]])
        #expect(commands.count == 1)
        #expect(commands.first?["type"] as? String == "command")
        #expect((commands.first?["command"] as? String)?.hasSuffix(" graph-first") == true)
    }

    @Test func sharesCountJobsPerMoveAndRespectSince() throws {
        let fixture = try Fixture(graph: false)
        defer { fixture.remove() }
        let store = try JobStore(home: BtonHome(environment: [:], homeDirectory: fixture.root))
        let since = try #require(ISO8601DateFormatter().date(from: "2026-10-19T09:00:00Z"))
        func job(_ move: String, _ count: Int?, started: Date? = nil, agent: String? = "claude") throws {
            let id = UUID()
            let record = Job(id: id, key: JobKey(repo: "example/project", item: "pr-1", move: move,
                head: id.uuidString), agent: agent, startedAt: started ?? since.addingTimeInterval(60),
                endedAt: since.addingTimeInterval(120), status: .succeeded)
            try store.save(record)
            var log = "2026-10-19T09:02:00Z bton: agent finished\n"
            if let count { log += "2026-10-19T09:02:00Z bton: graph queries: \(count)\n" }
            log += "2026-10-19T09:02:00Z bton: done\n"
            try log.write(to: store.logURL(id), atomically: true, encoding: .utf8)
        }
        try job("review", 3, started: since) // The boundary is inclusive; queries count as one asked job.
        try job("review", 0)
        try job("review", 7)
        try job("implement", 0)
        try job("implement", 2)
        try job("draft", 0)
        try job("review", nil)
        try job("untracked", nil)
        try job("review", 1, started: since.addingTimeInterval(-1))
        try job("old-only", 1, started: since.addingTimeInterval(-60))
        try job("command", 5, agent: nil)
        let shares = GraphUse.shares(in: store, since: since)
        #expect(shares == [
            GraphUse.Share(move: "review", asked: 2, jobs: 3),
            GraphUse.Share(move: "implement", asked: 1, jobs: 2),
            GraphUse.Share(move: "draft", asked: 0, jobs: 1)
        ])
    }

    private struct Fixture {
        let root: URL
        let cwd: URL
        let transcript: URL
        let session = UUID().uuidString

        init(graph: Bool = true) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("bton-graph-first-\(UUID())")
            cwd = root.appendingPathComponent("repo/Sources/Nested")
            transcript = root.appendingPathComponent("session.jsonl")
            try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
            try Data().write(to: transcript)
            if graph {
                let directory = root.appendingPathComponent("repo/graphify-out")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try Data(#"{"nodes":[],"edges":[]}"#.utf8).write(to: directory.appendingPathComponent("graph.json"))
            }
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func verdict(tool: String, command: String = "", transcript file: URL? = nil) throws -> GraphFirst.Verdict {
            let input: [String: Any] = [
                "session_id": session, "hook_event_name": "PreToolUse", "cwd": cwd.path,
                "transcript_path": (file ?? transcript).path, "tool_name": tool,
                "tool_use_id": "toolu_search", "tool_input": ["command": command, "pattern": "x"]
            ]
            return GraphFirst.verdict(hookInput: try JSONSerialization.data(withJSONObject: input))
        }
    }
}
