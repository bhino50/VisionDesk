import DeskCore
import SwiftUI

@MainActor
struct WorkspaceWindow: View {
    @ObservedObject var model: DeskClientModel
    @EnvironmentObject private var windows: DeskWindowRegistry
    @Environment(\.openWindow) private var openDisplayWindow
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("org.visiondesk.VisionDesk.largePreviews") private var largePreviews = false
    @AppStorage("org.visiondesk.VisionDesk.dynamicWorldScaling") private var dynamicWorldScaling = false
    @State private var showsDock = false
    @State private var showingWorkspaceHelp = false
    @State private var didAutoRestoreForSession = false
    private enum Sheet: Identifiable {
        case details, savedScreens
        case keyboard(DeskClientModel.KeyboardPresentationTarget)
        var id: String {
            switch self {
            case .details: return "details"
            case .savedScreens: return "savedScreens"
            case .keyboard(let target): return target.id.uuidString
            }
        }
    }
    @State private var presentedSheet: Sheet?

    var body: some View {
        VStack(spacing: dynamicTypeSize.isAccessibilitySize ? 14 : 22) {
            header
            if model.isLinked {
                connectedWorkspace
            } else {
                workspaceNotices
                PairingPanel(model: model)
            }
        }
        .padding(dynamicTypeSize.isAccessibilitySize ? 20 : 28)
        .frame(minWidth: 720, idealWidth: 820, minHeight: 600, idealHeight: 720)
        .glassBackgroundEffect()
        .modifier(DeskWindowLifecycle(model: model, keyboardPresenter: .overview))
        .task { model.connectAutomaticallyIfEnabled() }
        .onChange(of: model.hasActiveWindow) { _, active in
            if active { model.connectAutomaticallyIfEnabled() }
        }
        .onChange(of: model.isLinked) { _, linked in
            showingWorkspaceHelp = false
            showsDock = false
            presentedSheet = nil
            if !linked {
                didAutoRestoreForSession = false
                windows.cancelQueuedDisplays()
            } else {
                attemptAutoRestoreWorkspace()
            }
        }
        .onChange(of: model.displays.map(\.id)) { _, _ in
            attemptAutoRestoreWorkspace()
        }
        .onChange(of: model.keyboardPresentationTarget) { _, target in
            if let target, target.presenter == .overview {
                if case .savedScreens = presentedSheet { model.closeKeyboard(target) }
                else if case .details = presentedSheet { model.closeKeyboard(target) }
                else { presentedSheet = .keyboard(target) }
            } else if case .keyboard = presentedSheet {
                presentedSheet = nil
            }
        }
        .sheet(item: $presentedSheet) { selected in
            sheetContent(for: selected)
        }
    }

