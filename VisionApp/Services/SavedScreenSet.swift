import Combine
import CoreGraphics
import DeskCore
import Foundation

/// A named, reusable screen workspace for one exact Mac route. Spatial room poses are owned
/// by visionOS and raw Mac display coordinates (`originX`/`originY`) are never persisted;
/// only relative placement slots, bounded window sizes, and per-screen view options are saved.
struct SavedWorkspace: Codable, Identifiable, Equatable, Sendable {
    enum Arrangement: String, Codable, CaseIterable, Identifiable, Sendable {
        case matchMac
        case row
        case aroundOverview
        case stacked
        case focusSingle

        var id: String { rawValue }

        var title: String {
            switch self {
            case .matchMac: return "Match Mac"
            case .row: return "Row"
            case .aroundOverview: return "Around Overview"
            case .stacked: return "Stacked"
            case .focusSingle: return "Focus Single"
            }
        }

        var symbol: String {
            switch self {
            case .matchMac: return "display.2"
            case .row: return "rectangle.split.3x1"
            case .aroundOverview: return "rectangle.3.group"
            case .stacked: return "rectangle.split.1x2"
            case .focusSingle: return "rectangle"
            }
        }
    }

    enum PlacementSlot: String, Codable, Equatable, Sendable {
        case leading
        case trailing
        case above
        case below
        case utilityPanel
    }

    struct ScreenOptions: Codable, Equatable, Sendable {
        var interactionMode: String?
        var focusView: Bool
        var compactChrome: Bool
        var dimSurroundings: Bool

        init(interactionMode: String? = nil,
             focusView: Bool = false,
             compactChrome: Bool = false,
             dimSurroundings: Bool = false) {
            self.interactionMode = interactionMode
            self.focusView = focusView
            self.compactChrome = compactChrome
            self.dimSurroundings = dimSurroundings
        }
    }

    struct SavedScreen: Codable, Equatable, Sendable {
        let id: UInt32
        let name: String
        let width: Int
        let height: Int
        let pointWidth: Double
        let pointHeight: Double
        var windowWidth: Double? = nil
        var windowHeight: Double? = nil
        var options: ScreenOptions = ScreenOptions()
        var slot: PlacementSlot? = nil
    }

    struct ResolvedScreen: Equatable, Sendable {
        let displayID: UInt32
        let windowSize: CGSize?
        let options: ScreenOptions
        let slot: PlacementSlot
    }

    static let availableSymbols: [String] = [
        "rectangle.3.group",
        "display.2",
        "laptopcomputer",
        "desktopcomputer",
        "chevron.left.forwardslash.chevron.right",
        "terminal",
        "doc.text",
        "paintbrush",
        "film",
        "music.note",
        "chart.bar",
        "sparkles"
    ]

    let id: UUID
    var name: String
    var symbol: String
    var route: MacRoute
    var arrangement: Arrangement
    var screens: [SavedScreen]
    var closeOthers: Bool
    var isDefault: Bool
    var updatedAt: TimeInterval

    /// Focus Single keeps every saved screen but deliberately reopens only the first.
    var restoredScreenCount: Int { arrangement == .focusSingle ? min(1, screens.count) : screens.count }
}

/// Explicitly saved screen selections (v1) and named workspaces (v2) keyed by exact Mac route.
/// Spatial window poses are owned by visionOS and are deliberately absent, as are display origin
/// coordinates, pairing credentials, and input grants.
@MainActor
final class SavedScreenSetStore: ObservableObject {
    static let preferenceKey = "VisionDesk.savedScreenSet.v1"
    static let maximumBytes = 16 * 1024
    static let workspacesPreferenceKey = "VisionDesk.savedWorkspaces.v2"
    static let autoRestorePreferenceKey = "VisionDesk.autoRestoreWorkspace.v1"
    static let maximumWorkspacesPerRoute = 12
    static let maximumWorkspacesBytes = 64 * 1024

    private static let defaultSymbol = "rectangle.3.group"
    private static let validWindowDimensionRange: ClosedRange<Double> = 100...4_096
    private static let maximumNameBytes = 128
    private static let maximumSymbolBytes = 128
    private static let maximumInteractionModeBytes = 32

