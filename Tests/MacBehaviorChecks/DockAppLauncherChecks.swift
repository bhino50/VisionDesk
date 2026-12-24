import AppKit
import ApplicationServices
import Foundation
import Network
import DeskCore
import DeskTransport

@MainActor
func runDockAppLauncherChecks(_ runner: CheckRunner) async {
    let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
    await runner.check("Dock catalog preserves order, uses bounded real icons, and allowlists opaque launches") {
        var sources = [finder, finder, URL(fileURLWithPath: "/bin/sh"), URL(string: "https://example.com/Test.app")!]
        var opened: [URL] = []
        let launcher = DockAppLauncher(discover: { sources }, open: { url, complete in opened.append(url); complete(123) })
        let listed = launcher.catalog()
        runner.expect(listed.first?.iconPNG == nil, "names are ready before any icon is drawn")
        runner.expect(await launcher.loadMissingIcons(), "the icon arrives afterwards")
        runner.expect(await launcher.loadMissingIcons() == false, "an unchanged app is not drawn again")
        let apps = launcher.catalog()
        runner.expectEqual(launcher.withLoadedIcons(listed), apps, "a sent list gains its icons in place")
        runner.expectEqual(apps.count, 1, "duplicate and non-application sources are excluded")
        guard let app = apps.first else { return }
        runner.expect(app.isValid && !app.id.contains("/"), "only valid opaque IDs leave the Mac")
        runner.expectEqual(app.name, "Finder", "localized bundle names omit the .app suffix")
        runner.expect(app.iconPNG != nil, "the installed app provides a real bounded PNG")
        if let data = app.iconPNG, let bitmap = NSBitmapImageRep(data: data) {
            runner.expectEqual(bitmap.pixelsWide, 64, "icons have a bounded pixel width")
            runner.expectEqual(bitmap.pixelsHigh, 64, "icons have a bounded pixel height")
        }
        runner.expectEqual(launcher.catalog().first?.id, app.id, "refresh preserves identifiers")
        launcher.launch(id: finder.path) { runner.expect(!$0, "a remote file path is never an app ID") }
        runner.expect(opened.isEmpty, "unknown ID does not invoke NSWorkspace")
        launcher.launch(id: app.id) { runner.expect($0, "advertised app reaches the injected opener") }
        runner.expectEqual(opened, [finder], "the opener receives only the validated local URL")
        sources = []
        _ = launcher.catalog()
        launcher.launch(id: app.id) { runner.expect(!$0, "removed app IDs are revoked on refresh") }
        runner.expectEqual(opened.count, 1, "old catalog cannot launch after refresh")
    }
    await runner.check("Dock icons are never drawn on the main thread") {
        let launcher = DockAppLauncher(discover: { [finder] }, open: { _, _ in },
                                       renderIcon: { _ in Data([Thread.isMainThread ? 1 : 2]) })
        _ = launcher.catalog()
        _ = await launcher.loadMissingIcons()
        runner.expectEqual(launcher.catalog().first?.iconPNG, Data([2]), "drawing them stalls video")
    }
    await runner.check("Dock launch requires negotiated capability, fresh control, and one bounded request") {
        var opens = 0
        var completion: (@MainActor (pid_t?) -> Void)?
        let launcher = DockAppLauncher(discover: { [finder] }, open: { _, finish in opens += 1; completion = finish })
        guard let id = launcher.catalog().first?.id else { runner.expect(false, "Finder fixture exists"); return }
        let model = CompanionModel(saveLANConfiguration: { _ in }, inventory: { [syntheticDisplay(1)] },
            liveSession: { HostSessionObservation(onConsole: true, screenLocked: false, displaysAsleep: false) },
            screenCaptureAccess: { true }, controlAccess: controlAccess(true), dockAppLauncher: launcher)
        let connection = DeskConnection(endpoint: .hostPort(host: "127.0.0.1", port: 1), key: PairingKey.generate())
        model.attach(connection)
        let launch = DeskMessage(kind: "launchApp", appID: id, appRequestID: UUID().uuidString)
        model.controlEnabled = true
        model.receive(DeskMessage(kind: "heartbeat"))
        model.receive(launch)
        runner.expectEqual(opens, 0, "old peers cannot launch")
        model.receive(DeskMessage(kind: "capabilities", videoCodec: "h264", dockLauncher: true))
        model.controlEnabled = false
        model.receive(launch)
        runner.expectEqual(opens, 0, "viewing alone cannot launch")
        model.controlEnabled = true
        model.receive(DeskMessage(kind: "launchApp", displayID: UInt32.max, appID: id, appRequestID: UUID().uuidString))
        runner.expectEqual(opens, 0, "a missing or unshared destination is refused before opening")
        model.receive(launch)
        runner.expectEqual(opens, 1, "fresh approved control launches an advertised app")
        model.receive(DeskMessage(kind: "launchApp", appID: id, appRequestID: UUID().uuidString))
        runner.expectEqual(opens, 1, "concurrent requests are refused")
        model.stop()
        completion?(123)
        runner.expect(!model.connected && !model.controlEnabled, "late completion cannot revive a stopped session")
    }
    await runner.check("Dock launch refuses missing heartbeat or revoked Accessibility") {
        for allowed in [true, false] {
            var opens = 0
            let launcher = DockAppLauncher(discover: { [finder] }, open: { _, finish in opens += 1; finish(123) })
            guard let id = launcher.catalog().first?.id else { continue }
            let model = CompanionModel(saveLANConfiguration: { _ in }, inventory: { [syntheticDisplay(1)] },
                liveSession: { HostSessionObservation(onConsole: true, screenLocked: false, displaysAsleep: false) },
                screenCaptureAccess: { true }, controlAccess: controlAccess(allowed), dockAppLauncher: launcher)
            let connection = DeskConnection(endpoint: .hostPort(host: "127.0.0.1", port: 1), key: PairingKey.generate())
            model.attach(connection)
            model.receive(DeskMessage(kind: "capabilities", videoCodec: "h264", dockLauncher: true))
            model.controlEnabled = true
            if !allowed { model.receive(DeskMessage(kind: "heartbeat")) }
            model.receive(DeskMessage(kind: "launchApp", appID: id, appRequestID: UUID().uuidString))
            runner.expectEqual(opens, 0, allowed ? "no launch without recent heartbeat" : "no launch after Accessibility refusal")
            model.stop()
        }
    }

    await runner.check("Window destination geometry fits negative-origin and portrait displays in logical points") {
        let visible = CGRect(x: -1080, y: -1800, width: 1080, height: 1800)
        let frame = DockWindowPlacement.frame(size: CGSize(width: 1600, height: 900), visible: visible)
        runner.expectEqual(frame?.width, 1080, "an oversized window fits a portrait display")
        runner.expectEqual(frame?.height, 900, "a fitting dimension preserves its original size")
        runner.expect(frame.map(visible.contains) == true, "the result stays inside the target with a negative origin")
        runner.expect(DockWindowPlacement.frame(size: CGSize(width: CGFloat.infinity, height: 100), visible: visible) == nil, "invalid AX sizes cannot produce a placement")
        runner.expect(DockWindowPlacement.frame(size: CGSize(width: 100, height: 100), visible: .zero) == nil, "missing display geometry cannot produce a placement")
    }
    await runner.check("Targeted app launches route only the returned PID and revoke routing before delayed completion") {
        var openerCompletion: (@MainActor (pid_t?) -> Void)?
        var routes = 0
        let authorization = RoutingAuthorizationState()
        let target = syntheticDisplay(123)
        let launcher = DockAppLauncher(discover: { [finder] }, open: { _, done in openerCompletion = done },
            route: { pid, url, display, canRoute, done in
                routes += 1
                runner.expectEqual(pid, 456, "routing receives exactly the launched process")
                runner.expectEqual(url, finder, "routing receives the validated advertised URL")
                runner.expectEqual(display, target, "routing receives the selected display")
                runner.expect(canRoute(), "authorization is live at routing dispatch")
                done(true)
            })
        guard let id = launcher.catalog().first?.id else { return }
        launcher.launch(id: id, target: target, canRoute: { authorization.allowed }) { outcome in
            runner.expect(outcome.opened && outcome.placed == false && !outcome.succeeded, "opened but revoked placement is explicit and cannot report destination success")
        }
        authorization.allowed = false
        openerCompletion?(456)
        runner.expectEqual(routes, 0, "a Stop while opening prevents subsequent AX writes")
        authorization.allowed = true
        launcher.launch(id: id, target: target, canRoute: { authorization.allowed }) { outcome in
            runner.expect(outcome.opened && outcome.placed == true && outcome.succeeded, "confirmed routing is distinguished from opening")
        }
        openerCompletion?(456)
        runner.expectEqual(routes, 1, "one selected app window router is invoked")
    }

    await runner.check("DockWindowRouter filters non-AXUIElement entries out of AX window arrays") {
        let system = AXUIElementCreateSystemWide()
        let mixed: CFArray = ["not-an-element" as CFString, 42 as CFNumber, kCFNull as AnyObject, system] as CFArray
        let filtered = DockWindowRouter.axElements(from: mixed)
        runner.expectEqual(filtered.count, 1, "only genuine AXUIElement instances survive")
        if let first = filtered.first {
            runner.expect(CFEqual(first, system), "valid AXUIElement is preserved")
        }
        runner.expect(DockWindowRouter.axElements(from: "scalar" as CFString).isEmpty, "non-array CFTypeRef returns empty")
        runner.expect(DockWindowRouter.axElements(from: nil).isEmpty, "nil returns empty")
    }

    await runner.check("DockAppLauncher rejects escaping bundle executables and accepts canonical symlinked apps") {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("visiondesk-dock-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let outside = root.appendingPathComponent("escape")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: outside)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outside.path)

        func makeBundle(_ name: String, executableName: String, symlinkTo target: URL? = nil) throws -> URL {
            let app = root.appendingPathComponent("\(name).app", isDirectory: true)
            let contents = app.appendingPathComponent("Contents", isDirectory: true)
            let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
            try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "CFBundleIdentifier": "org.visiondesk.test.\(name)",
                "CFBundleName": name,
                "CFBundleExecutable": executableName,
                "CFBundlePackageType": "APPL"
            ]
            let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try plistData.write(to: contents.appendingPathComponent("Info.plist"))
            let execURL = macOS.appendingPathComponent(executableName)
            if let target {
                try fm.createSymbolicLink(at: execURL, withDestinationURL: target)
            } else if !executableName.contains("/") {
                try Data("#!/bin/sh\nexit 0\n".utf8).write(to: execURL)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)
            }
            return app
        }

        let valid = try makeBundle("Valid", executableName: "Valid")
        let link = root.appendingPathComponent("ValidLink.app")
        try fm.createSymbolicLink(at: link, withDestinationURL: valid)
        let validatedValid = DockAppLauncher.validatedApplication(valid)
        let validatedLink = DockAppLauncher.validatedApplication(link)
        runner.expect(validatedValid != nil, "valid app bundle is accepted")
        runner.expectEqual(validatedLink, validatedValid, "symlinked app resolves to canonical bundle URL")
        if let validatedValid {
            runner.expectEqual(DockAppLauncher.validatedApplication(validatedValid), validatedValid, "validation is idempotent")
        }

        let escapingSymlink = try makeBundle("EscapeLink", executableName: "EscapeLink", symlinkTo: outside)
        runner.expect(DockAppLauncher.validatedApplication(escapingSymlink) == nil, "executable symlink escaping bundle is rejected")

        let escapingTraversal = try makeBundle("EscapeDotDot", executableName: "../../../escape")
        runner.expect(DockAppLauncher.validatedApplication(escapingTraversal) == nil, "CFBundleExecutable path traversal is rejected")

        let safariPath = "/Applications/Safari.app"
        if fm.fileExists(atPath: safariPath) {
            let safari = DockAppLauncher.validatedApplication(URL(fileURLWithPath: safariPath))
            runner.expect(safari != nil, "Safari.app (Cryptex symlink) is accepted")
            if let safari {
                runner.expectEqual(DockAppLauncher.validatedApplication(safari), safari, "Safari.app validation is idempotent")
            }
        }
    }

}

@MainActor
private final class RoutingAuthorizationState { var allowed = true }
