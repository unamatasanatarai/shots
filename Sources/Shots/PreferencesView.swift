import SwiftUI
import Carbon
import Cocoa

public struct PreferencesView: View {
    public enum Tab: String, CaseIterable, Identifiable {
        case capture = "Capture"
        case general = "General"
        case shortcuts = "Shortcuts"

        public var id: String { rawValue }

        public var icon: String {
            switch self {
            case .capture: return "camera"
            case .general: return "gearshape"
            case .shortcuts: return "keyboard"
            }
        }
    }

    enum ShortcutTarget: String, CaseIterable, Identifiable {
        case area = "Area Screenshot"
        case fullscreen = "Fullscreen"
        case repeatCapture = "Repeat Previous"
        case ocr = "OCR Recognition"
        case scrolling = "Scrolling Capture"
        case ruler = "Screen Ruler"
        case colorPicker = "Color Picker"

        var id: String { rawValue }

        private static let icons: [ShortcutTarget: String] = [
            .area: "viewfinder",
            .fullscreen: "display",
            .repeatCapture: "arrow.counterclockwise",
            .ocr: "text.viewfinder",
            .scrolling: "arrow.up.and.down.circle",
            .ruler: "ruler",
            .colorPicker: "eyedropper"
        ]

        var icon: String {
            Self.icons[self] ?? "keyboard"
        }

        /// The settings slot behind this row (cases are declared in AppSettings.hotkeySlots order)
        var slot: HotkeySlot {
            AppSettings.hotkeySlots[Self.allCases.firstIndex(of: self) ?? 0]
        }
    }

    @ObservedObject public var settings: AppSettings
    @State private var selectedTab: Tab = .capture
    @StateObject private var recorder: ShortcutRecorder
    @StateObject private var permissions = PermissionsState()

    public var isRecordingHotkey: Bool { recorder.isRecording }

    public init() {
        self.init(settings: AppSettings.shared)
    }

    init(settings: AppSettings) {
        _settings = ObservedObject(wrappedValue: settings)
        _recorder = StateObject(wrappedValue: ShortcutRecorder(settings: settings))
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Header with App Logo & Minimalist Tab Switcher
            HStack(spacing: 12) {
                if let logo = Self.loadAppLogo() {
                    Image(nsImage: logo)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .shadow(color: .black.opacity(0.12), radius: 2, x: 0, y: 1)
                }

                Text("Shots")
                    .font(.system(size: 15, weight: .bold))

                Spacer()

                Picker("", selection: $selectedTab) {
                    ForEach(Tab.allCases) { tab in
                        Label(tab.rawValue, systemImage: tab.icon).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
                .onChange(of: selectedTab) { _ in
                    recorder.stop()
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 12)

            Divider()

            // Active Tab Content
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 12) {
                    tabContent.view(for: selectedTab)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }

            // Footer with Version in Lower Right Corner
            HStack {
                Spacer()
                Text("v\(AppConfig.version)")
                    .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                    .foregroundColor(Color.secondary.opacity(0.65))
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 8)
        }
        .frame(width: 480, height: 435)
        .onAppear {
            permissions.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            permissions.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("PreferencesViewRefreshPermissions"))) { _ in
            permissions.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("PreferencesWindowDidResignKey"))) { _ in
            recorder.stop()
        }
        .onDisappear {
            recorder.stop()
        }
    }

    private var tabContent: PreferencesTabContent {
        PreferencesTabContent(
            settings: settings,
            recorder: recorder,
            screenCaptureGranted: permissions.screenCaptureGranted,
            accessibilityGranted: permissions.accessibilityGranted,
            onChooseFolder: chooseFolder
        )
    }

    private func chooseFolder() {
        let panel = Self.makeFolderPanel(directoryURL: settings.resolvedSaveDirectoryURL)
        let response = panel.runModal()
        Self.applyChosenFolder(response: response, url: panel.url, to: settings)
        NSCursor.unhide()
        NSCursor.arrow.set()
    }

    static func makeFolderPanel(directoryURL: URL) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.directoryURL = directoryURL
        return panel
    }

    /// Stores the folder picked in the open panel; a cancelled panel changes nothing
    static func applyChosenFolder(response: NSApplication.ModalResponse, url: URL?, to settings: AppSettings) {
        guard response == .OK, let selectedURL = url else { return }
        settings.saveDirectoryPath = selectedURL.path
    }

    /// The image when it exists and can be drawn
    static func validImage(_ image: NSImage?) -> NSImage? {
        guard let image = image, image.isValid else { return nil }
        return image
    }

    /// The first image any candidate provides, trying them in order
    static func firstLogo(from candidates: [() -> NSImage?]) -> NSImage? {
        for candidate in candidates {
            if let image = candidate() {
                return image
            }
        }
        return nil
    }

    /// AppIcon.png from the bundle's resources
    static func bundleLogo(_ bundle: Bundle = .main) -> NSImage? {
        validImage(bundle.url(forResource: "AppIcon", withExtension: "png").flatMap(NSImage.init(contentsOf:)))
    }

    /// The icon file in the working directory (unbundled development runs)
    static func fallbackFileLogo(path: String = "Resources/AppIcon.png") -> NSImage? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return NSImage(contentsOfFile: path)
    }

    /// Logo sources in order of preference: asset catalog, bundled PNG, running app icon, development file
    static let logoCandidates: [() -> NSImage?] = [
        { validImage(NSImage(named: "AppIcon")) },
        { bundleLogo() },
        { validImage(NSApp.applicationIconImage) },
        { fallbackFileLogo() }
    ]

    private static let cachedAppLogo: NSImage? = firstLogo(from: logoCandidates)

    public static func loadAppLogo() -> NSImage? {
        return cachedAppLogo
    }
}

