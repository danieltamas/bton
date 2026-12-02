@testable import BtonCore
import Darwin
import Foundation
import Testing

@Suite(ProcessBound())
struct SavedReadsAcceptanceTests {
    @Test func firstSyncAfterRestartUsesDeltaWhileFullReadIsRecent() async throws {
        let f = try SavedReadsFixture.make()
        defer { f.base.remove() }
        let first = await (try f.base.engine()).tick(dispatching: false)
        try #require(first.problem == nil)
        #expect(first.triage.map(\.number) == [1])
        #expect(try f.calls() == ["page project", "facts project"])
        let saved = try f.saved()
        #expect(saved.fullIssueRead?.complete == true)
        let from = try #require(saved.issueDeltaFrom)
        try f.clearCalls()

        let restarted = try f.base.engine()
        let next = await restarted.tick(dispatching: false)

        #expect(next.problem == nil)
        #expect(next.unread.isEmpty)
        #expect(next.triage == first.triage)
        #expect(try f.calls() == ["delta project", "numbers project"])
        let arguments = try String(contentsOf: f.base.file("delta-project-arguments"), encoding: .utf8)
        #expect(arguments.components(separatedBy: "\n").contains(
            "since=\(ISO8601DateFormatter().string(from: from.addingTimeInterval(-Engine.issueDeltaOverlap)))"))
    }

    @Test func expiredSavedFullReadForcesFullReadOnRestart() async throws {
        let f = try SavedReadsFixture.make()
        defer { f.base.remove() }
        try #require(await (try f.base.engine()).tick(dispatching: false).problem == nil)
        var saved = try f.saved()
        try #require(saved.fullIssueRead != nil)
        saved.fullIssueRead?.at = .now.addingTimeInterval(-Engine.fullIssueReadEvery - 60)
        try f.save(saved)
        try IssuePagingPayload.page([9]).write(to: f.base.file("page-project.json"))
        try f.clearCalls()

        let next = await (try f.base.engine()).tick(dispatching: false)

        #expect(next.problem == nil)
        #expect(next.triage.map(\.number) == [9])
        #expect(try f.calls() == ["page project"])
    }

    @Test(arguments: [false, true])
    func recentAllFactsSurviveRestartWithoutFullReread(factsDue: Bool) async throws {
        let f = try SavedReadsFixture.make()
        defer { f.base.remove() }
        let first = await (try f.base.engine()).tick(dispatching: false)
        try #require(first.problem == nil)
        let report = try #require(first.features[IssuePagingPayload.repo])
        try #require(report.problem == nil)
        #expect(Set(report.facts.issues.keys) == [402])
        #expect(Set(report.facts.pullRequests.keys) == [419, 428])
        var saved = try f.saved()
        let allFactsAt = try #require(saved.facts?.allFactsAt)
        #expect(Date.now.timeIntervalSince(allFactsAt) < Engine.allFactsEvery)
        if factsDue {
            saved.facts?.factsAt = .now.addingTimeInterval(-Engine.factsEvery - 60)
            try f.save(saved)
        }
        try f.clearCalls()

        let next = await (try f.base.engine()).tick(dispatching: false)

        #expect(next.problem == nil)
        let restored = try #require(next.features[IssuePagingPayload.repo])
        #expect(restored.problem == nil)
        #expect(restored.facts == report.facts)
        #expect(restored.standings == report.standings)
        #expect(try f.saved().facts?.allFactsAt == allFactsAt)
        if factsDue {
            #expect(try f.calls() == ["delta project", "numbers project", "facts project"])
            let query = try String(contentsOf: f.base.file("facts-project-arguments"), encoding: .utf8)
            #expect(query.contains("issueOrPullRequest(number: 402)"))
            #expect(!query.contains("issueOrPullRequest(number: 419)"))
            #expect(!query.contains("issueOrPullRequest(number: 428)"))
        } else {
            #expect(try f.calls() == ["delta project", "numbers project"])
        }
    }

    @Test func anotherSavedVersionIsIgnored() async throws {
        let f = try SavedReadsFixture.make()
        defer { f.base.remove() }
        try #require(await (try f.base.engine()).tick(dispatching: false).problem == nil)
        var saved = try f.saved()
        saved.version = SavedReads.version + 1
        try f.save(saved)
        try IssuePagingPayload.page([9]).write(to: f.base.file("page-project.json"))
        try f.clearCalls()

        let next = await (try f.base.engine()).tick(dispatching: false)

        #expect(next.problem == nil)
        #expect(next.triage.map(\.number) == [9])
        #expect(try f.calls() == ["page project", "facts project"])
        #expect(try f.saved().version == SavedReads.version)
        #expect(next.features[IssuePagingPayload.repo]?.problem == nil)
        #expect(Set(next.features[IssuePagingPayload.repo]?.facts.pullRequests.keys.map { $0 } ?? []) == [419, 428])
    }

    @Test func concurrentReposLandTheirListsInConfigOrder() async throws {
        let repos = ["synthetic/zeta", "synthetic/alpha"]
        let f = try SavedReadsFixture.make(repos: repos)
        defer { f.base.remove() }
        // Zeta's PR read waits until alpha reaches its features. A serial repo loop cannot
        // cross this barrier; no clock delay is needed to make the reads overlap.
        try #require(mkfifo(f.base.file("second-repo-read").path, 0o600) == 0)
        let snapshot = await (try f.base.engine()).tick(dispatching: false)

        #expect(snapshot.problem == nil)
        #expect(snapshot.unread.isEmpty)
        #expect(snapshot.me == "owner")
        #expect(snapshot.openPullRequests.map(\.repo) == repos)
        #expect(snapshot.openPullRequests.map(\.number) == [7, 8])
        #expect(snapshot.merged.map(\.repo) == repos)
        #expect(snapshot.merged.map(\.number) == [17, 18])
        #expect(Set(snapshot.triage.map(\.repo)) == Set(repos))
        #expect(Set(snapshot.features.keys) == Set(repos))
        #expect(Set(snapshot.flows.keys) == Set(repos))
        #expect(snapshot.defaultBranches == Dictionary(uniqueKeysWithValues: repos.map { ($0, "main") }))
        #expect(try f.calls().sorted() == ["facts alpha", "facts zeta", "page alpha", "page zeta"])
        for (index, repo) in repos.enumerated() {
            #expect(try f.saved(repo: repo).issues?.map(\.number) == [index + 1])
        }
    }
}

