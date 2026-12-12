import Foundation
import AppKit
import Carbon
import Combine
import SwiftUI

enum PreferencesTests {
    // MARK: - Helpers

    /// Isolated settings backed by a throwaway defaults suite and a save folder inside the temp directory
    private final class SettingsFixture {
        let suiteName = "com.test.shots.preferences.\(UUID().uuidString)"
        let defaults: UserDefaults
        let tempDir: URL
        private(set) var settings: AppSettings!

        init(seed: (UserDefaults) -> Void = { _ in }) {
            defaults = UserDefaults(suiteName: suiteName)!
            tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("ShotsPreferencesTests-\(UUID().uuidString)", isDirectory: true)
            defaults.set(tempDir.appendingPathComponent("saves").path, forKey: AppSettings.Keys.saveDirectoryPath)
            seed(defaults)
            settings = AppSettings(defaults: defaults)
        }

        deinit {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    /// Records calls made by HotKeyManager to its registrar / unregistrar
    private final class RegistrarSpy {
        var registered: [(keyCode: UInt32, modifiers: UInt32, id: UInt32)] = []
        var unregistered: [EventHotKeyRef] = []
        var failingIDs: Set<UInt32> = []

        func register(_ keyCode: UInt32, _ modifiers: UInt32, _ id: EventHotKeyID, _ ref: inout EventHotKeyRef?) -> OSStatus {
            registered.append((keyCode, modifiers, id.id))
            if failingIDs.contains(id.id) {
                return OSStatus(eventHotKeyExistsErr)
            }
            ref = OpaquePointer(bitPattern: Int(id.id))
            return noErr
        }

        func makeManager(settings: AppSettings) -> HotKeyManager {
            HotKeyManager(
                settings: settings,
                registrar: { self.register($0, $1, $2, &$3) },
                unregistrar: { self.unregistered.append($0) },
                attachToSystem: false
            )
        }
    }

    /// Stands in for NSEvent local monitors
    private final class MonitorSpy {
        var handler: ((NSEvent) -> NSEvent?)?
        var added = 0
        var removed = 0
        var suspended = 0
        var resumed = 0

        func makeRecorder(settings: AppSettings) -> ShortcutRecorder {
            ShortcutRecorder(
                settings: settings,
                suspendHotkeys: { self.suspended += 1 },
                resumeHotkeys: { self.resumed += 1 },
                addMonitor: { handler in
                    self.added += 1
                    self.handler = handler
                    return NSObject()
                },
                removeMonitor: { _ in self.removed += 1 }
            )
        }
    }

    private static func keyEvent(_ keyCode: Int, _ flags: NSEvent.ModifierFlags = [], type: NSEvent.EventType = .keyDown) -> NSEvent {
        NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: type == .flagsChanged ? "" : "k", charactersIgnoringModifiers: type == .flagsChanged ? "" : "k",
            isARepeat: false, keyCode: UInt16(keyCode)
        )!
    }

    private static func mouseEvent(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1
        )!
    }

    private static let cmdShift = UInt32(cmdKey | shiftKey)

    private static func slot(_ name: String) -> HotkeySlot {
        AppSettings.hotkeySlots.first { $0.name == name }!
    }