    private let defaults: UserDefaults
    @Published private var saved: Record?
    @Published private(set) var workspaces: [SavedWorkspace]
    @Published var autoRestoreDefault: Bool {
        didSet {
            guard oldValue != autoRestoreDefault else { return }
            defaults.set(autoRestoreDefault, forKey: Self.autoRestorePreferenceKey)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let decodedV1 = Self.decode(defaults.data(forKey: Self.preferenceKey))
        saved = decodedV1
        if defaults.object(forKey: Self.workspacesPreferenceKey) != nil {
            workspaces = Self.decodeWorkspaces(defaults.data(forKey: Self.workspacesPreferenceKey))
        } else if let decodedV1 {
            workspaces = [Self.migratedWorkspace(from: decodedV1)]
        } else {
            workspaces = []
        }
        autoRestoreDefault = (defaults.object(forKey: Self.autoRestorePreferenceKey) as? Bool) ?? false
    }

    @discardableResult
    func save(route: MacRoute, displays: [DisplayInfo], openIDs: Set<UInt32>) -> Bool {
        guard route.isValid, displays.count <= DeskMessage.maximumSharedDisplays else { return false }
        let selected = displays.filter { openIDs.contains($0.id) && $0.isValid }
        guard (1...DeskMessage.maximumSharedDisplays).contains(selected.count),
              Set(selected.map(\.id)).count == selected.count else { return false }
        let record = Record(version: 1, route: route,
                            screens: selected.sorted { $0.id < $1.id }.map(Screen.init))
        guard let data = try? JSONEncoder().encode(record), data.count <= Self.maximumBytes else { return false }
        defaults.set(data, forKey: Self.preferenceKey)
        saved = record
        return true
    }

    func hasSaved(route: MacRoute) -> Bool { route.isValid && saved?.route == route }

    func restoredIDs(route: MacRoute, displays: [DisplayInfo]) -> [UInt32] {
        guard route.isValid, let saved, saved.route == route else { return [] }
        let savedEntries = saved.screens.map { ($0.id, $0.signature) }
        return Self.matchScreens(saved: savedEntries, displays: displays).map(\.display.id)
    }

    func workspaces(for route: MacRoute) -> [SavedWorkspace] {
        guard route.isValid else { return [] }
        return workspaces
            .filter { $0.route == route }
            .sorted { lhs, rhs in
                if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                let order = lhs.name.localizedStandardCompare(rhs.name)
                if order != .orderedSame { return order == .orderedAscending }
                return lhs.id.uuidString < rhs.id.uuidString
            }
    }

    func defaultWorkspace(for route: MacRoute) -> SavedWorkspace? {
        guard route.isValid else { return nil }
        return workspaces.first { $0.route == route && $0.isDefault }
    }

    @discardableResult
    func saveWorkspace(
        id: UUID? = nil,
        name: String,
        symbol: String = "rectangle.3.group",
        route: MacRoute,
        displays: [DisplayInfo],
        openOrder: [UInt32],
        arrangement: SavedWorkspace.Arrangement = .matchMac,
        windowSizes: [UInt32: CGSize] = [:],
        screenOptions: [UInt32: SavedWorkspace.ScreenOptions] = [:],
        closeOthers: Bool = true,
        setAsDefault: Bool = false
    ) -> SavedWorkspace? {
        guard route.isValid, displays.count <= DeskMessage.maximumSharedDisplays else { return nil }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidName(trimmedName) else { return nil }

        let validDisplays = displays.filter(\.isValid)
        guard Set(validDisplays.map(\.id)).count == validDisplays.count else { return nil }
        let byID = Dictionary(uniqueKeysWithValues: validDisplays.map { ($0.id, $0) })
        var seen = Set<UInt32>()
        var selectedDisplays: [DisplayInfo] = []
        for displayID in openOrder {
            guard seen.insert(displayID).inserted, let display = byID[displayID] else { continue }
            selectedDisplays.append(display)
        }
        guard (1...DeskMessage.maximumSharedDisplays).contains(selectedDisplays.count) else { return nil }

        let trimmedSymbol = symbol.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSymbol = Self.isValidSymbol(trimmedSymbol) ? trimmedSymbol : Self.defaultSymbol
        let slotsByID = Dictionary(uniqueKeysWithValues: Self.orderedAndSlotted(
            displays: selectedDisplays, arrangement: arrangement
        ))

        let savedScreens = selectedDisplays.map { display -> SavedWorkspace.SavedScreen in
            let validSize = windowSizes[display.id].flatMap { Self.isValidWindowSize($0) ? $0 : nil }
            let rawOptions = screenOptions[display.id] ?? SavedWorkspace.ScreenOptions()
            return SavedWorkspace.SavedScreen(
                id: display.id,
                name: display.name,
                width: display.width,
                height: display.height,
                pointWidth: display.pointWidth,
                pointHeight: display.pointHeight,
                windowWidth: validSize.map { Double($0.width) },
                windowHeight: validSize.map { Double($0.height) },
                options: Self.sanitizedOptions(rawOptions),
                slot: slotsByID[display.id]
            )
        }

        let targetID = id ?? UUID()
        var candidate = workspaces
        let existingIndex = candidate.firstIndex { $0.id == targetID }
        let addsToRoute = existingIndex.map { candidate[$0].route != route } ?? true
        if addsToRoute {
            let routeCount = candidate.filter { $0.route == route }.count
            guard routeCount < Self.maximumWorkspacesPerRoute else { return nil }
        }

        if setAsDefault {
            for index in candidate.indices where candidate[index].route == route && candidate[index].id != targetID {
                candidate[index].isDefault = false
            }
        }

        let workspace = SavedWorkspace(
            id: targetID,
            name: trimmedName,
            symbol: resolvedSymbol,
            route: route,
            arrangement: arrangement,
            screens: savedScreens,
            closeOthers: closeOthers,
            isDefault: setAsDefault,
            updatedAt: Date().timeIntervalSince1970
        )

        if let existingIndex {
            candidate[existingIndex] = workspace
        } else {
            candidate.append(workspace)
        }

        guard persistWorkspaces(candidate) else { return nil }
        return workspace
    }

    @discardableResult
    func renameWorkspace(id: UUID, name: String) -> Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidName(trimmedName),
              let index = workspaces.firstIndex(where: { $0.id == id }) else { return false }
        var candidate = workspaces
        candidate[index].name = trimmedName
        candidate[index].updatedAt = Date().timeIntervalSince1970
        return persistWorkspaces(candidate)
    }

