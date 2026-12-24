import SwiftUI
import UIKit

/// A native live keyboard for the keyboard popover. The caller supplies the current scene,
/// connection, control and frame-freshness gate and keeps the final gate in its callbacks.
/// Renew `focusRequest` only for an intentional opening or refocus; view updates never renew
/// it. Committed text goes straight to the Mac rather than becoming a second local document.
@MainActor
struct RemoteKeyboardInput: UIViewRepresentable {
    let isEnabled: Bool
    let focusRequest: UUID
    let onText: (String) -> Bool
    let onKey: (String) -> Void
    var onCancel: () -> Void = {}
    var commands: RemoteKeyboardCommands? = nil
    var destinationID: UInt32? = nil
    var extendedKeysEnabled = false
    var hardwareOnly = false
    var allowsDirectHitTesting = true
    var onWindowFocusLost: () -> Void = {}
    var onLocalTextChanged: (Bool) -> Void = { _ in }

    func makeUIView(context: Context) -> RemoteKeyboardTextView {
        let view = RemoteKeyboardTextView()
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: RemoteKeyboardTextView, context: Context) {
        if view.commandRouter !== commands {
            view.commandRouter?.detach(view)
            commands?.attach(view)
        }
        view.configure(isEnabled: isEnabled, focusRequest: focusRequest,
                       onText: onText, onKey: onKey, onCancel: onCancel,
                       destinationID: destinationID, extendedKeysEnabled: extendedKeysEnabled,
                       hardwareOnly: hardwareOnly, allowsDirectHitTesting: allowsDirectHitTesting,
                       onWindowFocusLost: onWindowFocusLost,
                       onLocalTextChanged: onLocalTextChanged)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: RemoteKeyboardTextView, context: Context) -> CGSize? {
        // Scrollable UITextViews report no intrinsic vertical size; return the proposed
        // dimensions directly so SwiftUI does not cycle on contentSize inside a ScrollView.
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 240, height: 120))
    }

    static func dismantleUIView(_ view: RemoteKeyboardTextView, coordinator: ()) {
        view.commandRouter?.detach(view)
        view.endInputSession()
    }
}

/// A panel's buttons use the same native receiver as hardware keys, so they cannot overtake
/// an edit that the delivery queue has not admitted. The receiver is never retained here.
@MainActor
final class RemoteKeyboardCommands: ObservableObject {
    @Published private(set) var hasUnsentText = false
    private weak var receiver: RemoteKeyboardTextView?

    func attach(_ view: RemoteKeyboardTextView) {
        receiver?.commandRouter = nil
        receiver = view
        view.commandRouter = self
        updateRetryAvailability()
    }

    func detach(_ view: RemoteKeyboardTextView) {
        guard receiver === view else { return }
        receiver = nil
        view.commandRouter = nil
        updateRetryAvailability()
    }

    /// Lifecycle callbacks run during view updates. Publish only if needed, on
    /// the next actor turn, checking the latest receiver rather than its old edit.
    fileprivate func updateRetryAvailability() {
        guard hasUnsentText != (receiver?.hasRejectedEdit == true) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let available = self.receiver?.hasRejectedEdit == true
            if self.hasUnsentText != available { self.hasUnsentText = available }
        }
    }

    func send(_ key: String) { receiver?.sendRemoteKey(key) }
    func retryRemainingText() { receiver?.retryRemainingText() }
}

