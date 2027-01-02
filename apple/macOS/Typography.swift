import AppKit
import SwiftUI
import KnifeKit

// ─── Typography: the sidebar's and the command line's font, size and text color, and the folder icons' colors ───
// Set in the panel on the right (Knife Terminal › Typography…, ⌥⌘,). Everything is "unset" until chosen, and
// unset means the style profile's own look, so a fresh install draws as before.
// The command line's size isn't here: it's ThemeManager.textSize, the one View › Bigger Text already steps.

@MainActor
final class Typography: ObservableObject {
    static let shared = Typography()

    struct Prefs: Codable, Equatable {
        var sidebarFont: String?      // a family name, or Typography.system
        var sidebarScale: Double?     // times the style's own sizes
        var termFont: String?
        // Text colors ("#RRGGBB") are kept per appearance: one that reads on dark vanishes on light.
        var sidebarDark: String?, sidebarLight: String?
        var termDark: String?, termLight: String?
        // How strongly the sidebar's quieter parts are drawn, 0–1 (see `Strength`).
        var sidebarLabels: Double?, sidebarDetails: Double?, sidebarLines: Double?, sidebarSelection: Double?
        var iconTint: String?         // icons without a color of their own; a Tint name or "#RRGGBB"
        var iconTints: [String: String]?   // TabGroupID key (a repo's clones share one) → tint
        var projectTints: [String: String]?   // the same keys → the color behind the whole project in the sidebar
    }

    static let system = ".system"     // San Francisco; SF Mono on the command line
    static let sidebarScales: ClosedRange<Double> = 0.8...2
    private static let defaultsKey = "typography"

    var saves = true                  // off in `--qa type`, which tries settings on without keeping them
    @Published var prefs: Prefs {
        didSet {
            guard prefs != oldValue else { return }
            if saves { UserDefaults.standard.set(try? JSONEncoder().encode(prefs), forKey: Self.defaultsKey) }
            let theme = AppModel.shared.theme
            if prefs.termFont != oldValue.termFont || prefs.termDark != oldValue.termDark || prefs.termLight != oldValue.termLight {
                theme.restyleAll()
            }
            theme.objectWillChange.send() // the sidebar's rows watch the theme
        }
    }

