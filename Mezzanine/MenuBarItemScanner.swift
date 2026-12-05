//
//  MenuBarItemScanner.swift
//  Mezzanine
//
//  Finds every status item on the menu bar and works out which ones macOS
//  has dropped because they didn't fit.
//

import AppKit
import ApplicationServices
import Synchronization

/// One status item belonging to some running app.
struct MenuBarItem: Identifiable {
    let id: String
    let appName: String
    let icon: NSImage?
    /// Extra detail some apps expose (Nextcloud puts its sync status here).
    let tooltip: String?
    /// Screen frame in Accessibility coordinates. Overflowed items keep a real
    /// position even though they aren't drawn; switched-off ones have no size.
    let frame: CGRect
    let isHidden: Bool
    let processIdentifier: pid_t

    let element: AXUIElement

    init(id: String, appName: String, icon: NSImage?,
         tooltip: String?, frame: CGRect, isHidden: Bool,
         processIdentifier: pid_t, element: AXUIElement) {
        self.id = id
        self.appName = appName
        self.icon = icon
        self.tooltip = tooltip
        self.frame = frame
        self.isHidden = isHidden
        self.processIdentifier = processIdentifier
        self.element = element
    }

    /// Clicks the real status item.
    ///
    /// Succeeds for items that run a target/action on click, even while they're
    /// hidden, because the press is delivered to the owning app rather than to a
    /// screen coordinate. Items that instead open an `NSMenu` fail with
    /// `kAXErrorCannotComplete` while hidden: AppKit has nowhere on screen to
    /// anchor the menu. Callers should fall back when this returns false.
    @discardableResult
    func press() -> Bool {
        // Don't block the main thread if the owning app is mid-tracking-loop.
        AXUIElementSetMessagingTimeout(element, 1.0)
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    /// Right-clicks the real status item, for apps whose right-click does its
    /// own thing (Amphetamine's starts or ends a session). Works while the item
    /// is hidden.
    ///
    /// Sent as a Control-click, the secondary click macOS offers anyone without
    /// a second button, posted to whoever owns the item's window: on macOS 26,
    /// Control Center, which hands clicks on to the item's app whether or not
    /// the item is drawn. A real right-click can't be sent. The window server
    /// delivers those straight to the app, tagged with a handle for the app's
    /// side of the item that nothing else can read, and AppKit drops a posted
    /// one, which lacks it, as belonging to no window. An app that only checks
    /// for `.rightMouseUp` will take the Control-click as a left click.
    ///
    /// Returns false when the item's window can't be found, so callers can
    /// fall back. `modifiers` are any the user held, passed on with Control.
    @discardableResult
    func secondaryClick(modifiers: CGEventFlags = []) -> Bool {
        // The scan's frame can be a couple of seconds old, and the bar may
        // have shifted since.
        let current = MenuBarItemScanner.readFrame(element) ?? frame
        guard let window = StatusItemWindow.matching(current, in: StatusItemWindow.all()) else {
            return false
        }
        let point = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        let source = CGEventSource(stateID: .hidSystemState)
        let events = [CGEventType.leftMouseDown, .leftMouseUp].compactMap {
            CGEvent(mouseEventSource: source, mouseType: $0,
                    mouseCursorPosition: point, mouseButton: .left)
        }
        guard events.count == 2 else { return false }
        for event in events {
            event.flags = modifiers.union(.maskControl)
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.id))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
                                       value: Int64(window.id))
            event.setIntegerValueField(Self.targetWindowField, value: Int64(window.id))
            // To one process, so the pointer stays where it is and nothing
            // else on screen sees the click.
            event.postToPid(window.ownerPID)
        }
        return true
    }

    /// The window an event is addressed to, an undocumented field. Control
    /// Center routes a posted click by it and ignores the two public window
    /// fields.
    private static let targetWindowField = CGEventField(rawValue: 0x33)!

    /// Last resort when the item itself can't be opened: bring its app forward.
    /// By process, not bundle ID: the owner may have no bundle at all, and with
    /// two copies of an app running only this one owns the item.
    func activateOwningApp() {
        NSRunningApplication(processIdentifier: processIdentifier)?.activate()
    }
}

