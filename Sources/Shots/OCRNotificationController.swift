import Cocoa
import SwiftUI

public final class OCRNotificationController {
    public static let shared = OCRNotificationController()

    private var panel: NSPanel?
    private var dismissWorkItem: DispatchWorkItem?
    private let notificationWidth: CGFloat = 250.0

    public init() {}

    // MARK: - Public Presentation API

    public func show(snippet: String, duration: TimeInterval = 6.0) {
        if Thread.isMainThread {
            presentNotification(snippet: snippet, duration: duration)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.presentNotification(snippet: snippet, duration: duration)
            }
        }
    }

    public func dismiss() {
        if Thread.isMainThread {
            fadeOutAndClose()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.fadeOutAndClose()
            }
        }
    }

    // MARK: - Internal Presentation

    /// Toast panel; excluded from screen captures so a toast never ends up in the next screenshot
    static func makeNotificationPanel(frame: NSRect) -> NSPanel {
        let newPanel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true
        newPanel.hidesOnDeactivate = false
        newPanel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)) + 2)
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newPanel.sharingType = .none
        return newPanel
    }

    private func presentNotification(snippet: String, duration: TimeInterval) {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil

        let targetScreen = findTargetScreen()
        let cleanSnippet = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        let displaySnippet = cleanSnippet.isEmpty ? " " : cleanSnippet

        let contentView = OCRNotificationView(
            snippet: displaySnippet,
            logoImage: resolveAppLogo(),
            onDismiss: { [weak self] in
                self?.dismiss()
            }
        )

        let hostingController = NSHostingController(rootView: contentView)
        let fittingSize = hostingController.view.fittingSize
        let panelHeight = max(52, fittingSize.height)

        let screenFrame = targetScreen.frame
        let visibleFrame = targetScreen.visibleFrame

        let x = round(screenFrame.midX - (notificationWidth / 2.0))
        let y = round(visibleFrame.maxY - panelHeight - 12.0)
        let panelFrame = NSRect(x: x, y: y, width: notificationWidth, height: panelHeight)

        let targetPanel: NSPanel
        if let existing = panel {
            targetPanel = existing
            targetPanel.contentViewController = hostingController
            targetPanel.setFrame(panelFrame, display: true)
        } else {
            let newPanel = Self.makeNotificationPanel(frame: panelFrame)
            newPanel.contentViewController = hostingController
            self.panel = newPanel
            targetPanel = newPanel
        }

        targetPanel.alphaValue = 0.0
        targetPanel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.20
            targetPanel.animator().alphaValue = 1.0
        }

        // Hang for 6 seconds, then fade out
        let workItem = DispatchWorkItem { [weak self] in
            self?.fadeOutAndClose()
        }
        dismissWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: workItem)
    }

    private func fadeOutAndClose() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil

        guard let p = panel, p.isVisible else { return }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.35
            p.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Self.orderOutIfFaded(self?.panel)
        })
    }

    /// Hides the panel once its fade-out has finished (a new toast shown meanwhile raised its alpha again)
    static func orderOutIfFaded(_ panel: NSPanel?) {
        guard let activePanel = panel, activePanel.alphaValue == 0.0 else { return }
        activePanel.orderOut(nil)
    }

    // MARK: - Helpers

    func findTargetScreen() -> NSScreen {
        return Self.targetScreen(containing: NSEvent.mouseLocation, in: NSScreen.screens, main: NSScreen.main) ?? NSScreen()
    }

    /// The screen under `point`, else the main screen, else the first one
    static func targetScreen(containing point: NSPoint, in screens: [NSScreen], main: NSScreen?) -> NSScreen? {
        return screens.first(where: { NSMouseInRect(point, $0.frame, false) }) ?? main ?? screens.first
    }

    private static let cachedAppLogo: NSImage? =
        firstValidImage([{ NSApp.applicationIconImage }, { NSImage(named: "AppIcon") }])
        ?? bundledAppIcon { Bundle.main.url(forResource: "AppIcon", withExtension: $0) }

    /// The first image produced by `providers` that is valid; later providers are not called
    static func firstValidImage(_ providers: [() -> NSImage?]) -> NSImage? {
        for provider in providers {
            if let image = provider(), image.isValid {
                return image
            }
        }
        return nil
    }

    /// The bundled AppIcon.png (or AppIcon.icns), located by `urlForExtension`
    static func bundledAppIcon(urlForExtension: (String) -> URL?) -> NSImage? {
        guard let url = urlForExtension("png") ?? urlForExtension("icns") else { return nil }
        return NSImage(contentsOf: url)
    }

    private func resolveAppLogo() -> NSImage? {
        return Self.cachedAppLogo
    }
}

// MARK: - SwiftUI Notification View

private struct OCRNotificationView: View {
    let snippet: String
    let logoImage: NSImage?
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // App Logo
            if let logo = logoImage {
                Image(nsImage: logo)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 32, height: 32)
                    .cornerRadius(6)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.accentColor.opacity(0.85))
                        .frame(width: 32, height: 32)
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.white)
                }
            }

            // Notification Text & Snippet
            VStack(alignment: .leading, spacing: 3) {
                Text("Text copied to clipboard")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)

                Text(snippet)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(Color.white.opacity(0.85))
                    .lineLimit(4)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: 250)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(red: 0.12, green: 0.12, blue: 0.14).opacity(0.94))

                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.white.opacity(0.18), lineWidth: 0.75)
            }
        )
        .contentShape(Rectangle())
        .onTapGesture {
            onDismiss()
        }
    }
}
