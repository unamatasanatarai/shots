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

    private static func querySystemStatus() -> Bool? {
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
        if #available(macOS 13.0, *) {
            try applyLoginItemChange(
                enable: enabled,
                isEnabled: SMAppService.mainApp.status == .enabled,
                register: { try SMAppService.mainApp.register() },
                unregister: { try SMAppService.mainApp.unregister() }
            )
            return true
        }
        return legacySetLaunchAtLogin(enabled)
    }

    private static func legacySetLaunchAtLogin(_ enabled: Bool) -> Bool {
        #if !targetEnvironment(simulator)
        if let bundleID = Bundle.main.bundleIdentifier {
            return SMLoginItemSetEnabled(bundleID as CFString, enabled)
        }
        #endif
        return true
    }
}
