import AppKit
import ApplicationServices
import QuartzCore
import SpeakCore
import SwiftUI

/// Where the floating dictation HUD appears.
enum HUDPosition: String, CaseIterable {
    case nearInput
    case bottomCenter

    var title: String {
        switch self {
        case .nearInput: "Near input"
        case .bottomCenter: "Bottom center"
        }
    }
}

private enum AnchorKind: String {
    case caret
    case field
}

/// Where the HUD is pinned while it is visible.
private enum HUDAnchor {
    /// Bottom-center of the screen with the pointer, the default when no target is known.
    case fallback(visibleFrame: NSRect)
    /// Bottom edge pinned above the target; grows upward.
    case above(bottomY: CGFloat, targetX: CGFloat, kind: AnchorKind, visibleFrame: NSRect)
    /// Top edge pinned below the target; grows downward.
    case below(topY: CGFloat, targetX: CGFloat, kind: AnchorKind, visibleFrame: NSRect)

    var label: String {
        switch self {
        case .fallback: "default"
        case .above(_, _, let kind, _): "\(kind.rawValue)-above"
        case .below(_, _, let kind, _): "\(kind.rawValue)-below"
        }
    }
}

/// A small floating panel that sits near the typing cursor, or at the bottom of the
/// screen with the pointer when the app doesn't expose one. It never becomes key or
/// activates Speak, so typing keeps going to the user's app.
@MainActor
final class HUDPanelController {
    private let panel: NSPanel
    private let position: () -> HUDPosition
    private var anchor: HUDAnchor?
    private var resizeObserver: NSObjectProtocol?

    private static let gap: CGFloat = 16
    private static let edgeMargin: CGFloat = 12
    /// Matches HUDView's horizontal padding so the inner text aligns with the caret.
    static let horizontalPadding: CGFloat = 16
    /// Listening header plus two lines of partial text.
    private static let maxExpandedHeight: CGFloat = 96
    /// A hung app answers Accessibility queries slowly; don't hold up showing the HUD.
    private static let axTimeout: Float = 0.25

