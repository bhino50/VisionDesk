import SwiftUI

/// The session's state at a glance, in the overview's header and every display window's.
@MainActor
struct ConnectionBadge: View {
    @ObservedObject var model: DeskClientModel

    var body: some View {
        Label(model.connectionLabel, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.thinMaterial, in: Capsule())
            .accessibilityLabel("Connection status")
            .accessibilityValue(model.connectionLabel)
    }

    /// A silent Mac outranks every other state here, as it does in `connectionLabel`, so the
    /// badge never shows a green "Control enabled" over a link nothing is arriving on.
    private var isSilent: Bool { model.isLinked && !model.isMacResponsive }

    private var isDialling: Bool { !model.isLinked && (model.isReconnecting || model.isConnecting) }

    private var symbol: String {
        if isSilent { return "exclamationmark.triangle.fill" }
        if model.isTestingInput { return "hand.tap" }
        if model.canControl { return "checkmark.circle.fill" }
        if isDialling { return "arrow.triangle.2.circlepath" }
        return "circle"
    }

    private var tint: Color {
        if isSilent { return .orange }
        if model.isTestingInput { return .cyan }
        if model.canControl { return .green }
        if isDialling { return .cyan }
        return .secondary
    }
}

/// Optional connection details opened deliberately from More. No keys, host addresses or
/// device identifiers are displayed, and opening this panel never changes the session.
@MainActor
struct ConnectionDetailsPanel: View {
    @ObservedObject var model: DeskClientModel
    var showsTitle = true
    @AppStorage("org.visiondesk.VisionDesk.showPerformanceHUD") private var showPerformanceHUD = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if showsTitle {
                Text("Connection details").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            }
            LabeledContent("Status", value: model.connectionLabel)
            LabeledContent("Connection", value: model.connectionRouteLabel)
            if model.isLinked {
                LabeledContent("Control", value: model.controlSummary.title)
                Text(model.controlSummary.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                LabeledContent("Screens shared", value: "\(model.displays.count)")
            } else if model.retryExhausted {
                Label("Automatic attempts finished", systemImage: "pause.circle")
                    .foregroundStyle(.orange)
            } else if model.reconnectAttempt > 0 {
                LabeledContent("Reconnect attempt", value: "\(model.reconnectAttempt) of \(DeskClientModel.reconnectDelays.count)")
            }
            if let failure = model.lastConnectionFailure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Show live performance HUD", isOn: $showPerformanceHUD)
            if model.isLinked {
                ForEach(Array(model.displays.enumerated()), id: \.element.id) { index, stream in
                    StreamConnectionDetails(stream: stream, number: index + 1)
                }
            }
            if !model.isTestingInput || !model.isMacResponsive || model.displays.isEmpty {
                Text(ConnectionDiagnostics.recoveryAdvice(
                    isLinked: model.isLinked, isResponsive: model.isMacResponsive,
                    hasDisplays: !model.displays.isEmpty, retryExhausted: model.retryExhausted,
                    isRetrying: model.isConnecting || model.isReconnecting,
                    canReconnect: model.canReconnectNow))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.canReconnectNow {
                Button("Reconnect now", action: model.reconnectNow)
                    .accessibilityHint("Ends the current connection and tries the same Mac again.")
            }
            if !model.displays.isEmpty {
                Text("Timing starts when a frame reaches this headset. A still screen sends fewer frames to save power.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.subheadline)
        .padding(18)
        .frame(maxWidth: .infinity)
    }
}

@MainActor
private struct StreamConnectionDetails: View {
    let stream: DisplayStream
    let number: Int

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 7) {
                Text("\(number) · \(stream.info.name)").font(.headline)
                LabeledContent("Picture", value: stream.isFresh() ? "Live" : "Waiting for a fresh frame")
                LabeledContent("Format", value: stream.receivedAt == nil && !stream.hasVisiblePicture ? "Waiting" : stream.usesVideo ? "H.264 video" : "Image updates")
                if stream.isFresh() {
                    if let rate = stream.decodedFPS, rate.isFinite, rate >= 0 {
                        LabeledContent("Decoded frames", value: String(format: "%.1f fps", rate))
                            .monospacedDigit()
                    }
                    if let delay = stream.lastDecodeMS, delay.isFinite, delay >= 0 {
                        LabeledContent("Receive to picture", value: String(format: "%.1f ms", delay))
                            .monospacedDigit()
                    }
                }
                LabeledContent("Displayed picture age", value: ConnectionDiagnostics.frameAge(
                    receivedAt: stream.receivedAt, now: ProcessInfo.processInfo.systemUptime))
                if let warning = stream.decodeWarning {
                    Text(warning).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
        }
    }
}

/// The source's readiness, rather than a Mac-wide grant that may outlive a source's last frame.
@MainActor
struct DisplayControlBadge: View {
    @ObservedObject var model: DeskClientModel
    let stream: DisplayStream
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let ready = model.isMacResponsive && model.canControl(displayID: stream.id)
            let paused = !model.isMacResponsive || !stream.isFresh()
            let testing = model.isTestingInput && !paused && !model.isStopPending
            Label(testing ? model.controlSummary.title : ready ? "Control ready" : paused ? "Paused" : model.controlSummary.title,
                  systemImage: testing ? "hand.tap" : ready ? "cursorarrow.rays" : paused ? "pause.circle" : model.controlSummary.symbol)
                .font(.caption.weight(.medium))
                .foregroundStyle(testing ? Color.cyan : ready ? Color.green : paused ? Color.orange : Color.secondary)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: false)
                .accessibilityHint(ready && !testing ? "Input is available on this screen."
                                   : paused && model.canControl ? "Input resumes when this screen is fresh again."
                                   : model.controlSummary.detail)
        }
    }
}

