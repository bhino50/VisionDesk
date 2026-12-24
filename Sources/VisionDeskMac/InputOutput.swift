import AppKit
import ApplicationServices
import Carbon.HIToolbox
import DeskCore

/// Answers "may this process post input events right now", caching only the expensive half.
///
/// Measured on this Mac (`evidence/input-preflight-latency-2026-10-04.txt`),
/// `CGPreflightPostEventAccess()` costs about 7.41ms at the median and 9.41ms at the 95th
/// percentile, while a warm `AXIsProcessTrusted()` costs about 0.00033ms. Every input event
/// asks for permission twice, once in `CompanionModel.receive` before the event is counted and
/// again in `InputOutput.apply` before it is posted, so the preflight alone spent roughly 15ms
/// of main-actor time per event, against a rate limit that admits 240 events a second.
///
/// So a preflight answer is reused for at most `maximumAge`. That collapses the duplicate pair
/// into one call and bounds a burst to one preflight per window. Quartz stays authoritative:
/// nothing here grants anything, the window is short, Accessibility trust is read on every
/// call, and a cached answer is dropped the moment that trust is gone.
struct InputPermissionCache {
    /// Longest a preflight answer may be reused. Deliberately short, because this is also the
    /// window in which a change only the preflight can report may still be served stale.
    static let maximumAge: TimeInterval = 0.25

    private let isTrusted: () -> Bool
    private let canPostEvents: () -> Bool
    private let now: () -> TimeInterval
    private var cached: (isAllowed: Bool, at: TimeInterval)?

    /// Defaults to the two live Quartz probes and the monotonic clock the rest of this file
    /// already uses. Checks inject fakes, so none of this depends on the running Mac's grants.
    init(isTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
         canPostEvents: @escaping () -> Bool = { CGPreflightPostEventAccess() },
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.isTrusted = isTrusted
        self.canPostEvents = canPostEvents
        self.now = now
    }

    /// Reads Accessibility trust every time and the event-post preflight at most once per
    /// `maximumAge`. A denial is cached like a grant, so a run without permission does not pay
    /// the preflight per event either; `InputOutput.requestPermission()` invalidates around the
    /// prompt so a grant the person just gave is never hidden behind a cached denial.
    mutating func isAllowed() -> Bool {
        // Cheap, and the one answer that must never be stale: losing Accessibility has to fail
        // the very next event rather than whenever the window happens to end.
        guard isTrusted() else {
            cached = nil
            return false
        }
        let stamp = now()
        if let entry = cached {
            // Zero age is the duplicate pair this exists for. A clock that read backwards
            // expires the entry instead of extending it.
            let age = stamp - entry.at
            if age >= 0, age < Self.maximumAge { return entry.isAllowed }
        }
        let isAllowed = canPostEvents()
        cached = (isAllowed: isAllowed, at: stamp)
        return isAllowed
    }

    /// Drops any cached preflight, so the next `isAllowed()` asks Quartz again.
    mutating func invalidate() { cached = nil }
}

/// Preserve small continuous scroll deltas across packets instead of rounding each away.
/// The remainder stays within half a pixel, so this never becomes an input backlog.
struct ScrollRemainder {
    private var x: Double = 0
    private var y: Double = 0
    mutating func take(x deltaX: Double?, y deltaY: Double?) -> (x: Int32, y: Int32) {
        func step(_ delta: Double?, remainder: inout Double) -> Int32 {
            // A half-pixel remainder belongs to the next movement on this axis.
            // Rounding it again on a zero delta would alternate between -1 and +1.
            guard let delta, delta.isFinite, delta != 0 else { return 0 }
            let sum = min(2_000, max(-2_000, delta)) + remainder
            let rounded = min(2_000, max(-2_000, sum.rounded()))
            remainder = sum - rounded
            // Saturation must not leave a large stored delta to leak into a later gesture.
            remainder = min(0.5, max(-0.5, remainder))
            return Int32(rounded)
        }
        return (step(deltaX, remainder: &x), step(deltaY, remainder: &y))
    }
}

