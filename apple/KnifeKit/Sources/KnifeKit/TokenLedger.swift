import Foundation

// Tokens by model, counted from Claude Code's own transcripts (~/.claude*/projects/**/*.jsonl).
// Each reply carries its usage; a reply is written several times as it streams, under one message id.

/// Tokens by kind, and what they would cost at API prices.
public struct TokenUse: Equatable, Sendable {
    public var input = 0, output = 0, cacheRead = 0, cacheWrite = 0
    public var dollars: Double = 0
    public var priced = true         // false once anything in it ran on a model the price list doesn't know

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, dollars: Double = 0, priced: Bool = true) {
        self.input = input; self.output = output; self.cacheRead = cacheRead; self.cacheWrite = cacheWrite
        self.dollars = dollars; self.priced = priced
    }

    public var total: Int { input + output + cacheRead + cacheWrite }

    public static func + (a: TokenUse, b: TokenUse) -> TokenUse {
        TokenUse(input: a.input + b.input, output: a.output + b.output, cacheRead: a.cacheRead + b.cacheRead,
                 cacheWrite: a.cacheWrite + b.cacheWrite, dollars: a.dollars + b.dollars, priced: a.priced && b.priced)
    }
}

/// Dollars per million tokens. From platform.claude.com/docs/en/about-claude/pricing, read 2026-12-24;
/// a model that isn't here shows its tokens without a dollar figure.
enum ClaudePrice {
    private static let list: [String: (input: Double, read: Double, output: Double)] = [
        "Fable 5.2": (8, 0.20, 40), "Fable 5.1": (10, 0.25, 50), "Fable 5": (10, 1, 50),
        "Opus 5.6": (4, 0.20, 20), "Opus 5.5": (4, 0.20, 20), "Opus 5": (5, 0.50, 25),
        "Opus 4.8": (5, 0.50, 25), "Opus 4.7": (5, 0.50, 25), "Opus 4.6": (5, 0.50, 25), "Opus 4.5": (5, 0.50, 25),
        "Sonnet 5.6": (2, 0.10, 10), "Sonnet 5.5": (2, 0.10, 10), "Sonnet 5": (2, 0.20, 10),
        "Sonnet 4.6": (3, 0.30, 15), "Sonnet 4.5": (3, 0.30, 15),
        "Haiku 5.5": (0.10, 0.01, 0.50), "Haiku 4.5": (1, 0.10, 5),
    ]

    /// One request. A 5-minute cache write costs 1.25× input, a 1-hour one 2×; fast mode doubles everything;
    /// US-only inference adds a tenth; Haiku 5.5 costs five times as much past a 100k prompt.
    static func dollars(_ model: String, input: Int, output: Int, read: Int, write5m: Int, write1h: Int,
                        searches: Int, fast: Bool, us: Bool) -> Double? {
        guard let p = list[model] else { return nil }
        let prompt = Double(input) * p.input + Double(read) * p.read + (Double(write5m) * 1.25 + Double(write1h) * 2) * p.input
        var d = (prompt + Double(output) * p.output) / 1_000_000
        if model == "Haiku 5.5", input + read + write5m + write1h > 100_000 { d *= 5 }
        if fast { d *= 2 }
        if us { d *= 1.1 }
        return d + Double(searches) / 100
    }
}

public struct TokenReply: Equatable, Sendable {
    public var id: String, model: String
    public var at: String            // UTC, "2026-12-24T11:42:35.120Z": sorts as text
    public var use: TokenUse

