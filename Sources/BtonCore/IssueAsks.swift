import Foundation

/// An open issue as one sync reads it: enough to find a question put to the owner.
public struct OpenIssue: Codable, Hashable, Sendable {
    public let repo: String
    public let number: Int
    public let title: String
    public let url: URL
    public let createdAt: Date
    /// nil for a deleted account.
    public let author: String?
    public let authorAssociation: String
    public let body: String
    /// Oldest first, the last 20.
    public let comments: [IssueComment]
    public let labels: [String]
    /// Logins of whoever has taken the issue.
    public let assignees: [String]
    /// When the issue was last assigned, unassigned, labeled or unlabeled; nil when never, or on a
    /// read that did not ask. With the latest person's comment, it is when the issue's state began.
    public let stateChangedAt: Date?
    /// The last label additions and removals, oldest first; empty on a read that did not ask.
    /// Read through a page of 50, these and `stateChangedAt` can be cut to the oldest few.
    public let labelEvents: [LabelEvent]
    /// GitHub's last change to the issue (a label, an assignment, a comment, an edit): a whole
    /// read stands for the timeline while this is the same. nil on a read that did not ask.
    public let updatedAt: Date?

    public init(repo: String, number: Int, title: String, url: URL, createdAt: Date, author: String?,
                authorAssociation: String, body: String, comments: [IssueComment], labels: [String] = [],
                assignees: [String] = [], stateChangedAt: Date? = nil, labelEvents: [LabelEvent] = [], updatedAt: Date? = nil) {
        self.labels = labels
        self.assignees = assignees
        self.stateChangedAt = stateChangedAt
        self.labelEvents = labelEvents
        self.updatedAt = updatedAt
        self.repo = repo
        self.number = number
        self.title = title
        self.url = url
        self.createdAt = createdAt
        self.author = author
        self.authorAssociation = authorAssociation
        self.body = body
        self.comments = comments
    }

    /// The same issue with its comments read again, all of them.
    public func with(comments: [IssueComment]) -> OpenIssue {
        OpenIssue(repo: repo, number: number, title: title, url: url, createdAt: createdAt, author: author,
                  authorAssociation: authorAssociation, body: body, comments: comments.sorted { $0.createdAt < $1.createdAt },
                  labels: labels, assignees: assignees, stateChangedAt: stateChangedAt, labelEvents: labelEvents, updatedAt: updatedAt)
    }

    /// The same issue after a label edit made here: the labels replaced, and when given, the
    /// assignees and the moment its state changed.
    public func with(labels: [String], assignees: [String]? = nil, stateChangedAt: Date? = nil) -> OpenIssue {
        OpenIssue(repo: repo, number: number, title: title, url: url, createdAt: createdAt, author: author,
                  authorAssociation: authorAssociation, body: body, comments: comments,
                  labels: labels, assignees: assignees ?? self.assignees, stateChangedAt: stateChangedAt ?? self.stateChangedAt,
                  labelEvents: labelEvents, updatedAt: updatedAt)
    }

    /// The same issue with what its timeline says taken from a whole read (`Engine.WholeRead`).
    public func with(stateChangedAt: Date?, labelEvents: [LabelEvent]) -> OpenIssue {
        OpenIssue(repo: repo, number: number, title: title, url: url, createdAt: createdAt, author: author,
                  authorAssociation: authorAssociation, body: body, comments: comments,
                  labels: labels, assignees: assignees, stateChangedAt: stateChangedAt, labelEvents: labelEvents, updatedAt: updatedAt)
    }
}

/// One page of a repo's open issues, with the cursor of the next.
public struct OpenIssues: Sendable {
    public let issues: [OpenIssue]
    /// The cursor after the last issue read of the main connection; nil on the last page.
    public var nextPage: String?
    /// The cursor after the first page's 100 issues to triage, when GitHub's search holds more.
    public var untriagedNext: String?

    public init(issues: [OpenIssue], nextPage: String? = nil, untriagedNext: String? = nil) {
        self.issues = issues
        self.nextPage = nextPage
        self.untriagedNext = untriagedNext
    }
}

/// One label put on or taken off an issue, from its timeline.
public struct LabelEvent: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case added, removed }
    public let kind: Kind
    public let label: String
    public let at: Date

    public init(kind: Kind, label: String, at: Date) {
        self.kind = kind
        self.label = label
        self.at = at
    }
}

