import Combine
import DeskCore
import Foundation
import ImageIO
import UIKit

/// A catalog and one correlated request, scoped to the authenticated Mac session.
/// The parent supplies its live control gates and its sole transport send path.
@MainActor
final class MacDockLauncherModel: ObservableObject {
    @Published private(set) var apps: [DockAppInfo] = []
    @Published private(set) var icons: [String: UIImage] = [:]
    @Published private(set) var isAvailable = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var refreshError: String?
    @Published private(set) var supportsPlacement = false
    @Published private(set) var launchingAppID: String?
    @Published private(set) var launchStatus: String?
    @Published private(set) var launchSucceeded: Bool?

    var canLaunch: () -> Bool = { false }
    var canRefresh: () -> Bool = { false }
    var send: (DeskMessage) -> Bool = { _ in false }

    private let timeoutNanoseconds: UInt64
    private var sessionID: UUID?
    private var requestID: String?
    private var timeoutTask: Task<Void, Never>?
    private var refreshTimeout: Task<Void, Never>?
    private var refreshGeneration: UInt64 = 0

    init(timeoutNanoseconds: UInt64 = 10_000_000_000) {
        self.timeoutNanoseconds = timeoutNanoseconds
    }

    var isLaunching: Bool { requestID != nil }

    func beginSession(_ id: UUID) {
        endSession()
        sessionID = id
    }

    func endSession() {
        timeoutTask?.cancel()
        timeoutTask = nil
        requestID = nil
        finishRefresh()
        sessionID = nil
        apps = []
        icons = [:]
        isAvailable = false
        supportsPlacement = false
        launchingAppID = nil
        launchStatus = nil
        launchSucceeded = nil
    }

    func refresh() {
        guard let session = sessionID, isAvailable, !isRefreshing, canRefresh() else { return }
        refreshGeneration &+= 1
        let generation = refreshGeneration
        isRefreshing = true
        refreshError = nil
        // The host returns a complete catalog with no request ID. There can be
        // only one refresh in progress; the current session's next catalog ends it.
        let sent = send(DeskMessage(kind: "requestApps"))
        guard session == sessionID, isRefreshing, refreshGeneration == generation else { return }
        guard sent else {
            finishRefresh(error: "Couldn’t request the Mac Dock. Try Refresh again.")
            return
        }
        let duration = timeoutNanoseconds
        refreshTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: duration) }
            catch { return }
            guard !Task.isCancelled, let self, self.sessionID == session,
                  self.isRefreshing, self.refreshGeneration == generation else { return }
            self.finishRefresh(error: "The Mac Dock didn’t refresh. Check your connection and try again.")
        }
    }

    private func finishRefresh(error: String? = nil) {
        refreshGeneration &+= 1
        refreshTimeout?.cancel()
        refreshTimeout = nil
        if isRefreshing { isRefreshing = false }
        if refreshError != error { refreshError = error }
    }

    func launch(appID: String, displayID: UInt32? = nil) {
        guard displayID == nil || supportsPlacement,
              let session = sessionID, isAvailable, !isLaunching, canLaunch(),
              let app = apps.first(where: { $0.id == appID }) else { return }
        let request = UUID().uuidString
        requestID = request
        launchingAppID = appID
        launchSucceeded = nil
        launchStatus = "Opening \(app.name) on your Mac…"
        // A failed send may synchronously tear down this entire session.
        let sent = send(DeskMessage(kind: "launchApp", displayID: displayID, appID: appID, appRequestID: request))
        guard sessionID == session, requestID == request else { return }
        guard sent else {
            finish(status: "Couldn’t send the request to open \(app.name). Try again.", succeeded: false)
            return
        }
        timeoutTask = Task { @MainActor [weak self] in
            guard let duration = self?.timeoutNanoseconds else { return }
            do { try await Task.sleep(nanoseconds: duration) }
            catch { return }
            guard let self, self.sessionID == session, self.requestID == request else { return }
            self.finish(status: "No confirmation yet. Check your Mac before trying again.", succeeded: false)
        }
    }

    /// Cancels local waiting, not a request that may already be executing on the Mac.
    func controlBecameUnavailable() {
        guard isLaunching else { return }
        finish(status: "Control paused. Check your Mac; the app request may already have reached it.", succeeded: false)
    }

    func receive(_ message: DeskMessage) {
        guard sessionID != nil, message.isValid else { return }
        switch message.kind {
        case "apps":
            guard let catalog = message.dockApps else { return }
            finishRefresh()
            if apps != catalog {
                // Avoid decoding unchanged icons on every refresh, including reorders.
                let previous = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })
                icons = Dictionary(uniqueKeysWithValues: catalog.compactMap { app in
                    guard let data = app.iconPNG else { return nil }
                    if previous[app.id]?.iconPNG == data, let cached = icons[app.id] {
                        return (app.id, cached)
                    }
                    guard let image = Self.decodeIcon(data) else { return nil }
                    return (app.id, image)
                })
                apps = catalog
            }
            if supportsPlacement != (message.appPlacement == true) { supportsPlacement = message.appPlacement == true }
            if !isAvailable { isAvailable = true }
        case "appLaunchResult":
            guard let requestID, message.appRequestID == requestID,
                  message.appID == launchingAppID, let succeeded = message.appLaunchSucceeded else { return }
            finish(status: message.status ?? (succeeded ? "Opened on your Mac." : "Your Mac could not open this app."),
                   succeeded: succeeded)
        default: break
        }
    }

    /// Validate compressed-image metadata before allocating decoded pixels. A byte-limited PNG
    /// can still claim an enormous bitmap; thumbnails keep normal icons inexpensive too.
    static func decodeIcon(_ data: Data) -> UIImage? {
        guard !data.isEmpty, data.count <= 16 * 1_024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let type = CGImageSourceGetType(source), type as String == "public.png",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              (1...256).contains(width.doubleValue), (1...256).contains(height.doubleValue),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 96,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    private func finish(status: String, succeeded: Bool) {
        timeoutTask?.cancel()
        timeoutTask = nil
        requestID = nil
        launchingAppID = nil
        launchStatus = status
        launchSucceeded = succeeded
    }
}
