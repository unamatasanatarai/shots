import Cocoa

public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBarController: StatusBarController?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Enforce accessory / agent mode: no icon in macOS Dock or Cmd+Tab switcher
        NSApp.setActivationPolicy(.accessory)

        // Preflight and request Screen Recording and Accessibility permissions if not granted
        PermissionsManager.shared.checkAndRequestOnLaunch()

        // Eagerly initialize persistent configuration
        _ = AppSettings.shared

        // Wire global hardware hotkey triggers to capture actions
        HotKeyManager.shared.onAreaCaptureTrigger = {
            CaptureManager.shared.startRegionCapture()
        }
        HotKeyManager.shared.onFullscreenCaptureTrigger = {
            CaptureManager.shared.captureFullscreen()
        }
        HotKeyManager.shared.onRepeatCaptureTrigger = {
            CaptureManager.shared.repeatPreviousScreenshot()
        }
        HotKeyManager.shared.onOCRCaptureTrigger = {
            CaptureManager.shared.startOCRRecognition()
        }
        HotKeyManager.shared.onScrollingCaptureTrigger = {
            CaptureManager.shared.startScrollingCapture()
        }
        HotKeyManager.shared.onRulerTrigger = {
            CaptureManager.shared.startRuler()
        }
        HotKeyManager.shared.onColorPickerTrigger = {
            CaptureManager.shared.startColorPicker()
        }
        HotKeyManager.shared.onTrigger = {
            CaptureManager.shared.startRegionCapture()
        }

        // Initialize status bar controller and dynamic menu
        statusBarController = StatusBarController()

        // Handle CLI or initial arguments
        Self.openImpactArgument(
            in: CommandLine.arguments,
            schedule: { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: $0) },
            open: { ImpactLauncher.shared.openImageFile(url: $0) }
        )

        NSLog("Shots app initialized successfully. Global hotkey active: %@", AppSettings.shared.hotkeyDisplayString)
    }

    /// The path following `--impact` on the command line, if any
    static func impactPathArgument(in arguments: [String]) -> String? {
        guard let impactIdx = arguments.firstIndex(of: "--impact"), impactIdx + 1 < arguments.count else {
            return nil
        }
        return arguments[impactIdx + 1]
    }

    /// Schedules opening the `--impact` file argument, if any
    static func openImpactArgument(
        in arguments: [String],
        schedule: (@escaping () -> Void) -> Void,
        open: @escaping (URL) -> Void
    ) {
        guard let path = impactPathArgument(in: arguments) else { return }
        schedule { open(URL(fileURLWithPath: path)) }
    }

    public func application(_ application: NSApplication, openFile filename: String) -> Bool {
        ImpactLauncher.shared.openImageFile(url: URL(fileURLWithPath: filename))
        return true
    }

    public func applicationWillTerminate(_ notification: Notification) {
        HotKeyManager.shared.unregisterHotkey()
        LazyImagePasteboard.resolveBeforeTermination()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Run continuously in menu bar status item area
        return false
    }
}
