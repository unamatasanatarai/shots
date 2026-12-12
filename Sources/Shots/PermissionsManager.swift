import Cocoa
import CoreGraphics
import ApplicationServices

/// Centralized manager for macOS system permissions required by Shots tools.
/// Both Screen Recording (CGPreflightScreenCaptureAccess) and Accessibility (AXIsProcessTrusted)
/// must be granted before any tool (screenshot, area screenshot, ruler, color picker, OCR, scrolling) can be used.
public final class PermissionsManager {
    public static let shared = PermissionsManager()

    /// Testing overrides to deterministically simulate permission states in unit tests
    public var screenRecordingOverride: Bool?
    public var accessibilityOverride: Bool?
    public var showAlerts: Bool = true

    public private(set) var promptCallCount: Int = 0
    public private(set) var lastPromptedTool: String?

    private var isAlertShowing: Bool = false

    /// The system calls behind the permission prompts, System Settings links and the modal alert
    struct SystemActions {
        var requestScreenRecording: () -> Void
        var requestAccessibility: () -> Void
        var openURL: (URL) -> Void
        var runAlert: (NSAlert) -> NSApplication.ModalResponse

        static let live = SystemActions(
            requestScreenRecording: { _ = CGRequestScreenCaptureAccess() },
            requestAccessibility: {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            },
            openURL: { _ = NSWorkspace.shared.open($0) },
            runAlert: { alert in
                NSApp.activate(ignoringOtherApps: true)
                return alert.runModal()
            }
        )
    }

    /// Test hook: replaces the system calls (prompts, opening System Settings, the modal alert loop)
    var systemActions = SystemActions.live

    public init() {
        // Automatically suppress modal alerts in test runner environments
        if ProcessInfo.processInfo.processName.contains("RunSwiftTests") ||
           CommandLine.arguments.contains(where: { $0.contains("RunSwiftTests") }) {
            showAlerts = false
        }
    }

    // MARK: - Permission Queries

    public var isScreenRecordingGranted: Bool {
        if let override = screenRecordingOverride {
            return override
        }
        return CGPreflightScreenCaptureAccess()
    }

    public var isAccessibilityGranted: Bool {
        if let override = accessibilityOverride {
            return override
        }
        return AXIsProcessTrusted()
    }

    /// True strictly when BOTH Screen Recording and Accessibility permissions are granted
    public var hasRequiredPermissions: Bool {
        return isScreenRecordingGranted && isAccessibilityGranted
    }

    public var missingPermissions: [String] {
        var missing: [String] = []
        if !isScreenRecordingGranted {
            missing.append("Screen Recording")
        }
        if !isAccessibilityGranted {
            missing.append("Accessibility")
        }
        return missing
    }

    public var missingPermissionsDescription: String {
        return missingPermissions.joined(separator: " and ")
    }

    // MARK: - Launch & Request Handlers

    /// Preflight and trigger native system permission dialogs on launch if not granted
    public func checkAndRequestOnLaunch() {
        if !isScreenRecordingGranted {
            requestScreenRecordingAccess()
        }
        if !isAccessibilityGranted {
            requestAccessibilityAccess()
        }
    }

    /// Triggers macOS system prompt for Screen Recording access
    public func requestScreenRecordingAccess() {
        systemActions.requestScreenRecording()
    }

    /// Triggers macOS system prompt for Accessibility access
    public func requestAccessibilityAccess() {
        systemActions.requestAccessibility()
    }

