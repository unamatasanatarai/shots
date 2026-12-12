import Foundation
import CoreGraphics
import AppKit
import ImageIO
import UniformTypeIdentifiers

public final class ImpactLauncher {
    public static let shared = ImpactLauncher()

    private init() {}

    // MARK: - Open In Impact (Launches separate Impact.app)

    private var cachedImpactAppURL: URL?

    private func findImpactAppURL() -> URL? {
        let found = Self.locateImpactApp(
            cached: cachedImpactAppURL,
            bundleURL: Bundle.main.bundleURL,
            homeURL: FileManager.default.homeDirectoryForCurrentUser,
            exists: { FileManager.default.fileExists(atPath: $0.path) },
            launchServicesURL: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.unamatasanatarai.Impact") }
        )
        cachedImpactAppURL = found
        return found
    }

    static let impactAppName = "Impact.app"

    /// Search order: the cached location, side-by-side with Shots.app (e.g. /Applications or build/),
    /// /Applications, ~/Applications. These come before LaunchServices: any bundle anywhere on disk can claim
    /// Impact's bundle ID, and whichever LaunchServices picks receives every screenshot. LaunchServices is
    /// the last resort, accepted only for a bundle actually named Impact.app
    static func locateImpactApp(
        cached: URL?,
        bundleURL: URL,
        homeURL: URL,
        exists: (URL) -> Bool,
        launchServicesURL: () -> URL?
    ) -> URL? {
        let candidates: [URL] = [
            cached,
            bundleURL.deletingLastPathComponent().appendingPathComponent(impactAppName),
            URL(fileURLWithPath: "/Applications/\(impactAppName)"),
            homeURL.appendingPathComponent("Applications/\(impactAppName)")
        ].compactMap { $0 }
        if let found = candidates.first(where: exists) {
            return found
        }
        guard let appURL = launchServicesURL(), appURL.lastPathComponent == impactAppName else {
            return nil
        }
        return appURL
    }

    /// Temporary hand-off files older than this are deleted when a new one is written
    static let tempCaptureLifetime: TimeInterval = 3600
    static let tempCapturePrefix = "capture_"

    public func openImpact(with image: CGImage, title: String = "Impact") {
        // PNG-encoding a 20,000 px scrolling capture takes hundreds of ms: never on the caller's (main) thread
        DispatchQueue.global(qos: .userInitiated).async {
            let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            Self.prepareHandOff(image, in: tempDirectory) { tempURL in
                DispatchQueue.main.async { self.openImageFile(url: tempURL) }
            }
        }
    }

    /// Purges stale hand-off files, writes the image to a new one and passes its URL to `deliver`
    static func prepareHandOff(_ image: CGImage, in tempDirectory: URL, deliver: (URL) -> Void) {
        purgeStaleTempCaptures(in: tempDirectory)

        // Save to temporary PNG file via fast hardware ImageIO and launch Impact.app
        guard let tempURL = writeTempCapture(image, in: tempDirectory) else {
            // Nothing to open: never hand Impact (or the default app) a URL that does not exist
            NSLog("ImpactLauncher: failed to write temporary capture; not opening Impact")
            return
        }
        deliver(tempURL)
    }

    /// Encodes the image to a uniquely named capture_*.png in `directory`; nil if encoding or writing failed
    static func writeTempCapture(_ image: CGImage, in directory: URL) -> URL? {
        let name = "\(tempCapturePrefix)\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(8)).png"
        let url = directory.appendingPathComponent(name)
        guard let data = SaveService.shared.encodePNG(image: image) else { return nil }
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            NSLog("ImpactLauncher: could not write %@: %@", url.path, error.localizedDescription)
            return nil
        }
    }

    /// Deletes capture_*.png hand-off files older than `maxAge` (Impact has long since loaded them)
    @discardableResult
    static func purgeStaleTempCaptures(
        in directory: URL,
        maxAge: TimeInterval = tempCaptureLifetime,
        now: Date = Date()
    ) -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var removed = 0
        for url in entries where isStaleTempCapture(url, maxAge: maxAge, now: now) {
            if (try? fm.removeItem(at: url)) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// A capture_*.png hand-off file last modified more than `maxAge` before `now`
    static func isStaleTempCapture(_ url: URL, maxAge: TimeInterval, now: Date) -> Bool {
        guard url.lastPathComponent.hasPrefix(tempCapturePrefix), url.pathExtension.lowercased() == "png",
              let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else {
            return false
        }
        return now.timeIntervalSince(modified) > maxAge
    }

    public func openImageFile(url: URL) {
        Self.open(
            url,
            impactAppURL: findImpactAppURL(),
            openWithApp: { file, app in
                NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            },
            openDefault: { _ = NSWorkspace.shared.open($0) }
        )
    }

    /// Opens the file in Impact.app when it was found; otherwise with the default handler
    static func open(_ url: URL, impactAppURL: URL?, openWithApp: (URL, URL) -> Void, openDefault: (URL) -> Void) {
        guard let impactURL = impactAppURL else {
            openDefault(url)
            return
        }
        openWithApp(url, impactURL)
    }
}