/// `UITextView` owns marked text and keyboard layout handling. In particular, no physical
/// `pressesBegan` handler also forwards characters: ordinary physical and software typing
/// reach the same `UITextInput` path exactly once.
@MainActor
class RemoteKeyboardTextView: UITextView, UITextViewDelegate {
    weak var commandRouter: RemoteKeyboardCommands?
    /// Rejects pointer/touch hit testing while keeping `isUserInteractionEnabled` true so a
    /// collapsed physical-keyboard receiver can remain first responder in the key window.
    var allowsDirectHitTesting = true
    fileprivate private(set) var hasRejectedEdit = false {
        didSet {
            if oldValue != hasRejectedEdit { commandRouter?.updateRetryAvailability() }
        }
    }
    private var inputIsEnabled = false
    private var inputHasEnded = false
    private var focusRequest: UUID?
    private var destinationID: UInt32?
    private var attemptedFocusRequest: UUID?
    private var pendingFocus: Task<Void, Never>?
    private var mutationDepth = 0
    private var onText: ((String) -> Bool)?
    private var onKey: ((String) -> Void)?
    private var onCancel: (() -> Void)?
    private var onWindowFocusLost: (() -> Void)?
    private var onLocalTextChanged: ((Bool) -> Void)?
    private var extendedKeysEnabled = false
    private var hardwareOnly = false
    private var consumedForwardDeletePresses: Set<UIPress> = []
    private var forwardDeleteGeneration = UUID()
    private var forwardDeleteRepeat: Task<Void, Never>?
    private var forwardDeleteIsHeld = false
    private let placeholder = UILabel()

    private static let commands: [(input: String, modifiers: UIKeyModifierFlags, key: String)] = [
        ("\t", [], "tab"), (UIKeyCommand.inputEscape, [], "escape"),
        (UIKeyCommand.inputLeftArrow, [], "left"), (UIKeyCommand.inputRightArrow, [], "right"),
        (UIKeyCommand.inputUpArrow, [], "up"), (UIKeyCommand.inputDownArrow, [], "down"),
        ("c", .command, "cmd+c"), ("v", .command, "cmd+v"),
        ("a", .command, "cmd+a"), ("z", .command, "cmd+z"),
        ("z", [.command, .shift], "cmd+shift+z"), (" ", .command, "cmd+space")
    ]

    private static let extendedCommands: [(input: String, modifiers: UIKeyModifierFlags, key: String)] = {
        var values: [(String, UIKeyModifierFlags, String)] = [
            ("x", .command, "cmd+x"), ("s", .command, "cmd+s"), ("f", .command, "cmd+f"),
            ("\t", .shift, "shift+tab"),
            (UIKeyCommand.inputHome, [], "home"), (UIKeyCommand.inputEnd, [], "end"),
            (UIKeyCommand.inputPageUp, [], "pageUp"), (UIKeyCommand.inputPageDown, [], "pageDown"),
            ("\u{8}", .alternate, "option+backspace"), ("\u{8}", .command, "cmd+backspace")
        ]
        let arrows = [(UIKeyCommand.inputLeftArrow, "left"), (UIKeyCommand.inputRightArrow, "right"),
                      (UIKeyCommand.inputUpArrow, "up"), (UIKeyCommand.inputDownArrow, "down")]
        let modifiers: [(UIKeyModifierFlags, String)] = [
            (.shift, "shift+"), (.alternate, "option+"), ([.alternate, .shift], "option+shift+"),
            (.command, "cmd+"), ([.command, .shift], "cmd+shift+")
        ]
        for (input, key) in arrows {
            for (flags, prefix) in modifiers { values.append((input, flags, prefix + key)) }
        }
        return values
    }()

    private var availableCommands: [(input: String, modifiers: UIKeyModifierFlags, key: String)] {
        Self.commands + (extendedKeysEnabled ? Self.extendedCommands : [])
    }

