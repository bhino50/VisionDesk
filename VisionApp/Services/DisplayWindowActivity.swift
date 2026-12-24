import Foundation
import UIKit
import SwiftUI

/// Value windows carry the specific opening reservation into the scene before
/// its first frame. Previously restored single display identifiers still decode.
struct DisplayWindowRoute: Hashable, Codable {
    let displayID: UInt32
    let openingToken: UUID?

    init(displayID: UInt32, openingToken: UUID?) {
        self.displayID = displayID
        self.openingToken = openingToken
    }

    private enum CodingKeys: CodingKey { case displayID, openingToken }

    init(from decoder: Decoder) throws {
        if let previous = try? decoder.singleValueContainer().decode(UInt32.self), previous > 0 {
            self.init(displayID: previous, openingToken: nil)
            return
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let id = try values.decode(UInt32.self, forKey: .displayID)
        guard id > 0 else {
            throw DecodingError.dataCorruptedError(forKey: .displayID, in: values,
                                                    debugDescription: "Expected a nonzero display identifier.")
        }
        self.init(displayID: id,
                  openingToken: try values.decodeIfPresent(UUID.self, forKey: .openingToken))
    }
}

/// Native drag-to-space and button requests share the same navigation route. This activity
/// carries a display number and optional local opening request ID: it never carries a frame,
/// address, pairing key, or control grant.
@MainActor
enum DisplayWindowActivity {
    static let activityType = "org.visiondesk.open-display"
    static let targetPrefix = "visiondesk-display:"
    private static let openingTokenKey = "openingRequest"

    static func target(for id: UInt32) -> String { "\(targetPrefix)\(id):" }

    static func make(displayID: UInt32, openingToken: UUID? = nil) -> NSUserActivity {
        let activity = NSUserActivity(activityType: activityType)
        activity.targetContentIdentifier = target(for: displayID)
        if let openingToken { activity.userInfo = [openingTokenKey: openingToken.uuidString] }
        activity.isEligibleForHandoff = false
        activity.isEligibleForSearch = false
        activity.isEligibleForPublicIndexing = false
        return activity
    }

    static func displayID(from activity: NSUserActivity) -> UInt32? {
        guard activity.activityType == activityType,
              let target = activity.targetContentIdentifier,
              target.hasPrefix(targetPrefix), target.hasSuffix(":"),
              let id = UInt32(target.dropFirst(targetPrefix.count).dropLast()), id > 0,
              target == self.target(for: id) else { return nil }
        return id
    }

    static func openingToken(from activity: NSUserActivity) -> UUID? {
        guard displayID(from: activity) != nil,
              let text = activity.userInfo?[openingTokenKey] as? String else { return nil }
        return UUID(uuidString: text)
    }

    static func itemProvider(displayID: UInt32, registry: DeskWindowRegistry? = nil) -> NSItemProvider {
        let provider = NSItemProvider()
        let token = registry?.reserveDragOpening(.display(displayID))
        provider.registerObject(make(displayID: displayID, openingToken: token), visibility: .all)
        return provider
    }

    /// Give SwiftUI the originating window and the reservation together, so
    /// defaultWindowPlacement can arrange display windows beside the overview.
    static func open(displayIDs: [UInt32], registry: DeskWindowRegistry, using opener: OpenWindowAction) {
        open(displayIDs: displayIDs, registry: registry) { [weak registry] id, failed in
            guard let token = registry?.openingToken(for: .display(id)) else { failed(); return }
            opener(id: "display", value: DisplayWindowRoute(displayID: id, openingToken: token))
        }
    }

    /// Native requests and drag-to-space share the same registry. The registry
    /// reserves creation and restores its button on failure; an existing window is activated.
    static func open(displayID: UInt32, registry: DeskWindowRegistry,
                     request: ((UInt32, @escaping () -> Void) -> Void)? = nil) {
        open(displayIDs: [displayID], registry: registry, request: request)
    }

    static func open(displayIDs: [UInt32], registry: DeskWindowRegistry,
                     request: ((UInt32, @escaping () -> Void) -> Void)? = nil) {
        registry.openDisplays(displayIDs) { [weak registry] displayID in
            guard let registry else { return }
            let key = DeskWindowRegistry.Key.display(displayID)
            guard let token = registry.openingToken(for: key) else { return }
            let failed: () -> Void = { [weak registry] in
                registry?.creationFailed(key, token: token)
            }
            if let request { request(displayID, failed) }
            else { open(displayID: displayID, openingToken: token, onFailure: failed) }
        }
    }

    static func open(displayID: UInt32, openingToken: UUID? = nil, onFailure: @escaping () -> Void) {
        guard displayID > 0 else { onFailure(); return }
        // An untargeted request can create another scene even after this display's anchor
        // has registered. Select the known native session explicitly instead of relying on
        // SwiftUI's external-event preferences to have reached UIKit already.
        var request = registeredSession(displayID: displayID)
            .map { UISceneSessionActivationRequest(session: $0) } ?? UISceneSessionActivationRequest()
        request.userActivity = make(displayID: displayID, openingToken: openingToken)
        UIApplication.shared.activateSceneSession(for: request) { _ in onFailure() }
    }

    private static func registeredSession(displayID: UInt32) -> UISceneSession? {
        let key = DeskWindowRegistry.Key.display(displayID)
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            if scene.windows.contains(where: {
                containsRegisteredDisplay(in: $0, key: key, sessionID: scene.session.persistentIdentifier)
            }) {
                return scene.session
            }
        }
        return nil
    }

    private static func containsRegisteredDisplay(in view: UIView, key: DeskWindowRegistry.Key,
                                                  sessionID: String) -> Bool {
        if let anchor = view as? DeskWindowAnchor.Anchor,
           anchor.boundKey == key,
           let entry = anchor.boundRegistry?.entries[key],
           entry.owner == anchor.owner, entry.sessionID == sessionID {
            return true
        }
        return view.subviews.contains {
            containsRegisteredDisplay(in: $0, key: key, sessionID: sessionID)
        }
    }
}
