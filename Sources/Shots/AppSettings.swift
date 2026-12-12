import Carbon
import Cocoa
import Combine

public enum PostCaptureAction: String, CaseIterable, Identifiable {
    case saveToDisk = "saveToDisk"
    case copyToClipboard = "copyToClipboard"
    case both = "both"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .saveToDisk: return "Save to Disk Only"
        case .copyToClipboard: return "Copy to Clipboard Only"
        case .both: return "Save & Copy to Clipboard"
        }
    }

    /// The action shown for the clipboard flag (screenshots are always saved to disk).
    public static func matching(copyToClipboard: Bool) -> PostCaptureAction {
        copyToClipboard ? .both : .saveToDisk
    }
}

public enum ScrollingCaptureSpeed: String, CaseIterable, Identifiable {
    case slow = "slow"
    case normal = "normal"
    case fast = "fast"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .slow: return "Slow"
        case .normal: return "Normal"
        case .fast: return "Fast"
        }
    }

    public var detailDescription: String {
        switch self {
        case .slow: return "Step: 60 px • Pause: 350 ms (Gentle, ideal for heavy web pages and smooth inertial settling)"
        case .normal: return "Step: 90 px • Pause: 200 ms (Balanced, recommended for editors and documents)"
        case .fast: return "Step: 120 px • Pause: 100 ms (Ultra-rapid capture for fast scrolling feeds and native windows)"
        }
    }

    /// Pause duration between scroll steps in microseconds for usleep
    public var stepDelayMicroseconds: useconds_t {
        switch self {
        case .slow: return 350_000
        case .normal: return 200_000
        case .fast: return 100_000
        }
    }

    /// Scroll delta in pixels per step
    public var scrollDeltaPixels: Int32 {
        switch self {
        case .slow: return 60
        case .normal: return 90
        case .fast: return 120
        }
    }

    /// Scroll delta adapted to the selected region: at most half its height, so consecutive
    /// frames always overlap enough to stitch (a 50pt-tall region scrolls 25pt per step)
    public func scrollDeltaPixels(forRegionHeight regionHeight: CGFloat) -> Int32 {
        let halfRegion = Int32(max(4.0, (regionHeight / 2.0).rounded(.down)))
        return min(scrollDeltaPixels, halfRegion)
    }
}

/// Modifier that, held while clicking during an area or OCR selection, captures the whole display
/// instead of the window under the cursor.
public enum FullDisplayClickModifier: String, CaseIterable, Identifiable {
    case option = "option"
    case command = "command"
    case control = "control"
    case shift = "shift"

    public var id: String { rawValue }

    private static let symbols: [FullDisplayClickModifier: String] = [
        .option: "⌥", .command: "⌘", .control: "⌃", .shift: "⇧"
    ]

    private static let cgFlags: [FullDisplayClickModifier: CGEventFlags] = [
        .option: .maskAlternate, .command: .maskCommand, .control: .maskControl, .shift: .maskShift
    ]

    public var symbol: String {
        Self.symbols[self] ?? ""
    }

    public var cgFlag: CGEventFlags {
        Self.cgFlags[self] ?? .maskAlternate
    }
}

/// Immutable copy of the settings the capture pipeline reads off the main thread.
public struct CaptureSettingsSnapshot: Equatable {
    public var saveDirectoryPath: String
    public var imageFormat: ImageFormat
    public var copyToClipboard: Bool
    public var jpgQuality: Int
    public var scrollingCaptureSpeed: ScrollingCaptureSpeed

    public var jpgCompressionFactor: Double {
        max(0.01, min(1.0, Double(jpgQuality) / 100.0))
    }
}

public final class AppSettings: ObservableObject {
    public static let shared = AppSettings()

    // Notification broadcast when hotkey configuration changes
    public static let hotkeyDidChangeNotification = Notification.Name("AppSettingsHotkeyDidChange")