/// What a scan finds before it's been dressed up with app names and icons.
/// AXUIElement is a CF type without Sendable annotations, but the references
/// are only read, never mutated, so carrying them across queues is safe.
///
/// `nonisolated` so the background scan can build these: under the project's
/// default main-actor isolation even the memberwise initializer would otherwise
/// belong to the main actor, which defeats the point of the type.
nonisolated struct ScannedItem: @unchecked Sendable {
    let processIdentifier: pid_t
    let index: Int
    let frame: CGRect
    let isHidden: Bool
    let tooltip: String?
    /// The item's Accessibility identifier: for an `NSStatusItem`, usually its
    /// autosave name. Unlike `index`, it survives the app adding or removing
    /// its other items.
    let identifier: String?
    let element: AXUIElement
}

enum MenuBarItemScanner {

    // The project builds with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, so
    // anything not marked otherwise is main-actor isolated. `scanRaw` runs off
    // the main thread, which makes every piece of state it touches explicitly
    // `nonisolated` — safely, because each one below is either immutable or
    // locked.

    /// Our own status item, so we never list ourselves: this process, and
    /// another copy of the app if one's running. By bundle ID only when there
    /// is one, or every unbundled process with a status item would match.
    nonisolated private static let ownBundleID = Bundle.main.bundleIdentifier
    nonisolated private static let ownPID = ProcessInfo.processInfo.processIdentifier

    /// Asking an app that has no menu bar extras still costs a full round trip,
    /// and on a typical Mac that's ~120 of the ~130 running processes — the bulk
    /// of the scan. Remember which ones came back empty and stop asking, but
    /// re-check periodically so an app that adds an item later still shows up.
    ///
    /// Locked rather than left to a single-caller convention: the convention was
    /// invisible at the call site, and nothing stopped a second caller from
    /// quietly corrupting the dictionary from another thread.
    nonisolated private static let knownEmpty = Mutex<[pid_t: Int]>([:])
    nonisolated private static let recheckAfterScans = 15

    /// A freshly launched app often answers before it has created its status
    /// item. Caching that answer would hide the item for a whole re-check
    /// period, so young apps are asked every scan until they've settled.
    nonisolated private static let launchGracePeriod: TimeInterval = 30

    /// Each app's items from the last scan that read them cleanly, and how many
    /// scans in a row since have failed to. A busy app (a GC pause, a sync)
    /// times out now and then; reusing its last answer briefly keeps its icons
    /// from blinking out of the badge and the strip.
    nonisolated private static let lastGood = Mutex<[pid_t: (items: [Found], strikes: Int)]>([:])
    nonisolated private static let maxStrikes = 2

    /// Consecutive scans an app has gone unanswered with no good reading to
    /// stand in. Some processes never reply at all; past a few misses they're
    /// backed off like an empty app, or each would cost its full timeout on
    /// every scan forever.
    nonisolated private static let unanswered = Mutex<[pid_t: Int]>([:])
    nonisolated private static let maxUnanswered = 3

    /// Long enough for a healthy app to answer, short enough that a wedged one
    /// costs milliseconds instead of half a second. Some processes never reply
    /// at all and would otherwise dominate the whole scan. Applied to every
    /// read, in `copyAttribute`.
    nonisolated private static let messagingTimeout: Float = 0.1

