//
//  MirroredMenu.swift
//  Mezzanine
//
//  Rebuilds a hidden status item's menu as one of our own.
//
//  A hidden item can't be pressed — AppKit won't open an NSMenu with nowhere on
//  screen to anchor it. But the menu's *contents* stay readable through the
//  Accessibility API whether the item is drawn or not, and the individual
//  AXMenuItems can be pressed directly. So instead of trying to make the real
//  item visible, we copy its menu, show that from our own icon, and forward the
//  chosen item back to the app.
//

import AppKit
import ApplicationServices

@MainActor
enum MirroredMenu {

    /// Builds a copy of `item`'s menu, or nil if it has none — items that run a
    /// target/action on click have no menu to mirror and should just be pressed.
    static func build(for item: MenuBarItem) -> NSMenu? {
        guard let source = menuElement(of: item.element) else { return nil }
        let menu = NSMenu()
        // We're copying state the other app already decided on, so AppKit must
        // not run its own validation — left on, it grays out anything whose
        // action it can't validate, submenu parents included.
        menu.autoenablesItems = false
        menu.addHeader(item.appName)
        let header = menu.items.count
        let owner = MenuOwner(statusItem: item.element, processIdentifier: item.processIdentifier)
        deadline = .now + buildBudget
        isTruncated = false
        populate(menu, from: source, owner: owner, path: [])

        // Only the header means nothing could be read: the app fills its menu
        // in lazily as it opens, or didn't answer in time. Popping up a bare
        // title would be a dead end; returning nil lets the caller press the
        // item or bring its app forward instead.
        let hasEntries = menu.items.dropFirst(header).contains { !$0.isSeparatorItem }
        guard hasEntries else { return nil }

        if isTruncated {
            menu.addItem(.separator())
            let notice = NSMenuItem(title: "Some entries couldn’t be read", action: nil, keyEquivalent: "")
            notice.isEnabled = false
            menu.addItem(notice)
        }
        return menu
    }

    /// The menu is built on the main thread, in response to a click, and every
    /// read may take up to its full timeout if the app stalls partway. Each
    /// read's timeout alone doesn't bound a menu of a hundred entries, so the
    /// whole build gets a budget too; past it we show what we have.
    private static let buildBudget: Duration = .milliseconds(1500)
    private static var deadline: ContinuousClock.Instant = .now
    private static var isTruncated = false

    // MARK: - Reading the original

    /// A status item's menu hangs off it as a single AXMenu child.
    private static func menuElement(of statusItem: AXUIElement) -> AXUIElement? {
        guard let children: [AXUIElement] = copy(statusItem, kAXChildrenAttribute) else { return nil }
        return children.first { (copy($0, kAXRoleAttribute) as String?) == kAXMenuRole }
    }

    private static func populate(_ menu: NSMenu, from source: AXUIElement,
                                 owner: MenuOwner, path: [String]) {
        guard let entries: [AXUIElement] = copy(source, kAXChildrenAttribute) else { return }

        for entry in entries {
            guard ContinuousClock.now < deadline else {
                isTruncated = true
                return
            }

            let title: String
            switch label(of: entry) {
            case .text(let text): title = text
            case .separator:
                menu.addItem(.separator())
                continue
            case .unreadable:
                continue
            }

            let mirrored = MirroredMenuItem(title: title, element: entry,
                                            path: path + [title], owner: owner)
            mirrored.isEnabled = (copy(entry, kAXEnabledAttribute) as Bool?) ?? true
            if let mark = copy(entry, kAXMenuItemMarkCharAttribute) as String?, !mark.isEmpty {
                mirrored.state = state(forMark: mark)
            }
            applyShortcut(from: entry, to: mirrored)

            // A submenu shows up as an AXMenu child of the item.
            if let submenuSource = menuElement(of: entry) {
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                populate(submenu, from: submenuSource, owner: owner, path: path + [title])
                if !submenu.items.isEmpty {
                    mirrored.submenu = submenu
                    // Parents of submenus open them rather than acting
                    // themselves. They keep the enabled state the app gave
                    // them: a submenu it has disabled stays shut, children and
                    // all. (`autoenablesItems` is off, so AppKit won't gray an
                    // enabled one out on its own.)
                    mirrored.action = nil
                }
            }

            menu.addItem(mirrored)
        }
    }