/// Posts Quartz events for the `input` messages the headset sends.
///
/// The macOS event conventions below are adapted from the MIT-licensed Enigo component
/// vendored in RustDesk (`libs/enigo`, crate `enigo` 0.0.14, Copyright (c) 2017 pythoneer),
/// read at `rustdesk/rustdesk` commit `e5bc204fe4dacc4db9c3cdb1f1338813986c89e7`. No Rust
/// source is copied; this is a Swift reimplementation of the observable behavior. The MIT
/// text is preserved verbatim in `docs/third-party/ENIGO-LICENSE.txt`, and the per-behavior
/// mapping, the AGPL boundary for the rest of RustDesk, and the residual limits are recorded
/// in `docs/RUSTDESK_INPUT.md`.
///
/// Every path requires Accessibility at use time. Posting a CGEvent reports no delivery
/// status, so "posted" here only ever means constructed and handed to the HID tap.
@MainActor
final class InputOutput {
    /// Enigo builds its source with `CGEventSourceStateID::CombinedSessionState`, which
    /// describes the session including synthesized input rather than the raw hardware.
    private let source = CGEventSource(stateID: .combinedSessionState)

    /// Our own record of the left button. Set only once a down event actually exists, so a
    /// construction failure can never be counted as a held button.
    private var held = false
    private var clickCount: Int64 = 1
    private var clickDown: (point: CGPoint, at: TimeInterval)?
    private var completedClick: (point: CGPoint, at: TimeInterval, count: Int64)?
    private var clickDisplay: (id: UInt32, bounds: CGRect)?
    // Quartz coordinates are points. A small tolerance accommodates spatial pinch jitter.
    private static let clickDistance: CGFloat = 4


    /// The last point an event was posted at, so a release never has to fall back to (0, 0).
    private var lastPoint: CGPoint?
    private var scrollRemainder = ScrollRemainder()
    private var scrollDisplay: UInt32?

    private(set) var dragStarted: TimeInterval?

    /// Shared by every caller, so the pair of checks each event makes costs one preflight.
    private var permission = InputPermissionCache()

    /// A source tag lets the opt-in local diagnostic distinguish our posted events from a
    /// person's hardware input. Remote messages cannot set it. Checks pass a permission cache with
    /// fake probes, so they never depend on this Mac's own grants.
    private let eventSink: (CGEvent) -> Void
    private let displayBounds: (UInt32) -> CGRect?
    private let uptime: () -> TimeInterval
    private var workBudget = InputWorkBudget()
    private var cachedLetterLayout: (id: String, keyboardType: UInt32, codes: [Character: CGKeyCode])?

