import Foundation

extension Engine {
    /// What one sync read of one repo: its flow even when a later read failed, and everything
    /// else only when the whole repo was read (a half-read repo counts as unread).
    struct RepoOutcome: Sendable {
        let repo: WatchedRepo
        var status: FlowStatus?
        /// Kept when a later read fails, as the loop that read one repo at a time kept it.
        var viewer: String?
        var read: RepoRead?
        var flakes: [Flake] = []
        var features: FeatureReport?
        var failure: String?
    }

    /// Every configured repo read at once: each waits on GitHub, not on the others (kazu then
    /// demoanaf.ro one after the other cost 10-15 s a sync, 2026-12-02). The outcomes come back
    /// in the config's order, so the lists are the same as a read one by one.
    func readRepos(_ repos: [WatchedRepo]) async -> [RepoOutcome] {
        await withTaskGroup(of: (Int, RepoOutcome).self) { group in
            for (index, repo) in repos.enumerated() {
                group.addTask { (index, await self.readRepo(repo)) }
            }
            var outcomes: [(Int, RepoOutcome)] = []
            for await outcome in group { outcomes.append(outcome) }
            return outcomes.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func readRepo(_ repo: WatchedRepo) async -> RepoOutcome {
        let name = repo.slug.split(separator: "/").last.map(String.init) ?? repo.slug
        var outcome = RepoOutcome(repo: repo)
        var mark = Date.now
        // Each step's own time: the repos run side by side, so a lap of the whole sync would mix them.
        func step(_ label: String) {
            timing.add("\(name) \(label)", Date.now.timeIntervalSince(mark))
            mark = .now
        }
        do {
            let status = Flow.load(try await github.flowFile(repo: repo.slug, branch: repo.branch))
            outcome.status = status
            // Taken before the read: a check read is never dated later than it was made.
            let checksAsOf = Date.now
            let read = try await github.openPullRequests(repo: repo.slug, clone: repo.clone)
            outcome.viewer = read.viewer
            let pullRequests = read.pullRequests.map { FlowEngine.judged($0, flow: status.flow) }
            let merged = try await github.mergedPullRequests(repo: repo.slug)
            noteWaits(pullRequests)
            noteComments(pullRequests)
            if let flow = status.flow { noteUncountedApprovals(pullRequests, flow: flow) }
            let kept = RepoRead(repo: repo, status: status, viewer: read.viewer, defaultBranch: read.defaultBranch,
                                pullRequests: pullRequests, merged: merged, at: .now, checksAsOf: checksAsOf)
            outcome.read = kept
            lastReads[repo.slug.lowercased()] = kept
            outcome.flakes = await recordFlakes(pullRequests, repo: repo.slug, label: repo.labelsFlakes(me: read.viewer))
            step("prs")
            // A flow with issue moves is about the issues nobody looked at, which are the
            // oldest: every page is read, not the newest one.
            if repo.worksIssues(me: read.viewer), status.flow?.issues?.isEmpty == false { issuePages[repo.slug.lowercased()] = Self.issuePageCap }
            await readIssues(repo.slug)
            step("issues")
            outcome.features = await readFeatures(repo: repo, flow: status.flow, defaultBranch: read.defaultBranch,
                                                  viewer: read.viewer, merged: merged, pullRequests: pullRequests)
            saveReads(slug: repo.slug)
            step("features")
        } catch {
            outcome.read = nil
            outcome.failure = "\(repo.slug): \(error.localizedDescription)"
            step("failed")
        }
        return outcome
    }
}
