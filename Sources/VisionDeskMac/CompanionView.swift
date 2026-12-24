import AppKit
import SwiftUI
import DeskCore

/// The everyday flow is pairing and sharing. Troubleshooting and remote configuration are
/// available without competing with the connection action.
struct CompanionView: View {
    @ObservedObject var model: CompanionModel
    @State private var showSettings = false
    @State private var showDisplays = false
    @State private var resetPairing = false

    var body: some View {
        ScrollViewReader { proxy in
            content
                .background(
                    WindowCapturePrivacy(excluded: !model.pairingKey.isEmpty)
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                )
                .onChange(of: model.pairingKey.isEmpty) { _, hidden in
                    if !hidden { proxy.scrollTo("pairing", anchor: .center) }
                }
        }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 14) {
                    Image(systemName: "vision.pro").font(.system(size: 38)).foregroundStyle(.cyan)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Your Mac, on Vision Pro").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                        Text(model.connectionSubtitle)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                connectionSection
                pictureQualitySection
                ExtraDesktopsPanel(manager: model.virtualDisplays,
                                   canChange: !model.canStopSharing) {
                    showDisplays = true
                    model.refreshInventory()
                }
                DisclosureGroup("Displays · \(model.displays.count) selected of \(model.availableDisplays.count) connected", isExpanded: $showDisplays) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(model.canStopSharing ? "Stop Sharing to change which screens are shared." : "Choose up to four screens. Other displays can stay connected.")
                            .font(.callout).foregroundStyle(.secondary)
                        ForEach(model.availableDisplays) { display in
                            HStack {
                                Toggle(display.name, isOn: Binding(
                                    get: { model.displays.contains { $0.id == display.id } },
                                    set: { model.setDisplayShared(display.id, shared: $0) }))
                                    .disabled(model.canStopSharing || (!model.displays.contains { $0.id == display.id } && model.displays.count >= DeskMessage.maximumSharedDisplays)
                                              || (model.displays.contains { $0.id == display.id } && model.displays.count == 1))
                                Spacer()
                                Text("\(display.width) × \(display.height)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if model.availableDisplays.isEmpty {
                            Text("No displays are available. Connect or wake a screen, then refresh.").foregroundStyle(.secondary)
                        }
                        Button("Refresh Displays") { model.refreshInventory() }.disabled(model.sharing || model.busy)
                        Button("Choose First Four Automatically") { model.useAutomaticDisplaySelection() }
                            .disabled(model.canStopSharing)
                    }.padding(.top, 10)
                }
                DisclosureGroup("Settings & Troubleshooting", isExpanded: $showSettings) {
                    VStack(alignment: .leading, spacing: 16) {
                        RemoteAccessPanel(model: model)
                        SetupCheckPanel(model: model)
                        DisclosureGroup("Diagnostics") {
                            VStack(alignment: .leading, spacing: 10) {
                                Toggle("Test gestures without moving the Mac pointer", isOn: $model.testMode)
                                Text("Received \(model.inputCount) input events · \(model.lastInput)")
                                Text("Sent \(model.framesSent) frames · dropped \(model.framesDropped)")
                                if model.feedbackEnabled {
                                    if let milliseconds = model.decodeRoundTripMS {
                                        Text("Video round trip through headset decode · \(Int(milliseconds.rounded())) ms")
                                        Text("\(model.videoReceipts) decode confirmations this connection")
                                    } else {
                                        Text("Waiting for the headset to decode its first video frame.")
                                    }
                                }
                                if model.connected {
                                    Text(model.singleMessageClicks ? "Single-message clicks enabled" : "Compatible pointer controls")
                                }
                            }.font(.caption).padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if !model.remoteConfiguration.enabled {
                            Button("Reset Saved Pairing…", role: .destructive) { resetPairing = true }
                        }
                    }.padding(.top, 12)
                }
                Text("Encrypted connection. Pairing stays on your devices.").font(.caption).foregroundStyle(.secondary)
            }.padding(28)
        }
        .frame(minWidth: 640, minHeight: 460)
        .confirmationDialog("Reset pairing?", isPresented: $resetPairing) {
            Button("Reset Pairing", role: .destructive) { model.resetLANPairing() }
        } message: {
            Text("Sharing stops and saved headsets must pair again with a new key.")
        }
    }

    private var connectionSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label(model.connectionTitle, systemImage: model.connected ? "checkmark.circle.fill" : "display")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    if model.busy { ProgressView().controlSize(.small).accessibilityLabel("Preparing screens") }
                }
                Text(model.status).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    if model.canStopSharing {
                        Button("Stop Sharing") { model.stopSharingByOwner() }.buttonStyle(.borderedProminent)
                        if model.restartPending { Button("Retry Now") { model.start() } }
                    } else if !model.screenPermission {
                        Button("Allow Screen Recording") { model.requestScreenPermission() }.buttonStyle(.borderedProminent)
                        Button("Start Sharing") { model.start() }
                    } else {
                        Button("Start Sharing") { model.start() }.buttonStyle(.borderedProminent)
                    }
                    Spacer()
                    if model.sharing && !model.connected && model.pairingKey.isEmpty {
                        Button("Show Pairing Key") { model.showPairingKey() }
                    }
                }
                if model.remoteConfiguration.enabled {
                    Text(model.connected
                         ? "Switching to a same-network connection disconnects this session."
                         : "VPN mode is on. Switch to a same-network connection to use Nearby Macs.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Use Same-Network Connection") { model.useNearbyConnection() }
                }
                if !model.pairingKey.isEmpty {
                    RemotePairingCard(address: model.remoteConfiguration.enabled ? model.remoteConfiguration.address : nil,
                                      key: model.pairingKey, hidesAt: model.pairingKeyHidesAt, hide: model.hidePairingKey)
                        .id("pairing")
                }
                if !model.remoteConfiguration.enabled && (!model.testMode || model.lanConfiguration.allowControl) {
                    Toggle("Allow the paired Vision Pro to control this Mac", isOn: Binding(
                        get: { model.lanConfiguration.allowControl },
                        set: { model.setLANControlAllowed($0) }))
                }
                if !model.remoteConfiguration.enabled && model.lanConfiguration.allowControl && model.lanConfiguration.ownerPaused && !model.connected {
                    Text("Mac control is paused until you choose Enable Mac Control on this Mac while connected.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !model.inputPermission && !model.testMode {
                    Text("Viewing works without control. Allow Accessibility to use your Mac from Vision Pro.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Allow Accessibility") { model.requestInputPermission() }
                }
                clipboardSetting
                if model.testMode {
                    Label("Test mode counts gestures. To control your Mac, turn it off in Settings & Troubleshooting under Diagnostics.", systemImage: "hand.tap")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if model.connected {
                    HStack {
                        Label(model.controlEnabled ? (model.testMode ? "Test input enabled" : "Mac control enabled") : "Viewing only",
                              systemImage: model.controlEnabled ? "cursorarrow" : "eye")
                        Spacer()
                        if model.controlEnabled { Button("Stop Input") { model.revoke() } }
                        else if model.testMode || model.inputPermission {
                            Button(model.testMode ? "Enable Test Input" : "Enable Mac Control") { model.enableInput() }
                        }
                    }.font(.callout)
                }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var clipboardSetting: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Allow clipboard copy & paste with Vision Pro", isOn: Binding(
                get: { model.allowClipboard },
                set: { model.setAllowClipboard($0) }))
            Text("Off by default. Only transfers text when you tap Copy or Paste on Vision Pro.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var pictureQualitySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Label("Picture quality", systemImage: "text.magnifyingglass").font(.headline)
                Picker("Picture quality", selection: Binding(
                    get: { model.displayQuality },
                    set: { model.applyDisplayQuality($0) })) {
                        ForEach(DisplayQuality.allCases, id: \.self) { quality in
                            Text(quality.title).tag(quality)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(model.busy)
                Text(model.displayQuality.explanation)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Divider().padding(.vertical, 2)
                Label("Max refresh rate", systemImage: "gauge.with.dots.needle.67percent").font(.headline)
                Picker("Max refresh rate", selection: Binding(
                    get: { model.targetFrameRate },
                    set: { model.applyTargetFrameRate($0) })) {
                        ForEach(TargetFrameRate.allCases, id: \.self) { rate in
                            Text(rate.title).tag(rate)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(model.busy || model.refreshRateLimit != nil)
                Text(model.refreshRateLimit ?? model.targetFrameRate.explanation)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.sharing {
                    Text("Changing quality or refresh rate briefly reconnects the stream.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Excludes the companion window from screen capture while a pairing key is visible.
private struct WindowCapturePrivacy: NSViewRepresentable {
    let excluded: Bool

    final class ObserverView: NSView {
        var excluded = false { didSet { apply() } }
        private weak var observedWindow: NSWindow?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if observedWindow !== newWindow {
                observedWindow?.sharingType = .readOnly
                observedWindow = nil
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observedWindow = window
            apply()
        }

        func apply() {
            observedWindow?.sharingType = excluded ? .none : .readOnly
        }

        func restore() {
            observedWindow?.sharingType = .readOnly
        }
    }

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.excluded = excluded
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.excluded = excluded
    }

    static func dismantleNSView(_ nsView: ObserverView, coordinator: ()) {
        nsView.restore()
    }
}

/// Extra desktops use the same display picker and four-stream budget as attached monitors.
private struct ExtraDesktopsPanel: View {
    private static let refreshRates: [Double] = [60, 90]

    @ObservedObject var manager: VirtualDisplayManager
    let canChange: Bool
    let changed: () -> Void
    @State private var selectedPreset: VirtualDisplayManager.Preset = .hd1080
    @State private var selectedRefreshRate: Double = 60

    private var addDisabled: Bool {
        !canChange || !manager.isSupported || manager.desktops.count >= VirtualDisplayManager.maximumDesktopCount
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                header
                Text("Create up to three additional Mac screens without extra monitors. Choose any four screens below to share with Vision Pro.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !canChange {
                    Text("Stop Sharing before adding or removing desktops.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if !manager.isSupported {
                    Label("Extra desktops are unavailable on this macOS version. Attached displays still work.", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(manager.desktops) { desktop in
                    desktopRow(desktop)
                }
                if let message = manager.errorMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                }
                Text("Extra desktops close when VisionDesk Mac quits. macOS may move their windows to an attached screen.")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label("Extra desktops", systemImage: "rectangle.on.rectangle")
                    .font(.headline)
                Spacer(minLength: 8)
                Button("Add Desktop", systemImage: "plus") {
                    if manager.create(preset: selectedPreset, refreshRate: selectedRefreshRate) != nil {
                        changed()
                    }
                }
                .fixedSize()
                .disabled(addDisabled)
            }
            if manager.isSupported {
                HStack(spacing: 10) {
                    Picker("Resolution", selection: $selectedPreset) {
                        ForEach(VirtualDisplayManager.Preset.allCases, id: \.self) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .disabled(addDisabled)
                    .help("Resolution preset for the new extra desktop.")
                    Picker("Refresh rate", selection: $selectedRefreshRate) {
                        ForEach(Self.refreshRates, id: \.self) { rate in
                            Text("\(Int(rate)) Hz").tag(rate)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .disabled(addDisabled)
                    .help("Refresh rate for the new extra desktop.")
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func desktopRow(_ desktop: VirtualDisplayManager.Desktop) -> some View {
        HStack {
            Label(desktop.name, systemImage: "display")
            Spacer()
            Text(desktop.summary).font(.caption).foregroundStyle(.secondary)
            Button("Remove", role: .destructive) {
                manager.remove(id: desktop.id)
                changed()
            }
            .disabled(!canChange)
            .accessibilityLabel("Remove \(desktop.name)")
        }
    }
}