    /// The expensive part: pure Accessibility queries, safe to run off the main
    /// thread.
    nonisolated static func scanRaw(geometry: MenuBarGeometry) -> [ScannedItem] {
        guard AXIsProcessTrusted() else { return [] }

        var found: [Found] = []
        var live: Set<pid_t> = []

        // Taken as a snapshot and written back once, rather than holding the
        // lock across several hundred Accessibility round trips. Two scans
        // overlapping would cost one of them its recorded misses, which is only
        // ever a few redundant queries next time — it's a cache, not state the
        // results depend on.
        var empty = knownEmpty.withLock { $0 }
        var good = lastGood.withLock { $0 }
        var silent = unanswered.withLock { $0 }
        let now = Date()

        for app in NSWorkspace.shared.runningApplications {
            // Background-only processes can't put anything in the menu bar.
            guard app.activationPolicy != .prohibited else { continue }
            guard app.processIdentifier != ownPID else { continue }
            if let ownBundleID, app.bundleIdentifier == ownBundleID { continue }

            let pid = app.processIdentifier
            live.insert(pid)

            if let misses = empty[pid], misses < recheckAfterScans {
                empty[pid] = misses + 1
                continue
            }

            let isControlCenter = app.bundleIdentifier == "com.apple.controlcenter"
            let isYoung = app.launchDate.map { now.timeIntervalSince($0) < launchGracePeriod } ?? false
            switch readItems(of: pid, isControlCenter: isControlCenter) {
            case .items(let items):
                empty[pid] = nil
                good[pid] = (items, 0)
                silent[pid] = nil
                found += items

            case .noItems:
                good[pid] = nil
                silent[pid] = nil
                // Seed the counter randomly so the re-checks spread across
                // scans instead of every empty app coming due on the same one.
                empty[pid] = isYoung ? nil : Int.random(in: 0..<recheckAfterScans)

            case .unanswered:
                // Not an answer, so not cached as one straight away. Stand in
                // with the last good reading for a scan or two, then let the
                // items go; an app that keeps not answering gets backed off.
                empty[pid] = nil
                if let last = good[pid], last.strikes < maxStrikes {
                    good[pid] = (last.items, last.strikes + 1)
                    found += last.items
                } else if isYoung {
                    // Still starting up: an app often doesn't answer until its
                    // run loop is going, and backing it off now would hide an
                    // item it's about to create. Misses count from the end of
                    // the grace period.
                    good[pid] = nil
                    silent[pid] = nil
                } else {
                    good[pid] = nil
                    let misses = (silent[pid] ?? 0) + 1
                    if misses >= maxUnanswered {
                        silent[pid] = nil
                        empty[pid] = Int.random(in: 0..<recheckAfterScans)
                    } else {
                        silent[pid] = misses
                    }
                }
            }
        }

        // Drop apps that have quit, so the caches can't grow without bound
        // across a long uptime.
        knownEmpty.withLock { $0 = empty.filter { live.contains($0.key) } }
        lastGood.withLock { $0 = good.filter { live.contains($0.key) } }
        unanswered.withLock { $0 = silent.filter { live.contains($0.key) } }

        // Whether an item is drawn depends on the whole bar (which display it's
        // on, and how far the frontmost app's menus reach), so classify only once
        // every frame is in.
        let layout = geometry.layout(
            itemFrames: found.map(\.frame),
            appMenuFrames: geometry.menuBarOwner.map(appMenuFrames(of:)) ?? []
        )

        // Fitting in the drawable strip is necessary but not sufficient: macOS
        // sometimes leaves an item undrawn in a slot that fits, with an empty
        // gap where it should be. The window server knows which status windows
        // it's compositing, so an item whose window is off screen is hidden
        // wherever its frame says it is.
        //
        // That only counts while the bar itself is drawn. When it isn't (an
        // auto-hidden bar, a full-screen app) every window may be off screen,
        // and the geometry alone has to decide.
        //
        // A change in that verdict also has to hold for a moment before it
        // counts. During a re-layout (an app quitting, an item changing width)
        // frames lag the windows, and for a scan or two an item can be matched
        // with a neighbor's window, or none, either way round.
        let windows = StatusItemWindow.all()
        let isDrawn = found.map { StatusItemWindow.matching($0.frame, in: windows)?.isOnscreen }
        let barIsDrawn = isDrawn.contains(true)
        let previousVerdicts = windowVerdicts.withLock { $0 }
        var verdicts: [ItemKey: WindowVerdict] = [:]

        var items: [ScannedItem] = []
        var identifiers = lastIdentifiers.withLock { $0 }
        for (item, drawn) in zip(found, isDrawn) {
            let key = ItemKey(processIdentifier: item.processIdentifier, index: item.index)
            let verdict = (previousVerdicts[key] ?? WindowVerdict(undrawn: barIsDrawn && drawn == false))
                .updated(undrawn: barIsDrawn && drawn == false, at: now)
            verdicts[key] = verdict
            let hidden = layout.isHidden(item.frame) || verdict.undrawn

            // Control Center keeps a pool of zero-sized placeholders for
            // modules the user has switched off. Those aren't overflow, but a
            // module with a real size that didn't fit is, like anyone else's.
            let isPlaceholder = item.frame.width <= 0 || item.frame.height <= 0
            if hidden && item.isControlCenter && isPlaceholder { continue }

            items.append(
                ScannedItem(
                    processIdentifier: item.processIdentifier,
                    index: item.index,
                    frame: item.frame,
                    isHidden: hidden,
                    // Only hidden items get shown in the strip, so only they
                    // need a tooltip or an identity. These reads aren't cheap.
                    tooltip: hidden
                        ? copyAttribute(item.element, kAXHelpAttribute)
                            ?? copyAttribute(item.element, kAXDescriptionAttribute)
                        : nil,
                    identifier: hidden ? identifier(of: item, cache: &identifiers) : nil,
                    element: item.element
                )
            )
        }
        lastIdentifiers.withLock { $0 = identifiers.filter { live.contains($0.key) } }
        windowVerdicts.withLock { $0 = verdicts }
        return droppingRelocatedLiveActivities(items)
    }