public struct IssueComment: Codable, Hashable, Sendable {
    /// GitHub's databaseId, as text.
    public let id: String
    public let author: String?
    public let authorAssociation: String?
    public let body: String
    public let createdAt: Date
    public let url: URL?

    public init(id: String, author: String?, authorAssociation: String?, body: String, createdAt: Date, url: URL?) {
        self.id = id
        self.author = author
        self.authorAssociation = authorAssociation
        self.body = body
        self.createdAt = createdAt
        self.url = url
    }
}

/// A teammate's question to the owner on an issue, not answered yet.
public struct IssueAsk: Identifiable, Hashable, Sendable {
    public var id: String { "\(repo)#\(number)" }
    public let repo: String
    public let number: Int
    public let title: String
    /// The asking comment, or the issue when the body asks.
    public let url: URL
    public let asker: String
    public let askedAt: Date
    /// "body" when the issue's body is the ask.
    public let commentID: String
    /// Whether an agent may work on it: the issue's author has write access too, as for a PR.
    public let draftable: Bool
    /// The comment carries a `bton handoff` marker for me: an agent or a teammate sent it on purpose.
    public let handoff: Bool
    /// The whole conversation the ask sits in, for reading while the reply is edited: the issue
    /// body first (id "body"), then its comments oldest first, the asking one at `commentID`.
    public let thread: [IssueComment]
    /// The ids of the Decisions table's rows open for me (`D-3`), when the table is the ask and no
    /// comment mentions me; `commentID` is then the rows' revision.
    public let rows: [String]

    public init(repo: String, number: Int, title: String, url: URL, asker: String, askedAt: Date, commentID: String,
                draftable: Bool = true, handoff: Bool = false, thread: [IssueComment] = [], rows: [String] = []) {
        self.handoff = handoff
        self.thread = thread
        self.rows = rows
        self.repo = repo
        self.number = number
        self.title = title
        self.url = url
        self.asker = asker
        self.askedAt = askedAt
        self.commentID = commentID
        self.draftable = draftable
    }
}