    @MainActor
    static func run(testRunner: (String, () throws -> Void) -> Void) {

        // MARK: - Settings enums

        testRunner("Preferences - Settings enum display values") {
            assert(PostCaptureAction.saveToDisk.displayName == "Save to Disk Only")
            assert(PostCaptureAction.copyToClipboard.displayName == "Copy to Clipboard Only")
            assert(PostCaptureAction.both.displayName == "Save & Copy to Clipboard")
            assert(PostCaptureAction.matching(copyToClipboard: true) == .both)
            assert(PostCaptureAction.matching(copyToClipboard: false) == .saveToDisk)

            assert(ScrollingCaptureSpeed.slow.displayName == "Slow")
            assert(ScrollingCaptureSpeed.normal.displayName == "Normal")
            assert(ScrollingCaptureSpeed.fast.displayName == "Fast")
            assert(ScrollingCaptureSpeed.slow.detailDescription.hasPrefix("Step: 60 px"))
            assert(ScrollingCaptureSpeed.normal.detailDescription.hasPrefix("Step: 90 px"))
            assert(ScrollingCaptureSpeed.fast.detailDescription.hasPrefix("Step: 120 px"))

            let symbols = FullDisplayClickModifier.allCases.map(\.symbol)
            assert(symbols == ["⌥", "⌘", "⌃", "⇧"], "Modifier symbols in declaration order")
            assert(FullDisplayClickModifier.command.cgFlag == .maskCommand)
        }

        // MARK: - AppSettings persistence

        testRunner("Preferences - Settings default when nothing is stored") {
            let fixture = SettingsFixture()
            let settings = fixture.settings!
            assert(settings.globalHotkeysEnabled)
            for slot in AppSettings.hotkeySlots {
                assert(settings[keyPath: slot.keyCode] == slot.defaultKeyCode, "\(slot.name) default key")
                assert(settings[keyPath: slot.modifiers] == cmdShift, "\(slot.name) default modifiers")
                assert(settings.isDefaultShortcut(slot))
            }
            assert(settings.copyToClipboard && settings.postCaptureAction == .both)
            assert(!settings.includeCursor && settings.captureDelaySeconds == 0 && !settings.launchAtLogin)
            assert(settings.imageFormat == .png && settings.jpgQuality == 80)
            assert(settings.scrollingCaptureSpeed == .normal && settings.fullDisplayClickModifier == .option)
            var isDir: ObjCBool = false
            assert(FileManager.default.fileExists(atPath: settings.saveDirectoryPath, isDirectory: &isDir) && isDir.boolValue,
                   "init creates the configured save folder")
        }

        testRunner("Preferences - Settings load stored and corrupt values") {
            let fixture = SettingsFixture { d in
                d.set(false, forKey: AppSettings.Keys.globalHotkeysEnabled)
                d.set(Int(kVK_ANSI_K), forKey: AppSettings.Keys.hotkeyKeyCode)
                d.set(Int(optionKey), forKey: AppSettings.Keys.hotkeyModifiers)
                d.set(70_000, forKey: AppSettings.Keys.fullscreenShortcutKeyCode)      // out of UInt16 range
                d.set(Int(cmdKey) | 0x1_0000, forKey: AppSettings.Keys.fullscreenShortcutModifiers)  // not a modifier bit
                d.set(false, forKey: AppSettings.Keys.copyToClipboard)
                d.set(true, forKey: AppSettings.Keys.includeCursor)
                d.set(5, forKey: AppSettings.Keys.captureDelaySeconds)
                d.set("jpg", forKey: AppSettings.Keys.imageFormat)
                d.set(500, forKey: AppSettings.Keys.jpgQuality)
                d.set(true, forKey: AppSettings.Keys.launchAtLogin)
                d.set("bogus", forKey: AppSettings.Keys.scrollingCaptureSpeed)
                d.set("command", forKey: AppSettings.Keys.fullDisplayClickModifier)
            }
            let s = fixture.settings!
            assert(!s.globalHotkeysEnabled)
            assert(s.hotkeyKeyCode == UInt16(kVK_ANSI_K) && s.hotkeyModifiers == UInt32(optionKey))
            assert(s.fullscreenShortcutKeyCode == UInt16(kVK_ANSI_2), "Out-of-range key code falls back")
            assert(s.fullscreenShortcutModifiers == cmdShift, "Invalid modifier bits fall back")
            assert(!s.copyToClipboard && s.postCaptureAction == .saveToDisk)
            assert(s.includeCursor && s.captureDelaySeconds == 5 && s.launchAtLogin)
            assert(s.imageFormat == .jpg && s.jpgQuality == 100, "Quality is clamped to 100")
            assert(s.scrollingCaptureSpeed == .normal, "Unknown speed falls back")
            assert(s.fullDisplayClickModifier == .command)
            assert(s.captureSnapshot.jpgQuality == 100 && s.captureSnapshot.imageFormat == .jpg && !s.captureSnapshot.copyToClipboard)
        }

        testRunner("Preferences - Stored value decoders") {
            let suite = "com.test.shots.decoders.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }

            assert(AppSettings.keyCodeSetting(d, key: "k", fallback: 7) == 7)
            d.set(0, forKey: "k")
            assert(AppSettings.keyCodeSetting(d, key: "k", fallback: 7) == 0, "A stored 0 (kVK_ANSI_A) is kept")
            assert(AppSettings.modifiersSetting(d, key: "m", fallback: 9) == 9)
            d.set(Int(shiftKey), forKey: "m")
            assert(AppSettings.modifiersSetting(d, key: "m", fallback: 9) == UInt32(shiftKey))

            d.set("yes", forKey: "b")
            assert(AppSettings.storedBool(d, key: "b", fallback: true), "Wrong type falls back")
            assert(AppSettings.storedInt(d, key: "missing", fallback: 3) == 3)
            d.set("fast", forKey: "e")
            assert(AppSettings.storedEnum(d, key: "e", fallback: ScrollingCaptureSpeed.slow) == .fast)
            assert(AppSettings.storedEnum(d, key: "missing", fallback: ScrollingCaptureSpeed.slow) == .slow)

            assert(AppSettings.storedJPGQuality(d) == 80)
            d.set(0, forKey: AppSettings.Keys.jpgQuality)
            assert(AppSettings.storedJPGQuality(d) == 1, "Quality is clamped to 1")
            d.set(55, forKey: AppSettings.Keys.jpgQuality)
            assert(AppSettings.storedJPGQuality(d) == 55)

            let defaultPath = AppSettings.defaultSaveLocation()
            assert(!defaultPath.isEmpty)
            assert(AppSettings.storedSaveDirectoryPath(d) == defaultPath)
            d.set("", forKey: AppSettings.Keys.saveDirectoryPath)
            assert(AppSettings.storedSaveDirectoryPath(d) == defaultPath, "Empty path uses the default")
            d.set("/tmp/x", forKey: AppSettings.Keys.saveDirectoryPath)
            assert(AppSettings.storedSaveDirectoryPath(d) == "/tmp/x")
        }

        testRunner("Preferences - Default save location path helpers") {
            assert(AppSettings.expandedNonBlankPath(nil) == nil)
            assert(AppSettings.expandedNonBlankPath("  \n") == nil)
            assert(AppSettings.expandedNonBlankPath("/a/b") == "/a/b")
            let home = NSHomeDirectory()
            assert(AppSettings.expandedNonBlankPath("~/Shots") == home + "/Shots")
            assert(AppSettings.picturesShotsPath().hasSuffix("/shots"))
        }

        testRunner("Preferences - Usable save directory and fallback") {
            let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("ShotsUsableDir-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: base) }
            let fallbackPath = base.appendingPathComponent("fallback").path

            let missing = base.appendingPathComponent("a/b", isDirectory: true)
            let created = AppSettings.usableDirectory(missing, fallbackPath: fallbackPath)
            assert(created.url == missing && !created.isFallback)
            assert(FileManager.default.fileExists(atPath: missing.path), "Missing folder is created")

            let existing = AppSettings.usableDirectory(missing, fallbackPath: fallbackPath)
            assert(existing.url == missing && !existing.isFallback)

            // A regular file where the folder should be cannot be turned into a directory
            let blocker = base.appendingPathComponent("file")
            FileManager.default.createFile(atPath: blocker.path, contents: Data([1]))
            let blocked = AppSettings.usableDirectory(blocker.appendingPathComponent("sub", isDirectory: true), fallbackPath: fallbackPath)
            assert(blocked.isFallback && blocked.url.path == fallbackPath)
            var isDir: ObjCBool = false
            assert(FileManager.default.fileExists(atPath: fallbackPath, isDirectory: &isDir) && isDir.boolValue,
                   "Fallback folder is created")
        }

        testRunner("Preferences - Resolved save directory is cached per path") {
            let fixture = SettingsFixture()
            let settings = fixture.settings!
            let folder = fixture.tempDir.appendingPathComponent("other", isDirectory: true)
            settings.saveDirectoryPath = folder.path
            let first = settings.resolvedSaveDirectoryURL
            assert(first.path == folder.path && FileManager.default.fileExists(atPath: folder.path))

            try? FileManager.default.removeItem(at: folder)
            let second = settings.resolvedSaveDirectoryURL
            assert(second == first && !FileManager.default.fileExists(atPath: folder.path), "Cached URL is reused")

            settings.saveDirectoryPath = folder.path + "2"
            assert(settings.resolvedSaveDirectoryURL.path == folder.path + "2", "Changing the path drops the cache")
        }

        // MARK: - Hotkey slots

        testRunner("Preferences - Hotkey slot table") {
            let slots = AppSettings.hotkeySlots
            assert(slots.map(\.id) == [1, 2, 3, 4, 5, 6, 7])
            assert(slots.map(\.name) == ["Area", "Fullscreen", "Repeat", "OCR", "Scrolling", "Ruler", "Color Picker"])
            let defaults = slots.map { Int($0.defaultKeyCode) }
            assert(defaults == [kVK_ANSI_4, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_R, kVK_ANSI_5, kVK_ANSI_M, kVK_ANSI_C])
        }

        testRunner("Preferences - Set, clear and reset a single shortcut") {
            let fixture = SettingsFixture()
            let settings = fixture.settings!
            let ocr = slot("OCR")
            final class Counter: NSObject {
                var count = 0
                @objc func hit(_ note: Notification) { count += 1 }
            }
            let counter = Counter()
            NotificationCenter.default.addObserver(counter, selector: #selector(Counter.hit(_:)),
                                                   name: AppSettings.hotkeyDidChangeNotification, object: settings)
            defer { NotificationCenter.default.removeObserver(counter) }
            var notifications: Int { counter.count }

            settings.setShortcut(ocr, keyCode: UInt16(kVK_ANSI_O), modifiers: UInt32(controlKey))
            assert(settings.ocrShortcutKeyCode == UInt16(kVK_ANSI_O) && settings.ocrShortcutModifiers == UInt32(controlKey))
            assert(notifications == 1, "Key and modifiers change as one batch")
            assert(settings.shortcutDisplayString(ocr) == "⌃O")
            assert(settings.isShortcutAssigned(ocr) && !settings.isDefaultShortcut(ocr))

            settings.clearShortcut(ocr)
            assert(settings.ocrShortcutKeyCode == KeyCodes.noKey && settings.ocrShortcutModifiers == 0)
            assert(!settings.isShortcutAssigned(ocr) && settings.shortcutDisplayString(ocr) == "None")

            settings.resetShortcut(ocr)
            assert(settings.isDefaultShortcut(ocr) && settings.ocrShortcutDisplayString == "⇧⌘R")
            assert(notifications == 3)
        }

        testRunner("Preferences - Conflict message visibility and registration result") {
            let fixture = SettingsFixture()
            let settings = fixture.settings!
            assert(settings.visibleHotkeyErrorMessage == nil)
            settings.setShortcut(slot("Ruler"), keyCode: UInt16(kVK_ANSI_4), modifiers: cmdShift)
            assert(settings.isHotkeyConflict)
            assert(settings.visibleHotkeyErrorMessage == "Shortcut conflict between Area and Ruler.")
            settings.hotkeyErrorMessage = "stale"
            settings.isHotkeyConflict = false
            assert(settings.visibleHotkeyErrorMessage == nil, "A message without a conflict is hidden")

            settings.recordHotkeyRegistration(succeeded: false)
            assert(settings.isHotkeyConflict && settings.hotkeyErrorMessage?.contains("unavailable") == true)
            settings.recordHotkeyRegistration(succeeded: true)
            assert(!settings.isHotkeyConflict && settings.hotkeyErrorMessage == nil)
        }

        // MARK: - HotKeyManager

        testRunner("Preferences - HotKeyManager registers every assigned shortcut") {
            let fixture = SettingsFixture()
            let settings = fixture.settings!
            let spy = RegistrarSpy()
            let manager = spy.makeManager(settings: settings)
            assert(spy.registered.map(\.id) == [1, 2, 3, 4, 5, 6, 7], "init registers all shortcuts")
            assert(spy.registered[3].keyCode == UInt32(kVK_ANSI_R) && spy.registered[3].modifiers == cmdShift)
            assert(manager.registeredHotKeyIDs == Set(1...7))
            assert(!settings.isHotkeyConflict)

            settings.clearShortcut(slot("Fullscreen"))
            spy.registered.removeAll()
            assert(manager.registerCurrentHotkey())
            assert(spy.unregistered.count == 7, "Re-registering first releases every previous hotkey")
            assert(spy.registered.map(\.id) == [1, 3, 4, 5, 6, 7], "Cleared shortcuts are skipped")
            assert(manager.registeredHotKeyIDs == [1, 3, 4, 5, 6, 7])

            spy.unregistered.removeAll()
            manager.unregisterHotkey()
            assert(spy.unregistered.count == 6 && manager.registeredHotKeyIDs.isEmpty)
            manager.unregisterHotkey()
            assert(spy.unregistered.count == 6, "Unregistering twice releases nothing more")
        }

        testRunner("Preferences - HotKeyManager reports failures, conflicts and disabled hotkeys") {
            let fixture = SettingsFixture()
            let settings = fixture.settings!
            let spy = RegistrarSpy()
            spy.failingIDs = [3]
            let manager = spy.makeManager(settings: settings)
            spy.registered.removeAll()
            assert(!manager.registerCurrentHotkey())
            assert(spy.registered.count == 7, "A failure does not stop the remaining registrations")
            assert(!manager.registeredHotKeyIDs.contains(3) && manager.registeredHotKeyIDs.count == 6)
            assert(settings.isHotkeyConflict && settings.hotkeyErrorMessage?.contains("unavailable") == true)

            spy.failingIDs = []
            settings.performHotkeyBatchUpdate {
                settings.repeatShortcutKeyCode = UInt16(kVK_ANSI_4)
            }
            spy.registered.removeAll()
            assert(!manager.registerCurrentHotkey())
            assert(spy.registered.isEmpty, "Conflicting shortcuts are not registered at all")
            assert(settings.hotkeyErrorMessage == "Shortcut conflict between Area and Repeat.")

            settings.globalHotkeysEnabled = false
            assert(manager.registerCurrentHotkey())
            assert(spy.registered.isEmpty && manager.registeredHotKeyIDs.isEmpty)
            assert(!settings.isHotkeyConflict && settings.hotkeyErrorMessage == nil)
        }

        testRunner("Preferences - HotKeyManager maps hotkey IDs to callbacks") {
            let fixture = SettingsFixture()
            let manager = RegistrarSpy().makeManager(settings: fixture.settings)
            var fired: [String] = []
            manager.onTrigger = { fired.append("generic") }
            assert(manager.trigger(for: 1) != nil, "Area falls back to onTrigger")
            manager.trigger(for: 1)?()
            manager.trigger(for: 99)?()
            assert(fired == ["generic", "generic"])
            assert(manager.trigger(for: 2) == nil, "Unset callbacks do nothing")

            manager.onAreaCaptureTrigger = { fired.append("area") }
            manager.onFullscreenCaptureTrigger = { fired.append("fullscreen") }
            manager.onRepeatCaptureTrigger = { fired.append("repeat") }
            manager.onOCRCaptureTrigger = { fired.append("ocr") }
            manager.onScrollingCaptureTrigger = { fired.append("scrolling") }
            manager.onRulerTrigger = { fired.append("ruler") }
            manager.onColorPickerTrigger = { fired.append("picker") }
            fired.removeAll()
            for id: UInt32 in 1...7 {
                manager.trigger(for: id)?()
            }
            assert(fired == ["area", "fullscreen", "repeat", "ocr", "scrolling", "ruler", "picker"])
        }

        testRunner("Preferences - HotKeyManager Carbon event handler") {
            let fixture = SettingsFixture()
            let manager = RegistrarSpy().makeManager(settings: fixture.settings)
            var fired: [String] = []
            manager.onOCRCaptureTrigger = { fired.append("ocr") }
            manager.onAreaCaptureTrigger = { fired.append("area") }
            let userData = Unmanaged.passUnretained(manager).toOpaque()

            assert(HotKeyManager.handleCarbonEvent(nil, userData: userData) == noErr)

            var event: EventRef?
            let created = CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, EventAttributes(kEventAttributeNone), &event)
            assert(created == noErr && event != nil)
            defer { ReleaseEvent(event) }
            assert(HotKeyManager.handleCarbonEvent(event, userData: nil) == noErr)

            // No hotkey ID parameter: the error is returned and nothing fires (it must not default to Area)
            assert(HotKeyManager.handleCarbonEvent(event, userData: userData) != noErr)

            var hotKeyID = EventHotKeyID(signature: 0x5343524E, id: 4)
            let set = SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        MemoryLayout<EventHotKeyID>.size, &hotKeyID)
            assert(set == noErr)
            assert(HotKeyManager.handleCarbonEvent(event, userData: userData) == noErr)
            assert(fired.isEmpty, "Callbacks run asynchronously on the main queue")
            let firedDeadline = Date().addingTimeInterval(2)
            while fired.isEmpty && Date() < firedDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
            assert(fired == ["ocr"])
        }

