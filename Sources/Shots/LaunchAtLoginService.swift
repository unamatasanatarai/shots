import Foundation
import ServiceManagement

public final class LaunchAtLoginService {
    public static let shared = LaunchAtLoginService()

    private let settings: AppSettings

    init(settings: AppSettings = .shared) {
        self.settings = settings
    }

    /// Test hook: replaces the system login-item call. Returns success or throws.
    var backendOverride: ((Bool) throws -> Bool)?

    /// Test hook: replaces the SMAppService status query (nil result: the system has no status API)
    var statusOverride: (() -> Bool?)?

    /// Whether the system reports the login item as enabled; nil before macOS 13 (no status API)
    private var systemStatusEnabled: Bool? {
        return (statusOverride ?? Self.querySystemStatus)()
    }

    public var isEnabled: Bool {
        get {
            return Self.resolveIsEnabled(systemEnabled: systemStatusEnabled, stored: settings.launchAtLogin)
        }
        set {
            _ = setLaunchAtLogin(enabled: newValue)
        }
    }

    /// An enabled system login item wins; otherwise the stored preference decides
    static func resolveIsEnabled(systemEnabled: Bool?, stored: Bool) -> Bool {
        return systemEnabled == true || stored
    }

    /// Registers/unregisters the login item. The preference is persisted only when the system call
    /// succeeds, so a failed registration never leaves the toggle claiming "on".
    @discardableResult
    public func setLaunchAtLogin(enabled: Bool) -> Bool {
        let succeeded: Bool
        do {
            succeeded = try (backendOverride ?? Self.systemSetLaunchAtLogin)(enabled)
        } catch {
            NSLog("LaunchAtLoginService: failed to update login item: %@", error.localizedDescription)
            succeeded = false
        }

        if succeeded {
            settings.launchAtLogin = enabled
        }
        return succeeded
    }

    /// Makes the stored preference match the system: the user can remove the login item in System Settings,
    /// or leave it awaiting approval, while the stored flag still says "on" (macOS 13+; older systems have no
    /// status API)
    public func reconcileWithSystem() {
        guard backendOverride == nil, let actual = systemStatusEnabled else { return }
        if settings.launchAtLogin != actual {
            settings.launchAtLogin = actual
        }
    }

    static func querySystemStatus() -> Bool? {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return nil
    }

    /// Registers when enabling a login item that is not enabled yet, unregisters when disabling an enabled one
    static func applyLoginItemChange(
        enable: Bool,
        isEnabled: Bool,
        register: () throws -> Void,
        unregister: () throws -> Void
    ) rethrows {
        guard enable != isEnabled else { return }
        if enable {
            try register()
        } else {
            try unregister()
        }
    }

    private static func systemSetLaunchAtLogin(_ enabled: Bool) throws -> Bool {
        return try performLoginItemChange(enabled, modern: modernLoginItemBackend, legacy: legacySetLaunchAtLogin)
    }

    /// Uses the SMAppService backend when there is one (it reports failure by throwing), else the legacy call
    static func performLoginItemChange(
        _ enabled: Bool,
        modern: ((Bool) throws -> Void)?,
        legacy: (Bool) -> Bool
    ) throws -> Bool {
        guard let modern = modern else { return legacy(enabled) }
        try modern(enabled)
        return true
    }

    /// The SMAppService login-item backend (macOS 13+); nil on older systems. Building it calls nothing.
    static var modernLoginItemBackend: ((Bool) throws -> Void)? {
        if #available(macOS 13.0, *) {
            return { enabled in
                try applyLoginItemChange(
                    enable: enabled,
                    isEnabled: SMAppService.mainApp.status == .enabled,
                    register: { try SMAppService.mainApp.register() },
                    unregister: { try SMAppService.mainApp.unregister() }
                )
            }
        }
        return nil
    }

    private static func legacySetLaunchAtLogin(_ enabled: Bool) -> Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return legacySetLaunchAtLogin(enabled, bundleID: Bundle.main.bundleIdentifier) { SMLoginItemSetEnabled($0 as CFString, $1) }
        #endif
    }

    /// The pre-macOS 13 login item call for this bundle; succeeds trivially without a bundle identifier
    static func legacySetLaunchAtLogin(_ enabled: Bool, bundleID: String?, setEnabled: (String, Bool) -> Bool) -> Bool {
        guard let bundleID = bundleID else { return true }
        return setEnabled(bundleID, enabled)
    }
}