    @discardableResult
    func duplicateWorkspace(id: UUID) -> SavedWorkspace? {
        guard let original = workspaces.first(where: { $0.id == id }) else { return nil }
        let routeWorkspaces = workspaces.filter { $0.route == original.route }
        guard routeWorkspaces.count < Self.maximumWorkspacesPerRoute else { return nil }
        let existingNames = Set(routeWorkspaces.map(\.name))
        let copy = SavedWorkspace(
            id: UUID(),
            name: Self.copyName(for: original.name, existingNames: existingNames),
            symbol: original.symbol,
            route: original.route,
            arrangement: original.arrangement,
            screens: original.screens,
            closeOthers: original.closeOthers,
            isDefault: false,
            updatedAt: Date().timeIntervalSince1970
        )
        var candidate = workspaces
        candidate.append(copy)
        guard persistWorkspaces(candidate) else { return nil }
        return copy
    }

    func setDefaultWorkspace(id: UUID?, route: MacRoute) {
        guard route.isValid else { return }
        if let id {
            guard workspaces.contains(where: { $0.id == id && $0.route == route }) else { return }
        }
        var candidate = workspaces
        for index in candidate.indices where candidate[index].route == route {
            candidate[index].isDefault = (id != nil && candidate[index].id == id)
        }
        guard candidate != workspaces else { return }
        _ = persistWorkspaces(candidate)
    }

    func deleteWorkspace(id: UUID) {
        guard let index = workspaces.firstIndex(where: { $0.id == id }) else { return }
        var candidate = workspaces
        candidate.remove(at: index)
        _ = persistWorkspaces(candidate)
    }

