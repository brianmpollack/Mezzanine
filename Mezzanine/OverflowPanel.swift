//
//  OverflowPanel.swift
//  Mezzanine
//
//  A borderless floating panel that drops down from our status item.
//

import AppKit
import SwiftUI

final class OverflowPanel: NSPanel {

    private var dismissMonitor: Any?
    private var escapeMonitors: [Any] = []
    private var onDismiss: (() -> Void)?

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 40),
            // .nonactivatingPanel keeps our app in the background, so pressing an
            // icon hands focus straight to the app that owns it.
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        // Menu level, matching where Bartender puts its bar — above the status
        // items so it can't end up behind them, and above ordinary windows.
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovable = false
        // Follow the user onto other Spaces and over full-screen apps.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        animationBehavior = .utilityWindow
    }

    /// Borderless panels are refused key status by default; we need it so the
    /// strip can take clicks and keystrokes without activating the app.
    override var canBecomeKey: Bool { true }

    func show<Content: View>(
        _ content: Content,
        below statusItemButton: NSStatusBarButton,
        takesKeyboard: Bool,
        onDismiss: @escaping () -> Void
    ) {
        self.onDismiss = onDismiss
        anchor = statusItemButton

        // Lay the strip out before measuring it. Leaving this to
        // `sizingOptions` resizes the window a tick later, after we've already
        // positioned it, which walks the panel off the right edge of the screen.
        //
        // The strip keeps changing size while it's open (items come and go,
        // wide glyphs widen their cells), so it reports each new size and we
        // resize and re-center in one step rather than letting it grow off the
        // edge.
        let hosting = NSHostingView(rootView: content.onGeometryChange(for: CGSize.self) {
            $0.size
        } action: { [weak self] size in
            self?.fit(size)
        })
        hosting.layoutSubtreeIfNeeded()
        let contentSize = hosting.fittingSize

        contentView = hosting
        setContentSize(contentSize)
        top = nil
        position(below: statusItemButton)
        orderFrontRegardless()
        // Opened from the keyboard or VoiceOver, the strip takes key status so
        // it gets the arrows and Return and focus can follow into it. A
        // non-activating panel can be key without bringing our app forward.
        // Opened with a click it stays out of the way: the keyboard belongs to
        // the app the user is working in, and Escape still closes the strip
        // through the global monitor.
        if takesKeyboard { makeKey() }
        installDismissMonitor()
    }

    /// The screen point under the bottom-left of `rect`, a frame in SwiftUI's
    /// window coordinates (origin top-left), for dropping a menu from a cell.
    func screenPoint(belowBottomLeftOf rect: CGRect) -> NSPoint? {
        guard let contentView else { return nil }
        let inWindow = NSPoint(x: rect.minX, y: contentView.frame.height - rect.maxY)
        return convertPoint(toScreen: inWindow)
    }

    /// The status item button we hang from, so a resize can re-center on it.
    private weak var anchor: NSStatusBarButton?
    /// The strip's top edge, fixed when it opens. Re-reading it from the
    /// button on every resize would follow an auto-hiding menu bar up off the
    /// screen as it slides away.
    private var top: CGFloat?

    private func fit(_ size: CGSize) {
        guard isVisible, size.width > 0, size.height > 0,
              size != contentView?.frame.size,
              let anchor
        else { return }
        setContentSize(size)
        position(below: anchor)
    }

    func hide() {
        removeDismissMonitor()
        orderOut(nil)
    }

    /// Sits directly under the menu bar, centered on our own status item so the
    /// icons appear where the pointer already is.
    private func position(below button: NSStatusBarButton) {
        guard let buttonWindow = button.window,
              let screen = buttonWindow.screen ?? NSScreen.main else { return }
        let size = frame.size

        // Vertical spacing measured off Bartender: 5pt below a 32pt menu bar.
        let gapBelowMenuBar: CGFloat = 5
        let margin: CGFloat = 10

        // Hang from the bottom of our own status item's window, which spans the
        // menu bar's full height on every display. `NSStatusBar.thickness` is
        // the 22pt classic value and comes up short of the 24pt bar on screens
        // without a notch. Cocoa's y grows upwards from the bottom.
        let top = self.top ?? buttonWindow.frame.minY - gapBelowMenuBar
        self.top = top
        let y = top - size.height

        // Center on the button, then keep the whole bar on screen — with enough
        // icons it grows past the edge and has to slide inwards.
        var x = buttonWindow.frame.midX - size.width / 2
        x = min(x, screen.frame.maxX - size.width - margin)
        x = max(x, screen.frame.minX + margin)

        setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func installDismissMonitor() {
        removeDismissMonitor()
        // A click outside the panel closes it, the way a real menu behaves.
        //
        // The monitor sees clicks on the panel itself too, because a
        // non-activating panel never makes us the active app. Dismissing on
        // those would tear the panel down on mouse-down and the button would
        // never receive its mouse-up, so hit-test before closing.
        dismissMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            guard let self else { return }
            let location = NSEvent.mouseLocation
            guard !self.frame.contains(location) else { return }
            // Nor on our own status item. On macOS 26 its window belongs to
            // Control Center, so the click looks like another app's; closing
            // here would have the button's mouse-up open the strip again.
            // Left alone, that mouse-up closes it.
            if let anchorWindow = self.anchor?.window, anchorWindow.frame.contains(location) {
                return
            }
            self.onDismiss?()
        }

        // Escape closes it too, wherever the keystroke lands: here when the
        // strip is key, or in the frontmost app when it isn't. Watching
        // another app's keys needs the Accessibility access we already hold.
        escapeMonitors = [
            NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == Self.escapeKeyCode else { return }
                self?.onDismiss?()
            },
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == Self.escapeKeyCode, let self else { return event }
                self.onDismiss?()
                return nil
            },
        ].compactMap { $0 }
    }

    private static let escapeKeyCode: UInt16 = 53

    private func removeDismissMonitor() {
        if let monitor = dismissMonitor {
            NSEvent.removeMonitor(monitor)
            dismissMonitor = nil
        }
        escapeMonitors.forEach(NSEvent.removeMonitor)
        escapeMonitors = []
    }

    /// While the strip is key, Command shortcuts would otherwise reach our own
    /// app's menu, with ⌘Q quitting Mezzanine when the user meant whatever app
    /// they're in. Treat one as the user moving on: close, and consume it.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        onDismiss?()
        return true
    }

    /// Whether the click under way began as a secondary click: the right
    /// button, or the left with Control held.
    private var clickIsSecondary = false

    /// A SwiftUI button only answers the left button, so a right-click on a
    /// cell did nothing at all. The right button's events are handed on as the
    /// left button's, which gives a right-click the same pressed highlight, and
    /// the same cancelling on a drag off the cell, and the panel remembers which
    /// kind of click it was for `isSecondaryClick(_:)`.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .rightMouseDown: clickIsSecondary = true
        case .leftMouseDown: clickIsSecondary = event.modifierFlags.contains(.control)
        default: break
        }
        super.sendEvent(Self.leftButtonEquivalent(of: event) ?? event)
    }

    /// Whether `event`, the one that set a cell's button off, ends a secondary
    /// click on this panel. False for anything that isn't a mouse-up here, such
    /// as Return pressing the keyboard selection.
    ///
    /// Judged from the mouse-down, so letting go of Control before the button
    /// still counts as a Control-click. The button's action sees the right
    /// button's mouse-up as it arrived, because `NSApp.currentEvent` is set
    /// before the panel swaps it.
    func isSecondaryClick(_ event: NSEvent?) -> Bool {
        guard let event, event.window === self else { return false }
        switch event.type {
        case .rightMouseUp: return true
        case .leftMouseUp: return clickIsSecondary
        default: return false
        }
    }

    private static func leftButtonEquivalent(of event: NSEvent) -> NSEvent? {
        let type: NSEvent.EventType
        switch event.type {
        case .rightMouseDown: type = .leftMouseDown
        case .rightMouseDragged: type = .leftMouseDragged
        case .rightMouseUp: type = .leftMouseUp
        default: return nil
        }
        return NSEvent.mouseEvent(
            with: type,
            location: event.locationInWindow,
            modifierFlags: event.modifierFlags,
            timestamp: event.timestamp,
            windowNumber: event.windowNumber,
            context: nil,
            eventNumber: event.eventNumber,
            clickCount: event.clickCount,
            pressure: event.pressure
        )
    }

    override func resignKey() {
        super.resignKey()
        onDismiss?()
    }

    /// `isolated` so it can reach the monitors at all: the panel is main-actor
    /// isolated, a plain `deinit` is not, and monitor tokens are opaque
    /// non-Sendable `Any`s.
    ///
    /// `hide()` already removes the monitor, and the one panel we make lives as
    /// long as the app does, so this is a net rather than a path anything takes.
    isolated deinit {
        if let dismissMonitor { NSEvent.removeMonitor(dismissMonitor) }
        escapeMonitors.forEach(NSEvent.removeMonitor)
    }
}