/// Shown while the linked Mac has sent nothing for longer than a healthy one is ever quiet.
///
/// It counts the silence, says whether VisionDesk will recover on its own, and offers the one
/// action that helps: dialling again when this session can, disconnecting when it cannot. A
/// one-time nearby session cannot be dialled again — that Mac stops sharing once its session
/// closes — so it is never offered a reconnection it could not deliver.
@MainActor
struct NotRespondingBanner: View {
    @ObservedObject var model: DeskClientModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
        return layout {
            HStack(alignment: .top, spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                    .frame(width: 32)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(SessionCopy.notRespondingTitle).font(.headline)
                    // The silence is read on demand rather than published, so only this line ticks.
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(SessionCopy.notRespondingDetail(
                            seconds: model.macSilence() ?? 0,
                            willRecover: model.willRecoverAutomatically,
                            canReconnect: model.canReconnectNow
                        ))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if !stacked { Spacer(minLength: 0) }
            if model.canReconnectNow {
                Button("Reconnect", action: model.reconnectNow)
                    .buttonStyle(.borderedProminent)
                    .accessibilityHint("Dials your Mac again with the key this session already verified.")
            } else {
                Button("Disconnect") { model.disconnect() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(.orange.opacity(0.3)))
    }
}

/// The overview's control card: what is true about control now, and the one control action that
/// applies. Everything it says and offers comes from `DeskClientModel.controlSummary`, so Stop is
/// available in its compact menu while there is a grant, and Request while there is not.
@MainActor
struct ControlStatusCard: View {
    @ObservedObject var model: DeskClientModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let summary = model.controlSummary
        // At AX1–AX2 the parent already stacks Disconnect below this full-width card;
        // stack internally starting at AX3 so buttons never wrap tightly while keeping
        // the overview's scrolling area above its minimum-height contract.
        let stacked = dynamicTypeSize >= .accessibility3
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 16))
        return layout {
            HStack(alignment: .center, spacing: 16) {
                Image(systemName: summary.symbol)
                    .font(.title2)
                    .foregroundStyle(Self.tint(summary.tone))
                    .frame(width: 32)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(summary.title).font(.headline)
                    // A host may supply up to 500 characters. The full message
                    // remains in Connection details without covering the displays.
                    Text(summary.detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .accessibilityLabel(summary.detail)
                }
            }
            if !stacked { Spacer(minLength: 0) }
            actionButton(summary: summary, stacked: stacked)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(dynamicTypeSize.isAccessibilitySize ? 14 : 18)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }

    @ViewBuilder
    private func actionButton(summary: SessionCopy.ControlSummary, stacked: Bool) -> some View {
        switch summary.action {
        case .requestControl:
            // Disabled exactly while `resumeControl` would refuse, so it never appears to do
            // nothing. The Mac may still decline; its answer replaces the detail above.
            Button("Request Control", action: model.resumeControl)
                .fixedSize(horizontal: !stacked, vertical: false)
                .disabled(!model.canResumeControl)
                .accessibilityHint("Asks your Mac to turn control on. Your Mac decides.")
        case .stopControl:
            Button(role: .destructive, action: model.stopControl) {
                Label("Stop Control", systemImage: "stop.circle.fill")
            }
            .fixedSize(horizontal: !stacked, vertical: false)
            .accessibilityHint("Revokes control on all displays at once. Viewing continues.")
        case .none:
            EmptyView()
        }
    }

    private static func tint(_ tone: SessionCopy.ControlSummary.Tone) -> Color {
        switch tone {
        case .active: return .green
        case .neutral: return .cyan
        case .attention: return .orange
        }
    }
}

/// Where the connection stands while no Mac is connected: progress while one is being dialled or
/// a retry is waiting, otherwise the last outcome. Nothing while there is nothing to say.
@MainActor
struct ConnectionStatusLine: View {
    @ObservedObject var model: DeskClientModel

    var body: some View {
        if let text {
            HStack(alignment: .top, spacing: 10) {
                if isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(text)
                        .foregroundStyle(isBusy ? Color.cyan : Color.secondary)
                    if let failure = model.lastConnectionFailure,
                       !text.contains(failure), !text.contains(SessionCopy.plainReason(failure)) {
                        Text(SessionCopy.plainReason(failure)).foregroundStyle(.orange)
                    }
                }
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("connection-status")
        }
    }

    private var isBusy: Bool { model.isConnecting || model.isReconnecting }

    private var text: String? {
        if let message = model.connectionMessage { return message }
        guard model.isConnecting else { return nil }
        return "Connecting to \(SessionCopy.macName(model.connectedName))…"
    }
}