// MARK: - Tab Content

/// Builds the view for the selected Preferences tab
struct PreferencesTabContent {
    let settings: AppSettings
    let recorder: ShortcutRecorder
    let screenCaptureGranted: Bool
    let accessibilityGranted: Bool
    let onChooseFolder: () -> Void

    func view(for tab: PreferencesView.Tab) -> AnyView {
        switch tab {
        case .general:
            return AnyView(GeneralTab(
                settings: settings,
                screenCaptureGranted: screenCaptureGranted,
                accessibilityGranted: accessibilityGranted,
                onChooseFolder: onChooseFolder
            ))
        case .capture:
            return AnyView(CaptureTab(settings: settings))
        case .shortcuts:
            return AnyView(ShortcutsTab(settings: settings, recorder: recorder))
        }
    }
}

// MARK: - Permission State

/// Screen Recording / Accessibility grant state shown in the General tab
final class PermissionsState: ObservableObject {
    @Published private(set) var screenCaptureGranted: Bool
    @Published private(set) var accessibilityGranted: Bool

    private let readScreenCapture: () -> Bool
    private let readAccessibility: () -> Bool

    init(
        readScreenCapture: @escaping () -> Bool = { PermissionsManager.shared.isScreenRecordingGranted },
        readAccessibility: @escaping () -> Bool = { PermissionsManager.shared.isAccessibilityGranted }
    ) {
        self.readScreenCapture = readScreenCapture
        self.readAccessibility = readAccessibility
        self.screenCaptureGranted = readScreenCapture()
        self.accessibilityGranted = readAccessibility()
    }

    var allGranted: Bool {
        screenCaptureGranted && accessibilityGranted
    }

    /// Re-reads both permissions, publishing only values that changed
    func refresh() {
        let newScreen = readScreenCapture()
        let newAX = readAccessibility()
        if screenCaptureGranted != newScreen {
            screenCaptureGranted = newScreen
        }
        if accessibilityGranted != newAX {
            accessibilityGranted = newAX
        }
    }
}

// MARK: - Hotkey Recorder

/// Records a new global shortcut from the next key press while a Shortcuts row is armed
final class ShortcutRecorder: ObservableObject {
    typealias Target = PreferencesView.ShortcutTarget

    enum Action: Equatable {
        /// A click ends recording and is delivered normally
        case passThrough
        case cancel
        case clear
        case record(keyCode: UInt16, modifiers: UInt32)
        /// Swallowed without ending recording (modifier changes, keys that need a modifier)
        case ignore
    }

