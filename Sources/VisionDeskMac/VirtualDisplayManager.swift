import AppKit
import Combine
import VirtualDisplayBridge

/// Kept injectable so lifecycle checks never create operating-system displays.
protocol VirtualDisplayHandle: AnyObject {
    var displayID: UInt32 { get }
    func invalidate()
}

extension VDVirtualDisplay: VirtualDisplayHandle {}

struct VirtualDisplayBackend {
    let isSupported: Bool
    let create: @MainActor (String) throws -> any VirtualDisplayHandle
    let createWithPreset: (@MainActor (String, VirtualDisplayManager.Preset, Double) throws -> any VirtualDisplayHandle)?

    init(
        isSupported: Bool,
        create: @escaping @MainActor (String) throws -> any VirtualDisplayHandle,
        createWithPreset: (@MainActor (String, VirtualDisplayManager.Preset, Double) throws -> any VirtualDisplayHandle)? = nil
    ) {
        self.isSupported = isSupported
        self.create = create
        self.createWithPreset = createWithPreset
    }

    static var native: Self {
        Self(
            isSupported: VDVirtualDisplay.isSupported(),
            create: { try VDVirtualDisplay(name: $0) },
            createWithPreset: { name, preset, refreshRate in
                try VDVirtualDisplay(
                    name: name,
                    width: preset.width,
                    height: preset.height,
                    refreshRate: refreshRate,
                    hiDPI: preset.hiDPI
                )
            }
        )
    }
}

/// Extra desktops are explicitly created and exist only while this app owns them.
/// The optional backend uses an undocumented macOS interface and is unsuitable
/// for guaranteed compatibility. Attached displays work without this backend.
@MainActor
final class VirtualDisplayManager: NSObject, ObservableObject {
    enum Preset: String, CaseIterable, Identifiable, Equatable, Sendable {
        case hd1080
        case qhd1440
        case ultrawide
        case portrait1440
        case retina4K

        var id: String { rawValue }

        var title: String {
            switch self {
            case .hd1080: return "1080p HD"
            case .qhd1440: return "1440p QHD"
            case .ultrawide: return "Ultrawide"
            case .portrait1440: return "Portrait 1440p"
            case .retina4K: return "4K Retina"
            }
        }

        var width: UInt32 {
            switch self {
            case .hd1080: return 1920
            case .qhd1440: return 2560
            case .ultrawide: return 3440
            case .portrait1440: return 1440
            case .retina4K: return 1920
            }
        }

        var height: UInt32 {
            switch self {
            case .hd1080: return 1080
            case .qhd1440: return 1440
            case .ultrawide: return 1440
            case .portrait1440: return 2560
            case .retina4K: return 1080
            }
        }

        var hiDPI: Bool { self == .retina4K }

        var summary: String { "\(width) × \(height)\(hiDPI ? " HiDPI" : "")" }
    }

    struct Desktop: Identifiable, Equatable, Sendable {
        let id: UInt32
        let name: String
        let width: UInt32
        let height: UInt32
        let hiDPI: Bool

        init(id: UInt32, name: String, width: UInt32 = 1920, height: UInt32 = 1080, hiDPI: Bool = false) {
            self.id = id
            self.name = name
            self.width = width
            self.height = height
            self.hiDPI = hiDPI
        }

        var summary: String { "\(width) × \(height)\(hiDPI ? " HiDPI" : "")" }
    }

    static let maximumDesktopCount = 3
    @Published private(set) var desktops: [Desktop] = []
    @Published private(set) var errorMessage: String?
    let isSupported: Bool
    private let backend: VirtualDisplayBackend
    private var handles: [UInt32: any VirtualDisplayHandle] = [:]

    override convenience init() { self.init(backend: .native) }

    init(backend: VirtualDisplayBackend) {
        self.backend = backend
        self.isSupported = backend.isSupported
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(removeAll),
            name: NSApplication.willTerminateNotification, object: nil)
    }

    /// Returns the CoreGraphics ID, which joins the normal capture inventory.
    @discardableResult
    func create(preset: Preset = .hd1080, refreshRate: Double = 60) -> UInt32? {
        errorMessage = nil
        guard isSupported else {
            errorMessage = "Extra desktops are unavailable on this version of macOS."
            return nil
        }
        guard desktops.count < Self.maximumDesktopCount else {
            errorMessage = "You can create up to three extra desktops."
            return nil
        }
        let usedNames = Set(desktops.map(\.name))
        let number = (1...Self.maximumDesktopCount).first { !usedNames.contains("VisionDesk Desktop \($0)") } ?? 1
        let name = "VisionDesk Desktop \(number)"
        do {
            let handle: any VirtualDisplayHandle
            if let createWithPreset = backend.createWithPreset {
                handle = try createWithPreset(name, preset, refreshRate)
            } else {
                handle = try backend.create(name)
            }
            let id = handle.displayID
            guard id != 0, handles[id] == nil else {
                handle.invalidate()
                errorMessage = "macOS returned an invalid extra desktop."
                return nil
            }
            handles[id] = handle
            desktops.append(Desktop(id: id, name: name, width: preset.width, height: preset.height, hiDPI: preset.hiDPI))
            return id
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func remove(id: UInt32) {
        handles.removeValue(forKey: id)?.invalidate()
        desktops.removeAll { $0.id == id }
        errorMessage = nil
    }

    @objc func removeAll() {
        for handle in handles.values { handle.invalidate() }
        handles.removeAll()
        desktops.removeAll()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        for handle in handles.values { handle.invalidate() }
    }
}
