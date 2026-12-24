import SwiftUI

/// Shared, centered keyboard presentation. The sheet never claims ownership on appearance:
/// a deliberate opening action or a validated Mac focus event already reserved its destination.
@MainActor
struct KeyboardSheet: View {
    @ObservedObject var model: DeskClientModel
    let target: DeskClientModel.KeyboardPresentationTarget
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                KeyboardPanel(model: model, target: target)
            }
            .navigationTitle("Keyboard")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        model.closeKeyboard(target)
                        dismiss()
                    }
                }
            }
        }
        .frame(minWidth: 540, idealWidth: 620, maxWidth: 720,
               minHeight: 480, idealHeight: 640, maxHeight: 760)
        .onAppear {
            if !model.ownsKeyboard(target) { dismiss() }
        }
        .onChange(of: model.keyboardPresentationTarget) { _, current in
            if current != target { dismiss() }
        }
        .onDisappear { model.closeKeyboard(target) }
    }
}

@MainActor
private struct KeyboardPanel: View {
    @ObservedObject var model: DeskClientModel
    let target: DeskClientModel.KeyboardPresentationTarget
    private var displayID: UInt32 { target.displayID }
    @Environment(\.scenePhase) private var scenePhase
    @State private var focusRequest = UUID()
    @StateObject private var keyboardCommands = RemoteKeyboardCommands()
    @ScaledMetric(relativeTo: .body) private var keyWidth: CGFloat = 105

    private let keys: [(label: String, key: String, spoken: String)] = [
        ("Return", "return", "Return"), ("Tab", "tab", "Tab"),
        ("Escape", "escape", "Escape"), ("Delete", "backspace", "Delete backward"),
        ("←", "left", "Left arrow"), ("↓", "down", "Down arrow"),
        ("↑", "up", "Up arrow"), ("→", "right", "Right arrow"),
        ("⌘ C", "cmd+c", "Copy"), ("⌘ V", "cmd+v", "Paste"),
        ("⌘ A", "cmd+a", "Select all"), ("⌘ Z", "cmd+z", "Undo"),
        ("Redo", "cmd+shift+z", "Redo"), ("Spotlight", "cmd+space", "Open Spotlight")
    ]

    var body: some View {
        // Recheck the grant even when the peer stops publishing updates. An expired grant
        // must resign the native input receiver, including any unfinished composition.
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let enabled = !model.isTestingInput && scenePhase == .active && model.ownsKeyboard(target) && model.canControl(displayID: displayID)
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Type on your Mac").font(.title2.weight(.semibold))
                        if let display = model.display(id: displayID) {
                            Text("Screen \(screenNumber) · \(display.info.name)")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Show keyboard") { focusRequest = UUID() }
                        .disabled(!enabled)
                }
                Text("Click the text field you want on your Mac before opening Keyboard. Your typing goes straight to the focused Mac app.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                RemoteKeyboardInput(isEnabled: enabled, focusRequest: focusRequest,
                                    onText: { model.sendKeyboardText($0, target: target) },
                                    onKey: { model.sendKeyboardKey($0, target: target) },
                                    onCancel: { model.cancelKeyboardInputFromView(target: target) },
                                    commands: keyboardCommands, destinationID: displayID,
                                    extendedKeysEnabled: model.supportsExtendedKeyboardKeys)
                    .frame(height: 120)
                Button("Send remaining text", systemImage: "paperplane") {
                    keyboardCommands.retryRemainingText()
                }
                .disabled(!enabled || !keyboardCommands.hasUnsentText)
                .accessibilityHint("Retries only text still shown in the keyboard field, without adding a key.")
                Text("Text still shown here has not been sent. Choose Send remaining text to retry it. Closing Keyboard discards unsent text.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let notice = model.keyboardNotice {
                    Text(notice)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("keyboard-delivery-notice")
                } else if model.keyboardPendingCount > 0 {
                    Label("Sending keyboard input…", systemImage: "keyboard")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !enabled {
                    if model.isLinked && !model.isMacControlEnabled {
                        Button("Request Control", action: model.resumeControl)
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.canResumeControl)
                    }
                    Text(SessionCopy.keyboardPaused(isWindowActive: scenePhase == .active,
                                                    canControlMac: model.canControl,
                                                    isMacResponsive: model.isMacResponsive))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: keyWidth), spacing: 12)], spacing: 12) {
                    ForEach(keys, id: \.key) { item in
                        Button(item.label) { keyboardCommands.send(item.key) }
                            .frame(maxWidth: .infinity)
                            .disabled(!enabled)
                            .accessibilityLabel(item.spoken)
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity)
        }
    }

    private var screenNumber: Int {
        (model.displays.firstIndex(where: { $0.id == displayID }) ?? 0) + 1
    }
}
