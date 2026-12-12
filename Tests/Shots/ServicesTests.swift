import Foundation
import AppKit
import ImageIO

enum ServicesTests {
    @MainActor
    static func run(testRunner: (String, () throws -> Void) -> Void) {

        // MARK: - AppDelegate

        testRunner("Services - AppDelegate reads the --impact path argument") {
            assert(AppDelegate.impactPathArgument(in: ["Shots", "--impact", "/tmp/a.png"]) == "/tmp/a.png", "Path after --impact")
            assert(AppDelegate.impactPathArgument(in: ["Shots", "--impact"]) == nil, "--impact without a path")
            assert(AppDelegate.impactPathArgument(in: ["Shots", "-x", "y"]) == nil, "No --impact flag")
            assert(!AppDelegate().applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared), "Menu bar app keeps running")
        }

        // MARK: - ImpactLauncher

        testRunner("Services - ImpactLauncher locates Impact.app in search order") {
            let bundle = URL(fileURLWithPath: "/build/Shots.app")
            let home = URL(fileURLWithPath: "/Users/tester")
            let sibling = URL(fileURLWithPath: "/build/Impact.app")
            let system = URL(fileURLWithPath: "/Applications/Impact.app")
            let user = URL(fileURLWithPath: "/Users/tester/Applications/Impact.app")
            let cached = URL(fileURLWithPath: "/cache/Impact.app")
            var launchServicesCalls = 0

            func locate(cached c: URL?, existing: Set<URL>, launchServices: URL? = nil) -> URL? {
                return ImpactLauncher.locateImpactApp(
                    cached: c, bundleURL: bundle, homeURL: home,
                    exists: { existing.contains($0) },
                    launchServicesURL: { launchServicesCalls += 1; return launchServices }
                )
            }

            assert(locate(cached: cached, existing: [cached, sibling]) == cached, "Existing cached location wins")
            assert(locate(cached: cached, existing: [sibling, system]) == sibling, "Stale cache falls through to the sibling")
            assert(locate(cached: nil, existing: [system, user]) == system, "/Applications before ~/Applications")
            assert(locate(cached: nil, existing: [user]) == user, "~/Applications")
            assert(launchServicesCalls == 0, "LaunchServices is not asked when a file location matched")

            let lsImpact = URL(fileURLWithPath: "/Volumes/X/Impact.app")
            assert(locate(cached: nil, existing: [], launchServices: lsImpact) == lsImpact, "LaunchServices bundle named Impact.app")
            assert(locate(cached: nil, existing: [], launchServices: URL(fileURLWithPath: "/tmp/Evil.app")) == nil, "Other bundle names rejected")
            assert(locate(cached: nil, existing: [], launchServices: nil) == nil, "Nothing found")
            assert(launchServicesCalls == 3, "LaunchServices consulted only as a last resort")
        }

        testRunner("Services - ImpactLauncher purges only stale capture PNGs") {
            let fm = FileManager.default
            let dir = makeTempDirectory()
            defer { try? fm.removeItem(at: dir) }
            let now = Date()
            let old = now.addingTimeInterval(-7200)
            let staleCapture = touch(dir, "capture_1.png", modified: old)
            let freshCapture = touch(dir, "capture_2.png", modified: now)
            let staleUpper = touch(dir, "capture_3.PNG", modified: old)
            let staleJPG = touch(dir, "capture_4.jpg", modified: old)
            let staleOther = touch(dir, "other_5.png", modified: old)

            assert(ImpactLauncher.isStaleTempCapture(staleCapture, maxAge: 3600, now: now), "Old capture is stale")
            assert(!ImpactLauncher.isStaleTempCapture(freshCapture, maxAge: 3600, now: now), "New capture is kept")
            assert(!ImpactLauncher.isStaleTempCapture(staleJPG, maxAge: 3600, now: now), "Non-PNG is ignored")
            assert(!ImpactLauncher.isStaleTempCapture(staleOther, maxAge: 3600, now: now), "Other prefix is ignored")
            assert(!ImpactLauncher.isStaleTempCapture(dir.appendingPathComponent("capture_missing.png"), maxAge: 3600, now: now),
                   "Missing file has no date")

            let removed = ImpactLauncher.purgeStaleTempCaptures(in: dir, maxAge: 3600, now: now)
            assert(removed == 2, "Two stale capture PNGs removed (got \(removed))")
            assert(!fm.fileExists(atPath: staleCapture.path) && !fm.fileExists(atPath: staleUpper.path), "Stale captures deleted")
            assert(fm.fileExists(atPath: freshCapture.path) && fm.fileExists(atPath: staleJPG.path) && fm.fileExists(atPath: staleOther.path),
                   "Everything else kept")
            assert(ImpactLauncher.purgeStaleTempCaptures(in: dir.appendingPathComponent("nope")) == 0, "Missing directory removes nothing")
        }