    /// What an entry shows as in the mirror.
    private enum Label {
        case text(String)
        case separator
        /// Couldn't read it at all. That's not evidence of a separator, and
        /// there's nothing to label an entry with, so it's left out.
        case unreadable
    }

    private static func label(of entry: AXUIElement) -> Label {
        guard let title = titleOf(entry) else { return .unreadable }
        if !title.isEmpty { return .text(title) }
        // AppKit exposes separators as untitled menu items, but so are
        // image-only entries and custom views (a status row, a slider). Those
        // usually carry a description, or children with text.
        if let fallback = fallbackLabel(of: entry) { return .text(fallback) }
        return .separator
    }

    /// Finds the entry at `path` (titles from the top level down) in the status
    /// item's menu as it is now. Used when the element we built from has gone
    /// stale because the app rebuilt its menu, or relaunched, in the meantime.
    static func resolve(_ path: [String], in owner: MenuOwner) -> AXUIElement? {
        var menu = menuElement(of: owner.statusItem)
        var match: AXUIElement?
        for component in path {
            guard let source = menu,
                  let entries: [AXUIElement] = copy(source, kAXChildrenAttribute),
                  let entry = entries.first(where: {
                      if case .text(let text) = label(of: $0) { return text == component }
                      return false
                  })
            else { return nil }
            match = entry
            menu = menuElement(of: entry)
        }
        return match
    }

    /// AppKit draws a dash for a mixed-state item and a check for an on one;
    /// other marks (a bullet, a diamond) are apps flagging the selected choice.
    private static func state(forMark mark: String) -> NSControl.StateValue {
        let dashes: Set<String> = ["-", "\u{2212}", "\u{2013}", "\u{2014}"]
        return dashes.contains(mark.trimmingCharacters(in: .whitespaces)) ? .mixed : .on
    }

    private static func applyShortcut(from entry: AXUIElement, to item: NSMenuItem) {
        // Command is implied unless the "no command" bit is set.
        let raw = (copy(entry, kAXMenuItemCmdModifiersAttribute) as Int?) ?? 0
        var flags: NSEvent.ModifierFlags = raw & 0x8 != 0 ? [] : [.command]
        if raw & 0x1 != 0 { flags.insert(.shift) }
        if raw & 0x2 != 0 { flags.insert(.option) }
        if raw & 0x4 != 0 { flags.insert(.control) }

        // Character keys come through as the character. Keys that have none
        // (Delete, Return, the arrows, F-keys) come through as a glyph code
        // instead, which maps to AppKit's function-key characters.
        if let key = copy(entry, kAXMenuItemCmdCharAttribute) as String?, !key.isEmpty {
            item.keyEquivalent = key.lowercased()
        } else if let glyph = copy(entry, kAXMenuItemCmdGlyphAttribute) as Int?,
                  let key = keyEquivalent(forGlyph: glyph) {
            // Bare, these keys belong to the menu itself: Escape dismisses it,
            // the arrows move through it, Return and Space choose. Given to
            // an entry, they'd fire it instead.
            guard !flags.isEmpty else { return }
            item.keyEquivalent = key
        } else {
            return
        }
        item.keyEquivalentModifierMask = flags
    }

    /// The entry's title: empty when it has none, nil when it couldn't be read.
    /// `copy` folds those together, and here they mean different things.
    private static func titleOf(_ entry: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(entry, 0.2)
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(entry, kAXTitleAttribute as CFString, &value) {
        case .success: return value as? String ?? ""
        case .noValue, .attributeUnsupported: return ""
        default: return nil
        }
    }

