import AppKit
import DeskTransport
import CoreGraphics
import DeskCore
import Foundation

/// Input translation on the Mac side. These checks only call pure helpers and injected fakes,
/// so no Quartz event is ever posted and the Accessibility permission is never requested.
@MainActor
func runInputMappingChecks(_ runner: CheckRunner) async {
    await runner.check("Ordinary remote pinches carry native consecutive click counts") {
        var events: [CGEvent] = []
        var stamp: TimeInterval = 100
        var bounds = CGRect(x: 0, y: 0, width: 1001, height: 1001)
        let permission = InputPermissionCache(isTrusted: { true }, canPostEvents: { true }, now: { stamp })
        let output = InputOutput(permission: permission, eventSink: { events.append($0) },
                                 displayBounds: { _ in bounds }, uptime: { stamp })
        @MainActor func send(_ action: String, _ x: Double = 0.5, _ y: Double = 0.5, id: UInt32 = 1) {
            output.apply(DeskMessage(kind: "input", displayID: id, x: x, y: y, action: action))
        }
        @MainActor func click(_ x: Double = 0.5, id: UInt32 = 1) { send("leftDown", x, id: id); send("leftUp", x, id: id) }
        func latestCount() -> Int64? { events.last?.getIntegerValueField(.mouseEventClickState) }
        click()
        stamp += NSEvent.doubleClickInterval / 3
        click(0.502)
        runner.expectEqual(latestCount(), 2, "nearby rapid second pinch completes double-click")
        let downs = events.filter { $0.type == .leftMouseDown }
        runner.expectEqual(downs.map { $0.getIntegerValueField(.mouseEventClickState) }, [1, 2], "both down events have native counts")
        stamp += NSEvent.doubleClickInterval + 0.01
        click()
        runner.expectEqual(latestCount(), 1, "expired interval starts a new sequence")
        click(0.6)
        runner.expectEqual(latestCount(), 1, "distant click starts a new sequence")
        output.release(); click(0.6)
        runner.expectEqual(latestCount(), 1, "session release clears click history")
        send("rightClick", 0.6); click(0.6)
        runner.expectEqual(latestCount(), 1, "right-click clears left sequence")
        bounds.size.width = 1200; click(0.6)
        runner.expectEqual(latestCount(), 1, "geometry change clears sequence")
        click(0.6, id: 2)
        runner.expectEqual(latestCount(), 1, "display switch clears sequence")
        send("leftDown", 0.6, id: 2); send("move", 0.7, id: 2); send("leftUp", 0.6, id: 2)
        click(0.6, id: 2)
        runner.expectEqual(latestCount(), 1, "drag out and back cannot become a later double-click")
        output.release()
        events.removeAll()
        send("primaryClick")
        stamp += NSEvent.doubleClickInterval / 3
        send("primaryClick")
        runner.expectEqual(events.map(\.type), [.mouseMoved, .leftMouseDown, .leftMouseUp, .mouseMoved, .leftMouseDown, .leftMouseUp],
                           "each independent click has a complete native pair")
        runner.expectEqual(latestCount(), 2, "independent single-message taps retain native double-click behavior")
        send("leftDown")
        let before = events.count
        send("primaryClick")
        runner.expectEqual(events.count, before, "a click cannot interrupt a held drag")
        send("leftUp")
        output.release(); send("doubleClick")
        runner.expectEqual(events.suffix(4).map { $0.getIntegerValueField(.mouseEventClickState) }, [1, 1, 2, 2], "explicit double-click remains intact")
    }

    await runner.check("Text chunks never split a surrogate pair") {
        let emoji = String(repeating: "🙂", count: 30) // 60 UTF-16 units, 2 per scalar
        let chunks = InputOutput.textChunks(emoji)

        runner.expect(!chunks.isEmpty, "a non-empty string must produce chunks")
        for (index, chunk) in chunks.enumerated() {
            runner.expect(!chunk.isEmpty, "chunk \(index) must not be empty")
            runner.expect(
                chunk.count <= InputOutput.maximumTextChunkUnits,
                "chunk \(index) length \(chunk.count) exceeds the unit bound"
            )
            runner.expect(
                !(0xDC00...0xDFFF).contains(chunk[0]),
                "chunk \(index) must not start with a low surrogate"
            )
            runner.expect(
                !(0xD800...0xDBFF).contains(chunk[chunk.count - 1]),
                "chunk \(index) must not end with a high surrogate"
            )
            let decoded = String(decoding: chunk, as: UTF16.self)
            runner.expect(
                !decoded.unicodeScalars.contains { $0.value == 0xFFFD },
                "chunk \(index) must decode without a replacement character"
            )
        }
        runner.expectEqual(
            String(decoding: chunks.flatMap { $0 }, as: UTF16.self),
            emoji,
            "chunks must reassemble into the original text"
        )
    }

    await runner.check("Chunking backs off one unit when a pair straddles the boundary") {
        let text = String(repeating: "a", count: InputOutput.maximumTextChunkUnits - 1) + "🙂"
        let chunks = InputOutput.textChunks(text)

        let expectedFirst: Int? = InputOutput.maximumTextChunkUnits - 1
        let expectedLast: Int? = 2
        runner.expectEqual(chunks.count, 2, "chunk count")
        runner.expectEqual(chunks.first?.count, expectedFirst, "first chunk backs off")
        runner.expectEqual(chunks.last?.count, expectedLast, "the surrogate pair stays together")
        runner.expectEqual(
            String(decoding: chunks.flatMap { $0 }, as: UTF16.self),
            text,
            "chunks must reassemble into the original text"
        )
    }

    await runner.check("Chunking covers empty, exact-fit and protocol-maximum input") {
        runner.expect(InputOutput.textChunks("").isEmpty, "empty text must produce no chunks")

        let unit = InputOutput.maximumTextChunkUnits
        runner.expectEqual(InputOutput.textChunks(String(repeating: "a", count: unit)).count, 1, "exact fit")
        runner.expectEqual(InputOutput.textChunks(String(repeating: "a", count: unit + 1)).count, 2, "one past the fit")

        // 4096 UTF-8 bytes is the largest text payload DeskMessage.isValid accepts.
        let maximum = String(repeating: "a", count: 4_096)
        let chunks = InputOutput.textChunks(maximum)
        runner.expectEqual(chunks.reduce(0) { $0 + $1.count }, 4_096, "every unit must be emitted exactly once")
        runner.expect(
            chunks.allSatisfy { $0.count <= unit },
            "no chunk may exceed the unit bound at the protocol maximum"
        )
    }

    await runner.check("Combining marks and ZWJ emoji stay intact across ordinary text chunks") {
        for cluster in ["e\u{301}", "👨‍👩‍👧‍👦", "🇺🇸", "👩🏽‍💻"] {
            let text = String(repeating: "a", count: 19) + cluster + String(repeating: cluster, count: 4)
            let chunks = InputOutput.textChunks(text).map { String(decoding: $0, as: UTF16.self) }
            runner.expectEqual(chunks.joined(), text, "original glyphs survive")
            for chunk in chunks {
                runner.expect(!chunk.unicodeScalars.contains { $0.value == 0xFFFD }, "no replacement characters")
                runner.expect(!chunk.hasPrefix("\u{200D}"), "no chunk begins with a joiner")
            }
        }
    }

    await runner.check("Non-finite and oversized wheel deltas cannot trap") {
        var scroll = ScrollRemainder()
        runner.expectEqual(scroll.take(x: .nan, y: .infinity).x, 0, "NaN is ignored")
        runner.expectEqual(scroll.take(x: .nan, y: .infinity).y, 0, "infinity is ignored")
        let bounded = scroll.take(x: 200_000, y: -200_000)
        runner.expectEqual(bounded.x, 2_000, "positive limit")
        runner.expectEqual(bounded.y, -2_000, "negative limit")
    }

    await runner.check("Every protocol key has a Mac key mapping") {
        runner.expect(
            Set(InputOutput.keys.keys).isSuperset(of: DeskMessage.allSupportedKeys),
            "the Mac key table must cover every key in DeskMessage.allSupportedKeys"
        )
        runner.expectEqual(
            Set(InputOutput.keys.keys),
            DeskMessage.allSupportedKeys,
            "the Mac key table and the accepted protocol keys must match exactly"
        )
        let systemShortcuts: [(String, CGKeyCode, CGEventFlags)] = [
            ("cmd+tab", 48, .maskCommand),
            ("cmd+shift+tab", 48, [.maskCommand, .maskShift]),
            ("cmd+w", 13, .maskCommand),
            ("cmd+t", 17, .maskCommand),
            ("cmd+r", 15, .maskCommand),
            ("cmd+l", 37, .maskCommand),
            ("cmd+equal", 24, .maskCommand),
            ("cmd+minus", 27, .maskCommand),
            ("cmd+0", 29, .maskCommand),
            ("ctrl+up", 126, [.maskControl, .maskSecondaryFn]),
            ("ctrl+left", 123, [.maskControl, .maskSecondaryFn]),
            ("ctrl+right", 124, [.maskControl, .maskSecondaryFn])
        ]
        for (name, code, flags) in systemShortcuts {
            guard let mapping = InputOutput.keys[name] else {
                runner.expect(false, "missing Mac key mapping for \(name)")
                continue
            }
            runner.expectEqual(mapping.0, code, "\(name) virtual keycode")
            runner.expectEqual(mapping.1, flags, "\(name) modifier flags")
        }
    }

    await runner.check("Negative origin and Retina scale map through points, not pixels") {
        // A 4K panel left of and above the main display, running a 1920x1080 point mode.
        let left = DisplayInfo(
            id: 2, name: "Left Retina", width: 3840, height: 2160,
            originX: -1920, originY: -240, pointWidth: 1920, pointHeight: 1080
        )
        runner.expect(left.isValid, "the synthetic Retina display must be valid")

        guard let origin = left.point(x: 0, y: 0), let far = left.point(x: 1, y: 1),
              let middle = left.point(x: 0.5, y: 0.5) else {
            runner.expect(false, "normalized corners must map to points")
            return
        }
        runner.expectClose(Double(origin.x), -1920, "top-left x keeps the negative origin")
        runner.expectClose(Double(origin.y), -240, "top-left y keeps the negative origin")
        runner.expectClose(Double(far.x), -1, "the far edge stays inside the display in point space")
        runner.expectClose(Double(far.y), 839, "the far edge stays inside the display in point space")
        runner.expectClose(Double(middle.x), -960.5, "the centre maps through point width, not pixel width")
        runner.expectClose(Double(middle.y), 299.5, "the centre maps through point height, not pixel height")

        runner.expect(left.point(x: 1.000_001, y: 0) == nil, "an out-of-range coordinate must not map")
        runner.expect(left.point(x: -0.000_001, y: 0) == nil, "a negative coordinate must not map")
        runner.expect(left.point(x: .nan, y: 0) == nil, "a non-finite coordinate must not map")
        runner.expect(left.point(x: 0, y: .infinity) == nil, "a non-finite coordinate must not map")
    }

    await runner.check("Live display corners map inside the display's own bounds") {
        let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in }, contentProvider: { throw CheckError.preparationAbandoned })
        model.refreshInventory()
        guard let info = model.displays.first else {
            runner.expect(false, "no live display available for mapping")
            return
        }
        let bounds = CGDisplayBounds(info.id)
        let corners: [(Double, Double)] = [(0, 0), (1, 0), (0, 1), (1, 1), (0.5, 0.5)]
        for (x, y) in corners {
            guard let point = info.point(x: x, y: y) else {
                runner.expect(false, "normalized (\(x), \(y)) must map on a live display")
                continue
            }
            runner.expect(
                point.x >= bounds.minX && point.x <= bounds.maxX - 1,
                "normalized (\(x), \(y)) mapped x \(point.x) outside \(bounds.minX)...\(bounds.maxX - 1)"
            )
            runner.expect(
                point.y >= bounds.minY && point.y <= bounds.maxY - 1,
                "normalized (\(x), \(y)) mapped y \(point.y) outside \(bounds.minY)...\(bounds.maxY - 1)"
            )
        }
    }

    await runner.check("Repeated permission checks at one instant share a single preflight") {
        let probe = InputPermissionFakes()
        var cache = probe.makeCache()
        let start = probe.clock

        // The pair every input event makes: CompanionModel.receive, then InputOutput.apply.
        let seenByReceive = cache.isAllowed()
        let seenByApply = cache.isAllowed()
        runner.expect(seenByReceive, "receive must see the granted permission")
        runner.expect(seenByApply, "apply must see the same granted permission")
        runner.expectEqual(probe.preflights, 1, "preflights for one event's pair of checks")
        runner.expectEqual(probe.trustReads, 2, "Accessibility reads for one event's pair")

        // CompanionModel admits at most 240 input events a second. 239 further pairs a
        // millisecond apart stay inside one window, so the whole burst keeps reusing that one
        // preflight instead of paying about 7.4ms of main-actor time per check.
        for _ in 0..<239 {
            probe.clock += 0.001
            let allowedForReceive = cache.isAllowed()
            let allowedForApply = cache.isAllowed()
            runner.expect(allowedForReceive && allowedForApply, "every event in the burst must be allowed")
        }
        runner.expect(
            probe.clock - start < InputPermissionCache.maximumAge,
            "the burst must stay inside one window for this check to mean anything"
        )
        runner.expectEqual(probe.preflights, 1, "preflights across 480 checks in one window")
        runner.expectEqual(probe.trustReads, 480, "Accessibility reads across 480 checks")
    }

    await runner.check("A cached preflight expires exactly at the window bound") {
        runner.expect(InputPermissionCache.maximumAge > 0, "the window must be usable")
        runner.expect(InputPermissionCache.maximumAge <= 0.25, "the window must not exceed 0.25s")

        let probe = InputPermissionFakes()
        var cache = probe.makeCache()
        let start = probe.clock
        runner.expect(cache.isAllowed(), "the first call must preflight and allow")
        runner.expectEqual(probe.preflights, 1, "the first call preflights once")

        // Inside the window the held answer is deliberately preferred to another 7.4ms call,
        // so a revocation only the preflight can report is not visible yet.
        probe.canPostEvents = false
        probe.clock = start + InputPermissionCache.maximumAge * 0.99
        runner.expect(cache.isAllowed(), "just inside the window the held grant still serves")
        runner.expectEqual(probe.preflights, 1, "no preflight inside the window")

        // At the bound the entry is gone, so the revoked preflight is observed.
        probe.clock = start + InputPermissionCache.maximumAge
        runner.expect(!cache.isAllowed(), "at the bound the preflight runs again and now denies")
        runner.expectEqual(probe.preflights, 2, "the bound forces exactly one more preflight")

        runner.expect(!cache.isAllowed(), "the refreshed denial is itself reused")
        runner.expectEqual(probe.preflights, 2, "the refreshed answer serves the next check")
    }

    await runner.check("A denied preflight is cached and expires like a granted one") {
        let probe = InputPermissionFakes()
        probe.canPostEvents = false
        var cache = probe.makeCache()
        let start = probe.clock

        runner.expect(!cache.isAllowed(), "a denied preflight must deny")
        runner.expect(!cache.isAllowed(), "the denial is reused, so a denied run pays one preflight too")
        runner.expectEqual(probe.preflights, 1, "preflights while denied")

        // Quartz stays authoritative: a grant made in System Settings is picked up when the
        // window ends, and requestPermission() invalidates around its own prompt.
        probe.canPostEvents = true
        probe.clock = start + InputPermissionCache.maximumAge
        runner.expect(cache.isAllowed(), "a new grant must be observed once the window ends")
        runner.expectEqual(probe.preflights, 2, "the window end forces one more preflight")
    }

    await runner.check("Invalidating forces the next check to preflight again") {
        let probe = InputPermissionFakes()
        var cache = probe.makeCache()
        runner.expect(cache.isAllowed(), "the first call must preflight and allow")

        // What requestPermission() does on both sides of the system prompt, here with the
        // clock standing still: the held grant must not outlive the invalidation.
        cache.invalidate()
        probe.canPostEvents = false
        runner.expect(!cache.isAllowed(), "an invalidated cache must ask Quartz again")
        runner.expectEqual(probe.preflights, 2, "invalidation costs exactly one extra preflight")

        cache.invalidate()
        cache.invalidate()
        runner.expectEqual(probe.preflights, 2, "invalidating never calls Quartz by itself")
        runner.expect(!cache.isAllowed(), "the next check after repeated invalidation still asks")
        runner.expectEqual(probe.preflights, 3, "only that next check preflights, once")
    }

    await runner.check("Losing Accessibility denies at once and drops the cached grant") {
        let probe = InputPermissionFakes()
        var cache = probe.makeCache()
        runner.expect(cache.isAllowed(), "the granted state must be allowed")
        runner.expectEqual(probe.preflights, 1, "preflights while granted")

        // Revoked mid-window with the clock standing still: the held grant must not serve, and
        // the denial must not wait for the window to end.
        probe.isTrusted = false
        runner.expect(!cache.isAllowed(), "an untrusted process must be denied immediately")
        runner.expect(!cache.isAllowed(), "and must stay denied while trust is gone")
        runner.expectEqual(probe.preflights, 1, "denial by lost trust must not pay for a preflight")
        runner.expectEqual(probe.trustReads, 3, "trust is read on every call, not cached")

        // Trust returning inside the same window must re-ask rather than reuse the old grant.
        probe.isTrusted = true
        probe.canPostEvents = false
        runner.expect(!cache.isAllowed(), "the dropped entry must force a fresh preflight")
        runner.expectEqual(probe.preflights, 2, "exactly one preflight once trust returns")
    }

    await runner.check("A clock reading that moves backwards forces a refresh") {
        let probe = InputPermissionFakes()
        var cache = probe.makeCache()
        runner.expect(cache.isAllowed(), "the first call must preflight and allow")

        // A negative age can only mean the reading is not the monotonic source this assumes,
        // so the entry is retired instead of being pinned for however far back it jumped.
        probe.clock -= InputPermissionCache.maximumAge
        probe.canPostEvents = false
        runner.expect(!cache.isAllowed(), "a backwards reading must re-ask, not hold the old answer")
        runner.expectEqual(probe.preflights, 2, "the backwards reading forces one more preflight")
    }

    await runner.check("Letter shortcuts resolve through the active keyboard layout map instead of fixed ANSI codes") {
        let azerty = InputOutput.buildLetterKeyCodes { code in
            switch code {
            case 0: return "q"
            case 1: return "s"
            case 3: return "f"
            case 6: return "w"
            case 7: return "x"
            case 8: return "c"
            case 9: return "v"
            case 12: return "A"
            case 13: return "z"
            case 50: return "é"
            case 51: return "ab"
            default: return nil
            }
        }
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+a", fallback: 0, letterKeyCodes: azerty), 12, "AZERTY cmd+a maps to keycode 12, not Q")
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+z", fallback: 6, letterKeyCodes: azerty), 13, "AZERTY cmd+z maps to keycode 13, not W")
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+shift+z", fallback: 6, letterKeyCodes: azerty), 13, "AZERTY cmd+shift+z maps to keycode 13")
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+w", fallback: 13, letterKeyCodes: azerty), 6, "AZERTY cmd+w maps to keycode 6, not Z")
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "return", fallback: 36, letterKeyCodes: azerty), 36, "layout-independent return keeps fallback")
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+space", fallback: 49, letterKeyCodes: azerty), 49, "cmd+space keeps fallback")
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "left", fallback: 123, letterKeyCodes: azerty), 123, "arrow keys keep fallback")

        let dvorak: [Character: CGKeyCode] = [
            "x": 11, "c": 34, "v": 47, "s": 41, "f": 16, "z": 44, "a": 0,
            "w": 43, "t": 40, "r": 31, "l": 35
        ]
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+x", fallback: 7, letterKeyCodes: dvorak), 11, "Dvorak cmd+x maps to keycode 11, not Q")
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+w", fallback: 13, letterKeyCodes: dvorak), 43, "Dvorak cmd+w maps to keycode 43")
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+t", fallback: 17, letterKeyCodes: dvorak), 40, "Dvorak cmd+t maps to keycode 40")
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+r", fallback: 15, letterKeyCodes: dvorak), 31, "Dvorak cmd+r maps to keycode 31")
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+l", fallback: 37, letterKeyCodes: dvorak), 35, "Dvorak cmd+l maps to keycode 35")
        let qwertz: [Character: CGKeyCode] = ["z": 16, "y": 6]
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+z", fallback: 6, letterKeyCodes: qwertz), 16, "QWERTZ cmd+z maps to keycode 16")
        runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+a", fallback: 0, letterKeyCodes: qwertz), 0, "missing letter falls back to ANSI code")
        runner.expect(azerty["é"] == nil && azerty.count == 9, "non-ASCII and multi-scalar translations are ignored")

        // Keycodes 69, 78 and 81 are the number pad, which every layout has.
        @MainActor func symbols(_ main: [CGKeyCode: String]) -> [Character: CGKeyCode] {
            InputOutput.buildLetterKeyCodes { main[$0] ?? [69: "+", 78: "-", 81: "="][$0] }
        }
        for (layout, map, zoomIn, zoomOut) in [
            ("US", symbols([24: "=", 27: "-"]), CGKeyCode(24), CGKeyCode(27)),
            ("French", symbols([24: "-", 27: ")", 44: "="]), 44, 24),
            ("German", symbols([24: "´", 27: "ß", 30: "+", 44: "-"]), 30, 44),
            ("unknown", [:], 24, 27)
        ] {
            runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+equal", fallback: 24, letterKeyCodes: map), zoomIn, "\(layout) Zoom In")
            runner.expectEqual(InputOutput.resolvedKeyCode(for: "cmd+minus", fallback: 27, letterKeyCodes: map), zoomOut, "\(layout) Zoom Out")
        }
    }

    await runner.check("InputOutput rejects non-input messages and degenerate bounds, and clears held drags on leftUp failure") {
        runner.expect(InputOutput.point(x: 0.5, y: 0.5, in: .zero) == nil, "zero bounds cannot map to (0, 0)")
        runner.expect(InputOutput.point(x: 0.5, y: 0.5, in: CGRect(x: 0, y: 0, width: -10, height: 100)) == nil, "negative width rejected")
        runner.expect(InputOutput.point(x: 0.5, y: 0.5, in: CGRect(x: 0, y: 0, width: 100, height: -10)) == nil, "negative height rejected")
        runner.expect(InputOutput.point(x: 0.5, y: 0.5, in: CGRect(x: 0, y: 0, width: 100, height: 0)) == nil, "zero height rejected")
        runner.expect(InputOutput.point(x: 0.5, y: 0.5, in: .null) == nil, "null rect rejected")
        runner.expect(InputOutput.point(x: 0.5, y: 0.5, in: .infinite) == nil, "infinite rect rejected")
        runner.expect(InputOutput.point(x: 0.5, y: 0.5, in: CGRect(x: CGFloat.nan, y: 0, width: 100, height: 100)) == nil, "NaN origin rejected")
        runner.expect(!InputOutput.isOnlineDisplay(kCGNullDirectDisplay), "null display ID is not online")
        runner.expect(!InputOutput.isOnlineDisplay(UInt32.max), "invalid display ID is not online")
        runner.expect(InputOutput.isOnlineDisplay(CGMainDisplayID()), "main display is online")

        let probe = InputPermissionFakes()
        var currentBounds: CGRect? = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        var events: [CGEvent] = []
        let output = InputOutput(permission: probe.makeCache(), eventSink: { events.append($0) },
                                 displayBounds: { _ in currentBounds }, uptime: { probe.clock })

        runner.expectEqual(output.apply(DeskMessage(kind: "keyframe", displayID: 1)), .rejected, "non-input message is rejected")
        runner.expect(events.isEmpty, "non-input message posts no events")

        currentBounds = .zero
        runner.expectEqual(output.apply(DeskMessage(kind: "input", displayID: 1, x: 0.5, y: 0.5, action: "move")), .rejected, "zero bounds move is rejected")
        runner.expect(events.isEmpty, "zero bounds move posts no events")

        currentBounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        runner.expectEqual(output.apply(DeskMessage(kind: "input", displayID: 1, x: 0.5, y: 0.5, action: "leftDown")), .posted, "start drag")
        currentBounds = nil
        let beforeOfflineUp = events.count
        runner.expectEqual(output.apply(DeskMessage(kind: "input", displayID: 1, x: 0.5, y: 0.5, action: "leftUp")), .rejected, "leftUp reports rejected when display vanished")
        runner.expectEqual(events.count, beforeOfflineUp + 1, "still posts safety leftMouseUp while permitted")
        runner.expectEqual(events.last?.type, .leftMouseUp, "posted event is leftMouseUp")
        runner.expect(output.dragStarted == nil, "drag hold cleared after offline leftUp")

        currentBounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        runner.expectEqual(output.apply(DeskMessage(kind: "input", displayID: 1, x: 0.5, y: 0.5, action: "leftUp")), .rejected, "repeated leftUp stays rejected")
        runner.expectEqual(events.count, beforeOfflineUp + 1, "repeated leftUp posts nothing extra")

        runner.expectEqual(output.apply(DeskMessage(kind: "input", displayID: 1, x: 0.5, y: 0.5, action: "leftDown")), .posted, "fresh drag starts cleanly")
        probe.isTrusted = false
        let beforeUntrustedUp = events.count
        runner.expectEqual(output.apply(DeskMessage(kind: "input", displayID: 1, x: 0.5, y: 0.5, action: "leftUp")), .rejected, "untrusted leftUp rejected")
        runner.expectEqual(events.count, beforeUntrustedUp, "untrusted leftUp posts no event")
        runner.expect(output.dragStarted == nil, "untrusted leftUp clears held drag state")
        probe.isTrusted = true
        runner.expectEqual(output.apply(DeskMessage(kind: "input", displayID: 1, x: 0.5, y: 0.5, action: "leftUp")), .rejected, "restored trust sees no stale hold")
        runner.expectEqual(events.count, beforeUntrustedUp, "no stale leftMouseUp after trust returns")
    }
}

/// Fake Quartz probes and a hand-advanced clock for `InputPermissionCache`.
///
/// Every permission check above drives the cache through these instead of the real
/// `AXIsProcessTrusted()` and `CGPreflightPostEventAccess()`, so the results never depend on
/// this Mac's own Accessibility grant, nothing is ever posted, and nobody is ever prompted.
/// Not `@MainActor`, and never shared: the cache calls these closures synchronously, so the
/// counters below are only touched by the one check that owns the instance.
final class InputPermissionFakes {
    var isTrusted = true
    var canPostEvents = true

    /// A plausible `ProcessInfo.systemUptime` reading, advanced by hand. Exactly representable,
    /// so an age compared against the window bound is exact rather than off by a rounding.
    var clock: TimeInterval = 100

    private(set) var trustReads = 0
    private(set) var preflights = 0

    func makeCache() -> InputPermissionCache {
        InputPermissionCache(
            isTrusted: { self.trustReads += 1; return self.isTrusted },
            canPostEvents: { self.preflights += 1; return self.canPostEvents },
            now: { self.clock }
        )
    }
}