    public enum Keys {
        public static let hotkeyKeyCode = "hotkeyKeyCode"
        public static let hotkeyModifiers = "hotkeyModifiers"
        public static let fullscreenShortcutKeyCode = "fullscreenShortcutKeyCode"
        public static let fullscreenShortcutModifiers = "fullscreenShortcutModifiers"
        public static let repeatShortcutKeyCode = "repeatShortcutKeyCode"
        public static let repeatShortcutModifiers = "repeatShortcutModifiers"
        public static let ocrShortcutKeyCode = "ocrShortcutKeyCode"
        public static let ocrShortcutModifiers = "ocrShortcutModifiers"
        public static let scrollingShortcutKeyCode = "scrollingShortcutKeyCode"
        public static let scrollingShortcutModifiers = "scrollingShortcutModifiers"
        public static let rulerShortcutKeyCode = "rulerShortcutKeyCode"
        public static let rulerShortcutModifiers = "rulerShortcutModifiers"
        public static let colorPickerShortcutKeyCode = "colorPickerShortcutKeyCode"
        public static let colorPickerShortcutModifiers = "colorPickerShortcutModifiers"
        public static let globalHotkeysEnabled = "globalHotkeysEnabled"
        public static let saveToDisk = "saveToDisk"
        public static let saveDirectoryPath = "saveDirectoryPath"
        public static let copyToClipboard = "copyToClipboard"
        public static let postCaptureAction = "postCaptureAction"
        public static let includeCursor = "includeCursor"
        public static let captureDelaySeconds = "captureDelaySeconds"
        public static let imageFormat = "imageFormat"
        public static let jpgQuality = "jpgQuality"
        public static let launchAtLogin = "launchAtLogin"
        public static let scrollingCaptureSpeed = "scrollingCaptureSpeed"
        public static let fullDisplayClickModifier = "fullDisplayClickModifier"
    }

    private let defaults: UserDefaults
    private var isSyncingActionFlags = false

    // MARK: - Thread-safe mirror
    // @Published storage is main-thread only. Values the capture pipeline needs on background
    // queues (save folder, format, quality, clipboard flag, scroll speed) are mirrored here
    // under a lock, together with the resolved save-folder URL cache.
    private let threadSafeLock = NSLock()
    private var _snapshot = CaptureSettingsSnapshot(
        saveDirectoryPath: "", imageFormat: .png, copyToClipboard: true, jpgQuality: 80, scrollingCaptureSpeed: .normal
    )
    private var _cachedSaveDirectoryURL: URL?

    private func updateSnapshot(_ mutate: (inout CaptureSettingsSnapshot) -> Void) {
        threadSafeLock.lock()
        let oldPath = _snapshot.saveDirectoryPath
        mutate(&_snapshot)
        if _snapshot.saveDirectoryPath != oldPath {
            _cachedSaveDirectoryURL = nil
        }
        threadSafeLock.unlock()
    }

    /// Thread-safe copy of the capture-related settings; safe to call from any queue.
    public var captureSnapshot: CaptureSettingsSnapshot {
        threadSafeLock.lock()
        defer { threadSafeLock.unlock() }
        return _snapshot
    }

    /// Decodes a stored key code, falling back when the stored integer is out of UInt16 range
    /// (a corrupt or hand-edited plist must not trap at launch).
    static func storedKeyCode(_ defaults: UserDefaults, key: String, fallback: UInt16) -> UInt16 {
        UInt16(exactly: defaults.integer(forKey: key)) ?? fallback
    }

    /// Carbon modifier bits the shortcut recorder can produce (see KeyCodes.carbonModifiers).
    static let validModifierMask = UInt32(cmdKey | shiftKey | optionKey | controlKey)

    /// Decodes stored Carbon modifiers, falling back when the stored integer is out of UInt32 range
    /// or carries bits that are not shortcut modifiers.
    static func storedModifiers(_ defaults: UserDefaults, key: String, fallback: UInt32) -> UInt32 {
        guard let value = UInt32(exactly: defaults.integer(forKey: key)),
              value & ~validModifierMask == 0 else {
            return fallback
        }
        return value
    }

    /// Stored key code, or `fallback` when the key was never written.
    static func keyCodeSetting(_ defaults: UserDefaults, key: String, fallback: UInt16) -> UInt16 {
        guard defaults.object(forKey: key) != nil else { return fallback }
        return storedKeyCode(defaults, key: key, fallback: fallback)
    }

    /// Stored Carbon modifiers, or `fallback` when the key was never written.
    static func modifiersSetting(_ defaults: UserDefaults, key: String, fallback: UInt32) -> UInt32 {
        guard defaults.object(forKey: key) != nil else { return fallback }
        return storedModifiers(defaults, key: key, fallback: fallback)
    }

    static func storedBool(_ defaults: UserDefaults, key: String, fallback: Bool) -> Bool {
        defaults.object(forKey: key) as? Bool ?? fallback
    }

    static func storedInt(_ defaults: UserDefaults, key: String, fallback: Int) -> Int {
        defaults.object(forKey: key) as? Int ?? fallback
    }

    /// Decodes a string-backed enum, falling back when the value is missing or unknown.
    static func storedEnum<T: RawRepresentable>(_ defaults: UserDefaults, key: String, fallback: T) -> T where T.RawValue == String {
        defaults.string(forKey: key).flatMap(T.init(rawValue:)) ?? fallback
    }

