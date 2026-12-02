import Foundation

/// Where a sync's time went, step by step, said in one log line when the sync ends: a sync that
/// takes minutes holds every sent New issue turn until it ends, so its slow step must be visible.
struct SyncTiming {
    /// A sync this long or longer is logged.
    static let slow: TimeInterval = 20

    private var steps: [(name: String, seconds: TimeInterval)] = []
    private let started = Date.now
    private var mark = Date.now

    var total: TimeInterval { Date.now.timeIntervalSince(started) }

    /// The time since the last mark goes to `step`; a step named twice adds up.
    mutating func lap(_ step: String) {
        let now = Date.now
        add(step, now.timeIntervalSince(mark))
        mark = now
    }

    /// Time measured elsewhere (inside a step), kept beside the laps without moving the mark.
    mutating func add(_ step: String, _ seconds: TimeInterval) {
        if let index = steps.firstIndex(where: { $0.name == step }) { steps[index].seconds += seconds } else { steps.append((step, seconds)) }
    }

    /// "sync 126s: kazu issues 24s, kazu features 88s, ...": steps under half a second are left out.
    func line(_ kind: String) -> String {
        let shown = steps.filter { $0.seconds >= 0.5 }.map { "\($0.name) \(Self.format($0.seconds))" }
        return "\(kind) \(Self.format(Date.now.timeIntervalSince(started)))" + (shown.isEmpty ? "" : ": " + shown.joined(separator: ", "))
    }

    private static func format(_ seconds: TimeInterval) -> String {
        seconds < 10 ? String(format: "%.1fs", seconds) : "\(Int(seconds.rounded()))s"
    }
}
