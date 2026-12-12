import Cocoa

/// Floating HUD window that displays a visual countdown (3... 2... 1...)
/// on the active screen before a delayed capture is performed.
/// Click-through, borderless, silent, and keeps the system cursor visible.
public final class CountdownHUDController {
    public static let shared = CountdownHUDController()

    private var hudPanel: NSPanel?
    private var numberLabel: NSTextField?
    private var subtitleLabel: NSTextField?
    private var countdownTimer: Timer?
    private var remainingSeconds: Int = 0

    private var onCompleteHandler: (() -> Void)?
    private var onCancelHandler: (() -> Void)?

    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?

    public private(set) var isCountingDown: Bool = false
    private var pendingCompletionWorkItem: DispatchWorkItem?

    /// The system calls behind the countdown: cursor, timer, HUD presentation, key monitors and the final delay
    struct Environment {
        var showCursor: () -> Void
        var activeScreen: () -> NSScreen?
        var scheduleTimer: (@escaping (Timer) -> Void) -> Timer
        var orderFront: (NSPanel) -> Void
        var addLocalMonitor: (@escaping (NSEvent) -> NSEvent?) -> Any?
        var addGlobalMonitor: (@escaping (NSEvent) -> Void) -> Any?
        var removeMonitor: (Any) -> Void
        var onMain: (@escaping () -> Void) -> Void
        var afterDelay: (TimeInterval, DispatchWorkItem) -> Void

