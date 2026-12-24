import DeskCore
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Only indirect pointer events are claimed here. Hand input continues to the parent
/// SwiftUI gestures; a physical button starts dragging immediately, without a hold.
@MainActor
struct HardwarePointerInput: UIViewRepresentable {
    let model: DeskClientModel
    let displayID: UInt32
    let imageSize: CGSize
    let onSelectScreen: () -> Void

    func makeUIView(context: Context) -> HardwarePointerView { HardwarePointerView() }

    func updateUIView(_ view: HardwarePointerView, context: Context) {
        view.configure(pointer: model.pointer, displayID: displayID, imageSize: imageSize,
                       beforeClick: { model.cancelKeyboardInput() }, onSelectScreen: onSelectScreen)
    }

    static func dismantleUIView(_ view: HardwarePointerView, coordinator: ()) { view.endSession() }
}

/// Coordinates native recognizer callbacks with the existing token-scoped pointer owner.
/// Kept separate from UIKit so cancellation, geometry and rival-window races are testable.
@MainActor
final class HardwarePointerSession {
    enum Button { case primary, secondary }
    let pointer: PointerInput
    let displayID: UInt32
    let motionToken = UUID()
    var beforeClick: () -> Void = {}
    var onSelectScreen: () -> Void = {}
    private var press: (token: UUID, button: Button, start: CGPoint, last: CGPoint)?

    init(pointer: PointerInput, displayID: UInt32) {
        self.pointer = pointer
        self.displayID = displayID
    }

    @discardableResult
    func begin(_ button: Button, at point: CGPoint) -> Bool {
        cancel()
        guard pointer.canPerformDiscreteAction, pointer.canControl(displayID), Self.valid(point) else { return false }
        let token = UUID()
        press = (token, button, point, point)
        // A secondary press reserves the same global owner without holding a left
        // button. Revocation retires its token just like a primary drag, so an old
        // mouse-up cannot right-click after control has been restored.
        pointer.updateGesture(token: token, displayID: displayID,
                              mode: button == .primary ? .direct : .scroll,
                              start: point, point: point, translation: .zero, beforeInput: beforeClick)
        if !pointer.ownsGesture(token) {
            press = nil
            return false
        }
        return true
    }

    func move(to point: CGPoint) {
        guard var current = press else { return }
        guard Self.valid(point) else { cancel(); return }
        current.last = point
        press = current
        if current.button == .primary {
            pointer.updateGesture(token: current.token, displayID: displayID, mode: .direct,
                                  start: current.start, point: point, translation: .zero)
        }
    }

    func end(at point: CGPoint) {
        guard let current = press else { return }
        press = nil
        guard Self.valid(point) else { pointer.cancelGesture(token: current.token); return }
        if current.button == .primary {
            let owned = pointer.ownsGesture(current.token)
            pointer.finishGesture(token: current.token, displayID: displayID, mode: .direct,
                                  start: current.start, point: point, translation: .zero)
            if owned && pointer.canControl(displayID) { onSelectScreen() }
        } else if pointer.ownsGesture(current.token) && pointer.canControl(displayID) {
            pointer.endGesture(token: current.token)
            pointer.directSecondaryClick(displayID: displayID, at: point, beforeInput: beforeClick)
            if pointer.canControl(displayID) { onSelectScreen() }
        } else {
            pointer.cancelGesture(token: current.token)
        }
    }

    func cancel() {
        if let current = press { pointer.cancelGesture(token: current.token) }
        press = nil
    }

    private static func valid(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite && (0...1).contains(point.x) && (0...1).contains(point.y)
    }
}

@MainActor
final class HardwarePointerView: UIView, UIGestureRecognizerDelegate {
    private(set) var session: HardwarePointerSession?
    private var imageSize = CGSize.zero
    private var previousSize = CGSize.zero
    private var ended = false
    private let buttons = HardwareButtonRecognizer()
    private let hover = UIHoverGestureRecognizer()
    private let wheel = UIPanGestureRecognizer()