    /// Stored JPEG quality clamped to 1...100, or 80 when never written.
    static func storedJPGQuality(_ defaults: UserDefaults) -> Int {
        guard defaults.object(forKey: Keys.jpgQuality) != nil else { return 80 }
        return max(1, min(100, defaults.integer(forKey: Keys.jpgQuality)))
    }

    /// Configured save folder, or the system/default location when unset or empty.
    static func storedSaveDirectoryPath(_ defaults: UserDefaults) -> String {
        let resolvedDefaultFolder = AppSettings.defaultSaveLocation()
        guard let configuredPath = defaults.string(forKey: Keys.saveDirectoryPath), !configuredPath.isEmpty else {
            return resolvedDefaultFolder
        }
        return configuredPath
    }

    // MARK: - Hotkey Configurations

    private var hotkeyBatchDepth = 0
    private var hotkeyBatchDirty = false

    /// Validates and broadcasts a hotkey change, or defers it while a batch update is running
    private func hotkeyConfigurationDidChange() {
        if hotkeyBatchDepth > 0 {
            hotkeyBatchDirty = true
            return
        }
        checkForShortcutConflicts()
        NotificationCenter.default.post(name: AppSettings.hotkeyDidChangeNotification, object: self)
    }

    /// Applies several hotkey changes with a single conflict check and a single change notification
    /// (so observers such as HotkeyManager re-register all hotkeys once, not once per property)
    public func performHotkeyBatchUpdate(_ updates: () -> Void) {
        hotkeyBatchDepth += 1
        updates()
        hotkeyBatchDepth -= 1
        guard hotkeyBatchDepth == 0 else { return }
        let dirty = hotkeyBatchDirty
        hotkeyBatchDirty = false
        checkForShortcutConflicts()
        if dirty {
            NotificationCenter.default.post(name: AppSettings.hotkeyDidChangeNotification, object: self)
        }
    }

    @Published public var globalHotkeysEnabled: Bool {
        didSet {
            defaults.set(globalHotkeysEnabled, forKey: Keys.globalHotkeysEnabled)
            hotkeyConfigurationDidChange()
        }
    }

    @Published public var hotkeyKeyCode: UInt16 {
        didSet {
            defaults.set(Int(hotkeyKeyCode), forKey: Keys.hotkeyKeyCode)
            hotkeyConfigurationDidChange()
        }
    }

    @Published public var hotkeyModifiers: UInt32 {
        didSet {
            defaults.set(Int(hotkeyModifiers), forKey: Keys.hotkeyModifiers)
            hotkeyConfigurationDidChange()
        }
    }

    public var areaShortcutKeyCode: UInt16 {
        get { hotkeyKeyCode }
        set { hotkeyKeyCode = newValue }
    }

    public var areaShortcutModifiers: UInt32 {
        get { hotkeyModifiers }
        set { hotkeyModifiers = newValue }
    }

    @Published public var fullscreenShortcutKeyCode: UInt16 {
        didSet {
            defaults.set(Int(fullscreenShortcutKeyCode), forKey: Keys.fullscreenShortcutKeyCode)
            hotkeyConfigurationDidChange()
        }
    }

    @Published public var fullscreenShortcutModifiers: UInt32 {
        didSet {
            defaults.set(Int(fullscreenShortcutModifiers), forKey: Keys.fullscreenShortcutModifiers)
            hotkeyConfigurationDidChange()
        }
    }

    @Published public var repeatShortcutKeyCode: UInt16 {
        didSet {
            defaults.set(Int(repeatShortcutKeyCode), forKey: Keys.repeatShortcutKeyCode)
            hotkeyConfigurationDidChange()
        }
    }

    @Published public var repeatShortcutModifiers: UInt32 {
        didSet {
            defaults.set(Int(repeatShortcutModifiers), forKey: Keys.repeatShortcutModifiers)
            hotkeyConfigurationDidChange()
        }
    }

    @Published public var ocrShortcutKeyCode: UInt16 {
        didSet {
            defaults.set(Int(ocrShortcutKeyCode), forKey: Keys.ocrShortcutKeyCode)
            hotkeyConfigurationDidChange()
        }
    }

    @Published public var ocrShortcutModifiers: UInt32 {
        didSet {
            defaults.set(Int(ocrShortcutModifiers), forKey: Keys.ocrShortcutModifiers)
            hotkeyConfigurationDidChange()
        }
    }