        static let live = Environment(
            showCursor: {
                NSCursor.unhide()
                NSCursor.arrow.set()
                CGDisplayShowCursor(kCGNullDirectDisplay)
            },
            activeScreen: { CaptureService.shared.activeScreen() },
            scheduleTimer: { block in
                let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true, block: block)
                RunLoop.main.add(timer, forMode: .common)
                return timer
            },
            orderFront: { $0.orderFrontRegardless() },
            addLocalMonitor: { NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: $0) },
            addGlobalMonitor: { NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: $0) },
            removeMonitor: { NSEvent.removeMonitor($0) },
            onMain: { DispatchQueue.main.async(execute: $0) },
            afterDelay: { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) }
        )
    }

    private let environment: Environment

    init(environment: Environment = .live) {
        self.environment = environment
    }

    // MARK: - Public API

    /// Starts a visual countdown for the specified number of seconds.
    /// - Parameters:
    ///   - seconds: Number of seconds to count down (must be > 0).
    ///   - screen: The screen on which the HUD should appear (defaults to activeScreen).
    ///   - onComplete: Callback executed when the countdown reaches 0.
    ///   - onCancel: Callback executed if the user presses Escape to cancel.
    public func startCountdown(
        seconds: Int,
        screen: NSScreen? = nil,
        onComplete: @escaping () -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        cancel()

        guard seconds > 0 else {
            onComplete()
            return
        }

        // Guarantee that the mouse cursor is visible and not hidden
        environment.showCursor()

        isCountingDown = true
        remainingSeconds = seconds
        onCompleteHandler = onComplete
        onCancelHandler = onCancel

        createAndShowHUD(on: hudScreen(requested: screen))
        installEscapeMonitors()

        countdownTimer = environment.scheduleTimer { [weak self] timer in
            self?.tick() ?? timer.invalidate()
        }
    }

    /// The requested screen, else the active one, else the main screen
    func hudScreen(requested: NSScreen?) -> NSScreen {
        requested ?? environment.activeScreen() ?? Self.mainScreen()
    }

    /// The main screen (a blank screen object without displays)
    static func mainScreen(_ main: NSScreen? = NSScreen.main) -> NSScreen {
        main ?? NSScreen()
    }

    /// Aborts any active countdown immediately and dismisses the HUD.
    public func cancel() {
        let wasPending = (pendingCompletionWorkItem != nil)
        pendingCompletionWorkItem?.cancel()
        pendingCompletionWorkItem = nil

        guard isCountingDown || wasPending else { return }
        cleanup()
        let cancelHandler = onCancelHandler
        onCancelHandler = nil
        onCompleteHandler = nil
        cancelHandler?()
    }

    // MARK: - Countdown Loop

    func tick() {
        remainingSeconds -= 1
        if remainingSeconds > 0 {
            updateHUD()
            // Maintain visible arrow cursor during every tick
            environment.showCursor()
        } else {
            complete()
        }
    }

    private func complete() {
        let completeHandler = onCompleteHandler
        onCompleteHandler = nil
        cleanup()

        // Allow Window Server to flush away the HUD before capturing screen pixels
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingCompletionWorkItem = nil
            self.onCancelHandler = nil
            completeHandler?()
        }
        pendingCompletionWorkItem = workItem
        environment.afterDelay(0.06, workItem)
    }

    private func cleanup() {
        isCountingDown = false
        countdownTimer?.invalidate()
        countdownTimer = nil

        removeEscapeMonitors()

        hudPanel?.orderOut(nil)
        hudPanel = nil
        numberLabel = nil
        subtitleLabel = nil
        CATransaction.flush()
    }

    // MARK: - HUD Presentation

    /// Countdown panel; excluded from screen captures so it can never appear in the delayed shot
    static func makeCountdownPanel(frame: NSRect) -> NSPanel {
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)) + 2)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.sharingType = .none
        return panel
    }

    private func createAndShowHUD(on screen: NSScreen) {
        let panel = makeHUDPanel(on: screen)
        environment.orderFront(panel)
        self.hudPanel = panel
    }

    /// Builds the countdown panel centred on the screen (not shown yet) and keeps its labels
    func makeHUDPanel(on screen: NSScreen) -> NSPanel {
        let panelSize = NSSize(width: 160, height: 160)
        let screenFrame = screen.frame
        let origin = NSPoint(
            x: screenFrame.midX - (panelSize.width / 2.0),
            y: screenFrame.midY - (panelSize.height / 2.0)
        )

        let panel = Self.makeCountdownPanel(frame: NSRect(origin: origin, size: panelSize))

        let visualEffect = NSVisualEffectView(frame: NSRect(origin: .zero, size: panelSize))
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 28
        visualEffect.layer?.masksToBounds = true
        visualEffect.layer?.borderWidth = 0.0
        visualEffect.layer?.borderColor = nil

        let container = NSView(frame: NSRect(origin: .zero, size: panelSize))

        // Timer symbol icon
        let iconImageView = NSImageView(frame: NSRect(x: (panelSize.width - 24) / 2, y: 116, width: 24, height: 24))
        Self.applyTimerIcon(NSImage(systemSymbolName: "timer", accessibilityDescription: "Timer"), to: iconImageView)
        container.addSubview(iconImageView)

        // Large Countdown Digit
        let numLabel = NSTextField(labelWithString: "\(remainingSeconds)")
        numLabel.frame = NSRect(x: 10, y: 46, width: panelSize.width - 20, height: 64)
        numLabel.alignment = .center
        numLabel.font = NSFont.systemFont(ofSize: 52, weight: .bold)
        numLabel.textColor = .white
        container.addSubview(numLabel)
        self.numberLabel = numLabel

        // Subtitle status label
        let subLabel = NSTextField(labelWithString: "Capturing in \(remainingSeconds)s")
        subLabel.frame = NSRect(x: 10, y: 26, width: panelSize.width - 20, height: 16)
        subLabel.alignment = .center
        subLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        subLabel.textColor = NSColor.white.withAlphaComponent(0.85)
        container.addSubview(subLabel)
        self.subtitleLabel = subLabel

        // Escape hint
        let escLabel = NSTextField(labelWithString: "Esc to cancel")
        escLabel.frame = NSRect(x: 10, y: 10, width: panelSize.width - 20, height: 14)
        escLabel.alignment = .center
        escLabel.font = NSFont.systemFont(ofSize: 10, weight: .regular)
        escLabel.textColor = NSColor.white.withAlphaComponent(0.5)
        container.addSubview(escLabel)

        visualEffect.addSubview(container)
        panel.contentView = visualEffect
        return panel
    }

    /// Shows the timer symbol, tinted, when it exists
    static func applyTimerIcon(_ icon: NSImage?, to imageView: NSImageView) {
        guard let icon = icon else { return }
        let config = NSImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
        imageView.image = icon.withSymbolConfiguration(config)
        imageView.contentTintColor = NSColor.white.withAlphaComponent(0.9)
    }

    /// The labels' current text (nil when no HUD is shown)
    var hudText: (number: String?, subtitle: String?) {
        (numberLabel?.stringValue, subtitleLabel?.stringValue)
    }

    /// True while the HUD panel exists
    var isShowingHUD: Bool { hudPanel != nil }

    private func updateHUD() {
        numberLabel?.stringValue = "\(remainingSeconds)"
        subtitleLabel?.stringValue = "Capturing in \(remainingSeconds)s"
    }

    // MARK: - Key Event Monitors

    private func installEscapeMonitors() {
        removeEscapeMonitors()

        localKeyMonitor = environment.addLocalMonitor { [weak self] event in
            Self.handleLocalKeyDown(event) { self?.cancel() }
        }

        let onMain = environment.onMain
        globalKeyMonitor = environment.addGlobalMonitor { [weak self] event in
            Self.handleGlobalKeyDown(event) {
                onMain { self?.cancel() }
            }
        }
    }

    /// Local monitor: Escape cancels and is swallowed, other keys pass through
    static func handleLocalKeyDown(_ event: NSEvent, cancel: () -> Void) -> NSEvent? {
        guard event.keyCode == 53 else { return event } // Escape
        cancel()
        return nil
    }

    /// Global monitor: Escape cancels
    static func handleGlobalKeyDown(_ event: NSEvent, cancel: () -> Void) {
        guard event.keyCode == 53 else { return } // Escape
        cancel()
    }

    /// True while key monitors are installed
    var hasEscapeMonitors: Bool { localKeyMonitor != nil || globalKeyMonitor != nil }

    private func removeEscapeMonitors() {
        AutoscrollCaptureCoordinator.removeMonitor(&localKeyMonitor, remove: environment.removeMonitor)
        AutoscrollCaptureCoordinator.removeMonitor(&globalKeyMonitor, remove: environment.removeMonitor)
    }
}