        // MARK: - KeyCodes

        testRunner("Preferences - KeyCodes symbols, names and menu equivalents") {
            assert(KeyCodes.modifierSymbols(cocoaFlags: [.command, .shift, .option, .control]) == "⌃⌥⇧⌘")
            assert(KeyCodes.modifierSymbols(cocoaFlags: [.option]) == "⌥")
            assert(KeyCodes.modifierSymbols(cocoaFlags: []) == "")
            assert(KeyCodes.modifierSymbols(carbonMods: UInt32(controlKey | optionKey)) == "⌃⌥")

            assert(KeyCodes.keyName(for: UInt16(kVK_ANSI_Keypad5)) == "Num 5")
            assert(KeyCodes.keyName(for: UInt16(kVK_LeftArrow)) == "←")
            assert(KeyCodes.keyName(for: UInt16(kVK_F20)) == "F20")
            assert(KeyCodes.keyName(for: 200) == "Key(200)")
            for code: UInt16 in 0...127 {
                assert(!KeyCodes.keyName(for: code).isEmpty)
            }

            assert(KeyCodes.keyEquivalent(for: UInt16(kVK_ANSI_Q)) == "q")
            assert(KeyCodes.keyEquivalent(for: UInt16(kVK_Return)) == "\r")
            assert(KeyCodes.keyEquivalent(for: UInt16(kVK_Escape)) == "\u{1b}")
            assert(KeyCodes.keyEquivalent(for: UInt16(kVK_F3)).unicodeScalars.first?.value == UInt32(NSF3FunctionKey))
            assert(KeyCodes.keyEquivalent(for: UInt16(kVK_Home)) == "", "Unsupported keys have no equivalent")
            var mapped = 0
            for code: UInt16 in 0...127 where !KeyCodes.keyEquivalent(for: code).isEmpty {
                mapped += 1
            }
            assert(mapped == 26 + 10 + 11 + 6 + 12, "Letters, digits, symbols, control keys and F1-F12")
        }

