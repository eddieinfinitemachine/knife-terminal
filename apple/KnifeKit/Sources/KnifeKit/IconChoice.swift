import Foundation

// ─── The looks that are a matter of taste: folder icons, the app's own icon, and the phone's session titles and terminal keys ───
// Kept per device under `key`. Set in Typography (⌥⌘,) on the Mac and in Settings on the iPhone.

/// How a folder's icon is drawn, on the Mac and on the phone.
public enum FolderIcons: String, CaseIterable, Sendable {
    case emoji, symbols
    public static let key = "folderIcons"
    public var name: String { self == .emoji ? "Emoji" : "Symbols" }

    /// For the places that aren't views.
    public static var current: FolderIcons { UserDefaults.standard.string(forKey: key).flatMap(Self.init) ?? .emoji }
}

/// Which side the phone's session titles are on: by the dots on the right, or under their repo's name.
public enum SessionTitles: String, CaseIterable, Sendable {
    case right, left
    public static let key = "sessionTitles"
    public var name: String { self == .right ? "Right" : "Left" }
}

/// The phone's row of terminal keys (Esc, Tab, arrows…): always above the message box, or behind a button there.
public enum TerminalKeys: String, CaseIterable, Sendable {
    case always, onTap
    public static let key = "terminalKeys"
    /// Whether the button last showed the row or hid it.
    public static let openKey = "terminalKeysOpen"
    public var name: String { self == .always ? "Always" : "On Tap" }
}

/// The app's icon. `standard` is the one it's built with.
public enum AppIconChoice: String, CaseIterable, Sendable {
    case standard, black
    public static let key = "appIcon"
    public var name: String { self == .standard ? "White" : "Black" }
    /// Its name in the asset catalog; nil for the built-in one.
    public var asset: String? { self == .black ? "AppIconBlack" : nil }

    public static var current: AppIconChoice { UserDefaults.standard.string(forKey: key).flatMap(Self.init) ?? .standard }
}