    func resolve(_ workspace: SavedWorkspace, displays: [DisplayInfo]) -> [SavedWorkspace.ResolvedScreen] {
        guard workspace.route.isValid,
              (1...DeskMessage.maximumSharedDisplays).contains(workspace.screens.count),
              Set(workspace.screens.map(\.id)).count == workspace.screens.count,
              workspace.screens.allSatisfy(Self.isValidScreenGeometry) else { return [] }
        let savedEntries = workspace.screens.map { ($0.id, Self.signature(of: $0)) }
        let matched = Self.matchScreens(saved: savedEntries, displays: displays)
        guard !matched.isEmpty else { return [] }
        let matchedDisplays = matched.map(\.display)
        let arranged = Self.orderedAndSlotted(displays: matchedDisplays, arrangement: workspace.arrangement)
        let screenByDisplayID = Dictionary(uniqueKeysWithValues: matched.map {
            ($0.display.id, workspace.screens[$0.savedIndex])
        })
        return arranged.compactMap { displayID, computedSlot in
            guard let screen = screenByDisplayID[displayID] else { return nil }
            let windowSize: CGSize?
            if let width = screen.windowWidth, let height = screen.windowHeight,
               Self.isValidWindowDimension(width), Self.isValidWindowDimension(height) {
                windowSize = CGSize(width: width, height: height)
            } else {
                windowSize = nil
            }
            return SavedWorkspace.ResolvedScreen(
                displayID: displayID,
                windowSize: windowSize,
                options: Self.sanitizedOptions(screen.options),
                slot: screen.slot ?? computedSlot
            )
        }
    }

    nonisolated static func orderedAndSlotted(
        displays: [DisplayInfo],
        arrangement: SavedWorkspace.Arrangement
    ) -> [(UInt32, SavedWorkspace.PlacementSlot)] {
        var seen = Set<UInt32>()
        let valid = displays.filter { $0.isValid && seen.insert($0.id).inserted }
        guard !valid.isEmpty else { return [] }
        switch arrangement {
        case .matchMac:
            let sorted = valid.sorted { lhs, rhs in
                if lhs.originX != rhs.originX { return lhs.originX < rhs.originX }
                if lhs.originY != rhs.originY { return lhs.originY < rhs.originY }
                return lhs.id < rhs.id
            }
            switch sorted.count {
            case 1:
                return [(sorted[0].id, .trailing)]
            case 2:
                let dx = sorted[1].originX - sorted[0].originX
                let dy = sorted[1].originY - sorted[0].originY
                if abs(dy) > abs(dx) {
                    return [(sorted[0].id, .above), (sorted[1].id, .below)]
                }
                return [(sorted[0].id, .leading), (sorted[1].id, .trailing)]
            case 3:
                return [(sorted[0].id, .leading), (sorted[1].id, .above), (sorted[2].id, .trailing)]
            default:
                let slots: [SavedWorkspace.PlacementSlot] = [.leading, .trailing, .above, .below]
                return sorted.enumerated().map { ($0.element.id, slots[$0.offset % slots.count]) }
            }
        case .row:
            let sorted = valid.sorted { lhs, rhs in
                if lhs.originX != rhs.originX { return lhs.originX < rhs.originX }
                return lhs.id < rhs.id
            }
            return sorted.map { ($0.id, .trailing) }
        case .aroundOverview:
            let slots: [SavedWorkspace.PlacementSlot] = [.trailing, .leading, .above, .below]
            return valid.enumerated().map { ($0.element.id, slots[$0.offset % slots.count]) }
        case .stacked:
            let slots: [SavedWorkspace.PlacementSlot] = [.above, .below, .above, .below]
            return valid.enumerated().map { ($0.element.id, slots[$0.offset % slots.count]) }
        case .focusSingle:
            return [(valid[0].id, .trailing)]
        }
    }

    private func persistWorkspaces(_ candidate: [SavedWorkspace]) -> Bool {
        let record = WorkspacesRecord(version: 2, workspaces: candidate)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(record),
              data.count <= Self.maximumWorkspacesBytes else { return false }
        defaults.set(data, forKey: Self.workspacesPreferenceKey)
        workspaces = candidate
        return true
    }

