import DeskCore
import SwiftUI

/// Manages named workspaces (screen sets, arrangements, sizes, and per-screen options)
/// for the currently connected Mac route, alongside auto-restore and room-lock guidance.
@MainActor
struct SavedScreensPanel: View {
    @ObservedObject var model: DeskClientModel
    @ObservedObject var registry: DeskWindowRegistry
    @ObservedObject var store: SavedScreenSetStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var notice: String?
    @State private var draftName = ""
    @State private var selectedSymbol = SavedWorkspace.availableSymbols.first ?? "rectangle.3.group"
    @State private var arrangement: SavedWorkspace.Arrangement = .matchMac
    @State private var closeOthers = true
    @State private var setAsDefault = false
    @State private var renamingWorkspace: SavedWorkspace?
    @State private var renameDraft = ""

    private var route: MacRoute? {
        model.workspaceRoute
    }

    private var displayInfos: [DisplayInfo] {
        model.displays.map(\.info)
    }

    private var currentOpenOrder: [UInt32] {
        let available = Set(model.displays.map(\.id))
        var seen = Set<UInt32>()
        return registry.openDisplayIDsInOrder().filter { available.contains($0) && seen.insert($0).inserted }
    }

    private var openDisplays: [DisplayInfo] {
        let byID = Dictionary(model.displays.map { ($0.id, $0.info) }, uniquingKeysWith: { first, _ in first })
        return currentOpenOrder.compactMap { byID[$0] }
    }

