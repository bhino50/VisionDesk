import Foundation
import VirtualDisplayBridge

private final class FakeVirtualDisplay: VirtualDisplayHandle {
    let displayID: UInt32
    var invalidations = 0
    init(_ id: UInt32) { displayID = id }
    func invalidate() { invalidations += 1 }
}

@MainActor
func runVirtualDisplayChecks(_ runner: CheckRunner) async {
    await runner.check("Extra desktops are explicit, bounded, and reusable after removal") {
        var handles: [FakeVirtualDisplay] = []
        var names: [String] = []
        let manager = VirtualDisplayManager(backend: .init(isSupported: true, create: { name in
            let handle = FakeVirtualDisplay(UInt32(handles.count + 100))
            handles.append(handle)
            names.append(name)
            return handle
        }))
        runner.expect(handles.isEmpty && manager.desktops.isEmpty, "initialization never creates a desktop")
        runner.expectEqual(manager.create(), 100, "first desktop ID")
        runner.expectEqual(manager.create(), 101, "second desktop ID")
        runner.expectEqual(manager.create(), 102, "third desktop ID")
        runner.expect(manager.create() == nil && manager.errorMessage != nil, "fourth creation explains the limit")
        runner.expectEqual(handles.count, 3, "limit does not call backend")
        manager.remove(id: 101)
        manager.remove(id: 101)
        runner.expectEqual(handles[1].invalidations, 1, "removal is idempotent")
        runner.expectEqual(manager.create(), 103, "removed capacity is reusable")
        runner.expectEqual(names.last, "VisionDesk Desktop 2", "available desktop name is reused")
        manager.removeAll()
        manager.removeAll()
        runner.expect(manager.desktops.isEmpty, "all desktops are removed")
        runner.expect(handles.allSatisfy { $0.invalidations == 1 }, "each owned desktop is released once")
    }
    await runner.check("Extra desktop backend failures do not leak or publish invalid IDs") {
        var attempts = 0
        let unsupported = VirtualDisplayManager(backend: .init(isSupported: false, create: { _ in
            attempts += 1
            return FakeVirtualDisplay(1)
        }))
        runner.expect(unsupported.create() == nil && unsupported.errorMessage != nil, "unsupported backend explains failure")
        runner.expectEqual(attempts, 0, "unsupported systems never invoke creation")
        let failed = VirtualDisplayManager(backend: .init(isSupported: true, create: { _ in
            throw NSError(domain: "VirtualDisplayTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Creation failed"])
        }))
        runner.expect(failed.create() == nil && failed.desktops.isEmpty, "throwing backend publishes no desktop")
        runner.expectEqual(failed.errorMessage, "Creation failed", "failure reaches owner")
        let zero = FakeVirtualDisplay(0)
        let invalid = VirtualDisplayManager(backend: .init(isSupported: true, create: { _ in zero }))
        runner.expect(invalid.create() == nil && invalid.desktops.isEmpty, "zero ID is rejected")
        runner.expectEqual(zero.invalidations, 1, "invalid native resource is cleaned up")
        let first = FakeVirtualDisplay(42)
        let duplicate = FakeVirtualDisplay(42)
        var issued = false
        let repeated = VirtualDisplayManager(backend: .init(isSupported: true, create: { _ in
            defer { issued = true }
            return issued ? duplicate : first
        }))
        _ = repeated.create()
        runner.expect(repeated.create() == nil, "duplicate runtime ID is rejected")
        runner.expectEqual(repeated.desktops.count, 1, "existing desktop remains owned")
        runner.expectEqual(duplicate.invalidations, 1, "duplicate resource is cleaned up")
        runner.expectEqual(first.invalidations, 0, "existing resource is preserved")
        repeated.removeAll()
    }
    await runner.check("Extra desktops are released when their manager is destroyed") {
        let handle = FakeVirtualDisplay(77)
        var manager: VirtualDisplayManager? = VirtualDisplayManager(backend: .init(isSupported: true, create: { _ in handle }))
        _ = manager?.create()
        manager = nil
        runner.expectEqual(handle.invalidations, 1, "deinitialization cleans up the owned desktop")
    }
    await runner.check("Native virtual display bridge rejects off-main creation without creating a display") {
        _ = VDVirtualDisplay.isSupported()
        let rejected = await Task.detached {
            do {
                _ = try VDVirtualDisplay(name: "Off-main check")
                return false
            } catch {
                return true
            }
        }.value
        runner.expect(rejected, "off-main-thread creation must throw without creating an OS display")
        let configuredRejected = await Task.detached {
            do {
                let display = try VDVirtualDisplay(name: "Off-main preset check", width: 1920, height: 1080, refreshRate: 60, hiDPI: true)
                display.invalidate()
                return false
            } catch {
                return true
            }
        }.value
        runner.expect(configuredRejected, "off-main-thread preset creation must throw without creating an OS display")
    }
    await runner.check("Extra desktop presets expose metadata and forward configuration to the backend") {
        let expectedPresets: [(VirtualDisplayManager.Preset, String, UInt32, UInt32, Bool, String)] = [
            (.hd1080, "hd1080", 1920, 1080, false, "1920 × 1080"),
            (.qhd1440, "qhd1440", 2560, 1440, false, "2560 × 1440"),
            (.ultrawide, "ultrawide", 3440, 1440, false, "3440 × 1440"),
            (.portrait1440, "portrait1440", 1440, 2560, false, "1440 × 2560"),
            (.retina4K, "retina4K", 1920, 1080, true, "1920 × 1080 HiDPI")
        ]
        runner.expectEqual(VirtualDisplayManager.Preset.allCases.count, expectedPresets.count, "preset count")
        for (preset, rawID, width, height, hiDPI, summary) in expectedPresets {
            runner.expectEqual(preset.id, rawID, "\(rawID) id")
            runner.expect(!preset.title.isEmpty, "\(rawID) title is non-empty")
            runner.expectEqual(preset.width, width, "\(rawID) width")
            runner.expectEqual(preset.height, height, "\(rawID) height")
            runner.expectEqual(preset.hiDPI, hiDPI, "\(rawID) hiDPI")
            runner.expectEqual(preset.summary, summary, "\(rawID) summary")
        }

        let defaultDesktop = VirtualDisplayManager.Desktop(id: 9, name: "Default")
        runner.expectEqual(defaultDesktop.width, 1920, "default desktop width")
        runner.expectEqual(defaultDesktop.height, 1080, "default desktop height")
        runner.expectEqual(defaultDesktop.hiDPI, false, "default desktop hiDPI")
        runner.expectEqual(defaultDesktop.summary, "1920 × 1080", "default desktop summary")

        var legacyCalls = 0
        var recorded: [(String, VirtualDisplayManager.Preset, Double)] = []
        var nextID: UInt32 = 200
        let manager = VirtualDisplayManager(backend: VirtualDisplayBackend(
            isSupported: true,
            create: { _ in
                legacyCalls += 1
                defer { nextID += 1 }
                return FakeVirtualDisplay(nextID)
            },
            createWithPreset: { name, preset, refreshRate in
                recorded.append((name, preset, refreshRate))
                defer { nextID += 1 }
                return FakeVirtualDisplay(nextID)
            }
        ))
        let qhdID = manager.create(preset: .qhd1440, refreshRate: 90)
        let portraitID = manager.create(preset: .portrait1440)
        let retinaID = manager.create(preset: .retina4K, refreshRate: 120)
        runner.expectEqual(qhdID, 200, "qhd desktop ID")
        runner.expectEqual(portraitID, 201, "portrait desktop ID")
        runner.expectEqual(retinaID, 202, "retina desktop ID")
        runner.expectEqual(legacyCalls, 0, "createWithPreset is preferred when provided")
        runner.expectEqual(recorded.count, 3, "all preset creations forwarded")
        runner.expectEqual(recorded[0].0, "VisionDesk Desktop 1", "first preset name")
        runner.expectEqual(recorded[0].1, .qhd1440, "first preset forwarded")
        runner.expectEqual(recorded[0].2, 90, "first refresh rate forwarded")
        runner.expectEqual(recorded[1].1, .portrait1440, "second preset forwarded")
        runner.expectEqual(recorded[1].2, 60, "default refresh rate forwarded")
        runner.expectEqual(recorded[2].1, .retina4K, "third preset forwarded")
        runner.expectEqual(recorded[2].2, 120, "third refresh rate forwarded")
        runner.expectEqual(manager.desktops[0], VirtualDisplayManager.Desktop(
            id: 200, name: "VisionDesk Desktop 1", width: 2560, height: 1440, hiDPI: false
        ), "qhd desktop metadata")
        runner.expectEqual(manager.desktops[0].summary, "2560 × 1440", "qhd desktop summary")
        runner.expectEqual(manager.desktops[1].summary, "1440 × 2560", "portrait desktop summary")
        runner.expectEqual(manager.desktops[2].hiDPI, true, "retina desktop hiDPI flag")
        runner.expectEqual(manager.desktops[2].summary, "1920 × 1080 HiDPI", "retina desktop summary")
        manager.removeAll()
    }
    await runner.check("Native virtual display bridge rejects invalid dimensions and refresh rates") {
        let invalidDimensions: [(String, UInt32, UInt32, Bool)] = [
            ("width zero", 0, 1080, false),
            ("width below 640", 639, 1080, false),
            ("width above 4096", 4097, 1080, false),
            ("height zero", 1920, 0, false),
            ("height below 640", 1920, 639, false),
            ("height above 4096", 1920, 4097, false),
            ("hiDPI width below 640", 320, 240, true),
            ("hiDPI height above 4096", 1920, 4097, true)
        ]
        for (label, width, height, hiDPI) in invalidDimensions {
            do {
                let display = try VDVirtualDisplay(name: "Invalid \(label)", width: width, height: height, refreshRate: 60, hiDPI: hiDPI)
                display.invalidate()
                runner.expect(false, "\(label) must be rejected")
            } catch let error as NSError {
                runner.expectEqual(error.domain, "org.visiondesk.VirtualDisplay", "\(label) error domain")
                runner.expect(error.localizedDescription.contains("640") && error.localizedDescription.contains("4096"),
                              "\(label) explains valid dimension range")
            }
        }
        let invalidRefreshRates: [(String, Double)] = [
            ("zero Hz", 0),
            ("negative Hz", -60),
            ("below 30 Hz", 29.9),
            ("above 120 Hz", 120.1),
            ("NaN Hz", .nan),
            ("infinite Hz", .infinity)
        ]
        for (label, rate) in invalidRefreshRates {
            do {
                let display = try VDVirtualDisplay(name: "Invalid \(label)", width: 1920, height: 1080, refreshRate: rate, hiDPI: false)
                display.invalidate()
                runner.expect(false, "\(label) must be rejected")
            } catch let error as NSError {
                runner.expectEqual(error.domain, "org.visiondesk.VirtualDisplay", "\(label) error domain")
                runner.expect(error.localizedDescription.contains("30") && error.localizedDescription.contains("120"),
                              "\(label) explains valid refresh rate range")
            }
        }
    }
}