    /// An item by owner and position, for state carried from scan to scan.
    nonisolated private struct ItemKey: Hashable, Sendable {
        let processIdentifier: pid_t
        let index: Int
    }

    /// Each item's settled answer to "is its window off screen?". Rebuilt
    /// every scan from the items found, so a departed item's entry goes with
    /// it, and a new one is taken at its first reading.
    nonisolated private static let windowVerdicts = Mutex<[ItemKey: WindowVerdict]>([:])

    /// Whether an item's window is off screen, changing only once a different
    /// reading has held for `settleTime`.
    nonisolated private struct WindowVerdict: Sendable {
        var undrawn: Bool
        /// A different reading, and when it was first seen.
        var pending: (undrawn: Bool, since: Date)?

        /// Longer than a re-layout takes to settle, and shorter than the gap
        /// between timed scans, so a real change is counted by the next one.
        static let settleTime: TimeInterval = 0.5

        init(undrawn: Bool) {
            self.undrawn = undrawn
        }

        func updated(undrawn reading: Bool, at now: Date) -> WindowVerdict {
            var next = self
            if reading == undrawn {
                next.pending = nil
            } else if let pending, pending.undrawn == reading {
                if now.timeIntervalSince(pending.since) >= Self.settleTime {
                    next.undrawn = reading
                    next.pending = nil
                }
            } else {
                next.pending = (reading, now)
            }
            return next
        }
    }

    /// Control Center draws a Live Activity (a timer mirrored from the phone,
    /// say) in a slot of its own. When that slot is one of the items that
    /// didn't fit, it shows the same activity again as a pill further right,
    /// which carries this identifier and the activity's name as its
    /// description. The hidden slot isn't out of reach then: listing it would
    /// put something already on the bar in the strip, and count it in the
    /// badge.
    nonisolated private static let overflowLiveActivityID = "com.apple.ControlCenter.overflow.liveActivity"

    /// Drops hidden Live Activity slots that an overflow pill is showing.
    /// A pill that is itself hidden still stands in for its slot, so the
    /// activity is listed once, as the pill.
    nonisolated private static func droppingRelocatedLiveActivities(_ items: [ScannedItem]) -> [ScannedItem] {
        func isSlot(_ identifier: String?) -> Bool {
            guard let identifier else { return false }
            return identifier.hasSuffix(".liveActivity") && identifier != overflowLiveActivityID
        }
        let hiddenSlots = items.filter { $0.isHidden && isSlot($0.identifier) }
        guard !hiddenSlots.isEmpty else { return items }

        // Identifiers were only read for hidden items, so the pills on the bar
        // are found here, among the slots' owner's (Control Center's) items.
        let owners = Set(hiddenSlots.map(\.processIdentifier))
        let pills = items.filter { item in
            guard owners.contains(item.processIdentifier),
                  item.frame.width > 0, item.frame.height > 0
            else { return false }
            let identifier = item.isHidden
                ? item.identifier
                : copyAttribute(item.element, kAXIdentifierAttribute) as String?
            return identifier == overflowLiveActivityID
        }
        let shown = Set(pills.compactMap { copyAttribute($0.element, kAXDescriptionAttribute) as String? }
            .filter { !$0.isEmpty })
        guard !shown.isEmpty else { return items }

        return items.filter { item in
            guard item.isHidden, isSlot(item.identifier),
                  let name = copyAttribute(item.element, kAXDescriptionAttribute) as String?
            else { return true }
            return !shown.contains(name)
        }
    }