    @Published private(set) var target: Target?
    private var monitor: Any?

    let settings: AppSettings
    private let suspendHotkeys: () -> Void
    private let resumeHotkeys: () -> Void
    private let addMonitor: (@escaping (NSEvent) -> NSEvent?) -> Any?
    private let removeMonitor: (Any) -> Void

    init(
        settings: AppSettings,
        suspendHotkeys: @escaping () -> Void = { HotKeyManager.shared.unregisterHotkey() },
        resumeHotkeys: @escaping () -> Void = { _ = HotKeyManager.shared.registerCurrentHotkey() },
        addMonitor: @escaping (@escaping (NSEvent) -> NSEvent?) -> Any? = {
            NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown], handler: $0)
        },
        removeMonitor: @escaping (Any) -> Void = { NSEvent.removeMonitor($0) }
    ) {
        self.settings = settings
        self.suspendHotkeys = suspendHotkeys
        self.resumeHotkeys = resumeHotkeys
        self.addMonitor = addMonitor
        self.removeMonitor = removeMonitor
    }

    var isRecording: Bool { target != nil }

    func toggle(_ newTarget: Target) {
        if target == newTarget {
            stop()
        } else {
            start(newTarget)
        }
    }

    func start(_ newTarget: Target) {
        stop()
        target = newTarget
        // Registered global hotkeys are consumed before this app-local monitor sees them: pressing an
        // in-use combo would fire that action instead of being recorded (or flagged as a conflict)
        suspendHotkeys()
        monitor = addMonitor { [weak self] event in
            guard let self = self else { return event }
            return self.handle(event, for: newTarget)
        }
    }

    func stop() {
        let wasRecording = target != nil || monitor != nil
        target = nil
        if let monitor = monitor {
            removeMonitor(monitor)
            self.monitor = nil
        }
        if wasRecording {
            resumeHotkeys()
        }
    }

    /// Applies one monitored event; returns the event to deliver, or nil to swallow it
    func handle(_ event: NSEvent, for target: Target) -> NSEvent? {
        let action = Self.action(for: event)
        guard action != .ignore else { return nil }
        apply(action, to: target)
        stop()
        return action == .passThrough ? event : nil
    }

    /// The settings change an action makes before recording ends (pass-through and cancel change nothing)
    func apply(_ action: Action, to target: Target) {
        switch action {
        case .clear:
            clear(target)
        case let .record(keyCode, modifiers):
            settings.setShortcut(target.slot, keyCode: keyCode, modifiers: modifiers)
        default:
            break
        }
    }

    static func action(for event: NSEvent) -> Action {
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            return .passThrough
        }
        guard event.type == .keyDown else { return .ignore }
        return keyAction(keyCode: event.keyCode, carbonMods: KeyCodes.carbonModifiers(from: event.modifierFlags))
    }

    /// Keys with a fixed meaning: Escape cancels, Delete or Forward Delete clears the shortcut
    static let fixedKeyActions: [UInt16: Action] = [
        UInt16(kVK_Escape): .cancel,
        UInt16(kVK_Delete): .clear,
        UInt16(kVK_ForwardDelete): .clear
    ]

    static func keyAction(keyCode: UInt16, carbonMods: UInt32) -> Action {
        if let fixed = fixedKeyActions[keyCode] {
            return fixed
        }
        // Require at least one modifier key or a true F-key (F1–F20); arrows, Home/End,
        // Page Up/Down and Help need a modifier, matching what HotkeyManager registers
        guard KeyCodes.isRecordableShortcut(keyCode: keyCode, carbonMods: carbonMods) else { return .ignore }
        return .record(keyCode: keyCode, modifiers: carbonMods)
    }

    func clear(_ target: Target) {
        settings.clearShortcut(target.slot)
    }

    func reset(_ target: Target) {
        settings.resetShortcut(target.slot)
    }

    func clearAll() {
        stop()
        settings.clearAllHotkeys()
    }

    func resetAll() {
        stop()
        settings.resetHotkeysToDefault()
    }
}

// MARK: - Styling