    /// Something to call an untitled entry by: its own description, or the
    /// first text found among its children (a custom view's labels).
    private static func fallbackLabel(of entry: AXUIElement) -> String? {
        func text(_ element: AXUIElement) -> String? {
            for attribute in [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute] {
                if let string = copy(element, attribute) as String?,
                   !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return string
                }
            }
            return nil
        }
        if let own = text(entry) { return own }
        let children: [AXUIElement] = copy(entry, kAXChildrenAttribute) ?? []
        return children.lazy.compactMap(text).first
    }

    /// Carbon's menu key glyph codes (HIToolbox `Menus.h`, no longer in the
    /// SDK) mapped to the key equivalents AppKit draws them for.
    private static func keyEquivalent(forGlyph glyph: Int) -> String? {
        func function(_ key: Int) -> String? { Unicode.Scalar(key).map { String(Character($0)) } }
        switch glyph {
        case 0x02: return "\t"                                  // Tab
        case 0x04: return "\u{3}"                               // Enter
        case 0x09: return " "                                   // Space
        case 0x0A: return function(NSDeleteFunctionKey)         // Forward delete
        case 0x0B: return "\r"                                  // Return
        case 0x17: return "\u{8}"                               // Delete (backspace)
        case 0x1B: return "\u{1b}"                              // Escape
        case 0x1C: return function(NSClearLineFunctionKey)      // Clear
        case 0x62: return function(NSPageUpFunctionKey)
        case 0x64: return function(NSLeftArrowFunctionKey)
        case 0x65: return function(NSRightArrowFunctionKey)
        case 0x66: return function(NSHomeFunctionKey)           // Northwest arrow
        case 0x67: return function(NSHelpFunctionKey)
        case 0x68: return function(NSUpArrowFunctionKey)
        case 0x69: return function(NSEndFunctionKey)            // Southeast arrow
        case 0x6A: return function(NSDownArrowFunctionKey)
        case 0x6B: return function(NSPageDownFunctionKey)
        case 0x6F...0x7A: return function(NSF1FunctionKey + glyph - 0x6F)   // F1-F12
        case 0x87...0x89: return function(NSF13FunctionKey + glyph - 0x87)  // F13-F15
        default: return nil
        }
    }

    private static func copy<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        // Built on the main thread in response to a click, so keep it snappy —
        // a deep menu means a lot of these round trips.
        AXUIElementSetMessagingTimeout(element, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
        else { return nil }
        return value as? T
    }
}

/// A menu item that remembers the real AXMenuItem it stands for, so choosing it
/// can be handed straight back to the owning app.
///
/// `nonisolated` because `NSMenuItem`'s designated initializers are, and the
/// project's default main-actor isolation would otherwise put the override on a
/// different actor from the declaration it overrides. The one method that needs
/// the main actor, the action, is marked so on its own.
nonisolated final class MirroredMenuItem: NSMenuItem {

    private let element: AXUIElement
    /// Titles from the top of the menu down to this entry, for finding it
    /// again if `element` goes stale.
    private let path: [String]
    private let owner: MenuOwner

    init(title: String, element: AXUIElement, path: [String], owner: MenuOwner) {
        self.element = element
        self.path = path
        self.owner = owner
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not supported") }

    /// Main-actor isolated because AppKit sends menu actions on the main
    /// thread, and resolving a stale entry goes through `MirroredMenu`.
    @MainActor @objc private func invoke() {
        var result = Self.press(element)
        if result == .invalidUIElement {
            // The app rebuilt its menu (or relaunched) while ours was open, so
            // the press definitely didn't land. Find the same entry in the menu
            // as it is now.
            result = MirroredMenu.resolve(path, in: owner).map(Self.press) ?? .invalidUIElement
        }

        switch result {
        case .success:
            break
        case .cannotComplete:
            // A timeout, not a refusal: an action that puts up a modal alert
            // holds the reply until it's dismissed. It may well be running, so
            // pressing again could do it twice.
            break
        default:
            // It didn't happen. Say so, and offer the app itself instead.
            NSSound.beep()
            NSRunningApplication(processIdentifier: owner.processIdentifier)?.activate()
        }
    }

    private static func press(_ target: AXUIElement) -> AXError {
        AXUIElementSetMessagingTimeout(target, 1.0)
        return AXUIElementPerformAction(target, kAXPressAction as CFString)
    }
}

/// The status item a mirrored menu was copied from.
///
/// Unchecked for the same reason as `ScannedItem`: the element is only read.
nonisolated struct MenuOwner: @unchecked Sendable {
    let statusItem: AXUIElement
    let processIdentifier: pid_t
}

private extension NSMenu {
    /// Keeps the owning app's name visible at the top, since the menu is no
    /// longer attached to that app's own icon.
    func addHeader(_ appName: String) {
        let header = NSMenuItem(title: appName, action: nil, keyEquivalent: "")
        header.isEnabled = false
        addItem(header)
        addItem(.separator())
    }
}