    /// Each app's item identifiers by position, as last read. The identifier
    /// is what keeps an item's id steady; a read that times out once would
    /// otherwise change it for a scan, dropping its glyph and the keyboard
    /// selection along with it.
    nonisolated private static let lastIdentifiers = Mutex<[pid_t: [Int: String]]>([:])

    nonisolated private static func identifier(of item: Found,
                                               cache: inout [pid_t: [Int: String]]) -> String? {
        switch read(item.element, kAXIdentifierAttribute) as Read<String> {
        case .value(let identifier):
            cache[item.processIdentifier, default: [:]][item.index] = identifier
            return identifier
        case .absent:
            cache[item.processIdentifier]?[item.index] = nil
            return nil
        case .failed:
            return cache[item.processIdentifier]?[item.index]
        }
    }

    private enum Reading {
        /// The app's status items, every one read cleanly.
        case items([Found])
        /// A definite answer: this app has no status items.
        case noItems
        /// The app didn't answer in time, or answered with an error that says
        /// nothing about whether it has items.
        case unanswered
    }

    nonisolated private static func readItems(of pid: pid_t, isControlCenter: Bool) -> Reading {
        let appElement = AXUIElementCreateApplication(pid)
        let extrasBar: AXUIElement
        switch read(appElement, "AXExtrasMenuBar") as Read<AXUIElement> {
        case .value(let value): extrasBar = value
        case .absent: return .noItems
        case .failed: return .unanswered
        }

        let children: [AXUIElement]
        switch read(extrasBar, kAXChildrenAttribute) as Read<[AXUIElement]> {
        case .value(let value): children = value
        case .absent: return .noItems
        case .failed: return .unanswered
        }
        if children.isEmpty { return .noItems }

        var items: [Found] = []
        for (index, element) in children.enumerated() {
            // A frame we couldn't read would look like a switched-off item and
            // be counted as hidden; better to treat the whole app as unread.
            guard let frame = readFrame(element) else { return .unanswered }
            items.append(Found(processIdentifier: pid, index: index, frame: frame,
                               element: element, isControlCenter: isControlCenter))
        }
        return .items(items)
    }

    /// A status item as first read, before we know whether it's drawn.
    /// Unchecked for the same reason as `ScannedItem`: the element is only read.
    nonisolated private struct Found: @unchecked Sendable {
        let processIdentifier: pid_t
        let index: Int
        let frame: CGRect
        let element: AXUIElement
        let isControlCenter: Bool
    }

    /// The frames of the frontmost app's own menus, the Apple menu through its
    /// last title. A long set of menus covers the left end of the status area,
    /// and macOS stops drawing the items underneath without moving them, so
    /// their positions alone still look on screen.
    ///
    /// The frontmost app is the one most likely to be busy, so a read that
    /// doesn't come back falls back to its last good one. Otherwise a single
    /// timeout would lift the clamp for a scan and the badge would flicker.
    nonisolated private static func appMenuFrames(of pid: pid_t) -> [CGRect] {
        if let frames = readAppMenuFrames(of: pid) {
            lastMenuFrames.withLock { $0 = (pid, frames) }
            return frames
        }
        return lastMenuFrames.withLock { last in
            last.flatMap { $0.pid == pid ? $0.frames : nil } ?? []
        }
    }

    nonisolated private static let lastMenuFrames = Mutex<(pid: pid_t, frames: [CGRect])?>(nil)

    /// Nil when the app didn't answer; empty when it has no menus to read.
    nonisolated private static func readAppMenuFrames(of pid: pid_t) -> [CGRect]? {
        let app = AXUIElementCreateApplication(pid)
        let menuBar: AXUIElement
        switch read(app, kAXMenuBarAttribute) as Read<AXUIElement> {
        case .value(let value): menuBar = value
        case .absent: return []
        case .failed: return nil
        }
        let menus: [AXUIElement]
        switch read(menuBar, kAXChildrenAttribute) as Read<[AXUIElement]> {
        case .value(let value): menus = value
        case .absent: return []
        case .failed: return nil
        }
        var frames: [CGRect] = []
        for menu in menus {
            guard let frame = readFrame(menu) else { return nil }
            frames.append(frame)
        }
        return frames
    }

