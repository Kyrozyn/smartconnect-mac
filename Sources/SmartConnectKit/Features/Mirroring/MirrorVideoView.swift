import AppKit
import CoreGraphics
import Foundation
import os
import SwiftUI
@preconcurrency import WebRTC

/// Hardware-accelerated Metal video view (`RTCMTLNSVideoView`) wrapped for SwiftUI, capturing
/// mouse, scroll and keyboard events and forwarding them to Service 16 in frame-pixel coordinates.
public struct MirrorVideoView: NSViewRepresentable {
    public let sessionId: Int64
    public let bridge: WebRTCSessionBridge?
    public let streamSize: CGSize
    public let service: ScreenMirrorService
    public let windowIcon: NSImage?
    public let onWindowFocused: (@MainActor () -> Void)?
    public let onWindowAttached: (@MainActor (NSWindow?) -> Void)?

    public init(
        sessionId: Int64,
        bridge: WebRTCSessionBridge?,
        streamSize: CGSize,
        service: ScreenMirrorService,
        windowIcon: NSImage? = nil,
        onWindowFocused: (@MainActor () -> Void)? = nil,
        onWindowAttached: (@MainActor (NSWindow?) -> Void)? = nil
    ) {
        self.sessionId = sessionId
        self.bridge = bridge
        self.streamSize = streamSize
        self.service = service
        self.windowIcon = windowIcon
        self.onWindowFocused = onWindowFocused
        self.onWindowAttached = onWindowAttached
    }

    public func makeNSView(context: Context) -> MirrorContainerNSView {
        let view = MirrorContainerNSView(sessionId: sessionId, service: service)
        view.streamSize = streamSize
        view.windowIcon = windowIcon
        view.onWindowFocused = onWindowFocused
        view.onWindowAttached = onWindowAttached
        view.attach(to: bridge)
        return view
    }

    public func updateNSView(_ nsView: MirrorContainerNSView, context: Context) {
        nsView.updateStreamSize(streamSize)
        nsView.updateWindowIcon(windowIcon)
        nsView.onWindowFocused = onWindowFocused
        nsView.onWindowAttached = onWindowAttached
        nsView.attach(to: bridge)
    }

    public static func dismantleNSView(_ nsView: MirrorContainerNSView, coordinator: ()) {
        nsView.detach()
    }
}

@MainActor
public final class MirrorContainerNSView: NSView, RTCVideoViewDelegate {
    private nonisolated static let logger = Logger(subsystem: "com.smartconnectmac.app", category: "MirrorView")

    private let sessionId: Int64
    private let service: ScreenMirrorService
    private let metalView: RTCMTLNSVideoView
    private weak var attachedBridge: WebRTCSessionBridge?
    private var trackingArea: NSTrackingArea?
    private var heldModifierKeyCodes: Set<UInt16> = []
    private var lastAppliedAspectSize: CGSize = .zero
    private var windowKeyObserver: (any NSObjectProtocol)?

    var streamSize: CGSize = CGSize(width: 1080, height: 1920)
    var windowIcon: NSImage?
    var onWindowFocused: (@MainActor () -> Void)?
    var onWindowAttached: (@MainActor (NSWindow?) -> Void)?