    public func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            systemActions.openURL(url)
        }
    }

    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            systemActions.openURL(url)
        }
    }

    public func openSystemSettingsForMissingPermissions() {
        if !isScreenRecordingGranted {
            requestScreenRecordingAccess()
            openScreenRecordingSettings()
        }
        if !isAccessibilityGranted {
            requestAccessibilityAccess()
            openAccessibilitySettings()
        }
    }

    // MARK: - Tool Usage Gate

    /// Verifies that both Screen Recording and Accessibility permissions are granted.
    /// If not granted, blocks tool execution, logs the blockage, and displays a permission alert.
    /// Returns `true` if all permissions are granted, `false` otherwise.
    @discardableResult
    public func ensurePermissions(for toolName: String) -> Bool {
        if hasRequiredPermissions {
            return true
        }

        promptCallCount += 1
        lastPromptedTool = toolName

        logBlockedTool(toolName)

        if showAlerts {
            schedulePermissionsAlert(for: toolName)
        }

        return false
    }

    private func logBlockedTool(_ toolName: String) {
        NSLog("Shots: Tool usage blocked for '%@'. Both Screen Recording and Accessibility permissions must be granted. (Screen Recording: %d, Accessibility: %d)",
              toolName, isScreenRecordingGranted ? 1 : 0, isAccessibilityGranted ? 1 : 0)
    }

    /// Presents the alert now on the main thread, or hops there first
    private func schedulePermissionsAlert(for toolName: String) {
        if Thread.isMainThread {
            presentPermissionsAlert(for: toolName)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.presentPermissionsAlert(for: toolName)
            }
        }
    }

    /// Body of the permissions alert: the status of each permission, plus the relaunch hint when
    /// Screen Recording is missing
    static func permissionsAlertText(toolName: String, screenRecordingGranted: Bool, accessibilityGranted: Bool) -> String {
        let screenStatus = screenRecordingGranted ? "Granted ✅" : "Missing ❌"
        let axStatus = accessibilityGranted ? "Granted ✅" : "Missing ❌"

        var text = """
        To use \(toolName), Shots requires both Screen Recording and Accessibility permissions:

        • Screen Recording: \(screenStatus)
        • Accessibility: \(axStatus)

        Both permissions must be granted in macOS System Settings before any tools can be used.
        """
        // macOS applies a new Screen Recording grant only when the app starts again: a running Shots keeps
        // reporting "missing" until it is relaunched
        if !screenRecordingGranted {
            text += "\n\nAlready turned on Screen Recording for Shots? macOS applies it only after Shots restarts: click Relaunch Shots."
        }
        return text
    }

    public func presentPermissionsAlert(for toolName: String) {
        guard !isAlertShowing else { return }
        isAlertShowing = true
        defer { isAlertShowing = false }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Permissions Required"

        let screenRecordingMissing = !isScreenRecordingGranted
        alert.informativeText = Self.permissionsAlertText(
            toolName: toolName,
            screenRecordingGranted: !screenRecordingMissing,
            accessibilityGranted: isAccessibilityGranted
        )

        var actions: [() -> Void] = []
        func button(_ title: String, _ action: @escaping () -> Void) {
            alert.addButton(withTitle: title)
            actions.append(action)
        }
        button("Open System Settings") { [weak self] in self?.openSystemSettingsForMissingPermissions() }
        if screenRecordingMissing {
            button("Relaunch Shots") { [weak self] in self?.relaunch() }
        }
        button("Open Preferences...") { PreferencesWindowController.shared.showWindow() }
        button("Cancel") {}

        // Button responses are .alertFirstButtonReturn (1000), 1001, ... in the order added
        let index = systemActions.runAlert(alert).rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if actions.indices.contains(index) {
            actions[index]()
        }
    }

    /// Quits and reopens Shots (a helper shell waits for this process to exit, then opens the bundle again)
    public func relaunch() {
        let helper = Self.makeRelaunchHelper(bundlePath: Bundle.main.bundlePath, pid: ProcessInfo.processInfo.processIdentifier)
        Self.launchRelaunchHelper(helper, run: { try $0.run() }, terminate: { NSApp.terminate(nil) })
    }

    /// A shell that waits for process `pid` to exit, then opens the bundle at `bundlePath`
    static func makeRelaunchHelper(bundlePath: String, pid: Int32) -> Process {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.1; done; /usr/bin/open \"$0\"", bundlePath]
        return helper
    }

    /// Starts the helper and quits; stays running (and logs) when the helper cannot start
    static func launchRelaunchHelper(_ helper: Process, run: (Process) throws -> Void, terminate: () -> Void) {
        do {
            try run(helper)
            terminate()
        } catch {
            NSLog("Shots: relaunch failed: %@", error.localizedDescription)
        }
    }

    /// Reset any test overrides and prompt counters
    public func resetTestingState() {
        screenRecordingOverride = nil
        accessibilityOverride = nil
        promptCallCount = 0
        lastPromptedTool = nil
        isAlertShowing = false
    }
}
