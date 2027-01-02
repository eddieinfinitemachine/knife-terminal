import Foundation

// ─── Is a finished turn waiting on the person? ───
// "done" and "needs you" both follow a Stop. The agent's own last words tell them apart: a question in
// the closing paragraph. Free and immediate; it misses asks with no question mark ("merging is yours to
// do"), which the sidebar's optional second look (RecapWriter's `waiting`) catches.

public enum TurnEnd {
    /// The reply's closing paragraph asks something. Code and quoted text (a draft to send someone) don't count.
    public static func asks(_ reply: String?) -> Bool {
        guard var text = reply else { return false }
        text = text.replacing(#/(?s)```.*?(```|$)/#, with: "")
        text = text.replacing(#/`[^`\n]*`/#, with: "x")
        text = text.replacing(#/\]\([^)\n]*\)/#, with: "]")   // a link's address can hold a "?"
        let paragraphs = text.split(separator: #/\n[ \t]*\n/#)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix(">") }
        guard let last = paragraphs.last else { return false }
        return last.contains(#/\?[*_)"”’]*(\s|$)/#)
    }

    /// The agent's last words in the tail of a Claude transcript; nil when the tail holds none.
    public static func lastReply(inTail tail: String) -> String? {
        for line in tail.split(separator: "\n").reversed() where line.contains("\"assistant\"") {
            guard let j = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  j["type"] as? String == "assistant", j["isSidechain"] as? Bool != true,
                  let content = (j["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            let text = content.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        }
        return nil
    }
}