    init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        isAccessibilityElement = false
        buttons.delegate = self
        buttons.onBegin = { [weak self] button, location in
            guard let self, self.canRoute, let point = self.normalized(location),
                  let session = self.session else { return false }
            return session.begin(button, at: point)
        }
        buttons.onMove = { [weak self] location in
            guard let self else { return }
            guard self.canRoute, let point = self.normalized(location, clamp: true) else { self.cancel(); return }
            self.session?.move(to: point)
        }
        buttons.onEnd = { [weak self] location in
            guard let self else { return }
            guard self.canRoute, let point = self.normalized(location, clamp: true) else { self.cancel(); return }
            self.session?.end(at: point)
        }
        buttons.onCancel = { [weak self] in self?.cancel() }
        addGestureRecognizer(buttons)

        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        hover.addTarget(self, action: #selector(hoverChanged(_:)))
        hover.delegate = self
        addGestureRecognizer(hover)

        // Wheel/trackpad scrolling has zero touches. Excluding touch types prevents
        // physical button drags or hand drags from being mistaken for wheel motion.
        wheel.allowedTouchTypes = []
        wheel.allowedScrollTypesMask = .all
        wheel.addTarget(self, action: #selector(wheelChanged(_:)))
        wheel.delegate = self
        addGestureRecognizer(wheel)
        NotificationCenter.default.addObserver(self, selector: #selector(windowResigned(_:)),
                                              name: UIWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(sceneDeactivated(_:)),
                                              name: UIScene.willDeactivateNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func configure(pointer: PointerInput, displayID: UInt32, imageSize: CGSize,
                   beforeClick: @escaping () -> Void, onSelectScreen: @escaping () -> Void) {
        guard !ended else { return }
        if session?.pointer !== pointer || session?.displayID != displayID || self.imageSize != imageSize {
            cancel()
            session = HardwarePointerSession(pointer: pointer, displayID: displayID)
        }
        self.imageSize = imageSize
        session?.beforeClick = beforeClick
        session?.onSelectScreen = onSelectScreen
    }

    func endSession() {
        cancel()
        ended = true
        session = nil
        NotificationCenter.default.removeObserver(self)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if previousSize != bounds.size { cancel(); previousSize = bounds.size }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { cancel() }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // UIKit hit testing must match SwiftUI's image-only content shape. A wheel
        // gesture beginning in a letterbox must not accumulate travel for the Mac.
        !ended && normalized(point) != nil
    }

    private var canRoute: Bool {
        !ended && window?.isKeyWindow == true && window?.windowScene?.activationState == .foregroundActive
    }

    private func normalized(_ location: CGPoint, clamp: Bool = false) -> CGPoint? {
        DisplayGeometry.normalized(location, in: bounds.size, image: imageSize, clampToImage: clamp)
    }

    private func cancel() {
        session?.cancel()
        if let session { session.pointer.cancelHardwareMotion(token: session.motionToken) }
    }

    @objc private func windowResigned(_ notification: Notification) {
        if let changed = notification.object as? UIWindow, changed === window { cancel() }
    }

    @objc private func sceneDeactivated(_ notification: Notification) {
        if let changed = notification.object as? UIScene, changed === window?.windowScene { cancel() }
    }

    @objc private func hoverChanged(_ recognizer: UIHoverGestureRecognizer) {
        guard canRoute, let session else { cancel(); return }
        switch recognizer.state {
        case .began, .changed:
            guard let point = normalized(recognizer.location(in: self)) else { return }
            session.pointer.hoverPointer(token: session.motionToken, displayID: session.displayID, at: point)
        case .ended, .cancelled, .failed:
            session.pointer.cancelHardwareMotion(token: session.motionToken)
        default: break
        }
    }

    @objc private func wheelChanged(_ recognizer: UIPanGestureRecognizer) {
        guard canRoute, let session else { cancel(); return }
        if recognizer.state == .cancelled || recognizer.state == .failed { cancel(); return }
        let delta = recognizer.translation(in: self)
        if recognizer.state == .began || recognizer.state == .changed || recognizer.state == .ended {
            recognizer.setTranslation(.zero, in: self)
        }
        guard let point = normalized(recognizer.location(in: self)) else {
            if recognizer.state == .ended { session.pointer.finishHardwareScroll(token: session.motionToken) }
            return
        }
        session.pointer.scrollPointer(token: session.motionToken, displayID: session.displayID, at: point,
                                      delta: CGSize(width: delta.x, height: delta.y))
        if recognizer.state == .ended { session.pointer.finishHardwareScroll(token: session.motionToken) }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        touch.type == .indirectPointer
    }
}

/// Claims primary/secondary mouse buttons on down, before a SwiftUI hold/pan can
/// reinterpret them. The Mac derives double/triple-click counts from these real pairs.
@MainActor
final class HardwareButtonRecognizer: UIGestureRecognizer {
    var onBegin: ((HardwarePointerSession.Button, CGPoint) -> Bool)?
    var onMove: ((CGPoint) -> Void)?
    var onEnd: ((CGPoint) -> Void)?
    var onCancel: (() -> Void)?
    private var trackedTouch: UITouch?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        cancelsTouchesInView = true
    }

    convenience init() { self.init(target: nil, action: nil) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let trackedTouch {
            for touch in touches where touch !== trackedTouch { ignore(touch, for: event) }
            return
        }
        guard let touch = touches.first, touch.type == .indirectPointer,
              event.buttonMask == .primary || event.buttonMask == .secondary else { state = .failed; return }
        for other in touches where other !== touch { ignore(other, for: event) }
        let button: HardwarePointerSession.Button = event.buttonMask == .secondary ? .secondary : .primary
        guard onBegin?(button, touch.location(in: view)) == true else { state = .failed; return }
        trackedTouch = touch
        state = .began
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = trackedTouch, touches.contains(touch) else { return }
        state = .changed
        onMove?(touch.location(in: view))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = trackedTouch, touches.contains(touch) else { return }
        trackedTouch = nil
        onEnd?(touch.location(in: view))
        state = .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        trackedTouch = nil
        onCancel?()
        state = .cancelled
    }

    override func reset() {
        if trackedTouch != nil { onCancel?() }
        trackedTouch = nil
        super.reset()
    }
}
