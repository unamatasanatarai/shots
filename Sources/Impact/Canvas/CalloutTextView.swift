import Foundation
import AppKit

/// The owner of an in-place callout editing session (implemented by EditorCanvasView)
protocol CalloutEditingSession: AnyObject {
    func endCalloutEditing()
    func revertCalloutSession()
}

/// Transparent text view laid exactly over a callout body while its text is edited.
/// Uses the shared CalloutTextLayout configuration so text never shifts when editing ends.
final class CalloutTextView: NSTextView {
    weak var session: CalloutEditingSession?

    // A manually built TextKit 1 stack is not owned by the view, so keep the storage alive here
    private let calloutTextStorage: NSTextStorage

    init() {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: .zero)
        layoutManager.addTextContainer(container)
        calloutTextStorage = storage
        super.init(frame: .zero, textContainer: container)

        CalloutTextLayout.configure(self)
        drawsBackground = false
        isRichText = false
        importsGraphics = false
        allowsUndo = false
        usesFontPanel = false
        usesRuler = false
        usesFindBar = false
        focusRingType = .none
        smartInsertDeleteEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticTextCompletionEnabled = false
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        calloutTextStorage = container?.layoutManager?.textStorage ?? NSTextStorage()
        super.init(frame: frameRect, textContainer: container)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Text, caret and selection follow the text color
    func apply(textColor color: NSColor, withShadow: Bool = false) {
        textColor = color
        insertionPointColor = color
        selectedTextAttributes = [.backgroundColor: color.withAlphaComponent(0.35)]
        if withShadow {
            let shadow = NSShadow()
            shadow.shadowOffset = NSSize(width: 0, height: -1.0)
            shadow.shadowBlurRadius = 2.5
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
            typingAttributes = [.font: CalloutTextLayout.font, .foregroundColor: color, .shadow: shadow]
        } else {
            typingAttributes = [.font: CalloutTextLayout.font, .foregroundColor: color]
        }
    }

    // The app has no Edit menu, so standard editing shortcuts are mapped here
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Key equivalents are offered to every view in the window; only the focused editor acts on them
        guard window?.firstResponder === self, let command = Self.editCommand(for: event) else {
            return super.performKeyEquivalent(with: event)
        }
        return perform(command, event: event) || super.performKeyEquivalent(with: event)
    }

    enum EditCommand {
        case copy, cut, paste, selectAll
        /// ⌘Z takes back the whole session (no keystroke undo)
        case revertSession
        /// ⇧⌘Z has nothing to redo
        case none
        /// Zoom and open keep working while typing
        case forwardToPanel
    }

    private static let plainEditCommands: [String: EditCommand] = ["c": .copy, "x": .cut, "v": .paste, "a": .selectAll]
    private static let panelKeys: Set<String> = ["=", "+", "-", "_", "0", "1", "o"]

    private static let editActions: [EditCommand: (CalloutTextView) -> Void] = [
        .copy: { $0.copy(nil) },
        .cut: { $0.cut(nil) },
        .paste: { $0.pasteAsPlainText(nil) },
        .selectAll: { $0.selectAll(nil) },
        .revertSession: { $0.session?.revertCalloutSession() }
    ]

    /// The editing command of a ⌘ (or ⇧⌘) shortcut; nil for anything else, including ⌃ and ⌥ combinations
    static func editCommand(for event: NSEvent) -> EditCommand? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard isPlainCommand(flags) else { return nil }
        return editCommand(key: (event.charactersIgnoringModifiers ?? "").lowercased(), isShift: flags.contains(.shift))
    }

    /// ⌘ without ⌃ or ⌥ (⇧ allowed)
    static func isPlainCommand(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.contains(.command) && flags.isDisjoint(with: [.control, .option])
    }

    static func editCommand(key: String, isShift: Bool) -> EditCommand? {
        if key == "z" {
            return undoCommand(isShift: isShift)
        }
        return panelKeys.contains(key) ? .forwardToPanel : plainEditCommand(key: key, isShift: isShift)
    }

    static func undoCommand(isShift: Bool) -> EditCommand {
        isShift ? EditCommand.none : .revertSession
    }

    /// ⌘C / ⌘X / ⌘V / ⌘A; with ⇧ none of them
    static func plainEditCommand(key: String, isShift: Bool) -> EditCommand? {
        isShift ? nil : plainEditCommands[key]
    }

    /// False when the shortcut is not handled here (a panel key outside an editor panel)
    private func perform(_ command: EditCommand, event: NSEvent) -> Bool {
        if command == .forwardToPanel {
            return forwardToPanel(event)
        }
        Self.editActions[command]?(self)
        return true
    }

    private func forwardToPanel(_ event: NSEvent) -> Bool {
        guard let panel = window as? EditorPanel else { return false }
        panel.keyDown(with: event)
        return true
    }

    override func magnify(with event: NSEvent) {
        if let canvas = superview as? EditorCanvasView {
            canvas.magnify(with: event)
        } else {
            super.magnify(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            (window as? EditorPanel)?.handleZoomWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }
}
