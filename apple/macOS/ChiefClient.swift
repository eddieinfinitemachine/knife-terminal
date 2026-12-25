import AppKit
import Darwin
import Foundation
import KnifeKit

/// Off-main Unix domain socket client for the local Chief daemon (`~/.knife/chief.sock`).
/// Never blocks SwiftUI `body` or main thread; reconnects cleanly when Chief restarts.
@MainActor
final class ChiefClient: ObservableObject {
    static let shared = ChiefClient()

    @Published private(set) var snapshot: ChiefSnapshot = .empty
    @Published private(set) var connected = false
    @Published private(set) var lastError: String?
    @Published private(set) var starting = false

    nonisolated static var socketPath: String {
        NSHomeDirectory() + "/.knife/chief.sock"
    }

    private var pollTimer: Timer?
    private var inFlight = false
    private let ioQueue = DispatchQueue(label: "com.zelig.knife.chief-io", qos: .utility)

    private init() {}

    func start() {
        guard pollTimer == nil else { return }
        refresh()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// Coordination guard called by `TabModel.autoAnswer` before auto-picking option 1.
    func shouldSuppressAutoAnswer(tabId: Int) -> Bool {
        ChiefFreeze.shouldSuppressAutoAnswer(
            tabId: tabId,
            connected: connected,
            snapshot: snapshot,
            nowMs: Date().timeIntervalSince1970 * 1000
        )
    }

    var openDecisionCount: Int {
        snapshot.decisions.count
    }

    func refresh() {
        guard !inFlight else { return }
        inFlight = true
        ioQueue.async { [weak self] in
            let res = Self.rpcSync(method: "snapshot", params: [:])
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.inFlight = false
                switch res {
                case .success(let data):
                    if let decoded = Self.decodeResult(ChiefSnapshot.self, from: data) {
                        self.snapshot = decoded
                        self.connected = true
                        self.lastError = nil
                    } else {
                        self.connected = false
                        self.lastError = "Unexpected reply from Chief daemon"
                    }
                case .failure:
                    self.connected = false
                }
            }
        }
    }

    // ─── Fire-and-forget event forwarding from Knife hooks & focus changes ───

    nonisolated func notifyHook(tabId: Int, type: String) {
        ioQueue.async {
            _ = Self.rpcSync(method: "hook.event", params: ["tabId": tabId, "type": type], expectReply: false)
        }
    }

    nonisolated func notifyFocus(tabId: Int?, appActive: Bool) {
        ioQueue.async {
            var params: [String: Any] = ["appActive": appActive]
            if let tabId { params["tabId"] = tabId }
            _ = Self.rpcSync(method: "focus.changed", params: params, expectReply: false)
        }
    }

    // ─── User actions from ChiefView (optimistic where reversible) ───

    func setMode(_ mode: ChiefMode) {
        let prev = snapshot.mode
        snapshot.mode = mode
        sendAction(method: "mode.set", params: ["mode": mode.rawValue]) { [weak self] ok in
            if !ok { self?.snapshot.mode = prev }
        }
    }

    func project(forKey key: String) -> ChiefProjectIntegration? {
        snapshot.projects.first { $0.projectKey == key }
    }

    func createGoal(prompt: String, projectKey: String? = nil, repoPath: String?, preferredRuntime: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var params: [String: Any] = ["prompt": trimmed, "preferredRuntime": preferredRuntime]
        if let projectKey, !projectKey.isEmpty { params["projectKey"] = projectKey }
        if let repoPath, !repoPath.isEmpty { params["repoPath"] = repoPath }
        sendAction(method: "goal.create", params: params)
    }

