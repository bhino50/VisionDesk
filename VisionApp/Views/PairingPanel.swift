import DeskCore
import SwiftUI

/// The way in while no Mac is connected.
///
/// A returning wearer sees the saved Mac and one Connect. Everyone else sees the Macs on this
/// network: choose one, enter the key it shows, connect. Everything rarer — a Mac reached by
/// address, forgetting the saved Mac, pairing a different one — is a step away and never beside
/// the primary action. The content scrolls while the actions stay in view, so
/// the window's minimum size never hides the button that moves things forward.
@MainActor
struct PairingPanel: View {
    @ObservedObject var model: DeskClientModel
    @State private var isPairingAnotherMac = false

    var body: some View {
        Group {
            if let name = model.temporaryReconnectName {
                PanelLayout(model: model) {
                    Text("Reconnect to \(name)").font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("This pairing is temporary. You can retry it now or return to the Mac saved on this Vision Pro.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } actions: {
                    Button("Back to saved Mac") {
                        isPairingAnotherMac = false
                        model.disconnect()
                    }
                    Spacer(minLength: 0)
                    Button("Reconnect", action: model.reconnectNow)
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canReconnectNow)
                        .accessibilityHint("Reconnects to \(name) with this session’s key.")
                }
            } else if let saved = model.rememberedMac, !isPairingAnotherMac {
                SavedMacPanel(model: model, mac: saved) { isPairingAnotherMac = true }
            } else {
                PairingForm(model: model, savedMacName: model.rememberedMac?.name) {
                    isPairingAnotherMac = false
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 24))
    }
}

/// Keep the action row outside the scroller. Long failure messages and large type
/// belong inside it so they cannot push the form or Cancel out of a small window.
@MainActor
private struct PanelLayout<Content: View, Actions: View>: View {
    @ObservedObject var model: DeskClientModel
    private let content: Content
    private let actions: Actions

    init(model: DeskClientModel, @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions) {
        _model = ObservedObject(wrappedValue: model)
        self.content = content()
        self.actions = actions()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ConnectionStatusLine(model: model)
                        content
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .id("pairing-content")
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: model.connectionMessage) { _, message in
                    if message != nil { reader.scrollTo("pairing-content", anchor: .top) }
                }
            }
            Divider()
            HStack(spacing: 14) {
                if model.isConnecting || model.isReconnecting {
                    Spacer(minLength: 0)
                    // Between scheduled attempts nothing is in flight, so waiting out the backoff
                    // is optional: a Mac worth retrying can be dialled at once.
                    if model.canReconnectNow {
                        Button("Try Now", action: model.reconnectNow)
                    }
                    Button("Cancel") { model.disconnect() }
                } else {
                    actions
                }
            }
        }
    }
}

/// The Mac this headset already trusts. Connecting needs no key, because its key is in this
/// Vision Pro's keychain rather than on anyone's screen. Pairing a different Mac and forgetting
/// this one are rare, so they wait behind More.
@MainActor
private struct SavedMacPanel: View {
    @ObservedObject var model: DeskClientModel
    let mac: RememberedMac
    let pairAnotherMac: () -> Void
    @State private var isConfirmingForget = false

    var body: some View {
        PanelLayout(model: model) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 18) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(.cyan)
                        .frame(width: 64, height: 64)
                        .background(.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 18))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(mac.name).font(.title2.weight(.semibold)).lineLimit(1)
                        Text(SessionCopy.savedMacDetail(mac))
                            .font(mac.address == nil ? .subheadline : .subheadline.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Text("Open VisionDesk on your Mac and choose Start Sharing, then Connect here. Your pairing key is already saved on this Vision Pro.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.lastConnectionFailure != nil {
                    Button("Pair Again…") {
                        model.disconnect()
                        pairAnotherMac()
                    }
                    Text("Use the Mac’s current pairing key or network address. Your saved pairing stays until a new connection succeeds.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } actions: {
            Menu {
                Button("Use a Different Mac", action: pairAnotherMac)
                Button("Forget This Mac…", role: .destructive) { isConfirmingForget = true }
            } label: {
                // Named, not an icon alone: the advice for a saved Mac that stopped answering says
                // to look under More.
                Label("More", systemImage: "ellipsis.circle")
            }
            Spacer(minLength: 0)
            Button("Connect", action: model.connectRemembered)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!model.canConnectRemembered)
        }
        .confirmationDialog("Forget \(mac.name)?", isPresented: $isConfirmingForget, titleVisibility: .visible) {
            Button("Forget This Mac", role: .destructive, action: model.forgetRememberedMac)
            Button("Keep It", role: .cancel) {}
        } message: {
            Text("Removes its pairing key from this Vision Pro. To connect again, you'll need the key shown on your Mac.")
        }
    }
}

