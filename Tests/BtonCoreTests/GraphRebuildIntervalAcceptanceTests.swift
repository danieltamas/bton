@testable import BtonCore
import Foundation
import Testing

struct GraphRebuildIntervalAcceptanceTests {
    private static let now = Date(timeIntervalSince1970: 1_793_365_500)
    private static let tip = "abcdef0123456789"

    private static func marker(_ commit: String = "other", shape: Int? = CodeGraph.shape, age: TimeInterval,
                               memoryAt: Date? = nil, fullAge: TimeInterval? = 60) -> CodeGraph.Marker {
        .init(commit: commit, at: now.addingTimeInterval(-age), shape: shape, memoryAt: memoryAt,
              fullAt: fullAge.map { now.addingTimeInterval(-$0) })
    }

    @Test func movedBaseUpdatesAtOnce() {
        for age: TimeInterval in [0, 60, 5 * 60, 60 * 60] {
            let reason = GraphMemory.rebuildReason(marker: Self.marker(age: age), built: true,
                                                  tip: Self.tip, memory: nil, now: Self.now)
            #expect(reason == "base moved to \(Self.tip.prefix(8))")
        }
    }

    @Test func rebuildCauseOrder() {
        let old = Self.now.addingTimeInterval(-3600)
        let memory = GraphMemory.State(updatedAt: Self.now, issues: 1, pullRequests: 0)
        let cases: [(CodeGraph.Marker?, Bool, GraphMemory.State?, String?)] = [
            (nil, false, nil, "no graph"),
            (Self.marker(shape: nil, age: 60), false, memory, "no graph"),
            (Self.marker(Self.tip, shape: nil, age: 60), true, nil, "graph shape"),
            (Self.marker(Self.tip, shape: CodeGraph.shape + 1, age: 60), true, nil, "graph shape"),
            (Self.marker(Self.tip, age: 60, memoryAt: old), true, memory, "memory newer than the graph"),
            (Self.marker(Self.tip, age: 60, memoryAt: Self.now), true, memory, nil),
            (Self.marker(Self.tip, age: 60, fullAge: nil), true, nil, "a full build is due"),
            (Self.marker(Self.tip, age: 60, fullAge: CodeGraphBuilder.fullRebuildInterval), true, nil, "a full build is due"),
            (Self.marker(Self.tip, age: 60, fullAge: CodeGraphBuilder.fullRebuildInterval - 60), true, nil, nil)
        ]
        for (marker, built, memory, expected) in cases {
            let reason = GraphMemory.rebuildReason(marker: marker, built: built, tip: Self.tip, memory: memory, now: Self.now)
            if expected == "graph shape" { #expect(reason?.hasPrefix("graph shape") == true) }
            else { #expect(reason == expected) }
        }
    }

    @Test func fullBuildOnlyWithoutAGraphOnANewShapeOrOnceADay() {
        #expect(CodeGraphBuilder.fullRebuildInterval == 24 * 60 * 60)
        #expect(CodeGraph.needsFullBuild(nil, now: Self.now))
        #expect(CodeGraph.needsFullBuild(Self.marker(shape: CodeGraph.shape + 1, age: 60), now: Self.now))
        #expect(CodeGraph.needsFullBuild(Self.marker(age: 60, fullAge: nil), now: Self.now))
        #expect(CodeGraph.needsFullBuild(Self.marker(age: 60, fullAge: CodeGraphBuilder.fullRebuildInterval), now: Self.now))
        #expect(!CodeGraph.needsFullBuild(Self.marker(age: 60, fullAge: 60 * 60), now: Self.now))
        #expect(CodeGraphBuilder.script(full: true).contains("_rebuild_code(Path('.'))"))
        #expect(CodeGraphBuilder.script(full: false).contains("_rebuild_code(Path('.'), incremental=True)"))
    }
}
