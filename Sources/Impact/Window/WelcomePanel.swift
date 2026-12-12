import Foundation
import CoreGraphics
import AppKit
import UniformTypeIdentifiers

// MARK: - Welcome / Empty State Panel

public final class WelcomePanel: NSPanel {
    public var onClose: (() -> Void)?
    public let dropView: WelcomeDropView

    public init() {
        let width: CGFloat = 520
        let height: CGFloat = 360
        let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = visibleFrame.midX - width / 2.0
        let y = visibleFrame.midY - height / 2.0
        let contentRect = NSRect(x: x, y: y, width: width, height: height)

        self.dropView = WelcomeDropView(frame: NSRect(origin: .zero, size: contentRect.size))

        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isMovableByWindowBackground = true
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        backgroundColor = ImpactTheme.windowBackground
        hasShadow = true
        level = .normal
        hidesOnDeactivate = false
        collectionBehavior = [.managed, .participatesInCycle, .fullScreenPrimary]

        setupContentView()
    }

    private func setupContentView() {
        guard let container = contentView else { return }
        container.wantsLayer = true

        let visualEffect = NSVisualEffectView(frame: container.bounds)
        visualEffect.material = .underWindowBackground
        visualEffect.state = .active
        visualEffect.blendingMode = .behindWindow
        visualEffect.autoresizingMask = [.width, .height]
        container.addSubview(visualEffect)

        dropView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(dropView)

        NSLayoutConstraint.activate([
            dropView.topAnchor.constraint(equalTo: container.topAnchor),
            dropView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            dropView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            dropView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }

    override public var canBecomeKey: Bool { true }
    override public var canBecomeMain: Bool { true }

    override public func close() {
        super.close()
        onClose?()
    }

    override public func cancelOperation(_ sender: Any?) {
        close()
    }

    /// Opens the image file dialog (Cmd+O). Tests replace it: the real dialog runs modally.
    var openImageDialog: () -> Void = { ImpactAppCoordinator.shared.openImageFileDialog() }

    enum KeyCommand {
        case close
        case open
    }

    /// Escape and Cmd+W close the panel, Cmd+O opens an image; nil for every other key
    static func keyCommand(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, characters: String?) -> KeyCommand? {
        if keyCode == 53 { // Escape
            return .close
        }
        guard modifiers.contains(.command) else { return nil }
        switch characters?.lowercased() {
        case "o": return .open
        case "w": return .close
        default: return nil
        }
    }

    override public func keyDown(with event: NSEvent) {
        switch Self.keyCommand(keyCode: event.keyCode, modifiers: event.modifierFlags, characters: event.charactersIgnoringModifiers) {
        case .close?: close()
        case .open?: openImageDialog()
        case nil: super.keyDown(with: event)
        }
    }
}

// MARK: - Welcome Drop View & Call To Action

public final class WelcomeDropView: NSView {
    public static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "tiff", "tif", "heic", "webp", "gif", "bmp"
    ]

    public var isDragTarget: Bool = false {
        didSet {
            if oldValue != isDragTarget {
                needsDisplay = true
            }
        }
    }

    public var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                openButton.isHovered = isHovered
                needsDisplay = true
            }
        }
    }

    public let iconImageView = NSImageView()
    public let titleLabel = NSTextField(labelWithString: "Drag or click to open")
    public let subtitleLabel = NSTextField(labelWithString: "Drop an image here or click anywhere to browse")
    public let formatsLabel = NSTextField(labelWithString: "Supports PNG, JPEG, TIFF, HEIC, WebP, GIF, BMP")
    public let openButton = WelcomePillButton()
    private let centerContainer = NSView()
    private var trackingArea: NSTrackingArea?

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])
        setupUI()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])
        setupUI()
    }

    private func setupUI() {
        centerContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(centerContainer)

        if #available(macOS 11.0, *) {
            let config = NSImage.SymbolConfiguration(pointSize: 42, weight: .light)
            iconImageView.image = NSImage(systemSymbolName: "arrow.down.doc", accessibilityDescription: "Open Image")?
                .withSymbolConfiguration(config)
        }
        iconImageView.imageScaling = .scaleProportionallyDown
        iconImageView.contentTintColor = ImpactTheme.welcomeIcon
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        centerContainer.addSubview(iconImageView)

        titleLabel.font = NSFont.systemFont(ofSize: 18, weight: .semibold)
        titleLabel.textColor = ImpactTheme.welcomeTitle
        titleLabel.alignment = .center
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        centerContainer.addSubview(titleLabel)

        subtitleLabel.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        subtitleLabel.textColor = ImpactTheme.welcomeSubtitle
        subtitleLabel.alignment = .center
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        centerContainer.addSubview(subtitleLabel)

        openButton.translatesAutoresizingMaskIntoConstraints = false
        openButton.onAction = {
            ImpactAppCoordinator.shared.openImageFileDialog()
        }
        centerContainer.addSubview(openButton)

        formatsLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        formatsLabel.textColor = ImpactTheme.welcomeFootnote
        formatsLabel.alignment = .center
        formatsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        formatsLabel.translatesAutoresizingMaskIntoConstraints = false
        centerContainer.addSubview(formatsLabel)

        NSLayoutConstraint.activate([
            centerContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            centerContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            centerContainer.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
            centerContainer.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20),

            iconImageView.centerXAnchor.constraint(equalTo: centerContainer.centerXAnchor),
            iconImageView.topAnchor.constraint(equalTo: centerContainer.topAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: 48),
            iconImageView.heightAnchor.constraint(equalToConstant: 48),

            titleLabel.centerXAnchor.constraint(equalTo: centerContainer.centerXAnchor),
            titleLabel.topAnchor.constraint(equalTo: iconImageView.bottomAnchor, constant: 16),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: centerContainer.leadingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: centerContainer.trailingAnchor, constant: -10),

            subtitleLabel.centerXAnchor.constraint(equalTo: centerContainer.centerXAnchor),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            subtitleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: centerContainer.leadingAnchor, constant: 10),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: centerContainer.trailingAnchor, constant: -10),

            openButton.centerXAnchor.constraint(equalTo: centerContainer.centerXAnchor),
            openButton.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 18),
            openButton.widthAnchor.constraint(equalToConstant: 148),
            openButton.heightAnchor.constraint(equalToConstant: 34),

            formatsLabel.centerXAnchor.constraint(equalTo: centerContainer.centerXAnchor),
            formatsLabel.topAnchor.constraint(equalTo: openButton.bottomAnchor, constant: 20),
            formatsLabel.bottomAnchor.constraint(equalTo: centerContainer.bottomAnchor)
        ])
    }

    override public func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        self.trackingArea = area
    }

    override public func cursorUpdate(with event: NSEvent) {
        NSCursor.pointingHand.set()
    }

    override public func mouseEntered(with event: NSEvent) {
        isHovered = true
        NSCursor.pointingHand.set()
    }

    override public func mouseExited(with event: NSEvent) {
        isHovered = false
        NSCursor.arrow.set()
    }

    override public func mouseDown(with event: NSEvent) {
        ImpactAppCoordinator.shared.openImageFileDialog()
    }

    override public func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        let dropRect = bounds.insetBy(dx: 22, dy: 22)
        let cornerRadius: CGFloat = 16.0
        let path = NSBezierPath(roundedRect: dropRect, xRadius: cornerRadius, yRadius: cornerRadius)

        let style = dropZoneStyle
        style.fill.setFill()
        path.fill()

        style.stroke.setStroke()
        let pattern: [CGFloat] = [6.0, 4.0]
        path.setLineDash(pattern, count: pattern.count, phase: 0.0)
        path.lineWidth = style.lineWidth
        path.stroke()

        iconImageView.contentTintColor = style.icon
    }

    struct DropZoneStyle {
        let fill: NSColor
        let stroke: NSColor
        let lineWidth: CGFloat
        let icon: NSColor
    }

    /// Colors of the dashed drop zone: blue while a file is dragged over, brighter while hovered
    var dropZoneStyle: DropZoneStyle {
        if isDragTarget {
            let blue = NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 0.95)
            return DropZoneStyle(fill: NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 0.14), stroke: blue, lineWidth: 2.0, icon: blue)
        }
        if isHovered {
            return DropZoneStyle(fill: ImpactTheme.dropZoneFillHover, stroke: ImpactTheme.dropZoneStrokeHover, lineWidth: 1.5, icon: ImpactTheme.welcomeIconHover)
        }
        return DropZoneStyle(fill: ImpactTheme.dropZoneFill, stroke: ImpactTheme.dropZoneStroke, lineWidth: 1.5, icon: ImpactTheme.welcomeIcon)
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: - Drag and Drop Handling

    public func extractImageURL(from sender: NSDraggingInfo) -> URL? {
        Self.imageURL(on: sender.draggingPasteboard)
    }

    /// The first file URL on `pasteboard` when it is an image type Impact opens
    static func imageURL(on pasteboard: NSPasteboard) -> URL? {
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
              let first = urls.first else {
            return nil
        }
        return supportedExtensions.contains(first.pathExtension.lowercased()) ? first : nil
    }

    override public func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if extractImageURL(from: sender) != nil {
            isDragTarget = true
            return .copy
        }
        return []
    }

    override public func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if extractImageURL(from: sender) != nil {
            return .copy
        }
        return []
    }

    override public func draggingExited(_ sender: NSDraggingInfo?) {
        isDragTarget = false
    }

    override public func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDragTarget = false
        guard let url = extractImageURL(from: sender) else { return false }
        ImpactAppCoordinator.shared.openImageFile(url: url)
        return true
    }
}