    private init() {
        prefs = UserDefaults.standard.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(Prefs.self, from: $0) } ?? Prefs()
    }

    // ─── Sidebar ───

    var sidebarScale: CGFloat {
        CGFloat(min(max(prefs.sidebarScale ?? 1, Self.sidebarScales.lowerBound), Self.sidebarScales.upperBound))
    }

    /// `ui(size)` as the sidebar draws it.
    func sidebar(_ size: CGFloat, bold: Bool = false) -> Font {
        let size = size * sidebarScale
        guard let family = prefs.sidebarFont else { return ui(size, bold: bold) }
        if family != Self.system, let face = Self.face(family, bold: bold) { return Font.custom(face, size: size) }
        return .system(size: size, weight: bold ? .medium : .regular)
    }

    /// The same regular face for AppKit, to measure with.
    func sidebarNSFont(_ size: CGFloat) -> NSFont {
        let size = size * sidebarScale
        let name: String? = if let family = prefs.sidebarFont {
            family == Self.system ? nil : Self.face(family, bold: false)
        } else {
            AppModel.shared.theme.user.chromeFont?.regular ?? "HelveticaNowText-Regular"
        }
        return name.flatMap { NSFont(name: $0, size: size) } ?? .systemFont(ofSize: size)
    }

    var sidebarColor: Color? {
        (AppModel.shared.theme.isDark ? prefs.sidebarDark : prefs.sidebarLight).flatMap(NSColor.init(hex:)).map { Color(nsColor: $0) }
    }
    /// What the quieter parts are drawn at in the system's own look, as a share of the main text (which is
    /// itself 85% ink): where the panel's sliders start. Unset draws the system styles, not these.
    enum Strength { static let labels = 0.65, details = 0.3, lines = 0.12, selection = 0.16 }

    /// The sidebar's `.primary`, `.secondary` and `.tertiary`.
    var sidebarLevels: (AnyShapeStyle, AnyShapeStyle, AnyShapeStyle) {
        let text = sidebarColor ?? .primary
        func level(_ strength: Double?, _ system: HierarchicalShapeStyle) -> AnyShapeStyle {
            strength.map { AnyShapeStyle(text.opacity($0)) } ?? AnyShapeStyle(system)
        }
        return (sidebarColor.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary),
                level(prefs.sidebarLabels, .secondary), level(prefs.sidebarDetails, .tertiary))
    }
    /// The dimmer text said outright, `usual` until its slider is moved. A bare `Text` needs this: it works out
    /// `.secondary` and `.tertiary` from its own color and never sees the levels set above it.
    func labelInk(_ usual: AnyShapeStyle = AnyShapeStyle(.secondary)) -> AnyShapeStyle {
        prefs.sidebarLabels == nil ? usual : sidebarLevels.1
    }
    func detailInk(_ usual: AnyShapeStyle = AnyShapeStyle(.tertiary)) -> AnyShapeStyle {
        prefs.sidebarDetails == nil ? usual : sidebarLevels.2
    }
    /// The same two for the places that need a Color, and so can't take a level.
    var sidebarSecondary: Color {
        if let s = prefs.sidebarLabels { return (sidebarColor ?? .primary).opacity(s) }
        return sidebarColor?.opacity(0.6) ?? .secondary
    }
    var sidebarTertiary: Color {
        if let s = prefs.sidebarDetails { return (sidebarColor ?? .primary).opacity(s) }
        return sidebarSecondary.opacity(0.6)
    }
    var sidebarLine: Color { .primary.opacity(prefs.sidebarLines ?? Strength.lines) }
    /// The highlight behind the selected row; `usual` where a row's own differs from the tab rows'.
    func sidebarSelection(_ usual: Double = Strength.selection) -> Color { .primary.opacity(prefs.sidebarSelection ?? usual) }

    /// A family's PostScript name in regular or bold; nil when it isn't installed (any more).
    private static var faces: [String: String?] = [:]
    private static func face(_ family: String, bold: Bool) -> String? {
        let key = "\(family)|\(bold)"
        if let hit = faces[key] { return hit }
        let name = NSFontManager.shared.font(withFamily: family, traits: bold ? .boldFontMask : [], weight: bold ? 9 : 5, size: 12)?.fontName
        faces[key] = .some(name)
        return name
    }

    // ─── Command line ───

    func termFont(size: CGFloat, styleFont: String?) -> NSFont {
        guard let family = prefs.termFont else { return ThemeManager.termFont(size: size, preferred: styleFont) }
        if family == Self.system { return .monospacedSystemFont(ofSize: size, weight: .regular) }
        return ThemeManager.termFont(size: size, preferred: Self.face(family, bold: false) ?? styleFont)
    }

    func termColor(dark: Bool) -> NSColor? { (dark ? prefs.termDark : prefs.termLight).flatMap(NSColor.init(hex:)) }

    // ─── Folder icons ───

    private static var iconKeys: [String: String] = [:]
    /// What an icon's color is filed under: the folder's repo, so its tabs, worktrees and project row match.
    /// Worked out once per path, since rows ask on every render.
    static func iconKey(_ path: String?) -> String {
        guard let path else { return TabGroupID.shell.key }
        if let hit = iconKeys[path] { return hit }
        let key = TabGroupID.of(cwd: path).key
        iconKeys[path] = key
        return key
    }

    typealias Tints = WritableKeyPath<Prefs, [String: String]?>

    func setTint(_ tint: String?, for key: String, in tints: Tints) {
        var all = prefs[keyPath: tints] ?? [:]
        all[key] = tint
        prefs[keyPath: tints] = all.isEmpty ? nil : all
    }

    /// An icon's color: its own, else its project's, else the one for all icons.
    func tint(_ key: String) -> Color? {
        (prefs.iconTints?[key] ?? prefs.projectTints?[key] ?? prefs.iconTint).flatMap(Tint.color).map { Color(nsColor: $0) }
    }

    /// What's drawn behind a project's header, tabs and row; clear until it's given a color. Faint, so the
    /// text, the status dots and the selected row still read on it.
    func projectWash(_ key: String) -> Color {
        guard let c = prefs.projectTints?[key].flatMap(Tint.color) else { return .clear }
        return Color(nsColor: c).opacity(0.18)
    }

    // ─── Fonts to choose from ───

    static let families = NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") }.sorted()
    static let monoFamilies: [String] = {
        let names = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []
        return Set(names.compactMap { NSFont(name: $0, size: 12)?.familyName }).filter { !$0.hasPrefix(".") }.sorted()
    }()
}

