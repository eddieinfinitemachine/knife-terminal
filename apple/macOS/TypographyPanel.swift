import AppKit
import SwiftUI
import KnifeKit

/// The panel on the right: font, size and text color for the sidebar and the command line, and the icons'
/// color. Every control applies as it's used; "reset" on a section shows once something in it is changed.
struct TypographyPanel: View {
    @ObservedObject private var type = Typography.shared
    @ObservedObject private var theme = AppModel.shared.theme
    @AppStorage("typePanel") private var shown = false
    @AppStorage(FolderIcons.key) private var folderIcons = FolderIcons.emoji
    @AppStorage(AppIconChoice.key) private var appIcon = AppIconChoice.standard

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Color.clear.frame(height: 26) // titlebar
                HStack {
                    Text("typography").font(mono(11))
                    Spacer()
                    Button { shown = false } label: { Text("×").font(mono(13)).padding(.horizontal, 4).contentShape(Rectangle()) }
                        .buttonStyle(.plain).foregroundStyle(theme.muted)
                        .help("close  ⌥⌘,").accessibilityLabel("Close Typography")
                }
                sidebar
                commandLine
                icons
            }
            .padding(.horizontal, 12).padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // ─── Sections ───

    @ViewBuilder private var sidebar: some View {
        let p = type.prefs
        let base = theme.user.chromeSizes ? 13.0 : 11.0 // a tab row's size in this style
        section("sidebar", changed: p.sidebarFont != nil || p.sidebarScale != nil || p.sidebarDark != nil || p.sidebarLight != nil
                || p.sidebarLabels != nil || p.sidebarDetails != nil || p.sidebarLines != nil || p.sidebarSelection != nil) {
            type.prefs.sidebarFont = nil; type.prefs.sidebarScale = nil
            type.prefs.sidebarDark = nil; type.prefs.sidebarLight = nil
            type.prefs.sidebarLabels = nil; type.prefs.sidebarDetails = nil
            type.prefs.sidebarLines = nil; type.prefs.sidebarSelection = nil
        }
        fontRow("Sidebar font", families: Typography.families, system: "San Francisco", selection: $type.prefs.sidebarFont)
        sizeRow("Sidebar size", value: Binding(
            get: { (Double(type.sidebarScale) * base).rounded() },
            set: { type.prefs.sidebarScale = $0 == base ? nil : $0 / base }),
                range: (Typography.sidebarScales.lowerBound * base).rounded(.up)...(Typography.sidebarScales.upperBound * base).rounded(.down))
        colorRow("Sidebar text color", hex: theme.isDark ? $type.prefs.sidebarDark : $type.prefs.sidebarLight, unset: .labelColor)
        Text("opacity").font(mono(10)).foregroundStyle(theme.muted).padding(.top, 4)
        strengthRow("labels", $type.prefs.sidebarLabels, usual: Typography.Strength.labels, help: "tabs you’re not in, section and repo names")
        strengthRow("details", $type.prefs.sidebarDetails, usual: Typography.Strength.details, help: "counts, arrows, ages and hints")
        strengthRow("lines", $type.prefs.sidebarLines, usual: Typography.Strength.lines, help: "the rules between sections and beside the sidebar")
        // no higher: past this the highlight swallows the row's text
        strengthRow("selection", $type.prefs.sidebarSelection, usual: Typography.Strength.selection, to: 0.5, help: "the highlight behind the tab you’re in")
    }

    @ViewBuilder private var commandLine: some View {
        let p = type.prefs
        section("command line", changed: p.termFont != nil || theme.textSize != ThemeManager.defaultTextSize || p.termDark != nil || p.termLight != nil) {
            type.prefs.termFont = nil; type.prefs.termDark = nil; type.prefs.termLight = nil
            theme.textSize = ThemeManager.defaultTextSize
        }
        fontRow("Command line font", families: Typography.monoFamilies, system: "SF Mono", selection: $type.prefs.termFont)
        sizeRow("Command line size", value: Binding(get: { Double(theme.textSize) }, set: { theme.textSize = CGFloat($0) }),
                range: Double(ThemeManager.textSizes.lowerBound)...Double(ThemeManager.textSizes.upperBound))
        colorRow("Command line text color", hex: theme.isDark ? $type.prefs.termDark : $type.prefs.termLight,
                 unset: theme.nsColor(theme.current.foreground))
        note("Text a program colors itself keeps its own color.")
    }

    @ViewBuilder private var icons: some View {
        let own = type.prefs.iconTints?.count ?? 0
        section("icons", changed: own > 0 || type.prefs.iconTint != nil || folderIcons != .emoji || appIcon != .standard) {
            type.prefs.iconTint = nil; type.prefs.iconTints = nil
            folderIcons = .emoji; appIcon = .standard
        }
        row("folder") {
            Picker("Folder icons", selection: $folderIcons) { ForEach(FolderIcons.allCases, id: \.self) { Text($0.name) } }
                .labelsHidden().pickerStyle(.segmented)
        }
        if folderIcons == .symbols { iconColor(own: own) }
        if !Instance.isSecondary { // the second app is told apart by its icon
            row("app") {
                Picker("App icon", selection: $appIcon) { ForEach(AppIconChoice.allCases, id: \.self) { Text($0.name) } }
                    .labelsHidden().pickerStyle(.segmented)
                    .onChange(of: appIcon) { DockIcon.apply() }
            }
        }
    }

    @ViewBuilder private func iconColor(own: Int) -> some View {
        row("color") {
            Menu {
                Button("Same as Text") { type.prefs.iconTint = nil }
                ForEach(Tint.named, id: \.name) { t in
                    Button { type.prefs.iconTint = t.name } label: {
                        Label { Text(t.name) } icon: { Image(nsImage: Tint.dot(t.color)) }
                    }
                }
                Divider()
                Button("Custom Color…") {
                    ColorPick.shared.start(from: type.prefs.iconTint.flatMap(Tint.color), title: "Icon Color") { type.prefs.iconTint = $0 }
                }
            } label: { Text(type.prefs.iconTint ?? "Same as Text") }
            .labelStyle(.titleAndIcon)
            .accessibilityLabel("Icon color")
        }
        note("Right-click a folder’s icon in the sidebar to give it its own color." + (own > 0 ? " \(own) set." : ""))
    }

    // ─── Rows ───

    private func section(_ title: String, changed: Bool, reset: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1).padding(.top, 6)
            HStack {
                Text(title).font(mono(10)).foregroundStyle(theme.muted)
                Spacer()
                Button("reset", action: reset).buttonStyle(.plain).font(mono(10)).foregroundStyle(theme.muted)
                    .opacity(changed ? 1 : 0).disabled(!changed) // always laid out: nothing shifts
                    .accessibilityLabel("Reset \(title)")
            }
        }
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ control: () -> C) -> some View {
        HStack(spacing: 8) {
            Text(label).font(mono(11)).frame(width: 44, alignment: .leading)
            control().controlSize(.small)
            Spacer(minLength: 0)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(mono(10)).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
    }

    private func fontRow(_ name: String, families: [String], system: String, selection: Binding<String?>) -> some View {
        row("font") {
            Picker(name, selection: selection) {
                Text("Default").tag(String?.none)
                Text(system).tag(String?.some(Typography.system))
                Divider()
                ForEach(families, id: \.self) { Text($0).tag(String?.some($0)) }
                if let f = selection.wrappedValue, f != Typography.system, !families.contains(f) {
                    Text("\(f) (not installed)").tag(String?.some(f))
                }
            }
            .labelsHidden()
        }
    }

    private func sizeRow(_ name: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        row("size") {
            // whole points, without the tick marks a stepped Slider draws
            let whole = Binding(get: { value.wrappedValue }, set: { v in
                let r = v.rounded()
                if r != value.wrappedValue { value.wrappedValue = r }
            })
            Slider(value: whole, in: range) { Text(name) }.labelsHidden()
            Text("\(Int(value.wrappedValue)) pt").font(mono(11)).monospacedDigit().frame(width: 36, alignment: .trailing)
            Stepper(name, value: whole, in: range, step: 1).labelsHidden()
        }
    }

    /// In whole percent; back at `usual` it's unset again.
    private func strengthRow(_ label: String, _ value: Binding<Double?>, usual: Double, to top: Double = 1, help: String) -> some View {
        let percent = Binding<Double>(
            get: { ((value.wrappedValue ?? usual) * 100).rounded() },
            set: { v in
                let p = v.rounded()
                guard p != ((value.wrappedValue ?? usual) * 100).rounded() else { return }
                value.wrappedValue = p == (usual * 100).rounded() ? nil : p / 100
            })
        return HStack(spacing: 8) {
            Text(label).font(mono(11)).frame(width: 62, alignment: .leading)
            Slider(value: percent, in: 0...(top * 100)) { Text("Sidebar \(label) opacity") }.labelsHidden().controlSize(.small)
            Text("\(Int(percent.wrappedValue))%").font(mono(11)).monospacedDigit().frame(width: 36, alignment: .trailing)
        }
        .help(help)
    }

    /// `hex` is the current appearance's; `unset` is what shows while none is chosen.
    private func colorRow(_ name: String, hex: Binding<String?>, unset: NSColor) -> some View {
        let now = hex.wrappedValue.flatMap(NSColor.init(hex:))
        return row("color") {
            Button { ColorPick.shared.start(from: now ?? unset, title: name) { hex.wrappedValue = $0 } } label: {
                RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: now ?? unset))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.primary.opacity(0.35), lineWidth: 1))
                    .frame(width: 34, height: 16).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(name)
            Text(hex.wrappedValue ?? "default").font(mono(10)).foregroundStyle(theme.muted)
            if now != nil {
                Button("clear") { hex.wrappedValue = nil }.buttonStyle(.plain).font(mono(10)).foregroundStyle(theme.muted)
                    .accessibilityLabel("Clear \(name)")
            }
            Spacer(minLength: 0)
            Text(theme.isDark ? "in dark" : "in light").font(mono(10)).foregroundStyle(theme.faint)
                .help("light and dark each keep their own text color")
        }
    }
}