    @ViewBuilder
    private func sheetContent(for selected: Sheet) -> some View {
        switch selected {
        case .keyboard(let target):
            KeyboardSheet(model: model, target: target)
        case .savedScreens:
            SavedScreensPanel(model: model, registry: windows, store: windows.savedScreens)
        case .details:
            NavigationStack {
                ScrollView { ConnectionDetailsPanel(model: model, showsTitle: false) }
                    .navigationTitle("Connection details")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { presentedSheet = nil }
                        }
                    }
            }
        }
    }

    private var header: some View {
        let stacked = dynamicTypeSize.isAccessibilitySize && (!model.isLinked || dynamicTypeSize >= .accessibility3)
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 14))
        return layout {
            headerTitle
            if !stacked { Spacer(minLength: 8) }
            headerActions
        }
    }

    private var headerTitle: some View {
        HStack(spacing: 14) {
            Image(systemName: "rectangle.on.rectangle")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.cyan)
                .frame(width: 60, height: 60)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("VisionDesk")
                    .font(.largeTitle.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(model.isLinked ? model.connectedName : "Your Mac, across your space")
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var headerActions: some View {
        let layout = dynamicTypeSize >= .accessibility4
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            if !model.isLinked { ConnectionBadge(model: model) }
            settingsMenu
        }
    }

    private var settingsMenu: some View {
        Menu {
            if !model.isMacResponsive, model.canReconnectNow {
                Button("Reconnect", action: model.reconnectNow)
            }
            Button("Connection details", systemImage: "info.circle") {
                presentedSheet = .details
                showingWorkspaceHelp = false
            }
            if model.isLinked {
                linkedSettingsItems
            }
            Divider()
            Toggle("Auto-connect saved Mac", isOn: $model.autoConnectSavedMac)
            Toggle("Dynamic world scaling", isOn: $dynamicWorldScaling)
        } label: {
            Label("Settings", systemImage: "gearshape")
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("Workspace settings")
        .accessibilityIdentifier("workspace-options")
        .accessibilityHint("Includes Type on Mac, right-click actions, connection details, and screen help.")
    }

    @ViewBuilder
    private var linkedSettingsItems: some View {
        Menu("Type on Mac", systemImage: "keyboard") {
            ForEach(model.displays) { display in
                Button("Screen \(displayNumber(display.id)) · \(display.info.name)") {
                    openKeyboard(display.id)
                }
            }
        }
        .disabled(model.displays.isEmpty || model.isTestingInput)
        Menu("Right click on screen", systemImage: "cursorarrow.click.2") {
            ForEach(model.displays) { display in
                Button("Screen \(displayNumber(display.id)) · \(display.info.name)") {
                    model.click(displayID: display.id, action: "rightClick")
                }
                .disabled(!model.canClick(displayID: display.id))
            }
        }
        .disabled(model.displays.isEmpty)
        .accessibilityHint("Right-clicks the last pointer position on the selected screen.")
        Button("Workspaces & Locations…", systemImage: "square.grid.2x2") { openSavedScreens() }
        RestoreSavedScreensButton(model: model, registry: windows, store: windows.savedScreens)
        if windows.hasDisplayWindowsOrOpenings {
            Button("Close All Screens", systemImage: "rectangle.stack.badge.minus") { windows.closeAllDisplays() }
        }
        Button("Arrange & control", systemImage: "questionmark.circle") {
            showingWorkspaceHelp.toggle()
        }
    }

    private var connectedWorkspace: some View {
        let controlLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return VStack(spacing: dynamicTypeSize.isAccessibilitySize ? 10 : 12) {
            controlLayout {
                ControlStatusCard(model: model)
                Button("Disconnect") { model.disconnect() }
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityHint("Ends the session with your Mac and stops control.")
            }

            ScrollView {
                VStack(spacing: 18) {
                    workspaceNotices
                    if !model.isMacResponsive {
                        NotRespondingBanner(model: model)
                    }
                    displayToolbar
                    Label("Tap a preview to open its screen. The keyboard appears when you select a supported Mac text field.", systemImage: "hand.draw")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if showingWorkspaceHelp {
                        HStack(alignment: .top) {
                            WorkspaceHelpPanel()
                            Button("Done") { showingWorkspaceHelp = false }
                        }
                    }
                    if showsDock && model.dockLauncher.isAvailable {
                        MacDockLauncher(model: model)
                    }
                    if model.displays.isEmpty {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("Waiting for your Mac’s screens").font(.headline)
                            Text("They appear once VisionDesk on your Mac is sharing, which needs Screen Recording permission there.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, minHeight: 200)
                    } else {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16),
                                                 count: largePreviews || dynamicTypeSize.isAccessibilitySize ? 1 : 2),
                                  spacing: 16) {
                            ForEach(model.displays) { display in
                                DisplayOverviewCard(stream: display, number: displayNumber(display.id),
                                                    isOpen: windows.isOpen(display.id),
                                                    large: largePreviews || dynamicTypeSize.isAccessibilitySize,
                                                    open: { openDisplay(display.id) })
                                    .id(ObjectIdentifier(display))
                            }
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    @ViewBuilder
    private var workspaceNotices: some View {
        if let message = windows.message {
            Text(message).font(.footnote).foregroundStyle(.orange)
        }
        if let warning = model.pairingPersistenceWarning {
            Label(warning, systemImage: "exclamationmark.triangle")
                .font(.subheadline)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("pairingPersistenceWarning")
        }
    }

    private var displayToolbar: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(spacing: 12))
        return VStack(alignment: .leading, spacing: 12) {
            layout {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Mac displays").font(.title3.weight(.semibold))
                    Text(Self.displayCount(model.displays.count))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                layout {
                    displayToolbarPrimaryActions
                }
                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
            }
            DisplayToolbarSecondaryRow(
                route: model.workspaceRoute,
                displays: model.displays.map(\.info),
                registry: windows,
                store: windows.savedScreens,
                stacked: dynamicTypeSize.isAccessibilitySize,
                openManager: { openSavedScreens() }
            )
        }
    }

    @ViewBuilder
    private var displayToolbarPrimaryActions: some View {
        if model.dockLauncher.isAvailable {
            Button(showsDock ? "Hide Dock" : "Dock", systemImage: "dock.rectangle") { showsDock.toggle() }
        }
        if !dynamicTypeSize.isAccessibilitySize {
            Button {
                largePreviews.toggle()
            } label: {
                Label(largePreviews ? "Grid" : "Large previews",
                      systemImage: largePreviews ? "square.grid.2x2" : "rectangle")
            }
            .accessibilityHint("Changes the preview size in this overview. Your display windows stay open.")
        }
        Button {
            DisplayWindowActivity.open(displayIDs: model.displays.map(\.id), registry: windows, using: openDisplayWindow)
        } label: {
            Label(windows.openDisplayCount > 0 ? "Show All" : "Open All", systemImage: "square.grid.2x2")
        }
        .buttonStyle(.borderedProminent)
        .disabled(model.displays.isEmpty)
    }

    private func openSavedScreens() {
        if let target = model.keyboardPresentationTarget, target.presenter == .overview {
            model.closeKeyboard(target)
        }
        presentedSheet = .savedScreens
    }

    private func attemptAutoRestoreWorkspace() {
        guard model.isLinked,
              !didAutoRestoreForSession,
              !model.displays.isEmpty else { return }
        // Windows the wearer already has are the layout they want; closing them later is not a
        // request to bring the saved one back.
        guard !windows.hasDisplayWindowsOrOpenings else { didAutoRestoreForSession = true; return }
        guard windows.savedScreens.autoRestoreDefault,
              let route = model.workspaceRoute,
              let workspace = windows.savedScreens.defaultWorkspace(for: route),
              // The saved screens can arrive in a later display list. Wait for one of them.
              !windows.savedScreens.resolve(workspace, displays: model.displays.map(\.info)).isEmpty else { return }
        didAutoRestoreForSession = true
        windows.restoreWorkspace(workspace, displays: model.displays.map(\.info), using: openDisplayWindow)
    }

    private func openDisplay(_ id: UInt32) {
        DisplayWindowActivity.open(displayIDs: [id], registry: windows, using: openDisplayWindow)
    }

    private func openKeyboard(_ id: UInt32) {
        if let target = model.openKeyboard(displayID: id, presenter: .overview) { presentedSheet = .keyboard(target) }
    }

    private func displayNumber(_ id: UInt32) -> Int {
        (model.displays.firstIndex(where: { $0.id == id }) ?? 0) + 1
    }

    private static func displayCount(_ count: Int) -> String {
        switch count {
        case 0: return "None shared yet"
        case 1: return "1 display · Opens in its own window"
        default: return "\(count) displays · Each opens in its own window"
        }
    }
}

@MainActor
private struct DisplayToolbarSecondaryRow: View {
    let route: MacRoute?
    let displays: [DisplayInfo]
    @ObservedObject var registry: DeskWindowRegistry
    @ObservedObject var store: SavedScreenSetStore
    let stacked: Bool
    let openManager: () -> Void

    private var hasSavedWorkspaces: Bool {
        guard let route else { return false }
        return !store.workspaces(for: route).isEmpty
    }

    var body: some View {
        if registry.hasDisplayWindowsOrOpenings || hasSavedWorkspaces {
            let layout = stacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                if hasSavedWorkspaces {
                    WorkspacesMenu(
                        route: route,
                        displays: displays,
                        registry: registry,
                        store: store,
                        openManager: openManager
                    )
                }
                if registry.hasDisplayWindowsOrOpenings {
                    Button("Save Screens Here…", systemImage: "square.and.arrow.down") { openManager() }
                        .disabled(route == nil || registry.openDisplayCount == 0)
                        .accessibilityIdentifier("overview-save-screens")
                        .accessibilityHint("Saves which open screens to reopen; room placement stays managed by visionOS.")
                    Button("Close All Screens", systemImage: "rectangle.stack.badge.minus") {
                        registry.closeAllDisplays()
                    }
                    .disabled(!registry.hasDisplayWindowsOrOpenings)
                    .accessibilityHint("Closes screen windows and keeps this overview open.")
                }
            }
            .font(.subheadline)
        }
    }
}

@MainActor
private struct WorkspacesMenu: View {
    let route: MacRoute?
    let displays: [DisplayInfo]
    let registry: DeskWindowRegistry
    @ObservedObject var store: SavedScreenSetStore
    @Environment(\.openWindow) private var openDisplayWindow
    let openManager: () -> Void

    private var savedWorkspaces: [SavedWorkspace] {
        guard let route else { return [] }
        return store.workspaces(for: route)
    }

    var body: some View {
        Menu {
            menuContent
        } label: {
            Label("Workspaces", systemImage: "rectangle.3.group")
        }
        .accessibilityHint("Restores a saved workspace for this Mac or opens workspace management.")
    }

    @ViewBuilder
    private var menuContent: some View {
        let workspaces = savedWorkspaces
        if !workspaces.isEmpty {
            ForEach(workspaces) { workspace in
                Button {
                    registry.restoreWorkspace(workspace, displays: displays, using: openDisplayWindow)
                } label: {
                    Label(workspaceTitle(workspace), systemImage: workspace.symbol)
                }
                .disabled(store.resolve(workspace, displays: displays).isEmpty)
            }
            Divider()
        }
        Button("Save / Manage Workspaces…", systemImage: "square.and.arrow.down") { openManager() }
    }

    private func workspaceTitle(_ workspace: SavedWorkspace) -> String {
        workspace.isDefault ? "\(workspace.name) · Default" : workspace.name
    }
}

/// Previews only open or reuse screen windows. Manual typing is requested from Settings.
@MainActor
private struct DisplayOverviewCard: View {
    @EnvironmentObject private var windows: DeskWindowRegistry
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let stream: DisplayStream
    let number: Int
    let isOpen: Bool
    let large: Bool
    let open: () -> Void

    var body: some View {
        // The preview is a thumbnail. Sample the most recent picture instead of
        // invalidating every card and its accessibility tree at the video frame rate.
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            card(fresh: stream.isFresh())
        }
        .onAppear { stream.beginThumbnail() }
        .onDisappear { stream.endThumbnail() }
    }

    private func card(fresh: Bool) -> some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 13) {
                preview
                cardFooter(fresh: fresh)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 22))
            .contentShape(RoundedRectangle(cornerRadius: 22))
        }
        .buttonStyle(.plain)
        .onDrag { DisplayWindowActivity.itemProvider(displayID: stream.id, registry: windows) }
        .hoverEffect(.highlight)
        .accessibilityLabel("\(isOpen ? "Show" : "Open") screen \(number), \(stream.info.name)")
        .accessibilityValue(fresh ? "Live" : "Waiting for a fresh frame")
        .accessibilityHint("Tap to open, or pinch and hold and drag into empty space to open a window.")
        .help("Tap to open, or drag into your space")
    }

    private var preview: some View {
        // Size the tile independently of the image. Otherwise a tall
        // neighbor can push the wide picture below the visible grid.
        let size = CGSize(width: stream.info.width, height: stream.info.height)
        let aspect: CGFloat = DisplayGeometry.tileAspectRatio(image: size, large: large)
        let backdrop: Color = Color.black.opacity(0.8)
        return backdrop
            .aspectRatio(aspect, contentMode: .fit)
            .overlay { previewContent }
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var previewContent: some View {
        if let image = stream.image {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
        } else {
            VStack(spacing: 8) {
                Image(systemName: "display").font(.largeTitle)
                Text("Waiting for screen").font(.caption)
            }
            .foregroundStyle(.secondary)
        }
    }

    private func cardFooter(fresh: Bool) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(number) · \(stream.info.name)")
                    .font(.headline)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                HStack(spacing: 8) {
                    Label(fresh ? "Live" : "Waiting",
                          systemImage: fresh ? "circle.fill" : "pause.circle")
                        .foregroundStyle(fresh ? Color.green : Color.orange)
                    Text("\(String(stream.info.width)) × \(String(stream.info.height))")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
            }
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            Label(isOpen ? "Show" : "Open",
                  systemImage: isOpen ? "rectangle.on.rectangle" : "arrow.up.forward.square")
                .font(.subheadline.weight(.medium))
        }
    }
}