        // MARK: - Shortcut recorder

        testRunner("Preferences - Recorder key classification") {
            let mods = cmdShift
            assert(ShortcutRecorder.keyAction(keyCode: UInt16(kVK_Escape), carbonMods: mods) == .cancel)
            assert(ShortcutRecorder.keyAction(keyCode: UInt16(kVK_Delete), carbonMods: 0) == .clear)
            assert(ShortcutRecorder.keyAction(keyCode: UInt16(kVK_ForwardDelete), carbonMods: 0) == .clear)
            assert(ShortcutRecorder.keyAction(keyCode: UInt16(kVK_ANSI_K), carbonMods: 0) == .ignore, "A plain letter needs a modifier")
            assert(ShortcutRecorder.keyAction(keyCode: UInt16(kVK_LeftArrow), carbonMods: 0) == .ignore)
            assert(ShortcutRecorder.keyAction(keyCode: UInt16(kVK_F5), carbonMods: 0) == .record(keyCode: UInt16(kVK_F5), modifiers: 0))
            assert(ShortcutRecorder.keyAction(keyCode: UInt16(kVK_ANSI_K), carbonMods: mods) == .record(keyCode: UInt16(kVK_ANSI_K), modifiers: mods))

            assert(ShortcutRecorder.action(for: mouseEvent(.leftMouseDown)) == .passThrough)
            assert(ShortcutRecorder.action(for: mouseEvent(.rightMouseDown)) == .passThrough)
            assert(ShortcutRecorder.action(for: keyEvent(kVK_Shift, [.shift], type: .flagsChanged)) == .ignore)
            assert(ShortcutRecorder.action(for: keyEvent(kVK_ANSI_K, [.command])) == .record(keyCode: UInt16(kVK_ANSI_K), modifiers: UInt32(cmdKey)))
        }

        testRunner("Preferences - Recorder start, toggle and stop") {
            let fixture = SettingsFixture()
            let spy = MonitorSpy()
            let recorder = spy.makeRecorder(settings: fixture.settings)

            recorder.stop()
            assert(spy.resumed == 0, "Stopping while idle does not re-register hotkeys")

            recorder.toggle(.ocr)
            assert(recorder.target == .ocr && recorder.isRecording)
            assert(spy.suspended == 1 && spy.added == 1, "Hotkeys are suspended while recording")

            recorder.toggle(.ruler)
            assert(recorder.target == .ruler && spy.removed == 1 && spy.resumed == 1 && spy.added == 2,
                   "Switching rows stops the previous recording")

            recorder.toggle(.ruler)
            assert(recorder.target == nil && !recorder.isRecording)
            assert(spy.removed == 2 && spy.resumed == 2)
        }