    private static func matchScreens(
        saved: [(id: UInt32, signature: Signature)],
        displays: [DisplayInfo]
    ) -> [(savedIndex: Int, display: DisplayInfo)] {
        guard displays.count <= DeskMessage.maximumSharedDisplays else { return [] }
        let current = displays.filter(\.isValid).map { (display: $0, signature: Screen($0).signature) }
        guard Set(current.map(\.display.id)).count == current.count else { return [] }
        // Exact identity wins, but an ID alone is never enough: IDs can be reused after a
        // monitor change. Fallback is allowed only for signatures unique on BOTH sides.
        var result: [Int: DisplayInfo] = [:]
        var used = Set<UInt32>()
        for (index, screen) in saved.enumerated() {
            if let exact = current.first(where: {
                $0.display.id == screen.id && $0.signature == screen.signature && !used.contains($0.display.id)
            }) {
                result[index] = exact.display
                used.insert(exact.display.id)
            }
        }
        for (index, screen) in saved.enumerated() where result[index] == nil {
            let matches = current.filter { $0.signature == screen.signature }
            guard matches.count == 1,
                  saved.filter({ $0.signature == screen.signature }).count == 1,
                  let match = matches.first, !used.contains(match.display.id) else { continue }
            result[index] = match.display
            used.insert(match.display.id)
        }
        return saved.indices.compactMap { index in
            result[index].map { (index, $0) }
        }
    }

    private static func decode(_ data: Data?) -> Record? {
        guard let data, data.count <= maximumBytes,
              let record = try? JSONDecoder().decode(Record.self, from: data),
              record.version == 1, record.route.isValid,
              (1...DeskMessage.maximumSharedDisplays).contains(record.screens.count),
              record.screens.allSatisfy(\.isValid),
              Set(record.screens.map(\.id)).count == record.screens.count else { return nil }
        return record
    }

    private static func decodeWorkspaces(_ data: Data?) -> [SavedWorkspace] {
        guard let data, data.count <= maximumWorkspacesBytes,
              let record = try? JSONDecoder().decode(WorkspacesRecord.self, from: data),
              record.version == 2 else { return [] }
        var seenIDs = Set<UUID>()
        var countsByRoute: [MacRoute: Int] = [:]
        var defaultsByRoute = Set<MacRoute>()
        for workspace in record.workspaces {
            guard seenIDs.insert(workspace.id).inserted,
                  isValidWorkspace(workspace) else { return [] }
            let routeCount = (countsByRoute[workspace.route] ?? 0) + 1
            guard routeCount <= maximumWorkspacesPerRoute else { return [] }
            countsByRoute[workspace.route] = routeCount
            if workspace.isDefault {
                guard defaultsByRoute.insert(workspace.route).inserted else { return [] }
            }
        }
        return record.workspaces
    }

    private static func migratedWorkspace(from record: Record) -> SavedWorkspace {
        SavedWorkspace(
            id: UUID(),
            name: "Saved Screens",
            symbol: defaultSymbol,
            route: record.route,
            arrangement: .matchMac,
            screens: record.screens.map {
                SavedWorkspace.SavedScreen(
                    id: $0.id,
                    name: $0.name,
                    width: $0.width,
                    height: $0.height,
                    pointWidth: $0.pointWidth,
                    pointHeight: $0.pointHeight,
                    windowWidth: nil,
                    windowHeight: nil,
                    options: SavedWorkspace.ScreenOptions(),
                    slot: nil
                )
            },
            closeOthers: true,
            isDefault: true,
            updatedAt: 0
        )
    }

    private static func isValidWorkspace(_ workspace: SavedWorkspace) -> Bool {
        workspace.route.isValid
            && isValidName(workspace.name)
            && isValidSymbol(workspace.symbol)
            && workspace.updatedAt.isFinite
            && (1...DeskMessage.maximumSharedDisplays).contains(workspace.screens.count)
            && Set(workspace.screens.map(\.id)).count == workspace.screens.count
            && workspace.screens.allSatisfy(isValidSavedScreen)
    }

    private static func isValidSavedScreen(_ screen: SavedWorkspace.SavedScreen) -> Bool {
        guard isValidScreenGeometry(screen) else { return false }
        let validWindowSize: Bool
        switch (screen.windowWidth, screen.windowHeight) {
        case (nil, nil):
            validWindowSize = true
        case let (width?, height?):
            validWindowSize = isValidWindowDimension(width) && isValidWindowDimension(height)
        case (.some, nil), (nil, .some):
            validWindowSize = false
        }
        guard validWindowSize else { return false }
        if let mode = screen.options.interactionMode, !isValidInteractionMode(mode) {
            return false
        }
        return true
    }

