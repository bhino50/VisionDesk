import AVFoundation
import Combine
import DeskCore
import SwiftUI
import UIKit

@MainActor
struct DisplayWindow: View {
    @ObservedObject var model: DeskClientModel
    let displayID: UInt32
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var windows: DeskWindowRegistry
    @Environment(\.dismiss) private var dismiss

    // These choices and manual sizing belong to the window, even while the
    // stream is replaced. Gestures, focus receivers and typed text do not.
    @State private var mode: ScreenInteractionMode = .direct
    @State private var focusView = false
    @State private var compactChrome = false
    @State private var dimSurroundings = false
    @State private var geometryMessage: String?

    var body: some View {
        let current = model.display(id: displayID)
        ZStack {
            if let stream = current {
                ConnectedDisplay(
                    model: model,
                    stream: stream,
                    mode: $mode,
                    focusView: $focusView,
                    compactChrome: $compactChrome,
                    dimSurroundings: $dimSurroundings,
                    geometryMessage: geometryMessage
                )
                .id(ObjectIdentifier(stream))
            } else {
                placeholderView
            }
        }
        .frame(minWidth: 100, minHeight: 100)
        .background(DisplayWindowGeometry(
            imageSize: current.map { CGSize(width: $0.info.width, height: $0.info.height) } ?? .zero,
            displayID: displayID,
            resizeRequest: windows.resizeRequests[displayID],
            onSizeChanged: { size in
                guard displayID > 0 else { return }
                windows.recordWindowSize(size, for: displayID)
            },
            onFailure: { geometryMessage = $0 }
        ))
        .modifier(DeskWindowLifecycle(model: model, keyboardPresenter: .display(displayID)))
        .onAppear(perform: adoptOptions)
        .onChange(of: displayID) { _, _ in adoptOptions() }
        .onChange(of: windows.plannedOptionsToken[displayID]) { _, token in
            if token != nil { applyPlannedOptions() }
        }
        .onChange(of: mode) { _, _ in recordCurrentOptions() }
        .onChange(of: focusView) { _, _ in recordCurrentOptions() }
        .onChange(of: compactChrome) { _, _ in recordCurrentOptions() }
        .onChange(of: dimSurroundings) { _, _ in recordCurrentOptions() }
    }

