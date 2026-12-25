#if os(macOS)
import Darwin
import Foundation

// ─── The Mac's line to Chief ───
// NDJSON JSON-RPC on a Unix socket; the methods and events are the "Socket contract" in
// docs/superpowers/specs/2026-12-25-chief-phone-design.md. One connection per call, never on the main thread.

public enum ChiefRPCError: Error, Equatable, Sendable, LocalizedError {
    case notRunning(Int32)
    case noReply                   // connected, but nothing (whole) came back in time
    case tooOld                    // this Chief doesn't know the method
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .notRunning(let code): return "Chief daemon offline (errno \(code))"
        case .noReply: return "Chief closed connection without replying"
        case .tooOld: return "Chief needs an update"
        case .refused(let s): return s
        }
    }
}

public protocol ChiefRPC: Sendable {
    /// `params` and the returned `result` are JSON. Throws ChiefRPCError.
    func call(_ method: String, params: Data, timeout: TimeInterval) async throws -> Data
}

public struct ChiefSocket: ChiefRPC {
    public let path: String
    public init(path: String) { self.path = path }
    private static let io = DispatchQueue(label: "knife.chief-jobs", qos: .utility, attributes: .concurrent)

    public func call(_ method: String, params: Data, timeout: TimeInterval) async throws -> Data {
        let path = path
        return try await withCheckedThrowingContinuation { cont in
            Self.io.async { cont.resume(with: Result { try Self.result(of: Self.send(method, params: params, timeout: timeout, path: path)) }) }
        }
    }