    @Published public var scrollingShortcutKeyCode: UInt16 {
        didSet {
            defaults.set(Int(scrollingShortcutKeyCode), forKey: Keys.scrollingShortcutKeyCode)
            hotkeyConfigurationDidChange()
        }
    }

    @Published public var scrollingShortcutModifiers: UInt32 {
        didSet {
            defaults.set(Int(scrollingShortcutModifiers), forKey: Keys.scrollingShortcutModifiers)
            hotkeyConfigurationDidChange()
        }
    }

    @Published public var rulerShortcutKeyCode: UInt16 {
        didSet {
            defaults.set(Int(rulerShortcutKeyCode), forKey: Keys.rulerShortcutKeyCode)
            hotkeyConfigurationDidChange()
        }
    }

    @Published public var rulerShortcutModifiers: UInt32 {
        didSet {
            defaults.set(Int(rulerShortcutModifiers), forKey: Keys.rulerShortcutModifiers)
            hotkeyConfigurationDidChange()
        }
    }

    @Published public var colorPickerShortcutKeyCode: UInt16 {
        didSet {
            defaults.set(Int(colorPickerShortcutKeyCode), forKey: Keys.colorPickerShortcutKeyCode)
            hotkeyConfigurationDidChange()
        }
    }

    @Published public var colorPickerShortcutModifiers: UInt32 {
        didSet {
            defaults.set(Int(colorPickerShortcutModifiers), forKey: Keys.colorPickerShortcutModifiers)
            hotkeyConfigurationDidChange()
        }
    }

    // MARK: - Post-Capture Action & Storage Toggles

    @Published public var postCaptureAction: PostCaptureAction {
        didSet {
            defaults.set(postCaptureAction.rawValue, forKey: Keys.postCaptureAction)
            guard !isSyncingActionFlags else { return }
            isSyncingActionFlags = true
            switch postCaptureAction {
            case .saveToDisk:
                saveToDisk = true
                copyToClipboard = false
            case .copyToClipboard, .both:
                saveToDisk = true
                copyToClipboard = true
            }
            isSyncingActionFlags = false
        }
    }

    /// Screenshots are always saved to disk.
    @Published public var saveToDisk: Bool {
        didSet {
            if !saveToDisk {
                saveToDisk = true
            }
            defaults.set(true, forKey: Keys.saveToDisk)
            syncPostCaptureActionFromFlags()
        }
    }

    @Published public var saveDirectoryPath: String {
        didSet {
            let path = saveDirectoryPath
            updateSnapshot { $0.saveDirectoryPath = path }
            defaults.set(saveDirectoryPath, forKey: Keys.saveDirectoryPath)
        }
    }

    @Published public var copyToClipboard: Bool {
        didSet {
            let value = copyToClipboard
            updateSnapshot { $0.copyToClipboard = value }
            defaults.set(copyToClipboard, forKey: Keys.copyToClipboard)
            syncPostCaptureActionFromFlags()
        }
    }

    private func syncPostCaptureActionFromFlags() {
        guard !isSyncingActionFlags else { return }
        let newAction = PostCaptureAction.matching(copyToClipboard: copyToClipboard)
        if postCaptureAction != newAction {
            isSyncingActionFlags = true
            postCaptureAction = newAction
            defaults.set(newAction.rawValue, forKey: Keys.postCaptureAction)
            isSyncingActionFlags = false
        }
    }

    @Published public var includeCursor: Bool {
        didSet {
            defaults.set(includeCursor, forKey: Keys.includeCursor)
        }
    }

    @Published public var captureDelaySeconds: Int {
        didSet {
            defaults.set(captureDelaySeconds, forKey: Keys.captureDelaySeconds)
        }
    }

    @Published public var imageFormat: ImageFormat {
        didSet {
            let value = imageFormat
            updateSnapshot { $0.imageFormat = value }
            defaults.set(imageFormat.rawValue, forKey: Keys.imageFormat)
        }
    }

    @Published public var jpgQuality: Int {
        didSet {
            let clamped = max(1, min(100, jpgQuality))
            if jpgQuality != clamped {
                jpgQuality = clamped
                return
            }
            updateSnapshot { $0.jpgQuality = clamped }
            defaults.set(clamped, forKey: Keys.jpgQuality)
        }
    }

    @Published public var launchAtLogin: Bool {
        didSet {
            defaults.set(launchAtLogin, forKey: Keys.launchAtLogin)
        }
    }