    /// Attaches the owning app's name and icon. Cheap, and touches AppKit, so
    /// it belongs on the main thread.
    static func decorate(_ scanned: [ScannedItem]) -> [MenuBarItem] {
        var appsByPID: [pid_t: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            appsByPID[app.processIdentifier] = app
        }

        // Ids key the captured-glyph cache, so they have to follow the item
        // rather than its slot: keyed by position, an app dropping its first
        // item would hand that item's glyph to the next one along. Fall back to
        // the position only when there's no identifier, or it isn't unique.
        var used: Set<String> = []
        let items = scanned.map { raw in
            let app = appsByPID[raw.processIdentifier]
            var id = "\(raw.processIdentifier)#\(raw.index)"
            if let identifier = raw.identifier, !identifier.isEmpty,
               !used.contains("\(raw.processIdentifier).\(identifier)") {
                id = "\(raw.processIdentifier).\(identifier)"
            }
            used.insert(id)
            return MenuBarItem(
                id: id,
                appName: app?.localizedName ?? "Unknown",
                icon: app?.icon,
                tooltip: raw.tooltip,
                frame: raw.frame,
                isHidden: raw.isHidden,
                processIdentifier: raw.processIdentifier,
                element: raw.element
            )
        }

        // Left-to-right, matching the menu bar. Overflowed items keep being
        // assigned positions in the user's order even though they aren't drawn
        // (see MenuBarGeometry), so those sort by position too. Only items with
        // no size at all have no meaningful position; they go last, by name.
        func hasPosition(_ item: MenuBarItem) -> Bool {
            item.frame.width > 0 && item.frame.height > 0
        }
        return items.sorted { a, b in
            switch (hasPosition(a), hasPosition(b)) {
            case (true, true):   return a.frame.minX < b.frame.minX
            case (false, false): return a.appName.localizedStandardCompare(b.appName) == .orderedAscending
            case (true, false):  return true
            case (false, true):  return false
            }
        }
    }

    // There was a `scan()` here that chained `scanRaw` into `decorate` in one
    // call. Nothing used it, and being main-actor isolated it would have run a
    // ~20ms Accessibility sweep on the main thread. Scans go through
    // `scanRaw` on a background queue and `decorate` on the main one.

    nonisolated private static func frameOf(_ element: AXUIElement) -> CGRect {
        readFrame(element) ?? .zero
    }

    /// Nil when either half of the frame couldn't be read.
    nonisolated static func readFrame(_ element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position: AXValue = copyAttribute(element, kAXPositionAttribute),
              AXValueGetValue(position, .cgPoint, &origin),
              let extent: AXValue = copyAttribute(element, kAXSizeAttribute),
              AXValueGetValue(extent, .cgSize, &size)
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// An attribute read that keeps "there's nothing there" apart from "the
    /// app didn't answer", which `copyAttribute` folds together.
    private enum Read<T> {
        case value(T)
        /// The element doesn't have this attribute, or has nothing in it.
        case absent
        /// A timeout or other error that says nothing either way.
        case failed
    }

    nonisolated private static func read<T>(_ element: AXUIElement, _ name: String) -> Read<T> {
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, name as CFString, &value) {
        case .success:
            guard let typed = value as? T else { return .absent }
            return .value(typed)
        case .noValue, .attributeUnsupported, .invalidUIElement:
            // `.invalidUIElement`: the app quit mid-scan. It has no items now.
            return .absent
        default:
            return .failed
        }
    }

    nonisolated private static func copyAttribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        // A timeout set on one element covers only that element, not the ones
        // copied out of its replies, so every read sets it on its own target.
        // Otherwise only an app's first query is bounded and the rest wait the
        // system default of several seconds.
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success
        else { return nil }
        return value as? T
    }
}