    private static func send(_ method: String, params: Data, timeout: TimeInterval, path: String) throws -> Data {
        var line = Data(#"{"id":1,"method":"\#(method)","params":"#.utf8)
        line.append(params); line.append(Data("}\n".utf8))
        return try roundTrip(line, path: path, timeout: timeout)
    }

    private static func result(of reply: Data) throws -> Data {
        guard let o = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { throw ChiefRPCError.noReply }
        if let e = o["error"] as? [String: Any] {
            let message = e["message"] as? String ?? "Chief reported an error"
            throw (e["code"] as? Int) == -32601 || message.lowercased().hasPrefix("unknown method") ? ChiefRPCError.tooOld : .refused(message)
        }
        return (try? JSONSerialization.data(withJSONObject: o["result"] ?? [:], options: .fragmentsAllowed)) ?? Data("{}".utf8)
    }

    /// Sends one line and returns the line that comes back. Blocks for up to `timeout`.
    static func roundTrip(_ line: Data, path: String, timeout: TimeInterval) throws -> Data {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ChiefRPCError.notRunning(errno) }
        defer { close(fd) }
        var on: Int32 = 1 // a Chief that quits mid-write must not take the app with it (SIGPIPE)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let until = Date().addingTimeInterval(timeout)
        func limit(_ option: Int32) {
            let left = max(0.05, until.timeIntervalSinceNow)
            var tv = timeval(tv_sec: Int(left), tv_usec: Int32((left - floor(left)) * 1e6))
            setsockopt(fd, SOL_SOCKET, option, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
        guard var addr = address(path) else { throw ChiefRPCError.notRunning(ENAMETOOLONG) }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { throw ChiefRPCError.notRunning(errno) }
        limit(SO_SNDTIMEO)
        guard writeAll(fd, line) else { throw ChiefRPCError.noReply }
        var out = Data(), buf = [UInt8](repeating: 0, count: 65_536)
        while until.timeIntervalSinceNow > 0 {
            limit(SO_RCVTIMEO)
            let n = read(fd, &buf, buf.count)
            if n < 0, errno == EINTR { continue }
            if n <= 0 { break }
            out.append(buf, count: n)
            if let end = buf[0..<n].firstIndex(of: 0x0A) { return out.prefix(out.count - (n - end)) }
        }
        throw ChiefRPCError.noReply
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = write(fd, raw.baseAddress! + sent, raw.count - sent)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    static func address(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { to in bytes.withUnsafeBytes { to.copyMemory(from: $0) } }
        return addr
    }
}

// ─── What is said on it ───

public struct ChiefEvent: Decodable, Sendable, Equatable {
    public struct Payload: Decodable, Sendable, Equatable {
        public var projectName, projectPath, runtime, kind, title, text, messageId, exact, actionKind: String?
        public var choices: [String]?
        public var links: [TalkLink]?
        public var images: [String]?
        public var ok: Bool?
        public init() {}
        private enum Key: String, CodingKey { case projectName, projectPath, runtime, kind, title, text, messageId, exact, actionKind, choices, links, images, ok }
        public init(from decoder: Decoder) throws { // one field of the wrong shape doesn't cost the event
            guard let c = try? decoder.container(keyedBy: Key.self) else { return }
            func s(_ k: Key) -> String? { try? c.decode(String.self, forKey: k) }
            projectName = s(.projectName); projectPath = s(.projectPath); runtime = s(.runtime); kind = s(.kind); title = s(.title)
            text = s(.text); messageId = s(.messageId); exact = s(.exact); actionKind = s(.actionKind)
            choices = try? c.decode([String].self, forKey: .choices)
            links = try? c.decode([TalkLink].self, forKey: .links)
            images = try? c.decode([String].self, forKey: .images)
            ok = try? c.decode(Bool.self, forKey: .ok)
        }
    }
    public var seq: Int
    public var conversationId: String
    public var type: String
    public var at: Date
    public var payload: Payload

    private enum Key: String, CodingKey { case seq, conversationId, type, at, payload }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        seq = try c.decode(Int.self, forKey: .seq)
        conversationId = (try? c.decode(String.self, forKey: .conversationId)) ?? ""
        type = (try? c.decode(String.self, forKey: .type)) ?? ""
        payload = (try? c.decode(Payload.self, forKey: .payload)) ?? Payload()
        if let n = try? c.decode(Double.self, forKey: .at) {
            at = Date(timeIntervalSince1970: n > 1e11 ? n / 1000 : n)
        } else if let s = try? c.decode(String.self, forKey: .at), let d = Self.iso(s) {
            at = d
        } else { at = Date() }
    }
    private static func iso(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

struct ChiefPreview: Decodable, Sendable { var kind, projectPath, projectName, runtime: String? }
struct ChiefEvents: Decodable, Sendable { var events: [ChiefEvent]; var last: Int? }
private struct Ok: Decodable { var ok: Bool? }

/// The methods, typed.
struct ChiefJobs: Sendable {
    let rpc: any ChiefRPC

    struct Line: Codable, Equatable, Sendable { var role: String; var text: String }
    struct Submit: Encodable { var requestId, conversationId, text: String; var runtime, projectPath: String?; var context: [Line]? }
    struct Answer: Encodable { var conversationId, messageId: String; var choice, text: String?; var approved: Bool? }

    func submit(_ s: Submit) async throws -> Bool { // true: Chief already had this request
        struct R: Decodable { var duplicate: Bool? }
        return try await ask("job.submit", s, R.self, 30).duplicate ?? false
    }
    func answer(_ a: Answer) async throws -> Bool { try await ok("job.answer", a) }
    func stop(_ conversationId: String) async throws -> Bool { try await ok("job.stop", ["conversationId": conversationId]) }
    func retarget(_ conversationId: String, projectPath: String?, runtime: String?) async throws -> Bool {
        try await ok("job.retarget", ["conversationId": conversationId, "projectPath": projectPath, "runtime": runtime].compactMapValues { $0 })
    }
    func preview(_ text: String) async throws -> ChiefPreview { try await ask("job.preview", ["text": text], ChiefPreview.self, 45) }
    func events(after: Int, limit: Int = 100) async throws -> ChiefEvents { try await ask("job.events", ["after": after, "limit": limit], ChiefEvents.self, 5) }

    private func ok<P: Encodable>(_ method: String, _ params: P) async throws -> Bool {
        try await ask(method, params, Ok.self, 20).ok ?? true
    }
    private func ask<P: Encodable, R: Decodable>(_ method: String, _ params: P, _: R.Type, _ timeout: TimeInterval) async throws -> R {
        let data = try await rpc.call(method, params: JSONEncoder().encode(params), timeout: timeout)
        do { return try JSONDecoder().decode(R.self, from: data) } catch { throw ChiefRPCError.refused("Unexpected reply from Chief daemon") }
    }
}

// ─── A stand-in for tests and `--qa chief-bridge` ───

/// Keeps jobs and events as the daemon does (idempotent on requestId, an ever-growing seq) and does no work.
/// `serve(at:)` puts it on a real Unix socket; it can also be handed to the bridge directly.
public final class FakeChief: ChiefRPC, @unchecked Sendable {
    private let lock = NSLock()
    private var requests = Set<String>(), log: [(method: String, params: [String: Any])] = [], events: [[String: Any]] = []
    private var listener: Int32 = -1

    public var running = true, knowsJobs = true
    /// job.preview's answer.
    public var preview: [String: Any] = ["kind": "question", "runtime": "claude", "confidence": 0.9]
    /// A method that fails, and how.
    public var failing: [String: ChiefRPCError] = [:]
    public init() {}

    public func calls(_ method: String) -> [[String: Any]] { locked { log.filter { $0.method == method }.map(\.params) } }
    /// Something a job did, as `job.events` will report it.
    public func emit(_ type: String, _ conversationId: String, at: Date, _ payload: [String: Any]) {
        locked { events.append(["seq": events.count + 1, "conversationId": conversationId, "goalId": "g", "type": type,
                                "at": at.timeIntervalSince1970 * 1000, "payload": payload]) }
    }

    public func call(_ method: String, params: Data, timeout: TimeInterval) async throws -> Data {
        if !running { throw ChiefRPCError.notRunning(ECONNREFUSED) }
        return try JSONSerialization.data(withJSONObject: handle(method, (try? JSONSerialization.jsonObject(with: params)) as? [String: Any] ?? [:]))
    }

    private func handle(_ method: String, _ p: [String: Any]) throws -> [String: Any] {
        try locked {
            if !knowsJobs { throw ChiefRPCError.tooOld }
            if method != "job.events" { log.append((method, p)) }
            if let e = failing[method] { throw e }
            switch method {
            case "job.submit": return ["goalId": "g", "duplicate": !requests.insert(p["requestId"] as? String ?? "").inserted]
            case "job.preview": return preview
            case "job.events":
                let after = p["after"] as? Int ?? 0, some = events.dropFirst(after).prefix(p["limit"] as? Int ?? 100)
                return ["events": Array(some), "last": some.last?["seq"] ?? after]
            case "job.answer", "job.stop", "job.retarget": return ["ok": true]
            default: throw ChiefRPCError.tooOld
            }
        }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }

    public func serve(at path: String) -> Bool {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var addr = ChiefSocket.address(path) else { return false }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else { close(fd); return false }
        listener = fd
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { return }
                var data = Data(), buf = [UInt8](repeating: 0, count: 4096)
                while !data.contains(0x0A) { let n = read(c, &buf, buf.count); if n <= 0 { break }; data.append(buf, count: n) }
                let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                var reply: [String: Any] = ["id": o["id"] ?? NSNull()]
                do { reply["result"] = try handle(o["method"] as? String ?? "", o["params"] as? [String: Any] ?? [:]) }
                catch ChiefRPCError.refused(let m) { reply["error"] = ["code": -32000, "message": m] }
                catch { reply["error"] = ["code": -32000, "message": "Unknown method: \(o["method"] ?? "")"] } // the old build's words
                _ = ChiefSocket.writeAll(c, ((try? JSONSerialization.data(withJSONObject: reply)) ?? Data()) + Data("\n".utf8))
                close(c)
            }
        }
        return true
    }
    public func hangUp() { if listener >= 0 { shutdown(listener, SHUT_RDWR); close(listener); listener = -1 } }
}
#endif