        testRunner("Preferences - Recorder records, clears and cancels from events") {
            let fixture = SettingsFixture()
            let settings = fixture.settings!
            let spy = MonitorSpy()
            let recorder = spy.makeRecorder(settings: settings)

            recorder.start(.scrolling)
            assert(spy.handler?(keyEvent(kVK_ANSI_K)) == nil, "A plain letter is swallowed")
            assert(spy.handler?(keyEvent(kVK_Shift, [.shift], type: .flagsChanged)) == nil)
            assert(recorder.target == .scrolling, "Ignored keys keep recording")
            assert(spy.handler?(keyEvent(kVK_ANSI_K, [.command, .option])) == nil)
            assert(settings.scrollingShortcutKeyCode == UInt16(kVK_ANSI_K))
            assert(settings.scrollingShortcutModifiers == UInt32(cmdKey | optionKey))
            assert(recorder.target == nil && spy.resumed == 1)

            recorder.start(.scrolling)
            assert(spy.handler?(keyEvent(kVK_Escape)) == nil)
            assert(recorder.target == nil && settings.scrollingShortcutKeyCode == UInt16(kVK_ANSI_K), "Escape changes nothing")

            recorder.start(.scrolling)
            assert(spy.handler?(keyEvent(kVK_Delete)) == nil)
            assert(recorder.target == nil && settings.scrollingShortcutKeyCode == KeyCodes.noKey, "Delete clears the shortcut")

            recorder.start(.colorPicker)
            let click = mouseEvent(.leftMouseDown)
            assert(spy.handler?(click) === click, "A click is delivered and ends recording")
            assert(recorder.target == nil && settings.isDefaultShortcut(slot("Color Picker")))
        }

        testRunner("Preferences - Recorder row and bulk actions") {
            let fixture = SettingsFixture()
            let settings = fixture.settings!
            let spy = MonitorSpy()
            let recorder = spy.makeRecorder(settings: settings)

            recorder.clear(.fullscreen)
            assert(!settings.isShortcutAssigned(slot("Fullscreen")))
            recorder.reset(.fullscreen)
            assert(settings.isDefaultShortcut(slot("Fullscreen")))

            recorder.start(.area)
            recorder.clearAll()
            assert(recorder.target == nil && spy.resumed == 1)
            assert(AppSettings.hotkeySlots.allSatisfy { !settings.isShortcutAssigned($0) })

            settings.globalHotkeysEnabled = false
            recorder.resetAll()
            assert(settings.globalHotkeysEnabled)
            assert(AppSettings.hotkeySlots.allSatisfy { settings.isDefaultShortcut($0) })
            assert(spy.resumed == 1, "Bulk actions while idle do not re-register")
        }

        // MARK: - View models and styling

        testRunner("Preferences - Tabs and shortcut rows") {
            assert(PreferencesView.Tab.allCases.map(\.icon) == ["camera", "gearshape", "keyboard"])
            let targets = PreferencesView.ShortcutTarget.allCases
            assert(targets.map(\.slot.name) == AppSettings.hotkeySlots.map(\.name), "Rows map to slots in order")
            assert(PreferencesView.ShortcutTarget.ocr.icon == "text.viewfinder")
            assert(Set(targets.map(\.icon)).count == targets.count && !targets.map(\.icon).contains("keyboard"),
                   "Every row has its own icon")
        }

        testRunner("Preferences - Permission state refresh") {
            var screen = false
            var ax = true
            let state = PermissionsState(readScreenCapture: { screen }, readAccessibility: { ax })
            assert(!state.screenCaptureGranted && state.accessibilityGranted && !state.allGranted)
            var changes = 0
            let sub = state.objectWillChange.sink { changes += 1 }
            state.refresh()
            assert(changes == 0, "Unchanged permissions publish nothing")
            screen = true
            state.refresh()
            assert(changes == 1 && state.allGranted)
            ax = false
            state.refresh()
            assert(changes == 2 && !state.accessibilityGranted)
            sub.cancel()
        }

        testRunner("Preferences - Folder chooser result") {
            let fixture = SettingsFixture()
            let settings = fixture.settings!
            let original = settings.saveDirectoryPath
            let picked = fixture.tempDir.appendingPathComponent("picked", isDirectory: true)
            PreferencesView.applyChosenFolder(response: .cancel, url: picked, to: settings)
            PreferencesView.applyChosenFolder(response: .OK, url: nil, to: settings)
            assert(settings.saveDirectoryPath == original, "Cancel or no URL changes nothing")
            PreferencesView.applyChosenFolder(response: .OK, url: picked, to: settings)
            assert(settings.saveDirectoryPath == picked.path)
        }

        testRunner("Preferences - Toggle row and card styling") {
            assert(ToggleRowStyle.forState(isOn: true) == .on && ToggleRowStyle.forState(isOn: false) == .off)
            assert(ToggleRowStyle.on.badgeText == "ON" && ToggleRowStyle.off.badgeText == "OFF")
            assert(ToggleRowStyle.on.iconWeight == .semibold && ToggleRowStyle.off.titleWeight == .regular)
            assert(ToggleRowStyle.rowFill(isHovered: false) == .clear && ToggleRowStyle.rowFill(isHovered: true) != .clear)

            assert(PreferencesStyle.permissionsBorderWidth(granted: true) == 0.5)
            assert(PreferencesStyle.permissionsBorderWidth(granted: false) == 1.0)
            assert(PreferencesStyle.permissionsBorderColor(granted: false) == Color.orange.opacity(0.5))
            assert(PreferencesStyle.permissionsBorderColor(granted: true) != Color.orange.opacity(0.5))
            assert(PreferencesStyle.actionOpacity(enabled: true) == 0.75 && PreferencesStyle.actionOpacity(enabled: false) == 0.15)
            assert(PreferencesStyle.shortcutTextColor("None") == .secondary && PreferencesStyle.shortcutTextColor("⌘K") == .primary)
            assert(PreferencesStyle.badgeStroke(isRecording: true) == .accentColor)
            assert(PreferencesStyle.badgeStroke(isRecording: false) != .accentColor)
            assert(PreferencesStyle.badgeBackground(isRecording: true) == Color.accentColor.opacity(0.15))
            assert(PreferencesStyle.badgeBackground(isRecording: false) != Color.accentColor.opacity(0.15))
        }

        testRunner("Preferences - Tab content builds every tab") {
            let fixture = SettingsFixture()
            let recorder = MonitorSpy().makeRecorder(settings: fixture.settings)
            var chose = 0
            let content = PreferencesTabContent(
                settings: fixture.settings, recorder: recorder,
                screenCaptureGranted: true, accessibilityGranted: false,
                onChooseFolder: { chose += 1 }
            )
            for tab in PreferencesView.Tab.allCases {
                _ = content.view(for: tab)
            }
            content.onChooseFolder()
            assert(chose == 1)
        }

        // MARK: - Lookup tables (threshold 4)