/// Pairing with a key. The Macs on this network come first; a Mac on another network, reached at
/// its address over a VPN, is the one alternative, a step away. A verified connection is saved
/// for next time on its own, so there is nothing to choose about that here.
@MainActor
private struct PairingForm: View {
    @ObservedObject var model: DeskClientModel
    let savedMacName: String?
    let backToSavedMac: () -> Void
    @FocusState private var focus: Field?
    @Environment(\.scenePhase) private var scenePhase
    @State private var usesAddress = false
    @State private var isKeyVisible = false
    @State private var isTogglingKeyVisibility = false

    private enum Field: Hashable { case address, key }

    var body: some View {
        PanelLayout(model: model) {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Connect to your Mac").font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(subtitle)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Picker("Connection method", selection: $usesAddress) {
                    Text("Nearby").tag(false)
                    Text("Connect by Address").tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("connection-method")
                .onChange(of: usesAddress) { _, byAddress in
                    isTogglingKeyVisibility = false
                    isKeyVisible = false
                    focus = byAddress ? .address : nil
                }
                if usesAddress {
                    addressField
                } else {
                    nearbyList
                }
                keyField
            }
            .disabled(model.isConnecting || model.isReconnecting)
        } actions: {
            if let savedMacName {
                Button {
                    model.pairingCode = ""
                    backToSavedMac()
                } label: {
                    Label("Saved Mac", systemImage: "chevron.backward")
                }
                .accessibilityLabel("Back to \(savedMacName)")
            }
            Spacer(minLength: 0)
            if savedMacName == nil, model.canReconnectNow {
                // The retries gave up, but that Mac and its key are still known, so bringing it
                // back needs no key and no address.
                Button("Reconnect") {
                    isTogglingKeyVisibility = false
                    isKeyVisible = false
                    focus = nil
                    model.reconnectNow()
                }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityHint("Dials \(SessionCopy.macName(model.connectedName)) again without asking for a pairing key.")
                Button("Connect", action: connect)
                    .controlSize(.large)
                    .disabled(!canConnect)
            } else {
                Button("Connect", action: connect)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!canConnect)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                isTogglingKeyVisibility = false
                isKeyVisible = false
                focus = nil
            }
        }
        .onChange(of: model.pairingCode.isEmpty) { _, isEmpty in
            // The key is cleared once a connection is made, and is never left revealed for the next.
            if isEmpty {
                isTogglingKeyVisibility = false
                isKeyVisible = false
            }
        }
        .onChange(of: model.selectedPeerID) { _, _ in
            isTogglingKeyVisibility = false
            isKeyVisible = false
        }
        .onChange(of: model.isConnecting || model.isReconnecting) { _, busy in
            if busy {
                isTogglingKeyVisibility = false
                isKeyVisible = false
                focus = nil
            }
        }
        .onChange(of: focus) { previous, current in
            if current == .address {
                isTogglingKeyVisibility = false
                isKeyVisible = false
            } else if previous == .key, current != .key {
                if isTogglingKeyVisibility {
                    isTogglingKeyVisibility = false
                    focus = .key
                } else {
                    isKeyVisible = false
                }
            }
        }
        .onDisappear {
            isTogglingKeyVisibility = false
            isKeyVisible = false
        }
    }

    private var subtitle: String {
        usesAddress
            ? "Enter the host name or IP and pairing key shown in VisionDesk on your Mac."
            : "Choose a nearby Mac, then enter its pairing key."
    }

    private var canConnect: Bool { usesAddress ? model.canConnectDirectly : model.canConnect }

    private func connect() {
        guard !model.isConnecting, !model.isReconnecting else { return }
        isTogglingKeyVisibility = false
        isKeyVisible = false
        focus = nil
        if usesAddress {
            model.connectDirectly()
        } else {
            model.connect()
        }
    }

    // MARK: On this network

    @ViewBuilder
    private var nearbyList: some View {
        if model.peers.isEmpty {
            discoveryState
        } else {
            VStack(spacing: 10) {
                ForEach(model.peers) { peer in
                    peerRow(peer)
                }
            }
        }
    }

    /// While no Mac is listed: searching, which is normal and needs nothing, or the one thing to
    /// change so a Mac can appear. Searching runs on its own, so searching again is offered only
    /// when something stopped it.
    private var discoveryState: some View {
        let guidance = SessionCopy.discoveryGuidance(status: model.discoveryStatus)
        return VStack(spacing: 10) {
            if guidance.needsAttention {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
            } else {
                ProgressView()
            }
            Text(guidance.title).font(.headline)
            Text(guidance.detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if guidance.needsAttention {
                Button("Search Again", action: model.refreshDiscovery)
                    .disabled(model.isConnecting)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(14)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 17))
    }

    private func peerRow(_ peer: NearbyMac) -> some View {
        let isSelected = model.selectedPeerID == peer.id
        return Button {
            model.selectedPeerID = peer.id
            focus = .key
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "desktopcomputer").font(.title2).accessibilityHidden(true)
                Text(peer.name).font(.headline).lineLimit(1)
                Spacer()
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.cyan : Color.secondary)
                    .accessibilityHidden(true)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(isSelected ? 0.12 : 0.05), in: RoundedRectangle(cornerRadius: 17))
            .contentShape(RoundedRectangle(cornerRadius: 17))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .disabled(model.isConnecting)
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
    }

    // MARK: By address

    private var addressField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Host name or IP address").font(.subheadline.weight(.medium))
            TextField("100.64.0.42 or mac-studio.tailnet.ts.net", text: $model.directAddress)
                .accessibilityLabel("Mac host name or IP address")
                .accessibilityIdentifier("mac-address")
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.body.monospaced())
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: .address)
                .submitLabel(.next)
                .onSubmit { focus = .key }
                .disabled(model.isConnecting)
            addressHint
        }
    }

    /// Echoing the parsed form is the honest signal available before a handshake: it confirms the
    /// text is usable, not that the Mac answers.
    @ViewBuilder
    private var addressHint: some View {
        if let parsed = model.directMacAddress {
            Label("Will connect to \(parsed.formatted)", systemImage: "checkmark.circle")
                .font(.footnote)
                .foregroundStyle(.green)
                .fixedSize(horizontal: false, vertical: true)
        } else if !model.directAddress.isEmpty {
            Label("Not a usable address yet. A name or IP, with an optional :port.", systemImage: "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Uses port \(String(RemoteMacAddress.defaultPort)) unless you add another one.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Pairing key

    /// Hidden by default and shown only on request, so 32 characters can be checked against the
    /// Mac before connecting. The line beneath says what is missing; it never repeats the key.
    private var keyField: some View {
        let entry = model.keyEntry
        return VStack(alignment: .leading, spacing: 8) {
            Text("Pairing key").font(.subheadline.weight(.medium))
            HStack(spacing: 10) {
                Group {
                    if isKeyVisible {
                        TextField("32-character key", text: $model.pairingCode)
                    } else {
                        SecureField("32-character key", text: $model.pairingCode)
                    }
                }
                .privacySensitive()
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.body.monospaced())
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: .key)
                .submitLabel(.go)
                .onSubmit(connect)
                .disabled(model.isConnecting)
                .accessibilityLabel("Pairing key")
                .accessibilityIdentifier("pairing-key")
                Button {
                    let wasFocused = focus == .key
                    isTogglingKeyVisibility = wasFocused
                    isKeyVisible.toggle()
                    if wasFocused {
                        Task { @MainActor in
                            await Task.yield()
                            if isTogglingKeyVisibility {
                                isTogglingKeyVisibility = false
                                focus = .key
                            }
                        }
                    }
                } label: {
                    Image(systemName: isKeyVisible ? "eye.slash" : "eye")
                }
                .disabled(model.pairingCode.isEmpty)
                .accessibilityLabel(isKeyVisible ? "Hide pairing key" : "Show pairing key")
                .help(isKeyVisible ? "Hide pairing key" : "Show pairing key")
            }
            Label(entry == .complete && !usesAddress && model.selectedPeerID == nil
                  ? "Key complete. Select a nearby Mac or connect by address."
                  : SessionCopy.keyEntryHint(entry), systemImage: Self.symbol(for: entry))
                .font(.footnote)
                .foregroundStyle(Self.tint(for: entry))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static func symbol(for entry: SessionCopy.KeyEntry) -> String {
        switch entry {
        case .complete: return "checkmark.circle"
        case .invalidCharacters, .tooLong: return "exclamationmark.circle"
        case .empty, .partial: return "key"
        }
    }

    private static func tint(for entry: SessionCopy.KeyEntry) -> Color {
        switch entry {
        case .complete: return .green
        case .invalidCharacters, .tooLong: return .orange
        case .empty, .partial: return .secondary
        }
    }
}
