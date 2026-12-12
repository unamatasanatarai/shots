import Cocoa

public final class StatusBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!

    private var permissionWarningMenuItem: NSMenuItem!
    private var captureRegionMenuItem: NSMenuItem!
    private var repeatScreenshotMenuItem: NSMenuItem!
    private var captureFullscreenMenuItem: NSMenuItem!
    private var ocrRecognitionMenuItem: NSMenuItem!
    private var scrollingCaptureMenuItem: NSMenuItem!
    private var recentScreenshotsMenuItem: NSMenuItem!
    private var screenRulerMenuItem: NSMenuItem!
    private var colorPickerMenuItem: NSMenuItem!

    public override init() {
        super.init()
        setupStatusItem()
        setupMenu()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(settingsDidChange),
            name: AppSettings.hotkeyDidChangeNotification,
            object: nil
        )
    }

    deinit {}

    public var currentMenu: NSMenu {
        return menu
    }

    public var currentStatusItem: NSStatusItem {
        return statusItem
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        guard let button = statusItem.button else { return }
        button.image = Self.statusIcon(
            asset: NSImage(named: "StatusBarIcon"),
            symbol: { NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "Shots") },
            fallback: Self.createFallbackIcon
        )
        button.toolTip = "Shots — Click for options or press \(AppSettings.shared.hotkeyDisplayString)"
    }

    /// The asset icon, else the SF Symbol, else the drawn fallback; always a template image
    static func statusIcon(asset: NSImage?, symbol: () -> NSImage?, fallback: () -> NSImage) -> NSImage {
        let image = asset ?? symbol() ?? fallback()
        image.isTemplate = true
        return image
    }

    static func createFallbackIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 2, dy: 2), xRadius: 3, yRadius: 3)
            path.lineWidth = 1.5
            NSColor.black.setStroke()
            path.stroke()

            let centerCircle = NSBezierPath(ovalIn: NSRect(x: 6.5, y: 6.5, width: 5, height: 5))
            path.lineWidth = 1.2
            centerCircle.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    private func setupMenu() {
        menu = NSMenu()
        menu.delegate = self

        // 0. Permission Warning Banner (hidden when both permissions are granted)
        permissionWarningMenuItem = makeMenuItem("⚠️ Permissions Required", action: #selector(openPermissionsAction), symbol: "exclamationmark.triangle")
        permissionWarningMenuItem.isHidden = true
        menu.addItem(permissionWarningMenuItem)

        // 1. Capture Region
        captureRegionMenuItem = makeMenuItem("Capture Region", action: #selector(captureRegionAction), symbol: "viewfinder")
        menu.addItem(captureRegionMenuItem)

        // 2. Repeat Previous Screenshot
        repeatScreenshotMenuItem = makeMenuItem("Repeat Previous Screenshot", action: #selector(repeatScreenshotAction), symbol: "arrow.counterclockwise")
        menu.addItem(repeatScreenshotMenuItem)

        // 3. Capture Fullscreen
        captureFullscreenMenuItem = makeMenuItem("Capture Fullscreen", action: #selector(captureFullscreenAction), symbol: "display")
        menu.addItem(captureFullscreenMenuItem)

        // 4. OCR Recognition
        ocrRecognitionMenuItem = makeMenuItem("OCR Recognition", action: #selector(ocrRecognitionAction), symbol: "text.viewfinder")
        menu.addItem(ocrRecognitionMenuItem)

        // 5. Scrolling Capture
        scrollingCaptureMenuItem = makeMenuItem("Scrolling Capture", action: #selector(scrollingCaptureAction), symbol: "arrow.up.and.down.square")
        menu.addItem(scrollingCaptureMenuItem)

        // 6. Recent Screenshots (Clicking opens folder; hovering reveals recent items submenu)
        recentScreenshotsMenuItem = makeMenuItem("Recent Screenshots", action: #selector(openFolderAction), symbol: "clock.arrow.circlepath")
        recentScreenshotsMenuItem.submenu = NSMenu()
        menu.addItem(recentScreenshotsMenuItem)

        menu.addItem(NSMenuItem.separator())

        // 7. Screen Ruler
        screenRulerMenuItem = makeMenuItem("Screen Ruler", action: #selector(screenRulerAction), symbol: "ruler")
        menu.addItem(screenRulerMenuItem)

        // 8. Color Picker
        colorPickerMenuItem = makeMenuItem("Color Picker", action: #selector(colorPickerAction), symbol: "eyedropper")
        menu.addItem(colorPickerMenuItem)

        menu.addItem(NSMenuItem.separator())

        // 9. Preferences
        let prefsItem = makeMenuItem("Preferences & Hotkeys...", action: #selector(openPreferencesAction), symbol: "gearshape", keyEquivalent: ",")
        prefsItem.keyEquivalentModifierMask = [.command]
        menu.addItem(prefsItem)
        menu.addItem(NSMenuItem.separator())

        // 10. Quit Shots
        let quitItem = makeMenuItem("Quit Shots", action: #selector(quitAction), symbol: nil, keyEquivalent: "q")
        quitItem.keyEquivalentModifierMask = [.command]
        menu.addItem(quitItem)

        statusItem.menu = menu
        updateMenuItemsState()
        updateRecentScreenshotsMenu()
    }

    /// A menu item targeting this controller, with an optional SF Symbol template icon
    private func makeMenuItem(_ title: String, action: Selector, symbol: String?, keyEquivalent: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        item.image = symbol.flatMap(Self.templateSymbol)
        return item
    }

    /// An SF Symbol as a template image (nil when the symbol does not exist on this system)
    static func templateSymbol(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        image?.isTemplate = true
        return image
    }

    // MARK: - Menu Delegate

    public func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {}

    public func menuWillOpen(_ menu: NSMenu) {
        if menu === self.menu {
            updateMenuItemsState()
            updateRecentScreenshotsMenu(using: ScreenshotHistoryService.shared.recentItems)
            refreshRecentScreenshotsInBackground()
        }
    }

    public func menuDidClose(_ menu: NSMenu) {}

    /// Main thread only. A scan already running when the menu opens again is not duplicated; the newest
    /// request's result is the one that lands in the menu (a slower older scan cannot overwrite it).
    private(set) var historyScanGeneration = 0
    private(set) var isHistoryScanRunning = false
    var historyScanPending = false

    private func refreshRecentScreenshotsInBackground() {
        historyScanGeneration += 1
        guard !isHistoryScanRunning else {
            historyScanPending = true
            return
        }
        isHistoryScanRunning = true
        let generation = historyScanGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fresh = ScreenshotHistoryService.shared.fetchRecentScreenshots()
            DispatchQueue.main.async {
                self?.finishHistoryScan(generation: generation, items: fresh)
            }
        }
    }

    /// Main thread: lands a finished scan in the menu unless a newer one was requested meanwhile,
    /// then starts the scan that was requested while this one ran
    func finishHistoryScan(generation: Int, items: [ScreenshotHistoryItem]) {
        isHistoryScanRunning = false
        if generation == historyScanGeneration {
            updateRecentScreenshotsMenu(using: items)
        }
        if historyScanPending {
            historyScanPending = false
            refreshRecentScreenshotsInBackground()
        }
    }

    private func updateMenuItemsState() {
        let settings = AppSettings.shared
        let showShortcuts = settings.globalHotkeysEnabled

        func applyShortcut(to item: NSMenuItem, title: String, keyCode: UInt16, carbonMods: UInt32) {
            item.title = title
            if showShortcuts && KeyCodes.isShortcutAssigned(keyCode: keyCode, carbonMods: carbonMods) {
                item.keyEquivalent = KeyCodes.keyEquivalent(for: keyCode)
                item.keyEquivalentModifierMask = KeyCodes.cocoaModifiers(from: carbonMods)
            } else {
                item.keyEquivalent = ""
                item.keyEquivalentModifierMask = []
            }
        }

        applyShortcut(to: captureRegionMenuItem, title: "Capture Region", keyCode: settings.areaShortcutKeyCode, carbonMods: settings.areaShortcutModifiers)
        applyShortcut(to: repeatScreenshotMenuItem, title: "Repeat Previous Screenshot", keyCode: settings.repeatShortcutKeyCode, carbonMods: settings.repeatShortcutModifiers)
        repeatScreenshotMenuItem.isEnabled = (CaptureManager.shared.lastCapture != nil)

        applyShortcut(to: captureFullscreenMenuItem, title: "Capture Fullscreen", keyCode: settings.fullscreenShortcutKeyCode, carbonMods: settings.fullscreenShortcutModifiers)
        applyShortcut(to: ocrRecognitionMenuItem, title: "OCR Recognition", keyCode: settings.ocrShortcutKeyCode, carbonMods: settings.ocrShortcutModifiers)
        applyShortcut(to: scrollingCaptureMenuItem, title: "Scrolling Capture", keyCode: settings.scrollingShortcutKeyCode, carbonMods: settings.scrollingShortcutModifiers)
        applyShortcut(to: screenRulerMenuItem, title: "Screen Ruler", keyCode: settings.rulerShortcutKeyCode, carbonMods: settings.rulerShortcutModifiers)
        applyShortcut(to: colorPickerMenuItem, title: "Color Picker", keyCode: settings.colorPickerShortcutKeyCode, carbonMods: settings.colorPickerShortcutModifiers)

        let hasPermissions = PermissionsManager.shared.hasRequiredPermissions
        permissionWarningMenuItem.isHidden = hasPermissions
        if !hasPermissions {
            let missing = PermissionsManager.shared.missingPermissionsDescription
            permissionWarningMenuItem.title = "⚠️ Permissions Required (\(missing))"
        }

        statusItem.button?.toolTip = Self.statusToolTip(
            hasPermissions: hasPermissions,
            showShortcuts: showShortcuts,
            areaShortcut: settings.areaShortcutDisplayString
        )
    }

    static func statusToolTip(hasPermissions: Bool, showShortcuts: Bool, areaShortcut: String) -> String {
        if !hasPermissions {
            return "Shots — Permissions Required (Screen Recording & Accessibility)"
        }
        return (showShortcuts && areaShortcut != "None")
            ? "Shots — Click for options or press \(areaShortcut)"
            : "Shots — Click for options"
    }

    private func updateRecentScreenshotsMenu(using items: [ScreenshotHistoryItem]? = nil) {
        guard let recentMenu = recentScreenshotsMenuItem?.submenu else { return }
        recentMenu.removeAllItems()

        let recents = items ?? ScreenshotHistoryService.shared.recentItems
        recentScreenshotsMenuItem.title = Self.recentScreenshotsTitle(count: recents.count)
        addRecentItems(recents, to: recentMenu)

        // Explicit "Open Screenshots Folder" menu item
        recentMenu.addItem(NSMenuItem.separator())
        recentMenu.addItem(makeMenuItem("Open Screenshots Folder", action: #selector(openFolderAction), symbol: "folder"))
    }

    /// "Recent Screenshots", with the count when there are any
    static func recentScreenshotsTitle(count: Int) -> String {
        return count == 0 ? "Recent Screenshots" : "Recent Screenshots (\(count))"
    }

    /// One item per recent screenshot, or a disabled placeholder when there are none
    private func addRecentItems(_ recents: [ScreenshotHistoryItem], to recentMenu: NSMenu) {
        guard !recents.isEmpty else {
            let emptyItem = NSMenuItem(title: "No Recent Screenshots", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            recentMenu.addItem(emptyItem)
            return
        }
        for item in recents {
            recentMenu.addItem(makeRecentScreenshotItem(for: item))
        }
    }

    /// One recent screenshot: clicking reveals it; its submenu offers Open in Impact, Reveal in Finder
    /// and Copy to Clipboard
    private func makeRecentScreenshotItem(for item: ScreenshotHistoryItem) -> NSMenuItem {
        let menuItem = makeRecentFileItem(item.filename, action: #selector(recentScreenshotSelected(_:)), fileURL: item.fileURL, icon: item.thumbnail ?? Self.photoIcon)
        menuItem.toolTip = "Reveal \(item.filename) in Finder or choose action"

        let actionSubmenu = NSMenu()
        actionSubmenu.addItem(makeRecentFileItem("Open in Impact", action: #selector(openRecentInImpactAction(_:)), fileURL: item.fileURL, icon: Self.editIcon))
        actionSubmenu.addItem(makeRecentFileItem("Reveal in Finder", action: #selector(revealRecentScreenshotAction(_:)), fileURL: item.fileURL, icon: Self.revealIcon))
        actionSubmenu.addItem(makeRecentFileItem("Copy to Clipboard", action: #selector(copyRecentScreenshotAction(_:)), fileURL: item.fileURL, icon: Self.copyIcon))
        menuItem.submenu = actionSubmenu
        return menuItem
    }

    private func makeRecentFileItem(_ title: String, action: Selector, fileURL: URL, icon: NSImage?) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        menuItem.target = self
        menuItem.representedObject = fileURL
        menuItem.image = icon
        return menuItem
    }

    @objc public func recentScreenshotSelected(_ sender: NSMenuItem) {
        guard let fileURL = sender.representedObject as? URL else {
            return
        }
        if !ScreenshotHistoryService.shared.revealScreenshotInFinder(fileURL: fileURL) {
            updateRecentScreenshotsMenu()
        }
    }

    @objc public func revealRecentScreenshotAction(_ sender: NSMenuItem) {
        guard let fileURL = sender.representedObject as? URL else {
            return
        }
        if !ScreenshotHistoryService.shared.revealScreenshotInFinder(fileURL: fileURL) {
            updateRecentScreenshotsMenu()
        }
    }

    @objc public func copyRecentScreenshotAction(_ sender: NSMenuItem) {
        guard let fileURL = sender.representedObject as? URL else {
            return
        }
        if !ScreenshotHistoryService.shared.copyScreenshotToClipboard(fileURL: fileURL) {
            updateRecentScreenshotsMenu()
        }
    }

    private static let photoIcon: NSImage? = {
        let img = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
        img?.isTemplate = true
        return img
    }()
    private static let editIcon: NSImage? = {
        let img = NSImage(systemSymbolName: "pencil.and.outline", accessibilityDescription: nil)
        img?.isTemplate = true
        return img
    }()
    private static let revealIcon: NSImage? = {
        let img = NSImage(systemSymbolName: "arrow.up.right.square", accessibilityDescription: nil)
        img?.isTemplate = true
        return img
    }()
    private static let copyIcon: NSImage? = {
        let img = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
        img?.isTemplate = true
        return img
    }()

    // MARK: - Actions

    /// Opens a file in Impact (replaceable in tests so nothing is launched)
    var openInImpact: (URL) -> Void = { ImpactLauncher.shared.openImageFile(url: $0) }

    /// The permission gate in front of every capture tool (replaceable in tests)
    var ensurePermissions: (String) -> Bool = { PermissionsManager.shared.ensurePermissions(for: $0) }

    /// Starts a tool shortly after the menu closed, so the menu is not in the capture (replaceable in tests)
    var scheduleTool: (@escaping () -> Void) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: $0) }

    @objc public func openRecentInImpactAction(_ sender: NSMenuItem) {
        guard let fileURL = sender.representedObject as? URL else { return }
        openInImpact(fileURL)
    }

    @objc private func openPermissionsAction() {
        PermissionsManager.shared.openSystemSettingsForMissingPermissions()
        PreferencesWindowController.shared.showWindow()
    }

    /// Runs `start` (scheduled) when the permissions for `toolName` are granted
    func runTool(_ toolName: String, _ start: @escaping () -> Void) {
        guard ensurePermissions(toolName) else { return }
        scheduleTool(start)
    }

    @objc private func captureRegionAction() {
        runTool("Capture Region") { CaptureManager.shared.startRegionCapture() }
    }

    @objc private func repeatScreenshotAction() {
        runTool("Repeat Screenshot") { CaptureManager.shared.repeatPreviousScreenshot() }
    }

    @objc private func captureFullscreenAction() {
        runTool("Capture Fullscreen") { CaptureManager.shared.captureFullscreen() }
    }

    @objc public func ocrRecognitionAction() {
        runTool("OCR Recognition") { CaptureManager.shared.startOCRRecognition() }
    }

    @objc public func scrollingCaptureAction() {
        runTool("Scrolling Capture") { CaptureManager.shared.startScrollingCapture() }
    }

    @objc public func screenRulerAction() {
        runTool("Screen Ruler") { CaptureManager.shared.startRuler() }
    }

    @objc public func colorPickerAction() {
        runTool("Color Picker") { CaptureManager.shared.startColorPicker() }
    }

    @objc private func openPreferencesAction() {
        PreferencesWindowController.shared.showWindow()
    }

    @objc public func openFolderAction() {
        let url = AppSettings.shared.resolvedSaveDirectoryURL
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }

    @objc func settingsDidChange() {
        if Thread.isMainThread {
            updateMenuItemsState()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.updateMenuItemsState()
            }
        }
    }
}
