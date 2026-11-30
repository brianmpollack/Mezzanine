//
//  GlyphCapture.swift
//  Mezzanine
//
//  Grabs the real menu bar glyph for each hidden item.
//
//  A hidden status item still owns a live window with a valid backing store —
//  macOS just isn't compositing it. ScreenCaptureKit will hand us that window's
//  contents anyway, which is how we show the actual icon (with whatever badge or
//  state the app has drawn into it) instead of substituting the app's icon.
//
//  This is the one feature that needs Screen Recording permission. Without it we
//  fall back to app icons and everything else still works.
//

import AppKit
import ScreenCaptureKit

@MainActor
enum GlyphCapture {

    /// True when we're allowed to read the menu bar's pixels.
    static var isAuthorized: Bool { CGPreflightScreenCaptureAccess() }

    /// Prompts for Screen Recording. macOS only shows the dialog once per app;
    /// after that the user has to grant it in System Settings themselves.
    @discardableResult
    static func requestAccess() -> Bool { CGRequestScreenCaptureAccess() }

    /// Captures the on-screen glyph for each item, keyed by item id. Items whose
    /// window can't be found or captured are simply absent from the result, and
    /// the strip falls back to their app icon.
    static func glyphs(for items: [MenuBarItem]) async -> [String: NSImage] {
        guard isAuthorized, !items.isEmpty else { return [:] }

        let windows = StatusItemWindow.all()
        guard !windows.isEmpty else { return [:] }

        // One listing serves the whole batch; fetching it per item is slow.
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: false
        ) else { return [:] }

        var result: [String: NSImage] = [:]
        for item in items {
            // The strip closed mid-round; nobody wants the rest.
            if Task.isCancelled { return [:] }
            guard let id = StatusItemWindow.matching(item.frame, in: windows)?.id,
                  let window = content.windows.first(where: { $0.windowID == id }),
                  let image = await capture(window)
            else { continue }
            result[item.id] = image
        }
        return result
    }

    // MARK: - Capture

    private static func capture(_ window: SCWindow) async -> NSImage? {
        let scale = backingScale(at: window.frame)
        let configuration = SCStreamConfiguration()
        configuration.width = Int(window.frame.width * scale)
        configuration.height = Int(window.frame.height * scale)
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.captureResolution = .best

        let filter = SCContentFilter(desktopIndependentWindow: window)
        guard let cgImage = try? await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: configuration
        ) else { return nil }

        // The window is padded well beyond the glyph. Trim to the drawn pixels
        // so it can be sized like a native menu bar image instead of shrinking
        // to fit its own empty margins. Nothing drawn at all means there's no
        // glyph to show; the strip's app icon beats an empty cell.
        guard let trimmed = trimToContent(cgImage) else { return nil }
        let size = NSSize(width: CGFloat(trimmed.width) / scale,
                          height: CGFloat(trimmed.height) / scale)
        let image = NSImage(cgImage: trimmed, size: size)
        // Already the right color for the current menu bar; don't let AppKit or
        // SwiftUI re-tint it as a template, which flips white glyphs to dark.
        image.isTemplate = false
        return image
    }

    /// The backing scale of the display a window is on, for a frame in
    /// top-left global coordinates. Not `NSScreen.main`: that's the display
    /// with the key window, which with a Retina laptop and a standard external
    /// monitor needn't be the one the menu bar is on, and capturing at the
    /// wrong scale blurs the glyph.
    ///
    /// A hidden item's window can sit past the edge of every display, so it
    /// goes by the nearest one rather than the one containing it.
    private static func backingScale(at frame: CGRect) -> CGFloat {
        // Cocoa measures up from the bottom-left of the primary display.
        let primaryTop = NSScreen.screens.first { $0.frame.origin == .zero }?.frame.maxY
            ?? NSScreen.main?.frame.maxY ?? 0
        let center = CGPoint(x: frame.midX, y: primaryTop - frame.midY)
        func distance(to rect: CGRect) -> CGFloat {
            let dx = max(rect.minX - center.x, 0, center.x - rect.maxX)
            let dy = max(rect.minY - center.y, 0, center.y - rect.maxY)
            return dx * dx + dy * dy
        }
        let screen = NSScreen.screens.min { distance(to: $0.frame) < distance(to: $1.frame) }
        return (screen ?? NSScreen.main)?.backingScaleFactor ?? 2
    }

    /// Crops fully transparent rows and columns from the edges.
    private static func trimToContent(_ image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }

        // Let the context own its pixel buffer. Handing it `&array` would give
        // it a pointer that's only valid for the initializer call, which the
        // draw below would then write through.
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        // Rows may be padded for alignment, so step by the real stride.
        let bytesPerRow = context.bytesPerRow
        let alpha = data.bindMemory(to: UInt8.self, capacity: bytesPerRow * height)

        var minX = width, maxX = -1, minY = height, maxY = -1
        for y in 0..<height {
            let row = y * bytesPerRow
            for x in 0..<width where alpha[row + x] > 8 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }

        // A little breathing room so glyphs don't look clipped.
        let pad = 1
        let rect = CGRect(
            x: max(0, minX - pad), y: max(0, minY - pad),
            width: min(width, maxX + pad + 1) - max(0, minX - pad),
            height: min(height, maxY + pad + 1) - max(0, minY - pad)
        )
        return image.cropping(to: rect)
    }
}