        // MARK: - LaunchAtLoginService

        testRunner("Services - LaunchAtLogin isEnabled combines system status and preference") {
            assert(LaunchAtLoginService.resolveIsEnabled(systemEnabled: true, stored: false), "System enabled wins")
            assert(LaunchAtLoginService.resolveIsEnabled(systemEnabled: false, stored: true), "Stored flag otherwise")
            assert(!LaunchAtLoginService.resolveIsEnabled(systemEnabled: nil, stored: false), "No status API, stored off")
            assert(LaunchAtLoginService.resolveIsEnabled(systemEnabled: nil, stored: true), "No status API, stored on")

            withIsolatedSettings { settings in
                let service = LaunchAtLoginService(settings: settings)
                settings.launchAtLogin = false
                service.statusOverride = { true }
                assert(service.isEnabled, "Enabled system login item")
                service.statusOverride = { false }
                assert(!service.isEnabled, "Neither system nor preference")
                settings.launchAtLogin = true
                assert(service.isEnabled, "Preference on")

                var requested: [Bool] = []
                service.backendOverride = { requested.append($0); return true }
                service.isEnabled = false
                assert(requested == [false] && settings.launchAtLogin == false, "Setter goes through setLaunchAtLogin")
            }
        }

        testRunner("Services - LaunchAtLogin reconciles the preference with the system") {
            withIsolatedSettings { settings in
                let service = LaunchAtLoginService(settings: settings)
                settings.launchAtLogin = true
                service.statusOverride = { false }
                service.reconcileWithSystem()
                assert(settings.launchAtLogin == false, "Removed login item clears the preference")

                service.statusOverride = { true }
                service.reconcileWithSystem()
                assert(settings.launchAtLogin == true, "Enabled login item sets the preference")
                service.reconcileWithSystem()
                assert(settings.launchAtLogin == true, "Already matching stays")

                service.statusOverride = { nil }
                settings.launchAtLogin = false
                service.reconcileWithSystem()
                assert(settings.launchAtLogin == false, "No status API leaves the preference alone")

                service.statusOverride = { true }
                service.backendOverride = { _ in true }
                service.reconcileWithSystem()
                assert(settings.launchAtLogin == false, "A backend override skips reconciliation")
            }
        }

        testRunner("Services - LaunchAtLogin registers only on a state change") {
            func apply(enable: Bool, isEnabled: Bool) -> [String] {
                var calls: [String] = []
                LaunchAtLoginService.applyLoginItemChange(
                    enable: enable, isEnabled: isEnabled,
                    register: { calls.append("register") },
                    unregister: { calls.append("unregister") }
                )
                return calls
            }
            assert(apply(enable: true, isEnabled: false) == ["register"], "Enable registers")
            assert(apply(enable: true, isEnabled: true) == [], "Already enabled")
            assert(apply(enable: false, isEnabled: true) == ["unregister"], "Disable unregisters")
            assert(apply(enable: false, isEnabled: false) == [], "Already disabled")

            struct Failure: Error {}
            var threw = false
            do {
                try LaunchAtLoginService.applyLoginItemChange(enable: true, isEnabled: false, register: { throw Failure() }, unregister: {})
            } catch {
                threw = error is Failure
            }
            assert(threw, "Registration errors propagate")
        }