/// The icon and project colors on offer. System colors, so each shifts with light and dark.
enum Tint {
    static let named: [(name: String, color: NSColor)] = [
        ("Red", .systemRed), ("Orange", .systemOrange), ("Yellow", .systemYellow), ("Green", .systemGreen), ("Mint", .systemMint),
        ("Teal", .systemTeal), ("Cyan", .systemCyan), ("Blue", .systemBlue), ("Indigo", .systemIndigo), ("Purple", .systemPurple),
        ("Pink", .systemPink), ("Brown", .systemBrown), ("Gray", .systemGray),
    ]

    static func color(_ tint: String) -> NSColor? { NSColor(hex: tint) ?? named.first { $0.name == tint }?.color }

    /// A filled dot for a menu item, in color (a template image would come out in the menu's ink).
    static func dot(_ color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { r in
            color.setFill()
            NSBezierPath(ovalIn: r.insetBy(dx: 0.5, dy: 0.5)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}

extension NSColor {
    /// "#RRGGBB"; nil for anything else.
    convenience init?(hex: String) {
        guard hex.count == 7, hex.hasPrefix("#"), let v = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }

    var hex: String? {
        guard let c = usingColorSpace(.sRGB) else { return nil }
        let v = [c.redComponent, c.greenComponent, c.blueComponent].map { Int((min(max($0, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", v[0], v[1], v[2])
    }
}

/// The system color panel, handed to one owner at a time. Not SwiftUI's ColorPicker: its wells share this
/// same panel, so a color picked for an icon could land on whichever well was used last.
@MainActor
final class ColorPick: NSObject {
    static let shared = ColorPick()
    private var chosen: ((String) -> Void)?

    func start(from color: NSColor?, title: String, _ chosen: @escaping (String) -> Void) {
        let panel = NSColorPanel.shared
        panel.setTarget(nil); panel.setAction(nil) // setting the color below would report to the last owner
        panel.showsAlpha = false
        panel.isContinuous = true
        if let color { panel.color = color }
        self.chosen = chosen
        panel.title = title
        panel.setTarget(self); panel.setAction(#selector(changed(_:)))
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func changed(_ panel: NSColorPanel) { if let hex = panel.color.hex { chosen?(hex) } }
}

// ─── Drawing with it ───

/// A view that belongs to the sidebar. Its `ui(…)` and `mono(…)` are these, which carry the sidebar's font
/// and size, in place of the global ones the rest of the window uses.
@MainActor protocol SidebarType {}
extension SidebarType {
    func ui(_ size: CGFloat, bold: Bool = false) -> Font { Typography.shared.sidebar(size, bold: bold) }
    func mono(_ size: CGFloat, bold: Bool = false) -> Font { Typography.shared.sidebar(size, bold: bold) }
    func labelInk(_ usual: AnyShapeStyle = AnyShapeStyle(.secondary)) -> AnyShapeStyle { Typography.shared.labelInk(usual) }
    func detailInk(_ usual: AnyShapeStyle = AnyShapeStyle(.tertiary)) -> AnyShapeStyle { Typography.shared.detailInk(usual) }
}

/// The sidebar's text levels over everything in it. One modifier whatever is set: switching between two would
/// rebuild the sidebar and lose its search and scroll.
struct SidebarInk: ViewModifier {
    @ObservedObject private var type = Typography.shared

    func body(content: Content) -> some View {
        let (text, labels, details) = type.sidebarLevels
        content.foregroundStyle(text, labels, details).environment(\.inSidebar, true)
    }
}

/// Set on the sidebar for the pieces it shares with the board (ZachLabel, FolderSymbol).
private struct InSidebarKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var inSidebar: Bool {
        get { self[InSidebarKey.self] }
        set { self[InSidebarKey.self] = newValue }
    }
}

/// The app's icon while it runs (Typography › icons). macOS keeps no alternate icon for an app that has
/// quit, so the Dock and the Finder show the built-in one again then.
@MainActor
enum DockIcon {
    static func apply() {
        guard !Instance.isSecondary else { return } // the second app is told apart by its icon
        NSApp.applicationIconImage = AppIconChoice.current.asset.flatMap { NSImage(named: $0) } // nil: the built-in one
    }
}

/// A folder's icon: its emoji, or the SF Symbol for it in the folder's own color (Typography › icons).
/// Right-click a symbol to choose the color.
struct FolderSymbol: View {
    let emoji: String
    let path: String?
    var size: CGFloat = 12
    var name: String? = nil     // what the color panel's title calls it
    var emojiWidth: CGFloat? = nil  // a column for the emoji, at scale 1
    var own: String? = nil      // an SF Symbol of the row's own instead of its folder's, whichever icons are on
    @ObservedObject private var type = Typography.shared
    @Environment(\.inSidebar) private var inSidebar
    @AppStorage(FolderIcons.key) private var icons = FolderIcons.emoji

    var body: some View {
        let scale = inSidebar ? type.sidebarScale : 1
        switch own == nil ? icons : .symbols {
        case .emoji: Text(emoji).font(.system(size: size * scale)).frame(width: emojiWidth.map { $0 * scale })
        case .symbols: symbol(size * scale)
        }
    }

    private func symbol(_ size: CGFloat) -> some View {
        let key = Typography.iconKey(path)
        return Image(systemName: own ?? Emoji.symbol(for: emoji))
            .font(.system(size: size))
            .foregroundStyle(type.tint(key).map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary))
            .frame(width: size * 1.5) // one width for every symbol, so names line up
            .contentShape(Rectangle())
            .contextMenu { TintItems(title: "Icon Color", tints: \.iconTints, key: key, name: name) }
            .accessibilityHidden(true)
    }
}

/// The colors, the one in use ticked. Its own view: the body runs when the menu opens, not on every row render.
struct TintItems: View {
    let title: String
    let tints: Typography.Tints
    let key: String
    var name: String? = nil
    @ObservedObject private var type = Typography.shared

    var body: some View {
        let own = type.prefs[keyPath: tints]?[key]
        Picker(title, selection: Binding(get: { own ?? "" }, set: { type.setTint($0.isEmpty ? nil : $0, for: key, in: tints) })) {
            Text("Default").tag("")
            ForEach(Tint.named, id: \.name) { t in
                Label { Text(t.name) } icon: { Image(nsImage: Tint.dot(t.color)) }.tag(t.name)
            }
            if let own, let c = NSColor(hex: own) {
                Label { Text(own) } icon: { Image(nsImage: Tint.dot(c)) }.tag(own)
            }
        }
        .pickerStyle(.inline)
        .labelStyle(.titleAndIcon)
        Divider()
        Button("Custom Color…") {
            ColorPick.shared.start(from: own.flatMap(Tint.color), title: title + (name.map { ": " + $0 } ?? "")) {
                Typography.shared.setTint($0, for: key, in: tints)
            }
        }
    }
}

/// The same, as a submenu of a row's own right-click.
struct IconColorMenu: View {
    let path: String?
    var name: String? = nil
    @AppStorage(FolderIcons.key) private var icons = FolderIcons.emoji

    var body: some View {
        if icons == .symbols { // an emoji has its own
            Menu("Icon Color") { TintItems(title: "Icon Color", tints: \.iconTints, key: Typography.iconKey(path), name: name) }
        }
    }
}

/// The color behind a whole project, as a submenu of its header's, its tabs' and its row's right-click.
struct ProjectColorMenu: View {
    let key: String             // TabGroupID.key
    var name: String? = nil
    var title = "Project Color"   // or "Folder Color"

    var body: some View {
        Menu(title) { TintItems(title: title, tints: \.projectTints, key: key, name: name) }
    }
}