        testRunner("Preferences - KeyCodes modifier table round trips") {
            let all: [NSEvent.ModifierFlags] = [.control, .option, .shift, .command]
            for mask in 0..<16 {
                var flags: NSEvent.ModifierFlags = []
                for (bit, flag) in all.enumerated() where mask & (1 << bit) != 0 {
                    flags.insert(flag)
                }
                let carbon = KeyCodes.carbonModifiers(from: flags)
                assert(KeyCodes.cocoaModifiers(from: carbon) == flags, "Round trip for mask \(mask)")
                assert(KeyCodes.modifierSymbols(carbonMods: carbon) == KeyCodes.modifierSymbols(cocoaFlags: flags))
            }
            assert(KeyCodes.carbonModifiers(from: [.command]) == UInt32(cmdKey))
            assert(KeyCodes.carbonModifiers(from: [.shift, .control]) == UInt32(shiftKey | controlKey))
            assert(KeyCodes.carbonModifiers(from: [.capsLock, .function]) == 0, "Non-shortcut flags are dropped")
            assert(KeyCodes.cocoaModifiers(from: UInt32(optionKey) | UInt32(alphaLock)) == [.option])
            assert(KeyCodes.modifierSymbols(carbonMods: UInt32(cmdKey | shiftKey | optionKey | controlKey)) == "⌃⌥⇧⌘")
            assert(KeyCodes.modifierTable.map(\.symbol) == ["⌃", "⌥", "⇧", "⌘"])
        }

        testRunner("Preferences - KeyCodes name and equivalent tables") {
            assert(KeyCodes.keyNames.count == 26 + 10 + 11 + 18 + 14 + 20)
            let letterCodes = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G,
                               kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N,
                               kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U,
                               kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z]
            let letters = letterCodes.map { KeyCodes.keyName(for: UInt16($0)) }.joined()
            assert(letters == "ABCDEFGHIJKLMNOPQRSTUVWXYZ")
            let equivalents = letterCodes.map { KeyCodes.keyEquivalent(for: UInt16($0)) }.joined()
            assert(equivalents == "abcdefghijklmnopqrstuvwxyz")
            let digits = [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6,
                          kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
            assert(digits.map { KeyCodes.keyName(for: UInt16($0)) }.joined() == "0123456789")
            assert(digits.map { KeyCodes.keyEquivalent(for: UInt16($0)) }.joined() == "0123456789")
            let symbols = [kVK_ANSI_Equal, kVK_ANSI_Minus, kVK_ANSI_RightBracket, kVK_ANSI_LeftBracket, kVK_ANSI_Quote,
                           kVK_ANSI_Semicolon, kVK_ANSI_Backslash, kVK_ANSI_Comma, kVK_ANSI_Slash, kVK_ANSI_Period,
                           kVK_ANSI_Grave]
            assert(symbols.map { KeyCodes.keyName(for: UInt16($0)) }.joined() == "=-][';\\,/.`")
            assert(symbols.map { KeyCodes.keyEquivalent(for: UInt16($0)) }.joined() == "=-][';\\,/.`")
            assert(KeyCodes.keyName(for: UInt16(kVK_ANSI_KeypadEnter)) == "Num Enter")
            assert(KeyCodes.keyName(for: UInt16(kVK_ANSI_KeypadClear)) == "Num Clear")
            assert(KeyCodes.keyName(for: UInt16(kVK_Space)) == "Space" && KeyCodes.keyName(for: UInt16(kVK_Return)) == "↩")
            assert(KeyCodes.keyName(for: UInt16(kVK_ForwardDelete)) == "⌦" && KeyCodes.keyName(for: UInt16(kVK_PageDown)) == "⇟")
            assert(KeyCodes.keyName(for: UInt16(kVK_F1)) == "F1" && KeyCodes.keyName(for: UInt16(kVK_F13)) == "F13")
            assert(KeyCodes.keyName(for: KeyCodes.noKey) == "Key(65535)")

            assert(KeyCodes.keyEquivalent(for: UInt16(kVK_Tab)) == "\t" && KeyCodes.keyEquivalent(for: UInt16(kVK_Space)) == " ")
            assert(KeyCodes.keyEquivalent(for: UInt16(kVK_Delete)).utf16.first == UInt16(NSBackspaceCharacter))
            assert(KeyCodes.keyEquivalent(for: UInt16(kVK_ForwardDelete)).utf16.first == UInt16(NSDeleteCharacter))
            let fKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
            let fChars = [NSF1FunctionKey, NSF2FunctionKey, NSF3FunctionKey, NSF4FunctionKey, NSF5FunctionKey, NSF6FunctionKey,
                          NSF7FunctionKey, NSF8FunctionKey, NSF9FunctionKey, NSF10FunctionKey, NSF11FunctionKey, NSF12FunctionKey]
            assert(fKeys.map { KeyCodes.keyEquivalent(for: UInt16($0)).utf16.first.map(Int.init) } == fChars.map { Int($0) })
            assert(KeyCodes.keyEquivalent(for: UInt16(kVK_F13)) == "", "F13 and above have no menu equivalent")
            assert(KeyCodes.keyEquivalents.count == 65)
        }

        testRunner("Preferences - Settings enum tables cover every case") {
            let flags = FullDisplayClickModifier.allCases.map(\.cgFlag)
            assert(flags == [.maskAlternate, .maskCommand, .maskControl, .maskShift])
            assert(FullDisplayClickModifier.shift.symbol == "⇧" && FullDisplayClickModifier.control.symbol == "⌃")
            let speeds = ScrollingCaptureSpeed.allCases
            assert(speeds.map(\.stepDelayMicroseconds) == [350_000, 200_000, 100_000])
            assert(speeds.map(\.scrollDeltaPixels) == [60, 90, 120])
            assert(speeds.map(\.displayName) == ["Slow", "Normal", "Fast"])
            assert(speeds.allSatisfy { $0.detailDescription.contains("Pause") })
            assert(PostCaptureAction.allCases.map(\.displayName).count == 3)
            let snapshot = CaptureSettingsSnapshot(saveDirectoryPath: "", imageFormat: .png, copyToClipboard: true,
                                                   jpgQuality: 0, scrollingCaptureSpeed: .fast)
            assert(snapshot.jpgCompressionFactor == 0.01, "Quality 0 clamps to the minimum factor")
        }