    init(controller: SessionController, position: @escaping () -> HUDPosition, openSettings: @escaping () -> Void) {
        self.position = position
        panel = HUDWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 96),
                          styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        let view = HUDView(controller: controller, openSettings: openSettings)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        // A direct callback rather than observation tracking: a re-subscription
        // chain that breaks once would leave the HUD hidden for good.
        controller.hud.onContentChange = { [weak self] in self?.update($0) }
        // The hosting view resizes the panel as its content changes. AppKit keeps the
        // top-left corner fixed, so re-pin the anchored edge after every resize.
        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyAnchor() }
        }
    }

    private func update(_ content: HUDContent?) {
        guard content != nil else {
            panel.orderOut(nil)
            anchor = nil
            return
        }
        let wasVisible = panel.isVisible
        if !wasVisible {
            anchor = chooseAnchor()
            applyAnchor()
            rejoinAllSpaces()
        }
        panel.orderFrontRegardless()
        if wasVisible {
            // Lay out the new content now so the resize (and re-pinning) happens before drawing.
            panel.contentView?.layoutSubtreeIfNeeded()
            applyAnchor()
        } else {
            Log.session.info("hud shown visible=\(self.panel.isVisible, privacy: .public) activeSpace=\(self.panel.isOnActiveSpace, privacy: .public) occluded=\(!self.panel.occlusionState.contains(.visible), privacy: .public) y=\(Int(self.panel.frame.minY), privacy: .public) anchor=\(self.anchor?.label ?? "none", privacy: .public)")
        }
    }

    /// A hidden panel with .canJoinAllSpaces can be pinned by the window server to
    /// the Space where it was last ordered out, so the next show lands on that Space
    /// and not on the active one, including another app's full-screen or Split View
    /// Space. Setting the same behavior again is ignored; dropping .canJoinAllSpaces
    /// and restoring it after a flush makes the panel join every Space again.
    private func rejoinAllSpaces() {
        let behavior = panel.collectionBehavior
        guard behavior.contains(.canJoinAllSpaces) else { return }
        panel.collectionBehavior = behavior.subtracting(.canJoinAllSpaces)
        CATransaction.flush()
        panel.collectionBehavior = behavior
    }

    /// Tooltip-style: above the target when the fully expanded HUD fits there, otherwise
    /// below it. Falls back to the default position when neither caret nor text box is known.
    private func chooseAnchor() -> HUDAnchor? {
        if position() == .nearInput, let (rect, screen, kind) = Self.anchorTarget() {
            let visible = screen.visibleFrame
            let needed = max(currentSize.height, Self.maxExpandedHeight)
            // Shift left by our inner padding so the HUD's text lines up with the caret or text-area leading edge.
            let targetX = rect.minX - Self.horizontalPadding
            if rect.maxY + Self.gap + needed <= visible.maxY - Self.edgeMargin {
                return .above(bottomY: rect.maxY + Self.gap, targetX: targetX, kind: kind, visibleFrame: visible)
            }
            return .below(topY: rect.minY - Self.gap, targetX: targetX, kind: kind, visibleFrame: visible)
        }
        guard let screen = NSScreen.withPointer else { return nil }
        return .fallback(visibleFrame: screen.visibleFrame)
    }

    private var currentSize: NSSize {
        panel.frame.size
    }

    /// Places the panel for the current anchor and size, keeping it inside the screen.
    private func applyAnchor() {
        guard let anchor else { return }
        let size = currentSize
        let origin: NSPoint
        switch anchor {
        case .fallback(let visible):
            // Bottom-center of the screen that has the pointer.
            origin = NSPoint(x: visible.midX - size.width / 2, y: visible.minY + 72)
        case .above(let bottomY, let targetX, _, let visible):
            let y = min(bottomY, visible.maxY - Self.edgeMargin - size.height)
            origin = NSPoint(x: Self.clampedX(targetX: targetX, width: size.width, in: visible),
                             y: max(y, visible.minY + Self.edgeMargin))
        case .below(let topY, let targetX, _, let visible):
            let y = topY - size.height
            origin = NSPoint(x: Self.clampedX(targetX: targetX, width: size.width, in: visible),
                             y: max(min(y, visible.maxY - Self.edgeMargin - size.height), visible.minY + Self.edgeMargin))
        }
        if panel.frame.origin != origin {
            panel.setFrameOrigin(origin)
        }
    }

    private static func clampedX(targetX: CGFloat, width: CGFloat, in visible: NSRect) -> CGFloat {
        let lower = visible.minX + edgeMargin
        let upper = visible.maxX - width - edgeMargin
        guard upper >= lower else { return lower }
        return min(max(targetX, lower), upper)
    }

    /// Finds the best Accessibility anchor for the focused element: exact caret bounds first,
    /// then the focused text box's own frame when caret bounds aren't exposed.
    private static func anchorTarget() -> (NSRect, NSScreen, AnchorKind)? {
        guard AXIsProcessTrusted() else { return nil }
        // Ask the frontmost app for its own focus, as delivery does: system-wide focus
        // can follow Speak's own panels.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let root = frontPID.flatMap { $0 == ownPID ? nil : AXUIElementCreateApplication($0) } ?? AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(root, axTimeout)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        // Safe: the type ID was checked above.
        let element = unsafeDowncast(focused, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, axTimeout)

        if let axRect = caretAXRect(of: element), let (rect, screen) = toAppKit(axRect) {
            return (rect, screen, .caret)
        }
        if let axRect = fieldAXRect(of: element), let (rect, screen) = toAppKit(axRect),
           rect.width <= screen.visibleFrame.width * 0.9,
           rect.height <= screen.visibleFrame.height * 0.5 {
            return (rect, screen, .field)
        }
        return nil
    }

    private static func caretAXRect(of element: AXUIElement) -> CGRect? {
        var rangeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeValue) == .success,
              let rangeValue, CFGetTypeID(rangeValue) == AXValueGetTypeID() else { return nil }
        var selection = CFRange()
        // Safe: the type ID was checked above.
        guard AXValueGetValue(unsafeDowncast(rangeValue, to: AXValue.self), .cfRange, &selection),
              selection.location >= 0 else { return nil }

        if selection.length > 0 {
            // A selection: anchor to the whole selected span.
            if let rect = bounds(of: element, for: selection), isUsable(rect, allowWide: true) { return rect }
            return nil
        }
        // An insertion point: a zero-length range gives the caret rect.
        if let rect = bounds(of: element, for: CFRange(location: selection.location, length: 0)),
           isUsable(rect, allowWide: false) {
            return rect
        }
        if let rect = bounds(of: element, for: CFRange(location: selection.location, length: 1)),
           isUsable(rect, allowWide: false) {
            // Some apps only answer for a real character; the caret is at its leading edge.
            return CGRect(x: rect.minX, y: rect.minY, width: 0, height: rect.height)
        }
        if selection.location > 0,
           let rect = bounds(of: element, for: CFRange(location: selection.location - 1, length: 1)),
           isUsable(rect, allowWide: false) {
            // End of a line or field: use the trailing edge of the previous character.
            return CGRect(x: rect.maxX, y: rect.minY, width: 0, height: rect.height)
        }
        return nil
    }

    private static let textInputRoles: Set<String> = [
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        kAXComboBoxRole as String,
        "AXSearchField",
    ]

    /// The focused text input's own frame in AX coordinates, used when caret bounds aren't exposed.
    private static func fieldAXRect(of element: AXUIElement) -> CGRect? {
        var isTextInput = false
        var roleValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleValue) == .success,
           let role = roleValue as? String, textInputRoles.contains(role) {
            isTextInput = true
        }
        if !isTextInput {
            var editableValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editableValue) == .success,
               let editable = editableValue as? Bool, editable {
                isTextInput = true
            }
        }
        guard isTextInput else { return nil }

        var posValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let posValue, CFGetTypeID(posValue) == AXValueGetTypeID(),
              let sizeValue, CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(posValue, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeDowncast(sizeValue, to: AXValue.self), .cgSize, &size) else { return nil }
        let rect = CGRect(origin: origin, size: size)
        let values = [rect.minX, rect.minY, rect.width, rect.height]
        guard values.allSatisfy({ $0.isFinite }),
              rect.width >= 40, rect.height >= 16, rect.height <= 400 else { return nil }
        return rect
    }

    /// Converts a Quartz/AX rect (origin top-left of primary display) to AppKit screen coordinates.
    private static func toAppKit(_ axRect: CGRect) -> (NSRect, NSScreen)? {
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }
        let rect = NSRect(x: axRect.minX, y: primaryHeight - axRect.minY - axRect.height,
                          width: axRect.width, height: axRect.height)
        let center = NSPoint(x: rect.midX, y: rect.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) else { return nil }
        return (rect, screen)
    }

    private static func bounds(of element: AXUIElement, for range: CFRange) -> CGRect? {
        var range = range
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXBoundsForRangeParameterizedAttribute as CFString, parameter, &value) == .success,
            let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        // Safe: the type ID was checked above.
        guard AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgRect, &rect) else { return nil }
        return rect
    }

    /// Rejects empty or bogus rects some apps return when they don't really support caret bounds.
    private static func isUsable(_ rect: CGRect, allowWide: Bool) -> Bool {
        let values = [rect.minX, rect.minY, rect.width, rect.height]
        guard values.allSatisfy({ $0.isFinite }) else { return false }
        if rect.origin == .zero && rect.size == .zero { return false }
        guard rect.height >= 4, rect.height <= 200, rect.width >= 0 else { return false }
        // A caret is a thin line; a wide rect for a zero-length range is the field, not the caret.
        if !allowWide, rect.width > 40 { return false }
        return true
    }
}