    @Published public var scrollingCaptureSpeed: ScrollingCaptureSpeed {
        didSet {
            let value = scrollingCaptureSpeed
            updateSnapshot { $0.scrollingCaptureSpeed = value }
            defaults.set(scrollingCaptureSpeed.rawValue, forKey: Keys.scrollingCaptureSpeed)
        }
    }

    /// Held while clicking in area/OCR selection to capture the whole display instead of the window under the cursor
    @Published public var fullDisplayClickModifier: FullDisplayClickModifier {
        didSet {
            defaults.set(fullDisplayClickModifier.rawValue, forKey: Keys.fullDisplayClickModifier)
        }
    }

    /// Thread-safe (reads the locked mirror).
    public var jpgCompressionFactor: Double {
        captureSnapshot.jpgCompressionFactor
    }


    // MARK: - Validation & Conflict States

    @Published public var isHotkeyConflict: Bool = false
    @Published public var hotkeyErrorMessage: String? = nil

    // MARK: - Initialization

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        // Defaults:
        // Area: Cmd + Shift + 4 (kVK_ANSI_4)
        // Fullscreen: Cmd + Shift + 2 (kVK_ANSI_2)
        // Repeat Previous: Cmd + Shift + 3 (kVK_ANSI_3)
        // OCR: Cmd + Shift + R (kVK_ANSI_R)
        // Scrolling: Cmd + Shift + 5 (kVK_ANSI_5)
        let defaultModifiers = UInt32(cmdKey | shiftKey)

        self.globalHotkeysEnabled = AppSettings.storedBool(defaults, key: Keys.globalHotkeysEnabled, fallback: true)

        self.hotkeyKeyCode = AppSettings.keyCodeSetting(defaults, key: Keys.hotkeyKeyCode, fallback: UInt16(kVK_ANSI_4))
        self.hotkeyModifiers = AppSettings.modifiersSetting(defaults, key: Keys.hotkeyModifiers, fallback: defaultModifiers)
        self.fullscreenShortcutKeyCode = AppSettings.keyCodeSetting(defaults, key: Keys.fullscreenShortcutKeyCode, fallback: UInt16(kVK_ANSI_2))
        self.fullscreenShortcutModifiers = AppSettings.modifiersSetting(defaults, key: Keys.fullscreenShortcutModifiers, fallback: defaultModifiers)
        self.repeatShortcutKeyCode = AppSettings.keyCodeSetting(defaults, key: Keys.repeatShortcutKeyCode, fallback: UInt16(kVK_ANSI_3))
        self.repeatShortcutModifiers = AppSettings.modifiersSetting(defaults, key: Keys.repeatShortcutModifiers, fallback: defaultModifiers)
        self.ocrShortcutKeyCode = AppSettings.keyCodeSetting(defaults, key: Keys.ocrShortcutKeyCode, fallback: UInt16(kVK_ANSI_R))
        self.ocrShortcutModifiers = AppSettings.modifiersSetting(defaults, key: Keys.ocrShortcutModifiers, fallback: defaultModifiers)
        self.scrollingShortcutKeyCode = AppSettings.keyCodeSetting(defaults, key: Keys.scrollingShortcutKeyCode, fallback: UInt16(kVK_ANSI_5))
        self.scrollingShortcutModifiers = AppSettings.modifiersSetting(defaults, key: Keys.scrollingShortcutModifiers, fallback: defaultModifiers)
        self.rulerShortcutKeyCode = AppSettings.keyCodeSetting(defaults, key: Keys.rulerShortcutKeyCode, fallback: UInt16(kVK_ANSI_M))
        self.rulerShortcutModifiers = AppSettings.modifiersSetting(defaults, key: Keys.rulerShortcutModifiers, fallback: defaultModifiers)
        self.colorPickerShortcutKeyCode = AppSettings.keyCodeSetting(defaults, key: Keys.colorPickerShortcutKeyCode, fallback: UInt16(kVK_ANSI_C))
        self.colorPickerShortcutModifiers = AppSettings.modifiersSetting(defaults, key: Keys.colorPickerShortcutModifiers, fallback: defaultModifiers)

        self.saveDirectoryPath = AppSettings.storedSaveDirectoryPath(defaults)

        // Screenshots always save to disk
        self.saveToDisk = true
        let copiedClip = AppSettings.storedBool(defaults, key: Keys.copyToClipboard, fallback: true)
        self.copyToClipboard = copiedClip
        self.postCaptureAction = PostCaptureAction.matching(copyToClipboard: copiedClip)

