@testable import BtonCore
import Foundation
import Testing

@Suite(ProcessBound())
struct IssueDeltaAcceptanceTests {
    private let repo = IssuePagingPayload.repo

    @Test func completeReadUsesDeltaAndMergesOpenClosedAndUntouchedIssues() async throws {
        let f = try IssueDeltaFixture.make()
        defer { f.remove() }
        try f.page([f.node(1), f.node(2), f.node(3)])
        let engine = try f.engine()
        try #require(await engine.readIssues(repo))
        #expect(try f.calls() == ["page"])
        let untouched = try #require(await engine.openIssues[repo]?.first { $0.number == 3 })
        let from = try #require(await engine.issueDeltaFrom[repo])
        try f.clearCalls()
        try f.delta([f.node(1, labels: ["stage:ready"], updated: "2026-10-20T12:00:00Z"),
                     f.node(2, state: "CLOSED")])

        try #require(await engine.readIssues(repo))

        #expect(try f.calls() == ["delta", "numbers"])
        let arguments = try f.arguments(1)
        #expect(arguments.contains { $0.contains("filterBy: {since: $since}") })
        #expect(arguments.contains { $0.contains("states: [OPEN, CLOSED]") })
        #expect(arguments.contains("since=\(ISO8601DateFormatter().string(from: from.addingTimeInterval(-120)))"))
        #expect(!arguments.contains { $0.hasPrefix("firstPage=") })
        let issues = try #require(await engine.openIssues[repo])
        #expect(issues.map(\.number) == [1, 3])
        #expect(issues.first?.labels == ["stage:ready"])
        #expect(issues.first { $0.number == 3 } == untouched)
        #expect(!(await engine.issuesMore.contains(repo)))
    }

    @Test func failedDeltaFallsBackToFullReadInTheSameCall() async throws {
        let f = try IssueDeltaFixture.make()
        defer { f.remove() }
        try f.page([f.node(1), f.node(2)])
        let engine = try f.engine()
        try #require(await engine.readIssues(repo))
        try f.clearCalls()
        try Data().write(to: f.file("fail-delta"))
        try f.page([f.node(9, labels: ["stage:spec"])])

        try #require(await engine.readIssues(repo))

        #expect(try f.calls() == ["delta", "page"])
        let issues = try #require(await engine.openIssues[repo])
        #expect(issues.map(\.number) == [9])
        #expect(issues.first?.labels == ["stage:spec"])
        #expect(try f.arguments(2).contains("firstPage=true"))
    }

    @Test func aListWithAnotherPageReadsFullPagesAgain() async throws {
        let f = try IssueDeltaFixture.make()
        defer { f.remove() }
        try f.page([f.node(1)], next: "OPEN-2")
        let engine = try f.engine()
        try #require(await engine.readIssues(repo))
        #expect(await engine.issuesMore.contains(repo))
        try f.clearCalls()
        try f.page([f.node(7)], next: "OPEN-2")

        try #require(await engine.readIssues(repo))

        #expect(try f.calls() == ["page"])
        #expect(try f.arguments(1).contains("firstPage=true"))
        #expect(await engine.openIssues[repo]?.map(\.number) == [7])
        #expect(await engine.issuesMore.contains(repo))
    }

    @Test func anExpiredCompleteReadUsesFullPagesAgain() async throws {
        let f = try IssueDeltaFixture.make()
        defer { f.remove() }
        try f.page([f.node(1)])
        let engine = try f.engine()
        try #require(await engine.readIssues(repo))
        // Move only the last full read's age; keep its completeness, pages and delta watermark.
        await engine.expireIssueDeltaFullRead(repo)
        try f.clearCalls()
        try f.page([f.node(8)])

        try #require(await engine.readIssues(repo))

        #expect(try f.calls() == ["page"])
        #expect(await engine.openIssues[repo]?.map(\.number) == [8])
        #expect(!(await engine.issuesMore.contains(repo)))
    }

    @Test func anIssueThatLeftWithoutAClosedRowLeavesTheList() async throws {
        let f = try IssueDeltaFixture.make()
        defer { f.remove() }
        try f.page([f.node(1), f.node(2), f.node(3)])
        let engine = try f.engine()
        try #require(await engine.readIssues(repo))
        try f.clearCalls()
        // #2 was transferred: no row in the changes, and no longer among the open numbers.
        try f.delta([])
        try f.stillOpen([1, 3])

        try #require(await engine.readIssues(repo))

        #expect(try f.calls() == ["delta", "numbers"])
        #expect(try #require(await engine.openIssues[repo]).map(\.number) == [1, 3])
    }

