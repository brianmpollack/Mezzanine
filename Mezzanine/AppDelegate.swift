//
//  AppDelegate.swift
//  Mezzanine
//

import AppKit
import ApplicationServices
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem!
    private let panel = OverflowPanel()
    private let stripModel = StripModel()
    private var refreshTimer: Timer?
    private var glyphTimer: Timer?
    private var glyphTask: Task<Void, Never>?
    /// Bumped whenever capture stops, so a round still in flight from an
    /// earlier opening of the strip knows its results are no longer wanted.
    private var glyphGeneration = 0
    private var hiddenItems: [MenuBarItem] = []
    private var isPanelOpen = false
    /// When the strip last closed itself (an outside click, losing key status,
    /// Escape), as system uptime.
    private var panelSelfDismissedAt: TimeInterval = -.infinity
    private var isScanning = false
    /// A scan was asked for while one was running. The one running was set up
    /// before whatever prompted the request (an app quitting, a switch, a
    /// display change), so its result is already stale; another follows it.
    private var rescanPending = false
    private var isTrusted = true
    private var hasRequestedScreenRecording = false
    /// Serial, because the scanner's empty-app cache expects one caller.
    private let scanQueue = DispatchQueue(label: "Mezzanine.scan",
                                          qos: .utility)

    /// How often we re-scan while idle. Cheap enough to be unnoticeable, and
    /// items appear or vanish whenever the frontmost app's menus change width.
    private let refreshInterval: TimeInterval = 2.0

    /// Scanning pauses while nobody can see the menu bar: the displays are
    /// asleep, the screen is locked, or the user has switched to another
    /// account. Each scan wakes every app that owns a status item, so there's
    /// no point doing it then.
    private var screensAsleep = false
    private var screenLocked = false
    private var sessionInactive = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        setUpStatusItem()
        requestAccessibilityPermissionIfNeeded()
        observeWorkspace()
        startRefreshing()
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
        glyphTimer?.invalidate()
    }

    // MARK: - Status item

    private func setUpStatusItem() {
        pinStatusItemToRightEdge()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = Self.statusItemAutosaveName
        statusItem.button?.image = Self.chevronImage
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        // Pressing the button from the keyboard or VoiceOver opens the strip,
        // and there's no secondary click from there, so the menu holding Quit
        // is offered as an action too. VoiceOver lists it with VO-Command-Space.
        statusItem.button?.setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Show Mezzanine menu") { [weak self] in
                self?.showContextMenu()
                return true
            },
            NSAccessibilityCustomAction(name: "Quit Mezzanine") {
                NSApp.terminate(nil)
                return true
            },
        ])
    }

    private static let statusItemAutosaveName = "MezzanineControl"

    /// Longer than a click's press, shorter than a deliberate second click.
    private static let reopenGuard: TimeInterval = 0.35

    private static let chevronImage = NSImage(
        systemSymbolName: "chevron.left.circle",
        accessibilityDescription: "Hidden menu bar icons"
    )
    private static let needsAccessImage = NSImage(
        systemSymbolName: "exclamationmark.triangle",
        accessibilityDescription: "Mezzanine needs Accessibility access"
    )

    /// macOS orders status items by a saved preferred position and drops the
    /// leftmost ones first. Ours is the one icon that must never be dropped —
    /// it's the way back to all the others.
    ///
    /// The saved position is measured leftwards from the right end of the bar,
    /// so 0 claims the rightmost slot available to a third-party item, just
    /// inboard of the system ones.
    private func pinStatusItemToRightEdge() {
        let key = "NSStatusItem Preferred Position \(Self.statusItemAutosaveName)"
        UserDefaults.standard.set(0, forKey: key)
    }

    @objc private func statusItemClicked() {
        // Control-click is the secondary click for anyone without one set up
        // on their mouse or trackpad, and the only other way to reach Quit.
        let event = clickOnButton()
        let isSecondary = event?.type == .rightMouseUp
            || (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)
        if isSecondary {
            showContextMenu()
        } else if event != nil, !isPanelOpen,
                  ProcessInfo.processInfo.systemUptime - panelSelfDismissedAt < Self.reopenGuard {
            // The strip closed itself on this click's mouse-down: opened from
            // the keyboard it's key, and clicking the chevron takes that away.
            // The click meant "close", which has already happened.
        } else {
            // No click means Full Keyboard Access or VoiceOver pressed it.
            togglePanel(viaKeyboard: event == nil)
        }
    }

    /// The mouse click that triggered the button's action, if one did.
    ///
    /// `NSApp.currentEvent` isn't cleared between events, so a press from the
    /// keyboard or VoiceOver can still see whatever came last, even an old
    /// right-click. Only a fresh mouse-up on our own button counts.
    private func clickOnButton() -> NSEvent? {
        guard let event = NSApp.currentEvent,
              event.type == .leftMouseUp || event.type == .rightMouseUp,
              event.window != nil, event.window === statusItem.button?.window,
              ProcessInfo.processInfo.systemUptime - event.timestamp < 1
        else { return nil }
        return event
    }

    private func showContextMenu() {
        // The strip and the menu would otherwise overlap, and the strip would
        // outlive the menu if it's dismissed without choosing anything.
        closePanel()

        let menu = NSMenu()
        menu.addItem(
            withTitle: "Mezzanine \(Bundle.main.shortVersion)",
            action: nil, keyEquivalent: ""
        ).isEnabled = false
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // Attaching the menu makes the next click open it; detach right after so
        // left-clicks keep toggling the panel.
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    // MARK: - Panel

    private func togglePanel(viaKeyboard: Bool) {
        isPanelOpen ? closePanel() : openPanel(viaKeyboard: viaKeyboard)
    }

    private func openPanel(viaKeyboard: Bool) {
        guard AXIsProcessTrusted() else {
            requestAccessibilityPermissionIfNeeded(force: true)
            return
        }
        guard let button = statusItem.button else { return }

        // Show what the last scan found rather than blocking on a fresh one;
        // it's at most a couple of seconds old. Kick off a fresh scan too: its
        // result, and every one after it while the strip is open, replaces the
        // list in place.
        stripModel.setItems(hiddenItems)
        stripModel.openedWithKeyboard = viaKeyboard
        // Our button is drawn on the menu bar, so its appearance is the bar's.
        let barAppearance = button.effectiveAppearance
            .bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
        stripModel.menuBarIsDark = barAppearance == .darkAqua || barAppearance == .vibrantDark
        refresh()

        let view = OverflowStripView(model: stripModel) { [weak self] item, cellFrame in
            guard let self else { return }
            let event = NSApp.currentEvent
            if self.panel.isSecondaryClick(event) {
                self.activateSecondary(item, cellFrame: cellFrame,
                                       modifiers: Self.passedOnModifiers(of: event))
            } else {
                self.activate(item, cellFrame: cellFrame)
            }
        } onSecondarySelect: { [weak self] item, cellFrame in
            self?.activateSecondary(item, cellFrame: cellFrame)
        }
        panel.show(view, below: button, takesKeyboard: viaKeyboard) { [weak self] in
            guard let self, self.isPanelOpen else { return }
            self.panelSelfDismissedAt = ProcessInfo.processInfo.systemUptime
            self.closePanel()
        }
        isPanelOpen = true
        startGlyphRefresh()

        if viaKeyboard {
            // Focus moves into the strip, but say what's there too.
            let count = hiddenItems.count
            let announcement = count == 0
                ? "No hidden menu bar icons"
                : "\(count) hidden menu bar icon\(count == 1 ? "" : "s"). Use the arrow keys to choose one."
            NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
                .announcement: announcement,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
        }
    }

    private func closePanel() {
        guard isPanelOpen else { return }
        // Cleared first: hiding the panel resigns its key status, which calls
        // back in here.
        isPanelOpen = false
        stopGlyphRefresh()
        panel.hide()
    }

    // MARK: - Glyphs

    /// Captured glyphs go stale the moment an app redraws its icon — Docker's
    /// update badge, a sync spinner, a battery level. Re-capturing while the
    /// strip is open keeps what's on screen honest, including animation.
    private func startGlyphRefresh() {
        requestScreenRecordingIfNeeded()
        captureGlyphs()
        glyphTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            MainActor.assumeIsolated { self.captureGlyphs() }
        }
    }

    private func stopGlyphRefresh() {
        glyphTimer?.invalidate()
        glyphTimer = nil
        glyphTask?.cancel()
        glyphTask = nil
        glyphGeneration += 1
    }

    /// Asked for on first use rather than at launch, so the prompt has context.
    /// macOS only shows the dialog once; after that it's System Settings.
    private func requestScreenRecordingIfNeeded() {
        guard !GlyphCapture.isAuthorized, !hasRequestedScreenRecording else { return }
        hasRequestedScreenRecording = true
        GlyphCapture.requestAccess()
    }

    /// One capture round at a time. Under load a round can outlast the timer's
    /// one-second tick; letting them stack would pile requests onto
    /// ScreenCaptureKit, slow every round further, and let an older round land
    /// after a newer one and roll an animated glyph backwards.
    private func captureGlyphs() {
        guard GlyphCapture.isAuthorized, glyphTask == nil else { return }
        let items = stripModel.items
        let generation = glyphGeneration
        glyphTask = Task { [weak self] in
            let captured = await GlyphCapture.glyphs(for: items)
            // A round that outlived the strip it was started for is discarded.
            guard let self, self.glyphGeneration == generation else { return }
            self.glyphTask = nil
            self.stripModel.mergeGlyphs(captured)
        }
    }

    private func activate(_ item: MenuBarItem, cellFrame: CGRect?) {
        // Build the menu, and work out where it goes, before dismissing the
        // strip. It drops from under the item's cell, the way a status item's
        // own menu drops from under the icon. That also means it opens by the strip
        // for keyboard and VoiceOver users too, wherever the pointer is parked.
        let mirrored = MirroredMenu.build(for: item)
        let location = cellFrame.flatMap(panel.screenPoint(belowBottomLeftOf:))
            ?? NSEvent.mouseLocation
        closePanel()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            if let mirrored {
                // The item has a menu. It can't open its own while hidden, so
                // show our copy instead — picking an entry is forwarded to the
                // real menu item.
                mirrored.popUp(positioning: nil, at: location, in: nil)
            } else if !item.press() {
                // No menu, and the click didn't take. Best effort.
                item.activateOwningApp()
            }
        }
    }

    /// A right-click or Control-click on a cell, or VoiceOver's Show Menu.
    /// The real item gets the secondary click, so an app whose right-click
    /// differs from its left does what it would on the menu bar: Amphetamine's
    /// starts or ends a session instead of showing its menu. A menu the app
    /// opens itself drops from the item's hidden slot rather than the strip,
    /// because the app places it.
    ///
    /// Falls back to the left-click path when the item's window can't be
    /// found, so the click still opens something.
    private func activateSecondary(_ item: MenuBarItem, cellFrame: CGRect?,
                                   modifiers: CGEventFlags = []) {
        closePanel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard !item.secondaryClick(modifiers: modifiers) else { return }
            self?.activate(item, cellFrame: cellFrame)
        }
    }

    /// The modifiers held through a click on the strip that a status item might
    /// care about (Option, Shift, Command), for passing on with a secondary
    /// click. Control is left out: the secondary click adds it either way.
    private static func passedOnModifiers(of event: NSEvent?) -> CGEventFlags {
        guard let flags = event?.modifierFlags else { return [] }
        var passed: CGEventFlags = []
        if flags.contains(.option) { passed.insert(.maskAlternate) }
        if flags.contains(.shift) { passed.insert(.maskShift) }
        if flags.contains(.command) { passed.insert(.maskCommand) }
        return passed
    }

    // MARK: - Refresh

    private func startRefreshing() {
        guard refreshTimer == nil, !screensAsleep, !screenLocked, !sessionInactive else { return }
        refresh()
        let timer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { _ in
            MainActor.assumeIsolated { self.refresh() }
        }
        // Lets macOS fold our wake-ups in with others'. A badge that's half a
        // second late is invisible; the saved wake-ups aren't.
        timer.tolerance = refreshInterval / 4
        refreshTimer = timer
    }

    private func stopRefreshing() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        rescanPending = false
    }

    /// Pauses scanning while the menu bar can't be seen, and rescans straight
    /// away on the events that actually change what's hidden, rather than
    /// waiting out the timer.
    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, _ handler: @escaping @MainActor (AppDelegate) -> Void) {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    handler(self)
                }
            }
        }

        on(NSWorkspace.screensDidSleepNotification) { $0.screensAsleep = true; $0.pause() }
        on(NSWorkspace.sessionDidResignActiveNotification) { $0.sessionInactive = true; $0.pause() }
        on(NSWorkspace.screensDidWakeNotification) { $0.screensAsleep = false; $0.startRefreshing() }
        on(NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionInactive = false; $0.startRefreshing() }

        // Locking keeps the displays on for a while and the session active, so
        // neither of the above fires. Without this the strip stays open behind
        // the lock screen and is still there, stale, after unlocking.
        // There's no NSWorkspace notification for it; these distributed ones
        // are what the system posts.
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(forName: Notification.Name("com.apple.screenIsLocked"),
                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.screenLocked = true
                self?.pause()
            }
        }
        distributed.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"),
                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.screenLocked = false
                self?.startRefreshing()
            }
        }

        // The frontmost app's menus decide how much room status items get, so
        // a switch is exactly when icons appear or vanish. It also means the
        // user has moved on (Cmd-Tab doesn't click anywhere), so the strip
        // goes, the way a menu would.
        on(NSWorkspace.didActivateApplicationNotification) {
            $0.closePanel()
            $0.refreshIfRunning()
        }
        // The strip follows the user across Spaces; it shouldn't follow them
        // into a different Space or a full-screen app.
        on(NSWorkspace.activeSpaceDidChangeNotification) { $0.closePanel() }

        // A quitting app's icons should leave the badge and strip now, not
        // whenever the timer next comes round.
        on(NSWorkspace.didTerminateApplicationNotification) { $0.refreshIfRunning() }

        // A display coming or going moves the menu bar out from under the strip.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.closePanel()
                self?.refreshIfRunning()
            }
        }
    }

    private func pause() {
        closePanel()
        stopRefreshing()
    }

    /// A one-off scan, unless scanning is paused.
    private func refreshIfRunning() {
        guard refreshTimer != nil else { return }
        refresh()
    }

    /// Scans on a background queue. The Accessibility round trips are far too
    /// slow to sit on the main thread — every unresponsive process costs us its
    /// full messaging timeout, and there are a lot of processes.
    private func refresh() {
        guard !isScanning else {
            rescanPending = true
            return
        }

        // Without Accessibility access every scan comes back empty, which
        // would read as "nothing hidden". Say what's actually wrong instead.
        isTrusted = AXIsProcessTrusted()
        guard isTrusted else {
            hiddenItems = []
            updateBadge()
            closePanel()
            return
        }

        isScanning = true

        let geometry = MenuBarGeometry()
        scanQueue.async {
            let scanned = MenuBarItemScanner.scanRaw(geometry: geometry)
            DispatchQueue.main.async {
                self.isScanning = false
                self.hiddenItems = MenuBarItemScanner.decorate(scanned).filter(\.isHidden)
                self.updateBadge()
                // Keep an open strip current: apps launch and quit, and the
                // frontmost app's menus can change width under it. Glyph
                // matching uses these frames too, so stale ones would drift.
                if self.isPanelOpen {
                    self.stripModel.setItems(self.hiddenItems)
                }
                // Any number of requests during the scan collapse into one,
                // and none runs once scanning has been paused.
                if self.rescanPending {
                    self.rescanPending = false
                    self.refreshIfRunning()
                }
            }
        }
    }

    private func updateBadge() {
        guard let button = statusItem.button else { return }

        guard isTrusted else {
            button.image = Self.needsAccessImage
            button.title = ""
            button.toolTip = "Mezzanine needs Accessibility access. Click to grant it."
            button.appearsDisabled = false
            return
        }
        button.image = Self.chevronImage

        let count = hiddenItems.count
        button.title = count > 0 ? " \(count)" : ""
        button.toolTip = count > 0
            ? "\(count) menu bar icon\(count == 1 ? "" : "s") hidden"
            : "No hidden menu bar icons"
        // Dim the chevron when there's nothing stashed away.
        button.appearsDisabled = count == 0
    }

    // MARK: - Permission

    /// Spelled out rather than read from `kAXTrustedCheckOptionPrompt`.
    ///
    /// The header declares it `extern CFStringRef` with no `const`, so Swift
    /// imports it as a mutable global and refuses to read it from an isolated
    /// context under strict concurrency — and there's no way to launder that:
    /// the reference itself is the violation, wherever you put it.
    ///
    /// The value has been this string since 10.9. To confirm it against the SDK
    /// you're building on:
    ///
    ///     echo 'import ApplicationServices
    ///     print(kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String)' | swift -
    static let axPromptOption = "AXTrustedCheckOptionPrompt"

    /// At launch, macOS's own prompt. On a click while still untrusted, our
    /// alert alone, which says why we're asking. Prompting there as well
    /// would stack two dialogs, each with its own way into System Settings.
    private func requestAccessibilityPermissionIfNeeded(force: Bool = false) {
        guard force else {
            _ = AXIsProcessTrustedWithOptions([Self.axPromptOption: true] as CFDictionary)
            return
        }
        guard !AXIsProcessTrusted() else { return }

        let alert = NSAlert()
        alert.messageText = "Accessibility access needed"
        alert.informativeText = """
            Mezzanine reads the menu bar through the Accessibility API \
            so it can find icons macOS has hidden and click them for you.

            Enable it under Privacy & Security ▸ Accessibility, then reopen the panel.
            """
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Later")

        // A background app's alert has to activate us to be seen; remember who
        // had focus so dismissing it doesn't leave the user stranded.
        let previous = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        } else {
            previous?.activate()
        }
    }
}

private extension Bundle {
    var shortVersion: String {
        object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }
}
