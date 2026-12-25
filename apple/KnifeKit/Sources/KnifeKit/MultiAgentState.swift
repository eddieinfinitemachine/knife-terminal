import Foundation

/// Structured state for a multi-agent tab (`knife-debate.sh`), built by folding the append-only
/// NDJSON event log (`$KNIFE_DEBATE_DIR/events.jsonl`). Pure Foundation so it can be unit-tested
/// in KnifeKit and tailed incrementally by `MultiAgentPane`.
public struct MultiAgentSession: Equatable, Sendable {
    public var agents: [String] = []
    public var mode: String = "auto"
    public var lead: String = ""
    public var dir: String = ""
    public var models: [String: String] = [:] // agent -> exact model name (e.g. "opus-5-5", "gpt-6.3-astra", "Gemini 4 Neon (XHigh)")
    public var turns: [MultiAgentTurn] = []
    public var notices: [MultiAgentNotice] = []

    public init(agents: [String] = [], mode: String = "auto", lead: String = "", dir: String = "", models: [String: String] = [:]) {
        self.agents = agents
        self.mode = mode
        self.lead = lead.isEmpty ? (agents.first ?? "") : lead
        self.dir = dir
        self.models = models
    }

    public var isBusy: Bool {
        turns.last?.isRunning == true
    }

    public var pendingActionTurn: MultiAgentTurn? {
        turns.last(where: { $0.awaitingAction != nil && !$0.finished })
    }
}

public struct MultiAgentNotice: Identifiable, Equatable, Sendable {
    public let id: String
    public var level: String // info | warn | ok
    public var text: String
    public var at: Date

    public init(id: String, level: String, text: String, at: Date) {
        self.id = id
        self.level = level
        self.text = text
        self.at = at
    }
}

public struct MultiAgentTurn: Identifiable, Equatable, Sendable {
    public struct Route: Equatable, Sendable {
        public var how: String
        public var why: String
        public var team: [String]
    }

    public struct WaveStep: Identifiable, Equatable, Sendable {
        public let id: String
        public var wave: Int
        public var agent: String
        public var scope: String
        public var task: String
    }

    public struct TurnDiff: Identifiable, Equatable, Sendable {
        public let id: String
        public var stat: String
        public var patchPath: String
    }

    public struct Consensus: Equatable, Sendable {
        public var title: String
        public var badge: String
        public var text: String
        public var artifact: String
    }

    public struct AwaitingAction: Equatable, Sendable {
        public var lead: String
        public var agents: [String]
        public var canReview: Bool
    }

    public struct ToolCall: Identifiable, Equatable, Sendable {
        public let id: String
        public var tool: String
        public var detail: String
        public var at: Date
    }

    public struct AgentRun: Identifiable, Equatable, Sendable {
        public enum Status: String, Equatable, Sendable {
            case running, ok, failed, skipped, cancelled
        }

        public var id: String { phaseId + ":" + agent }
        public let phaseId: String
        public let agent: String
        public var model: String?
        public var role: String
        public var status: Status
        public var startedAt: Date
        public var elapsed: Int?
        public var verdict: String?
        public var tools: [ToolCall]
        public var preview: String
        public var text: String
        public var error: String?

        public var displayText: String {
            text.isEmpty ? preview : text
        }
    }

    public struct Phase: Identifiable, Equatable, Sendable {
        public let id: String
        public var kind: String // round | review | fix | build | apply | merge | plan | wave | solo
        public var label: String
        public var round: Int
        public var total: Int
        public var startedAt: Date
        public var runs: [AgentRun]

        public var isComplete: Bool {
            !runs.isEmpty && runs.allSatisfy { $0.status != .running }
        }
    }

    public let id: Int
    public var prompt: String
    public var startedAt: Date
    public var route: Route?
    public var waves: [WaveStep] = []
    public var phases: [Phase] = []
    public var diffs: [TurnDiff] = []
    public var consensus: Consensus?
    public var awaitingAction: AwaitingAction?
    public var takenAction: String?
    public var notices: [MultiAgentNotice] = []
    public var finished = false
    public var cancelled = false

    public var isRunning: Bool {
        !finished && awaitingAction == nil
    }
}

/// Incremental NDJSON event-log folder for `$KNIFE_DEBATE_DIR/events.jsonl`.
public struct MultiAgentLogReader: Sendable {
    public private(set) var session = MultiAgentSession()
    public private(set) var offset: UInt64 = 0
    private var trailing = Data()
    private var eventSeq = 0

    public init() {}

    /// Parse a complete snapshot of `events.jsonl` bytes.
    public static func parse(_ data: Data) -> MultiAgentSession {
        var r = MultiAgentLogReader()
        r.feed(data)
        return r.session
    }

