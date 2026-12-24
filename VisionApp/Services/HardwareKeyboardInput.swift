import GameController
import SwiftUI

/// A selected screen's physical keyboard receiver. Device notifications only retire input;
/// they never create ownership. The screen's deliberate click calls selectHardwareKeyboard.
@MainActor
struct HardwareKeyboardInput: View {
    @ObservedObject var model: DeskClientModel
    let displayID: UInt32

    var body: some View {
        Group {
            if let target = model.keyboardPresentationTarget,
               target.usesHardwareKeyboard, target.displayID == displayID {
                HardwareKeyboardPanel(model: model, target: target)
                    .id(target.id)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidDisconnect)) { _ in
            model.hardwareKeyboardDidDisconnect()
        }
    }
}

@MainActor
private struct HardwareKeyboardPanel: View {
    @ObservedObject var model: DeskClientModel
    let target: DeskClientModel.KeyboardPresentationTarget
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var commands = RemoteKeyboardCommands()
    @StateObject private var localText = HardwareKeyboardLocalText()

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let enabled = scenePhase == .active && model.ownsKeyboard(target)
                && model.hardwareKeyboardIsConnected() && model.canControl(displayID: target.displayID)
            panelContent(enabled: enabled)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { model.closeKeyboard(target) }
        }
        .onDisappear { model.closeKeyboard(target) }
    }

    private var showsPanel: Bool { localText.isPresent || model.keyboardNotice != nil }

    private func panelContent(enabled: Bool) -> some View {
        VStack(alignment: .leading, spacing: showsPanel ? 6 : 0) {
            receiver(enabled: enabled)
            if showsPanel {
                details(enabled: enabled)
            }
        }
        .padding(showsPanel ? 10 : 0)
        .background(panelBackground)
        .frame(maxWidth: showsPanel ? 360 : nil)
        .padding(showsPanel ? 8 : 0)
    }

    @ViewBuilder
    private var panelBackground: some View {
        if showsPanel {
            RoundedRectangle(cornerRadius: 14)
                .fill(.regularMaterial)
        }
    }

    /// Keep the receiver at a constant structural identity inside the screen window so toggling
    /// between collapsed and expanded preserves the live `UITextView` and first-responder state.
    private func receiver(enabled: Bool) -> some View {
        let visible = localText.isPresent
        return RemoteKeyboardInput(
            isEnabled: enabled, focusRequest: model.hardwareKeyboardFocusRequest,
            onText: { model.sendKeyboardText($0, target: target) },
            onKey: { model.sendKeyboardKey($0, target: target) },
            onCancel: { model.cancelKeyboardInputFromView(target: target) },
            commands: commands, destinationID: target.displayID,
            extendedKeysEnabled: model.supportsExtendedKeyboardKeys, hardwareOnly: true,
            allowsDirectHitTesting: visible,
            onWindowFocusLost: { model.closeKeyboard(target) },
            onLocalTextChanged: { present in
                guard model.ownsKeyboard(target) else { return }
                localText.update(present)
            }
        )
        .frame(width: visible ? nil : 1, height: visible ? 72 : 1)
        .frame(maxWidth: visible ? .infinity : nil)
        .opacity(visible ? 1 : 0.01)
        .accessibilityHidden(!visible)
    }

    private func details(enabled: Bool) -> some View {
        ViewThatFits(in: .vertical) {
            detailsStack(enabled: enabled)
            ScrollView {
                detailsStack(enabled: enabled)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 68)
        }
    }

    private func detailsStack(enabled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if localText.isPresent {
                Text("Text shown here is still composing or has not been sent.")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Retry unsent text") { commands.retryRemainingText() }
                        .disabled(!enabled || !commands.hasUnsentText)
                    Button("Discard and stop typing") { model.closeKeyboard(target) }
                }
                .font(.caption)
            }
            if let notice = model.keyboardNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// UITextView can change during representable configuration. Defer only the visual size;
/// delivery, cancellation and native text retention remain synchronous in the receiver.
@MainActor
private final class HardwareKeyboardLocalText: ObservableObject {
    @Published private(set) var isPresent = false
    private var updateTask: Task<Void, Never>?

    func update(_ present: Bool) {
        updateTask?.cancel()
        updateTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            if self.isPresent != present { self.isPresent = present }
            self.updateTask = nil
        }
    }
}
