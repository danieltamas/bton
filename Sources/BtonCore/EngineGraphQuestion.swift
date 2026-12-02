import Foundation

extension Engine {
    /// What Bton asks the code graph for a job before its agent starts: a PR's title, with its
    /// text and changed paths; an issue's title and text, as this sync read it; a New issue turn's
    /// conversation. Nil for a job with nothing to ask (a schedule, the registry job, a merge).
    func graphQuestion(for candidate: DispatchCandidate) -> GraphSearch.Question? {
        guard candidate.agent != nil else { return nil }
        if let pr = candidate.pr {
            return .init(text: pr.title, context: ([pr.body] + pr.changedFiles).joined(separator: " "))
        }
        if let number = candidate.issue,
           let issue = openIssues[candidate.key.repo.lowercased()]?.first(where: { $0.number == number }) {
            return .init(text: issue.title, context: issue.body)
        }
        if candidate.key.move == NewIssues.move,
           let request = composeRequests.first(where: { $0.key == candidate.key }) {
            let text = request.conversation.trimmingCharacters(in: .whitespacesAndNewlines)
            return .init(text: String(text.prefix(300)), context: String(text.dropFirst(300)))
        }
        return nil
    }
}
