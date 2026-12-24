import ApplicationServices
import DeskCore
import Foundation

/// Content-free identity and geometry. No AX value, selected text, title or description is read.
struct KeyboardFocusMetadata: Sendable, Equatable {
    let elementID: UUID
    let frame: CGRect
}

/// AX calls run on this actor's executor, never the UI actor. Every IPC has a short timeout.
actor SystemKeyboardFocusProbe {
    private var previousElement: AXUIElement?
    private var previousID = UUID()

    func read() -> KeyboardFocusMetadata? {
        guard AXIsProcessTrusted() else { return clear() }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.03)
        guard let app = attribute(system, kAXFocusedApplicationAttribute),
              CFGetTypeID(app) == AXUIElementGetTypeID() else { return clear() }
        let application = unsafeBitCast(app, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(application, 0.03)
        guard let focused = attribute(application, kAXFocusedUIElementAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return clear() }
        let element = unsafeBitCast(focused, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.03)
        guard let role = attribute(element, kAXRoleAttribute) as? String,
              [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role),
              (attribute(element, kAXEnabledAttribute) as? Bool) == true else { return clear() }
        // Ask whether editing is allowed, without ever retrieving the value (including passwords).
        var editable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &editable) == .success,
              editable.boolValue,
              let rawPosition = attribute(element, kAXPositionAttribute),
              let rawSize = attribute(element, kAXSizeAttribute),
              CFGetTypeID(rawPosition) == AXValueGetTypeID(), CFGetTypeID(rawSize) == AXValueGetTypeID() else { return clear() }
        let position = unsafeBitCast(rawPosition, to: AXValue.self)
        let size = unsafeBitCast(rawSize, to: AXValue.self)
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &point), AXValueGetValue(size, .cgSize, &dimensions),
              point.x.isFinite, point.y.isFinite, dimensions.width.isFinite, dimensions.height.isFinite,
              dimensions.width > 0, dimensions.height > 0 else { return clear() }
        if previousElement.map({ CFEqual($0, element) }) != true { previousID = UUID() }
        previousElement = element
        return KeyboardFocusMetadata(elementID: previousID, frame: CGRect(origin: point, size: dimensions))
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private func clear() -> KeyboardFocusMetadata? { previousElement = nil; return nil }
}

/// Selection arms one positive result. Subsequent polls only retain or dismiss that result.
/// A generation fences late AX replies after disconnect, revocation, or a newer selection.
@MainActor
final class KeyboardFocusMonitor {
    typealias Provider = @Sendable () async -> KeyboardFocusMetadata?
    private let provider: Provider
    private let now: () -> TimeInterval
    private let emit: (DeskMessage) -> Void
    private var generation: UInt64 = 0
    private var inFlight = false
    private var probeTask: Task<Void, Never>?
    private var pending: (display: DisplayInfo, point: CGPoint, due: TimeInterval)?
    private var active: (display: DisplayInfo, metadata: KeyboardFocusMetadata, focusID: UUID)?
    private var nextPoll: TimeInterval = 0

    init(provider: @escaping Provider, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         emit: @escaping (DeskMessage) -> Void) {
        self.provider = provider; self.now = now; self.emit = emit
    }

    func selected(_ display: DisplayInfo, at point: CGPoint) {
        generation &+= 1
        pending = (display, point, now() + 0.15)
    }

    func reset() {
        generation &+= 1
        pending = nil
        dismiss()
    }

    func tick() {
        guard !inFlight else { return }
        let selectionPoint: CGPoint?
        let display: DisplayInfo
        if let pending {
            guard now() >= pending.due else { return }
            selectionPoint = pending.point; display = pending.display
            self.pending = nil
        } else if let active, now() >= nextPoll {
            selectionPoint = nil; display = active.display
        } else { return }
        let token = generation
        inFlight = true
        probeTask = Task { [weak self, provider] in
            let result = await provider()
            guard let self else { return }
            self.inFlight = false
            guard self.generation == token else { return }
            self.accept(result, display: display, selectionPoint: selectionPoint)
        }
    }

    /// Lets deterministic harnesses await a synthetic probe without polling wall-clock time.
    func waitForPendingProbe() async { await probeTask?.value }

    private func accept(_ result: KeyboardFocusMetadata?, display: DisplayInfo, selectionPoint: CGPoint?) {
        nextPoll = now() + 0.5
        let bounds = CGRect(x: display.originX, y: display.originY, width: display.pointWidth, height: display.pointHeight)
        guard let result, display.isValid, !bounds.intersection(result.frame).isNull else { dismiss(); return }
        if let selectionPoint, !result.frame.contains(selectionPoint) { dismiss(); return }
        if let active, active.display.id == display.id, active.metadata.elementID == result.elementID,
           selectionPoint == nil { return }
        // A poll can dismiss but never open. Explicit reselection gets a new intent token so a
        // manually dismissed keyboard can reopen; replacing a positive needs no intervening close.
        guard selectionPoint != nil else { dismiss(); return }
        let focusID = UUID()
        active = (display, result, focusID)
        emit(DeskMessage(kind: "keyboardFocus", displayID: display.id,
                         focusID: focusID.uuidString, textInputFocused: true))
    }

    private func dismiss() {
        guard let active else { return }
        self.active = nil
        emit(DeskMessage(kind: "keyboardFocus", displayID: active.display.id,
                         focusID: active.focusID.uuidString, textInputFocused: false))
    }
}