        testRunner("Preferences - Post-capture action and clipboard flag stay in sync") {
            let fixture = SettingsFixture()
            let settings = fixture.settings!
            let d = fixture.defaults
            settings.postCaptureAction = .saveToDisk
            assert(!settings.copyToClipboard && settings.saveToDisk && !settings.captureSnapshot.copyToClipboard)
            assert(d.string(forKey: AppSettings.Keys.postCaptureAction) == "saveToDisk")
            settings.postCaptureAction = .copyToClipboard
            assert(settings.copyToClipboard && settings.saveToDisk, "Clipboard-only still saves to disk")
            settings.postCaptureAction = .both
            assert(settings.copyToClipboard)

            settings.copyToClipboard = false
            assert(settings.postCaptureAction == .saveToDisk && d.string(forKey: AppSettings.Keys.postCaptureAction) == "saveToDisk")
            settings.copyToClipboard = true
            assert(settings.postCaptureAction == .both && d.bool(forKey: AppSettings.Keys.copyToClipboard))
            settings.copyToClipboard = true
            assert(settings.postCaptureAction == .both, "An unchanged flag keeps the action")

            settings.saveToDisk = false
            assert(settings.saveToDisk && d.bool(forKey: AppSettings.Keys.saveToDisk), "Saving to disk cannot be turned off")
            assert(settings.postCaptureAction == .both)
        }

        testRunner("Preferences - JPEG quality is clamped and mirrored") {
            let fixture = SettingsFixture()
            let settings = fixture.settings!
            settings.jpgQuality = 500
            assert(settings.jpgQuality == 100 && settings.captureSnapshot.jpgQuality == 100)
            assert(fixture.defaults.integer(forKey: AppSettings.Keys.jpgQuality) == 100)
            settings.jpgQuality = -3
            assert(settings.jpgQuality == 1 && settings.jpgCompressionFactor == 0.01)
            settings.jpgQuality = 65
            assert(settings.jpgQuality == 65 && fixture.defaults.integer(forKey: AppSettings.Keys.jpgQuality) == 65)
        }

        // MARK: - Conflict detection

        testRunner("Preferences - Conflict message finds the first clashing pair") {
            let a: AppSettings.NamedShortcut = (name: "A", keyCode: 1, modifiers: 2)
            let b: AppSettings.NamedShortcut = (name: "B", keyCode: 1, modifiers: 3)
            let c: AppSettings.NamedShortcut = (name: "C", keyCode: 1, modifiers: 3)
            let d: AppSettings.NamedShortcut = (name: "D", keyCode: 1, modifiers: 2)
            assert(AppSettings.conflictMessage(in: []) == nil)
            assert(AppSettings.conflictMessage(in: [a, b]) == nil, "Same key, other modifiers is no conflict")
            assert(AppSettings.conflictMessage(in: [a, b, c]) == "Shortcut conflict between B and C.")
            assert(AppSettings.conflictMessage(in: [a, b, c, d]) == "Shortcut conflict between A and D.",
                   "The earliest shortcut's clash is reported first")
            assert(AppSettings.isSameCombo(b, c) && !AppSettings.isSameCombo(a, b))
        }

        testRunner("Preferences - Conflict check uses assigned shortcuts only") {
            let fixture = SettingsFixture()
            let settings = fixture.settings!
            assert(settings.assignedShortcuts().map(\.name) == AppSettings.hotkeySlots.map(\.name))
            settings.clearShortcut(slot("Area"))
            settings.clearShortcut(slot("Repeat"))
            assert(settings.assignedShortcuts().map(\.name) == ["Fullscreen", "OCR", "Scrolling", "Ruler", "Color Picker"])
            assert(!settings.isHotkeyConflict, "Two cleared shortcuts do not clash")

            settings.setShortcut(slot("Color Picker"), keyCode: UInt16(kVK_ANSI_2), modifiers: cmdShift)
            assert(settings.isHotkeyConflict && settings.hotkeyErrorMessage == "Shortcut conflict between Fullscreen and Color Picker.")
            settings.globalHotkeysEnabled = false
            assert(!settings.isHotkeyConflict && settings.hotkeyErrorMessage == nil, "Disabled hotkeys never conflict")
            settings.globalHotkeysEnabled = true
            assert(settings.isHotkeyConflict)
            settings.resetShortcut(slot("Color Picker"))
            assert(!settings.isHotkeyConflict && settings.hotkeyErrorMessage == nil)
        }

        // MARK: - Recorder actions

        testRunner("Preferences - Recorder fixed keys and applied actions") {
            assert(ShortcutRecorder.fixedKeyActions[UInt16(kVK_Escape)] == .cancel)
            assert(ShortcutRecorder.fixedKeyActions.count == 3)
            assert(ShortcutRecorder.keyAction(keyCode: UInt16(kVK_Escape), carbonMods: 0) == .cancel)
            assert(ShortcutRecorder.keyAction(keyCode: UInt16(kVK_ForwardDelete), carbonMods: cmdShift) == .clear)

            let fixture = SettingsFixture()
            let settings = fixture.settings!
            let spy = MonitorSpy()
            let recorder = spy.makeRecorder(settings: settings)
            recorder.apply(.passThrough, to: .ocr)
            recorder.apply(.cancel, to: .ocr)
            recorder.apply(.ignore, to: .ocr)
            assert(settings.isDefaultShortcut(slot("OCR")), "Pass-through, cancel and ignore change nothing")
            recorder.apply(.record(keyCode: UInt16(kVK_ANSI_J), modifiers: UInt32(controlKey)), to: .ocr)
            assert(settings.ocrShortcutKeyCode == UInt16(kVK_ANSI_J) && settings.ocrShortcutModifiers == UInt32(controlKey))
            recorder.apply(.clear, to: .ocr)
            assert(!settings.isShortcutAssigned(slot("OCR")))

            recorder.start(.ruler)
            let right = mouseEvent(.rightMouseDown)
            assert(recorder.handle(right, for: .ruler) === right && !recorder.isRecording)
            assert(spy.removed == 1 && spy.resumed == 1)
        }

        // MARK: - App logo