    init(diagnosticTag: Int64 = 0, permission: InputPermissionCache = InputPermissionCache(),
         eventSink: @escaping (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) },
         displayBounds: @escaping (UInt32) -> CGRect? = { InputOutput.isOnlineDisplay($0) ? CGDisplayBounds($0) : nil },
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.eventSink = eventSink
        self.displayBounds = displayBounds
        self.uptime = uptime
        self.permission = permission
        source?.userData = diagnosticTag
    }
    func setDiagnosticTag(_ tag: Int64) { source?.userData = tag }

    /// Still `AXIsProcessTrusted() && CGPreflightPostEventAccess()`, except the preflight half
    /// may be answered from the last one inside `InputPermissionCache.maximumAge`. Reading this
    /// can therefore call Quartz, exactly as it always could.
    var hasPermission: Bool { permission.isAllowed() }

    /// Invalidates on both sides of the prompt: before, so nothing reuses an answer taken
    /// moments before the person was asked, and after, so a grant made during the prompt is
    /// visible to the very next check rather than up to a window later.
    func requestPermission() {
        permission.invalidate()
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        permission.invalidate()
    }

    /// Always posts the matching up while `held`, then clears the hold unconditionally so the
    /// watchdog can never be left waiting on a drag that has already ended.
    func release() {
        if held { post(.leftMouseUp, point: currentPoint(), clickCount: clickCount) }
        clearHold()
    }

    private func clearHold() {
        resetClicks()
        held = false
        dragStarted = nil
        scrollRemainder = ScrollRemainder(); scrollDisplay = nil
    }

    enum ApplicationResult: String { case posted, busy, rejected, uncertain }

    @discardableResult
    func apply(_ message: DeskMessage) -> ApplicationResult {
        guard message.isValid, message.kind == "input" else { return .rejected }
        let allowed = hasPermission
        let id = message.displayID
        let bounds = allowed ? id.flatMap(displayBounds).flatMap({ Self.isValidBounds($0) ? $0 : nil }) : nil
        guard allowed, let id, let bounds else {
            if message.action == "leftUp", held {
                if allowed { release() } else { clearHold() }
            }
            return .rejected
        }
        // Reserve the entire operation before constructing/posting any events, so rejected
        // text cannot be partially typed and click/key pairs cannot be left half-finished.
        let chunks = message.action == "text" ? Self.textChunks(message.text ?? "") : []
        let cost: Int
        switch message.action {
        case "text": cost = chunks.count * 2
        case "doubleClick": cost = 6 // possible drag release + move + two click pairs
        case "primaryClick": cost = 3
        case "rightClick": cost = 4
        case "leftDown", "scroll", "key": cost = 2
        case "leftUp": cost = 0 // safety release must remain available after exhaustion
        default: cost = 1
        }
        guard workBudget.reserve(cost, at: uptime()) else { return .busy }
        if clickDisplay?.id != id || clickDisplay?.bounds != bounds {
            resetClicks()
            clickDisplay = (id, bounds)
        }
        let point = Self.point(x: message.x, y: message.y, in: bounds)
        switch message.action {
        case "move":
            scrollRemainder = ScrollRemainder(); scrollDisplay = nil
            guard let point else { return .rejected }
            if held, let down = clickDown, !Self.near(down.point, point) {
                clickDown = nil
                completedClick = nil
            }
            guard post(isDragging() ? .leftMouseDragged : .mouseMoved, point: point) else { return .rejected }
        case "primaryClick", "leftDown":
            guard let point, !held else { return .rejected }
            let stamp = uptime()
            if let previous = completedClick, stamp >= previous.at,
               stamp - previous.at <= NSEvent.doubleClickInterval, Self.near(previous.point, point) {
                clickCount = min(previous.count, Int64.max - 1) + 1
            } else { clickCount = 1 }
            if message.action == "primaryClick" {
                // Construct the full pair before posting. A packet loss or
                // disconnect cannot strand a button between down and up.
                guard postAtomically([Step(.mouseMoved, point), Step(.leftMouseDown, point, .left, clickCount),
                                      Step(.leftMouseUp, point, .left, clickCount)]) else { return .rejected }
                clickDown = nil
                completedClick = (point, stamp, clickCount)
                return .posted
            }
            post(.mouseMoved, point: point)
            guard post(.leftMouseDown, point: point, clickCount: clickCount) else { return .rejected }
            clickDown = (point, stamp)
            completedClick = nil
            held = true
            dragStarted = ProcessInfo.processInfo.systemUptime
        case "leftUp":
            guard held else { return .rejected }
            let releasePoint = point ?? currentPoint()
            let stamp = uptime()
            let posted = post(.leftMouseUp, point: releasePoint, clickCount: clickCount)
            if posted,
               let down = clickDown, Self.near(down.point, releasePoint), stamp >= down.at,
               stamp - down.at <= NSEvent.doubleClickInterval {
                completedClick = (down.point, down.at, clickCount)
            } else { completedClick = nil }
            clickDown = nil
            held = false
            dragStarted = nil
            return posted ? .posted : .rejected
        case "rightClick":
            guard let point else { return .rejected }
            release()
            post(.mouseMoved, point: point)
            guard postAtomically([Step(.rightMouseDown, point, .right), Step(.rightMouseUp, point, .right)]) else { return .rejected }
        case "doubleClick":
            guard let point else { return .rejected }
            release()
            post(.mouseMoved, point: point)
            // Both halves of each pair carry the native count, including the initial click.
            guard postAtomically((1...2).flatMap { count in
                [Step(.leftMouseDown, point, .left, count), Step(.leftMouseUp, point, .left, count)]
            }) else { return .rejected }
        case "scroll":
            completedClick = nil; clickDown = nil
            if scrollDisplay != id { scrollRemainder = ScrollRemainder(); scrollDisplay = id }
            guard scroll(deltaX: message.deltaX, deltaY: message.deltaY, point: point) else { return .rejected }
        case "text":
            completedClick = nil; clickDown = nil
            for chunk in chunks {
                guard type(chunk) else { return .uncertain }
            }
        case "key":
            completedClick = nil; clickDown = nil
            guard let name = message.text, let shortcut = Self.keys[name] else { return .rejected }
            guard press(code: keyCode(for: name, fallback: shortcut.0), flags: shortcut.1) else { return .uncertain }
        default: return .rejected
        }
        return .posted
    }

    private func resetClicks() {
        completedClick = nil
        clickDown = nil
        clickCount = 1
        clickDisplay = nil
    }

    private static func near(_ a: CGPoint, _ b: CGPoint) -> Bool {
        hypot(a.x - b.x, a.y - b.y) <= clickDistance
    }

    // MARK: - Pointer

    /// Reconciles the recorded hold against the live button state the way Enigo picks its
    /// move event type, from `NSEvent.pressedMouseButtons`. This only ever retires a hold the
    /// system no longer reports; it never invents one, so a dropped event cannot leave the
    /// watchdog guarding a phantom drag. The grace window keeps a down posted microseconds
    /// ago from being retired before the HID state catches up.
    private func isDragging() -> Bool {
        guard held else { return false }
        if NSEvent.pressedMouseButtons & 1 != 0 { return true }
        guard let started = dragStarted,
              ProcessInfo.processInfo.systemUptime - started >= Self.holdReconcileGrace else { return true }
        held = false
        dragStarted = nil
        resetClicks()
        return false
    }

    private func scroll(deltaX: Double?, deltaY: Double?, point: CGPoint?) -> Bool {
        let units = scrollRemainder.take(x: deltaX, y: deltaY)
        let wheelY = units.y
        let wheelX = units.x
        guard wheelY != 0 || wheelX != 0 else { return true }
        // Enigo never moves the pointer to scroll. Only an explicitly addressed point moves it,
        // so a scroll aimed at another display cannot drag the cursor across screens.
        if let point { post(isDragging() ? .leftMouseDragged : .mouseMoved, point: point) }
        // wheel1 is vertical and wheel2 is horizontal, matching Enigo's wheel-count usage.
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: wheelY, wheel2: wheelX, wheel3: 0) else { return false }
        event.flags = []
        eventSink(event)
        return true
    }

    static let holdReconcileGrace: TimeInterval = 0.25

    /// Maps normalized coordinates onto the display's global point rectangle. `CGDisplayBounds`
    /// is the same point-space rectangle `CompanionModel` publishes as `DisplayInfo.originX`
    /// and `pointWidth`, so this agrees with `DisplayInfo.point(x:y:)`. Re-validating here keeps
    /// an unvalidated caller from pushing the pointer off every screen.
    /// `CGDisplayIsOnline` returns `1` for `kCGNullDirectDisplay` (`0`) and `-1` (truthy under
    /// `!= 0`) for invalid or disconnected display IDs on macOS 27, so match `== 1` explicitly.
    nonisolated static func isOnlineDisplay(_ id: CGDirectDisplayID) -> Bool {
        id != kCGNullDirectDisplay && CGDisplayIsOnline(id) == 1
    }

    private static func isValidBounds(_ bounds: CGRect) -> Bool {
        !bounds.isNull && !bounds.isInfinite
            && bounds.origin.x.isFinite && bounds.origin.y.isFinite
            && bounds.size.width.isFinite && bounds.size.height.isFinite
            && bounds.size.width > 0 && bounds.size.height > 0
    }

    static func point(x: Double?, y: Double?, in bounds: CGRect) -> CGPoint? {
        guard let x, let y, isNormalized(x), isNormalized(y), isValidBounds(bounds) else { return nil }
        return CGPoint(x: bounds.minX + x * max(0, bounds.width - 1),
                       y: bounds.minY + y * max(0, bounds.height - 1))
    }

    static func isNormalized(_ value: Double) -> Bool { value.isFinite && (0...1).contains(value) }

    private func currentPoint() -> CGPoint { CGEvent(source: nil)?.location ?? lastPoint ?? .zero }

    // MARK: - Keyboard

    static let maximumTextChunkUnits = 20

    /// Splits UTF-16 for `keyboardSetUnicodeString` on extended grapheme cluster boundaries.
    ///
    /// Enigo sends one event per grapheme cluster for exactly this reason (enigo-rs/enigo#68),
    /// with a standing note to batch roughly twenty units at a time. Splitting mid-cluster
    /// delivers the pieces as separate insertions: a surrogate pair becomes two replacement
    /// characters, and a combining mark, ZWJ sequence or regional-indicator flag lands as two
    /// glyphs instead of one. Batching keeps the event count down without that risk.
    static func textChunks(_ text: String) -> [[UInt16]] {
        var chunks: [[UInt16]] = []
        var current: [UInt16] = []
        for cluster in text {
            let units = Array(String(cluster).utf16)
            if units.count > maximumTextChunkUnits {
                // A cluster past the bound cannot stay whole without an unbounded payload.
                if !current.isEmpty { chunks.append(current); current = [] }
                chunks.append(contentsOf: surrogateSafeChunks(units))
                continue
            }
            if current.count + units.count > maximumTextChunkUnits {
                chunks.append(current)
                current = []
            }
            current.append(contentsOf: units)
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// Last resort for a single cluster longer than the bound: split it, but never between the
    /// halves of a surrogate pair. Backing off requires at least two units, so this terminates.
    private static func surrogateSafeChunks(_ units: [UInt16]) -> [[UInt16]] {
        var chunks: [[UInt16]] = []
        var offset = 0
        while offset < units.count {
            var end = min(offset + maximumTextChunkUnits, units.count)
            if end < units.count, end > offset + 1, (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
            chunks.append(Array(units[offset..<end]))
            offset = end
        }
        return chunks
    }

    static let keys: [String: (CGKeyCode, CGEventFlags)] = {
        var keys: [String: (CGKeyCode, CGEventFlags)] = [
            "return": (36, []), "tab": (48, []), "escape": (53, []), "backspace": (51, []), "space": (49, []),
            "left": (123, []), "right": (124, []), "down": (125, []), "up": (126, []),
            "cmd+c": (8, .maskCommand), "cmd+v": (9, .maskCommand), "cmd+a": (0, .maskCommand),
            "cmd+z": (6, .maskCommand), "cmd+shift+z": (6, [.maskCommand, .maskShift]), "cmd+space": (49, .maskCommand),
            "cmd+x": (7, .maskCommand), "cmd+s": (1, .maskCommand), "cmd+f": (3, .maskCommand),
            "shift+tab": (48, .maskShift), "delete": (117, []), "home": (115, []), "end": (119, []),
            "pageUp": (116, []), "pageDown": (121, []),
            "option+backspace": (51, .maskAlternate), "cmd+backspace": (51, .maskCommand),
            "cmd+tab": (48, .maskCommand), "cmd+shift+tab": (48, [.maskCommand, .maskShift]),
            "cmd+w": (13, .maskCommand), "cmd+t": (17, .maskCommand),
            "cmd+r": (15, .maskCommand), "cmd+l": (37, .maskCommand),
            "cmd+equal": (24, .maskCommand), "cmd+minus": (27, .maskCommand), "cmd+0": (29, .maskCommand),
            // A real arrow key also sets Fn, and macOS registers these shortcuts that way.
            "ctrl+up": (126, [.maskControl, .maskSecondaryFn]),
            "ctrl+left": (123, [.maskControl, .maskSecondaryFn]),
            "ctrl+right": (124, [.maskControl, .maskSecondaryFn])
        ]
        let modifiers: [(String, CGEventFlags)] = [
            ("shift", .maskShift), ("option", .maskAlternate),
            ("option+shift", [.maskAlternate, .maskShift]), ("cmd", .maskCommand),
            ("cmd+shift", [.maskCommand, .maskShift])
        ]
        for direction in ["left", "right", "down", "up"] {
            guard let code = keys[direction]?.0 else { continue }
            for (name, flags) in modifiers { keys[name + "+" + direction] = (code, flags) }
        }
        return keys
    }()

    private static let shortcutLetters: [String: Character] = [
        "cmd+a": "a", "cmd+s": "s", "cmd+f": "f", "cmd+z": "z",
        "cmd+shift+z": "z", "cmd+x": "x", "cmd+c": "c", "cmd+v": "v",
        "cmd+w": "w", "cmd+t": "t", "cmd+r": "r", "cmd+l": "l"
    ]
    /// Zoom keys in order of preference: German and Spanish keyboards have "+" but no plain "=".
    private static let shortcutSymbols: [String: [Character]] = ["cmd+equal": ["=", "+"], "cmd+minus": ["-"]]
    private static let mappedSymbols = Set(shortcutSymbols.values.joined())
    /// Virtual keycodes from here up are the number pad and function keys.
    private static let firstKeypadCode: CGKeyCode = 65

    /// Resolves a layout-sensitive shortcut (`cmd+a`, `cmd+equal`, etc.) against a
    /// character-to-keycode map, falling back to `fallback` when absent or layout-independent.
    static func resolvedKeyCode(for name: String, fallback: CGKeyCode,
                                letterKeyCodes: [Character: CGKeyCode]) -> CGKeyCode {
        if let symbols = shortcutSymbols[name] {
            return symbols.lazy.compactMap { letterKeyCodes[$0] }.first ?? fallback
        }
        guard let letter = shortcutLetters[name], let mapped = letterKeyCodes[letter] else { return fallback }
        return mapped
    }

    /// Scans virtual keycodes `0..<128` through a caller-supplied translator so non-QWERTY
    /// shortcut mapping can be verified without changing the running Mac's keyboard layout.
    static func buildLetterKeyCodes(translate: (CGKeyCode) -> String?) -> [Character: CGKeyCode] {
        var map: [Character: CGKeyCode] = [:]
        for raw in 0..<128 {
            let code = CGKeyCode(raw)
            guard let translated = translate(code)?.lowercased(),
                  translated.unicodeScalars.count == 1,
                  let scalar = translated.unicodeScalars.first,
                  (UInt32(0x61)...UInt32(0x7A)).contains(scalar.value)
                    || (mappedSymbols.contains(Character(scalar)) && code < firstKeypadCode) else { continue }
            let letter = Character(scalar)
            if map[letter] == nil { map[letter] = code }
        }
        return map
    }

    private func keyCode(for name: String, fallback: CGKeyCode) -> CGKeyCode {
        guard Self.shortcutLetters[name] != nil || Self.shortcutSymbols[name] != nil else { return fallback }
        return Self.resolvedKeyCode(for: name, fallback: fallback, letterKeyCodes: currentLetterKeyCodes())
    }

    private func currentLetterKeyCodes() -> [Character: CGKeyCode] {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let dataPtr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return [:] }
        let layoutID: String?
        if let idPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) {
            let ref = Unmanaged<CFTypeRef>.fromOpaque(idPtr).takeUnretainedValue()
            layoutID = CFGetTypeID(ref) == CFStringGetTypeID() ? (ref as? String) : nil
        } else {
            layoutID = nil
        }
        let keyboardType = UInt32(LMGetKbdType())
        if let layoutID, let cached = cachedLetterLayout,
           cached.id == layoutID, cached.keyboardType == keyboardType {
            return cached.codes
        }
        let dataRef = Unmanaged<CFTypeRef>.fromOpaque(dataPtr).takeUnretainedValue()
        guard CFGetTypeID(dataRef) == CFDataGetTypeID(), let data = dataRef as? Data else { return [:] }
        let codes = Self.letterKeyCodes(from: data, keyboardType: keyboardType)
        if let layoutID { cachedLetterLayout = (layoutID, keyboardType, codes) }
        return codes
    }

    private static func letterKeyCodes(from layoutData: Data, keyboardType: UInt32) -> [Character: CGKeyCode] {
        guard layoutData.count >= MemoryLayout<UCKeyboardLayout>.size else { return [:] }
        // Translate with Command held so hybrid layouts like Dvorak-QWERTY ⌘ match macOS shortcuts.
        let commandModifier = UInt32((cmdKey >> 8) & 0xFF)
        return layoutData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return [:] }
            return buildLetterKeyCodes { code in
                var deadKeyState: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var length = 0
                let status = UCKeyTranslate(base, code, UInt16(kUCKeyActionDown), commandModifier, keyboardType,
                                            OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState,
                                            chars.count, &length, &chars)
                guard status == noErr, length > 0 else { return nil }
                return String(utf16CodeUnits: chars, count: length)
            }
        }
    }

    /// Unicode events do not change the clipboard or depend on keyboard layout. Both halves are
    /// built before either is posted so a failure cannot leave the virtual key logically down.
    private func type(_ chunk: [UInt16]) -> Bool {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return false }
        for event in [down, up] {
            chunk.withUnsafeBufferPointer { event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
            // Enigo forces the flags on every event because macOS otherwise carries the previous
            // event's modifiers into the next one. Unqualified text must never inherit a stale
            // Shift or Command, which would upper-case it or fire a menu shortcut instead.
            event.flags = []
            eventSink(event)
        }
        return true
    }

    /// Both halves carry the shortcut's flags and both are built before either is posted, so a
    /// failure cannot strand a key or a modifier in the down state.
    private func press(code: CGKeyCode, flags: CGEventFlags) -> Bool {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = flags
            eventSink(event)
        }
        return true
    }

    // MARK: - Posting

    private struct Step {
        let type: CGEventType
        let point: CGPoint
        let button: CGMouseButton
        let clickCount: Int64

        init(_ type: CGEventType, _ point: CGPoint, _ button: CGMouseButton = .left, _ clickCount: Int64 = 1) {
            self.type = type
            self.point = point
            self.button = button
            self.clickCount = clickCount
        }
    }

    private func makeEvent(_ step: Step) -> CGEvent? {
        guard let event = CGEvent(mouseEventSource: source, mouseType: step.type,
                                  mouseCursorPosition: step.point, mouseButton: step.button) else { return nil }
        switch step.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp:
            event.setIntegerValueField(.mouseEventClickState, value: step.clickCount)
        default: break
        }
        // Same reason as the text path: a pointer event must not inherit a latched modifier.
        event.flags = []
        return event
    }

    /// Returns whether the event was constructed and handed to the HID tap. macOS reports no
    /// delivery result, so a `true` here is not evidence that anything consumed the event.
    @discardableResult
    private func post(_ type: CGEventType, point: CGPoint, button: CGMouseButton = .left, clickCount: Int64 = 1) -> Bool {
        guard let event = makeEvent(Step(type, point, button, clickCount)) else { return false }
        eventSink(event)
        lastPoint = point
        return true
    }

    /// Builds every step before posting any of them, so a half-finished click can never leave a
    /// button down with no matching up.
    @discardableResult
    private func postAtomically(_ steps: [Step]) -> Bool {
        var events: [(CGEvent, CGPoint)] = []
        events.reserveCapacity(steps.count)
        for step in steps {
            guard let event = makeEvent(step) else { return false }
            events.append((event, step.point))
        }
        for (event, point) in events {
            eventSink(event)
            lastPoint = point
        }
        return true
    }
}

/// Limits generated Quartz work, not just messages: one valid text packet may expand to
/// hundreds of events. A token bucket admits ordinary typing while bounding bursts.
struct InputWorkBudget {
    static let capacity = 480.0
    private var remaining = capacity
    private var last: TimeInterval?

    mutating func reserve(_ cost: Int, at now: TimeInterval) -> Bool {
        if let last { remaining = min(Self.capacity, remaining + max(0, now - last) * Self.capacity) }
        last = now
        guard cost >= 0, Double(cost) <= remaining else { return false }
        remaining -= Double(cost)
        return true
    }
}
