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
            let pb = makePasteboard()
            defer { pb.releaseGlobally() }

            let jpgURL = dir.appendingPathComponent("shot_a.jpg")
            try? saver.encodeImage(image, format: .jpg)?.write(to: jpgURL)
            let decodedJPG = ScreenshotHistoryService.decodeImageFile(jpgURL)
            assert(decodedJPG?.width == 7 && decodedJPG?.height == 5, "ImageIO decodes the JPG")
            assert(service.copyScreenshotToClipboard(fileURL: jpgURL, to: pb), "JPG copied")
            assert(!ScreenshotHistoryService.copyPNGFile(jpgURL, to: pb), "A JPG is not copied as PNG data")
            let jpgPNG = pb.data(forType: .png).flatMap(LazyImagePasteboard.decodeImage(from:))
            assert(jpgPNG?.width == 7 && jpgPNG?.height == 5, "Decoded JPG offered as PNG on the given pasteboard")

            let pngURL = dir.appendingPathComponent("shot_b.png")
            let pngBytes = saver.encodePNG(image: image)
            try? pngBytes?.write(to: pngURL)
            assert(service.copyScreenshotToClipboard(fileURL: pngURL, to: pb), "PNG copied")
            assert(pb.data(forType: .png) == pngBytes, "PNG file bytes placed as is")
            let tiff = pb.data(forType: .tiff).flatMap(LazyImagePasteboard.decodeImage(from:))
            assert(tiff?.width == 7, "TIFF rendered on demand from the PNG")

            // The decoder path copies any image; an unreadable .png is not taken by the PNG path
            let renamedJPG = dir.appendingPathComponent("shot_d.png")
            try? saver.encodeImage(image, format: .jpg)?.write(to: renamedJPG)
            assert(ScreenshotHistoryService.copyDecodedImage(renamedJPG, to: pb), "Decoder copies any image")
            assert(!ScreenshotHistoryService.copyPNGFile(dir.appendingPathComponent("gone.png"), to: pb), "Unreadable PNG")

            let garbage = dir.appendingPathComponent("shot_c.jpg")
            try? Data("not an image".utf8).write(to: garbage)
            assert(ScreenshotHistoryService.decodeImageFile(garbage) == nil, "Undecodable file")
            assert(ScreenshotHistoryService.decodeViaNSImage(garbage) == nil, "NSImage cannot read it either")
            assert(!service.copyScreenshotToClipboard(fileURL: garbage, to: pb), "Undecodable file is not copied")
            let viaNSImage = ScreenshotHistoryService.decodeViaNSImage(jpgURL)
            assert(viaNSImage?.width == 7, "NSImage fallback decodes a real image")

            assert(!service.copyScreenshotToClipboard(fileURL: dir.appendingPathComponent("missing.png"), to: pb), "Missing file")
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

        testRunner("Services - Status bar icon and recent screenshots title") {
            let asset = NSImage(size: NSSize(width: 4, height: 4))
            let symbol = NSImage(size: NSSize(width: 5, height: 5))
            let fallback = NSImage(size: NSSize(width: 6, height: 6))
            var asked: [String] = []
            let fromAsset = StatusBarController.statusIcon(asset: asset, symbol: { asked.append("symbol"); return symbol }, fallback: { asked.append("fallback"); return fallback })
            assert(fromAsset === asset && asset.isTemplate && asked.isEmpty, "Asset icon wins, nothing else built")
            let fromSymbol = StatusBarController.statusIcon(asset: nil, symbol: { asked.append("symbol"); return symbol }, fallback: { asked.append("fallback"); return fallback })
            assert(fromSymbol === symbol && symbol.isTemplate && asked == ["symbol"], "SF Symbol next")
            asked = []
            let fromFallback = StatusBarController.statusIcon(asset: nil, symbol: { asked.append("symbol"); return nil }, fallback: { asked.append("fallback"); return fallback })
            assert(fromFallback === fallback && fallback.isTemplate && asked == ["symbol", "fallback"], "Drawn fallback last")
            let drawn = StatusBarController.createFallbackIcon()
            assert(drawn.size == NSSize(width: 18, height: 18) && drawn.isTemplate, "Fallback icon is an 18 pt template")

            assert(StatusBarController.recentScreenshotsTitle(count: 0) == "Recent Screenshots", "No count when empty")
            assert(StatusBarController.recentScreenshotsTitle(count: 3) == "Recent Screenshots (3)", "Count shown")
        }

        testRunner("Services - Status bar tools are gated by permissions and scheduled") {
            let controller = StatusBarController()
            defer { NSStatusBar.system.removeStatusItem(controller.currentStatusItem) }
            var gated: [String] = []
            var scheduled: [() -> Void] = []
            var granted = false
            controller.ensurePermissions = { gated.append($0); return granted }
            controller.scheduleTool = { scheduled.append($0) }

            var started = 0
            controller.runTool("Probe") { started += 1 }
            assert(gated == ["Probe"] && scheduled.isEmpty, "Blocked tool is not scheduled")
            granted = true
            controller.runTool("Probe") { started += 1 }
            assert(scheduled.count == 1 && started == 0, "Granted tool is scheduled, not started inline")
            scheduled = []
            controller.runTool("Probe") { started += 1 }
            scheduled.forEach { $0() }
            assert(started == 1, "The scheduled closure starts the tool")

            // Every tool item in the menu goes through the gate under its own name (closures are not run)
            gated = []
            scheduled = []
            granted = false
            let toolTitles = ["Capture Region", "Repeat Previous Screenshot", "Capture Fullscreen", "OCR Recognition",
                              "Scrolling Capture", "Screen Ruler", "Color Picker"]
            for title in toolTitles {
                guard let item = controller.currentMenu.items.first(where: { $0.title == title }), let action = item.action else {
                    assertionFailure("Menu item \(title) missing")
                    continue
                }
                _ = NSApp.sendAction(action, to: item.target, from: item)
            }
            assert(gated == ["Capture Region", "Repeat Screenshot", "Capture Fullscreen", "OCR Recognition",
                             "Scrolling Capture", "Screen Ruler", "Color Picker"], "Tool names (got \(gated))")
            assert(scheduled.isEmpty, "Nothing scheduled while permissions are missing")
            granted = true
            controller.colorPickerAction()
            assert(scheduled.count == 1, "Granted menu tool scheduled")
        }

        testRunner("Services - Status bar opens a recent screenshot in Impact") {
            let controller = StatusBarController()
            defer { NSStatusBar.system.removeStatusItem(controller.currentStatusItem) }
            var opened: [URL] = []
            controller.openInImpact = { opened.append($0) }
            let item = NSMenuItem(title: "Open in Impact", action: nil, keyEquivalent: "")
            controller.openRecentInImpactAction(item)
            assert(opened.isEmpty, "No file, nothing opened")
            let file = URL(fileURLWithPath: "/tmp/shot_x.png")
            item.representedObject = file
            controller.openRecentInImpactAction(item)
            assert(opened == [file], "The item's file is opened")
        }

        testRunner("Services - Status bar refreshes on settings changes from any thread") {
            let controller = StatusBarController()
            defer { NSStatusBar.system.removeStatusItem(controller.currentStatusItem) }
            guard let region = controller.currentMenu.items.first(where: { $0.title == "Capture Region" }) else {
                assertionFailure("Capture Region item missing")
                return
            }
            region.title = "stale"
            controller.settingsDidChange()
            assert(region.title == "Capture Region", "Main-thread change applied at once")

            region.title = "stale"
            let done = DispatchSemaphore(value: 0)
            let thread = Thread {
                controller.settingsDidChange()
                done.signal()
            }
            thread.start()
            done.wait()
            assert(region.title == "stale", "Background change is not applied off the main thread")
            let deadline = Date().addingTimeInterval(1.0)
            while region.title == "stale" && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            assert(region.title == "Capture Region", "Background change applied on the main thread")
        }

        // MARK: - ScreenshotHistoryService helpers

        testRunner("Services - History items compare by file and name") {
            let date = Date()
            let a = ScreenshotHistoryItem(fileURL: URL(fileURLWithPath: "/tmp/x/../shot_1.png"), filename: "shot_1.png", modificationDate: date)
            let b = ScreenshotHistoryItem(fileURL: URL(fileURLWithPath: "/tmp/shot_1.png"), filename: "shot_1.png", modificationDate: date.addingTimeInterval(5))
            let otherName = ScreenshotHistoryItem(fileURL: URL(fileURLWithPath: "/tmp/shot_1.png"), filename: "renamed.png", modificationDate: date)
            let otherFile = ScreenshotHistoryItem(fileURL: URL(fileURLWithPath: "/tmp/shot_2.png"), filename: "shot_1.png", modificationDate: date)
            assert(a == b, "Standardized file URL and name match; date ignored")
            assert(b != otherName, "Different name")
            assert(b != otherFile, "Different file")
        }

        testRunner("Services - History scans, filters and thumbnails screenshots") {
            let fm = FileManager.default
            let dir = makeTempDirectory()
            defer { try? fm.removeItem(at: dir) }
            let now = Date()
            let image = makeImage(width: 40, height: 20)
            let pngURL = dir.appendingPathComponent("shot_new.png")
            try? SaveService().encodePNG(image: image)?.write(to: pngURL)
            try? fm.setAttributes([.modificationDate: now], ofItemAtPath: pngURL.path)
            let jpeg = touch(dir, "shot_old.JPEG", modified: now.addingTimeInterval(-60))
            _ = touch(dir, "shot_note.txt", modified: now)
            _ = touch(dir, "img_1.png", modified: now)

            let entries = ScreenshotHistoryService.screenshotEntries(in: dir).sorted { $0.modDate > $1.modDate }
            assert(entries.map { $0.url.lastPathComponent } == ["shot_new.png", "shot_old.JPEG"], "Only shot_ images (got \(entries.map { $0.url.lastPathComponent }))")
            assert(abs(entries[1].modDate.timeIntervalSince(now.addingTimeInterval(-60))) < 1, "Modification date read")
            assert(ScreenshotHistoryService.screenshotEntries(in: dir.appendingPathComponent("missing")).isEmpty, "Unreadable folder")
            assert(ScreenshotHistoryService.screenshotEntry(URL(fileURLWithPath: "/x/shot_1.gif")) == nil, "Other extension")
            let ghost = ScreenshotHistoryService.screenshotEntry(dir.appendingPathComponent("shot_ghost.png"))
            assert(ghost?.modDate == Date.distantPast, "Unknown date sorts last")
            let fallback = Date(timeIntervalSince1970: 42)
            assert(ScreenshotHistoryService.modificationDate(of: dir.appendingPathComponent("nope"), fallback: fallback) == fallback, "Fallback date")

            let service = ScreenshotHistoryService()
            let items = service.fetchRecentScreenshots(limit: 1, directoryURL: dir)
            assert(items.map(\.filename) == ["shot_new.png"] && service.recentItems == items, "Newest first, limited")
            assert(items.first?.thumbnail?.size == NSSize(width: 36, height: 36), "Thumbnail generated")
            assert(service.fetchRecentScreenshots(directoryURL: dir.appendingPathComponent("missing")).isEmpty && service.recentItems.isEmpty,
                   "Unreadable folder clears the list")

            let thumb = service.generateThumbnail(for: pngURL, maxPixelSize: 16)
            assert(thumb?.size == NSSize(width: 16, height: 16), "Thumbnail at the requested size")
            assert(service.generateThumbnail(for: pngURL, maxPixelSize: 30) === thumb, "Cached thumbnail reused")
            let fresh = ScreenshotHistoryService.makeThumbnail(for: pngURL, maxPixelSize: 16)
            assert(fresh?.size == NSSize(width: 16, height: 16), "Thumbnail size")
            assert(service.generateThumbnail(for: jpeg) == nil, "Undecodable file has no thumbnail")
            assert(service.generateThumbnail(for: dir.appendingPathComponent("missing.png")) == nil, "Missing file has no thumbnail")
        }

        // MARK: - SaveService reveal

        testRunner("Services - SaveService reveals the latest screenshot") {
            let fm = FileManager.default
            let dir = makeTempDirectory()
            defer { try? fm.removeItem(at: dir) }
            let service = SaveService()
            var revealed: [[URL]] = []
            assert(!service.revealLatestScreenshot(directoryURL: dir) { revealed.append($0) }, "Nothing to reveal")
            assert(revealed.isEmpty, "Reveal not called")
            let shot = touch(dir, "shot_1.png", modified: Date())
            assert(service.revealLatestScreenshot(directoryURL: dir) { revealed.append($0) }, "Revealed")
            assert(revealed.map { $0.map(\.lastPathComponent) } == [[shot.lastPathComponent]], "The newest file is selected")
        }

        // MARK: - AppConfig & AppDelegate

        testRunner("Services - AppConfig copyright") {
            let copyright = AppConfig.copyright
            if let bundled = Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String {
                assert(copyright == bundled, "Bundled copyright")
            } else {
                let year = Calendar.current.component(.year, from: Date())
                assert(copyright == "Copyright © \(year). All rights reserved.", "Fallback copyright (got \(copyright))")
            }
        }

        testRunner("Services - AppDelegate schedules opening the --impact argument") {
            var scheduled: [() -> Void] = []
            var opened: [URL] = []
            AppDelegate.openImpactArgument(in: ["Shots"], schedule: { scheduled.append($0) }, open: { opened.append($0) })
            assert(scheduled.isEmpty, "No argument, nothing scheduled")
            AppDelegate.openImpactArgument(in: ["Shots", "--impact", "/tmp/a.png"], schedule: { scheduled.append($0) }, open: { opened.append($0) })
            assert(scheduled.count == 1 && opened.isEmpty, "Opening is deferred")
            scheduled.forEach { $0() }
            assert(opened == [URL(fileURLWithPath: "/tmp/a.png")], "The argument file is opened")
        }

        // MARK: - ImpactLauncher hand-off

        testRunner("Services - ImpactLauncher hands off a fresh capture and opens it") {
            let fm = FileManager.default
            let dir = makeTempDirectory()
            defer { try? fm.removeItem(at: dir) }
            let stale = touch(dir, "capture_old.png", modified: Date().addingTimeInterval(-7200))
            var delivered: [URL] = []
            ImpactLauncher.prepareHandOff(makeImage(width: 3, height: 2), in: dir) { delivered.append($0) }
            assert(!fm.fileExists(atPath: stale.path), "Stale hand-off purged")
            assert(delivered.count == 1 && delivered[0].lastPathComponent.hasPrefix("capture_"), "New hand-off delivered")
            let written = delivered.first.flatMap { try? Data(contentsOf: $0) }.flatMap(LazyImagePasteboard.decodeImage(from:))
            assert(written?.width == 3 && written?.height == 2, "Hand-off holds the image")

            delivered = []
            ImpactLauncher.prepareHandOff(makeImage(width: 3, height: 2), in: dir.appendingPathComponent("missing")) { delivered.append($0) }
            assert(delivered.isEmpty, "Failed write delivers nothing")

            var calls: [String] = []
            let file = URL(fileURLWithPath: "/tmp/capture.png")
            let app = URL(fileURLWithPath: "/Applications/Impact.app")
            ImpactLauncher.open(file, impactAppURL: app, openWithApp: { calls.append("app:\($0.lastPathComponent)>\($1.lastPathComponent)") },
                                openDefault: { calls.append("default:\($0.lastPathComponent)") })
            ImpactLauncher.open(file, impactAppURL: nil, openWithApp: { calls.append("app:\($0.lastPathComponent)>\($1.lastPathComponent)") },
                                openDefault: { calls.append("default:\($0.lastPathComponent)") })
            assert(calls == ["app:capture.png>Impact.app", "default:capture.png"], "Impact when found, default app otherwise (got \(calls))")
        }

        // MARK: - LaunchAtLoginService backends

        testRunner("Services - LaunchAtLogin picks the modern or legacy backend") {
            struct Failure: Error {}
            var calls: [String] = []
            let legacy: (Bool) -> Bool = { calls.append("legacy:\($0)"); return false }
            let viaLegacy = try LaunchAtLoginService.performLoginItemChange(true, modern: nil, legacy: legacy)
            assert(!viaLegacy && calls == ["legacy:true"], "Legacy result returned")
            calls = []
            let viaModern = try LaunchAtLoginService.performLoginItemChange(false, modern: { calls.append("modern:\($0)") }, legacy: legacy)
            assert(viaModern && calls == ["modern:false"], "Modern backend succeeds without the legacy call")
            var threw = false
            do {
                _ = try LaunchAtLoginService.performLoginItemChange(true, modern: { _ in throw Failure() }, legacy: legacy)
            } catch {
                threw = error is Failure
            }
            assert(threw, "Modern errors propagate")

            var set: [String] = []
            assert(LaunchAtLoginService.legacySetLaunchAtLogin(true, bundleID: nil) { id, _ in set.append(id); return false }, "No bundle ID succeeds trivially")
            assert(set.isEmpty, "Nothing registered without a bundle ID")
            assert(!LaunchAtLoginService.legacySetLaunchAtLogin(true, bundleID: "com.x") { set.append("\($0):\($1)"); return false }, "System result returned")
            assert(set == ["com.x:true"], "Bundle ID and state passed on")

            // Only builds the backend / reads the status; nothing is registered
            if #available(macOS 13.0, *) {
                assert(LaunchAtLoginService.modernLoginItemBackend != nil, "SMAppService backend available")
                assert(LaunchAtLoginService.querySystemStatus() != nil, "Status API available")
            } else {
                assert(LaunchAtLoginService.modernLoginItemBackend == nil, "No SMAppService before macOS 13")
                assert(LaunchAtLoginService.querySystemStatus() == nil, "No status API before macOS 13")
            }
        }

        // MARK: - LazyImagePasteboard provider

        testRunner("Services - LazyImagePasteboard renders promised data on request") {
            let image = makeImage(width: 9, height: 3)
            var renders = 0
            let lazy = LazyImagePasteboard(makeImage: { renders += 1; return image }, pngData: nil)
            let tiff = lazy.data(for: .tiff)
            assert(tiff.flatMap(LazyImagePasteboard.decodeImage(from:))?.width == 9, "TIFF rendered")
            let png = lazy.data(for: .png)
            assert(png?.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]) && renders == 2, "PNG rendered")
            assert(lazy.data(for: .png) == png && renders == 2, "PNG kept for later requests")

            let given = Data([1, 2, 3])
            let encoded = LazyImagePasteboard(makeImage: { renders += 1; return nil }, pngData: given)
            assert(encoded.data(for: .png) == given && renders == 2, "Given PNG returned as is")
            assert(encoded.data(for: .tiff) == nil && renders == 3, "No image, no TIFF")
            let empty = LazyImagePasteboard(makeImage: { nil }, pngData: nil)
            assert(empty.data(for: .png) == nil, "No image, no PNG")

            let pb = makePasteboard()
            defer { pb.releaseGlobally() }
            SaveService().copyToPasteboard(image: image, pasteboard: pb)
            assert(pb.data(forType: .png).flatMap(LazyImagePasteboard.decodeImage(from:))?.height == 3, "SaveService writes to the given pasteboard")
            LazyImagePasteboard.write(image: image, pngData: png, to: pb)
            assert(pb.data(forType: .png) == png, "Encoded PNG placed as is")
        }

        // MARK: - OCRNotificationController screen choice

        testRunner("Services - OCR toast picks the screen under the mouse") {
            let screens = NSScreen.screens
            let far = NSPoint(x: -1_000_000, y: -1_000_000)
            assert(OCRNotificationController.targetScreen(containing: far, in: [], main: nil) == nil, "No screens")
            if let screen = screens.first {
                let center = NSPoint(x: screen.frame.midX, y: screen.frame.midY)
                assert(OCRNotificationController.targetScreen(containing: center, in: [screen], main: nil) === screen, "Screen under the point")
                assert(OCRNotificationController.targetScreen(containing: far, in: [], main: screen) === screen, "Main screen next")
                assert(OCRNotificationController.targetScreen(containing: far, in: [screen], main: nil) === screen, "First screen last")
                assert(screens.contains { $0 === OCRNotificationController().findTargetScreen() }, "A real screen is chosen")
            }
        }

        // MARK: - PermissionsManager relaunch

        testRunner("Services - Permissions relaunch helper quits only once started") {
            let helper = PermissionsManager.makeRelaunchHelper(bundlePath: "/Applications/Shots.app", pid: 4242)
            assert(helper.executableURL?.path == "/bin/sh", "Shell helper")
            assert(helper.arguments?.count == 3 && helper.arguments?[1].contains("kill -0 4242") == true
                   && helper.arguments?[2] == "/Applications/Shots.app", "Waits for this process, then opens the bundle")

            struct Failure: Error {}
            var events: [String] = []
            PermissionsManager.launchRelaunchHelper(helper, run: { _ in events.append("run") }, terminate: { events.append("terminate") })
            assert(events == ["run", "terminate"], "Started helper, then quit")
            events = []
            PermissionsManager.launchRelaunchHelper(helper, run: { _ in throw Failure() }, terminate: { events.append("terminate") })
            assert(events.isEmpty, "Failed helper keeps Shots running")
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

    private static func makePasteboard() -> NSPasteboard {
        return NSPasteboard(name: NSPasteboard.Name("ShotsServicesTests.\(UUID().uuidString)"))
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