/// A window at the status window level, as the window server lists it. Each
/// status item is drawn from one; on macOS 26 they're all owned by Control
/// Center, whichever app the item belongs to, so they're matched to items by
/// position rather than by owner.
///
/// Bounds and on-screen state are readable without Screen Recording (only
/// window titles are withheld), and bounds are in the same top-left global
/// coordinates as Accessibility frames.
nonisolated struct StatusItemWindow: Sendable {
    let id: CGWindowID
    let bounds: CGRect
    /// Whether the window server is compositing it. False for a hidden item,
    /// whose window keeps a live backing store but isn't drawn.
    let isOnscreen: Bool
    /// The process the window server says owns it: Control Center on macOS
    /// 26, whichever app the item belongs to. A click meant for the item has
    /// to be posted to this process, not to the item's app.
    let ownerPID: pid_t

    static func all() -> [StatusItemWindow] {
        guard let infos = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return [] }

        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        return infos.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == statusLevel,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict),
                  bounds.width > 0, bounds.height > 0
            else { return nil }
            let isOnscreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
            return StatusItemWindow(id: id, bounds: bounds, isOnscreen: isOnscreen, ownerPID: ownerPID)
        }
    }

    /// The window drawing the item at `itemFrame`, or nil if none matches.
    ///
    /// The window's width differs from the Accessibility element's (an app's
    /// is a point or two narrower, Control Center's modules up to 16 wider),
    /// but the two are centered on each other exactly, so match on center x.
    ///
    /// Other things live at the status level too. Some utilities (Magnet,
    /// for one) park a full-screen transparent overlay there, centered on the
    /// screen's midline, which overflowed items pass right through. So the
    /// candidate also has to be shaped like this item's window: on the same
    /// row as the item, about as wide, and no taller than a menu bar.
    ///
    /// "About as wide" cuts both ways. While the bar re-lays out, windows move
    /// before Accessibility frames catch up, and a wide item's stale center can
    /// land on a narrow neighbor's window; without a lower bound the item
    /// would take that window, and its on-screen state, as its own.
    static func matching(_ itemFrame: CGRect, in windows: [StatusItemWindow]) -> StatusItemWindow? {
        // A switched-off item has no size and no window of its own.
        guard itemFrame.width > 0, itemFrame.height > 0 else { return nil }
        let target = itemFrame.midX
        let scored = windows
            .filter { couldBeWindow($0.bounds, of: itemFrame) }
            .map { (window: $0, distance: abs($0.bounds.midX - target)) }
        // On a tie, the window that's drawn: a stray undrawn one shouldn't
        // get a visible item counted as hidden.
        guard let best = scored.min(by: { a, b in
                  a.distance != b.distance
                      ? a.distance < b.distance
                      : a.window.isOnscreen && !b.window.isOnscreen
              }),
              best.distance <= 4
        else { return nil }
        return best.window
    }

    private static func couldBeWindow(_ bounds: CGRect, of itemFrame: CGRect) -> Bool {
        let shortEnough = bounds.height <= maxStatusWindowHeight
        let narrowEnough = bounds.width <= itemFrame.width + maxExtraWidth
        let wideEnough = bounds.width >= itemFrame.width - maxMissingWidth
        let sameRow = bounds.minY <= itemFrame.midY && bounds.maxY >= itemFrame.midY
        return shortEnough && narrowEnough && wideEnough && sameRow
    }

    /// Taller than any menu bar, notched or not.
    private static let maxStatusWindowHeight: CGFloat = 60
    /// How much wider than its Accessibility element a status window may be.
    private static let maxExtraWidth: CGFloat = 24
    /// How much narrower. Measured at 2 at most; anything well past that is
    /// some other item's window.
    private static let maxMissingWidth: CGFloat = 4
}

/// Describes the strip of menu bar that macOS will actually draw status items
/// into, so we can tell a rendered item from a dropped one.
///
/// Measured behavior on a notched display: once the status items overflow,
/// macOS keeps assigning them ever-smaller x positions — through the notch and
/// on into the left half of the bar — but only ever *draws* the ones that fit
/// entirely to the right of the notch. So an item's reported position is not
/// evidence that it is on screen; containment in the drawable region is.
///
/// Every attached display gets its own entry. The menu bar follows the display
/// you're working on, so measuring against a single hardcoded screen reports
/// every item as hidden the moment you use a second monitor — items on a
/// display left of the primary have negative x and fall outside it.
struct MenuBarGeometry: Sendable {

