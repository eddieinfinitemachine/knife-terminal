import Foundation

/// A Linear issue as the hover card shows it.
public struct LinearIssue: Equatable, Sendable {
    public var id: String          // "PLA-20"; the current one, when the issue has moved teams
    public var title: String
    public var state: String
    public var stateColor: String? // "#f2c94c"
    public var assignee: String?
    public var project: String?
    public var priority: String?   // nil for "No priority"
    public var summary: String     // the start of the description, its markdown markers dropped

    public init(id: String, title: String, state: String, stateColor: String? = nil, assignee: String? = nil,
                project: String? = nil, priority: String? = nil, summary: String = "") {
        self.id = id; self.title = title; self.state = state; self.stateColor = stateColor
        self.assignee = assignee; self.project = project; self.priority = priority; self.summary = summary
    }
}

/// The workspace a key belongs to: what tells "PLA-20" from "UTF-8".
public struct LinearWorkspace: Equatable, Sendable {
    public var name: String
    public var urlKey: String
    public var teams: Set<String>
    public init(name: String, urlKey: String, teams: Set<String>) { self.name = name; self.urlKey = urlKey; self.teams = teams }

    public func url(_ id: String) -> URL? { URL(string: "https://linear.app/\(urlKey)/issue/\(id)") }
}

/// Finding issue names in text. Only a real team's count, in capitals, standing alone: not the
/// "PLA-20" inside "PLA-20-shared" or "XPLA-20".
public enum LinearRefs {
    private static let regex = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_-])([A-Z][A-Z0-9]*)-[1-9][0-9]{0,6}(?![A-Za-z0-9_]|-[A-Za-z0-9])"#)

    public static func find(in text: String, teams: Set<String>, skipping claimed: [NSRange] = []) -> [(id: String, range: NSRange)] {
        guard !teams.isEmpty, text.contains("-") else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard teams.contains(ns.substring(with: m.range(at: 1))),
                  !claimed.contains(where: { NSIntersectionRange($0, m.range).length > 0 }) else { return nil }
            return (ns.substring(with: m.range), m.range)
        }
    }

    /// The issue a linear.app link is to: https://linear.app/acme/issue/PLA-20/some-title
    public static func id(in url: URL) -> String? {
        guard url.host?.lowercased() == "linear.app" else { return nil }
        let p = url.pathComponents // "/", workspace, "issue", id, …
        guard p.count >= 4, p[2] == "issue" else { return nil }
        let id = p[3].uppercased()
        return id.wholeMatch(of: #/[A-Z][A-Z0-9]*-[0-9]+/#) == nil ? nil : id
    }
}

/// Linear's GraphQL API: the two questions Knife asks, and reading the answers.
public enum LinearAPI {
    public enum Problem: Error, Equatable { case badKey, notFound, busy, unreadable }

    public static func workspaceRequest(key: String) -> URLRequest {
        request("{ organization { name urlKey } teams(first: 250) { nodes { key } } }", [:], key)
    }

    public static func issueRequest(_ id: String, key: String) -> URLRequest {
        request("query($id: String!) { issue(id: $id) { identifier title description priorityLabel state { name color } assignee { displayName } project { name } } }",
                ["id": id], key)
    }

    private static func request(_ query: String, _ variables: [String: String], _ key: String) -> URLRequest {
        var r = URLRequest(url: URL(string: "https://api.linear.app/graphql")!, timeoutInterval: 10)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue(key, forHTTPHeaderField: "Authorization")
        r.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        return r
    }

    public static func workspace(from data: Data) throws -> LinearWorkspace {
        struct Body: Decodable {
            struct Org: Decodable { let name: String; let urlKey: String }
            struct Teams: Decodable { struct Team: Decodable { let key: String }; let nodes: [Team] }
            let organization: Org; let teams: Teams
        }
        let b: Body = try read(data)
        return LinearWorkspace(name: b.organization.name, urlKey: b.organization.urlKey, teams: Set(b.teams.nodes.map(\.key)))
    }

    public static func issue(from data: Data) throws -> LinearIssue {
        struct Body: Decodable {
            struct Issue: Decodable {
                struct State: Decodable { let name: String; let color: String? }
                struct User: Decodable { let displayName: String }
                struct Project: Decodable { let name: String }
                let identifier: String; let title: String; let description: String?; let priorityLabel: String?
                let state: State; let assignee: User?; let project: Project?
            }
            let issue: Issue
        }
        let i = (try read(data) as Body).issue
        return LinearIssue(id: i.identifier, title: i.title, state: i.state.name, stateColor: i.state.color, assignee: i.assignee?.displayName,
                           project: i.project?.name, priority: i.priorityLabel == "No priority" ? nil : i.priorityLabel, summary: summary(i.description ?? ""))
    }

    private struct Failure: Decodable { struct Ext: Decodable { let code: String? }; let message: String?; let extensions: Ext? }
    private struct Errors: Decodable { let errors: [Failure]? }
    private struct Reply<T: Decodable>: Decodable { let data: T? }

    private static func read<T: Decodable>(_ data: Data) throws -> T {
        // an error's "data" can be half an answer, which T won't read: the errors are looked at on their own first
        if let e = try? JSONDecoder().decode(Errors.self, from: data).errors?.first {
            if e.extensions?.code == "AUTHENTICATION_ERROR" { throw Problem.badKey }
            if e.extensions?.code == "RATELIMITED" { throw Problem.busy }
            if e.message?.contains("not found") == true { throw Problem.notFound }
            throw Problem.unreadable
        }
        guard let d = try? JSONDecoder().decode(Reply<T>.self, from: data).data else { throw Problem.unreadable }
        return d
    }

    /// The first few hundred characters of a description, as one run of plain words.
    static func summary(_ markdown: String) -> String {
        let s = markdown.prefix(3000)
            .replacing(#/!\[[^\]]*\]\([^)]*\)/#, with: "")
            .replacing(#/\[([^\]]*)\]\([^)]*\)/#) { String($0.output.1) }
        let lines = s.split(separator: "\n").map {
            $0.trimmingCharacters(in: .whitespaces).replacing(#/^(#{1,6} |[-*+] (\[[ xX]\] )?|> |```.*)/#, with: "")
                .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        }
        return String(lines.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(300))
    }
}