extension NSScreen {
    /// The screen the pointer is on, where the user is looking.
    @MainActor static var withPointer: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? main
    }
}

private final class HUDWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct HUDView: View {
    let controller: SessionController
    let openSettings: () -> Void
    @State private var listeningSince = Date()
    /// Where the pointer was when the current content appeared.
    @State private var pointerAtShow: NSPoint?

    var body: some View {
        Group {
            switch controller.hud.content {
            case .listening, .partial:
                listening
            case .processing, .rewriting:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(controller.hud.content == .rewriting ? "Rewriting…" : "Transcribing…")
                }
            case .result(let message):
                Label(message.text, systemImage: message == .empty ? "questionmark.circle" : "checkmark.circle")
            case .error(let message):
                error(message)
            case nil:
                EmptyView()
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, HUDPanelController.horizontalPadding)
        .padding(.vertical, 12)
        .frame(width: 360, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .onContinuousHover { phase in
            switch phase {
            case .active:
                // A pointer that was already resting here (a chat box sits in the same
                // spot) isn't the user reaching for the HUD, so it must not keep it open.
                if let pointerAtShow, NSEvent.mouseLocation != pointerAtShow { controller.hud.hover(true) }
            case .ended:
                controller.hud.hover(false)
            }
        }
        .onChange(of: controller.hud.content, initial: true) { pointerAtShow = NSEvent.mouseLocation }
        .onChange(of: isListening) { _, now in if now { listeningSince = Date() } }
    }

    private var isListening: Bool {
        switch controller.hud.content {
        case .listening, .partial: true
        default: false
        }
    }

    private var listening: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle().fill(.red).frame(width: 8, height: 8).accessibilityHidden(true)
                Text("Listening")
                TimelineView(.periodic(from: listeningSince, by: 1)) { context in
                    Text(elapsed(context.date)).monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer()
                LevelMeter(level: controller.level)
            }
            if case .partial(let text) = controller.hud.content {
                Text(text)
                    .lineLimit(2)
                    .truncationMode(.head)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func error(_ message: Messages) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(message.text, systemImage: "exclamationmark.triangle")
            HStack {
                if controller.lastTranscript != nil, message.isCopyFallback {
                    Button("Copy transcript") { Task { await controller.copyLast() } }
                }
                if message.needsSettings {
                    Button("Open Settings", action: openSettings)
                }
            }
            .controlSize(.small)
        }
    }

    private func elapsed(_ now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(listeningSince)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// A simple bar on a decibel scale. With Reduce Motion it jumps instead of animating.
private struct LevelMeter: View {
    let level: Float
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var fraction: Float { LevelMeterScale.fraction(rms: level) }

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(.quaternary)
            Capsule().fill(.secondary).frame(width: 60 * CGFloat(fraction))
        }
        .frame(width: 60, height: 6)
        .animation(reduceMotion ? nil : .linear(duration: 0.05), value: level)
        .accessibilityLabel("Input level")
        .accessibilityValue("\(Int(fraction * 100)) percent")
    }
}

private extension Messages {
    /// The text was copied instead of typed.
    var isCopyFallback: Bool {
        switch self {
        case .accessibility, .secure, .appChanged, .noField, .focusChanged, .modifiers: true
        default: false
        }
    }

    var needsSettings: Bool {
        switch self {
        case .mic, .accessibility, .inputMonitoring, .modelUnavailable: true
        default: false
        }
    }
}