    private static func isValidScreenGeometry(_ screen: SavedWorkspace.SavedScreen) -> Bool {
        DisplayInfo(id: screen.id, name: screen.name, width: screen.width, height: screen.height,
                    originX: 0, originY: 0, pointWidth: screen.pointWidth, pointHeight: screen.pointHeight).isValid
    }

    private static func isValidWindowDimension(_ value: Double) -> Bool {
        value.isFinite && validWindowDimensionRange.contains(value)
    }

    private static func isValidWindowSize(_ size: CGSize) -> Bool {
        isValidWindowDimension(Double(size.width)) && isValidWindowDimension(Double(size.height))
    }

    static func isValidName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && name.utf8.count <= maximumNameBytes
            && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    private static func isValidSymbol(_ symbol: String) -> Bool {
        !symbol.isEmpty
            && symbol.utf8.count <= maximumSymbolBytes
            && symbol.utf8.allSatisfy { $0 >= 0x21 && $0 <= 0x7E }
    }

    private static func isValidInteractionMode(_ mode: String) -> Bool {
        !mode.isEmpty
            && mode.utf8.count <= maximumInteractionModeBytes
            && mode.utf8.allSatisfy { $0 >= 0x21 && $0 <= 0x7E }
    }

    private static func sanitizedOptions(_ options: SavedWorkspace.ScreenOptions) -> SavedWorkspace.ScreenOptions {
        SavedWorkspace.ScreenOptions(
            interactionMode: options.interactionMode.flatMap { isValidInteractionMode($0) ? $0 : nil },
            focusView: options.focusView,
            compactChrome: options.compactChrome,
            dimSurroundings: options.dimSurroundings
        )
    }

    private static func copyName(for base: String, existingNames: Set<String>) -> String {
        let suffixes = [" Copy"] + (2...(maximumWorkspacesPerRoute + 2)).map { " Copy \($0)" }
        for suffix in suffixes {
            let prefix = truncated(base, maxUTF8Bytes: maximumNameBytes - suffix.utf8.count)
            let candidate = prefix + suffix
            if !existingNames.contains(candidate) && isValidName(candidate) {
                return candidate
            }
        }
        return truncated(base, maxUTF8Bytes: maximumNameBytes - 5) + " Copy"
    }

    private static func truncated(_ text: String, maxUTF8Bytes: Int) -> String {
        guard maxUTF8Bytes > 0 else { return "" }
        var result = ""
        var byteCount = 0
        for character in text {
            let count = String(character).utf8.count
            guard byteCount + count <= maxUTF8Bytes else { break }
            result.append(character)
            byteCount += count
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func signature(of screen: SavedWorkspace.SavedScreen) -> Signature {
        Signature(name: screen.name, width: screen.width, height: screen.height,
                  pointWidth: screen.pointWidth, pointHeight: screen.pointHeight)
    }

    private struct Record: Codable {
        let version: Int
        let route: MacRoute
        let screens: [Screen]
    }

    private struct WorkspacesRecord: Codable {
        let version: Int
        let workspaces: [SavedWorkspace]
    }

    private struct Signature: Hashable {
        let name: String
        let width: Int
        let height: Int
        let pointWidth: Double
        let pointHeight: Double
    }

    private struct Screen: Codable {
        let id: UInt32
        let name: String
        let width: Int
        let height: Int
        let pointWidth: Double
        let pointHeight: Double

        init(_ display: DisplayInfo) {
            id = display.id; name = display.name
            width = display.width; height = display.height
            pointWidth = display.pointWidth; pointHeight = display.pointHeight
        }
        var signature: Signature {
            Signature(name: name, width: width, height: height,
                      pointWidth: pointWidth, pointHeight: pointHeight)
        }
        var isValid: Bool {
            DisplayInfo(id: id, name: name, width: width, height: height,
                        originX: 0, originY: 0, pointWidth: pointWidth, pointHeight: pointHeight).isValid
        }
    }
}