// MARK: - Welcome Pill Button

public final class WelcomePillButton: NSView {
    public var onAction: (() -> Void)?
    private let titleLabel = NSTextField(labelWithString: "Open Image…")
    private let iconImageView = NSImageView()

    public var isHovered: Bool = false {
        didSet { updateVisuals() }
    }

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupUI()
    }

    private func setupUI() {
        wantsLayer = true
        layer?.cornerRadius = 8.0
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0

        if #available(macOS 11.0, *) {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            iconImageView.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Open")?
                .withSymbolConfiguration(config)
        }
        iconImageView.imageScaling = .scaleProportionallyDown
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconImageView)

        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .white
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            iconImageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            iconImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: 16),
            iconImageView.heightAnchor.constraint(equalToConstant: 16),

            titleLabel.leadingAnchor.constraint(equalTo: iconImageView.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        updateVisuals()
    }

    public func updateVisuals() {
        if isHovered {
            layer?.backgroundColor = NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 0.90).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.20, green: 0.60, blue: 1.0, alpha: 1.0).cgColor
            iconImageView.contentTintColor = .white
            titleLabel.textColor = .white
        } else {
            layer?.backgroundColor = resolvedCGColor(ImpactTheme.pillFill)
            layer?.borderColor = resolvedCGColor(ImpactTheme.pillBorder)
            iconImageView.contentTintColor = ImpactTheme.pillForeground
            titleLabel.textColor = ImpactTheme.pillForeground
        }
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateVisuals()
    }

    override public func mouseDown(with event: NSEvent) {
        onAction?()
    }
}