        // MARK: - LazyImagePasteboard

        testRunner("Services - LazyImagePasteboard resolves its promise before termination") {
            let pb = NSPasteboard(name: NSPasteboard.Name("ShotsServicesTests.\(UUID().uuidString)"))
            defer { pb.releaseGlobally() }
            let image = makeImage(width: 6, height: 4)
            var renders = 0

            LazyImagePasteboard.write(pngData: nil, to: pb) { renders += 1; return image }
            assert(renders == 0, "Nothing is rendered before a paste")
            LazyImagePasteboard.resolveBeforeTermination(pasteboard: pb)
            guard let png = pb.data(forType: .png), let decoded = LazyImagePasteboard.decodeImage(from: png) else {
                assertionFailure("Resolved pasteboard must hold PNG data")
                return
            }
            assert(decoded.width == 6 && decoded.height == 4, "PNG holds the image")
            assert(renders == 1, "Image rendered once to resolve")
            assert(pb.pasteboardItems?.first?.types == [.png], "Only the PNG survives resolution")

            // Nothing outstanding: resolving again leaves the pasteboard alone
            let count = pb.changeCount
            LazyImagePasteboard.resolveBeforeTermination(pasteboard: pb)
            assert(pb.changeCount == count, "No outstanding promise, nothing written")

            // Someone else wrote to the pasteboard since: their contents are kept
            LazyImagePasteboard.write(pngData: nil, to: pb) { renders += 1; return image }
            pb.clearContents()
            pb.setString("other", forType: .string)
            LazyImagePasteboard.resolveBeforeTermination(pasteboard: pb)
            assert(pb.string(forType: .string) == "other" && pb.data(forType: .png) == nil, "Newer contents are not replaced")
            assert(renders == 1, "A superseded promise is never rendered")
        }

        // MARK: - OCRNotificationController

        testRunner("Services - OCR toast orders out only once faded") {
            let panel = RecordingPanel(contentRect: NSRect(x: 0, y: 0, width: 20, height: 20), styleMask: [.borderless], backing: .buffered, defer: true)
            panel.alphaValue = 1.0
            OCRNotificationController.orderOutIfFaded(panel)
            assert(panel.orderOutCount == 0, "A visible (re-shown) toast stays")
            panel.alphaValue = 0.0
            OCRNotificationController.orderOutIfFaded(panel)
            assert(panel.orderOutCount == 1, "A faded toast is ordered out")
            OCRNotificationController.orderOutIfFaded(nil)
        }

        testRunner("Services - OCR toast logo resolution") {
            let valid = NSImage(cgImage: makeImage(width: 4, height: 4), size: NSSize(width: 4, height: 4))
            let invalid = NSImage()
            var calls: [Int] = []
            let picked = OCRNotificationController.firstValidImage([
                { calls.append(0); return nil },
                { calls.append(1); return invalid },
                { calls.append(2); return valid },
                { calls.append(3); return valid }
            ])
            assert(picked === valid, "First valid image wins")
            assert(calls == [0, 1, 2], "Later providers are not called")
            assert(OCRNotificationController.firstValidImage([{ invalid }]) == nil, "No valid image")

            let dir = makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let pngURL = dir.appendingPathComponent("AppIcon.png")
            try? SaveService().encodePNG(image: makeImage(width: 8, height: 8))?.write(to: pngURL)
            var asked: [String] = []
            let fromPNG = OCRNotificationController.bundledAppIcon { asked.append($0); return $0 == "png" ? pngURL : nil }
            assert(fromPNG != nil && asked == ["png"], "PNG resource used first")
            asked = []
            let fromICNS = OCRNotificationController.bundledAppIcon { asked.append($0); return $0 == "icns" ? pngURL : nil }
            assert(fromICNS != nil && asked == ["png", "icns"], "Falls back to the icns resource")
            assert(OCRNotificationController.bundledAppIcon { _ in nil } == nil, "No bundled icon")
        }

        // MARK: - PermissionsManager

