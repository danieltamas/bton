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
                                                  tip: Self.tip, now: Self.now)
            #expect(reason == "base moved to \(Self.tip.prefix(8))")
        }
    }

    @Test func rebuildCauseOrder() {
        let old = Self.now.addingTimeInterval(-3600)
        // Behavior change: memory newer than the graph is no cause; the index reads it each sync.
        let cases: [(CodeGraph.Marker?, Bool, String?)] = [
            (nil, false, "no graph"),
            (Self.marker(shape: nil, age: 60), false, "no graph"),
            (Self.marker(Self.tip, shape: nil, age: 60), true, "graph shape"),
            (Self.marker(Self.tip, shape: CodeGraph.shape + 1, age: 60), true, "graph shape"),
            (Self.marker(Self.tip, age: 60, memoryAt: old), true, nil),
            (Self.marker(Self.tip, age: 60, fullAge: nil), true, "a full build is due"),
            (Self.marker(Self.tip, age: 60, fullAge: CodeGraphBuilder.fullRebuildInterval), true, "a full build is due"),
            (Self.marker(Self.tip, age: 60, fullAge: CodeGraphBuilder.fullRebuildInterval - 60), true, nil)
        ]
        for (marker, built, expected) in cases {
            let reason = GraphMemory.rebuildReason(marker: marker, built: built, tip: Self.tip, now: Self.now)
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