    func createGoalBatch(prompts: [String], projectKey: String?, repoPath: String?, preferredRuntime: String) {
        let cleaned = prompts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }
        if cleaned.count == 1 {
            createGoal(prompt: cleaned[0], projectKey: projectKey, repoPath: repoPath, preferredRuntime: preferredRuntime)
            return
        }
        var params: [String: Any] = ["prompts": cleaned, "preferredRuntime": preferredRuntime]
        if let projectKey, !projectKey.isEmpty { params["projectKey"] = projectKey }
        if let repoPath, !repoPath.isEmpty { params["repoPath"] = repoPath }
        sendAction(method: "goal.batchCreate", params: params)
    }

    func openProjectIntegration(projectKey: String) {
        sendAction(method: "project.openIntegration", params: ["projectKey": projectKey])
    }

    func createCombinedPr(projectKey: String) {
        sendAction(method: "project.createCombinedPr", params: ["projectKey": projectKey])
    }

    func syncProjectIntegration(projectKey: String) {
        sendAction(method: "project.syncIntegration", params: ["projectKey": projectKey])
    }

    func resetProjectIntegration(projectKey: String) {
        sendAction(method: "project.resetIntegration", params: ["projectKey": projectKey])
    }

    func setAutonomy(threadId: String, autonomy: ChiefAutonomy) {
        if let idx = snapshot.threads.firstIndex(where: { $0.id == threadId }) {
            snapshot.threads[idx].autonomy = autonomy
        }
        sendAction(method: "thread.setAutonomy", params: ["threadId": threadId, "autonomy": autonomy.rawValue])
    }

    func interruptThread(_ threadId: String) {
        if let idx = snapshot.threads.firstIndex(where: { $0.id == threadId }) {
            snapshot.threads[idx].autonomy = .handsOff
        }
        sendAction(method: "thread.interrupt", params: ["threadId": threadId])
    }

    func focusThread(_ threadId: String) {
        sendAction(method: "thread.focus", params: ["threadId": threadId])
    }

    func resolveDecision(_ decisionId: String, resolution: String, replyText: String? = nil) {
        snapshot.decisions.removeAll { $0.id == decisionId }
        var params: [String: Any] = ["decisionId": decisionId, "resolution": resolution]
        if let replyText { params["replyText"] = replyText }
        sendAction(method: "decision.resolve", params: params)
    }

    /// Starts the Chief launchd agent off-main when offline.
    func startDaemon() {
        guard !starting else { return }
        starting = true
        lastError = nil
        ioQueue.async { [weak self] in
            let uid = getuid()
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            proc.arguments = ["kickstart", "-k", "gui/\(uid)/com.zelig.chief"]
            let errPipe = Pipe()
            proc.standardError = errPipe
            proc.standardOutput = Pipe()
            var errText: String?
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus != 0 {
                    let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    errText = msg.isEmpty ? "Install launchd plist or run `chief daemon` in a shell" : msg
                }
            } catch {
                errText = error.localizedDescription
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.starting = false
                if let errText { self.lastError = errText }
                self.refresh()
            }
        }
    }

    private func sendAction(method: String, params: [String: Any], completion: ((Bool) -> Void)? = nil) {
        ioQueue.async { [weak self] in
            let res = Self.rpcSync(method: method, params: params)
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch res {
                case .success:
                    self.lastError = nil
                    completion?(true)
                    self.refresh()
                case .failure(let err):
                    self.lastError = err.localizedDescription
                    completion?(false)
                    self.refresh()
                }
            }
        }
    }

    // ─── Low-level AF_UNIX JSON-RPC round-trip ───

    private struct RpcEnvelope<T: Decodable>: Decodable {
        let result: T?
    }

    private static func decodeResult<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        try? JSONDecoder().decode(RpcEnvelope<T>.self, from: data).result
    }

    private enum SocketError: LocalizedError {
        case connectFailed(Int32)
        case writeFailed
        case emptyReply

        var errorDescription: String? {
            switch self {
            case .connectFailed(let code): "Chief daemon offline (errno \(code))"
            case .writeFailed: "Unable to send request to Chief"
            case .emptyReply: "Chief closed connection without replying"
            }
        }
    }

    nonisolated private static func rpcSync(
        method: String,
        params: [String: Any],
        expectReply: Bool = true
    ) -> Result<Data, Error> {
        let path = Self.socketPath
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(SocketError.connectFailed(errno)) }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 1, tv_usec: 500_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(path.utf8CString)
        guard utf8.count <= maxLen else { return .failure(SocketError.connectFailed(ENAMETOOLONG)) }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for i in 0..<utf8.count { dst[i] = utf8[i] }
            }
        }

        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, len) }
        }
        guard rc == 0 else { return .failure(SocketError.connectFailed(errno)) }

        var payload: [String: Any] = ["method": method, "params": params]
        if expectReply { payload["id"] = 1 }
        guard var line = try? JSONSerialization.data(withJSONObject: payload) else {
            return .failure(SocketError.writeFailed)
        }
        line.append(0x0A) // newline

        let wrote = line.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var total = 0
            while total < raw.count {
                let n = Darwin.write(fd, base.advanced(by: total), raw.count - total)
                if n <= 0 { return false }
                total += n
            }
            return true
        }
        guard wrote else { return .failure(SocketError.writeFailed) }
        if !expectReply { return .success(Data()) }

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
            if out.contains(0x0A) { break }
        }
        guard !out.isEmpty else { return .failure(SocketError.emptyReply) }
        if let nl = out.firstIndex(of: 0x0A) { out = out.prefix(upTo: nl) }
        return .success(out)
    }
}