/// Advice matches system window behavior; the app does not claim to place windows in space.
private struct WorkspaceHelpPanel: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Make the space yours").font(.title3.weight(.semibold))
            Label("Open one screen, or Open All to work across your shared Mac screens.",
                  systemImage: "square.grid.2x2")
            Label("Move each window using its bottom window bar. Resize it from a lower corner.",
                  systemImage: "arrow.up.left.and.arrow.down.right")
            Label("Select Trackpad to move the pointer, or choose Drag or Scroll for a dedicated gesture.", systemImage: "cursorarrow")
            Label("Tap to click. Move immediately to scroll, or hold briefly before moving to drag. Hold still and release for a right click.",
                  systemImage: "cursorarrow.motionlines")
            Label("Select a Mac text field to show the keyboard. If an app does not support automatic typing, choose Settings → Type on Mac in this overview. Done hides it until you select a text field again.",
                  systemImage: "keyboard")
            Label("Settings → Right click on screen uses the last Mac pointer position on the screen you choose.",
                  systemImage: "cursorarrow.click.2")
            Label("Use the screen toolbar to stop control, type, save screens, or manage windows. Stop Control turns off input on every screen while leaving your screens visible.",
                  systemImage: "stop.circle")
        }
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
        .padding(26)
        .frame(maxWidth: .infinity)
    }
}

