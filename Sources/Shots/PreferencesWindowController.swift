import Cocoa
import SwiftUI

public final class PreferencesWindow: NSWindow {
    override public func cancelOperation(_ sender: Any?) {
        close()
    }

    override public func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            close()
            return
        }
        super.keyDown(with: event)
    }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 { // Escape
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

public final class PreferencesWindowController: NSWindowController, NSWindowDelegate {
    public static let shared = PreferencesWindowController()

    /// Re-checks missing permissions while the window is open; stopped on close so a hidden window never wakes the app
    private(set) var permissionPollTimer: Timer?

    private let hasRequiredPermissions: () -> Bool
    private let scheduleTimer: (Timer) -> Void
    private let present: (NSWindow) -> Void

    private convenience init() {
        self.init(contentViewController: NSHostingController(rootView: PreferencesView()))
    }

    init(
        contentViewController: NSViewController,
        hasRequiredPermissions: @escaping () -> Bool = { PermissionsManager.shared.hasRequiredPermissions },
        scheduleTimer: @escaping (Timer) -> Void = { RunLoop.main.add($0, forMode: .default) },
        present: @escaping (NSWindow) -> Void = PreferencesWindowController.bringToFront
    ) {
        self.hasRequiredPermissions = hasRequiredPermissions
        self.scheduleTimer = scheduleTimer
        self.present = present
        let window = PreferencesWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 435),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.center()
        window.title = "Shots Preferences"
        window.contentViewController = contentViewController
        window.isReleasedWhenClosed = false
        window.level = .normal
        window.collectionBehavior = [.moveToActiveSpace]
        window.acceptsMouseMovedEvents = true

        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Centers the window, orders it front and activates the app
    static func bringToFront(_ window: NSWindow) {
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func showWindow() {
        guard let window = self.window else { return }

        // Restore cursor visibility and system arrow cursor
        NSCursor.unhide()
        NSCursor.arrow.set()
        CGDisplayShowCursor(kCGNullDirectDisplay)

        // Signal PreferencesView to re-evaluate permissions without discarding view state
        NotificationCenter.default.post(name: NSNotification.Name("PreferencesViewRefreshPermissions"), object: nil)

        present(window)
        startPermissionPolling()
    }

    func startPermissionPolling() {
        stopPermissionPolling()
        guard !hasRequiredPermissions() else { return }
        let timer = Timer(timeInterval: 2.5, repeats: true) { [weak self] timer in
            self?.pollPermissions(timer)
        }
        timer.tolerance = 0.5
        scheduleTimer(timer)
        permissionPollTimer = timer
    }

    /// One poll tick: asks the view to refresh, and stops polling once everything is granted
    func pollPermissions(_ timer: Timer) {
        NotificationCenter.default.post(name: NSNotification.Name("PreferencesViewRefreshPermissions"), object: nil)
        guard hasRequiredPermissions() else { return }
        timer.invalidate()
        permissionPollTimer = nil
    }

    private func stopPermissionPolling() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
    }

    public func windowWillClose(_ notification: Notification) {
        stopPermissionPolling()
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        NSCursor.unhide()
        NSCursor.arrow.set()
    }

    public func windowDidResignKey(_ notification: Notification) {
        NotificationCenter.default.post(name: NSNotification.Name("PreferencesWindowDidResignKey"), object: nil)
    }
}
