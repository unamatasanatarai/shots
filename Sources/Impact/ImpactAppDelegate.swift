import AppKit
import Foundation

public final class ImpactAppDelegate: NSObject, NSApplicationDelegate {
    private var lastCmdQTime: TimeInterval = 0
    /// Tracks whether a file was delivered via Apple Events (Finder "Open With", etc.)
    private var receivedOpenFileEvent: Bool = false

    // App hooks, swapped by tests so nothing opens, quits or waits
    /// Opens an image file in the editor
    var openImageFile: (URL) -> Void = { ImpactAppCoordinator.shared.openImageFile(url: $0) }
    /// Opens the empty editor window
    var openEmptyEditor: () -> Void = { ImpactAppCoordinator.shared.openEmptyEditor() }
    /// Runs a block on the main queue after a delay (seconds)
    var runAfter: (TimeInterval, @escaping () -> Void) -> Void = { delay, block in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: block)
    }
    /// Quits Impact
    var terminate: () -> Void = { NSApp.terminate(nil) }
    /// The window that shows the "press again" prompt
    var promptWindow: () -> NSWindow? = { NSApp.keyWindow ?? NSApp.windows.first }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        setupDoubleCmdQMonitor()
        performLaunchAction(Self.launchAction(for: CommandLine.arguments))
    }

    enum LaunchAction: Equatable {
        /// A file named on the command line (`--file <path>` or a bare first argument)
        case openFile(String)
        /// No file named: the empty editor, unless Finder delivers a file meanwhile
        case openEmptyEditor
    }

    static func launchAction(for args: [String]) -> LaunchAction {
        guard let path = fileFlagPath(in: args) ?? barePath(in: args) else { return .openEmptyEditor }
        return .openFile(path)
    }

    /// The path after `--file`, when one follows it
    static func fileFlagPath(in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: "--file"), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    /// A first argument that is not a flag
    static func barePath(in args: [String]) -> String? {
        guard args.count > 1, !args[1].hasPrefix("-") else { return nil }
        return args[1]
    }

    func performLaunchAction(_ action: LaunchAction) {
        switch action {
        case .openFile(let path):
            let open = openImageFile
            runAfter(0.1) { open(URL(fileURLWithPath: path)) }
        case .openEmptyEditor:
            // If macOS delivered an openFile Apple Event (e.g. Finder "Open With"), it arrives
            // between didFinishLaunching and next cycle. Wait briefly to skip empty state if file is incoming.
            runAfter(0.25) { [weak self] in self?.openEmptyEditorUnlessFileArrived() }
        }
    }

    func openEmptyEditorUnlessFileArrived() {
        guard !receivedOpenFileEvent else { return }
        openEmptyEditor()
    }

    public func application(_ application: NSApplication, openFile filename: String) -> Bool {
        receivedOpenFileEvent = true
        openImageFile(URL(fileURLWithPath: filename))
        return true
    }

    /// Quitting (double Cmd+Q, Dock, logout) closes every editor first, so it saves and copies exactly like
    /// closing the window does instead of dropping the annotations
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.closeEditorsForTermination(Self.openEditorPanels(in: NSApp.windows))
        return .terminateNow
    }

    /// The editor windows on screen or in the Dock
    static func openEditorPanels(in windows: [NSWindow]) -> [EditorPanel] {
        windows.compactMap { $0 as? EditorPanel }.filter(isOnScreenOrInDock)
    }

    static func isOnScreenOrInDock(_ window: NSWindow) -> Bool {
        window.isVisible || window.isMiniaturized
    }

    /// Closes each editor the way its close button does: commits typing, copies, saves unsaved work
    static func closeEditorsForTermination(_ panels: [EditorPanel]) {
        for panel in panels {
            panel.close()
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        LazyImagePasteboard.resolveBeforeTermination()
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openEmptyEditor()
        }
        return true
    }

    /// Always return false — termination after last window close is handled by
    /// ImpactAppCoordinator's onClose callback with a delayed check, which avoids
    /// the race condition during window swaps (old panel closed before new one shown).
    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    private func setupDoubleCmdQMonitor() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Self.monitoredKeyDown(event, delegate: self, at: ProcessInfo.processInfo.systemUptime)
        }
    }

    /// The key monitor's result: passes the event on once the delegate is gone
    static func monitoredKeyDown(_ event: NSEvent, delegate: ImpactAppDelegate?, at now: TimeInterval) -> NSEvent? {
        guard let delegate = delegate else { return event }
        return delegate.handleKeyDown(event, at: now)
    }

    /// Cmd+Q (keyCode 12 on macOS QWERTY, charactersIgnoringModifiers == "q")
    static func isQuitShortcut(_ event: NSEvent) -> Bool {
        let isQ = event.keyCode == 12 || event.charactersIgnoringModifiers?.lowercased() == "q"
        return event.modifierFlags.contains(.command) && isQ
    }

    /// Double Cmd+Q quits: the first press only shows a prompt. Returns the event to pass on, nil when consumed.
    func handleKeyDown(_ event: NSEvent, at now: TimeInterval) -> NSEvent? {
        guard Self.isQuitShortcut(event) else { return event }
        if now - lastCmdQTime <= 1.0 {
            // Double Cmd+Q triggered -> quit application
            terminate()
            return nil
        }
        // First Cmd+Q press -> record timestamp and show prompt
        lastCmdQTime = now
        showDoubleCmdQPrompt()
        return nil
    }

    static let doubleCmdQPromptID = NSUserInterfaceItemIdentifier("DoubleCmdQPromptPill")

    func showDoubleCmdQPrompt() {
        guard let window = promptWindow() else { return }
        Self.showDoubleCmdQPrompt(in: window)
    }

    static func showDoubleCmdQPrompt(in window: NSWindow) {
        // Subtle overlay HUD pill inside the active window
        let pillId = doubleCmdQPromptID
        window.contentView?.subviews.first(where: { $0.identifier == pillId })?.removeFromSuperview()

        let pill = NSVisualEffectView()
        pill.identifier = pillId
        pill.applyToastPillStyle()
        pill.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: "Press ⌘Q again to quit")
        label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        label.textColor = ImpactTheme.toastForeground
        label.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(label)

        if let container = window.contentView {
            container.addSubview(pill)
            NSLayoutConstraint.activate([
                pill.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                pill.centerYAnchor.constraint(equalTo: container.centerYAnchor, constant: -40),
                pill.heightAnchor.constraint(equalToConstant: 34),

                label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 16),
                label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -16),
                label.centerYAnchor.constraint(equalTo: pill.centerYAnchor)
            ])

            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak pill] in
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.25
                    pill?.animator().alphaValue = 0.0
                }, completionHandler: {
                    pill?.removeFromSuperview()
                })
            }
        }
    }
}