@MainActor
struct DeskWindowLifecycle: ViewModifier {
    let model: DeskClientModel
    var keyboardPresenter: DeskClientModel.KeyboardPresenter? = nil
    @Environment(\.scenePhase) private var scenePhase
    @State private var windowID = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear {
                model.updateScene(windowID, phase: scenePhase, displayID: displayID)
                updateKeyboardPresenter(scenePhase == .active)
            }
            .onChange(of: scenePhase) { _, phase in
                model.updateScene(windowID, phase: phase, displayID: displayID)
                updateKeyboardPresenter(phase == .active)
            }
            // A window opened through NSUserActivity can appear active before
            // SwiftUI supplies its display binding. Rebind the existing scene
            // immediately so a full window never stays at the overview rate.
            .onChange(of: keyboardPresenter) { previous, _ in
                if let previous, previous != .display(0) {
                    model.updateKeyboardPresenter(previous, isActive: false, windowID: windowID)
                }
                model.updateScene(windowID, phase: scenePhase, displayID: displayID)
                updateKeyboardPresenter(scenePhase == .active)
            }
            .onDisappear {
                updateKeyboardPresenter(false)
                model.updateScene(windowID, phase: nil)
            }
    }

    private var displayID: UInt32? {
        if case .display(let id) = keyboardPresenter, id != 0 { return id }
        return nil
    }

    private func updateKeyboardPresenter(_ isActive: Bool) {
        if let keyboardPresenter, keyboardPresenter != .display(0) {
            model.updateKeyboardPresenter(keyboardPresenter, isActive: isActive, windowID: windowID)
        }
    }
}