/// Colors and weights of a ToggleRow in one state
struct ToggleRowStyle: Equatable {
    let iconColor: Color
    let iconWeight: Font.Weight
    let titleWeight: Font.Weight
    let titleColor: Color
    let badgeText: String
    let badgeColor: Color
    let badgeFill: Color
    let badgeStroke: Color

    static let on = ToggleRowStyle(
        iconColor: .accentColor,
        iconWeight: .semibold,
        titleWeight: .medium,
        titleColor: .primary,
        badgeText: "ON",
        badgeColor: .accentColor,
        badgeFill: Color.accentColor.opacity(0.14),
        badgeStroke: Color.accentColor.opacity(0.4)
    )

    static let off = ToggleRowStyle(
        iconColor: .secondary.opacity(0.6),
        iconWeight: .regular,
        titleWeight: .regular,
        titleColor: .secondary,
        badgeText: "OFF",
        badgeColor: .secondary.opacity(0.6),
        badgeFill: Color(NSColor.controlColor).opacity(0.6),
        badgeStroke: Color(NSColor.separatorColor).opacity(0.35)
    )

    static func forState(isOn: Bool) -> ToggleRowStyle {
        isOn ? .on : .off
    }

    static func rowFill(isHovered: Bool) -> Color {
        isHovered ? Color(NSColor.controlBackgroundColor).opacity(0.5) : Color.clear
    }
}

/// Small state-dependent styling decisions of the Preferences cards
enum PreferencesStyle {
    static func permissionsBorderColor(granted: Bool) -> Color {
        granted ? Color(NSColor.separatorColor).opacity(0.4) : Color.orange.opacity(0.5)
    }

    static func permissionsBorderWidth(granted: Bool) -> CGFloat {
        granted ? 0.5 : 1.0
    }

    /// Opacity of a row action button (clear / reset) that is enabled or not
    static func actionOpacity(enabled: Bool) -> Double {
        enabled ? 0.75 : 0.15
    }

    static func shortcutTextColor(_ displayString: String) -> Color {
        displayString == "None" ? .secondary : .primary
    }

    static func badgeBackground(isRecording: Bool) -> Color {
        isRecording ? Color.accentColor.opacity(0.15) : Color(NSColor.controlColor)
    }

    static func badgeStroke(isRecording: Bool) -> Color {
        isRecording ? Color.accentColor : Color(NSColor.separatorColor).opacity(0.6)
    }
}

// MARK: - Reusable Minimalist Text Toggle Row

private struct ToggleRow: View {
    let title: String
    let icon: String
    @Binding var isOn: Bool
    @State private var isHovered = false

