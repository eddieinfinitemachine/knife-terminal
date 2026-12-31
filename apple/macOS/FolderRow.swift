import SwiftUI
import KnifeKit

// ─── A folder's row in the sidebar: its name, how many tabs, and what Chief has to say about it ───

/// A click opens the folder's Chief, or its watcher; the chevron folds it (where there is neither, as in a group
/// of plain shells, the whole row folds). Everything is always laid out, so nothing moves on hover or when Chief says something.
/// `plus` is the hover target of the "+" at its end, which the sidebar owns.
struct FolderRow<Dot: View, Plus: View>: View, SidebarType {
    let name: String
    var emoji: String?
    var path: String? = nil
    let count: Int
    let folded: Bool
    let hovered: Bool
    /// nil: a click folds.
    let open: (() -> Void)?
    /// `open` is its watcher, not its Chief.
    var watches = false
    let selected: Bool
    let note: ChiefFolderNote?
    let indent: CGFloat
    /// Straight under a tier header, so it sits closer.
    var underTier = false
    let fold: () -> Void
    /// The status of the tabs a folded folder hides.
    @ViewBuilder let foldedDot: () -> Dot
    @ViewBuilder let plus: () -> Plus
    @ObservedObject private var theme = AppModel.shared.theme

    private let above: CGFloat = 5, below: CGFloat = 4

    var body: some View {
        let user = theme.user, zach = user.sectionRules || user.rightTitles
        VStack(alignment: .leading, spacing: 0) {
            if user.sectionRules { Rectangle().fill(Typography.shared.sidebarLine).frame(height: 1).padding(.leading, 10 + indent).padding(.trailing, 12) }
            HStack(spacing: 0) {
                Button(action: open ?? fold) {
                    HStack(spacing: user.rightTitles ? 6 : 4) {
                        if let emoji { FolderSymbol(emoji: emoji, path: path, size: 11, name: name, emojiWidth: 16) }
                        Text(name).lineLimit(1).truncationMode(.tail)
                            .foregroundStyle(selected ? AnyShapeStyle(.primary) : zach ? labelInk(theme.muted) : labelInk())
                        Text("\(count)").foregroundStyle(zach ? detailInk(theme.faint) : detailInk()).fixedSize()
                    }
                    .padding(.leading, 10 + indent)
                    .modifier(RowTall(above: above, below: below))
                }
                .buttonStyle(.plain)
                .layoutPriority(1) // the name has what the words at the end leave, and shortens before they do
                .help(open == nil ? (folded ? "Show these tabs" : "Hide these tabs") : watches ? "A Claude that watches the live tabs in \(name) and tells you about conflicts and insights" : "Open Chief for \(name): give it a job here, or see what it is doing")
                .accessibilityLabel(open == nil ? name : "\(name), \(watches ? "watch with Claude" : "open Chief")")
                .accessibilityValue([note?.words, folded ? "folded" : nil].compactMap { $0 }.joined(separator: ", "))
                .accessibilityAction(named: folded ? "Unfold" : "Fold", fold)

                Button(action: fold) {
                    Text(folded ? "▸" : "▾").foregroundStyle(labelInk(theme.muted))
                        .opacity(folded || hovered ? 1 : 0)
                        .frame(width: 28)
                        .modifier(RowTall(above: above, below: below))
                }
                .buttonStyle(.plain)
                .help(folded ? "Show the tabs in \(name)" : "Hide the tabs in \(name)")
                .accessibilityLabel(folded ? "Unfold \(name)" : "Fold \(name)")

                HStack(spacing: user.rightTitles ? 6 : 4) {
                    Spacer(minLength: 0)
                    if let note {
                        Text(note.words).font(ui(zach ? 10.5 : 9, bold: note.needsYou)).fixedSize()
                            .foregroundStyle(note.needsYou ? theme.tabActive : labelInk(theme.muted))
                    }
                    if !user.rightTitles { dot }
                    Text("+").font(ui(12)).fixedSize().frame(height: 11).foregroundStyle(labelInk()).opacity(hovered ? 1 : 0)
                    if user.rightTitles { dot } // last, in the rows' dot column
                }
                .padding(.trailing, zach ? 12 : 10)
                .modifier(RowTall(above: above, below: below))
                .onTapGesture(perform: open ?? fold)
                .accessibilityHidden(true) // the row's own button says it
            }
            .font(ui(user.sectionRules || user.chromeSizes ? 11.5 : 10))
            .fixedSize(horizontal: false, vertical: true)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(selected ? Typography.shared.sidebarSelection(theme.isDark ? 0.14 : 0.10) : .clear)
                    .padding(.horizontal, 4).padding(.vertical, 1)
            )
            .overlay(alignment: .trailing, content: plus)
        }
        .padding(.top, user.sectionRules ? (underTier ? 1 : 5) : 4)
    }

    /// Chief's dot, or the folded tabs' when theirs is louder.
    @ViewBuilder
    private var dot: some View {
        if theme.user.zachDots {
            Color.clear.frame(width: 16, height: 8).overlay { // the rows' dot column, there with or without a dot
                if let note, note.needsYou || !folded { ZachDot(dot: note.needsYou ? .needsInput : note.words == "working" ? .working : .idle) } else { foldedDot() }
            }
        } else if let note, note.needsYou || !folded {
            Circle().fill(note.needsYou ? AnyShapeStyle(theme.attentionColor) : note.words == "working" ? AnyShapeStyle(theme.accentColor) : labelInk(theme.muted)).frame(width: 6, height: 6)
        } else {
            foldedDot()
        }
    }
}

/// The row's full height is what a click hits.
private struct RowTall: ViewModifier {
    let above: CGFloat, below: CGFloat
    func body(content: Content) -> some View {
        content.padding(.top, above).padding(.bottom, below).frame(maxHeight: .infinity).contentShape(Rectangle())
    }
}