    init() {
        super.init(frame: .zero, textContainer: nil)
        delegate = self
        isEditable = false
        isScrollEnabled = true
        contentInsetAdjustmentBehavior = .never
        borderStyle = .roundedRect
        font = .preferredFont(forTextStyle: .body)
        textColor = .label
        adjustsFontForContentSizeCategory = true
        textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        textContainer.lineFragmentPadding = 0
        autocapitalizationType = .none
        autocorrectionType = .no
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        keyboardType = .default
        returnKeyType = .default
        enablesReturnKeyAutomatically = false
        if #available(visionOS 2.4, *) { writingToolsBehavior = .none }
        accessibilityLabel = "Type directly on your Mac"
        accessibilityHint = "Text is sent immediately. Return and Delete act on your Mac."
        accessibilityIdentifier = "remote-keyboard-input"

        placeholder.text = "Type directly on your Mac"
        placeholder.font = font
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.textColor = .secondaryLabel
        placeholder.numberOfLines = 0
        placeholder.isAccessibilityElement = false
        placeholder.isUserInteractionEnabled = false
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholder)
        let trailing = placeholder.trailingAnchor.constraint(equalTo: frameLayoutGuide.trailingAnchor, constant: -12)
        // Avoid unsatisfiable constraints when collapsed to a 1×1 physical-keyboard sink.
        trailing.priority = .defaultHigh
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: frameLayoutGuide.leadingAnchor, constant: 12),
            trailing,
            placeholder.topAnchor.constraint(equalTo: frameLayoutGuide.topAnchor, constant: 12)
        ])

        NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey(_:)),
                                              name: UIWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey(_:)),
                                              name: UIWindow.didResignKeyNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }

    func configure(isEnabled: Bool, focusRequest: UUID,
                   onText: @escaping (String) -> Bool, onKey: @escaping (String) -> Void,
                   onCancel: @escaping () -> Void = {}, destinationID: UInt32? = nil,
                   extendedKeysEnabled: Bool = false, hardwareOnly: Bool = false,
                   allowsDirectHitTesting: Bool = true,
                   onWindowFocusLost: @escaping () -> Void = {},
                   onLocalTextChanged: @escaping (Bool) -> Void = { _ in }) {
        guard !inputHasEnded else { return }
        let destinationChanged = self.destinationID != destinationID
        let refocusing = self.focusRequest != nil && self.focusRequest != focusRequest
        if destinationChanged || refocusing {
            stopForwardDeleteRepeat()
            pendingFocus?.cancel()
            pendingFocus = nil
            // Refocusing the same explicit destination must not erase a committed edit that
            // the delivery queue rejected. Compositions and unknown/changed destinations
            // remain cancellation boundaries; accepted operations are never replayed here.
            if destinationChanged || destinationID == nil || markedTextRange != nil {
                self.onCancel?()
                cancelComposition()
            }
        }
        self.focusRequest = focusRequest
        self.destinationID = destinationID
        self.onText = onText
        self.onKey = onKey
        self.onCancel = onCancel
        self.onWindowFocusLost = onWindowFocusLost
        self.onLocalTextChanged = onLocalTextChanged
        self.extendedKeysEnabled = extendedKeysEnabled
        if !isEnabled || !extendedKeysEnabled { stopForwardDeleteRepeat() }
        if self.hardwareOnly != hardwareOnly {
            self.hardwareOnly = hardwareOnly
            // A physical receiver must never summon the software keyboard when Bluetooth
            // disconnects. Unicode/IME handling still belongs to this native UITextView.
            inputView = hardwareOnly ? UIView(frame: .zero) : nil
            if isFirstResponder { reloadInputViews() }
        }
        self.allowsDirectHitTesting = allowsDirectHitTesting
        let expectedPlaceholder = hardwareOnly ? "Physical keyboard ready" : "Type directly on your Mac"
        if placeholder.text != expectedPlaceholder { placeholder.text = expectedPlaceholder }
        if !isScrollEnabled { isScrollEnabled = true }
        // UIKit may resign automatically when editability changes. Capture the active
        // keyboard before that mutation so a forced interruption retains its intent.
        let wasFirstResponder = isFirstResponder
        if inputIsEnabled && !isEnabled { self.onCancel?() }
        inputIsEnabled = isEnabled
        if isEditable != isEnabled { isEditable = isEnabled }
        if isEnabled {
            scheduleFocusIfNeeded()
        } else {
            pendingFocus?.cancel()
            pendingFocus = nil
            // Resigning can itself commit marked text. Disable routing before asking UIKit
            // to resign, and discard it rather than replay it if control becomes available.
            if wasFirstResponder {
                // This component interrupted an active keyboard, rather than the wearer
                // dismissing it. Restore that intent when the live gate becomes available.
                attemptedFocusRequest = nil
                if isFirstResponder { _ = resignFirstResponder() }
            }
            cancelComposition()
        }
    }

    func endInputSession() {
        onCancel?()
        inputHasEnded = true
        inputIsEnabled = false
        pendingFocus?.cancel()
        pendingFocus = nil
        if isFirstResponder { _ = resignFirstResponder() }
        cancelComposition()
        consumedForwardDeletePresses.removeAll()
        if isEditable { isEditable = false }
        onText = nil
        onKey = nil
        onCancel = nil
        onWindowFocusLost = nil
        onLocalTextChanged = nil
        NotificationCenter.default.removeObserver(self)
    }

    override func resignFirstResponder() -> Bool {
        let hadMarked = markedTextRange != nil
        let wasHardwareEnabled = hardwareOnly && inputIsEnabled
        mutationDepth += 1
        let resigned = super.resignFirstResponder()
        mutationDepth -= 1
        if resigned {
            // Disable hardware routing before `isEditable` / `onWindowFocusLost` so a
            // follow-up `windowResignedKey` or nested resign cannot double-retire.
            if wasHardwareEnabled { inputIsEnabled = false }
            if hadMarked { cancelComposition() } else { stopForwardDeleteRepeat() }
            onCancel?()
            if wasHardwareEnabled {
                if isEditable { isEditable = false }
                onWindowFocusLost?()
            }
        }
        return resigned
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        allowsDirectHitTesting && super.point(inside: point, with: event)
    }

    override var canBecomeFirstResponder: Bool {
        inputIsEnabled && !inputHasEnded && super.canBecomeFirstResponder
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            onCancel?()
            pendingFocus?.cancel()
            pendingFocus = nil
            cancelComposition()
        } else {
            scheduleFocusIfNeeded()
        }
    }

    @objc private func windowBecameKey(_ notification: Notification) {
        guard let changedWindow = notification.object as? UIWindow,
              changedWindow === window else { return }
        scheduleFocusIfNeeded()
    }

    @objc private func windowResignedKey(_ notification: Notification) {
        guard let changedWindow = notification.object as? UIWindow,
              changedWindow === window else { return }
        let lostHardwareFocus = hardwareOnly && inputIsEnabled
        if lostHardwareFocus { inputIsEnabled = false }
        onCancel?()
        cancelComposition()
        if lostHardwareFocus {
            isEditable = false
            onWindowFocusLost?()
        }
    }

    private func scheduleFocusIfNeeded() {
        guard inputIsEnabled, !inputHasEnded, window != nil,
              let request = focusRequest, request != attemptedFocusRequest, pendingFocus == nil else { return }
        pendingFocus = Task { @MainActor [weak self] in
            // Popover construction can attach the view before presentation finishes. Wait
            // until the next actor turn; a later key-window notification covers attachment
            // to a window that is not active yet.
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.pendingFocus = nil
            guard self.inputIsEnabled, !self.inputHasEnded,
                  self.focusRequest == request, self.window?.isKeyWindow == true,
                  self.attemptedFocusRequest != request else { return }
            // UIKit can refuse during presentation. Consume the intent only on success;
            // a later configure/key-window event may retry, without a polling focus loop.
            if self.isFirstResponder || self.becomeFirstResponder() {
                self.attemptedFocusRequest = request
            }
        }
    }

    override func insertText(_ text: String) {
        guard inputIsEnabled, !inputHasEnded else { return }
        mutationDepth += 1
        super.insertText(text)
        mutationDepth -= 1
        forwardCommittedText()
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        guard inputIsEnabled, !inputHasEnded else { return }
        if markedText != nil { stopForwardDeleteRepeat() }
        mutationDepth += 1
        super.setMarkedText(markedText, selectedRange: selectedRange)
        mutationDepth -= 1
        updatePlaceholder()
        // `nil` can finish an input method's composition, while an empty marked string is
        // still provisional. `markedTextRange` remains the authority for the distinction.
        if markedText == nil { forwardCommittedText() }
    }

    override func unmarkText() {
        mutationDepth += 1
        super.unmarkText()
        mutationDepth -= 1
        forwardCommittedText()
    }

    override func replace(_ range: UITextRange, withText text: String) {
        guard inputIsEnabled, !inputHasEnded else { return }
        mutationDepth += 1
        super.replace(range, withText: text)
        mutationDepth -= 1
        forwardCommittedText()
    }

    override func deleteBackward() {
        guard inputIsEnabled, !inputHasEnded else { return }
        if markedTextRange != nil || !(text ?? "").isEmpty {
            // Deleting a composing character edits the native candidate, not the Mac.
            mutationDepth += 1
            super.deleteBackward()
            mutationDepth -= 1
            forwardCommittedText()
        } else {
            onKey?("backspace")
        }
    }

    func textViewShouldBeginEditing(_ textView: UITextView) -> Bool {
        inputIsEnabled && !inputHasEnded
    }

    func textViewDidChange(_ textView: UITextView) { forwardCommittedText() }

    // UIKit's inputDelete string is Backspace on visionOS. Use the unambiguous physical
    // HID code only for Forward Delete; all characters, Backspace and IME input still
    // pass through UITextInput. A press claimed at began stays ours through end/cancel,
    // even if control or composition changes before its matching release arrives.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = presses
        for press in presses {
            if consumedForwardDeletePresses.contains(press) {
                unhandled.remove(press)
            } else if let key = press.key, key.keyCode == .keyboardDeleteForward,
                      key.modifierFlags.intersection([.shift, .control, .alternate, .command]).isEmpty,
                      canSendHeldForwardDelete {
                let startsPhysicalPress = consumedForwardDeletePresses.isEmpty
                consumedForwardDeletePresses.insert(press)
                unhandled.remove(press)
                if startsPhysicalPress { beginForwardDelete() }
            }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = presses.subtracting(consumedForwardDeletePresses)
        if !unhandled.isEmpty { super.pressesChanged(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = finishForwardDeletePresses(presses)
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = finishForwardDeletePresses(presses)
        if !unhandled.isEmpty { super.pressesCancelled(unhandled, with: event) }
    }

    private var canSendHeldForwardDelete: Bool {
        inputIsEnabled && !inputHasEnded && extendedKeysEnabled && markedTextRange == nil
            && isFirstResponder && window?.isKeyWindow == true
    }

    private func finishForwardDeletePresses(_ presses: Set<UIPress>) -> Set<UIPress> {
        let consumed = presses.intersection(consumedForwardDeletePresses)
        let unhandled = presses.subtracting(consumed)
        consumedForwardDeletePresses.subtract(consumed)
        if !consumed.isEmpty { stopForwardDeleteRepeat() }
        return unhandled
    }

    private func beginForwardDelete() {
        forwardDeleteIsHeld = true
        let generation = forwardDeleteGeneration
        sendRemoteKey("delete")
        guard generation == forwardDeleteGeneration, canSendHeldForwardDelete else { return }
        // Raw press callbacks do not provide text-system key repetition. One bounded repeat
        // task owns the held special key; additional began/changed callbacks cannot double it.
        forwardDeleteRepeat = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            for _ in 0..<600 {
                guard !Task.isCancelled, self?.repeatForwardDelete(generation: generation) == true else { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if self?.forwardDeleteGeneration == generation { self?.stopForwardDeleteRepeat() }
        }
    }

    private func repeatForwardDelete(generation: UUID) -> Bool {
        guard generation == forwardDeleteGeneration, forwardDeleteIsHeld, canSendHeldForwardDelete else { return false }
        // A rejected local edit must remain recoverable; holding Delete cannot periodically
        // reattempt and then erase it when queue admission later becomes available.
        guard (text ?? "").isEmpty else { return false }
        sendRemoteKey("delete")
        return generation == forwardDeleteGeneration && canSendHeldForwardDelete
    }

    private func stopForwardDeleteRepeat() {
        forwardDeleteGeneration = UUID()
        forwardDeleteIsHeld = false
        forwardDeleteRepeat?.cancel()
        forwardDeleteRepeat = nil
        // Keep consumed press identities until their release so UIKit never receives an
        // unmatched key-up after a scene/permission/IME boundary cancels the timer.
    }

    private func forwardCommittedText() {
        updatePlaceholder()
        guard mutationDepth == 0, inputIsEnabled, !inputHasEnded,
              markedTextRange == nil, let committed = text, !committed.isEmpty else { return }
        // The delivery queue accepts the entire edit or none of it. Retain rejected text so
        // a full queue or unavailable companion cannot silently erase the wearer's paste.
        mutationDepth += 1
        let accepted = onText?(committed) == true
        mutationDepth -= 1
        if accepted {
            clearLocalText()
        } else {
            hasRejectedEdit = !(text ?? "").isEmpty && markedTextRange == nil
        }
    }

    /// Only a never-admitted edit is eligible for another attempt. An in-flight
    /// operation with an uncertain outcome must never be retried by this button.
    func retryRemainingText() {
        guard hasRejectedEdit else { return }
        forwardCommittedText()
    }

    override var keyCommands: [UIKeyCommand]? {
        guard inputIsEnabled, !inputHasEnded else { return [] }
        // Candidate selection keys belong to the input method until it commits. Return and
        // Backspace always use UIKit's text-input path, avoiding duplicate hardware input.
        guard markedTextRange == nil else { return super.keyCommands }
        return availableCommands.map { definition in
            let command = UIKeyCommand(title: definition.key, action: #selector(relayCommand(_:)),
                                       input: definition.input, modifierFlags: definition.modifiers,
                                       propertyList: definition.key)
            command.wantsPriorityOverSystemBehavior = true
            command.allowsAutomaticMirroring = false
            return command
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        // No local copy/paste/select-all menu: its clipboard and selection would act on the
        // empty keyboard sink instead of the remote focused application.
        action == #selector(relayCommand(_:)) && inputIsEnabled && !inputHasEnded && markedTextRange == nil
    }

    @objc private func relayCommand(_ command: UIKeyCommand) {
        guard inputIsEnabled, !inputHasEnded, markedTextRange == nil,
              let definition = availableCommands.first(where: {
                  $0.input == command.input && $0.modifiers == command.modifierFlags
              }) else { return }
        sendRemoteKey(definition.key)
    }

    func sendRemoteKey(_ key: String) {
        guard inputIsEnabled, !inputHasEnded else { return }
        // These two keys edit a local candidate or retained edit before acting on the Mac,
        // exactly like UIKit's physical and software text-input paths.
        if key == "backspace" { deleteBackward(); return }
        if key == "return" { insertText("\n"); return }
        guard markedTextRange == nil,
              availableCommands.contains(where: { $0.key == key }) || (extendedKeysEnabled && key == "delete") else { return }
        let destination = focusRequest
        forwardCommittedText()
        guard inputIsEnabled, !inputHasEnded, focusRequest == destination,
              markedTextRange == nil, (text ?? "").isEmpty else { return }
        onKey?(key)
    }

    private func cancelComposition() {
        stopForwardDeleteRepeat()
        mutationDepth += 1
        super.unmarkText()
        text = ""
        mutationDepth -= 1
        updatePlaceholder()
    }

    private func clearLocalText() {
        mutationDepth += 1
        text = ""
        mutationDepth -= 1
        updatePlaceholder()
    }

    private func updatePlaceholder() {
        let hasText = !(text ?? "").isEmpty
        placeholder.isHidden = hasText
        if !hasText || markedTextRange != nil { hasRejectedEdit = false }
        onLocalTextChanged?(hasText)
    }
}