        self.includeCursor = AppSettings.storedBool(defaults, key: Keys.includeCursor, fallback: false)
        self.captureDelaySeconds = AppSettings.storedInt(defaults, key: Keys.captureDelaySeconds, fallback: 0)
        self.imageFormat = AppSettings.storedEnum(defaults, key: Keys.imageFormat, fallback: ImageFormat.png)
        self.jpgQuality = AppSettings.storedJPGQuality(defaults)
        self.launchAtLogin = AppSettings.storedBool(defaults, key: Keys.launchAtLogin, fallback: false)
        self.scrollingCaptureSpeed = AppSettings.storedEnum(defaults, key: Keys.scrollingCaptureSpeed, fallback: ScrollingCaptureSpeed.normal)
        self.fullDisplayClickModifier = AppSettings.storedEnum(defaults, key: Keys.fullDisplayClickModifier, fallback: FullDisplayClickModifier.option)

        // didSet does not run during init: seed the thread-safe mirror explicitly
        _snapshot = CaptureSettingsSnapshot(
            saveDirectoryPath: saveDirectoryPath,
            imageFormat: imageFormat,
            copyToClipboard: copyToClipboard,
            jpgQuality: jpgQuality,
            scrollingCaptureSpeed: scrollingCaptureSpeed
        )