    @Test func deltaReadsEveryChangedPageBeforeMerging() async throws {
        let f = try IssueDeltaFixture.make()
        defer { f.remove() }
        try f.page([f.node(1), f.node(2), f.node(3)])
        let engine = try f.engine()
        try #require(await engine.readIssues(repo))
        try f.clearCalls()
        try f.delta([f.node(1, labels: ["stage:ready"])], next: "DELTA-2")
        try f.delta([f.node(2, state: "CLOSED"), f.node(4)], page: 2)

        try #require(await engine.readIssues(repo))

        #expect(try f.calls() == ["delta", "delta", "numbers"])
        #expect(try f.arguments(2).contains("after=DELTA-2"))
        let issues = try #require(await engine.openIssues[repo])
        #expect(Set(issues.map(\.number)) == [1, 3, 4])
        #expect(issues.count == 3)
        #expect(issues.first { $0.number == 1 }?.labels == ["stage:ready"])
        #expect(!(await engine.issuesMore.contains(repo)))
    }
}

private extension Engine {
    func expireIssueDeltaFullRead(_ repo: String) {
        fullIssueReads[repo]?.at = .now.addingTimeInterval(-Self.fullIssueReadEvery - 1)
    }
}

private struct IssueDeltaFixture {
    let root: URL
    let home: BtonHome

    func file(_ name: String) -> URL { root.appendingPathComponent(name) }
    func remove() { try? FileManager.default.removeItem(at: root) }

    static func make() throws -> Self {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("issue-delta-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let f = Self(root: root, home: BtonHome(environment: [:], homeDirectory: root))
        do {
            try f.home.prepare()
            var watched = WatchedRepo(slug: IssuePagingPayload.repo, path: nil)
            watched.startMoves = false
            try BtonConfig(repos: [watched], pollSeconds: 60, maxAgents: 1,
                           agents: [:], schedules: []).save(to: f.home.configURL)
            try f.clearCalls()
            try f.delta([])
            let script = #"""
            #!/bin/sh
            set -eu
            cd "${0%/*}"
            count=$(cat call-count)
            count=$((count + 1))
            printf '%s' "$count" > call-count
            printf '%s\n' "$@" > "arguments-$count"
            if [ "$1" = api ] && [ "$2" = graphql ]; then
              case "$*" in
                *'filterBy: {since:'*)
                  echo delta >> calls
                  if [ -f fail-delta ]; then echo 'delta unavailable' >&2; exit 1; fi
                  case "$*" in
                    *'after=DELTA-2'*) cat delta-2.json ;;
                    *) cat delta-1.json ;;
                  esac
                  exit 0 ;;
                *'nodes { number }'*)
                  echo numbers >> calls
                  cat numbers.json
                  exit 0 ;;
                *'firstPage=true'*)
                  echo page >> calls
                  cat page.json
                  exit 0 ;;
              esac
            fi
            echo unexpected >> calls
            echo 'unexpected gh request' >&2
            exit 1
            """#
            try script.write(to: f.file("gh"), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.file("gh").path)
            return f
        } catch { f.remove(); throw error }
    }

    func engine() throws -> Engine {
        try Engine(home: home, github: GitHubClient(ghPath: file("gh").path), log: { _ in })
    }

    func node(_ number: Int, state: String = "OPEN", labels: [String] = [],
              updated: String = "2026-10-19T12:00:00Z") -> [String: Any] {
        var node = IssuePagingPayload.node(number)
        node["state"] = state
        node["updatedAt"] = updated
        node["labels"] = ["nodes": labels.map { ["name": $0] }]
        node["timelineItems"] = ["nodes": [[String: Any]]()]
        return node
    }

    /// A full page; GitHub's open numbers are its open issues until `stillOpen` says otherwise.
    func page(_ nodes: [[String: Any]], next: String? = nil) throws {
        try payload(nodes, next: next).write(to: file("page.json"))
        try stillOpen(nodes.filter { ($0["state"] as? String) != "CLOSED" }.compactMap { $0["number"] as? Int })
    }

    func stillOpen(_ numbers: [Int]) throws {
        try JSONSerialization.data(withJSONObject: ["data": ["repository": ["issues": [
            "nodes": numbers.map { ["number": $0] }, "pageInfo": ["hasNextPage": false, "endCursor": NSNull()]
        ]]]]).write(to: file("numbers.json"))
    }

    func delta(_ nodes: [[String: Any]], next: String? = nil, page: Int = 1) throws {
        try payload(nodes, next: next).write(to: file("delta-\(page).json"))
    }

    private func payload(_ nodes: [[String: Any]], next: String?) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["data": ["repository": ["issues": [
            "nodes": nodes, "pageInfo": ["hasNextPage": next != nil, "endCursor": next as Any? ?? NSNull()]
        ]]]])
    }

    func clearCalls() throws {
        try Data("0".utf8).write(to: file("call-count"))
        try Data().write(to: file("calls"))
    }

    func calls() throws -> [String] {
        try String(contentsOf: file("calls"), encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func arguments(_ call: Int) throws -> [String] {
        try String(contentsOf: file("arguments-\(call)"), encoding: .utf8).components(separatedBy: "\n")
    }
}