    /// Read any newly appended bytes from `path` on disk. Returns true when state changed.
    @discardableResult
    public mutating func poll(fileAt path: String) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? UInt64 else {
            return false
        }
        // File rotated/truncated: reset cleanly
        if size < offset {
            session = MultiAgentSession()
            offset = 0
            trailing = Data()
            eventSeq = 0
        }
        guard size > offset, let fh = FileHandle(forReadingAtPath: path) else {
            return false
        }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: offset)
            let chunk = try fh.readToEnd() ?? Data()
            guard !chunk.isEmpty else { return false }
            offset += UInt64(chunk.count)
            feed(chunk)
            return true
        } catch {
            return false
        }
    }

    /// Feed raw NDJSON bytes (handles partial trailing lines safely across incremental reads).
    public mutating func feed(_ data: Data) {
        var combined = trailing
        combined.append(data)
        trailing = Data()
        guard !combined.isEmpty else { return }

        var start = combined.startIndex
        while let nl = combined[start...].firstIndex(of: 0x0A) {
            let slice = combined[start..<nl]
            if !slice.isEmpty {
                applyLine(Data(slice))
            }
            start = combined.index(after: nl)
        }
        if start < combined.endIndex {
            // Keep incomplete trailing line until its newline lands
            trailing = Data(combined[start...])
        }
    }

    private mutating func applyLine(_ lineData: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let type = obj["type"] as? String else {
            return
        }
        eventSeq += 1
        let ts = (obj["ts"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
        let turnNum = (obj["turn"] as? Int) ?? 0

        switch type {
        case "session":
            let prevAgents = session.agents
            if let list = obj["agents"] as? [String], !list.isEmpty {
                session.agents = list
            }
            if let m = obj["mode"] as? String, !m.isEmpty {
                session.mode = m
            }
            if let l = obj["lead"] as? String, !l.isEmpty {
                session.lead = l
            } else if session.lead.isEmpty {
                session.lead = session.agents.first ?? ""
            }
            if let d = obj["dir"] as? String, !d.isEmpty {
                session.dir = d
            }
            if let m = obj["models"] as? [String: String] {
                for (k, v) in m where !v.isEmpty { session.models[k] = v }
            }
            // If a new script process booted into an existing log while an older turn was mid-flight
            // (e.g. after relaunch/crash), settle any orphaned running runs so no spinner hangs forever.
            if !prevAgents.isEmpty, !session.turns.isEmpty {
                let lastIdx = session.turns.count - 1
                if !session.turns[lastIdx].finished {
                    // Only settle if this isn't a live /swap or /mode emitted between turns
                    let hasRunningPhase = session.turns[lastIdx].phases.contains { p in
                        p.runs.contains { $0.status == .running }
                    }
                    if hasRunningPhase {
                        for pi in session.turns[lastIdx].phases.indices {
                            for ri in session.turns[lastIdx].phases[pi].runs.indices {
                                if session.turns[lastIdx].phases[pi].runs[ri].status == .running {
                                    session.turns[lastIdx].phases[pi].runs[ri].status = .cancelled
                                    session.turns[lastIdx].phases[pi].runs[ri].error = "session restarted"
                                }
                            }
                        }
                        session.turns[lastIdx].awaitingAction = nil
                        session.turns[lastIdx].finished = true
                    }
                }
            }

        case "user":
            let text = (obj["text"] as? String) ?? ""
            let id = turnNum > 0 ? turnNum : ((session.turns.last?.id ?? 0) + 1)
            // Settle any previous unfinished turn just in case
            if let li = session.turns.indices.last, !session.turns[li].finished {
                session.turns[li].finished = true
                session.turns[li].awaitingAction = nil
            }
            session.turns.append(MultiAgentTurn(id: id, prompt: text, startedAt: ts))

        case "route":
            guard let ti = turnIndex(turnNum) else { return }
            let how = (obj["how"] as? String) ?? session.mode
            let why = (obj["why"] as? String) ?? ""
            let team = (obj["team"] as? [String]) ?? session.agents
            session.turns[ti].route = .init(how: how, why: why, team: team)

        case "plan_waves":
            guard let ti = turnIndex(turnNum),
                  let rawWaves = obj["waves"] as? [[String: Any]] else { return }
            session.turns[ti].waves = rawWaves.enumerated().map { idx, w in
                .init(
                    id: "\(turnNum)-w-\(idx)",
                    wave: (w["wave"] as? Int) ?? 1,
                    agent: (w["agent"] as? String) ?? "",
                    scope: (w["scope"] as? String) ?? "",
                    task: (w["task"] as? String) ?? ""
                )
            }

        case "phase":
            guard let ti = turnIndex(turnNum) else { return }
            let pid = (obj["phase_id"] as? String) ?? "\(turnNum)-p\(eventSeq)"
            let kind = (obj["kind"] as? String) ?? "round"
            let label = (obj["label"] as? String) ?? kind
            let round = (obj["round"] as? Int) ?? 0
            let total = (obj["total"] as? Int) ?? 0
            let agents = (obj["agents"] as? [String]) ?? []
            let initialRuns = agents.map { a in
                MultiAgentTurn.AgentRun(
                    phaseId: pid, agent: a, model: session.models[a], role: kind, status: .running,
                    startedAt: ts, elapsed: nil, verdict: nil, tools: [], preview: "", text: "", error: nil
                )
            }
            if let pi = session.turns[ti].phases.firstIndex(where: { $0.id == pid }) {
                session.turns[ti].phases[pi].label = label
            } else {
                session.turns[ti].phases.append(.init(
                    id: pid, kind: kind, label: label, round: round, total: total,
                    startedAt: ts, runs: initialRuns
                ))
            }

        case "agent_start":
            guard let ti = turnIndex(turnNum),
                  let pid = obj["phase_id"] as? String,
                  let agent = obj["agent"] as? String else { return }
            let role = (obj["role"] as? String) ?? ""
            let model = (obj["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? session.models[agent]
            if let model { session.models[agent] = model }
            guard let pi = ensurePhase(ti: ti, phaseId: pid, ts: ts) else { return }
            if let ri = session.turns[ti].phases[pi].runs.firstIndex(where: { $0.agent == agent }) {
                session.turns[ti].phases[pi].runs[ri].role = role
                if let model { session.turns[ti].phases[pi].runs[ri].model = model }
                session.turns[ti].phases[pi].runs[ri].startedAt = ts
                session.turns[ti].phases[pi].runs[ri].status = .running
            } else {
                session.turns[ti].phases[pi].runs.append(.init(
                    phaseId: pid, agent: agent, model: model, role: role, status: .running,
                    startedAt: ts, elapsed: nil, verdict: nil, tools: [], preview: "", text: "", error: nil
                ))
            }

        case "agent_model":
            guard let agent = obj["agent"] as? String,
                  let model = obj["model"] as? String, !model.isEmpty else { return }
            session.models[agent] = model
            if let ti = turnIndex(turnNum),
               let pid = obj["phase_id"] as? String, !pid.isEmpty,
               let pi = session.turns[ti].phases.firstIndex(where: { $0.id == pid }),
               let ri = session.turns[ti].phases[pi].runs.firstIndex(where: { $0.agent == agent }) {
                session.turns[ti].phases[pi].runs[ri].model = model
            }

        case "agent_tool":
            guard let ti = turnIndex(turnNum),
                  let pid = obj["phase_id"] as? String, !pid.isEmpty,
                  let agent = obj["agent"] as? String else { return }
            let tool = (obj["tool"] as? String) ?? "tool"
            let detail = (obj["detail"] as? String) ?? ""
            guard let pi = ensurePhase(ti: ti, phaseId: pid, ts: ts) else { return }
            let ri = ensureRun(ti: ti, pi: pi, phaseId: pid, agent: agent, ts: ts)
            session.turns[ti].phases[pi].runs[ri].tools.append(
                .init(id: "\(eventSeq)", tool: tool, detail: detail, at: ts)
            )

        case "agent_preview":
            guard let ti = turnIndex(turnNum),
                  let pid = obj["phase_id"] as? String, !pid.isEmpty,
                  let agent = obj["agent"] as? String,
                  let text = obj["text"] as? String else { return }
            guard let pi = ensurePhase(ti: ti, phaseId: pid, ts: ts) else { return }
            let ri = ensureRun(ti: ti, pi: pi, phaseId: pid, agent: agent, ts: ts)
            session.turns[ti].phases[pi].runs[ri].preview = text

        case "agent_done":
            guard let ti = turnIndex(turnNum),
                  let pid = obj["phase_id"] as? String, !pid.isEmpty,
                  let agent = obj["agent"] as? String else { return }
            guard let pi = ensurePhase(ti: ti, phaseId: pid, ts: ts) else { return }
            let ri = ensureRun(ti: ti, pi: pi, phaseId: pid, agent: agent, ts: ts)
            let rawStatus = (obj["status"] as? String) ?? "ok"
            session.turns[ti].phases[pi].runs[ri].status = MultiAgentTurn.AgentRun.Status(rawValue: rawStatus) ?? .ok
            if let m = obj["model"] as? String, !m.isEmpty {
                session.turns[ti].phases[pi].runs[ri].model = m
                session.models[agent] = m
            }
            if let el = obj["elapsed"] as? Int {
                session.turns[ti].phases[pi].runs[ri].elapsed = el
            }
            if let v = obj["verdict"] as? String, !v.isEmpty {
                session.turns[ti].phases[pi].runs[ri].verdict = v
            }
            if let t = obj["text"] as? String, !t.isEmpty {
                session.turns[ti].phases[pi].runs[ri].text = t
            }
            if let e = obj["error"] as? String, !e.isEmpty {
                session.turns[ti].phases[pi].runs[ri].error = e
            }

        case "diff":
            guard let ti = turnIndex(turnNum) else { return }
            let stat = (obj["stat"] as? String) ?? ""
            let patch = (obj["patch_path"] as? String) ?? ""
            guard !stat.isEmpty else { return }
            session.turns[ti].diffs.append(.init(id: "\(eventSeq)", stat: stat, patchPath: patch))

        case "consensus":
            guard let ti = turnIndex(turnNum) else { return }
            let title = (obj["title"] as? String) ?? "Merged Plan"
            let badge = (obj["badge"] as? String) ?? ""
            let text = (obj["text"] as? String) ?? ""
            let artifact = (obj["artifact"] as? String) ?? ""
            session.turns[ti].consensus = .init(title: title, badge: badge, text: text, artifact: artifact)

        case "awaiting_action":
            guard let ti = turnIndex(turnNum) else { return }
            let lead = (obj["lead"] as? String) ?? session.lead
            let agents = (obj["agents"] as? [String]) ?? session.agents
            let canReview = (obj["can_review"] as? Bool) ?? (agents.count >= 2)
            session.turns[ti].awaitingAction = .init(lead: lead, agents: agents, canReview: canReview)

        case "action_taken":
            guard let ti = turnIndex(turnNum) else { return }
            session.turns[ti].awaitingAction = nil
            let act = (obj["action"] as? String) ?? ""
            let by = (obj["by"] as? String) ?? ""
            let note = (obj["note"] as? String) ?? ""
            switch act {
            case "apply": session.turns[ti].takenAction = "Applying with \(by)"
            case "pair": session.turns[ti].takenAction = "Applying with \(by) + cross-review"
            case "steer": session.turns[ti].takenAction = note.isEmpty ? "Steering another round" : "Steered: \(note)"
            case "keep": session.turns[ti].takenAction = "Plan saved in context (not applied)"
            default: break
            }

        case "turn_done":
            guard let ti = turnIndex(turnNum) else { return }
            let status = (obj["status"] as? String) ?? "ok"
            session.turns[ti].awaitingAction = nil
            session.turns[ti].finished = true
            if status == "cancelled" {
                session.turns[ti].cancelled = true
            }

        case "notice":
            let level = (obj["level"] as? String) ?? "info"
            let text = (obj["text"] as? String) ?? ""
            guard !text.isEmpty else { return }
            let note = MultiAgentNotice(id: "\(eventSeq)", level: level, text: text, at: ts)
            if turnNum > 0, let ti = turnIndex(turnNum) {
                session.turns[ti].notices.append(note)
            } else {
                session.notices.append(note)
            }

        default:
            break
        }
    }

    private func turnIndex(_ turnNum: Int) -> Int? {
        if turnNum > 0, let idx = session.turns.firstIndex(where: { $0.id == turnNum }) {
            return idx
        }
        return session.turns.indices.last
    }

    private mutating func ensurePhase(ti: Int, phaseId: String, ts: Date) -> Int? {
        if let pi = session.turns[ti].phases.firstIndex(where: { $0.id == phaseId }) {
            return pi
        }
        session.turns[ti].phases.append(.init(
            id: phaseId, kind: "round", label: phaseId, round: 0, total: 0, startedAt: ts, runs: []
        ))
        return session.turns[ti].phases.count - 1
    }

    private mutating func ensureRun(ti: Int, pi: Int, phaseId: String, agent: String, ts: Date) -> Int {
        if let ri = session.turns[ti].phases[pi].runs.firstIndex(where: { $0.agent == agent }) {
            return ri
        }
        session.turns[ti].phases[pi].runs.append(.init(
            phaseId: phaseId, agent: agent, model: session.models[agent], role: "", status: .running,
            startedAt: ts, elapsed: nil, verdict: nil, tools: [], preview: "", text: "", error: nil
        ))
        return session.turns[ti].phases[pi].runs.count - 1
    }
}