    /// One display's menu bar, in Accessibility coordinates (origin top-left of
    /// the primary display, y growing down).
    fileprivate struct Display: Sendable {
        /// The whole screen, used to work out which display an item is on.
        let bounds: CGRect
        /// The part of that screen's menu bar status items are drawn into.
        let drawable: CGRect
    }

    private let displays: [Display]

    /// The app whose menus currently fill the left of the bar.
    let menuBarOwner: pid_t?

    init() {
        menuBarOwner = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier

        // Cocoa measures up from the bottom-left of the primary display;
        // Accessibility measures down from its top-left.
        let flipOrigin = NSScreen.screens
            .first { $0.frame.origin == .zero }?.frame.maxY
            ?? NSScreen.main?.frame.maxY ?? 0

        displays = NSScreen.screens.map { screen in
            let top = flipOrigin - screen.frame.maxY
            let bounds = CGRect(x: screen.frame.minX, y: top,
                                width: screen.frame.width, height: screen.frame.height)

            let barHeight = screen.safeAreaInsets.top > 0
                ? screen.safeAreaInsets.top
                : NSStatusBar.system.thickness

            let drawable: CGRect
            if let rightArea = screen.auxiliaryTopRightArea {
                // Notched display: everything left of the notch belongs to the
                // app's menus, so only the right-hand area can show status items.
                drawable = CGRect(x: rightArea.minX, y: top,
                                  width: rightArea.width, height: barHeight)
            } else {
                drawable = CGRect(x: screen.frame.minX, y: top,
                                  width: screen.frame.width, height: barHeight)
            }
            return Display(bounds: bounds, drawable: drawable)
        }
    }

    /// Works out where status items can be drawn right now, from every item's
    /// frame and the frames of the frontmost app's menus.
    ///
    /// All status items live on one display's bar. The rightmost one is never
    /// the one dropped, so the display holding it is the bar's display, and
    /// every item is measured against that, including overflow that's been
    /// assigned positions past the bar's left edge, which can land on a monitor
    /// arranged to its left and would otherwise be judged against that one.
    nonisolated func layout(itemFrames: [CGRect], appMenuFrames: [CGRect]) -> MenuBarLayout {
        // Only items that are on some display count: one stray frame parked
        // off screen (or a stale one from a display just unplugged) mustn't
        // decide the bar for everyone else.
        let anchored = itemFrames
            .filter { $0.width > 0 && $0.height > 0 }
            .compactMap { frame -> (maxX: CGFloat, display: Display)? in
                let anchor = CGPoint(x: frame.maxX - 1, y: frame.midY)
                guard let display = displays.first(where: { $0.bounds.contains(anchor) })
                else { return nil }
                return (frame.maxX, display)
            }
        guard let display = anchored.max(by: { $0.maxX < $1.maxX })?.display
        else { return MenuBarLayout(drawable: nil) }

        var drawable = display.drawable
        // The app's menus win over status items: anything under them is dropped.
        // Only menus on this same bar count; displays stacked vertically share
        // x ranges.
        let appMenusEnd = appMenuFrames
            .filter { $0.width > 0 && $0.height > 0
                && $0.midY >= drawable.minY && $0.midY <= drawable.maxY }
            .map(\.maxX)
            .max()
        if let appMenusEnd, appMenusEnd > drawable.minX, appMenusEnd < drawable.maxX {
            drawable = CGRect(x: appMenusEnd, y: drawable.minY,
                              width: drawable.maxX - appMenusEnd, height: drawable.height)
        }
        return MenuBarLayout(drawable: drawable)
    }
}

/// One scan's answer to "where are status items drawn?"
nonisolated struct MenuBarLayout: Sendable {
    /// The strip of the bar status items are drawn into, in Accessibility
    /// coordinates. Nil when no item has a usable position at all.
    let drawable: CGRect?

    /// True when macOS isn't drawing this item where the user could click it.
    func isHidden(_ frame: CGRect) -> Bool {
        // A switched-off item is collapsed to zero size and parked off screen.
        if frame.width <= 0 || frame.height <= 0 { return true }
        guard let drawable else { return true }

        // It shows only if it fits entirely inside the drawable strip. Anything
        // pushed off the bar's display entirely falls outside it too.
        let span = CGRect(x: frame.minX, y: drawable.minY,
                          width: frame.width, height: 1)
        return !drawable.contains(span)
    }
}
