import Carbon
import Cocoa

public final class HotKeyManager {
    public static let shared = HotKeyManager()

    /// Registers one hotkey with the system (RegisterEventHotKey in production; replaced in tests)
    typealias Registrar = (_ keyCode: UInt32, _ modifiers: UInt32, _ id: EventHotKeyID, _ ref: inout EventHotKeyRef?) -> OSStatus

    private var eventHandlerRef: EventHandlerRef?
    /// Registered hotkeys by Carbon hotkey ID (see AppSettings.hotkeySlots)
    private var registeredHotKeys: [UInt32: EventHotKeyRef] = [:]

    private let signature: OSType = 0x5343524E /* 'SCRN' */

    private let settings: AppSettings
    private let registrar: Registrar
    private let unregistrar: (EventHotKeyRef) -> Void

    public var onTrigger: (() -> Void)?
    public var onAreaCaptureTrigger: (() -> Void)?
    public var onFullscreenCaptureTrigger: (() -> Void)?
    public var onRepeatCaptureTrigger: (() -> Void)?
    public var onOCRCaptureTrigger: (() -> Void)?
    public var onScrollingCaptureTrigger: (() -> Void)?
    public var onRulerTrigger: (() -> Void)?
    public var onColorPickerTrigger: (() -> Void)?

    public convenience init() {
        self.init(settings: AppSettings.shared)
    }

    /// `attachToSystem: false` skips the Carbon event handler and the settings-change observer, so a
    /// manager with a stub registrar never touches system-wide hotkey state.
    init(
        settings: AppSettings,
        registrar: @escaping Registrar = HotKeyManager.systemRegister,
        unregistrar: @escaping (EventHotKeyRef) -> Void = { UnregisterEventHotKey($0) },
        attachToSystem: Bool = true
    ) {
        self.settings = settings
        self.registrar = registrar
        self.unregistrar = unregistrar
        if attachToSystem {
            installCarbonEventHandler()
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleHotkeyChanged),
                name: AppSettings.hotkeyDidChangeNotification,
                object: nil
            )
        }
        registerCurrentHotkey()
    }

    deinit {
        unregisterHotkey()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    static func systemRegister(_ keyCode: UInt32, _ modifiers: UInt32, _ id: EventHotKeyID, _ ref: inout EventHotKeyRef?) -> OSStatus {
        RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
    }

    private func installCarbonEventHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { (_, theEvent, userData) -> OSStatus in
                HotKeyManager.handleCarbonEvent(theEvent, userData: userData)
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )

        if status != noErr {
            NSLog("Failed to install Carbon event handler: status %d", status)
        }
    }

    /// Carbon hotkey-pressed handler: `userData` is the unretained HotKeyManager
    static func handleCarbonEvent(_ theEvent: EventRef?, userData: UnsafeMutableRawPointer?) -> OSStatus {
        guard let userData = userData, let event = theEvent else { return noErr }
        let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()

        var hotKeyID = EventHotKeyID()
        let paramStatus = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyID
        )
        // An unreadable event must not default to a hotkey ID (that started an area capture)
        guard paramStatus == noErr else { return paramStatus }
        manager.handleHotkeyEvent(id: hotKeyID.id)
        return noErr
    }

    @discardableResult
    public func registerCurrentHotkey() -> Bool {
        unregisterHotkey()

        guard settings.globalHotkeysEnabled else {
            settings.recordHotkeyRegistration(succeeded: true)
            return true
        }

        settings.checkForShortcutConflicts()
        if settings.isHotkeyConflict {
            return false
        }

        // Every assigned shortcut is attempted, even after one fails
        let failed = AppSettings.hotkeySlots.filter { settings.isShortcutAssigned($0) && !register($0) }
        settings.recordHotkeyRegistration(succeeded: failed.isEmpty)
        return failed.isEmpty
    }

    private func register(_ slot: HotkeySlot) -> Bool {
        var ref: EventHotKeyRef?
        let status = registrar(
            UInt32(settings[keyPath: slot.keyCode]),
            settings[keyPath: slot.modifiers],
            EventHotKeyID(signature: signature, id: slot.id),
            &ref
        )
        if let ref = ref {
            registeredHotKeys[slot.id] = ref
        }
        guard status == noErr else {
            NSLog("Failed to register %@ shortcut (%@): %d", slot.name, settings.shortcutDisplayString(slot), status)
            return false
        }
        return true
    }

    /// Carbon hotkey IDs currently registered with the system
    var registeredHotKeyIDs: Set<UInt32> {
        Set(registeredHotKeys.keys)
    }

    public func unregisterHotkey() {
        for ref in registeredHotKeys.values {
            unregistrar(ref)
        }
        registeredHotKeys.removeAll()
    }

    func handleHotkeyEvent(id: UInt32) {
        DispatchQueue.main.async { [weak self] in
            self?.trigger(for: id)?()
        }
    }

    /// The callback for a Carbon hotkey ID; Area falls back to `onTrigger`, as do unknown IDs
    func trigger(for id: UInt32) -> (() -> Void)? {
        let triggers: [UInt32: (() -> Void)?] = [
            1: onAreaCaptureTrigger ?? onTrigger,
            2: onFullscreenCaptureTrigger,
            3: onRepeatCaptureTrigger,
            4: onOCRCaptureTrigger,
            5: onScrollingCaptureTrigger,
            6: onRulerTrigger,
            7: onColorPickerTrigger
        ]
        return triggers[id] ?? onTrigger
    }

    @objc private func handleHotkeyChanged() {
        registerCurrentHotkey()
    }
}
