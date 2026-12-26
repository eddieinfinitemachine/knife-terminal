import XCTest
@testable import KnifeKit
#if canImport(AppKit)
import AppKit
#endif

final class FolderSymbolsTests: XCTestCase {
    /// Every emoji a folder can get has a symbol, so none falls back to the plain folder unnoticed.
    func testEveryEmojiHasASymbol() {
        let all = Set(Emoji.keys.map(\.1) + Emoji.fallback)
        XCTAssertEqual(all.filter { Emoji.symbols[$0] == nil }, [])
    }

    #if canImport(AppKit)
    /// A misspelled name draws nothing at all.
    func testEverySymbolExists() {
        let missing = Set(Emoji.symbols.values).filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }
        XCTAssertEqual(missing, [])
    }
    #endif

    func testUnknownEmojiIsAFolder() {
        XCTAssertEqual(Emoji.symbol(for: "🫥"), "folder")
        XCTAssertEqual(Emoji.symbol(for: Emoji.forPath("/x/email-tool")), "envelope")
    }
}