        testRunner("Preferences - App logo candidates") {
            _ = NSApplication.shared
            let drawn = NSImage(size: NSSize(width: 4, height: 4))
            drawn.lockFocus()
            NSColor.red.setFill()
            NSRect(x: 0, y: 0, width: 4, height: 4).fill()
            drawn.unlockFocus()
            assert(PreferencesView.validImage(nil) == nil)
            assert(PreferencesView.validImage(NSImage()) == nil, "An image without representations is not valid")
            assert(PreferencesView.validImage(drawn) === drawn)

            var tried: [Int] = []
            let other = NSImage(size: NSSize(width: 1, height: 1))
            let picked = PreferencesView.firstLogo(from: [
                { tried.append(0); return nil },
                { tried.append(1); return drawn },
                { tried.append(2); return other }
            ])
            assert(picked === drawn && tried == [0, 1], "Candidates after the first hit are not tried")
            assert(PreferencesView.firstLogo(from: [{ nil }]) == nil)
            assert(PreferencesView.logoCandidates.count == 4)

            let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("ShotsLogo-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let png = dir.appendingPathComponent("AppIcon.png")
            let rep = NSBitmapImageRep(data: drawn.tiffRepresentation!)!
            try rep.representation(using: .png, properties: [:])!.write(to: png)
            assert(PreferencesView.fallbackFileLogo(path: png.path)?.size == NSSize(width: 4, height: 4))
            assert(PreferencesView.fallbackFileLogo(path: dir.appendingPathComponent("missing.png").path) == nil)

            let emptyDir = dir.appendingPathComponent("Empty.bundle", isDirectory: true)
            try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
            assert(PreferencesView.bundleLogo(Bundle(url: emptyDir)!) == nil, "A bundle without AppIcon.png has no logo")
            let iconDir = dir.appendingPathComponent("Icon.bundle", isDirectory: true)
            try FileManager.default.createDirectory(at: iconDir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: png, to: iconDir.appendingPathComponent("AppIcon.png"))
            assert(PreferencesView.bundleLogo(Bundle(url: iconDir)!)?.size == NSSize(width: 4, height: 4))

            let first = PreferencesView.loadAppLogo()
            assert(PreferencesView.loadAppLogo() === first, "The logo is resolved once and cached")
        }

        // MARK: - Preferences window

        testRunner("Preferences - Window closes on Escape") {
            /// Runs `action` on a fresh window and returns how many times it started closing
            @MainActor func closes(_ action: (PreferencesWindow) -> Void) -> Int {
                let window = PreferencesWindow(contentRect: NSRect(x: 0, y: 0, width: 50, height: 50),
                                               styleMask: [.titled, .closable], backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                var count = 0
                let token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { _ in
                    count += 1
                }
                action(window)
                NotificationCenter.default.removeObserver(token)
                return count
            }

            assert(closes { assert(!$0.performKeyEquivalent(with: keyEvent(kVK_ANSI_K, [.command]))) } == 0,
                   "Other key equivalents go to NSWindow")
            assert(closes { assert($0.performKeyEquivalent(with: keyEvent(kVK_Escape))) } == 1)
            assert(closes { $0.keyDown(with: keyEvent(kVK_Escape)) } == 1)
            assert(closes { $0.cancelOperation(nil) } == 1)
        }

        testRunner("Preferences - Window controller shows and polls permissions") {
            var granted = false
            var scheduled: [Timer] = []
            var presented: [NSWindow] = []
            let controller = PreferencesWindowController(
                contentViewController: NSHostingController(rootView: Text("Preferences").frame(width: 480, height: 435)),
                hasRequiredPermissions: { granted },
                scheduleTimer: { scheduled.append($0) },
                present: { presented.append($0) }
            )
            let window = controller.window!
            assert(window.title == "Shots Preferences" && window is PreferencesWindow)
            assert(window.frame.size.width == 480 && window.delegate === controller && !window.isReleasedWhenClosed)
            assert(!window.isVisible)

            var refreshes = 0
            let refreshToken = NotificationCenter.default.addObserver(
                forName: NSNotification.Name("PreferencesViewRefreshPermissions"), object: nil, queue: nil
            ) { _ in refreshes += 1 }
            defer { NotificationCenter.default.removeObserver(refreshToken) }

            controller.showWindow()
            assert(presented.count == 1 && presented[0] === window && refreshes == 1)
            assert(scheduled.count == 1 && controller.permissionPollTimer === scheduled[0], "Missing permissions start polling")
            let timer = scheduled[0]
            assert(timer.timeInterval == 2.5 && timer.tolerance == 0.5)

            timer.fire()
            assert(refreshes == 2 && controller.permissionPollTimer === timer && timer.isValid, "Still missing: keep polling")
            granted = true
            controller.pollPermissions(timer)
            assert(refreshes == 3 && controller.permissionPollTimer == nil && !timer.isValid, "Granted: polling stops")

            controller.showWindow()
            assert(presented.count == 2 && scheduled.count == 1, "Nothing to poll when everything is granted")

            granted = false
            controller.startPermissionPolling()
            let second = scheduled.last!
            controller.startPermissionPolling()
            assert(!second.isValid && scheduled.count == 3, "Restarting replaces the previous timer")
            controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
            assert(controller.permissionPollTimer == nil && !scheduled[2].isValid)

            var resigned = 0
            let resignToken = NotificationCenter.default.addObserver(
                forName: NSNotification.Name("PreferencesWindowDidResignKey"), object: nil, queue: nil
            ) { _ in resigned += 1 }
            defer { NotificationCenter.default.removeObserver(resignToken) }
            controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
            controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
            assert(resigned == 1)

            controller.window = nil
            controller.showWindow()
            assert(presented.count == 2 && refreshes == 4, "Without a window nothing is shown")
        }

        // MARK: - SwiftUI rendering

        testRunner("Preferences - Tabs render their state-dependent rows") {
            _ = NSApplication.shared
            let fixture = SettingsFixture()
            let settings = fixture.settings!
            let spy = MonitorSpy()
            let recorder = spy.makeRecorder(settings: settings)
            func content(granted: Bool) -> PreferencesTabContent {
                PreferencesTabContent(settings: settings, recorder: recorder, screenCaptureGranted: granted,
                                      accessibilityGranted: granted, onChooseFolder: {})
            }
            @MainActor func height(_ tab: PreferencesView.Tab, granted: Bool = true) -> CGFloat {
                let host = NSHostingView(rootView: content(granted: granted).view(for: tab))
                host.frame = NSRect(x: 0, y: 0, width: 444, height: 600)
                host.layoutSubtreeIfNeeded()
                return host.fittingSize.height
            }

            settings.imageFormat = .png
            let pngHeight = height(.general)
            settings.imageFormat = .jpg
            let jpgHeight = height(.general)
            assert(jpgHeight > pngHeight, "The JPEG quality row only shows for JPEG")
            _ = height(.general, granted: false)

            let plainShortcuts = height(.shortcuts)
            recorder.start(.ocr)
            _ = height(.shortcuts)
            recorder.stop()
            settings.setShortcut(slot("Ruler"), keyCode: UInt16(kVK_ANSI_4), modifiers: cmdShift)
            settings.clearShortcut(slot("OCR"))
            assert(settings.visibleHotkeyErrorMessage != nil)
            let conflictShortcuts = height(.shortcuts)
            assert(conflictShortcuts > plainShortcuts, "The conflict banner adds a row")
            assert(height(.capture) > 0)

            let view = NSHostingView(rootView: PreferencesView(settings: settings))
            view.frame = NSRect(x: 0, y: 0, width: 480, height: 435)
            view.layoutSubtreeIfNeeded()
            assert(view.fittingSize.width == 480 && view.fittingSize.height == 435)
            assert(!view.rootView.isRecordingHotkey)
        }
    }
}
