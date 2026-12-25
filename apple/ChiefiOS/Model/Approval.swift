import Foundation
import KnifeKit
import LocalAuthentication

// ─── Approving ───
// The only place in the app that can write `approved = true`. It takes an `ApprovalProof`, and a proof can only be made
// here, by a successful Face ID / passcode check for that exact request. Speaking, typing, a notification or an App
// Intent have no way to get one.

/// Proof that he authenticated for one approval, word for word.
struct ApprovalProof {
    fileprivate let requestId: String
    fileprivate let exact: String
}

@MainActor
protocol ApprovalGate {
    /// False when neither Face ID nor a passcode is set up.
    var isSetUp: Bool { get }
    func check(reason: String) async -> Bool
}

struct DeviceGate: ApprovalGate {
    var isSetUp: Bool { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }
    func check(reason: String) async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}

enum Approval {
    /// The text he is approving, or nil when the request came without it: then there is nothing to approve.
    static func exact(_ m: TalkMessage) -> String? {
        guard m.kind == .approval, let e = m.payload.exact, !e.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return e
    }

    @MainActor
    static func authenticate(_ m: TalkMessage, gate: ApprovalGate) async -> ApprovalProof? {
        guard let exact = exact(m), gate.isSetUp else { return nil }
        let title = m.payload.approvalTitle ?? m.text
        guard await gate.check(reason: title.isEmpty ? labels(m).approve : title) else { return nil }
        return ApprovalProof(requestId: m.id, exact: exact)
    }

    /// nil when the request is not the one he authenticated for, or its text changed since.
    static func approve(_ m: TalkMessage, proof: ApprovalProof, now: Date) -> TalkMessage? {
        guard proof.requestId == m.id, let exact = exact(m), exact == proof.exact else { return nil }
        var payload = TalkPayload()
        payload.approved = true
        payload.exact = exact
        return answer(m, text: labels(m).approve, payload: payload, now: now)
    }

    static func decline(_ m: TalkMessage, now: Date) -> TalkMessage {
        var payload = TalkPayload()
        payload.approved = false
        return answer(m, text: labels(m).decline, payload: payload, now: now)
    }

    static func choose(_ choice: String, for m: TalkMessage, now: Date) -> TalkMessage {
        var payload = TalkPayload()
        payload.choice = choice
        return answer(m, text: choice, payload: payload, now: now)
    }

    /// One button answer per question: its id comes from the question's, so a second tap is the same record.
    private static func answer(_ m: TalkMessage, text: String, payload: TalkPayload, now: Date) -> TalkMessage {
        TalkMessage(id: m.id + ".answer", threadId: m.threadId, role: .you, kind: .answer, text: text, payload: payload, replyTo: m.id, createdAt: now)
    }

    static func labels(_ m: TalkMessage) -> (approve: String, decline: String, done: String) {
        let title = (m.payload.approvalTitle ?? m.text).lowercased()
        switch m.payload.actionKind {
        case "send":
            if title.contains("email") { return ("Send Email", "Don’t Send", "You approved sending this") }
            if title.contains("message") || title.contains("slack") { return ("Send Message", "Don’t Send", "You approved sending this") }
            return ("Send", "Don’t Send", "You approved sending this")
        case "deploy": return ("Deploy", "Don’t Deploy", "You approved this deploy")
        case "spend": return ("Pay", "Don’t Pay", "You approved this payment")
        case "merge": return ("Merge", "Don’t Merge", "You approved this merge")
        case "delete": return ("Delete", "Don’t Delete", "You approved deleting this")
        case "schema": return ("Change Database", "Don’t Change", "You approved this database change")
        default: return ("Allow", "Don’t Allow", "You allowed this")
        }
    }

    /// Commands and queries are shown in a fixed-width face, letters and posts as text.
    static func isCode(_ m: TalkMessage) -> Bool { m.payload.actionKind != "send" && m.payload.actionKind != "spend" }
}
