import SwiftUI

@main
struct VisionDeskApp: App {
    @StateObject private var session = DeskClientModel()
    @StateObject private var windows = DeskWindowRegistry()
    @AppStorage("org.visiondesk.VisionDesk.dynamicWorldScaling") private var dynamicWorldScaling = false

    var body: some Scene {
        WindowGroup("VisionDesk", id: "desk") {
            WorkspaceWindow(model: session)
                .environmentObject(windows)
                .background(DeskWindowAnchor(registry: windows, key: .overview))
                .handlesExternalEvents(preferring: [], allowing: [])
        }
        .handlesExternalEvents(matching: [])
        .defaultSize(width: 820, height: 720)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.automatic)

        WindowGroup("Mac Display", id: "display", for: DisplayWindowRoute.self) { $route in
            DisplaySceneContent(model: session, route: $route)
                .environmentObject(windows)
        }
        .handlesExternalEvents(matching: [DisplayWindowActivity.targetPrefix])
        .defaultSize(width: 1120, height: 630)
        .windowStyle(.plain)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.automatic)
        .defaultWorldScaling(dynamicWorldScaling ? .dynamic : .automatic)
        .defaultWindowPlacement { _, context in
            displayPlacement(in: context)
        }
    }

    private func displayPlacement(in context: WindowPlacementContext) -> WindowPlacement {
        let openDisplays = context.windows.filter { $0.id == "display" }
        let screenCount = openDisplays.count
        let overview = context.windows.first(where: { $0.id == "desk" })
        let previousSlot = windows.lastPlannedSlot
        if let planned = windows.nextPlannedPlacement() {
            let size = planned.size.flatMap { DeskWindowRegistry.isValidWindowSize($0) ? $0 : nil }
            guard let anchor = overview ?? openDisplays.last else {
                return planned.slot == .utilityPanel
                    ? WindowPlacement(.utilityPanel, size: size)
                    : WindowPlacement(nil as WindowPlacement.Position?, size: size)
            }
            let position: WindowPlacement.Position
            switch planned.slot {
            case .leading:
                position = .leading(anchor)
            case .trailing:
                let trailingAnchor = (screenCount > 0 && previousSlot == .trailing)
                    ? (openDisplays.last ?? anchor)
                    : anchor
                position = .trailing(trailingAnchor)
            case .above:
                position = .above(anchor)
            case .below:
                position = .below(anchor)
            case .utilityPanel:
                position = .utilityPanel
            }
            return WindowPlacement(position, size: size)
        }
        // Give Open All distinct initial positions around the overview. visionOS
        // still owns final placement, and the person can move/resize each screen.
        guard let overview else {
            return WindowPlacement()
        }
        switch screenCount % 4 {
        case 0: return WindowPlacement(.trailing(overview))
        case 1: return WindowPlacement(.leading(overview))
        case 2: return WindowPlacement(.above(overview))
        default: return WindowPlacement(.below(overview))
        }
    }
}

/// Keep the request identity beside the display binding. Activity delivery updates both
/// before the anchor registers, including a scene created after its request was cancelled.
@MainActor
private struct DisplaySceneContent: View {
    let model: DeskClientModel
    @Binding var route: DisplayWindowRoute?
    @EnvironmentObject private var windows: DeskWindowRegistry
    private var displayID: UInt32? { route?.displayID }

    var body: some View {
        DisplayWindow(model: model, displayID: displayID ?? 0)
            .background {
                if let id = displayID, id > 0 {
                    DeskWindowAnchor(registry: windows, key: .display(id), openingToken: route?.openingToken)
                }
            }
            .handlesExternalEvents(
                preferring: displayID.map { [DisplayWindowActivity.target(for: $0)] } ?? [],
                allowing: displayID.map { [DisplayWindowActivity.target(for: $0)] } ?? []
            )
            .onContinueUserActivity(DisplayWindowActivity.activityType) { activity in
                guard let id = DisplayWindowActivity.displayID(from: activity) else { return }
                route = DisplayWindowRoute(displayID: id, openingToken: DisplayWindowActivity.openingToken(from: activity))
            }
    }
}