        testRunner("Services - Permissions launch requests and System Settings links") {
            let (pm, log) = makePermissionsManager()
            pm.screenRecordingOverride = false
            pm.accessibilityOverride = false
            pm.checkAndRequestOnLaunch()
            assert(log.entries == ["request-screen", "request-ax"], "Both prompts requested (got \(log.entries))")

            log.entries = []
            pm.screenRecordingOverride = true
            pm.accessibilityOverride = true
            pm.checkAndRequestOnLaunch()
            pm.openSystemSettingsForMissingPermissions()
            assert(log.entries.isEmpty, "Nothing requested when granted")

            pm.screenRecordingOverride = false
            pm.openSystemSettingsForMissingPermissions()
            assert(log.entries == ["request-screen", "open:Privacy_ScreenCapture"], "Screen Recording pane (got \(log.entries))")

            log.entries = []
            pm.screenRecordingOverride = true
            pm.accessibilityOverride = false
            pm.openSystemSettingsForMissingPermissions()
            assert(log.entries == ["request-ax", "open:Privacy_Accessibility"], "Accessibility pane (got \(log.entries))")
        }

        testRunner("Services - Permissions gate counts prompts and shows the alert") {
            let (pm, log) = makePermissionsManager()
            pm.screenRecordingOverride = true
            pm.accessibilityOverride = true
            assert(pm.ensurePermissions(for: "Ruler"), "Granted permissions pass")
            assert(pm.promptCallCount == 0 && log.alerts.isEmpty, "No prompt when granted")

            pm.accessibilityOverride = false
            pm.showAlerts = false
            assert(!pm.ensurePermissions(for: "Ruler"), "Missing permission blocks")
            assert(pm.promptCallCount == 1 && pm.lastPromptedTool == "Ruler", "Blocked use is counted")
            assert(log.alerts.isEmpty, "Alerts suppressed")

            pm.showAlerts = true
            log.response = 2
            assert(!pm.ensurePermissions(for: "OCR"), "Still blocked")
            assert(pm.promptCallCount == 2 && pm.lastPromptedTool == "OCR", "Second prompt counted")
            assert(log.alerts.count == 1, "Alert presented on the main thread")
            assert(log.alerts[0].buttons.map(\.title) == ["Open System Settings", "Open Preferences...", "Cancel"],
                   "No relaunch button while Screen Recording is granted")
            assert(log.alerts[0].informativeText.contains("To use OCR"), "Alert names the tool")
            assert(log.entries.isEmpty, "Cancel runs nothing")
        }

        testRunner("Services - Permissions alert buttons run their actions") {
            let (pm, log) = makePermissionsManager()
            pm.screenRecordingOverride = false
            pm.accessibilityOverride = true
            log.response = 0
            pm.presentPermissionsAlert(for: "Capture")
            assert(log.alerts.count == 1, "Alert shown")
            assert(log.alerts[0].buttons.map(\.title) == ["Open System Settings", "Relaunch Shots", "Open Preferences...", "Cancel"],
                   "Relaunch offered while Screen Recording is missing")
            assert(log.alerts[0].messageText == "Permissions Required" && log.alerts[0].alertStyle == .warning, "Alert header")
            assert(log.entries == ["request-screen", "open:Privacy_ScreenCapture"], "First button opens System Settings")

            log.entries = []
            log.response = 99
            pm.presentPermissionsAlert(for: "Capture")
            assert(log.entries.isEmpty, "Unknown response runs nothing")

            // Re-entrant presentation while the alert is up is ignored
            log.response = 3
            log.onRun = { pm.presentPermissionsAlert(for: "Again") }
            pm.presentPermissionsAlert(for: "Capture")
            assert(log.alerts.count == 3, "Nested presentation suppressed (got \(log.alerts.count))")
        }