/// The existing paging fixture's real Engine/GitHubClient transport, with restart payloads.
/// Every repository environment is empty; gh is injected by executable path.
private struct SavedReadsFixture {
    let base: IssuePagingEngineFixture

    static func make(repos: [String] = [IssuePagingPayload.repo]) throws -> Self {
        let base = try IssuePagingEngineFixture.make()
        let f = Self(base: base)
        do {
            try base.rateLimit(core: 5000, graphql: 4900, coreReset: 1_700_000_000, graphqlReset: 1_700_000_000)
            var config = try BtonConfig.loadOrCreate(home: base.home)
            config.repos = repos.map {
                var repo = WatchedRepo(slug: $0, path: nil, environment: [:])
                repo.startMoves = false
                return repo
            }
            config.rateLimitFloor = 0
            config.codeGraphs = false
            try config.save(to: base.home.configURL)
            try FeatureAcceptanceData.specExample.write(to: base.file("features.json"), atomically: true, encoding: .utf8)
            for (index, repo) in repos.enumerated() {
                let name = String(repo.split(separator: "/").last!)
                try IssuePagingPayload.page([index + 1]).write(to: base.file("page-\(name).json"))
                try IssuePagingPayload.page([]).write(to: base.file("delta-\(name).json"))
                try JSONSerialization.data(withJSONObject: ["data": ["repository": ["issues": [
                    "nodes": [["number": index + 1]], "pageInfo": ["hasNextPage": false, "endCursor": NSNull()]
                ]]]]).write(to: base.file("numbers-\(name).json"))
                // Same PR shape and past dates as StartMovesFixture, with a distinct number per repo.
                let prs = """
                {"data":{"viewer":{"login":"owner"},"repository":{"defaultBranchRef":{"name":"main"},
                "pullRequests":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
                {"number":\(index + 7),"title":"Synthetic","url":"https://example.invalid/pr/\(index + 7)",
                "isDraft":false,"headRefOid":"abcdef01","headRefName":"feature","baseRefName":"main",
                "body":"","updatedAt":"2026-10-19T12:00:00Z","mergeable":"MERGEABLE","authorAssociation":"OWNER",
                "author":{"login":"owner"},"labels":{"nodes":[]},"assignees":{"nodes":[]},"comments":{"nodes":[]}}]}}}}
                """
                try Data(prs.utf8).write(to: base.file("prs-\(name).json"))
                let merged = """
                [{"number":\(index + 17),"title":"Merged","author":{"login":"owner"},
                "url":"https://example.invalid/pr/\(index + 17)","mergedAt":"2026-10-19T12:00:00Z",
                "headRefName":"merged-feature","headRefOid":"abcdef02"}]
                """
                try Data(merged.utf8).write(to: base.file("merged-\(name).json"))
            }
            let facts = #"""
            {"data":{"repository":{
              "n402":{"__typename":"Issue","number":402,"state":"OPEN","createdAt":"2026-10-01T10:00:00Z",
                "labels":{"nodes":[{"name":"stage:ready"}]},"timelineItems":{"nodes":[]}},
              "n419":{"__typename":"PullRequest","number":419,"state":"MERGED","createdAt":"2026-10-09T10:00:00Z",
                "mergedAt":"2026-10-19T12:00:00Z","baseRefName":"main","mergeCommit":{"oid":"abcdef02"}},
              "n428":{"__typename":"PullRequest","number":428,"state":"MERGED","createdAt":"2026-10-10T10:00:00Z",
                "mergedAt":"2026-10-19T12:00:00Z","baseRefName":"main","mergeCommit":{"oid":"abcdef02"}}
            }}}
            """#
            try Data(facts.utf8).write(to: base.file("facts.json"))
            // A partial response contains only the requested unsettled issue, so a lost saved
            // fact cannot be accidentally restored by an over-generous fixture response.
            let full = try #require(JSONSerialization.jsonObject(with: Data(facts.utf8)) as? [String: Any])
            let data = try #require(full["data"] as? [String: Any])
            let repository = try #require(data["repository"] as? [String: Any])
            let issue = try #require(repository["n402"])
            try JSONSerialization.data(withJSONObject: ["data": ["repository": ["n402": issue]]])
                .write(to: base.file("partial-facts.json"))
            let script = #"""
            #!/bin/sh
            set -eu
            cd "${0%/*}"
            name=
            for argument in "$@"; do
              case "$argument" in
                name=*) name=${argument#name=} ;;
                synthetic/*) name=${argument#synthetic/} ;;
                repos/synthetic/*/contents/*) name=${argument#repos/synthetic/}; name=${name%%/*} ;;
              esac
            done
            if [ "$1" = pr ] && [ "$2" = list ]; then cat "merged-$name.json"; exit 0; fi
            # A PR's changed files, read beside its list: none here, and not a call under test.
            case "$*" in *'/pulls/'*'/files'*) exit 0 ;; esac
            case "$2" in
              repos/*/contents/.bton/features.json)
                if [ "$name" = alpha ] && [ -p second-repo-read ]; then printf 'ready\n' > second-repo-read; fi
                cat features.json; exit 0 ;;
            esac
            if [ "$1" = api ] && [ "$2" = graphql ]; then
              case "$*" in
                *issueOrPullRequest*)
                  printf 'facts %s\n' "$name" >> calls
                  printf '%s\n' "$@" > "facts-$name-arguments"
                  case "$*" in
                    *'issueOrPullRequest(number: 419)'*) cat facts.json ;;
                    *) cat partial-facts.json ;;
                  esac
                  exit 0 ;;
                *'filterBy: {since:'*)
                  printf 'delta %s\n' "$name" >> calls
                  printf '%s\n' "$@" > "delta-$name-arguments"
                  cat "delta-$name.json"; exit 0 ;;
                *'nodes { number }'*)
                  printf 'numbers %s\n' "$name" >> calls
                  cat "numbers-$name.json"; exit 0 ;;
                *'firstPage=true'*)
                  printf 'page %s\n' "$name" >> calls
                  cat "page-$name.json"; exit 0 ;;
                *'pullRequests('*)
                  if [ "$name" = zeta ] && [ -p second-repo-read ]; then read reply < second-repo-read; fi
                  cat "prs-$name.json"; exit 0 ;;
              esac
            fi
            case "$2" in
              repos/*/contents/.bton/flow.json) echo 'HTTP 404' >&2; exit 1 ;;
            esac
            printf 'unexpected %s\n' "$*" >> calls
            echo 'unexpected gh request' >&2
            exit 2
            """#
            try script.write(to: base.file("gh"), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base.file("gh").path)
            try f.clearCalls()
            return f
        } catch { base.remove(); throw error }
    }

    func saved(repo: String = IssuePagingPayload.repo) throws -> SavedReads {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SavedReads.self, from: Data(contentsOf: SavedReads.url(slug: repo, home: base.home)))
    }

    func save(_ saved: SavedReads) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(saved).write(to: SavedReads.url(slug: IssuePagingPayload.repo, home: base.home), options: .atomic)
    }

    func clearCalls() throws { try Data().write(to: base.file("calls")) }

    func calls() throws -> [String] {
        try String(contentsOf: base.file("calls"), encoding: .utf8).split(separator: "\n").map(String.init)
    }
}
