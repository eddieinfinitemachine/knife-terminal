import Testing
@testable import KnifeKit

@Suite struct TurnEndTests {
    @Test(arguments: [
        "All done.\n\nWant me to tag this release as v0.14.0 and push the tag?",
        "Were those answers yours, and should I clear them so the link starts fresh?",
        "Do you approve this prototype? Then I can start on the real page.",
        "Two options.\n\n**Which one do you want?**",
        "Should I use `a?b` here?",
    ]) func asks(_ s: String) { #expect(TurnEnd.asks(s)) }

    @Test(arguments: [
        "Merged and live.",
        "Why did it fail? The cache was stale.\n\nFixed, and the tests pass.",
        "Send this:\n\n> Can you add a skip rule?",
        "Ran it:\n\n```\nproceed?\n```",
        "See [the page](https://x.com/a?b=c) for the result.",
        "The regex is `a?`.",
        "",
    ]) func doesNot(_ s: String) { #expect(!TurnEnd.asks(s)) }

    @Test func noReply() { #expect(!TurnEnd.asks(nil)) }

    @Test func lastReply() {
        let tail = """
        cut off mid-line"}
        {"type":"assistant","message":{"content":[{"type":"text","text":"first"}]}}
        {"type":"assistant","message":{"content":[{"type":"text","text":"Merge it?"}]}}
        {"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"a sub-agent"}]}}
        {"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash"}]}}
        {"type":"user","message":{"content":"ok"}}
        """
        #expect(TurnEnd.lastReply(inTail: tail) == "Merge it?")
        #expect(TurnEnd.lastReply(inTail: "{}") == nil)
    }
}