    init(sessionId: Int64, service: ScreenMirrorService) {
        self.sessionId = sessionId
        self.service = service
        self.metalView = RTCMTLNSVideoView(frame: NSRect(x: 0, y: 0, width: 360, height: 640))
        super.init(frame: NSRect(x: 0, y: 0, width: 360, height: 640))

        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        metalView.translatesAutoresizingMaskIntoConstraints = true
        metalView.autoresizingMask = [.width, .height]
        metalView.delegate = self
        addSubview(metalView)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let existing = windowKeyObserver {
            NotificationCenter.default.removeObserver(existing)
            windowKeyObserver = nil
        }
        guard let window else {
            onWindowAttached?(nil)
            return
        }
        onWindowAttached?(window)
        window.miniwindowImage = windowIcon
        windowKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onWindowFocused?()
            }
        }
        syncWindowAspectRatio(forceResize: true)
        NSApplication.shared.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(self)
        onWindowFocused?()
    }

    func updateWindowIcon(_ icon: NSImage?) {
        windowIcon = icon
        window?.miniwindowImage = icon
    }

    func updateStreamSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        streamSize = size
        syncWindowAspectRatio(forceResize: false)
    }

    private func syncWindowAspectRatio(forceResize: Bool) {
        guard let window, streamSize.width > 0, streamSize.height > 0 else { return }

        let newRatio = streamSize.width / streamSize.height
        let oldRatio = lastAppliedAspectSize.height > 0
            ? (lastAppliedAspectSize.width / lastAppliedAspectSize.height)
            : 0
        guard forceResize || abs(newRatio - oldRatio) > 0.005 else { return }
        lastAppliedAspectSize = streamSize

        let oldFrame = window.frame
        let contentRect = window.contentRect(forFrameRect: oldFrame)
        let layoutRect = window.contentLayoutRect
        let chromeHeight = max(0, contentRect.height - layoutRect.height)

        let visibleFrame = window.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxVideoH = max(320, visibleFrame.height * 0.85 - chromeHeight)
        let maxVideoW = max(320, visibleFrame.width * 0.85)

        let baseH = layoutRect.height > 100 ? layoutRect.height : max(640, contentRect.height - chromeHeight)
        var videoH = min(max(baseH, 420), maxVideoH)
        var videoW = (videoH * newRatio).rounded()
        if videoW > maxVideoW {
            videoW = maxVideoW.rounded()
            videoH = (videoW / newRatio).rounded()
        }

        let targetContentSize = NSSize(width: videoW, height: videoH + chromeHeight)
        window.contentMinSize = NSSize(width: 240, height: 240)
        window.contentAspectRatio = targetContentSize

        let oldContentOrigin = contentRect.origin
        var newFrame = window.frameRect(forContentRect: NSRect(origin: oldContentOrigin, size: targetContentSize))
        // Keep the window's top-left corner anchored and stay inside visible screen bounds.
        newFrame.origin.x = oldFrame.origin.x
        newFrame.origin.y = oldFrame.maxY - newFrame.height
        if newFrame.maxX > visibleFrame.maxX {
            newFrame.origin.x = max(visibleFrame.minX, visibleFrame.maxX - newFrame.width)
        }
        if newFrame.minY < visibleFrame.minY {
            newFrame.origin.y = visibleFrame.minY
        }
        window.setFrame(newFrame, display: true, animate: false)
    }

    public override func layout() {
        super.layout()
        metalView.frame = bounds
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override var acceptsFirstResponder: Bool { true }

    public override func resignFirstResponder() -> Bool {
        releaseAllModifiers()
        return super.resignFirstResponder()
    }

    func attach(to bridge: WebRTCSessionBridge?) {
        guard attachedBridge !== bridge else { return }
        releaseAllModifiers()
        attachedBridge?.detachRenderer(metalView)
        attachedBridge = bridge
        bridge?.attachRenderer(metalView)
    }

    func detach() {
        releaseAllModifiers()
        onWindowAttached?(nil)
        if let existing = windowKeyObserver {
            NotificationCenter.default.removeObserver(existing)
            windowKeyObserver = nil
        }
        attachedBridge?.detachRenderer(metalView)
        attachedBridge = nil
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: RTCVideoViewDelegate

    nonisolated public func videoView(_ videoView: any RTCVideoRenderer, didChangeVideoSize size: CGSize) {
        Self.logger.notice("RTCMTLNSVideoView didChangeVideoSize: \(size.width, privacy: .public)x\(size.height, privacy: .public)")
        Task { @MainActor [weak self] in
            self?.updateStreamSize(size)
        }
    }

    // MARK: Coordinate mapping

    /// Maps a point in view coordinates (origin bottom-left) to Android frame pixels (origin top-left),
    /// accounting for aspect-fit letterboxing inside the view.
    private func framePoint(for event: NSEvent) -> (x: Int, y: Int)? {
        let loc = convert(event.locationInWindow, from: nil)
        guard bounds.width > 0, bounds.height > 0, streamSize.width > 0, streamSize.height > 0 else { return nil }

        let scale = min(bounds.width / streamSize.width, bounds.height / streamSize.height)
        let drawnW = streamSize.width * scale
        let drawnH = streamSize.height * scale
        let originX = (bounds.width - drawnW) * 0.5
        let originY = (bounds.height - drawnH) * 0.5

        let normX = (loc.x - originX) / drawnW
        // AppKit origin is bottom-left; Android frame origin is top-left.
        let normY = 1.0 - ((loc.y - originY) / drawnH)
        guard (0.0...1.0).contains(normX), (0.0...1.0).contains(normY) else { return nil }

        return (
            Int((normX * streamSize.width).rounded()),
            Int((normY * streamSize.height).rounded())
        )
    }

    // MARK: Mouse & Scroll events

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        forwardMouseButton(button: 1, down: true, event: event)
    }

    public override func mouseUp(with event: NSEvent) {
        forwardMouseButton(button: 1, down: false, event: event)
    }

    public override func rightMouseDown(with event: NSEvent) {
        forwardMouseButton(button: 3, down: true, event: event)
    }

    public override func rightMouseUp(with event: NSEvent) {
        forwardMouseButton(button: 3, down: false, event: event)
    }

    public override func otherMouseDown(with event: NSEvent) {
        forwardMouseButton(button: 2, down: true, event: event)
    }

    public override func otherMouseUp(with event: NSEvent) {
        forwardMouseButton(button: 2, down: false, event: event)
    }

    public override func mouseMoved(with event: NSEvent) {
        forwardMouseMove(event: event)
    }

    public override func mouseDragged(with event: NSEvent) {
        forwardMouseMove(event: event)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        forwardMouseMove(event: event)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard let pt = framePoint(for: event), abs(event.scrollingDeltaY) > 0.1 else { return }
        let scrollDown = event.scrollingDeltaY < 0
        let sid = sessionId
        let svc = service
        Task {
            await svc.sendMouseButton(sessionId: sid, button: 4, x: pt.x, y: pt.y, down: scrollDown)
        }
    }

    private func forwardMouseMove(event: NSEvent) {
        guard let pt = framePoint(for: event) else { return }
        let sid = sessionId
        let svc = service
        Task {
            await svc.sendMouseMove(sessionId: sid, x: pt.x, y: pt.y)
        }
    }

    private func forwardMouseButton(button: Int, down: Bool, event: NSEvent) {
        guard let pt = framePoint(for: event) else { return }
        let sid = sessionId
        let svc = service
        Task {
            await svc.sendMouseButton(sessionId: sid, button: button, x: pt.x, y: pt.y, down: down)
        }
    }

    // MARK: Keyboard events

    public override func keyDown(with event: NSEvent) {
        guard let mapped = MirrorInputForwarder.macKeyCodeToATScancode(event.keyCode) else { return }
        let sid = sessionId
        let svc = service
        Task {
            await svc.sendKey(sessionId: sid, keyCode: mapped.key, flags: mapped.flags, down: true)
        }
    }

    public override func keyUp(with event: NSEvent) {
        guard let mapped = MirrorInputForwarder.macKeyCodeToATScancode(event.keyCode) else { return }
        let sid = sessionId
        let svc = service
        Task {
            await svc.sendKey(sessionId: sid, keyCode: mapped.key, flags: mapped.flags, down: false)
        }
    }

    public override func flagsChanged(with event: NSEvent) {
        let code = event.keyCode
        guard let flag = Self.modifierFlag(for: code),
              let mapped = MirrorInputForwarder.macKeyCodeToATScancode(code)
        else { return }

        let sid = sessionId
        let svc = service

        if code == 0x39 { // Caps Lock toggles state on macOS; forward as press+release.
            Task {
                await svc.sendKey(sessionId: sid, keyCode: mapped.key, flags: mapped.flags, down: true)
                await svc.sendKey(sessionId: sid, keyCode: mapped.key, flags: mapped.flags, down: false)
            }
            return
        }

        let isDown = event.modifierFlags.contains(flag)
        if isDown {
            guard heldModifierKeyCodes.insert(code).inserted else { return }
            Task {
                await svc.sendKey(sessionId: sid, keyCode: mapped.key, flags: mapped.flags, down: true)
            }
        } else {
            // Release this modifier (or any held keys sharing this flag when the last one lifts).
            let codesToRelease = heldModifierKeyCodes.filter { Self.modifierFlag(for: $0) == flag }
            guard !codesToRelease.isEmpty else { return }
            for released in codesToRelease {
                heldModifierKeyCodes.remove(released)
                if let m = MirrorInputForwarder.macKeyCodeToATScancode(released) {
                    Task {
                        await svc.sendKey(sessionId: sid, keyCode: m.key, flags: m.flags, down: false)
                    }
                }
            }
        }
    }

    private func releaseAllModifiers() {
        let codes = heldModifierKeyCodes
        heldModifierKeyCodes.removeAll()
        let sid = sessionId
        let svc = service
        for code in codes {
            if let mapped = MirrorInputForwarder.macKeyCodeToATScancode(code) {
                Task {
                    await svc.sendKey(sessionId: sid, keyCode: mapped.key, flags: mapped.flags, down: false)
                }
            }
        }
    }

    private static func modifierFlag(for keyCode: UInt16) -> NSEvent.ModifierFlags? {
        switch keyCode {
        case 0x38, 0x3C: .shift
        case 0x3B, 0x3E: .control
        case 0x3A, 0x3D: .option
        case 0x37, 0x36: .command
        case 0x39: .capsLock
        default: nil
        }
    }
}
