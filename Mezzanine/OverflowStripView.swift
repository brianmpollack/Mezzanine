//
//  OverflowStripView.swift
//  Mezzanine
//
//  The floating strip of hidden menu bar icons.
//

import Combine
import SwiftUI

/// Backs the strip so captured glyphs can replace the placeholder app icons as
/// they arrive, and refresh underneath the user while the strip is open.
@MainActor
final class StripModel: ObservableObject {
    @Published private(set) var items: [MenuBarItem] = []
    @Published private(set) var glyphs: [String: NSImage] = [:]
    /// Opened from the keyboard or VoiceOver rather than a click, so the strip
    /// starts with an item selected for Return to open.
    @Published var openedWithKeyboard = false
    /// Whether the menu bar is currently drawn dark. Captured glyphs are
    /// colored for the bar they came from (white on a dark bar, black on a
    /// light one), so the strip has to match it to keep them legible.
    @Published var menuBarIsDark = true

    /// Replaces the list, dropping glyphs that belong to items no longer in
    /// it, so a departed item's picture can't linger in the cache.
    func setItems(_ newItems: [MenuBarItem]) {
        items = newItems
        let ids = Set(newItems.map(\.id))
        if glyphs.keys.contains(where: { !ids.contains($0) }) {
            glyphs = glyphs.filter { ids.contains($0.key) }
        }
    }

    /// Merges a capture round. Merging rather than replacing means an item that
    /// failed this round keeps the glyph it had instead of flickering back to
    /// its app icon; items that left the list mid-round are ignored.
    func mergeGlyphs(_ captured: [String: NSImage]) {
        let ids = Set(items.map(\.id))
        glyphs.merge(captured.filter { ids.contains($0.key) }) { _, new in new }
    }
}

struct OverflowStripView: View {
    @ObservedObject var model: StripModel
    /// Called with the chosen item and its cell's frame in the window, so the
    /// menu can drop from under the cell.
    let onSelect: (MenuBarItem, CGRect?) -> Void
    /// Called for VoiceOver's Show Menu, its stand-in for a right-click. A
    /// right-click with the pointer comes through `onSelect` like any click;
    /// the panel says which button it was.
    let onSecondarySelect: (MenuBarItem, CGRect?) -> Void

    /// Past this many icons the strip stops growing and starts scrolling.
    private static let maxVisibleIcons = 14
    /// Dimensions measured off the Bartender Bar: a 33pt-tall row with roughly
    /// 38pt per icon, so it reads as a continuation of the menu bar rather than
    /// a popover.
    private static let barHeight: CGFloat = 33
    /// The narrowest a cell gets. Wider items (text, meters) widen their own
    /// cell instead of being squeezed into this.
    private static let cellWidth: CGFloat = 38
    private static let cellPadding: CGFloat = 6
    private static let cellSpacing: CGFloat = 2
    private static let stripPadding: CGFloat = 8
    private static let glyphHeight: CGFloat = 18
    /// Keeps one runaway item (a long scrolling ticker) from taking the strip.
    private static let maxGlyphWidth: CGFloat = 160
    private static let cornerRadius: CGFloat = 9

