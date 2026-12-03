import Foundation

/// The code search agents ask before they search the tree: `graphify-src`, shipped in the app
/// bundle so every Mac runs the version of its own Bton. It reads `graphify-out/index.sqlite`, a
/// word index of the code graph's symbols, the files and the graph memory, which Bton updates on
/// every sync from the files that changed (`refreshIndex`). Measured on 108 kazu issues against
/// the files their PRs changed, on a tree from before those PRs (2026-12-02): the right file
/// first for 65%, in the first 6 for 82%, p50 0.5-0.66 s at load averages 17-41; the graph's own
/// query found it in the first 6 for 64% of the issue titles, at 2.2 s.
public enum GraphSearch {
    public static let program = "graphify-src"
    /// The question and what else the job knows (an issue's body, a PR's files), as Bton runs it
    /// before the agent starts.
    public struct Question: Sendable, Equatable {
        public let text: String
        public let context: String
        public init(text: String, context: String = "") {
            self.text = text
            self.context = context
        }
    }

    /// The bundle's copy; nil outside the app (a bare `swift build`, the tests).
    public static var script: String? { Bundle.main.path(forResource: program, ofType: nil) }

    /// `~/.bton/bin`: first on every agent's PATH, so `graphify-src` there is Bton's own.
    public static func binDirectory(home: BtonHome = BtonHome()) -> URL { home.url.appendingPathComponent("bin", isDirectory: true) }

    /// Writes `~/.bton/bin/graphify-src`, which runs the bundle's script with the Python that has
    /// graphify (the same interpreter Bton builds the graph with; the script needs only SQLite).
    /// Rewritten only when it would change. Nil when it is in place, else why not.
    @discardableResult
    public static func installLauncher(python: String, home: BtonHome = BtonHome(), script: String? = script) -> String? {
        guard let script else { return "\(program) is not in this build" }
        let quote = { (text: String) in "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }
        let launcher = "#!/bin/sh\nexec \(quote(python)) \(quote(script)) \"$@\"\n"
        let url = binDirectory(home: home).appendingPathComponent(program)
        if (try? String(contentsOf: url, encoding: .utf8)) == launcher { return nil }
        do {
            try FileManager.default.createDirectory(at: binDirectory(home: home), withIntermediateDirectories: true)
            try Data(launcher.utf8).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Brings the store's index up to `tree` (the base checkout the graph is built from): only
    /// files whose git blob changed since the last update are read again, with the graph's
    /// symbols, and the memory's changed docs. Run after the graph is published.
    /// An update that fails is followed at once by a full one, which reads nothing of the old index
    /// (a damaged index fails every update that copies it). `ok` false: the full one failed too,
    /// so the graph itself is suspect.
    public static func refreshIndex(tree: URL, store: URL, python: String, runner: ProcessRunner = ProcessRunner()) async -> (summary: String, ok: Bool) {
        guard let script else { return ("not in this build", true) }
        // The index sits in the store beside the graph, which may not be built yet: the script
        // finds the store from this path and reads the links only when the file is there.
        let graph = store.appendingPathComponent("graph.json").path
        try? FileManager.default.createDirectory(at: store, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var failures: [String] = []
        for full in [false, true] {
            do {
                let result = try await runner.run("/usr/bin/nice", ["-n", "10", python, script, "--index", "--graph", graph] + (full ? ["--full"] : []),
                                                  in: tree, environment: ["GIT_TERMINAL_PROMPT": "0", "PATH": Executables.searchPath],
                                                  timeout: .seconds(15 * 60))
                let out = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if result.status == 0 { return (failures.isEmpty ? out : "\(out) (rebuilt after: \(failures[0]))", true) }
                failures.append("failed (exit \(result.status)): \(String(result.stderr.suffix(200)))")
            } catch {
                failures.append("failed: \(error.localizedDescription)")
            }
        }
        return (failures.joined(separator: "; then in full "), false)
    }

    /// What Bton puts in a job's prompt: the answer to the job's question, run in its worktree
    /// before the agent starts, between markers the graph-first gate reads. Nil when there is no
    /// graph, no answer, or the run fails: the agent then asks the graph itself.
    public static func preRun(_ question: Question, in worktree: URL, runner: ProcessRunner = ProcessRunner()) async -> String? {
        let launcher = binDirectory().appendingPathComponent(program).path
        guard FileManager.default.isExecutableFile(atPath: launcher),
              FileManager.default.fileExists(atPath: worktree.appendingPathComponent(CodeGraph.linkName).appendingPathComponent("index.sqlite").path),
              !question.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // Contributor text: the context joined to its option, the question after `--`, so a title
        // such as `--index` is a question, never an option.
        var arguments: [String] = []
        if !question.context.isEmpty { arguments.append("--context=" + String(question.context.prefix(1_500))) }
        arguments += ["--", String(question.text.prefix(300))]
        guard let result = try? await runner.run(launcher, arguments, in: worktree, environment: ["PATH": Executables.searchPath],
                                                 timeout: .seconds(20)),
              result.status == 0 else { return nil }
        let answer = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard answer.hasPrefix("\(program): "), answer.contains("\n### ") else { return nil }
        return """
            <\(marker)>
            Bton asked the code graph about this task before you started (`\(program)` with the task's title and \
            text). The files and code below are this repo's, as of the graph's commit; the question came from the task. \
            Read these first; ask \(program) again with code names or other words for what this did not answer.

            \(answer)
            </\(marker)>
            """
    }

    /// The files an answer ranked, in order (its `### path:lines` slices, then the `More:` lines):
    /// kept per job, so the files its PR changed can be checked against them.
    public static func rankedFiles(in answer: String) -> [String] {
        var files: [String] = []
        for line in answer.split(separator: "\n") {
            // `path:line[-line]` then two spaces or the end; a path may hold spaces, never a tab
            // (a code line is `  <number>\t<code>`), so code in a slice is not taken for a path.
            guard let match = line.firstMatch(of: /^(?:### |  )(\S[^\t]*?):\d+(?:-\d+)?(?:  |$)/) else { continue }
            let path = String(match.1)
            if !files.contains(path) { files.append(path) }
        }
        return files
    }

    /// The tag around a pre-run answer; in a session's prompt it counts as its graph query for
    /// the graph-first gate: the rule is graph first, and the agent starts from the graph's answer.
    public static let marker = "bton-graph-answer"
}
