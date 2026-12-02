@testable import BtonCore
import Darwin
import Foundation
import Testing

@Suite(ProcessBound(), .serialized)
struct TurnBesideSyncAcceptanceTests {
    @Test(arguments: [false, true])
    func aTurnStartsOnceWhileAFullSyncIsStillReading(sentBeforeSync: Bool) async throws {
        let f = try await StartMovesFixture.make(startMoves: false, flow: false)
        defer { f.remove() }
        let log = MoveLog()
        let gate = try TurnSyncReadGate(root: f.root)
        defer { gate.close() }
        var config = try BtonConfig.loadOrCreate(home: f.home)
        config.rateLimitFloor = 0
        config.codeGraphs = false
        // Repo environments stay empty: lease routing belongs to the fixture's local Git config.
        config.repos[0].environment = [:]
        let agent = f.root.appendingPathComponent("claude")
        try "#!/bin/sh\nexit 0\n".write(to: agent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agent.path)
        config.agents["claude"] = AgentTemplate(argv: [agent.path, "-p", "{prompt}"])
        try config.save(to: f.home.configURL)
        try IssuePagingPayload.page([1]).write(to: f.root.appendingPathComponent("issues.json"))
        let gh = f.root.appendingPathComponent("gh")
        let original = try String(contentsOf: gh, encoding: .utf8)
        let reads = #"""
        if [ "$1" = pr ] && [ "$2" = list ] && [ -f hold-sync ]; then
          rm hold-sync
          printf 'reading\n' > sync-arrived
          read reply < sync-resume
        fi
        if [ "$1" = api ] && [ "$2" = graphql ]; then
          case "$*" in *'issues('*) cat issues.json; exit 0 ;; esac
        fi
        """#
        try original.replacingOccurrences(of: "case \"$2\" in", with: reads + "\ncase \"$2\" in")
            .write(to: gh, atomically: true, encoding: .utf8)
        let engine = try f.engine(log: log.append)
        let initial = await engine.tick(dispatching: false)
        #expect(initial.problem == nil)
        #expect(initial.triage.map(\.number) == [1])
        let request = NewIssues.Request(id: "123456789", repo: f.repo, turn: 1,
                                       conversation: "## Owner\n\nExport invoices as CSV")
        let pick = "\(f.repo)#\(request.key.item)"
        if sentBeforeSync { await engine.requestCompose(request) }
        try Data().write(to: f.root.appendingPathComponent("hold-sync"))
        let full = Task { await engine.tick() }
        defer { full.cancel() }
        // The gh process cannot return its read until this continuation is resumed below.
        await gate.waitUntilBlocked()
        if !sentBeforeSync { await engine.requestCompose(request) }
        await engine.runNext(repo: f.repo, item: request.key.item, pressed: true)
        let quick = await engine.composeTick()
        #expect(quick != nil)
        #expect(quick?.problem == nil)
        #expect(quick?.jobs.filter { $0.key == request.key }.count == 1)
        #expect(quick?.next.contains(pick) == false)
        #expect(quick?.waiting[pick] == nil)
        #expect(await gate.isBlocked)
        await gate.resume()
        let finished = await full.value
        #expect(finished.problem == nil)
        #expect(finished.jobs.filter { $0.key == request.key }.count == 1)
        #expect(!finished.next.contains(pick))
        #expect(finished.waiting[pick] == nil)
        #expect(log.all.filter { $0.contains(request.key.description) && $0.contains("started job") }.count == 1)
        #expect(!log.all.contains { $0.contains(pick) && $0.contains("not started") })
        // Finish the local fake job before deleting the isolated lease store.
        try await f.waitForJobs()
    }

    @Test func aDevelopMergeDatesToItsFirstReleaseAndAFirstParentDatesItself() async throws {
        let f = try await FeatureHistoryFixture.make()
        defer { f.remove() }
        let read = await f.read()
        #expect(read.problem == nil)
        #expect(read.releasedAt[f.m1] == f.date(19))
        #expect(read.releasedAt[f.r1] == f.date(19))
        #expect(read.releasedAt[f.m2] == nil)
        // A later release must not redate work already released on October 19.
        try await FeatureHistoryFixture.git(["checkout", "main"], in: f.clone)
        try await FeatureHistoryFixture.git(["merge", "--no-ff", "develop", "-m", "Second release"], in: f.clone, day: 25)
        let second = try await FeatureHistoryFixture.git(["rev-parse", "HEAD"], in: f.clone)
        try await FeatureHistoryFixture.git(["update-ref", "refs/remotes/origin/main", second], in: f.clone)
        let released = await FeatureGit.read(clone: f.clone, base: "develop", to: "main", commits: [f.m1, f.r1, f.m2, second])
        #expect(released.problem == nil)
        #expect(released.releasedAt[f.m1] == f.date(19))
        #expect(released.releasedAt[f.r1] == f.date(19))
        #expect(released.releasedAt[f.m2] == f.date(25))
        #expect(released.releasedAt[second] == f.date(25))
    }

    @Test func unsettledIncludesOpenReopenedAndUnknownNumbersOnly() throws {
        let past = Date(timeIntervalSince1970: 1_700_000_000)
        var known = FeatureFacts()
        known.issues[1] = .init(number: 1, open: true, createdAt: past, labels: [], labeledAt: [:])
        known.issues[2] = .init(number: 2, open: false, createdAt: past, labels: [], labeledAt: [:])
        known.issues[3] = .init(number: 3, open: false, createdAt: past, labels: [], labeledAt: [:])
        for (number, state) in [(4, "OPEN"), (5, "MERGED"), (6, "CLOSED"), (7, "CLOSED")] {
            known.pullRequests[number] = .init(number: number, state: state, createdAt: past,
                mergedAt: state == "MERGED" ? past : nil, mergeCommit: nil, baseRef: "main")
        }
        // NOT_FOUND is unknown, not a permanently settled number.
        let missing = try FeatureFacts.decode(Data(#"{"data":{"repository":{"n9":null}},"errors":[{"type":"NOT_FOUND","message":"No such number"}]}"#.utf8))
        known.merge(missing)
        #expect(FeatureFacts.unsettled(Array(1...9), known: known,
                                      openIssues: [1, 3], openPullRequests: [4, 7]) == [1, 3, 4, 7, 8, 9])
    }
}

/// GitHubClient accepts an executable, so two local FIFOs bridge gh to a Swift continuation.
/// The test controls the read's completion, without sleeps or production test hooks.
private final class TurnSyncReadGate: Sendable {
    private let arrived: FileHandle
    private let reply: FileHandle
    private let suspension = Suspension()
    private let bridge: Task<Void, Never>

    init(root: URL) throws {
        func pipe(_ name: String) throws -> FileHandle {
            let path = root.appendingPathComponent(name).path
            guard mkfifo(path, 0o600) == 0 else { throw POSIXError(.EIO) }
            let fd = open(path, O_RDWR)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        let arrived = try pipe("sync-arrived"), reply = try pipe("sync-resume")
        self.arrived = arrived
        self.reply = reply
        let suspension = self.suspension
        bridge = Task {
            await withCheckedContinuation { (read: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    _ = try? arrived.read(upToCount: 1)
                    read.resume()
                }
            }
            await suspension.hold()
            try? reply.write(contentsOf: Data("continue\n".utf8))
        }
    }

    var isBlocked: Bool { get async { await suspension.blocked } }
    func waitUntilBlocked() async { await suspension.wait() }
    func resume() async { await suspension.resume(); await bridge.value }
    func close() {
        // Also unblock cleanup if an assertion throws before the normal hand-off.
        try? arrived.write(contentsOf: Data("cancel\n".utf8))
        let suspension = suspension
        Task { await suspension.resume() }
    }

    private actor Suspension {
        var blocked = false
        private var released = false
        private var held: CheckedContinuation<Void, Never>?
        private var observers: [CheckedContinuation<Void, Never>] = []

        func hold() async {
            guard !released else { return }
            await withCheckedContinuation { held = $0; blocked = true
                observers.forEach { $0.resume() }; observers.removeAll()
            }
        }
        func wait() async {
            if !blocked { await withCheckedContinuation { observers.append($0) } }
        }
        func resume() {
            released = true
            blocked = false
            held?.resume()
            held = nil
        }
    }
}
