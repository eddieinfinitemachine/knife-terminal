import Foundation

// ─── The two looks that are a matter of taste: folder icons, and the app's own icon ───
// Kept per device under `key`. Set in Typography (⌥⌘,) on the Mac and in Settings on the iPhone.

/// How a folder's icon is drawn, on the Mac and on the phone.
public enum FolderIcons: String, CaseIterable, Sendable {
    case emoji, symbols
    public static let key = "folderIcons"
    public var name: String { self == .emoji ? "Emoji" : "Symbols" }

    /// For the places that aren't views.
    public static var current: FolderIcons { UserDefaults.standard.string(forKey: key).flatMap(Self.init) ?? .emoji }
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