        // Ensure default directory is created immediately if missing
        _ = self.resolvedSaveDirectoryURL
    }

    // MARK: - Helpers

    /// Resolves default save location: queries system screencapture preferences if available, otherwise ~/Pictures/shots.
    public static func defaultSaveLocation() -> String {
        // 1. Try reading system preferences from com.apple.screencapture
        let systemLoc = CFPreferencesCopyAppValue("location" as CFString, "com.apple.screencapture" as CFString) as? String
        // 2. Otherwise default to ~/Pictures/shots
        return expandedNonBlankPath(systemLoc)
            ?? expandedNonBlankPath(UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"))
            ?? picturesShotsPath()
    }

    /// Tilde-expanded path, or nil for a missing or whitespace-only value.
    static func expandedNonBlankPath(_ path: String?) -> String? {
        guard let path = path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return (path as NSString).expandingTildeInPath
    }

    static func picturesShotsPath() -> String {
        if let picturesURL = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first {
            return picturesURL.appendingPathComponent("shots").path
        }
        return ("~/Pictures/shots" as NSString).expandingTildeInPath
    }

    public var areaShortcutDisplayString: String {
        KeyCodes.shortcutString(keyCode: hotkeyKeyCode, carbonMods: hotkeyModifiers)
    }

    public var fullscreenShortcutDisplayString: String {
        KeyCodes.shortcutString(keyCode: fullscreenShortcutKeyCode, carbonMods: fullscreenShortcutModifiers)
    }

    public var repeatShortcutDisplayString: String {
        KeyCodes.shortcutString(keyCode: repeatShortcutKeyCode, carbonMods: repeatShortcutModifiers)
    }

    public var ocrShortcutDisplayString: String {
        KeyCodes.shortcutString(keyCode: ocrShortcutKeyCode, carbonMods: ocrShortcutModifiers)
    }

    public var scrollingShortcutDisplayString: String {
        KeyCodes.shortcutString(keyCode: scrollingShortcutKeyCode, carbonMods: scrollingShortcutModifiers)
    }

    public var rulerShortcutDisplayString: String {
        KeyCodes.shortcutString(keyCode: rulerShortcutKeyCode, carbonMods: rulerShortcutModifiers)
    }

    public var colorPickerShortcutDisplayString: String {
        KeyCodes.shortcutString(keyCode: colorPickerShortcutKeyCode, carbonMods: colorPickerShortcutModifiers)
    }

    public var hotkeyDisplayString: String {
        areaShortcutDisplayString
    }

    /// Thread-safe: read from background queues by the save pipeline and history scanner.
    public var resolvedSaveDirectoryURL: URL {
        if let cached = cachedSaveDirectoryURL() {
            return cached
        }
        let rawPath = captureSnapshot.saveDirectoryPath
        let path = (rawPath as NSString).expandingTildeInPath
        let resolved = Self.usableDirectory(URL(fileURLWithPath: path, isDirectory: true))
        if !resolved.isFallback {
            cacheSaveDirectoryURL(resolved.url, forPath: rawPath)
        }
        return resolved.url
    }

    private func cachedSaveDirectoryURL() -> URL? {
        threadSafeLock.lock()
        defer { threadSafeLock.unlock() }
        return _cachedSaveDirectoryURL
    }

    /// Caches the resolved folder, but only if the folder was not changed while it was being resolved
    private func cacheSaveDirectoryURL(_ url: URL, forPath rawPath: String) {
        threadSafeLock.lock()
        if _snapshot.saveDirectoryPath == rawPath {
            _cachedSaveDirectoryURL = url
        }
        threadSafeLock.unlock()
    }

    /// Ensures `url` exists as a directory, creating it if needed. When it cannot be created (e.g. the
    /// configured or inherited com.apple.screencapture folder is on an unmounted volume) the fallback folder
    /// (~/Pictures/shots) is created and returned instead of failing every capture. The fallback is flagged
    /// so it is not cached, and the configured folder is used again once it is reachable.
    static func usableDirectory(_ url: URL, fallbackPath: @autoclosure () -> String = picturesShotsPath()) -> (url: URL, isFallback: Bool) {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue {
            return (url, false)
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: nil)
            return (url, false)
        } catch {
            let fallback = URL(fileURLWithPath: fallbackPath(), isDirectory: true)
            NSLog("Shots: save folder %@ unusable (%@); using %@", url.path, error.localizedDescription, fallback.path)
            try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true, attributes: nil)
            return (fallback, true)
        }
    }

    public func checkForShortcutConflicts() {
        guard globalHotkeysEnabled else {
            showConflict(nil)
            return
        }
        showConflict(Self.conflictMessage(in: assignedShortcuts()))
    }

    /// Publishes a conflict message, or clears the conflict state when it is nil
    private func showConflict(_ message: String?) {
        isHotkeyConflict = message != nil
        hotkeyErrorMessage = message
    }

    typealias NamedShortcut = (name: String, keyCode: UInt16, modifiers: UInt32)

    /// Every assigned shortcut with its slot name, in Preferences order
    func assignedShortcuts() -> [NamedShortcut] {
        AppSettings.hotkeySlots
            .map { (name: $0.name, keyCode: self[keyPath: $0.keyCode], modifiers: self[keyPath: $0.modifiers]) }
            .filter { KeyCodes.isShortcutAssigned(keyCode: $0.keyCode, carbonMods: $0.modifiers) }
    }

    static func isSameCombo(_ a: NamedShortcut, _ b: NamedShortcut) -> Bool {
        a.keyCode == b.keyCode && a.modifiers == b.modifiers
    }

    /// Message naming the first pair of shortcuts that share a combo, or nil when all are distinct
    static func conflictMessage(in shortcuts: [NamedShortcut]) -> String? {
        for (index, shortcut) in shortcuts.enumerated() {
            if let other = shortcuts[(index + 1)...].first(where: { isSameCombo($0, shortcut) }) {
                return "Shortcut conflict between \(shortcut.name) and \(other.name)."
            }
        }
        return nil
    }

    public func clearAllHotkeys() {
        performHotkeyBatchUpdate {
            applyClearedHotkeys()
        }
    }

    private func applyClearedHotkeys() {
        let noKey = KeyCodes.noKey
        hotkeyKeyCode = noKey
        hotkeyModifiers = 0
        fullscreenShortcutKeyCode = noKey
        fullscreenShortcutModifiers = 0
        repeatShortcutKeyCode = noKey
        repeatShortcutModifiers = 0
        ocrShortcutKeyCode = noKey
        ocrShortcutModifiers = 0
        scrollingShortcutKeyCode = noKey
        scrollingShortcutModifiers = 0
        rulerShortcutKeyCode = noKey
        rulerShortcutModifiers = 0
        colorPickerShortcutKeyCode = noKey
        colorPickerShortcutModifiers = 0
    }

    public func resetHotkeysToDefault() {
        performHotkeyBatchUpdate {
            applyDefaultHotkeys()
        }
    }

    private func applyDefaultHotkeys() {
        globalHotkeysEnabled = true
        hotkeyKeyCode = UInt16(kVK_ANSI_4)
        hotkeyModifiers = UInt32(cmdKey | shiftKey)
        fullscreenShortcutKeyCode = UInt16(kVK_ANSI_2)
        fullscreenShortcutModifiers = UInt32(cmdKey | shiftKey)
        repeatShortcutKeyCode = UInt16(kVK_ANSI_3)
        repeatShortcutModifiers = UInt32(cmdKey | shiftKey)
        ocrShortcutKeyCode = UInt16(kVK_ANSI_R)
        ocrShortcutModifiers = UInt32(cmdKey | shiftKey)
        scrollingShortcutKeyCode = UInt16(kVK_ANSI_5)
        scrollingShortcutModifiers = UInt32(cmdKey | shiftKey)
        rulerShortcutKeyCode = UInt16(kVK_ANSI_M)
        rulerShortcutModifiers = UInt32(cmdKey | shiftKey)
        colorPickerShortcutKeyCode = UInt16(kVK_ANSI_C)
        colorPickerShortcutModifiers = UInt32(cmdKey | shiftKey)
    }

    public func resetHotkeyToDefault() {
        resetHotkeysToDefault()
    }
}