        testRunner("Services - Permissions alert text") {
            let both = PermissionsManager.permissionsAlertText(toolName: "Ruler", screenRecordingGranted: true, accessibilityGranted: true)
            assert(both.contains("To use Ruler") && both.contains("Screen Recording: Granted ✅") && both.contains("Accessibility: Granted ✅"),
                   "Granted statuses")
            assert(!both.contains("Relaunch Shots"), "No relaunch hint when Screen Recording is granted")
            let missing = PermissionsManager.permissionsAlertText(toolName: "OCR", screenRecordingGranted: false, accessibilityGranted: false)
            assert(missing.contains("Screen Recording: Missing ❌") && missing.contains("Accessibility: Missing ❌"), "Missing statuses")
            assert(missing.hasSuffix("click Relaunch Shots."), "Relaunch hint when Screen Recording is missing")
        }

        // MARK: - SaveService

        testRunner("Services - ImageFormat display names") {
            assert(ImageFormat.png.displayName == "PNG" && ImageFormat.jpg.displayName == "JPG", "Display names")
            assert(ImageFormat.jpg.fileExtension == "jpg" && ImageFormat.png.id == "png", "Extensions and ids")
        }

        testRunner("Services - SaveService encoding parameters and output") {
            let png = SaveService.encodingParameters(format: .png, quality: 0.5)
            assert((png.typeIdentifier as String) == "public.png" && png.options == nil, "PNG has no options")

            func quality(_ q: Double) -> Double? {
                let jpg = SaveService.encodingParameters(format: .jpg, quality: q)
                assert((jpg.typeIdentifier as String) == "public.jpeg", "JPEG type")
                return (jpg.options as NSDictionary?)?[kCGImageDestinationLossyCompressionQuality] as? Double
            }
            assert(quality(0.5) == 0.5, "Quality passed through")
            assert(quality(5) == 1.0, "Quality clamped to 1")
            assert(quality(-1) == 0.01, "Quality clamped to 0.01")

            let service = SaveService()
            let image = makeImage(width: 5, height: 3)
            let pngData = service.encodeImage(image, format: .png)
            let jpgData = service.encodeImage(image, format: .jpg, quality: 0.9)
            assert(pngData?.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]), "PNG signature")
            assert(jpgData?.prefix(2) == Data([0xFF, 0xD8]), "JPEG signature")
            assert(service.encodePNG(image: image) != nil, "encodePNG")
        }

        testRunner("Services - SaveService resolves the newest screenshot") {
            let fm = FileManager.default
            let dir = makeTempDirectory()
            defer { try? fm.removeItem(at: dir) }
            let now = Date()
            let older = touch(dir, "shot_older.png", modified: now.addingTimeInterval(-100))
            let newest = touch(dir, "shot_newest.JPG", modified: now.addingTimeInterval(-10))
            _ = touch(dir, "other.png", modified: now)
            _ = touch(dir, "shot_text.txt", modified: now)

            assert(SaveService.isScreenshotFile(URL(fileURLWithPath: "/x/shot_1.jpeg")), "jpeg screenshot")
            assert(!SaveService.isScreenshotFile(URL(fileURLWithPath: "/x/shot_1.gif")), "gif is not a screenshot")
            assert(!SaveService.isScreenshotFile(URL(fileURLWithPath: "/x/img_1.png")), "Prefix required")

            let service = SaveService()
            assert(service.resolveLatestScreenshotURL(directoryURL: dir)?.lastPathComponent == newest.lastPathComponent, "Newest shot_ file")
            assert(service.latestSavedURL?.lastPathComponent == newest.lastPathComponent, "Result remembered")

            // The remembered file wins while it exists, even over a newer file
            let newer = touch(dir, "shot_newer.png", modified: now)
            assert(service.resolveLatestScreenshotURL(directoryURL: dir)?.lastPathComponent == newest.lastPathComponent, "Remembered file")
            try? fm.removeItem(at: service.latestSavedURL!)
            assert(service.resolveLatestScreenshotURL(directoryURL: dir)?.lastPathComponent == newer.lastPathComponent, "Rescan after deletion")

            try? fm.removeItem(at: newer)
            try? fm.removeItem(at: older)
            assert(service.resolveLatestScreenshotURL(directoryURL: dir) == nil, "No screenshots left")
            assert(SaveService.newestScreenshot(in: dir.appendingPathComponent("missing")) == nil, "Missing directory")
        }

        // MARK: - ScreenshotHistoryService

        testRunner("Services - History copies screenshots of every kind to the clipboard") {
            let fm = FileManager.default
            let dir = makeTempDirectory()
            defer { try? fm.removeItem(at: dir) }
            let image = makeImage(width: 7, height: 5)
            let service = ScreenshotHistoryService()
            let saver = SaveService()

            let jpgURL = dir.appendingPathComponent("shot_a.jpg")
            try? saver.encodeImage(image, format: .jpg)?.write(to: jpgURL)
            let decodedJPG = ScreenshotHistoryService.decodeImageFile(jpgURL)
            assert(decodedJPG?.width == 7 && decodedJPG?.height == 5, "ImageIO decodes the JPG")
            assert(service.copyScreenshotToClipboard(fileURL: jpgURL), "JPG copied")

            let pngURL = dir.appendingPathComponent("shot_b.png")
            try? saver.encodePNG(image: image)?.write(to: pngURL)
            assert(service.copyScreenshotToClipboard(fileURL: pngURL), "PNG copied")

            let garbage = dir.appendingPathComponent("shot_c.jpg")
            try? Data("not an image".utf8).write(to: garbage)
            assert(ScreenshotHistoryService.decodeImageFile(garbage) == nil, "Undecodable file")
            assert(ScreenshotHistoryService.decodeViaNSImage(garbage) == nil, "NSImage cannot read it either")
            assert(!service.copyScreenshotToClipboard(fileURL: garbage), "Undecodable file is not copied")
            let viaNSImage = ScreenshotHistoryService.decodeViaNSImage(jpgURL)
            assert(viaNSImage?.width == 7, "NSImage fallback decodes a real image")

            assert(!service.copyScreenshotToClipboard(fileURL: dir.appendingPathComponent("missing.png")), "Missing file")
        }

        // MARK: - StatusBarController

        testRunner("Services - Status bar tooltip") {
            assert(StatusBarController.statusToolTip(hasPermissions: false, showShortcuts: true, areaShortcut: "⌘⇧4")
                   == "Shots — Permissions Required (Screen Recording & Accessibility)", "Permissions tooltip")
            assert(StatusBarController.statusToolTip(hasPermissions: true, showShortcuts: true, areaShortcut: "⌘⇧4")
                   == "Shots — Click for options or press ⌘⇧4", "Shortcut tooltip")
            assert(StatusBarController.statusToolTip(hasPermissions: true, showShortcuts: false, areaShortcut: "⌘⇧4")
                   == "Shots — Click for options", "Shortcuts hidden")
            assert(StatusBarController.statusToolTip(hasPermissions: true, showShortcuts: true, areaShortcut: "None")
                   == "Shots — Click for options", "No area shortcut")
            assert(StatusBarController.templateSymbol("folder")?.isTemplate != false, "Template symbol")
        }

        testRunner("Services - Status bar menu and recent screenshot scans") {
            let controller = StatusBarController()
            defer { NSStatusBar.system.removeStatusItem(controller.currentStatusItem) }
            let menu = controller.currentMenu
            let titles = menu.items.map(\.title)
            assert(titles.contains("Capture Region") && titles.contains("Quit Shots"), "Menu items built")
            assert(menu.items.first?.isHidden == true || menu.items.first?.title.hasPrefix("⚠️") == true, "Permission banner first")
            let quit = menu.items.first { $0.title == "Quit Shots" }
            assert(quit?.keyEquivalent == "q" && quit?.target === controller && quit?.image == nil, "Quit item")
            let prefs = menu.items.first { $0.title == "Preferences & Hotkeys..." }
            assert(prefs?.keyEquivalent == "," && prefs?.keyEquivalentModifierMask == [.command], "Preferences shortcut")

            guard let recentItem = menu.items.first(where: { $0.title.hasPrefix("Recent Screenshots") }),
                  let recentMenu = recentItem.submenu else {
                assertionFailure("Recent Screenshots submenu missing")
                return
            }
            let thumb = NSImage(cgImage: makeImage(width: 4, height: 4), size: NSSize(width: 4, height: 4))
            let items = [
                ScreenshotHistoryItem(fileURL: URL(fileURLWithPath: "/tmp/shot_1.png"), filename: "shot_1.png", modificationDate: Date(), thumbnail: thumb),
                ScreenshotHistoryItem(fileURL: URL(fileURLWithPath: "/tmp/shot_2.png"), filename: "shot_2.png", modificationDate: Date())
            ]

            controller.finishHistoryScan(generation: controller.historyScanGeneration, items: items)
            assert(!controller.isHistoryScanRunning, "Scan finished")
            assert(recentItem.title == "Recent Screenshots (2)", "Count in the title")
            assert(recentMenu.items.map(\.title) == ["shot_1.png", "shot_2.png", "", "Open Screenshots Folder"], "Recent items listed")
            let first = recentMenu.items[0]
            assert(first.image === thumb && first.representedObject as? URL == items[0].fileURL, "Thumbnail and file")
            assert(first.toolTip == "Reveal shot_1.png in Finder or choose action", "Tooltip")
            assert(first.submenu?.items.map(\.title) == ["Open in Impact", "Reveal in Finder", "Copy to Clipboard"], "Action submenu")
            assert(first.submenu?.items.allSatisfy { $0.representedObject as? URL == items[0].fileURL && $0.target === controller } == true,
                   "Actions target the file")
            assert(recentMenu.items[1].image != nil || StatusBarController.templateSymbol("photo") == nil, "Fallback icon")

            // A scan superseded by a newer request does not land
            controller.finishHistoryScan(generation: controller.historyScanGeneration - 1, items: [])
            assert(recentItem.title == "Recent Screenshots (2)", "Stale scan ignored")

            controller.finishHistoryScan(generation: controller.historyScanGeneration, items: [])
            assert(recentItem.title == "Recent Screenshots", "Empty title")
            assert(recentMenu.items.first?.title == "No Recent Screenshots" && recentMenu.items.first?.isEnabled == false, "Empty placeholder")

            // A request that arrived while scanning starts the next scan
            let generation = controller.historyScanGeneration
            controller.historyScanPending = true
            controller.finishHistoryScan(generation: -1, items: [])
            assert(!controller.historyScanPending, "Pending request consumed")
            assert(controller.historyScanGeneration == generation + 1 && controller.isHistoryScanRunning, "Next scan started")
        }
    }

    // MARK: - Helpers

    private final class RecordingPanel: NSPanel {
        var orderOutCount = 0
        override func orderOut(_ sender: Any?) {
            orderOutCount += 1
            super.orderOut(sender)
        }
    }

    private final class PermissionsLog {
        var entries: [String] = []
        var alerts: [NSAlert] = []
        var response = 3
        var onRun: (() -> Void)?
    }

    private static func makePermissionsManager() -> (PermissionsManager, PermissionsLog) {
        let pm = PermissionsManager()
        let log = PermissionsLog()
        pm.systemActions = PermissionsManager.SystemActions(
            requestScreenRecording: { log.entries.append("request-screen") },
            requestAccessibility: { log.entries.append("request-ax") },
            openURL: { log.entries.append("open:" + ($0.absoluteString.components(separatedBy: "?").last ?? "")) },
            runAlert: { alert in
                log.alerts.append(alert)
                log.onRun?()
                let first = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                return NSApplication.ModalResponse(rawValue: first + log.response)
            }
        )
        return (pm, log)
    }

    private static func withIsolatedSettings(_ body: (AppSettings) -> Void) {
        let suite = "com.test.shots.services.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assertionFailure("Failed to allocate test UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        body(AppSettings(defaults: defaults))
    }

    private static func makeTempDirectory() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("shots-services-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private static func touch(_ dir: URL, _ name: String, modified: Date) -> URL {
        let url = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data([0]))
        try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    private static func makeImage(width: Int, height: Int) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }
}
