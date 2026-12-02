import Foundation

/// What a repo's reads know, kept on disk so a launch starts where the last run stopped: without
/// it the first sync after every update, preview or restart read everything again (kazu: issues
/// 31 s, facts 74 s, a 164-234 s first sync on 2026-12-02, against 30-70 s for the next ones).
/// Every rule that decides a full read (`fullIssueReadEvery`, `allFactsEvery`, `factsEvery`)
/// works on the saved dates, so a file that is too old leads to a full read, as a first launch does.
struct SavedReads: Codable {
    /// Raised when a saved field changes meaning: a file of another version is not read.
    static let version = 1

    struct IssueRead: Codable {
        var at: Date
        var complete: Bool
        var pages: Int
    }

    struct Facts: Codable {
        var registryHash: String
        var facts: FeatureFacts
        var factsAt: Date?
        var allFactsAt: Date?
    }

    var version = Self.version
    /// The slug as the config spelled it: a file saved under another spelling is not read, since
    /// the lists match repos by exact spelling and its issues would not show.
    var slug = ""
    var issues: [OpenIssue]?
    var wholeReads: [Int: Engine.WholeRead]?
    var fullIssueRead: IssueRead?
    var issueDeltaFrom: Date?
    var facts: Facts?
    /// The stale notices this Mac posted, still open: without them the first sync after a launch
    /// claimed a lease and read every comment of each stale item to find its notice (kazu 9.4-10 s).
    var noticed: [String]?

    /// `~/.bton/reads/<owner>__<repo>.json`.
    static func url(slug: String, home: BtonHome) -> URL {
        home.url.appendingPathComponent("reads", isDirectory: true)
            .appendingPathComponent(slug.lowercased().replacingOccurrences(of: "/", with: "__") + ".json")
    }
}

extension Engine {
    /// Once per launch, before the first read: each configured repo's saved state, where there is
    /// one of this version. A file that cannot be read is ignored; that repo reads in full.
    func loadSavedReads(slugs: [String]) {
        guard !savedReadsLoaded else { return }
        savedReadsLoaded = true
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for configured in slugs {
            let slug = configured.lowercased()
            guard let data = try? Data(contentsOf: SavedReads.url(slug: slug, home: home)),
                  let saved = try? decoder.decode(SavedReads.self, from: data), saved.version == SavedReads.version,
                  saved.slug == configured else { continue }
            if let issues = saved.issues { openIssues[slug] = issues }
            if let reads = saved.wholeReads { wholeReads[slug] = reads }
            if let read = saved.fullIssueRead { fullIssueReads[slug] = (read.at, read.complete, read.pages) }
            if let from = saved.issueDeltaFrom { issueDeltaFrom[slug] = from }
            noticed.formUnion(saved.noticed ?? [])
            if let facts = saved.facts {
                var state = featureStates[slug] ?? FeatureState()
                state.registryHash = facts.registryHash
                state.facts = facts.facts
                state.factsAt = facts.factsAt
                state.allFactsAt = facts.allFactsAt
                featureStates[slug] = state
            }
        }
    }

    /// After a repo's reads: what they know now, written whole and atomically. A write that fails
    /// costs only the next launch's full read.
    func saveReads(slug configured: String) {
        let slug = configured.lowercased()
        var saved = SavedReads()
        saved.slug = configured
        saved.issues = openIssues[slug]
        saved.wholeReads = wholeReads[slug]
        saved.fullIssueRead = fullIssueReads[slug].map { .init(at: $0.at, complete: $0.complete, pages: $0.pages) }
        saved.issueDeltaFrom = issueDeltaFrom[slug]
        // A notice key starts "<repo>#<number> ": only those of items still open are kept.
        let open = Set((openIssues[slug] ?? []).map(\.number) + (lastReads[slug]?.pullRequests ?? []).map(\.number))
        saved.noticed = noticed.filter { key in
            guard key.lowercased().hasPrefix(slug + "#"),
                  let number = Int(key.dropFirst(slug.count + 1).prefix { $0.isNumber }) else { return false }
            return open.contains(number)
        }.sorted()
        saved.facts = featureStates[slug].map {
            .init(registryHash: $0.registryHash, facts: $0.facts, factsAt: $0.factsAt, allFactsAt: $0.allFactsAt)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let url = SavedReads.url(slug: slug, home: home)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try encoder.encode(saved).write(to: url, options: [.atomic])
        } catch {
            log("\(slug): reads not saved: \(error.localizedDescription)")
        }
    }
}