// MARK: - Hotkey Slots

/// One configurable global shortcut: its Carbon hotkey ID, name, settings storage and default key.
public struct HotkeySlot {
    public let id: UInt32
    public let name: String
    public let keyCode: ReferenceWritableKeyPath<AppSettings, UInt16>
    public let modifiers: ReferenceWritableKeyPath<AppSettings, UInt32>
    public let defaultKeyCode: UInt16
}

extension AppSettings {
    public static let defaultHotkeyModifiers = UInt32(cmdKey | shiftKey)

    /// Every global shortcut, in Preferences order; `id` is the Carbon hotkey ID HotKeyManager registers.
    public static let hotkeySlots: [HotkeySlot] = [
        HotkeySlot(id: 1, name: "Area", keyCode: \.hotkeyKeyCode, modifiers: \.hotkeyModifiers,
                   defaultKeyCode: UInt16(kVK_ANSI_4)),
        HotkeySlot(id: 2, name: "Fullscreen", keyCode: \.fullscreenShortcutKeyCode, modifiers: \.fullscreenShortcutModifiers,
                   defaultKeyCode: UInt16(kVK_ANSI_2)),
        HotkeySlot(id: 3, name: "Repeat", keyCode: \.repeatShortcutKeyCode, modifiers: \.repeatShortcutModifiers,
                   defaultKeyCode: UInt16(kVK_ANSI_3)),
        HotkeySlot(id: 4, name: "OCR", keyCode: \.ocrShortcutKeyCode, modifiers: \.ocrShortcutModifiers,
                   defaultKeyCode: UInt16(kVK_ANSI_R)),
        HotkeySlot(id: 5, name: "Scrolling", keyCode: \.scrollingShortcutKeyCode, modifiers: \.scrollingShortcutModifiers,
                   defaultKeyCode: UInt16(kVK_ANSI_5)),
        HotkeySlot(id: 6, name: "Ruler", keyCode: \.rulerShortcutKeyCode, modifiers: \.rulerShortcutModifiers,
                   defaultKeyCode: UInt16(kVK_ANSI_M)),
        HotkeySlot(id: 7, name: "Color Picker", keyCode: \.colorPickerShortcutKeyCode, modifiers: \.colorPickerShortcutModifiers,
                   defaultKeyCode: UInt16(kVK_ANSI_C))
    ]

    public func isShortcutAssigned(_ slot: HotkeySlot) -> Bool {
        KeyCodes.isShortcutAssigned(keyCode: self[keyPath: slot.keyCode], carbonMods: self[keyPath: slot.modifiers])
    }

    public func isDefaultShortcut(_ slot: HotkeySlot) -> Bool {
        self[keyPath: slot.keyCode] == slot.defaultKeyCode && self[keyPath: slot.modifiers] == AppSettings.defaultHotkeyModifiers
    }

    public func shortcutDisplayString(_ slot: HotkeySlot) -> String {
        KeyCodes.shortcutString(keyCode: self[keyPath: slot.keyCode], carbonMods: self[keyPath: slot.modifiers])
    }

    /// Sets key and modifiers as one change: one re-registration, never a half-updated combo
    public func setShortcut(_ slot: HotkeySlot, keyCode: UInt16, modifiers: UInt32) {
        performHotkeyBatchUpdate {
            self[keyPath: slot.keyCode] = keyCode
            self[keyPath: slot.modifiers] = modifiers
        }
    }

    public func clearShortcut(_ slot: HotkeySlot) {
        setShortcut(slot, keyCode: KeyCodes.noKey, modifiers: 0)
    }

    public func resetShortcut(_ slot: HotkeySlot) {
        setShortcut(slot, keyCode: slot.defaultKeyCode, modifiers: AppSettings.defaultHotkeyModifiers)
    }

    /// The conflict message to show in Preferences, or nil when there is no conflict
    public var visibleHotkeyErrorMessage: String? {
        isHotkeyConflict ? hotkeyErrorMessage : nil
    }

    /// Stores the outcome of registering the hotkeys with the system
    public func recordHotkeyRegistration(succeeded: Bool) {
        isHotkeyConflict = !succeeded
        hotkeyErrorMessage = succeeded ? nil : "One or more shortcuts are unavailable (used by macOS or another app)."
    }
}