    private var placeholderView: some View {
        let placeholder = SessionCopy.displayPlaceholder(
            isLinked: model.isLinked, isReconnecting: model.isReconnecting,
            isConnecting: model.isConnecting, macName: model.connectedName
        )
        return ScrollView {
            VStack(spacing: 18) {
                Image(systemName: placeholder.symbol)
                    .font(.system(size: 50, weight: .light))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(placeholder.title)
                    .font(.title2.weight(.semibold))
                Text(placeholder.detail)
                    .foregroundStyle(.secondary)
                if placeholder.showsProgress {
                    ProgressView()
                    if let message = model.connectionMessage {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let message = windows.message {
                    Text(message).font(.footnote).foregroundStyle(.orange)
                }
                // While the screen is on its way back, waiting is the next step, so opening the
                // overview is offered without being the one thing to do.
                if placeholder.showsProgress {
                    Button("Open VisionDesk") { windows.open(.overview) { openWindow(id: "desk") } }
                } else {
                    Button("Open VisionDesk") { windows.open(.overview) { openWindow(id: "desk") } }
                        .buttonStyle(.borderedProminent)
                }
                Button("Close this screen", systemImage: "xmark.rectangle") {
                    if windows.isOpen(displayID) { windows.close(.display(displayID)) }
                    else { dismiss() }
                }
            }
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .frame(minWidth: 320, minHeight: 180)
        .glassBackgroundEffect()
    }

    /// A reopened window starts from its defaults. Recording them replaces what an earlier
    /// window for this screen used, so a saved workspace matches what the wearer sees.
    private func adoptOptions() {
        if !applyPlannedOptions() { recordCurrentOptions() }
    }

    @discardableResult
    private func applyPlannedOptions() -> Bool {
        guard displayID > 0, let planned = windows.consumePlannedOptions(for: displayID) else { return false }
        let resolvedMode = planned.interactionMode.flatMap(ScreenInteractionMode.init(rawValue:)) ?? mode
        mode = resolvedMode
        focusView = planned.focusView
        compactChrome = planned.compactChrome
        dimSurroundings = planned.dimSurroundings
        let recorded = SavedWorkspace.ScreenOptions(
            interactionMode: resolvedMode.rawValue,
            focusView: planned.focusView,
            compactChrome: planned.compactChrome,
            dimSurroundings: planned.dimSurroundings
        )
        if windows.screenOptions[displayID] != recorded {
            windows.recordScreenOptions(recorded, for: displayID)
        }
        return true
    }

    private func recordCurrentOptions() {
        guard displayID > 0 else { return }
        let options = SavedWorkspace.ScreenOptions(
            interactionMode: mode.rawValue,
            focusView: focusView,
            compactChrome: compactChrome,
            dimSurroundings: dimSurroundings
        )
        guard windows.screenOptions[displayID] != options else { return }
        windows.recordScreenOptions(options, for: displayID)
    }
}

@MainActor
private struct ConnectedDisplay: View {
    @ObservedObject var model: DeskClientModel
    let stream: DisplayStream
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var windows: DeskWindowRegistry
    @Environment(\.dynamicTypeSize) private var typeSize
    @Binding var mode: ScreenInteractionMode
    @Binding var focusView: Bool
    @Binding var compactChrome: Bool
    @Binding var dimSurroundings: Bool
    let geometryMessage: String?
    @AppStorage("org.visiondesk.VisionDesk.showPerformanceHUD") private var showPerformanceHUD = false
    private enum Accessory { case dock, help, details }
    private enum Sheet: Identifiable, Equatable {
        case savedScreens
        case keyboard(DeskClientModel.KeyboardPresentationTarget)
        var id: String {
            switch self {
            case .savedScreens: return "savedScreens"
            case .keyboard(let target): return target.id.uuidString
            }
        }
    }
    private struct SizePreset: Identifiable {
        let title: String
        let width: CGFloat
        var id: String { title }
    }
    private struct MacShortcut: Identifiable {
        let title: String
        let key: String
        let symbol: String
        var id: String { key }
    }
    private static let sizePresets: [SizePreset] = [
        SizePreset(title: "Small", width: 800),
        SizePreset(title: "Medium", width: 1_120),
        SizePreset(title: "Large", width: 1_480),
        SizePreset(title: "Cinema", width: 1_920),
    ]
    private static let macShortcuts: [MacShortcut] = [
        MacShortcut(title: "Spotlight", key: "cmd+space", symbol: "magnifyingglass"),
        MacShortcut(title: "Switch App (⌘Tab)", key: "cmd+tab", symbol: "square.on.square"),
        MacShortcut(title: "Mission Control", key: "ctrl+up", symbol: "rectangle.3.group"),
        MacShortcut(title: "Previous Space", key: "ctrl+left", symbol: "arrow.left.square"),
        MacShortcut(title: "Next Space", key: "ctrl+right", symbol: "arrow.right.square"),
        MacShortcut(title: "Reload (⌘R)", key: "cmd+r", symbol: "arrow.clockwise"),
        MacShortcut(title: "New Tab (⌘T)", key: "cmd+t", symbol: "plus.square"),
        MacShortcut(title: "Close Tab (⌘W)", key: "cmd+w", symbol: "xmark.square"),
        MacShortcut(title: "Address Bar (⌘L)", key: "cmd+l", symbol: "magnifyingglass.circle"),
        MacShortcut(title: "Zoom In", key: "cmd+equal", symbol: "plus.magnifyingglass"),
        MacShortcut(title: "Zoom Out", key: "cmd+minus", symbol: "minus.magnifyingglass"),
        MacShortcut(title: "Actual Size", key: "cmd+0", symbol: "1.magnifyingglass"),
    ]
    @State private var presentedSheet: Sheet?
    @State private var accessory: Accessory?
    @State private var gestureToken = UUID()

    var body: some View {
        DisplaySurface(model: model, stream: stream, mode: mode)
            .id(gestureToken)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Keep the native receiver in the screen's content window, outside the
            // remote gesture subtree. Ornament windows may not be key responders.
            .overlay(alignment: .bottom) {
                HardwareKeyboardInput(model: model, displayID: stream.id)
            }
            .preferredSurroundingsEffect(dimSurroundings ? .dark : nil)
            .ornament(visibility: compactChrome ? .hidden : .visible,
                      attachmentAnchor: .scene(.top),
                      contentAlignment: .bottom) {
                if !compactChrome { topOrnament }
            }
            .ornament(attachmentAnchor: .scene(.bottom), contentAlignment: .top) {
                if compactChrome { compactBottomPill } else { bottomOrnament }
            }
            .ornament(attachmentAnchor: .scene(.trailing), contentAlignment: .leading) {
                if let accessory { accessoryOrnament(accessory) }
            }
            .sheet(item: $presentedSheet) { selected in
                sheetContent(for: selected)
            }
            .onChange(of: model.keyboardPresentationTarget) { _, target in
                if let target, !target.usesHardwareKeyboard, target.presenter == .display(stream.id) {
                    if presentedSheet == .savedScreens { model.closeKeyboard(target) }
                    else { presentedSheet = .keyboard(target) }
                } else if case .keyboard = presentedSheet {
                    presentedSheet = nil
                }
            }
            .onChange(of: presentedSheet) { _, _ in gestureToken = UUID() }
            .onChange(of: model.isTestingInput) { _, _ in gestureToken = UUID() }
            .onChange(of: model.dockLauncher.isAvailable) { _, available in
                if !available && accessory == .dock { accessory = nil }
            }
            .onChange(of: mode) { _, _ in
                // Replacing the surface ends its own active pinch in onDisappear; its recognizer
                // cannot continue in the previous mode after the selection has changed.
                gestureToken = UUID()
            }
            .onChange(of: accessory) { _, _ in gestureToken = UUID() }
            .onChange(of: focusView) { _, _ in
                // Resizing the visible surface ends any previous coordinate space's pinch.
                gestureToken = UUID()
            }
    }

    private var topOrnament: some View {
        VStack(spacing: 6) {
            header
            if showPerformanceHUD {
                PerformanceHUDPill(stream: stream)
            }
            if let notice = model.clipboardNotice {
                Label(notice, systemImage: "doc.on.clipboard")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let message = windows.message ?? geometryMessage {
                Text(message).font(.footnote).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(minWidth: 320,
               idealWidth: typeSize.isAccessibilitySize ? 720 : 660,
               maxWidth: typeSize.isAccessibilitySize ? 840 : 760)
        .glassBackgroundEffect()
        .padding(.bottom, 8)
    }

    private var bottomOrnament: some View {
        VStack(spacing: 8) {
            inputToolbar
            hardwareKeyboardStatus
            if !focusView {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    Text(controlHint(model, stream: stream, mode: mode))
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .frame(minWidth: 320,
               idealWidth: typeSize.isAccessibilitySize ? 720 : 620,
               maxWidth: typeSize.isAccessibilitySize ? 820 : 680)
        .glassBackgroundEffect()
        .padding(.top, 8)
    }

    private var compactBottomPill: some View {
        HStack(spacing: 8) {
            Button("Show controls", systemImage: "slider.horizontal.3") {
                compactChrome = false
            }
            dimToggleButton
            if model.controlSummary.action == .stopControl {
                stopControlButton
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassBackgroundEffect()
        .padding(.top, 8)
    }

    private func accessoryOrnament(_ accessory: Accessory) -> some View {
        VStack(alignment: .trailing, spacing: 6) {
            Button("Done", systemImage: "xmark") { self.accessory = nil }
            ScrollView {
                switch accessory {
                case .dock: MacDockLauncher(model: model, expanded: true, defaultDisplayID: stream.id)
                case .help: ScreenControlHelpPanel(mode: mode)
                case .details: ConnectionDetailsPanel(model: model)
                }
            }
        }
        .padding(12)
        .frame(width: typeSize.isAccessibilitySize ? 480 : 388, height: 560)
        .glassBackgroundEffect()
        .padding(.leading, 14)
    }

    @ViewBuilder
    private func sheetContent(for selected: Sheet) -> some View {
        switch selected {
        case .savedScreens:
            SavedScreensPanel(model: model, registry: windows, store: windows.savedScreens)
        case .keyboard(let target):
            KeyboardSheet(model: model, target: target)
        }
    }

    @ViewBuilder
    private var hardwareKeyboardStatus: some View {
        if let target = model.keyboardPresentationTarget,
           target.usesHardwareKeyboard, target.displayID == stream.id {
            HStack(spacing: 8) {
                Label("Physical keyboard ready", systemImage: "keyboard")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("Stop typing", systemImage: "xmark.circle.fill") {
                    model.closeKeyboard(target)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss physical keyboard")
                .help("Stop typing with physical keyboard")
            }
            .accessibilityIdentifier("hardware-keyboard-status")
        }
    }

    private var inputToolbar: some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        return TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            layout {
                // Four full titles cannot fit beside Request Control or at very large type.
                // Keep readable labels in a compact mode menu.
                if typeSize >= .xxLarge || model.controlSummary.action != .stopControl {
                    modePicker.pickerStyle(.menu)
                } else {
                    modePicker.pickerStyle(.segmented)
                        .frame(maxWidth: .infinity)
                }
                if !stacked { Spacer(minLength: 0) }
                HStack(spacing: 10) {
                    mouseMenu
                    if stacked { Spacer(minLength: 0) }
                    controlAction
                }
            }
        }
    }

    private var mouseMenu: some View {
        Menu {
            Button("Left click", systemImage: "cursorarrow.click") {
                model.clickAtLastPointer(displayID: stream.id)
            }
            .disabled(!model.canClick(displayID: stream.id))
            Button("Right click") {
                model.click(displayID: stream.id, action: "rightClick")
            }
            .disabled(!model.canClick(displayID: stream.id))
            Button("Double click") {
                model.click(displayID: stream.id, action: "doubleClick")
            }
            .disabled(!model.canClick(displayID: stream.id))
            Divider()
            Button("Center pointer", systemImage: "scope") {
                model.placePointer(displayID: stream.id, at: CGPoint(x: 0.5, y: 0.5))
            }
            .disabled(!model.canPlacePointer(displayID: stream.id))
        } label: {
            Label("Mouse", systemImage: "computermouse")
                .labelStyle(.iconOnly)
        }
        .help("Mouse actions")
        .accessibilityHint("Click actions use the last pointer position on this screen.")
    }

    @ViewBuilder
    private var controlAction: some View {
        switch model.controlSummary.action {
        case .requestControl:
            Button("Request Control", action: model.resumeControl)
                .disabled(!model.canResumeControl)
                .accessibilityHint("Asks your Mac to allow input. Your Mac decides.")
        case .stopControl:
            stopControlButton
        case .none:
            Label(model.controlSummary.title, systemImage: model.controlSummary.symbol)
                .font(.caption)
        }
    }

    private var modePicker: some View {
        Picker("Interaction mode", selection: $mode) {
            ForEach(ScreenInteractionMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .disabled(!model.canControl(displayID: stream.id))
        .accessibilityHint("Changes how a pinch or tap acts on this screen.")
    }

    private var header: some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            headerIdentity
                .layoutPriority(-1)
            if !stacked { Spacer(minLength: 0) }
            headerControls
                .fixedSize(horizontal: !stacked, vertical: false)
        }
    }

    private var headerIdentity: some View {
        HStack(spacing: 10) {
            Text("\(screenNumber)")
                .font(.headline.monospacedDigit())
                .foregroundStyle(.cyan)
                .frame(width: 34, height: 34)
                .background(.white.opacity(0.08), in: Circle())
                .accessibilityLabel("Screen \(screenNumber)")
            VStack(alignment: .leading, spacing: 3) {
                Text(stream.info.name).font(.headline).lineLimit(1)
                if !focusView {
                    Text("\(model.connectedName) · \(String(stream.info.width)) × \(String(stream.info.height))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private var stopControlButton: some View {
        Button(role: .destructive, action: model.stopControl) {
            Text("Stop")
        }
        // A grant can always be stopped, even if this display has gone stale.
        .disabled(!model.isMacControlEnabled)
        .accessibilityLabel("Stop control on all displays")
        .help("Stop control on all displays")
    }

    private var dimToggleButton: some View {
        let label = dimSurroundings ? "Brighten surroundings" : "Dim surroundings"
        return Button(label, systemImage: dimSurroundings ? "moon.fill" : "moon") {
            dimSurroundings.toggle()
        }
        .labelStyle(.iconOnly)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityValue(dimSurroundings ? "On" : "Off")
    }

    private var headerControls: some View {
        HStack(spacing: 10) {
            if #available(visionOS 26.0, *) {
                SurfaceSnappingBadge()
            }
            DisplayControlBadge(model: model, stream: stream)
            if typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            if !model.isMacResponsive, model.canReconnectNow {
                Button("Reconnect", action: model.reconnectNow)
                    .accessibilityHint("Dials your Mac again with the key this session already verified.")
            }
            if model.dockLauncher.isAvailable {
                Button("Dock", systemImage: "dock.rectangle") {
                    accessory = accessory == .dock ? nil : .dock
                }
                .labelStyle(.iconOnly)
                .help("Mac Dock apps")
                .accessibilityLabel("Mac Dock apps")
            }
            Button("Keyboard", systemImage: "keyboard") {
                accessory = nil
                if let target = model.openKeyboard(displayID: stream.id, presenter: .display(stream.id)) {
                    presentedSheet = .keyboard(target)
                }
            }
            .labelStyle(.iconOnly)
            .disabled(model.isTestingInput)
            .help(model.isTestingInput ? "Keyboard unavailable during gesture testing" : "Keyboard")
            .accessibilityLabel("Text and keyboard shortcuts")
            moreOptionsMenu
        }
    }

    private var moreOptionsMenu: some View {
        Menu {
            Button(focusView ? "Show screen details" : "Focus view",
                   systemImage: "arrow.up.left.and.arrow.down.right") { focusView.toggle() }
            displayViewSubmenu
            clipboardSubmenu
            macShortcutsSubmenu
            Divider()
            Button("Workspaces…", systemImage: "square.and.arrow.down") {
                if let target = model.keyboardPresentationTarget, target.presenter == .display(stream.id) {
                    model.closeKeyboard(target)
                }
                presentedSheet = .savedScreens
            }
            .disabled(model.workspaceRoute == nil)
            .accessibilityIdentifier("display-save-screens")
            QuickWorkspacesMenu(
                route: model.workspaceRoute,
                displays: model.displays.map(\.info),
                registry: windows,
                store: windows.savedScreens,
                beforeRestore: { gestureToken = UUID() }
            )
            RestoreSavedScreensButton(model: model, registry: windows, store: windows.savedScreens,
                                      beforeRestore: { gestureToken = UUID() })
            screensSubmenu
            Divider()
            Button("Connection details", systemImage: "info.circle") { accessory = .details }
            Button("Screen control help", systemImage: "questionmark.circle") { accessory = .help }
            Button("Display overview", systemImage: "square.grid.2x2") {
                windows.open(.overview) { openWindow(id: "desk") }
            }
            Divider()
            Button("Close this screen", systemImage: "xmark.rectangle") {
                if windows.isOpen(stream.id) { windows.close(.display(stream.id)) }
                else { dismiss() }
            }
            Button("Close all screens", systemImage: "rectangle.stack.badge.minus") {
                windows.open(.overview) { openWindow(id: "desk") }
                windows.closeAllDisplays()
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("More screen options")
    }

    private var displayViewSubmenu: some View {
        Menu("Display & View", systemImage: "slider.horizontal.3") {
            Button(compactChrome ? "Full controls" : "Minimal controls",
                   systemImage: compactChrome ? "slider.horizontal.3" : "rectangle.compress.vertical") {
                compactChrome.toggle()
            }
            Toggle("Dim surroundings", systemImage: dimSurroundings ? "moon.fill" : "moon",
                   isOn: $dimSurroundings)
            Toggle("Performance HUD", systemImage: "gauge.with.dots.needle.33percent",
                   isOn: $showPerformanceHUD)
            sizeSubmenu
            Divider()
            Button("Refresh screen", systemImage: "arrow.clockwise") {
                model.requestKeyframe(displayID: stream.id)
            }
            .disabled(!model.isLinked)
        }
    }

    private var sizeSubmenu: some View {
        Menu("Size", systemImage: "aspectratio") {
            ForEach(Self.sizePresets) { preset in
                Button(preset.title) { requestPresetWidth(preset.width) }
            }
        }
    }

    private var isClipboardUnavailable: Bool {
        !model.isLinked || !model.isMacResponsive || !model.canControl || model.isTestingInput
    }

    @ViewBuilder
    private var clipboardSubmenu: some View {
        if model.supportsClipboardSync {
            let unavailable = isClipboardUnavailable
            Menu("Clipboard", systemImage: "doc.on.clipboard") {
                Button("Paste Vision Pro → Mac", systemImage: "arrow.up.doc") {
                    guard !isClipboardUnavailable,
                          let text = UIPasteboard.general.string, !text.isEmpty else { return }
                    model.sendClipboardToMac(text)
                }
                .disabled(unavailable)
                Button("Copy Mac → Vision Pro", systemImage: "arrow.down.doc") {
                    guard !isClipboardUnavailable else { return }
                    model.requestClipboardFromMac()
                }
                .disabled(unavailable)
            }
        }
    }

    @ViewBuilder
    private var macShortcutsSubmenu: some View {
        if model.supportsSystemShortcutKeys {
            let unavailable = model.isTestingInput || !model.canControl(displayID: stream.id)
            Menu("Mac shortcuts", systemImage: "command") {
                ForEach(Self.macShortcuts) { shortcut in
                    Button(shortcut.title, systemImage: shortcut.symbol) {
                        sendMacShortcut(shortcut.key)
                    }
                    .disabled(unavailable)
                }
            }
        }
    }

    private var screensSubmenu: some View {
        Menu("Screens", systemImage: "display") {
            ForEach(model.displays) { display in
                let number = (model.displays.firstIndex(where: { $0.id == display.id }) ?? 0) + 1
                Button("\(number) · \(display.info.name)", systemImage: "display") {
                    DisplayWindowActivity.open(displayIDs: [display.id], registry: windows, using: openWindow)
                }
            }
        }
    }

    private func requestPresetWidth(_ width: CGFloat) {
        let aspect = DisplayGeometry.previewAspectRatio(image: stream.imageSize)
        let height = (width / aspect).rounded()
        guard height.isFinite, height > 0 else { return }
        windows.requestWindowSize(CGSize(width: width, height: height), for: stream.id)
    }

    private func sendMacShortcut(_ key: String) {
        if DeskMessage.systemKeys.contains(key) {
            model.sendSystemShortcut(key, displayID: stream.id)
        } else {
            model.sendKey(key, displayID: stream.id)
        }
    }

    private var screenNumber: Int {
        (model.displays.firstIndex(where: { $0.id == stream.id }) ?? 0) + 1
    }
}

@available(visionOS 26.0, *)
@MainActor
private struct SurfaceSnappingBadge: View {
    @Environment(\.surfaceSnappingInfo) private var snappingInfo

    var body: some View {
        if snappingInfo.isSnapped {
            Label("Snapped", systemImage: "pin.fill")
                .labelStyle(.iconOnly)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(.thinMaterial, in: Capsule())
                .accessibilityLabel("Snapped to surface")
                .help("Snapped to a nearby surface")
        }
    }
}

@MainActor
private struct PerformanceHUDPill: View {
    let stream: DisplayStream

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let text = summary
            Text(text)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.thinMaterial, in: Capsule())
                .lineLimit(1)
                .accessibilityLabel(text)
        }
    }

    private var summary: String {
        let fpsText: String
        if let fps = stream.decodedFPS, fps.isFinite, fps >= 0 {
            fpsText = "\(Int(min(fps, 9_999).rounded()))"
        } else {
            fpsText = "–"
        }
        let msText: String
        if let ms = stream.lastDecodeMS, ms.isFinite, ms >= 0 {
            msText = String(format: "%.1f", ms)
        } else {
            msText = "–"
        }
        let size = stream.imageSize
        let width = size.width.isFinite && size.width > 0 ? Int(min(size.width, 99_999).rounded()) : stream.info.width
        let height = size.height.isFinite && size.height > 0 ? Int(min(size.height, 99_999).rounded()) : stream.info.height
        return "\(fpsText) fps · \(msText) ms · \(width)×\(height)"
    }
}

@MainActor
private struct QuickWorkspacesMenu: View {
    let route: MacRoute?
    let displays: [DisplayInfo]
    let registry: DeskWindowRegistry
    @ObservedObject var store: SavedScreenSetStore
    @Environment(\.openWindow) private var openWindow
    var beforeRestore: () -> Void = {}

    private var saved: [SavedWorkspace] {
        guard let route else { return [] }
        return store.workspaces(for: route)
    }

    var body: some View {
        if !saved.isEmpty {
            Menu("Workspaces", systemImage: "rectangle.3.group") {
                ForEach(saved) { workspace in
                    Button {
                        beforeRestore()
                        registry.restoreWorkspace(workspace, displays: displays, using: openWindow)
                    } label: {
                        Label(workspace.isDefault ? "\(workspace.name) (Default)" : workspace.name,
                              systemImage: workspace.symbol)
                    }
                    .disabled(store.resolve(workspace, displays: displays).isEmpty)
                }
            }
        }
    }
}

private struct ScreenControlHelpPanel: View {
    let mode: ScreenInteractionMode

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Control this screen").font(.title3.weight(.semibold))
            Label(mode.instruction, systemImage: mode.symbol)
            Label("Center Pointer places the Mac pointer in the middle without clicking. The click buttons act at its current position on this screen.",
                  systemImage: "scope")
            Label("Use the window bar to move this screen in your space, and a lower corner to resize it. Focus view gives the desktop more room.",
                  systemImage: "arrow.up.left.and.arrow.down.right")
            Label("Click the Mac text field you want first. Keyboard sends typing and shortcuts to the focused Mac app.",
                  systemImage: "keyboard")
            Label("Stop Control disables input on every screen. Request Control asks your Mac to enable it again.",
                  systemImage: "stop.circle")
        }
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
        .padding(26)
        .frame(maxWidth: .infinity)
    }
}

/// One source for the "can I interact with this screen" copy, shared by the footer and the
/// accessibility hint so they cannot disagree with the buttons beside them. The per-display
/// gate also covers a frame that has gone stale, which the Mac-control copy would misexplain,
/// and a Pointer screen whose pointer has not been placed, where a tap clicks nothing yet.
@MainActor
private func controlHint(
    _ model: DeskClientModel, stream: DisplayStream, mode: ScreenInteractionMode
) -> String {
    if model.isMacResponsive && (model.isStopPending || model.isTestingInput) {
        return model.controlSummary.detail
    }
    return SessionCopy.controlHint(
        canControlDisplay: model.canControl(displayID: stream.id),
        canControlMac: model.canControl,
        isMacResponsive: model.isMacResponsive,
        mode: mode,
        pointerPlaced: model.pointedDisplayIDs.contains(stream.id)
    )
}

@MainActor
private final class PinchTarget: ObservableObject {
    @Published private(set) var point: CGPoint?
    private var fade: Task<Void, Never>?

    func show(_ point: CGPoint?, briefly: Bool = false) {
        fade?.cancel()
        fade = nil
        if self.point != point { self.point = point }
        if briefly {
            fade = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
                self?.point = nil
            }
        }
    }
}

@MainActor
private struct TargetRing: View {
    @ObservedObject var target: PinchTarget
    let rect: CGRect

    var body: some View {
        if let point = target.point {
            Circle().stroke(.cyan.opacity(0.85), lineWidth: 2)
                .frame(width: 18, height: 18)
                .position(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
        }
    }
}

private struct DisplayHitRegion: Shape {
    let imageRect: CGRect
    /// `rect` is deliberately unused: `imageRect` is already expressed in this view's local
    /// space, which is the same space `rect` describes, so re-deriving it would only risk
    /// disagreeing with the coordinates the gesture normalizes against.
    func path(in rect: CGRect) -> Path {
        Path { $0.addRect(imageRect) }
    }
}

/// How a pinch on the surface splits between a click and a pan, kept apart from the view so the
/// rules can be checked directly. The surface builds its real gesture from these values.
enum ScreenGesturePolicy {
    /// Local points a Pointer pinch must travel before it pans rather than taps: small enough
    /// that deliberate pointing starts at once, large enough that click jitter never moves the
    /// pointer.
    static let pointerPanThreshold: CGFloat = 10
    static let dragHoldDuration: Double = 0.26
    /// Travel within the hold period that shows the hand was already moving, not holding still.
    static let holdSlop: CGFloat = 5
    static let secondaryHoldDuration: Double = 0.68

    /// Ordinary motion must never hold a Mac mouse button; only a recognized hold can drag.
    static func panMode(holdRecognized: Bool) -> ScreenInteractionMode {
        holdRecognized ? .direct : .scroll
    }

    /// Direct and Trackpad taps take precedence over pans. Their exclusive recognizer
    /// makes each pinch a tap or a drag, never both. Explicit Drag and Scroll have no tap.
    static func tapClicks(in mode: ScreenInteractionMode) -> Bool { mode == .pointer || mode == .direct }

    /// Direct and Trackpad pans wait for real travel; Drag and Scroll start on pinch-down.
    static func panMinimumDistance(for mode: ScreenInteractionMode) -> CGFloat {
        tapClicks(in: mode) ? pointerPanThreshold : 0
    }

    /// A trackpad stroke may continue beyond the picture without losing hand travel.
    /// Absolute modes still clamp to its edge; only the resulting remote pointer is clamped
    /// for relative strokes. The initial pinch remains confined to the image by the caller.
    static func gesturePoint(_ location: CGPoint, in size: CGSize, image: CGSize,
                             mode: ScreenInteractionMode) -> CGPoint? {
        guard mode == .pointer else {
            return DisplayGeometry.normalized(location, in: size, image: image, clampToImage: true)
        }
        guard location.x.isFinite, location.y.isFinite,
              let rect = DisplayGeometry.imageRect(in: size, image: image) else { return nil }
        let point = CGPoint(x: (location.x - rect.minX) / rect.width,
                            y: (location.y - rect.minY) / rect.height)
        return point.x.isFinite && point.y.isFinite ? point : nil
    }
}

@MainActor
private struct ScreenPicture: UIViewRepresentable {
    let stream: DisplayStream

    final class VideoLayerView: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

        var displayLayer: AVSampleBufferDisplayLayer {
            layer as! AVSampleBufferDisplayLayer
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .black
            displayLayer.videoGravity = .resizeAspect
            displayLayer.backgroundColor = UIColor.black.cgColor
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }
    }

    final class PictureView: UIView {
        let imageView: UIImageView = {
            let view = UIImageView()
            view.contentMode = .scaleAspectFit
            view.clipsToBounds = true
            view.isUserInteractionEnabled = false
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            return view
        }()
        let videoView: VideoLayerView = {
            let view = VideoLayerView()
            view.isHidden = true
            return view
        }()
        var videoLayer: AVSampleBufferDisplayLayer { videoView.displayLayer }
        weak var stream: DisplayStream?
        var bindings: Set<AnyCancellable> = []

        override init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
            isUserInteractionEnabled = false
            setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            addSubview(imageView)
            // Layer the video display view above the fallback image view so UIKit manages
            // bounds, contentsScale, and visionOS compositor backing cleanly.
            addSubview(videoView)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            if imageView.frame != bounds { imageView.frame = bounds }
            if videoView.frame != bounds { videoView.frame = bounds }
        }

        func applyVideoVisibility(showVideo: Bool) {
            let hideVideo = !showVideo
            if videoView.isHidden != hideVideo {
                videoView.isHidden = hideVideo
            }
            if imageView.isHidden != showVideo {
                imageView.isHidden = showVideo
            }
        }
    }

    func makeUIView(context: Context) -> PictureView { PictureView() }

    func updateUIView(_ view: PictureView, context: Context) {
        guard view.stream !== stream else { return }
        view.stream?.detachVideoLayer(view.videoLayer)
        view.bindings.removeAll()
        view.stream = stream
        stream.attachVideoLayer(view.videoLayer)
        // The video feed changes only the backing picture. Keep the gesture host,
        // toolbar, hand target and accessibility tree out of the frame loop.
        stream.$image
            .sink { [weak view, weak stream] image in
                guard let view else { return }
                view.imageView.image = image
                if let stream {
                    view.applyVideoVisibility(showVideo: stream.hasLiveVideoLayerFrame && stream.usesVideo)
                }
            }
            .store(in: &view.bindings)
        stream.$hasLiveVideoLayerFrame
            .removeDuplicates()
            .sink { [weak view, weak stream] hasLive in
                guard let view, let stream else { return }
                view.applyVideoVisibility(showVideo: hasLive && stream.usesVideo)
            }
            .store(in: &view.bindings)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PictureView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    static func dismantleUIView(_ view: PictureView, coordinator: ()) {
        view.stream?.detachVideoLayer(view.videoLayer)
        view.stream = nil
        view.bindings.removeAll()
        view.imageView.image = nil
        view.applyVideoVisibility(showVideo: false)
    }
}

@MainActor
private struct DisplaySurface: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: DeskClientModel
    let stream: DisplayStream
    let mode: ScreenInteractionMode
    @State private var contacts = ScreenContacts<SpatialEventCollection.Event.ID>()
    @GestureState private var gestureIsActive = false
    @State private var renderedSize: CGSize?
    @State private var hasLiveVideoLayerFrame: Bool
    @State private var metadata: DisplayInfo?
    @State private var pictureIsFresh: Bool
    // The gesture host does not subscribe to target changes. Only TargetRing
    // observes hand positions, so a callback does not invalidate the video body.
    @State private var pinchTarget = PinchTarget()
    /// Until when the "place the pointer first" prompt shows after a refused tap.
    @State private var placementPromptUntil: Date?

    init(model: DeskClientModel, stream: DisplayStream, mode: ScreenInteractionMode) {
        _model = ObservedObject(wrappedValue: model)
        self.stream = stream
        self.mode = mode
        _renderedSize = State(initialValue: stream.frameSize)
        _hasLiveVideoLayerFrame = State(initialValue: stream.hasLiveVideoLayerFrame)
        _pictureIsFresh = State(initialValue: stream.isFresh())
    }

    /// Reads both tracked states so SwiftUI re-evaluates overlays when picture presence
    /// transitions while keeping `stream.hasVisiblePicture` authoritative.
    private var hasPicture: Bool {
        let tracked = renderedSize != nil || hasLiveVideoLayerFrame
        return tracked ? stream.hasVisiblePicture : stream.hasVisiblePicture
    }

    /// Long enough to read one sentence, short enough not to linger over the screen.
    private static let placementPromptDuration: TimeInterval = 3

    private func picture(in size: CGSize) -> some View {
        let _ = hasPicture
        return ZStack {
            Color.black
            ScreenPicture(stream: stream)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            if mode != .pointer, model.canControl(displayID: stream.id),
               let rect = DisplayGeometry.imageRect(in: size, image: stream.imageSize) {
                // Local target feedback follows the hand immediately. The streamed Mac
                // cursor remains authoritative; this ring is only the current pinch target.
                TargetRing(target: pinchTarget, rect: rect)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                statusOverlay(at: context.date)
            }
            HardwarePointerInput(model: model, displayID: stream.id, imageSize: stream.imageSize,
                                 onSelectScreen: { model.selectHardwareKeyboard(displayID: stream.id) })
        }
        .frame(width: size.width, height: size.height)
        .contentShape(DisplayHitRegion(imageRect: DisplayGeometry.imageRect(in: size, image: stream.imageSize) ?? .zero))
    }

    @ViewBuilder
    private func statusOverlay(at date: Date) -> some View {
        if !stream.isFresh() {
            if !hasPicture {
                waitingOverlay
            } else {
                Label("Recovering screen…", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.thinMaterial, in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(14)
                    .allowsHitTesting(false)
            }
        } else if let until = placementPromptUntil, date < until {
            VStack {
                Spacer(minLength: 0)
                Label(SessionCopy.pointerPlacementHint, systemImage: "cursorarrow.motionlines")
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(.regularMaterial, in: Capsule())
                    .padding(24)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var waitingOverlay: some View {
        ScrollView {
            VStack(spacing: 8) {
                ProgressView()
                Text("Waiting for your screen")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Text(SessionCopy.pausedScreenDetail(decodeWarning: stream.decodeWarning,
                                                    isMacResponsive: model.isMacResponsive))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)
            .padding(16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            .padding(12)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .allowsHitTesting(false)
    }

    private var interactivePicture: some View {
        GeometryReader { geometry in
            picture(in: geometry.size)
                .simultaneousGesture(surfaceGesture(in: geometry.size))
                .onChange(of: geometry.size) { _, _ in
                    // A resized picture has a new coordinate space. Never continue a held
                    // button with coordinates normalized against the previous geometry.
                    cancelSurfaceGesture()
                }
        }
    }

    private var accessiblePicture: some View {
        interactivePicture
            // The last frame may be the last change from the stream. Refresh the
            // assistive label when that picture expires, even in a silent session.
            .task(id: ObjectIdentifier(stream)) {
                while !Task.isCancelled {
                    let fresh = stream.isFresh()
                    if fresh != pictureIsFresh {
                        pictureIsFresh = fresh
                        if !fresh { cancelSurfaceGesture() }
                    }
                    do { try await Task.sleep(for: .milliseconds(500)) }
                    catch { return }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(stream.info.name), \(pictureIsFresh ? "live screen" : "waiting for a fresh frame")")
            .accessibilityHint(controlHint(model, stream: stream, mode: mode))
            // An assistive activation has no hand position, so the
            // primary action clicks where this display's pointer already is, as a Pointer tap
            // and the toolbar's Left click do. Until something has placed that pointer, the
            // clicks are refused out loud, and the named placement action is the explicit,
            // click-free way to give them a position.
            .accessibilityAction {
                guard scenePhase == .active else { return }
                announceIfUnplaced()
                model.clickAtLastPointer(displayID: stream.id)
            }
            .accessibilityAction(named: "Right click") {
                guard scenePhase == .active else { return }
                announceIfUnplaced()
                model.click(displayID: stream.id, action: "rightClick")
            }
            .accessibilityAction(named: "Double click") {
                guard scenePhase == .active else { return }
                announceIfUnplaced()
                model.click(displayID: stream.id, action: "doubleClick")
            }
            .accessibilityAction(named: Text(SessionCopy.placePointerActionName)) {
                guard scenePhase == .active else { return }
                model.placePointer(displayID: stream.id, at: CGPoint(x: 0.5, y: 0.5))
            }
    }

    var body: some View {
        accessiblePicture
            .onReceive(stream.$frameSize.removeDuplicates()) { size in
                if size != renderedSize {
                    cancelSurfaceGesture()
                    renderedSize = size
                }
            }
            .onReceive(stream.$hasLiveVideoLayerFrame.removeDuplicates()) { hasLive in
                if hasLive != hasLiveVideoLayerFrame {
                    hasLiveVideoLayerFrame = hasLive
                    let fresh = stream.isFresh()
                    if fresh != pictureIsFresh {
                        pictureIsFresh = fresh
                        if !fresh { cancelSurfaceGesture() }
                    }
                }
            }
            .onReceive(stream.$info.removeDuplicates()) { info in
                if metadata != info { cancelSurfaceGesture(); metadata = info }
            }
            .onChange(of: model.canControl) { _, allowed in
                if !allowed { cancelSurfaceGesture() }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .onChange(of: scenePhase) { _, phase in
                // A different window may still be active, keeping the connection and
                // its control grant alive. Only release the pinch owned by this view.
                if phase != .active { cancelSurfaceGesture() }
            }
            .onChange(of: gestureIsActive) { _, active in
                if !active { settleInterruptedGesture() }
            }
            .onDisappear(perform: cancelSurfaceGesture)
    }

    /// SwiftUI resets gesture state for a completed and a cancelled gesture alike, in no promised
    /// order with `onEnded`. Waiting one turn lets a completed pinch deliver its click first.
    private func settleInterruptedGesture() {
        let observed = contacts.current
        Task { @MainActor in
            if let token = contacts.abandonCollection(observed) {
                model.cancelGesture(token: token)
                pinchTarget.show(nil)
            }
        }
    }

    private func cancelSurfaceGesture() {
        if let token = contacts.cancel() { model.cancelGesture(token: token) }
        pinchTarget.show(nil)
        placementPromptUntil = nil
    }

    private func surfaceGesture(in size: CGSize) -> some Gesture {
        SpatialEventGesture(coordinateSpace: .local)
            .updating($gestureIsActive) { _, active, _ in active = true }
            .onChanged { receive($0, in: size) }
            .onEnded { events in
                receive(events, in: size)
                if let token = contacts.finishCollection() {
                    model.cancelGesture(token: token)
                    pinchTarget.show(nil)
                }
            }
    }

    private func receive(_ events: SpatialEventCollection, in size: CGSize) {
        for event in events {
            // Mouse and trackpad button pairs belong exclusively to HardwarePointerView.
            switch event.kind {
            case .directPinch, .indirectPinch, .touch, .pencil: break
            case .pointer: continue
            @unknown default: continue
            }
            let phase: ScreenContacts<SpatialEventCollection.Event.ID>.Phase
            switch event.phase {
            case .active: phase = .active
            case .ended: phase = .ended
            case .cancelled: phase = .cancelled
            @unknown default: phase = .cancelled
            }
            let id = stream.id
            let image = stream.imageSize
            func normalized(_ point: CGPoint) -> CGPoint? {
                DisplayGeometry.normalized(point, in: size, image: image)
            }
            let canBegin = normalized(event.location) != nil && model.pointer.canPerformDiscreteAction
            let eligible = scenePhase == .active && model.canControl(displayID: id)
                && (contacts.hasContact || canBegin)
            let action = contacts.accept(id: event.id, phase: phase, location: event.location, at: event.timestamp,
                                         mode: mode, generation: stream.inputGeneration, eligible: eligible)
            switch action {
            case .ignore: continue
            case let .aim(location):
                pinchTarget.show(normalized(location))
            case let .cancel(token):
                model.cancelGesture(token: token)
                pinchTarget.show(nil)
            case let .tap(location):
                guard let point = normalized(location), model.pointer.canPerformDiscreteAction else {
                    pinchTarget.show(nil)
                    continue
                }
                if mode == .pointer {
                    if isRefusedForPlacement() {
                        placementPromptUntil = Date().addingTimeInterval(Self.placementPromptDuration)
                        continue
                    }
                    model.tapClick(displayID: id, at: point)
                } else {
                    model.directTapClick(displayID: id, at: point)
                }
                pinchTarget.show(point, briefly: true)
                model.selectHardwareKeyboard(displayID: id)
            case let .secondary(location):
                guard let point = normalized(location), model.pointer.canPerformDiscreteAction else {
                    pinchTarget.show(nil)
                    continue
                }
                if mode == .direct {
                    model.directSecondaryClick(displayID: id, at: point)
                } else if isRefusedForPlacement() {
                    placementPromptUntil = Date().addingTimeInterval(Self.placementPromptDuration)
                    continue
                } else {
                    model.click(displayID: id, action: "rightClick")
                }
                pinchTarget.show(point, briefly: true)
            case let .pan(token, mapping, start, current, translation, ended):
                guard let origin = normalized(start),
                      let point = ScreenGesturePolicy.gesturePoint(current, in: size, image: image, mode: mapping) else {
                    cancelSurfaceGesture()
                    model.cancelGesture(token: token)
                    continue
                }
                model.updateGesture(token: token, displayID: id, mode: mapping, start: origin,
                                    point: point, translation: translation)
                if ended {
                    model.endGesture(token: token)
                    pinchTarget.show(nil)
                } else if model.pointer.ownsGesture(token) {
                    pinchTarget.show(mapping == .scroll ? origin : point)
                } else {
                    cancelSurfaceGesture()
                }
            }
        }
    }

    /// True when a click on this screen would be refused only because its pointer has not
    /// been placed: control is otherwise available, so the refusal is worth explaining.
    private func isRefusedForPlacement() -> Bool {
        model.canControl(displayID: stream.id) && !model.hasPointerPosition(displayID: stream.id)
    }

    private func announceIfUnplaced() {
        guard isRefusedForPlacement() else { return }
        UIAccessibility.post(notification: .announcement, argument: SessionCopy.assistivePlacementHint)
    }
}