/// Which open issues ask the owner something. Only the mention is looked for; the text itself
/// never reaches a prompt or an argv.
public enum IssueAsks {
    public static func mentions(_ text: String, login: String) -> Bool {
        guard !login.isEmpty else { return false }
        // Fences first (closed by a run at least as long, or the end), then spans: a span closes
        // on a run of exactly as many backticks, within its paragraph.
        // GitHub keeps the CRLF a browser sends; "\r\n" is one Character, never "\n".
        let text = text.replacingOccurrences(of: "\r\n", with: "\n")
        let prose = replacing(#"(?m)^ {0,3}(`{3,})[^\n]*\n?[\s\S]*?(?:^ {0,3}\1`*[ \t]*$|\z)"#, in: text)
        let escaped = NSRegularExpression.escapedPattern(for: login)
        return matches("(?i)(?<![A-Za-z0-9_/-])@\(escaped)(?![A-Za-z0-9_-])", in: withoutCodeSpans(prose))
    }

    /// CommonMark's code spans blanked out: a run of backticks opens one, closed by the next run
    /// of exactly as many within the paragraph. Outside a span a backslash escapes the next
    /// character; inside one it is literal.
    static func withoutCodeSpans(_ text: String) -> String {
        let characters = Array(text)
        var result = ""
        var index = 0
        func run(at start: Int) -> Int {
            var end = start
            while end < characters.count, characters[end] == "`" { end += 1 }
            return end - start
        }
        func blankLine(after newline: Int) -> Bool {
            var next = newline + 1
            while next < characters.count, characters[next] == " " || characters[next] == "\t" { next += 1 }
            return next < characters.count && characters[next] == "\n"
        }
        while index < characters.count {
            let character = characters[index]
            if character == "\\", index + 1 < characters.count {
                result.append(character)
                result.append(characters[index + 1])
                index += 2
                continue
            }
            guard character == "`" else {
                result.append(character)
                index += 1
                continue
            }
            let length = run(at: index)
            var close = index + length
            var closed: Int?
            while close < characters.count {
                if characters[close] == "`" {
                    let other = run(at: close)
                    if other == length { closed = close + other; break }
                    close += other
                } else if characters[close] == "\n", blankLine(after: close) {
                    break
                } else {
                    close += 1
                }
            }
            if let closed {
                result.append(" ")
                index = closed
            } else {
                result.append(String(repeating: "`", count: length))
                index += length
            }
        }
        return result
    }

    /// Swift's `Regex` has no lookbehind, so these go through `NSRegularExpression`.
    private static func replacing(_ pattern: String, in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
    }

    private static func matches(_ pattern: String, in text: String) -> Bool {
        (try? NSRegularExpression(pattern: pattern))?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// A notice Bton posts on its own (a stale ping or escalation, a failed check): it mentions a
    /// person to tell them, not to ask them, and a Bton reading it is not asked anything. A
    /// hand-off or a triager's line keeps its question.
    static let noticeMarkers = ["stale-ping", "stale-escalate", "check-failed", IssueIntake.failedMarker, IssueIntake.heldMarker]

    public static func isNotice(_ body: String) -> Bool {
        BtonMarker.keys(in: body).contains { key in noticeMarkers.contains { key.hasPrefix($0) } }
    }

    /// The newest mention of me by someone with write access that I have not answered; with
    /// `table`, the body's Decisions rows open for me when no comment asks. The table ask stands
    /// until the rows are decided, whatever is commented: the row is where the process keeps it.
    public static func ask(in issue: OpenIssue, me: String, table: Flow.DecisionTable? = nil) -> IssueAsk? {
        let isMe = { (login: String?) in login?.caseInsensitiveCompare(me) == .orderedSame }
        let entries = [IssueComment(id: "body", author: issue.author, authorAssociation: issue.authorAssociation,
                                    body: issue.body, createdAt: issue.createdAt, url: nil)]
            + issue.comments.sorted { $0.createdAt < $1.createdAt }
        let draftable = FlowEngine.trustedAssociations.contains(issue.authorAssociation)
        let fromTable: IssueAsk? = table.flatMap { table in
            let rows = DecisionRows.open(in: issue.body, for: me, table: table)
            guard !rows.isEmpty else { return nil }
            return IssueAsk(repo: issue.repo, number: issue.number, title: issue.title, url: issue.url,
                            asker: issue.author ?? "ghost", askedAt: issue.createdAt, commentID: DecisionRows.revision(rows),
                            draftable: draftable, thread: entries, rows: rows.map(\.id))
        }
        guard let index = entries.lastIndex(where: { entry in
            guard let author = entry.author, !isMe(author),
                  entry.authorAssociation.map(FlowEngine.trustedAssociations.contains) == true,
                  !isNotice(entry.body) else { return false }
            return mentions(entry.body, login: me)
        }) else { return fromTable }
        // A notice my Bton posted after the question is not my answer to it.
        guard !entries[(index + 1)...].contains(where: { isMe($0.author) && !isNotice($0.body) }) else { return fromTable }
        let entry = entries[index]
        return IssueAsk(repo: issue.repo, number: issue.number, title: issue.title, url: entry.url ?? issue.url,
                        asker: entry.author ?? "ghost", askedAt: entry.createdAt, commentID: entry.id,
                        draftable: draftable, handoff: Handoff.isHandoff(entry.body, to: me), thread: entries)
    }

    public static func asks(_ issues: [OpenIssue], me: String, table: Flow.DecisionTable? = nil) -> [IssueAsk] {
        issues.compactMap { ask(in: $0, me: me, table: table) }.sorted { $0.askedAt > $1.askedAt }
    }
}

extension GitHubClient {
    /// One GraphQL query per page: 50 open issues updated last, each with its latest 20 comments,
    /// and on the first page apart from them the open issues at `stage:ready` or
    /// `stage:in-progress`, which a quiet repo's oldest ready issue would otherwise fall out of,
    /// and up to 100 open issues at no settled stage, the Triage tab's, however old (bton #3).
    /// `after` is the previous page's `nextPage`.
    public func openIssues(repo: String, after: String? = nil) async throws -> OpenIssues {
        let parts = repo.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return OpenIssues(issues: []) }
        // -f for the strings (a repo named "123" stays text); -F for the Boolean.
        var arguments = ["api", "graphql", "-f", "owner=\(parts[0])", "-f", "name=\(parts[1])",
                         "-F", "firstPage=\(after == nil)", "-f", "untriaged=\(Self.untriagedSearch(repo: repo))",
                         "-f", "query=\(Self.openIssuesQuery)"]
        if let after { arguments += ["-f", "after=\(after)"] }
        return try Self.decodeOpenIssues(try await gh(arguments), repo: repo)
    }

    /// The fields every issue read carries, on a connection or a single issue.
    static let issueFields = issueFields(events: 30)

    /// The issue read on its own is the whole read (`Engine.WholeRead`): GitHub's most events.
    static func issueFields(events: Int) -> String {
        """
            number title url createdAt updatedAt body authorAssociation
            author { login }
            labels(first: 100) { nodes { name } }
            assignees(first: 5) { nodes { login } }
            comments(last: 20) { nodes { databaseId author { login } authorAssociation body createdAt url } }
            timelineItems(last: \(events), itemTypes: [ASSIGNED_EVENT, UNASSIGNED_EVENT, LABELED_EVENT, UNLABELED_EVENT]) { nodes { __typename
              ... on AssignedEvent { createdAt } ... on UnassignedEvent { createdAt }
              ... on LabeledEvent { createdAt label { name } } ... on UnlabeledEvent { createdAt label { name } } } }
        """
    }

    static let openIssuesQuery = """
    fragment Fields on IssueConnection {
      nodes {
    \(issueFields)
      }
    }
    query($owner: String!, $name: String!, $after: String, $firstPage: Boolean!, $untriaged: String!) {
      repository(owner: $owner, name: $name) {
        issues(states: OPEN, first: 50, after: $after, orderBy: {field: UPDATED_AT, direction: DESC}) { pageInfo { hasNextPage endCursor } ...Fields }
        ready: issues(states: OPEN, labels: ["stage:ready"], first: 50, orderBy: {field: UPDATED_AT, direction: DESC}) @include(if: $firstPage) { ...Fields }
        inProgress: issues(states: OPEN, labels: ["stage:in-progress"], first: 50, orderBy: {field: UPDATED_AT, direction: DESC}) @include(if: $firstPage) { ...Fields }
      }
      untriaged: search(type: ISSUE, query: $untriaged, first: 100) @include(if: $firstPage) { ...Untriaged }
    }
    \(untriagedFragment)
    """

    static let untriagedFragment = """
    fragment Untriaged on SearchResultItemConnection {
      pageInfo { hasNextPage endCursor }
      nodes { ... on Issue {
    \(issueFields)
      } }
    }
    """

    /// The issues to triage past the first page's 100, a search page each.
    static let untriagedQuery = """
    query($untriaged: String!, $after: String!) {
      untriaged: search(type: ISSUE, query: $untriaged, first: 100, after: $after) { ...Untriaged }
    }
    \(untriagedFragment)
    """

    /// The next 100 open issues at no settled stage after `after` (an `untriagedNext`).
    public func untriagedIssues(repo: String, after: String) async throws -> OpenIssues {
        let data = try await gh(["api", "graphql", "-f", "untriaged=\(Self.untriagedSearch(repo: repo))",
                                 "-f", "after=\(after)", "-f", "query=\(Self.untriagedQuery)"])
        let search = try Self.issueDecoder.decode(UntriagedResponse.self, from: data).data.untriaged
        return OpenIssues(issues: search.nodes.compactMap(\.row).map { Self.issue(from: $0, repo: repo) },
                          untriagedNext: search.pageInfo?.next)
    }

    /// The repo's issues GitHub changed since `since`, open and closed, every page: a sync whose
    /// last read had every open issue takes only these (1 s on kazu, against 25-60 s for all 171
    /// with their comments and events). A comment, a label or an assignee moves `updatedAt`.
    public func changedIssues(repo: String, since: Date) async throws -> (open: [OpenIssue], closed: Set<Int>) {
        let parts = repo.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return ([], []) }
        var open: [OpenIssue] = [], closed: Set<Int> = [], after: String?
        repeat {
            var arguments = ["api", "graphql", "-f", "owner=\(parts[0])", "-f", "name=\(parts[1])",
                             "-f", "since=\(ISO8601DateFormatter().string(from: since))", "-f", "query=\(Self.changedIssuesQuery)"]
            if let after { arguments += ["-f", "after=\(after)"] }
            let page = try Self.issueDecoder.decode(ChangedResponse.self, from: try await gh(arguments)).data.repository.issues
            for row in page.nodes {
                // A row without its state is not this query's answer: the caller reads everything instead.
                switch row.state {
                case "OPEN": open.append(Self.issue(from: row, repo: repo))
                case "CLOSED": closed.insert(row.number)
                default: throw Failure.ghFailed(status: 0, stderr: "issue #\(row.number) came back without its state")
                }
            }
            after = page.pageInfo?.next
        } while after != nil
        return (open, closed)
    }

