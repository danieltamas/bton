import Foundation

/// How a repo's graph gets well again with no one looking: a build that fails is not retried the
/// same way. A build that fails is followed by one from a clean copy of the store, without
/// graphify's caches (a damaged cache or manifest fails every build that reads it); clean builds
/// that keep failing wait longer each time, and graphify's own install is checked again before
/// the next one. The state sits beside the store, because a published build replaces the store whole.
public enum GraphRepair {
    /// The graphify Bton's builds were measured on (2026-12-02); its own venv is pinned to it and
    /// upgraded in place when older.
    public static let graphifyVersion = "0.9.125"
    /// Run with `-c`: imports graphify and prints its version; a failure to import exits non-zero.
    public static let versionProbe = "import graphify, importlib.metadata as m; print(m.version(\"graphifyy\"))"

    public enum Attempt: String, Codable, Equatable, Sendable {
        case full
        /// In full, from a copy of the store without graphify's caches.
        case clean

        /// A state saved by 0.45.1 may name an incremental update: it reads as a full build that
        /// failed, so the repair it records goes on to a clean build.
        public init(from decoder: Decoder) throws {
            self = try decoder.singleValueContainer().decode(String.self) == Self.clean.rawValue ? .clean : .full
        }
    }

    public struct State: Codable, Equatable, Sendable {
        /// Builds failed in a row since the last one that published.
        public var failures: Int
        /// Of those, the clean builds: what the wait before the next one counts.
        public var cleanFailures: Int
        public var last: Attempt
        public var at: Date
        public var problem: String

        public init(failures: Int, cleanFailures: Int = 0, last: Attempt, at: Date, problem: String) {
            self.failures = failures
            self.cleanFailures = cleanFailures
            self.last = last
            self.at = at
            self.problem = problem
        }
    }

    /// The next build after `state`; nil while a clean build that failed waits its turn.
    public static func attempt(after state: State?, now: Date) -> Attempt? {
        guard let state, state.failures > 0 else { return .full }
        switch state.last {
        case .full: return .clean
        case .clean: return now >= state.at.addingTimeInterval(wait(after: state.cleanFailures)) ? .clean : nil
        }
    }

    /// 10 minutes after the first clean build that failed, doubling to at most 6 hours: a graph
    /// that cannot be built must not take a core for minutes at every sync.
    public static func wait(after cleanFailures: Int) -> TimeInterval {
        min(600 * pow(2, Double(max(cleanFailures - 1, 0))), 6 * 60 * 60)
    }

    /// The state after a build of `attempt` failed with `problem`.
    public static func failed(_ attempt: Attempt, after state: State?, problem: String, now: Date) -> State {
        State(failures: (state?.failures ?? 0) + 1, cleanFailures: (state?.cleanFailures ?? 0) + (attempt == .clean ? 1 : 0),
              last: attempt, at: now, problem: problem)
    }

    /// What a clean build leaves out of its copy of the store: graphify's caches and the graph it
    /// makes again. The memory, the community names, the marker and the search index stay: jobs
    /// keep searching while the index catches up (and one that fails its check is made anew).
    public static let caches = ["cache", "manifest.json", ".graphify_build_state.json", ".graphify_analysis.json",
                                ".graphify_partition_cache.json", "graph.json"]

    static func url(for store: URL) -> URL {
        store.deletingLastPathComponent().appendingPathComponent(".\(store.lastPathComponent).repair.json")
    }

    public static func state(of store: URL) -> State? {
        guard let data = try? Data(contentsOf: url(for: store)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(State.self, from: data)
    }

    public static func save(_ state: State?, of store: URL) {
        guard let state else {
            try? FileManager.default.removeItem(at: url(for: store))
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(state) else { return }
        try? data.write(to: url(for: store), options: .atomic)
    }

    /// Whether `version` (graphify's, as `versionProbe` prints it) is `graphifyVersion` or newer. A
    /// pre-release (`0.9.125rc1`, `0.9.125.dev1`) comes before its release.
    public static func isCurrent(_ version: String) -> Bool {
        let text = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let numbers = text.prefix { $0.isNumber || $0 == "." }.split(separator: ".").map { Int($0) ?? 0 }
        let need = graphifyVersion.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(numbers.count, need.count) {
            let a = index < numbers.count ? numbers[index] : 0, b = index < need.count ? need[index] : 0
            if a != b { return a > b }
        }
        let suffix = text.dropFirst(text.prefix { $0.isNumber || $0 == "." }.count)
        return suffix.isEmpty || suffix.hasPrefix("+") || suffix.lowercased().hasPrefix(".post") || suffix.lowercased().hasPrefix("post")
    }
}