    var body: some View {
        let style = ToggleRowStyle.forState(isOn: isOn)
        return Button(action: {
            isOn.toggle()
        }) {
            HStack(spacing: 11) {
                Image(systemName: icon)
                    .foregroundColor(style.iconColor)
                    .font(.system(size: 13, weight: style.iconWeight))
                    .frame(width: 20)

                Text(title)
                    .font(.system(size: 13, weight: style.titleWeight))
                    .foregroundColor(style.titleColor)

                Spacer()

                // Pure text toggle badge with dynamic state styling — NO switch/checkbox controls
                Text(style.badgeText)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundColor(style.badgeColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3.5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(style.badgeFill)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(style.badgeStroke, lineWidth: 1)
                    )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(ToggleRowStyle.rowFill(isHovered: isHovered))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Subviews: General Tab

private struct GeneralTab: View {
    @ObservedObject var settings: AppSettings
    let screenCaptureGranted: Bool
    let accessibilityGranted: Bool
    let onChooseFolder: () -> Void

    private var permissionsGranted: Bool {
        screenCaptureGranted && accessibilityGranted
    }

    var body: some View {
        VStack(spacing: 12) {
            // Main preferences card
            VStack(spacing: 0) {
                // Start at login
                ToggleRow(
                    title: "Start at login",
                    icon: "sparkles",
                    isOn: Binding(
                        get: { settings.launchAtLogin },
                        set: { newValue in
                            _ = LaunchAtLoginService.shared.setLaunchAtLogin(enabled: newValue)
                        }
                    )
                )
                .onAppear { LaunchAtLoginService.shared.reconcileWithSystem() }

                Divider().padding(.horizontal, 12)

                // Save directory
                HStack(spacing: 10) {
                    Image(systemName: "folder")
                        .foregroundColor(.secondary)
                        .frame(width: 18)
                    Text("Save to")
                        .font(.system(size: 13))
                    Spacer()
                    Text(settings.saveDirectoryPath)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 160, alignment: .trailing)
                        .help(settings.saveDirectoryPath)

                    Button("Change...") {
                        onChooseFolder()
                    }
                    .font(.system(size: 11))
                    .controlSize(.small)

                    Button(action: {
                        NSWorkspace.shared.activateFileViewerSelecting([settings.resolvedSaveDirectoryURL])
                    }) {
                        Image(systemName: "arrow.up.forward.square")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Open Screenshots Folder in Finder")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Divider().padding(.horizontal, 12)

                // File format
                HStack(spacing: 10) {
                    Image(systemName: "photo")
                        .foregroundColor(.secondary)
                        .frame(width: 18)
                    Text("Format")
                        .font(.system(size: 13))
                    Spacer()
                    Picker("", selection: $settings.imageFormat) {
                        ForEach(ImageFormat.allCases) { format in
                            Text(format.displayName).tag(format)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 130)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                if settings.imageFormat == .jpg {
                    Divider().padding(.horizontal, 12)

                    HStack(spacing: 10) {
                        Image(systemName: "slider.horizontal.3")
                            .foregroundColor(.secondary)
                            .frame(width: 18)
                        Text("Quality")
                            .font(.system(size: 13))
                        Spacer()
                        Slider(
                            value: Binding(
                                get: { Double(settings.jpgQuality) },
                                set: { settings.jpgQuality = Int($0) }
                            ),
                            in: 40...100,
                            step: 5
                        )
                        .frame(width: 120)

                        Text("\(settings.jpgQuality)%")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .frame(width: 38, alignment: .trailing)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                }
            }
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(10)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(NSColor.separatorColor).opacity(0.4), lineWidth: 0.5))

            // System Permissions
            VStack(spacing: 0) {
                if permissionsGranted {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.system(size: 13))
                        Text("Permissions granted")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.secondary)
                        Spacer()
                        Text("Screen Recording • Accessibility")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                            .font(.system(size: 13))
                        Text("Permissions not granted")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.orange)
                        Spacer()
                        Button("Grant permissions") {
                            PermissionsManager.shared.openSystemSettingsForMissingPermissions()
                        }
                        .font(.system(size: 11, weight: .medium))
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(10)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(
                        PreferencesStyle.permissionsBorderColor(granted: permissionsGranted),
                        lineWidth: PreferencesStyle.permissionsBorderWidth(granted: permissionsGranted)
                    )
            )
        }
    }
}

// MARK: - Subviews: Capture Tab

private struct CaptureTab: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        VStack(spacing: 12) {
            VStack(spacing: 0) {
                ToggleRow(
                    title: "Copy to clipboard",
                    icon: "doc.on.clipboard",
                    isOn: $settings.copyToClipboard
                )

                Divider().padding(.horizontal, 12)

                ToggleRow(
                    title: "Include mouse cursor",
                    icon: "cursorarrow.rays",
                    isOn: $settings.includeCursor
                )

                Divider().padding(.horizontal, 12)

                HStack(spacing: 10) {
                    Image(systemName: "timer")
                        .foregroundColor(.secondary)
                        .frame(width: 18)
                    Text("Capture delay")
                        .font(.system(size: 13))
                    Spacer()
                    Picker("", selection: $settings.captureDelaySeconds) {
                        Text("Off").tag(0)
                        Text("3s").tag(3)
                        Text("5s").tag(5)
                        Text("10s").tag(10)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 170)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Divider().padding(.horizontal, 12)

                HStack(spacing: 10) {
                    Image(systemName: "arrow.up.and.down.circle")
                        .foregroundColor(.secondary)
                        .frame(width: 18)
                    Text("Scrolling speed")
                        .font(.system(size: 13))
                    Spacer()
                    Picker("", selection: $settings.scrollingCaptureSpeed) {
                        ForEach(ScrollingCaptureSpeed.allCases) { speed in
                            Text(speed.displayName).tag(speed)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 170)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Divider().padding(.horizontal, 12)

                HStack(spacing: 10) {
                    Image(systemName: "macwindow")
                        .foregroundColor(.secondary)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Full-display click modifier")
                            .font(.system(size: 13))
                        Text("Click captures the window under the cursor; hold this key to capture the whole display")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Picker("", selection: $settings.fullDisplayClickModifier) {
                        ForEach(FullDisplayClickModifier.allCases) { modifier in
                            Text(modifier.symbol).tag(modifier)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 170)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(10)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(NSColor.separatorColor).opacity(0.4), lineWidth: 0.5))
        }
    }
}

// MARK: - Subviews: Shortcuts Tab

private struct ShortcutsTab: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var recorder: ShortcutRecorder

    var body: some View {
        VStack(spacing: 12) {
            // Shortcuts List Card
            VStack(spacing: 0) {
                ForEach(Array(PreferencesView.ShortcutTarget.allCases.enumerated()), id: \.element.id) { index, target in
                    HStack(spacing: 10) {
                        Image(systemName: target.icon)
                            .foregroundColor(.secondary)
                            .frame(width: 18)

                        Text(target.rawValue)
                            .font(.system(size: 13))

                        Spacer()

                        // Interactive Recorder Badge
                        Button(action: {
                            recorder.toggle(target)
                        }) {
                            recorderBadge(for: target)
                        }
                        .buttonStyle(.plain)

                        // Clear/Remove Shortcut
                        Button(action: {
                            recorder.clear(target)
                        }) {
                            Image(systemName: "xmark.circle")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!isAssigned(for: target))
                        .opacity(PreferencesStyle.actionOpacity(enabled: isAssigned(for: target)))
                        .help("Clear shortcut")

                        // Reset to default
                        Button(action: {
                            recorder.reset(target)
                        }) {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(isDefault(for: target))
                        .opacity(PreferencesStyle.actionOpacity(enabled: !isDefault(for: target)))
                        .help("Reset to default")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)

                    if index < PreferencesView.ShortcutTarget.allCases.count - 1 {
                        Divider().padding(.horizontal, 12)
                    }
                }
            }
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(10)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(NSColor.separatorColor).opacity(0.4), lineWidth: 0.5))

            // Conflict Warning Banner
            if let msg = settings.visibleHotkeyErrorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.system(size: 12))
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                    Spacer()
                }
                .padding(8)
                .background(Color.orange.opacity(0.12))
                .cornerRadius(6)
            }

            // Footer
            HStack {
                Text("Click shortcut to rebind • Esc cancels")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)

                Spacer()

                Button("Reset All") {
                    recorder.resetAll()
                }
                .font(.system(size: 11))
                .buttonStyle(.link)
            }
            .padding(.horizontal, 4)
            .padding(.top, 2)
        }
    }

    private func recorderBadge(for target: PreferencesView.ShortcutTarget) -> some View {
        let isRecording = recorder.target == target
        return HStack(spacing: 5) {
            if isRecording {
                Circle()
                    .fill(Color.red)
                    .frame(width: 6, height: 6)
                Text("Press keys...")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.primary)
            } else {
                let str = displayString(for: target)
                Text(str)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(PreferencesStyle.shortcutTextColor(str))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(PreferencesStyle.badgeBackground(isRecording: isRecording))
        .cornerRadius(5)
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(PreferencesStyle.badgeStroke(isRecording: isRecording), lineWidth: 0.8)
        )
    }

    private func displayString(for target: PreferencesView.ShortcutTarget) -> String {
        settings.shortcutDisplayString(target.slot)
    }

    private func isAssigned(for target: PreferencesView.ShortcutTarget) -> Bool {
        settings.isShortcutAssigned(target.slot)
    }

    private func isDefault(for target: PreferencesView.ShortcutTarget) -> Bool {
        settings.isDefaultShortcut(target.slot)
    }
}