    /// One transcript line; nil unless it is a model's reply.
    public init?(line: Data) {
        guard line.range(of: Data(#""usage""#.utf8)) != nil,
              let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any], j["type"] as? String == "assistant",
              let m = j["message"] as? [String: Any], let id = m["id"] as? String, let u = m["usage"] as? [String: Any],
              let raw = m["model"] as? String, raw.hasPrefix("claude-") else { return nil }
        func n(_ d: [String: Any]?, _ k: String) -> Int { (d?[k] as? NSNumber)?.intValue ?? 0 }
        let split = u["cache_creation"] as? [String: Any]
        let write = n(u, "cache_creation_input_tokens"), hour = min(write, n(split, "ephemeral_1h_input_tokens"))
        self.id = id
        model = Self.name(raw)
        at = j["timestamp"] as? String ?? ""
        let d = ClaudePrice.dollars(model, input: n(u, "input_tokens"), output: n(u, "output_tokens"), read: n(u, "cache_read_input_tokens"),
                                    write5m: write - hour, write1h: hour,
                                    searches: n(u["server_tool_use"] as? [String: Any], "web_search_requests"),
                                    fast: u["speed"] as? String == "fast", us: u["inference_geo"] as? String == "us")
        use = TokenUse(input: n(u, "input_tokens"), output: n(u, "output_tokens"), cacheRead: n(u, "cache_read_input_tokens"),
                       cacheWrite: write, dollars: d ?? 0, priced: d != nil)
    }

    /// "claude-opus-5-6" → "Opus 5.6"; a date or "[1m]" on the end is dropped.
    static func name(_ id: String) -> String {
        let parts = id.prefix { $0 != "[" }.split(separator: "-").dropFirst()
        let version = parts.dropFirst().filter { $0.count < 3 && $0.allSatisfy(\.isNumber) }.joined(separator: ".")
        return (parts.first.map { $0.capitalized } ?? id) + (version.isEmpty ? "" : " " + version)
    }
}

/// Reads transcripts as they grow: each pass parses only what was added since the last one.
public actor TokenLedger {
    private struct File { var offset: UInt64 = 0; var replies: [String: TokenReply] = [:] }
    private var files: [String: File] = [:]

    public init() {}

    public typealias ByModel = [String: TokenUse]

    /// Everything since `day` began, by account and model. `roots`: account id → its projects folder.
    /// A reply copied into a second transcript (a resumed or moved chat) counts once, for the first account listed.
    public func since(_ day: Date, roots: [(id: String, path: String)]) -> [String: ByModel] {
        let start = Self.stamp(day)
        var seen = Set<String>(), out: [String: ByModel] = [:]
        for root in roots {
            out[root.id] = [:]
            for path in Self.transcripts(under: root.path, changedSince: day) {
                for r in read(path) where r.at >= start && seen.insert(r.id).inserted {
                    out[root.id]![r.model] = (out[root.id]![r.model] ?? TokenUse()) + r.use
                }
            }
        }
        return out
    }

    /// One chat from its beginning, its sub-agents included ("<session>.jsonl" and all under "<session>/").
    public func chat(_ transcript: String) -> ByModel {
        var seen = Set<String>(), out: ByModel = [:]
        for path in [transcript] + Self.transcripts(under: (transcript as NSString).deletingPathExtension, changedSince: .distantPast) {
            for r in read(path) where seen.insert(r.id).inserted { out[r.model] = (out[r.model] ?? TokenUse()) + r.use }
        }
        return out
    }

    private func read(_ path: String) -> Dictionary<String, TokenReply>.Values {
        var f = files[path] ?? File()
        guard let h = FileHandle(forReadingAtPath: path) else { files[path] = nil; return [:].values }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        if size < f.offset { f = File() } // rewritten
        if size > f.offset, (try? h.seek(toOffset: f.offset)) != nil {
            // in pieces, so a transcript of hundreds of MB is never held whole
            var rest = Data()
            while let chunk = try? h.read(upToCount: 4 << 20), !chunk.isEmpty {
                autoreleasepool {
                    rest.append(chunk)
                    var from = rest.startIndex
                    while let nl = rest[from...].firstIndex(of: 0x0A) {
                        if let r = TokenReply(line: rest[from..<nl]) { f.replies[r.id] = r } // the last copy has the final count
                        from = nl + 1
                    }
                    f.offset += UInt64(from - rest.startIndex)
                    rest = Data(rest[from...])
                }
            }
        }
        files[path] = f
        return f.replies.values
    }

    private static func transcripts(under dir: String, changedSince day: Date) -> [String] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let all = FileManager.default.enumerator(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: keys) else { return [] }
        return all.compactMap { $0 as? URL }.filter {
            $0.pathExtension == "jsonl" && ((try? $0.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast) >= day
        }.map(\.path).sorted()
    }

    static func stamp(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: d)
    }
}