    /// Every open issue's number, 100 a page: what a delta read cannot see leave (a deleted,
    /// transferred or converted issue has no CLOSED row).
    public func openIssueNumbers(repo: String) async throws -> Set<Int> {
        let parts = repo.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return [] }
        var numbers: Set<Int> = [], after: String?
        repeat {
            var arguments = ["api", "graphql", "-f", "owner=\(parts[0])", "-f", "name=\(parts[1])", "-f", "query=\(Self.openNumbersQuery)"]
            if let after { arguments += ["-f", "after=\(after)"] }
            let page = try Self.issueDecoder.decode(NumbersResponse.self, from: try await gh(arguments)).data.repository.issues
            numbers.formUnion(page.nodes.map(\.number))
            after = page.pageInfo.hasNextPage ? page.pageInfo.endCursor : nil
        } while after != nil
        return numbers
    }

    static let openNumbersQuery = """
    query($owner: String!, $name: String!, $after: String) {
      repository(owner: $owner, name: $name) {
        issues(states: OPEN, first: 100, after: $after) { pageInfo { hasNextPage endCursor } nodes { number } }
      }
    }
    """

    private struct NumbersResponse: Decodable {
        struct Number: Decodable { let number: Int }
        struct PageInfo: Decodable { let hasNextPage: Bool; let endCursor: String? }
        struct Issues: Decodable { let pageInfo: PageInfo; let nodes: [Number] }
        struct Repository: Decodable { let issues: Issues }
        struct Payload: Decodable { let repository: Repository }
        let data: Payload
    }

    static let changedIssuesQuery = """
    query($owner: String!, $name: String!, $since: DateTime!, $after: String) {
      repository(owner: $owner, name: $name) {
        issues(states: [OPEN, CLOSED], first: 50, after: $after, filterBy: {since: $since}, orderBy: {field: UPDATED_AT, direction: DESC}) {
          pageInfo { hasNextPage endCursor }
          nodes {
            state
    \(issueFields)
          }
        }
      }
    }
    """

    private struct ChangedResponse: Decodable {
        struct Payload: Decodable { let repository: Repository }
        struct Repository: Decodable { let issues: IssuesResponse.Page }
        let data: Payload
    }

    private struct UntriagedResponse: Decodable {
        struct Payload: Decodable { let untriaged: SearchResponse.Nodes }
        let data: Payload
    }

    /// GitHub's search for the repo's open issues at no settled stage: the Triage tab's rows. The
    /// search index can lag a label by seconds; each row's own labels still decide where it shows.
    static func untriagedSearch(repo: String) -> String {
        (["repo:\(repo)", "is:issue", "is:open"] + IssueTriage.settledStages.sorted().map { "-label:\(IssueTriage.stagePrefix)\($0)" })
            .joined(separator: " ")
    }

    private struct IssuesResponse: Decodable {
        struct Author: Decodable { let login: String }
        struct Nodes<Node: Decodable>: Decodable { let nodes: [Node] }
        struct Payload: Decodable { let repository: Repository; let untriaged: SearchResponse.Nodes? }
        struct Repository: Decodable { let issues: Page, ready: Nodes<Row>?, inProgress: Nodes<Row>? }
        struct Page: Decodable { let pageInfo: PageInfo?; let nodes: [Row] }
        struct PageInfo: Decodable {
            let hasNextPage: Bool; let endCursor: String?
            var next: String? { hasNextPage ? endCursor : nil }
        }
        struct Row: Decodable {
            let number: Int, title: String, url: URL, createdAt: Date, body: String, authorAssociation: String
            let updatedAt: Date?
            let author: Author?, comments: Nodes<Comment>, labels: Nodes<Label>?, assignees: Nodes<Author>?
            /// Only the lookup by number asks for it: the other connections are open by query.
            let state: String?
            let timelineItems: Nodes<Event>?
        }
        struct Event: Decodable {
            let __typename: String?, createdAt: Date?, label: Label?

            var labelEvent: LabelEvent? {
                guard let createdAt, let name = label?.name else { return nil }
                switch __typename {
                case "LabeledEvent": return LabelEvent(kind: .added, label: name, at: createdAt)
                case "UnlabeledEvent": return LabelEvent(kind: .removed, label: name, at: createdAt)
                default: return nil
                }
            }
        }
        struct Label: Decodable { let name: String }
        struct Comment: Decodable {
            let databaseId: Int?, author: Author?, authorAssociation: String?, body: String, createdAt: Date, url: URL?
        }
        let data: Payload
    }

    public static func decodeOpenIssues(_ data: Data, repo: String) throws -> OpenIssues {
        let payload = try Self.issueDecoder.decode(IssuesResponse.self, from: data).data
        let repository = payload.repository
        var seen = Set<Int>()
        let untriaged = payload.untriaged?.nodes.compactMap(\.row) ?? []
        let rows = (repository.issues.nodes + (repository.ready?.nodes ?? []) + (repository.inProgress?.nodes ?? []) + untriaged)
            .filter { seen.insert($0.number).inserted }
        return OpenIssues(issues: rows.map { issue(from: $0, repo: repo) },
                          nextPage: repository.issues.pageInfo?.next, untriagedNext: payload.untriaged?.pageInfo?.next)
    }

    static var issueDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func issue(from row: IssuesResponse.Row, repo: String) -> OpenIssue {
        OpenIssue(repo: repo, number: row.number, title: row.title, url: row.url, createdAt: row.createdAt,
                  author: row.author?.login, authorAssociation: row.authorAssociation, body: row.body,
                  comments: row.comments.nodes.map {
                      IssueComment(id: $0.databaseId.map(String.init) ?? "", author: $0.author?.login,
                                   authorAssociation: $0.authorAssociation, body: $0.body,
                                   createdAt: $0.createdAt, url: $0.url)
                  }.sorted { $0.createdAt < $1.createdAt },
                  labels: row.labels?.nodes.map(\.name) ?? [], assignees: row.assignees?.nodes.map(\.login) ?? [],
                  stateChangedAt: row.timelineItems?.nodes.compactMap(\.createdAt).max(),
                  labelEvents: row.timelineItems?.nodes.compactMap(\.labelEvent) ?? [], updatedAt: row.updatedAt)
    }

    // MARK: search

    /// The open issues of the repo GitHub's search finds for the text, or the one issue a number
    /// names. Display only: nothing here reaches a dispatch.
    public func searchIssues(repo: String, text: String) async throws -> [OpenIssue] {
        let parts = repo.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return [] }
        if let number = IssueSearch.number(in: text) {
            return try await openIssue(repo: repo, number: number).map { [$0] } ?? []
        }
        let data = try await gh(["api", "graphql", "-f", "q=\(IssueSearch.query(repo: repo, text: text))",
                                 "-f", "query=\(Self.issueSearchQuery)"])
        return try Self.decodeIssueSearch(data, repo: repo)
    }

    /// One issue read on its own, nil when it is closed. Its label events are whole: inside a page
    /// of 50 issues GitHub answers a long timeline with only its oldest few events.
    public func openIssue(repo: String, number: Int) async throws -> OpenIssue? {
        let parts = repo.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return nil }
        let data = try await gh(["api", "graphql", "-f", "owner=\(parts[0])", "-f", "name=\(parts[1])",
                                 "-F", "number=\(number)", "-f", "query=\(Self.issueByNumberQuery)"])
        return try Self.decodeIssue(data, repo: repo)
    }

    static let issueSearchQuery = """
    query($q: String!) {
      search(type: ISSUE, query: $q, first: 50) {
        nodes { ... on Issue {
    \(issueFields)
        } }
      }
    }
    """

    static let issueByNumberQuery = """
    query($owner: String!, $name: String!, $number: Int!) {
      repository(owner: $owner, name: $name) {
        issue(number: $number) {
          state
    \(issueFields(events: 100))
        }
      }
    }
    """

    private struct SearchResponse: Decodable {
        struct Payload: Decodable { let search: Nodes }
        /// A pull request in the answer comes as `{}` (no issue fields): it decodes as nil.
        struct Nodes: Decodable { let pageInfo: IssuesResponse.PageInfo?; let nodes: [Node] }
        struct Node: Decodable {
            let row: IssuesResponse.Row?
            init(from decoder: Decoder) throws { row = try? IssuesResponse.Row(from: decoder) }
        }
        let data: Payload
    }

    private struct IssueResponse: Decodable {
        struct Payload: Decodable { let repository: Repository }
        struct Repository: Decodable { let issue: IssuesResponse.Row? }
        let data: Payload
    }

    public static func decodeIssueSearch(_ data: Data, repo: String) throws -> [OpenIssue] {
        try Self.issueDecoder.decode(SearchResponse.self, from: data).data.search.nodes
            .compactMap(\.row).map { issue(from: $0, repo: repo) }
    }

    public static func decodeIssue(_ data: Data, repo: String) throws -> OpenIssue? {
        guard let row = try Self.issueDecoder.decode(IssueResponse.self, from: data).data.repository.issue, row.state != "CLOSED" else { return nil }
        return issue(from: row, repo: repo)
    }
}