    private var workspaces: [SavedWorkspace] {
        guard let route else { return [] }
        return store.workspaces(for: route).sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private var hasDefaultWorkspace: Bool {
        guard let route else { return false }
        return store.defaultWorkspace(for: route) != nil
    }

    private var hasLegacySavedSet: Bool {
        guard let route else { return false }
        return store.hasSaved(route: route)
    }

    private var defaultDraftName: String {
        "Desk \(workspaces.count + 1)"
    }

    private var isAtWorkspaceLimit: Bool {
        workspaces.count >= SavedScreenSetStore.maximumWorkspacesPerRoute
    }

    private var isShowingRenameAlert: Binding<Bool> {
        Binding(
            get: { renamingWorkspace != nil },
            set: { if !$0 { renamingWorkspace = nil } }
        )
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let notice {
                    WorkspaceNoticeBanner(message: notice)
                        .padding(.horizontal, 24)
                        .padding(.top, 12)
                        .padding(.bottom, 4)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        SavedWorkspacesSection(
                            isConnected: route != nil,
                            workspaces: workspaces,
                            hasLegacySavedSet: hasLegacySavedSet,
                            canUpdate: !openDisplays.isEmpty,
                            canDuplicate: !isAtWorkspaceLimit,
                            resolvedCount: { store.resolve($0, displays: displayInfos).count },
                            actionsFor: rowActions(for:)
                        )
                        SaveWorkspaceSection(
                            isConnected: route != nil,
                            openDisplays: openDisplays,
                            defaultName: defaultDraftName,
                            isAtLimit: isAtWorkspaceLimit,
                            draftName: $draftName,
                            selectedSymbol: $selectedSymbol,
                            arrangement: $arrangement,
                            closeOthers: $closeOthers,
                            setAsDefault: $setAsDefault,
                            onSave: saveCurrentWorkspace
                        ) {
                            RestoreSavedScreensButton(model: model, registry: registry, store: store) {
                                notice = "Restoring saved screens."
                            }
                        }
                        WorkspaceAutoRestoreSection(
                            isConnected: route != nil,
                            hasDefaultWorkspace: hasDefaultWorkspace,
                            autoRestoreDefault: $store.autoRestoreDefault
                        )
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 16)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .navigationTitle("Workspaces")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .alert("Rename Workspace", isPresented: isShowingRenameAlert, presenting: renamingWorkspace) { workspace in
            TextField("New name", text: $renameDraft)
            Button("Cancel", role: .cancel) { renamingWorkspace = nil }
            Button("Rename") { commitRename(workspace) }
                .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: { workspace in
            Text("Enter a new name for '\(workspace.name)'.")
        }
        .onChange(of: model.workspaceRoute) { _, _ in
            notice = nil
            renamingWorkspace = nil
        }
        .frame(minWidth: 380, idealWidth: 480, maxWidth: 560,
               minHeight: 440, idealHeight: 580, maxHeight: 700)
        .presentationBackground(.regularMaterial)
    }

    private func rowActions(for workspace: SavedWorkspace) -> SavedWorkspaceRowActions {
        SavedWorkspaceRowActions(
            onRestore: { restoreWorkspace(workspace) },
            onUpdate: { updateWorkspace(workspace) },
            onToggleDefault: { toggleDefault(workspace) },
            onRename: { beginRename(workspace) },
            onDuplicate: { duplicateWorkspace(workspace) },
            onDelete: { deleteWorkspace(workspace) }
        )
    }

    private func saveCurrentWorkspace() {
        guard let route else { return }
        let existing = store.workspaces(for: route)
        if existing.count >= SavedScreenSetStore.maximumWorkspacesPerRoute {
            notice = "You can save up to \(SavedScreenSetStore.maximumWorkspacesPerRoute) workspaces for this Mac. Update or delete one first."
            return
        }
        let openOrder = currentOpenOrder
        guard !openOrder.isEmpty else {
            notice = "The workspace could not be saved. Open a shared screen and try again."
            return
        }
        let openSet = Set(openOrder)
        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "Desk \(existing.count + 1)" : trimmed
        guard SavedScreenSetStore.isValidName(name) else {
            notice = "That name can't be used. Choose a shorter name on one line."
            return
        }
        let hadLegacy = store.hasSaved(route: route)
        let saved = store.saveWorkspace(
            name: name,
            symbol: selectedSymbol,
            route: route,
            displays: displayInfos,
            openOrder: openOrder,
            arrangement: arrangement,
            windowSizes: registry.windowSizes.filter { openSet.contains($0.key) },
            screenOptions: registry.screenOptions.filter { openSet.contains($0.key) },
            closeOthers: closeOthers,
            setAsDefault: setAsDefault
        )
        if let saved {
            if saved.isDefault || !hadLegacy {
                store.save(route: route, displays: displayInfos, openIDs: openSet)
            }
            notice = "Saved '\(saved.name)' (\(screenCountText(saved.screens.count)))."
            draftName = ""
            setAsDefault = false
        } else {
            notice = "The workspace could not be saved. Delete a workspace you no longer use, then try again."
        }
    }

    private func restoreWorkspace(_ workspace: SavedWorkspace) {
        let displays = displayInfos
        let matched = store.resolve(workspace, displays: displays).count
        guard matched > 0 else {
            notice = "None of the screens in '\(workspace.name)' are currently shared."
            return
        }
        registry.restoreWorkspace(workspace, displays: displays, using: openWindow)
        if matched < workspace.restoredScreenCount {
            notice = "Restoring \(matched) of \(workspace.restoredScreenCount) screens from '\(workspace.name)'."
        } else {
            notice = "Restoring '\(workspace.name)' (\(screenCountText(matched)))."
        }
    }

    private func updateWorkspace(_ workspace: SavedWorkspace) {
        guard let route else { return }
        let openOrder = currentOpenOrder
        guard !openOrder.isEmpty else {
            notice = "Open at least one shared screen before updating '\(workspace.name)'."
            return
        }
        let openSet = Set(openOrder)
        let updated = store.saveWorkspace(
            id: workspace.id,
            name: workspace.name,
            symbol: workspace.symbol,
            route: route,
            displays: displayInfos,
            openOrder: openOrder,
            arrangement: workspace.arrangement,
            windowSizes: registry.windowSizes.filter { openSet.contains($0.key) },
            screenOptions: registry.screenOptions.filter { openSet.contains($0.key) },
            closeOthers: workspace.closeOthers,
            setAsDefault: workspace.isDefault
        )
        if let updated {
            if updated.isDefault {
                store.save(route: route, displays: displayInfos, openIDs: openSet)
            }
            notice = "Updated '\(updated.name)' (\(screenCountText(updated.screens.count)))."
        } else {
            notice = "'\(workspace.name)' could not be updated. Delete a workspace you no longer use, then try again."
        }
    }

    private func toggleDefault(_ workspace: SavedWorkspace) {
        guard let route else { return }
        if workspace.isDefault {
            store.setDefaultWorkspace(id: nil, route: route)
            notice = "Cleared '\(workspace.name)' as the default workspace."
        } else {
            store.setDefaultWorkspace(id: workspace.id, route: route)
            notice = "Set '\(workspace.name)' as the default workspace."
        }
    }

    private func beginRename(_ workspace: SavedWorkspace) {
        renameDraft = workspace.name
        renamingWorkspace = workspace
    }

    private func commitRename(_ workspace: SavedWorkspace) {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if store.renameWorkspace(id: workspace.id, name: trimmed) {
            notice = "Renamed '\(workspace.name)' to '\(trimmed)'."
        } else {
            notice = "'\(workspace.name)' could not be renamed."
        }
        renamingWorkspace = nil
    }

    private func duplicateWorkspace(_ workspace: SavedWorkspace) {
        if let copy = store.duplicateWorkspace(id: workspace.id) {
            notice = "Duplicated '\(workspace.name)' as '\(copy.name)'."
        } else {
            notice = "'\(workspace.name)' could not be duplicated. You can save up to \(SavedScreenSetStore.maximumWorkspacesPerRoute) workspaces per Mac."
        }
    }

    private func deleteWorkspace(_ workspace: SavedWorkspace) {
        store.deleteWorkspace(id: workspace.id)
        if renamingWorkspace?.id == workspace.id {
            renamingWorkspace = nil
        }
        notice = "Deleted '\(workspace.name)'."
    }
}

@MainActor
private struct SavedWorkspaceRowActions {
    let onRestore: () -> Void
    let onUpdate: () -> Void
    let onToggleDefault: () -> Void
    let onRename: () -> Void
    let onDuplicate: () -> Void
    let onDelete: () -> Void
}

@MainActor
private struct WorkspaceNoticeBanner: View {
    let message: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("saved-screens-notice")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

@MainActor
private struct WorkspaceSectionCard<Content: View>: View {
    let title: String
    var detail: String? = nil
    private let content: Content

    init(title: String, detail: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.detail = detail
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

@MainActor
private struct SavedWorkspacesSection: View {
    let isConnected: Bool
    let workspaces: [SavedWorkspace]
    let hasLegacySavedSet: Bool
    let canUpdate: Bool
    let canDuplicate: Bool
    let resolvedCount: (SavedWorkspace) -> Int
    let actionsFor: (SavedWorkspace) -> SavedWorkspaceRowActions

    private var countDetail: String? {
        guard isConnected, !workspaces.isEmpty else { return nil }
        return "\(workspaces.count) of \(SavedScreenSetStore.maximumWorkspacesPerRoute)"
    }

    var body: some View {
        WorkspaceSectionCard(title: "Saved Workspaces", detail: countDetail) {
            if !isConnected {
                Text("Connect to a Mac to view and manage its saved workspaces.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if workspaces.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No saved workspaces for this Mac yet. Save your open screens below.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if hasLegacySavedSet {
                        Text("A previously saved screen set is still available via Restore Saved Screens.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(workspaces) { workspace in
                        SavedWorkspaceRow(
                            workspace: workspace,
                            resolvedCount: resolvedCount(workspace),
                            canUpdate: canUpdate,
                            canDuplicate: canDuplicate,
                            actions: actionsFor(workspace)
                        )
                    }
                }
            }
        }
    }
}

@MainActor
private struct SavedWorkspaceRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let workspace: SavedWorkspace
    let resolvedCount: Int
    let canUpdate: Bool
    let canDuplicate: Bool
    let actions: SavedWorkspaceRowActions

    private var hasSavedSizes: Bool {
        workspace.screens.contains { $0.windowWidth != nil }
    }

    private var screenSummary: String {
        let count = screenCountText(workspace.screens.count)
        let names = workspace.screens.map(\.name).joined(separator: ", ")
        return names.isEmpty ? count : "\(count) · \(names)"
    }

    private var availabilityText: String? {
        guard resolvedCount < workspace.restoredScreenCount else { return nil }
        if resolvedCount == 0 { return "Screens offline" }
        return "\(resolvedCount) of \(workspace.restoredScreenCount) ready"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                symbolBadge
                VStack(alignment: .leading, spacing: 4) {
                    titleLine
                    Text(screenSummary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    metadataTags
                    if let availabilityText {
                        Label(availabilityText, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            actionBar
        }
        .padding(12)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }

    private var symbolBadge: some View {
        let tint: Color = workspace.isDefault ? .cyan : .primary
        let fill: Color = workspace.isDefault ? Color.cyan.opacity(0.16) : Color.primary.opacity(0.08)
        return Image(systemName: workspace.symbol)
            .font(.title3.weight(.medium))
            .foregroundStyle(tint)
            .frame(width: 38, height: 38)
            .background(fill, in: RoundedRectangle(cornerRadius: 10))
            .accessibilityHidden(true)
    }

    private var titleLine: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
        return layout {
            Text(workspace.name)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            if workspace.isDefault {
                WorkspaceTagPill(title: "Default", systemImage: "star.fill", tint: .yellow)
            }
        }
    }

    private var metadataTags: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 6))
        return layout {
            WorkspaceTagPill(
                title: workspace.arrangement.title,
                systemImage: workspace.arrangement.symbol,
                tint: .secondary
            )
            if hasSavedSizes {
                WorkspaceTagPill(
                    title: "Sizes saved",
                    systemImage: "arrow.up.left.and.arrow.down.right",
                    tint: .cyan
                )
            }
            if !workspace.closeOthers {
                WorkspaceTagPill(title: "Keeps others", systemImage: nil, tint: .secondary)
            }
        }
        .padding(.top, 2)
    }

    private var actionBar: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
        return layout {
            HStack(spacing: 8) {
                Button("Restore", systemImage: "rectangle.stack") { actions.onRestore() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(resolvedCount == 0)
                    .accessibilityHint("Restores \(workspace.name).")
                Button("Update", systemImage: "arrow.triangle.2.circlepath") { actions.onUpdate() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!canUpdate)
                    .accessibilityHint("Overwrites \(workspace.name) with your currently open screens, sizes, and options.")
            }
            if !dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: 4)
            }
            HStack(spacing: 8) {
                defaultToggleButton
                moreMenu
            }
        }
    }

    private var defaultToggleButton: some View {
        let title = workspace.isDefault ? "Unset Default" : "Set Default"
        let icon = workspace.isDefault ? "star.fill" : "star"
        let tint: Color = workspace.isDefault ? .yellow : .secondary
        return Button {
            actions.onToggleDefault()
        } label: {
            Label(title, systemImage: icon)
                .labelStyle(.iconOnly)
                .foregroundStyle(tint)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityHint(
            workspace.isDefault
                ? "Removes \(workspace.name) as the default workspace."
                : "Makes \(workspace.name) the default workspace."
        )
    }

    private var moreMenu: some View {
        Menu {
            Button("Rename", systemImage: "pencil") { actions.onRename() }
            Button("Duplicate", systemImage: "plus.square.on.square") { actions.onDuplicate() }
                .disabled(!canDuplicate)
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) { actions.onDelete() }
        } label: {
            Image(systemName: "ellipsis")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityLabel("More actions for \(workspace.name)")
    }
}

@MainActor
private struct WorkspaceTagPill: View {
    let title: String
    let systemImage: String?
    let tint: Color

    var body: some View {
        Group {
            if let systemImage {
                Label(title, systemImage: systemImage)
            } else {
                Text(title)
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tint.opacity(0.14), in: Capsule())
    }
}

@MainActor
private struct SaveWorkspaceSection<RestoreButton: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let isConnected: Bool
    let openDisplays: [DisplayInfo]
    let defaultName: String
    let isAtLimit: Bool
    @Binding var draftName: String
    @Binding var selectedSymbol: String
    @Binding var arrangement: SavedWorkspace.Arrangement
    @Binding var closeOthers: Bool
    @Binding var setAsDefault: Bool
    let onSave: () -> Void
    private let restoreButton: RestoreButton

    init(
        isConnected: Bool,
        openDisplays: [DisplayInfo],
        defaultName: String,
        isAtLimit: Bool,
        draftName: Binding<String>,
        selectedSymbol: Binding<String>,
        arrangement: Binding<SavedWorkspace.Arrangement>,
        closeOthers: Binding<Bool>,
        setAsDefault: Binding<Bool>,
        onSave: @escaping () -> Void,
        @ViewBuilder restoreButton: () -> RestoreButton
    ) {
        self.isConnected = isConnected
        self.openDisplays = openDisplays
        self.defaultName = defaultName
        self.isAtLimit = isAtLimit
        _draftName = draftName
        _selectedSymbol = selectedSymbol
        _arrangement = arrangement
        _closeOthers = closeOthers
        _setAsDefault = setAsDefault
        self.onSave = onSave
        self.restoreButton = restoreButton()
    }

    private var canSave: Bool {
        isConnected && !openDisplays.isEmpty && !isAtLimit
    }

    private var openSummary: String {
        if !isConnected {
            return "Connect to a Mac to save its open screens."
        }
        if isAtLimit {
            return "Limit reached (\(SavedScreenSetStore.maximumWorkspacesPerRoute) workspaces for this Mac). Update or delete one to save another."
        }
        if openDisplays.isEmpty {
            return "Open at least one shared screen to save a workspace."
        }
        let names = openDisplays.map(\.name).joined(separator: ", ")
        let suffix = draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? " · Defaults to \(defaultName)"
            : ""
        return "\(screenCountText(openDisplays.count)) open: \(names)\(suffix)"
    }

    var body: some View {
        WorkspaceSectionCard(title: "Save Current Workspace") {
            TextField("Workspace name", text: $draftName)
                .textFieldStyle(.roundedBorder)
                .submitLabel(.done)
                .accessibilityHint("Defaults to \(defaultName) if left empty.")
            WorkspaceSymbolPicker(selectedSymbol: $selectedSymbol)
            LabeledContent("Arrangement") {
                Picker("Arrangement", selection: $arrangement) {
                    ForEach(SavedWorkspace.Arrangement.allCases) { option in
                        Label(option.title, systemImage: option.symbol).tag(option)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .accessibilityLabel("Arrangement")
            }
            Toggle("Close other screens when restoring", isOn: $closeOthers)
            Toggle("Set as default workspace", isOn: $setAsDefault)
            Text(openSummary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            actionButtons
        }
    }

    private var actionButtons: some View {
        ViewThatFits(in: .horizontal) {
            if !dynamicTypeSize.isAccessibilitySize {
                HStack(alignment: .center, spacing: 10) {
                    Button("Save Open Screens", systemImage: "square.and.arrow.down") { onSave() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canSave)
                    restoreButton
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 10) {
                Button("Save Open Screens", systemImage: "square.and.arrow.down") { onSave() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
                restoreButton
            }
        }
    }
}

@MainActor
private struct WorkspaceSymbolPicker: View {
    @Binding var selectedSymbol: String

    private var symbols: [String] {
        SavedWorkspace.availableSymbols.isEmpty ? ["rectangle.3.group"] : SavedWorkspace.availableSymbols
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 6)

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Icon")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(symbols, id: \.self) { symbol in
                    symbolButton(for: symbol)
                }
            }
        }
    }

    private func symbolButton(for symbol: String) -> some View {
        let isSelected = selectedSymbol == symbol
        let fill: Color = isSelected ? Color.accentColor.opacity(0.24) : Color.primary.opacity(0.08)
        let stroke: Color = isSelected ? .accentColor : .clear
        let foreground: Color = isSelected ? .primary : .secondary
        return Button {
            selectedSymbol = symbol
        } label: {
            Image(systemName: symbol)
                .font(.body)
                .foregroundStyle(foreground)
                .frame(maxWidth: .infinity)
                .frame(height: 38)
                .background(fill, in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(stroke, lineWidth: 1.5)
                )
        }
        .buttonStyle(.plain)
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .hoverEffect(.highlight)
        .accessibilityLabel(symbol.replacingOccurrences(of: ".", with: " "))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

@MainActor
private struct WorkspaceAutoRestoreSection: View {
    let isConnected: Bool
    let hasDefaultWorkspace: Bool
    @Binding var autoRestoreDefault: Bool

    var body: some View {
        WorkspaceSectionCard(title: "Auto-restore & Room Lock") {
            Toggle("Auto-restore default workspace on connect", isOn: $autoRestoreDefault)
            if autoRestoreDefault, isConnected, !hasDefaultWorkspace {
                Text("Star a saved workspace above to choose which one opens automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            roomLockNote
        }
    }

    @ViewBuilder
    private var roomLockNote: some View {
        if #available(visionOS 26.0, *) {
            Label {
                Text("visionOS manages exact 3D room coordinates — pinch and hold each window’s close button → **Lock in Place**, while VisionDesk saves which screens, order, arrangement, sizes, and modes to restore.")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "pin")
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        } else {
            Label {
                Text("visionOS manages exact 3D room coordinates — use each window’s system bar to move it and its corner to resize it, while VisionDesk saves which screens, order, arrangement, sizes, and modes to restore.")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }
}

private func screenCountText(_ count: Int) -> String {
    count == 1 ? "1 screen" : "\(count) screens"
}

@MainActor
struct RestoreSavedScreensButton: View {
    @ObservedObject var model: DeskClientModel
    @ObservedObject var registry: DeskWindowRegistry
    @ObservedObject var store: SavedScreenSetStore
    @Environment(\.openWindow) private var openDisplayWindow
    var beforeRestore: () -> Void = {}

    private var displayInfos: [DisplayInfo] {
        model.displays.map(\.info)
    }

    private var targetWorkspace: SavedWorkspace? {
        guard let route = model.workspaceRoute else { return nil }
        if let preferred = store.defaultWorkspace(for: route) {
            return preferred
        }
        return store.workspaces(for: route).max { $0.updatedAt < $1.updatedAt }
    }

    private var legacyIDs: [UInt32] {
        guard let route = model.workspaceRoute else { return [] }
        return store.restoredIDs(route: route, displays: displayInfos)
    }

    private var canRestore: Bool {
        if let workspace = targetWorkspace {
            return !store.resolve(workspace, displays: displayInfos).isEmpty
        }
        return !legacyIDs.isEmpty
    }

    var body: some View {
        Button("Restore Saved Screens", systemImage: "rectangle.stack") {
            beforeRestore()
            if let workspace = targetWorkspace {
                registry.restoreWorkspace(workspace, displays: displayInfos, using: openDisplayWindow)
            } else {
                DisplayWindowActivity.open(displayIDs: legacyIDs, registry: registry, using: openDisplayWindow)
            }
        }
        .disabled(!canRestore)
        .accessibilityHint("Reopens matching shared screens from your saved workspace. It does not enable Mac control.")
    }
}
