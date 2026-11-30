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
            menu.addItem(.label("Some entries couldn’t be read"))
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
        guard let children = children(of: statusItem) else { return nil }
        return children.first { role(of: $0) == kAXMenuRole }
    }

    /// Fills `menu` from `source`'s entries. False when the entries couldn't
    /// all be read: the list itself, or the build ran out of time partway.
    @discardableResult
    private static func populate(_ menu: NSMenu, from source: AXUIElement,
                                 owner: MenuOwner, path: [PathStep]) -> Bool {
        guard let entries = children(of: source) else {
            isTruncated = true
            return false
        }

        // How many entries with each title came before, so a path can tell
        // two same-titled entries apart.
        var occurrences: [String: Int] = [:]
        // The entry an Option- or Control-alternate would stand in for.
        var base: (item: NSMenuItem, modifiers: Int)?

        for entry in entries {
            guard ContinuousClock.now < deadline else {
                isTruncated = true
                return false
            }

            let title: String
            let submenuSource: AXUIElement?
            switch classify(entry) {
            case .item(let text, let submenu):
                title = text
                submenuSource = submenu
            case .label(let text):
                menu.addItem(.label(text))
                base = nil
                continue
            case .separator:
                menu.addItem(.separator())
                base = nil
                continue
            case .unreadable:
                isTruncated = true
                base = nil
                continue
            case .nothing:
                continue
            }

            let step = PathStep(title: title, occurrence: occurrences[title, default: 0])
            occurrences[title, default: 0] += 1
            let mirrored = MirroredMenuItem(title: title, element: entry,
                                            path: path + [step], owner: owner)
            mirrored.isEnabled = (copy(entry, kAXEnabledAttribute) as Bool?) ?? true
            if let mark = copy(entry, kAXMenuItemMarkCharAttribute) as String?, !mark.isEmpty {
                mirrored.state = state(forMark: mark)
            }

            if let submenuSource {
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                let complete = populate(submenu, from: submenuSource, owner: owner,
                                        path: path + [step])
                // Still a submenu when nothing came out of it. As a plain
                // entry it would look choosable and do nothing; this way it
                // says why it's empty.
                if submenu.items.isEmpty {
                    submenu.addItem(.label(complete ? "No entries" : "Couldn’t be read"))
                }
                mirrored.submenu = submenu
                // Parents of submenus open them rather than acting
                // themselves. They keep the enabled state the app gave
                // them: a submenu it has disabled stays shut, children and
                // all. (`autoenablesItems` is off, so AppKit won't gray an
                // enabled one out on its own.)
                mirrored.action = nil
                base = nil
            } else {
                let modifiers = applyShortcut(from: entry, to: mirrored)
                if let base, isAlternate(mirrored, modifiers: modifiers, of: base) {
                    // Shown in its base's place only while the extra
                    // modifiers are held, as in the original.
                    mirrored.isAlternate = true
                } else {
                    base = (mirrored, modifiers)
                }
            }

            menu.addItem(mirrored)
        }
        return true
    }

    /// What an entry becomes in the mirror.
    private enum Entry {
        /// A choosable entry, or the parent of `submenu`.
        case item(String, submenu: AXUIElement?)
        /// Shown, grayed out: there's nothing to press.
        case label(String)
        case separator
        /// Couldn't read it at all. That's not evidence of a separator, and
        /// there's nothing to label an entry with, so it's left out and the
        /// menu marked incomplete.
        case unreadable
        /// Read fine, and has nothing to show.
        case nothing
    }

    private static func classify(_ entry: AXUIElement) -> Entry {
        guard let rawTitle = titleOf(entry) else { return .unreadable }
        let children = children(of: entry) ?? []
        // A submenu shows up as an AXMenu child of the item; anything else
        // among its children is a custom view's contents.
        let submenu = children.first { role(of: $0) == kAXMenuRole }
        let views = children.filter { role(of: $0) != kAXMenuRole }
        // Interface Builder titles every menu item "Item", and a custom view
        // hides that title, so nobody ever sees it or bothers to change it.
        let title = !views.isEmpty && rawTitle == placeholderTitle ? "" : rawTitle

        if let submenu {
            return .item(title.isEmpty ? (text(in: views) ?? ownText(of: entry) ?? "…") : title,
                         submenu: submenu)
        }

        let pressable = actions(of: entry).contains(kAXPressAction)
        if views.isEmpty {
            // AppKit exposes separators as untitled menu items, but so are
            // image-only entries, which usually carry a description.
            let name = title.isEmpty ? ownText(of: entry) : title
            guard let name else { return .separator }
            return pressable ? .item(name, submenu: nil) : .label(name)
        }

        // A custom view: a status row, a header, or a panel of controls.
        let name = title.isEmpty ? text(in: views) ?? ownText(of: entry) : title
        if pressable { return name.map { .item($0, submenu: nil) } ?? .nothing }
        // Its controls can't be operated from a copy, and pressing the entry
        // does nothing, so it's shown for what it is rather than as an entry
        // that looks choosable.
        if !title.isEmpty { return .label(title) }
        if views.contains(where: isControl) { return .label("Controls only in the app’s own menu") }
        return name.map(Entry.label) ?? .nothing
    }

    private static let placeholderTitle = "Item"

    /// Finds the entry at `path` in the status item's menu as it is now. Used
    /// when the element we built from has gone stale because the app rebuilt
    /// its menu while ours was open. (A relaunched app is a new process with
    /// a new status item, which this can't follow.)
    static func resolve(_ path: [PathStep], in owner: MenuOwner) -> AXUIElement? {
        var menu = menuElement(of: owner.statusItem)
        var match: AXUIElement?
        for step in path {
            guard let source = menu, let entries = children(of: source) else { return nil }
            var seen = 0
            var found: (entry: AXUIElement, submenu: AXUIElement?)?
            for entry in entries {
                guard case .item(let title, let submenu) = classify(entry), title == step.title
                else { continue }
                if seen == step.occurrence {
                    found = (entry, submenu)
                    break
                }
                seen += 1
            }
            // Fewer same-titled entries than before means the one chosen may
            // be gone; pressing a different one would be worse than nothing.
            guard let found else { return nil }
            match = found.entry
            menu = found.submenu
        }
        return match
    }

    /// AppKit draws a dash for a mixed-state item and a check for an on one;
    /// other marks (a bullet, a diamond) are apps flagging the selected choice.
    private static func state(forMark mark: String) -> NSControl.StateValue {
        let dashes: Set<String> = ["-", "\u{2212}", "\u{2013}", "\u{2014}"]
        return dashes.contains(mark.trimmingCharacters(in: .whitespaces)) ? .mixed : .on
    }

    /// Copies the entry's key equivalent and returns its raw modifier bits.
    private static func applyShortcut(from entry: AXUIElement, to item: NSMenuItem) -> Int {
        // Command is implied unless the "no command" bit is set.
        let raw = (copy(entry, kAXMenuItemCmdModifiersAttribute) as Int?) ?? 0
        var flags: NSEvent.ModifierFlags = raw & noCommandBit != 0 ? [] : [.command]
        if raw & 0x1 != 0 { flags.insert(.shift) }
        if raw & 0x2 != 0 { flags.insert(.option) }
        if raw & 0x4 != 0 { flags.insert(.control) }
        // Set even when there's no key: an alternate without one is told
        // apart from its base by the mask alone.
        item.keyEquivalentModifierMask = flags

        // Character keys come through as the character. Keys that have none
        // (Delete, Return, the arrows, F-keys) come through as a glyph code
        // instead, which maps to AppKit's function-key characters.
        if let key = copy(entry, kAXMenuItemCmdCharAttribute) as String?, !key.isEmpty {
            item.keyEquivalent = key.lowercased()
        } else if let glyph = copy(entry, kAXMenuItemCmdGlyphAttribute) as Int?,
                  let key = keyEquivalent(forGlyph: glyph),
                  // Bare, these keys belong to the menu itself: Escape
                  // dismisses it, the arrows move through it, Return and Space
                  // choose. Given to an entry, they'd fire it instead.
                  !flags.isEmpty {
            item.keyEquivalent = key
        }
        return raw
    }

    private static let noCommandBit = 0x8
    /// Shift, Option and Control.
    private static let extraModifierBits = 0x7

    /// Whether `item` is an alternate of `base`: AppKit lists both, next to
    /// each other, and shows only one at a time depending on the modifiers
    /// held, so the mirror has to say which is which or show both for good.
    ///
    /// The tell is the same key, or none, with strictly more of Shift, Option
    /// and Control. Two entries without a key need a modifier on the second,
    /// or any pair of plain entries would qualify.
    private static func isAlternate(_ item: NSMenuItem, modifiers: Int,
                                    of base: (item: NSMenuItem, modifiers: Int)) -> Bool {
        guard item.keyEquivalent == base.item.keyEquivalent else { return false }
        let extra = modifiers & extraModifierBits
        let baseExtra = base.modifiers & extraModifierBits
        guard extra != baseExtra, extra & baseExtra == baseExtra else { return false }
        if item.keyEquivalent.isEmpty { return true }
        return modifiers & noCommandBit == base.modifiers & noCommandBit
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

    /// An element's children: empty when it has none, nil when they couldn't
    /// be read.
    private static func children(of element: AXUIElement) -> [AXUIElement]? {
        AXUIElementSetMessagingTimeout(element, 0.2)
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) {
        case .success: return value as? [AXUIElement] ?? []
        case .noValue, .attributeUnsupported: return []
        default: return nil
        }
    }

    private static func role(of element: AXUIElement) -> String? {
        copy(element, kAXRoleAttribute)
    }

    private static func actions(of element: AXUIElement) -> [String] {
        AXUIElementSetMessagingTimeout(element, 0.2)
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return names as? [String] ?? []
    }

    /// Something to call an untitled entry by: its own description.
    private static func ownText(of entry: AXUIElement) -> String? {
        nonEmpty(copy(entry, kAXDescriptionAttribute))
    }

    /// The first text among a custom view's contents: a label's value, or a
    /// control's title or description. Not a text field's value, which is
    /// whatever was last typed into it.
    private static func text(in views: [AXUIElement]) -> String? {
        for view in views {
            if role(of: view) == kAXStaticTextRole, let value = nonEmpty(copy(view, kAXValueAttribute)) {
                return value
            }
            if let text = nonEmpty(copy(view, kAXDescriptionAttribute)) ?? nonEmpty(copy(view, kAXTitleAttribute)) {
                return text
            }
        }
        return nil
    }

    private static func nonEmpty(_ string: String?) -> String? {
        guard let string, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return string
    }

    private static func isControl(_ view: AXUIElement) -> Bool {
        guard let role = role(of: view) else { return false }
        return controlRoles.contains(role)
    }

    private static let controlRoles: Set<String> = [
        kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXRadioGroupRole,
        kAXTextFieldRole, kAXSliderRole, kAXPopUpButtonRole, kAXComboBoxRole,
        kAXIncrementorRole, kAXScrollAreaRole, kAXTableRole, "AXSwitch",
    ]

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
    private let path: [PathStep]
    private let owner: MenuOwner

    init(title: String, element: AXUIElement, path: [PathStep], owner: MenuOwner) {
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
            // The app rebuilt its menu while ours was open, so the press
            // definitely didn't land. Find the same entry in the menu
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

/// One level of a path through a menu: an entry's title, and how many
/// entries before it at that level share the title.
nonisolated struct PathStep: Sendable {
    let title: String
    let occurrence: Int
}

/// The status item a mirrored menu was copied from.
///
/// Unchecked for the same reason as `ScannedItem`: the element is only read.
nonisolated struct MenuOwner: @unchecked Sendable {
    let statusItem: AXUIElement
    let processIdentifier: pid_t
}

private extension NSMenuItem {
    /// An entry that's shown but can't be chosen.
    static func label(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }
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