    @State private var hoveredID: String?
    /// The keyboard's current item: arrows move it, Return opens it.
    @State private var selectedID: String?
    @State private var cellFrames: [String: CGRect] = [:]
    @FocusState private var isFocused: Bool
    /// Where VoiceOver's cursor is. Kept on the keyboard selection, so moving
    /// it with the arrows reads each item out as it's reached.
    @AccessibilityFocusState private var voiceOverFocus: String?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Group {
            if model.items.isEmpty {
                Text("No hidden menu bar icons")
                    .font(.system(size: 12))
                    .foregroundStyle(contrast == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .padding(.horizontal, 14)
                    .frame(height: Self.barHeight)
            } else {
                ScrollViewReader { scroller in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Self.cellSpacing) {
                            ForEach(model.items) { item in
                                iconCell(for: item)
                            }
                        }
                        .padding(.horizontal, Self.stripPadding)
                    }
                    .frame(width: stripWidth, height: Self.barHeight)
                    .onChange(of: selectedID) { _, id in
                        if let id { scroller.scrollTo(id) }
                        voiceOverFocus = id
                    }
                }
            }
        }
        // The strip takes keyboard focus as a whole and the arrow keys walk
        // its items, so it's usable without a pointer whether or not Full
        // Keyboard Access is on. Its own highlight stands in for a focus ring.
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onAppear {
            isFocused = true
            if model.openedWithKeyboard { selectedID = model.items.first?.id }
        }
        // Rescans replace the list under the strip. Keep the keyboard on an
        // item that's still there, or Return does nothing and VoiceOver is
        // left on a cell that's gone.
        .onChange(of: model.items.map(\.id)) { oldIDs, newIDs in
            repairSelection(from: oldIDs, to: newIDs)
        }
        .onKeyPress(.leftArrow) { moveSelection(by: -1) }
        .onKeyPress(.rightArrow) { moveSelection(by: 1) }
        .onKeyPress(.home) { selectEdge(first: true) }
        .onKeyPress(.end) { selectEdge(first: false) }
        .onKeyPress(.return) { openSelection() }
        .onKeyPress(.space) { openSelection() }
        // The glyphs we capture are colored for the menu bar they came from,
        // so the strip takes that bar's tone. It's mostly opaque: the bar can
        // be translucent because it only ever sits over the desktop, but the
        // strip floats over any window at all, and a see-through backing would
        // leave glyph contrast up to whatever happens to be behind it.
        .background {
            let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
            if reduceTransparency {
                shape.fill(backingTone)
            } else {
                shape.fill(backingTone.opacity(0.82))
                    .background(.ultraThinMaterial, in: shape)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(.primary.opacity(contrast == .increased ? 0.6 : 0.12),
                              lineWidth: contrast == .increased ? 1 : 0.5)
        )
        // Material, `.primary` and `.selection` all resolve against the bar's
        // scheme rather than the system's.
        .environment(\.colorScheme, model.menuBarIsDark ? .dark : .light)
        .fixedSize()
    }

    private var backingTone: Color {
        model.menuBarIsDark ? Color(white: 0.11) : Color(white: 0.96)
    }

    /// Wide enough for the first `maxVisibleIcons` cells exactly; any more
    /// scroll.
    private var stripWidth: CGFloat {
        let visible = model.items.prefix(Self.maxVisibleIcons)
        let cells = visible.reduce(0) { $0 + cellWidth(for: $1) }
        let gaps = CGFloat(max(visible.count - 1, 0)) * Self.cellSpacing
        return cells + gaps + 2 * Self.stripPadding
    }

    /// As wide as the item is on the menu bar, which is the room its glyph
    /// was drawn for. Sized from the item rather than from each capture, so a
    /// glyph that animates or changes width frame to frame (a meter, a
    /// ticking number) doesn't make the strip resize and shift under the
    /// pointer every second.
    private func cellWidth(for item: MenuBarItem) -> CGFloat {
        max(Self.cellWidth, min(item.frame.width, Self.maxGlyphWidth) + Self.cellPadding)
    }

    /// A captured glyph's size on screen: its natural point size, the way the
    /// menu bar draws it, shrunk only if it's taller than a menu bar glyph or
    /// wider than its cell. Never enlarged, so small indicators stay crisp.
    private func displaySize(of glyph: NSImage, in item: MenuBarItem) -> CGSize {
        let size = glyph.size
        guard size.width > 0, size.height > 0 else { return .zero }
        let room = cellWidth(for: item) - Self.cellPadding
        let scale = min(1, Self.glyphHeight / size.height, room / size.width)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    private func iconCell(for item: MenuBarItem) -> some View {
        let isHighlighted = hoveredID == item.id || selectedID == item.id
        return Button {
            onSelect(item, cellFrames[item.id])
        } label: {
            artwork(for: item)
                .frame(width: cellWidth(for: item), height: Self.barHeight - 4)
                .background {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isHighlighted ? AnyShapeStyle(.selection) : AnyShapeStyle(.clear))
                }
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .id(item.id)
        .onHover { hoveredID = $0 ? item.id : (hoveredID == item.id ? nil : hoveredID) }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            cellFrames[item.id] = $0
        }
        .help(helpText(for: item))
        .accessibilityLabel(accessibilityLabel(for: item))
        // Return opens the selected item, so VoiceOver has to be able to say
        // which one that is.
        .accessibilityAddTraits(selectedID == item.id ? .isSelected : [])
        .accessibilityFocused($voiceOverFocus, equals: item.id)
        // VoiceOver's Show Menu (VO-Shift-M) is its right-click.
        .accessibilityAction(.showMenu) { onSecondarySelect(item, cellFrames[item.id]) }
    }

    /// What VoiceOver reads for a cell. Sighted users can tell two items from
    /// the same app apart by their glyphs; this has to do it in words, from
    /// the item's own description or, failing that, its place in the group.
    private func accessibilityLabel(for item: MenuBarItem) -> String {
        if let detail = detail(for: item) { return "\(item.appName), \(detail)" }
        let siblings = model.items.filter { $0.appName == item.appName }
        guard siblings.count > 1,
              let position = siblings.firstIndex(where: { $0.id == item.id })
        else { return item.appName }
        return "\(item.appName), item \(position + 1) of \(siblings.count)"
    }

    /// The item's tooltip or description, when it adds anything to the name.
    private func detail(for item: MenuBarItem) -> String? {
        guard let tooltip = item.tooltip?.trimmingCharacters(in: .whitespacesAndNewlines),
              !tooltip.isEmpty, tooltip != item.appName
        else { return nil }
        return tooltip
    }

    // MARK: - Keyboard

    private func moveSelection(by step: Int) -> KeyPress.Result {
        let ids = model.items.map(\.id)
        guard !ids.isEmpty else { return .ignored }
        guard let current = selectedID, let index = ids.firstIndex(of: current) else {
            selectedID = step > 0 ? ids.first : ids.last
            return .handled
        }
        selectedID = ids[min(max(index + step, 0), ids.count - 1)]
        return .handled
    }

    /// A selected item that left takes its neighbor along with it, the one
    /// now in its place. A strip opened from the keyboard while empty selects
    /// the first item to arrive.
    private func repairSelection(from oldIDs: [String], to newIDs: [String]) {
        if let current = selectedID {
            guard !newIDs.contains(current) else { return }
            guard !newIDs.isEmpty else {
                selectedID = nil
                return
            }
            let index = oldIDs.firstIndex(of: current) ?? 0
            selectedID = newIDs[min(index, newIDs.count - 1)]
        } else if model.openedWithKeyboard {
            selectedID = newIDs.first
        }
    }

    private func selectEdge(first: Bool) -> KeyPress.Result {
        guard let id = first ? model.items.first?.id : model.items.last?.id else { return .ignored }
        selectedID = id
        return .handled
    }

    private func openSelection() -> KeyPress.Result {
        guard let item = model.items.first(where: { $0.id == selectedID }) else { return .ignored }
        onSelect(item, cellFrames[item.id])
        return .handled
    }

    @ViewBuilder
    private func artwork(for item: MenuBarItem) -> some View {
        if let glyph = model.glyphs[item.id] {
            // The real menu bar glyph, captured from the item's own window. It
            // already carries the app's current state and light/dark styling.
            let size = displaySize(of: glyph, in: item)
            Image(nsImage: glyph)
                .resizable()
                .interpolation(.high)
                .frame(width: size.width, height: size.height)
        } else if let icon = item.icon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: Self.glyphHeight + 2, height: Self.glyphHeight + 2)
        } else {
            Image(systemName: "app.dashed")
                .font(.system(size: Self.glyphHeight - 2))
                .foregroundStyle(.secondary)
        }
    }

    private func helpText(for item: MenuBarItem) -> String {
        guard let detail = detail(for: item) else { return item.appName }
        return "\(item.appName): \(detail)"
    }
}
