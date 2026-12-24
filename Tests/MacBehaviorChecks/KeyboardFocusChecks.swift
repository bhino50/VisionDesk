import DeskCore
import Foundation

private actor FocusFixture {
    var value: KeyboardFocusMetadata?
    var reads = 0
    private var blocked = false
    private var continuation: CheckedContinuation<KeyboardFocusMetadata?, Never>?
    func set(_ value: KeyboardFocusMetadata?) { self.value = value }
    func block() { blocked = true }
    func read() async -> KeyboardFocusMetadata? {
        reads += 1
        if blocked { return await withCheckedContinuation { continuation = $0 } }
        return value
    }
    func release() { blocked = false; continuation?.resume(returning: value); continuation = nil }
}

@MainActor
func runKeyboardFocusChecks(_ runner: CheckRunner) async {
    let display = DisplayInfo(id: 1, name: "Synthetic", width: 1000, height: 800,
                              originX: 0, originY: 0, pointWidth: 1000, pointHeight: 800)
    let field = KeyboardFocusMetadata(elementID: UUID(), frame: CGRect(x: 20, y: 20, width: 100, height: 30))
    func settle() async { for _ in 0..<100 { await Task.yield() } }

    await runner.check("Keyboard focus is negotiated, bounded, and content-free on the wire") {
        let id = UUID().uuidString
        let positive = DeskMessage(kind: "keyboardFocus", displayID: 1, focusID: id, textInputFocused: true)
        runner.expect(positive.isValid, "valid focus metadata is admitted")
        runner.expect(DeskMessage(kind: "keyboardFocus", displayID: 1, focusID: id, textInputFocused: false).isValid, "dismissal preserves identity")
        runner.expect(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, keyboardFocus: true).isValid, "optional capability is supported")
        runner.expect(!DeskMessage(kind: "heartbeat", keyboardFocus: true).isValid, "capability cannot leak into other messages")
        runner.expect(!DeskMessage(kind: "keyboardFocus", displayID: 0, focusID: id, textInputFocused: true).isValid, "zero display rejected")
        runner.expect(!DeskMessage(kind: "keyboardFocus", displayID: 1, focusID: "bad", textInputFocused: true).isValid, "invalid identity rejected")
        runner.expect(!DeskMessage(kind: "keyboardFocus", displayID: 1, text: "private", focusID: id, textInputFocused: true).isValid, "no field contents accepted")
        runner.expect(!DeskMessage(kind: "heartbeat", focusID: id).isValid, "focus identity kind is restricted")
        let encoded = try JSONEncoder().encode(positive)
        runner.expectEqual(try JSONDecoder().decode(DeskMessage.self, from: encoded), positive, "metadata round trips")
    }

    await runner.check("Only a remote selection opens keyboard; stable focus does not reopen it") {
        let fixture = FocusFixture()
        await fixture.set(field)
        var time: TimeInterval = 10
        var messages: [DeskMessage] = []
        let monitor = KeyboardFocusMonitor(provider: { await fixture.read() }, now: { time }, emit: { messages.append($0) })
        monitor.tick(); await monitor.waitForPendingProbe()
        runner.expectEqual(await fixture.reads, 0, "connection alone does not inspect or reopen existing focus")
        monitor.selected(display, at: CGPoint(x: 30, y: 30)); monitor.tick(); await monitor.waitForPendingProbe()
        runner.expectEqual(await fixture.reads, 0, "probe waits for the Mac to process the click")
        time += 0.2; monitor.tick(); await monitor.waitForPendingProbe()
        runner.expectEqual(messages.count, 1, "selection opens once")
        runner.expectEqual(messages.first?.textInputFocused, true, "positive receipt")
        time += 1; monitor.tick(); await monitor.waitForPendingProbe()
        runner.expectEqual(messages.count, 1, "poll keeps the stable token")
        monitor.selected(display, at: CGPoint(x: 30, y: 30)); time += 0.2; monitor.tick(); await monitor.waitForPendingProbe()
        runner.expectEqual(messages.count, 2, "deliberate reselection can reopen a dismissed keyboard")
        runner.expect(messages.first?.focusID != messages.last?.focusID, "new selection creates fresh intent")
        let latestFocusID = messages.last?.focusID
        await fixture.set(nil)
        time += 1; monitor.tick(); await monitor.waitForPendingProbe()
        runner.expectEqual(messages.count, 3, "loss dismisses once")
        runner.expectEqual(latestFocusID, messages.last?.focusID, "dismissal targets the latest popup")
        runner.expectEqual(messages.last?.textInputFocused, false, "negative receipt")
        await fixture.set(field)
        time += 1; monitor.tick(); await monitor.waitForPendingProbe()
        runner.expectEqual(messages.count, 3, "local focus after loss cannot reopen")
    }

    await runner.check("Keyboard focus discards late probes and never queues overlapping AX requests") {
        let fixture = FocusFixture()
        await fixture.set(field); await fixture.block()
        var time: TimeInterval = 10
        var messages: [DeskMessage] = []
        let monitor = KeyboardFocusMonitor(provider: { await fixture.read() }, now: { time }, emit: { messages.append($0) })
        monitor.selected(display, at: CGPoint(x: 30, y: 30)); time += 1; monitor.tick(); await settle()
        monitor.tick(); monitor.tick(); await settle()
        runner.expectEqual(await fixture.reads, 1, "one in-flight request bounds work")
        monitor.reset()
        await fixture.release(); await monitor.waitForPendingProbe()
        runner.expect(messages.isEmpty, "revocation rejects a stale positive")
        monitor.selected(display, at: CGPoint(x: 30, y: 30)); time += 1; monitor.tick(); await monitor.waitForPendingProbe()
        runner.expectEqual(messages.count, 1, "fresh selection works after cancellation")
        monitor.reset()
        runner.expectEqual(messages.count, 2, "active reset dismisses immediately")
        runner.expectEqual(messages.last?.textInputFocused, false, "reset clears client keyboard")
    }

    await runner.check("Local focus changes and other displays cannot open an unsolicited keyboard") {
        let fixture = FocusFixture()
        await fixture.set(field)
        var time: TimeInterval = 10
        var messages: [DeskMessage] = []
        let monitor = KeyboardFocusMonitor(provider: { await fixture.read() }, now: { time }, emit: { messages.append($0) })
        monitor.selected(display, at: CGPoint(x: 30, y: 30)); time += 1; monitor.tick(); await monitor.waitForPendingProbe()
        await fixture.set(KeyboardFocusMetadata(elementID: UUID(), frame: field.frame))
        time += 1; monitor.tick(); await monitor.waitForPendingProbe()
        runner.expectEqual(messages.map(\.textInputFocused), [true, false], "polling a different field only dismisses")
        await fixture.set(KeyboardFocusMetadata(elementID: UUID(), frame: CGRect(x: 2000, y: 20, width: 100, height: 30)))
        monitor.selected(display, at: CGPoint(x: 30, y: 30)); time += 1; monitor.tick(); await monitor.waitForPendingProbe()
        runner.expectEqual(messages.count, 2, "field outside selected shared display is ignored")
        await fixture.set(field)
        monitor.selected(display, at: CGPoint(x: 900, y: 700)); time += 1
        monitor.tick(); await monitor.waitForPendingProbe()
        runner.expectEqual(messages.count, 2, "clicking outside an already focused field cannot open keyboard")
    }
}
