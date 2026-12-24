import Foundation

public struct DisplayInfo: Codable, Identifiable, Hashable, Sendable {
    static let maximumNameBytes = 256
    public var id: UInt32
    public var name: String
    public var width: Int
    public var height: Int
    public var originX: Double
    public var originY: Double
    public var pointWidth: Double
    public var pointHeight: Double

    public init(id: UInt32, name: String, width: Int, height: Int, originX: Double, originY: Double, pointWidth: Double, pointHeight: Double) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.originX = originX
        self.originY = originY
        self.pointWidth = pointWidth
        self.pointHeight = pointHeight
    }

    public var isValid: Bool {
        id != 0 && !name.isEmpty && name.utf8.count <= Self.maximumNameBytes
            && (1...32_768).contains(width) && (1...32_768).contains(height)
            && originX.isFinite && originY.isFinite
            && abs(originX) <= 1_000_000 && abs(originY) <= 1_000_000
            && pointWidth.isFinite && pointHeight.isFinite
            && (1...32_768).contains(pointWidth) && (1...32_768).contains(pointHeight)
    }

    /// Maps the displayed image's top-left normalized coordinates to the Mac's
    /// global display coordinates. The far edge stays inside this display.
    public func point(x: Double, y: Double) -> CGPoint? {
        guard isValid, Self.isNormalized(x), Self.isNormalized(y) else { return nil }
        return CGPoint(x: originX + x * (pointWidth - 1), y: originY + y * (pointHeight - 1))
    }

    static func isNormalized(_ value: Double) -> Bool {
        value.isFinite && (0...1).contains(value)
    }
}

public struct DockAppInfo: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var iconPNG: Data?

    public init(id: String, name: String, iconPNG: Data? = nil) {
        self.id = id; self.name = name; self.iconPNG = iconPNG
    }

    public var isValid: Bool {
        !id.isEmpty && id.utf8.count <= 128 && !name.isEmpty && name.utf8.count <= 256
            && (iconPNG.map { !$0.isEmpty && $0.count <= 16 * 1_024 } ?? true)
    }
}

/// Versioned, bounded messages shared by the Mac and visionOS applications.
/// Coordinates are normalized within the selected display, before letterboxing.
public struct DeskMessage: Codable, Equatable, Sendable {
    public static let maximumJPEGBytes = 3 * 1_024 * 1_024 - 1_024
    /// The most displays one session may share. This is the protocol's own bound — `isValid`
    /// refuses a larger `displays` message — and the transport sizes its per-display send
    /// capacity from it, so the two can never disagree about how many streams to plan for.
    public static let maximumSharedDisplays = 4
    public static let maximumDockApps = 64
    /// The only compressed video codec this protocol version carries.
    public static let supportedVideoCodec = "h264"
    /// The only negotiated binary body format this protocol version understands.
    ///
    /// This is an optional capability, not a version bump. A peer that predates the field omits
    /// it and keeps receiving JSON. A peer that offers an unrecognized value is not refused —
    /// unlike `videoCodec`, where a wrong codec means the stream itself cannot be carried —
    /// it simply fails to enable the binary body, because an unknown encoding of a payload both
    /// sides can already exchange as JSON is a missed optimization, not a broken session.
    public static let binaryWireFormat = "binary-v1"
    public static let maximumWireFormatBytes = 64
    public static let maximumClipboardBytes = 64 * 1_024
    public static let legacyKeys: Set<String> = [
        "return", "tab", "escape", "backspace", "space", "left", "right", "up", "down",
        "cmd+c", "cmd+v", "cmd+a", "cmd+z", "cmd+shift+z", "cmd+space"
    ]
    /// These names require the peer's explicit capability before transmission. Older hosts
    /// validate key names strictly, so an unnegotiated new shortcut would revoke control.
    public static let extendedKeys: Set<String> = [
        "cmd+x", "cmd+s", "cmd+f", "shift+tab", "delete", "home", "end", "pageUp", "pageDown",
        "shift+left", "shift+right", "shift+up", "shift+down",
        "option+left", "option+right", "option+up", "option+down",
        "option+shift+left", "option+shift+right", "option+shift+up", "option+shift+down",
        "cmd+left", "cmd+right", "cmd+up", "cmd+down",
        "cmd+shift+left", "cmd+shift+right", "cmd+shift+up", "cmd+shift+down",
        "option+backspace", "cmd+backspace"
    ]
    public static let supportedKeys = legacyKeys.union(extendedKeys)
    /// System shortcuts gated behind `systemShortcutKeys` so older hosts keep accepting
    /// only `supportedKeys`.
    public static let systemKeys: Set<String> = [
        "cmd+tab", "cmd+shift+tab", "cmd+w", "cmd+t", "cmd+r", "cmd+l",
        "cmd+equal", "cmd+minus", "cmd+0", "ctrl+up", "ctrl+left", "ctrl+right"
    ]
    public static let allSupportedKeys = supportedKeys.union(systemKeys)
    public static let extendedKeyboardCapabilities = DeskMessage(
        kind: "capabilities", videoCodec: supportedVideoCodec, extendedKeyboardKeys: true)

    public var version: Int
    public var kind: String
    public var displays: [DisplayInfo]?
    public var displayID: UInt32?
    public var jpeg: Data?
    public var x: Double?
    public var y: Double?
    public var action: String?
    public var text: String?
    public var deltaX: Double?
    public var deltaY: Double?
    public var status: String?
    public var controlEnabled: Bool?
    /// Status only. True means gestures are counted without controlling the Mac.
    /// Omitted by older hosts. No value leaves this session's mode unchanged.
    public var testMode: Bool?
    public var video: EncodedVideoFrame?
    public var videoCodec: String?
    /// Optional, capabilities-only. Absent means "JSON bodies only".
    public var wireFormat: String?
    public var appPlacement: Bool?
    public var dockApps: [DockAppInfo]?
    public var appID: String?
    public var appRequestID: String?
    public var appLaunchSucceeded: Bool?
    public var dockLauncher: Bool?
    /// Authenticated status only. The Mac retains this pairing for later sessions.
    /// Absent on older hosts and on temporary pairings.
    public var keepsPairing: Bool?
    /// Optional negotiated keyboard delivery; success means posted, not application consumption.
    public var keyboardAcknowledgements: Bool?
    /// Capabilities only. Absence means the original shortcut set, even with acknowledgements.
    public var extendedKeyboardKeys: Bool?
    /// Peers must both opt in before the client reports successful video decodes.
    public var frameFeedback: Bool?
    /// Allows one complete primary click instead of a synthetic drag.
    public var atomicClicks: Bool?
    /// Limits video work for previews. These IDs never select new capture sources.
    public var windowPacing: Bool?
    public var fullSizeDisplayIDs: [UInt32]?
    public var decodedSequence: UInt64?
    public var keyboardRequestID: String?
    public var keyboardResult: String?
    /// Negotiated metadata only; never contains a field value or application title.
    public var keyboardFocus: Bool?
    public var focusID: String?
    public var textInputFocused: Bool?
    /// Capabilities only. Opt-in correlated acknowledgements for `stop` requests.
    public var stopAcknowledgements: Bool?
    /// Correlates a `stop` request with the host's resulting `status` message.
    public var stopRequestID: String?
    /// Capabilities only. Opt-in plain-text clipboard synchronization.
    public var clipboardSync: Bool?
    /// The Mac's answer to a clipboard request it cannot fill, recognized by the headset.
    public static let clipboardTooLargeStatus = "Mac clipboard is too large to sync."
    /// Plain-text payload for `clipboard` messages, bounded to `maximumClipboardBytes` UTF-8 bytes.
    public var clipboardText: String?
    /// Correlates a `requestClipboard` message with its resulting `clipboard` response.
    public var clipboardRequestID: String?
    /// Capabilities only. Opt-in support for `systemKeys` shortcuts.
    public var systemShortcutKeys: Bool?

    public init(version: Int = 1, kind: String, displays: [DisplayInfo]? = nil, displayID: UInt32? = nil, jpeg: Data? = nil, x: Double? = nil, y: Double? = nil, action: String? = nil, text: String? = nil, deltaX: Double? = nil, deltaY: Double? = nil, status: String? = nil, controlEnabled: Bool? = nil, video: EncodedVideoFrame? = nil, videoCodec: String? = nil, wireFormat: String? = nil, keepsPairing: Bool? = nil, dockApps: [DockAppInfo]? = nil, appID: String? = nil, appRequestID: String? = nil, appLaunchSucceeded: Bool? = nil, dockLauncher: Bool? = nil, appPlacement: Bool? = nil, keyboardAcknowledgements: Bool? = nil, keyboardRequestID: String? = nil, keyboardResult: String? = nil, keyboardFocus: Bool? = nil, focusID: String? = nil, textInputFocused: Bool? = nil, extendedKeyboardKeys: Bool? = nil, testMode: Bool? = nil, frameFeedback: Bool? = nil, decodedSequence: UInt64? = nil, atomicClicks: Bool? = nil, windowPacing: Bool? = nil, fullSizeDisplayIDs: [UInt32]? = nil, stopAcknowledgements: Bool? = nil, stopRequestID: String? = nil, clipboardSync: Bool? = nil, clipboardText: String? = nil, clipboardRequestID: String? = nil, systemShortcutKeys: Bool? = nil) {
        self.clipboardSync = clipboardSync
        self.clipboardText = clipboardText
        self.clipboardRequestID = clipboardRequestID
        self.systemShortcutKeys = systemShortcutKeys
        self.stopAcknowledgements = stopAcknowledgements
        self.stopRequestID = stopRequestID
        self.windowPacing = windowPacing
        self.fullSizeDisplayIDs = fullSizeDisplayIDs
        self.atomicClicks = atomicClicks
        self.frameFeedback = frameFeedback
        self.decodedSequence = decodedSequence
        self.extendedKeyboardKeys = extendedKeyboardKeys
        self.keyboardFocus = keyboardFocus
        self.focusID = focusID
        self.textInputFocused = textInputFocused
        self.keyboardAcknowledgements = keyboardAcknowledgements
        self.keyboardRequestID = keyboardRequestID
        self.keyboardResult = keyboardResult
        self.version = version
        self.kind = kind
        self.displays = displays
        self.displayID = displayID
        self.jpeg = jpeg
        self.x = x
        self.y = y
        self.action = action
        self.text = text
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.status = status
        self.controlEnabled = controlEnabled
        self.testMode = testMode
        self.video = video
        self.videoCodec = videoCodec
        self.wireFormat = wireFormat
        self.keepsPairing = keepsPairing
        self.appPlacement = appPlacement
        self.dockApps = dockApps; self.appID = appID; self.appRequestID = appRequestID
        self.appLaunchSucceeded = appLaunchSucceeded; self.dockLauncher = dockLauncher
    }

    public var isValid: Bool {
        guard version == 1,
              keyboardFocus == nil || kind == "capabilities",
              focusID == nil || kind == "keyboardFocus",
              textInputFocused == nil || kind == "keyboardFocus",
              keyboardAcknowledgements == nil || kind == "capabilities",
              extendedKeyboardKeys == nil || kind == "capabilities",
              frameFeedback == nil || kind == "capabilities",
              atomicClicks == nil || kind == "capabilities",
              windowPacing == nil || kind == "capabilities",
              stopAcknowledgements == nil || kind == "capabilities",
              stopRequestID == nil || kind == "stop" || kind == "status",
              stopRequestID.map({ $0.utf8.count <= 64 && UUID(uuidString: $0) != nil }) ?? true,
              clipboardSync == nil || kind == "capabilities",
              clipboardText == nil || kind == "clipboard",
              (clipboardText?.utf8.count ?? 0) <= Self.maximumClipboardBytes,
              clipboardRequestID == nil || kind == "requestClipboard" || kind == "clipboard",
              clipboardRequestID.map({ $0.utf8.count <= 64 && UUID(uuidString: $0) != nil }) ?? true,
              systemShortcutKeys == nil || kind == "capabilities",
              action == nil || kind == "input",
              (action?.utf8.count ?? 0) <= 64,
              fullSizeDisplayIDs == nil || kind == "displayDemand",
              decodedSequence == nil || kind == "frameReceipt",
              keyboardRequestID == nil || kind == "input" || kind == "keyboardResult",
              keyboardRequestID.map({ $0.utf8.count <= 64 && UUID(uuidString: $0) != nil }) ?? true,
              keyboardResult == nil || kind == "keyboardResult",
              dockApps == nil || kind == "apps",
              appPlacement == nil || kind == "apps",
              dockLauncher == nil || kind == "capabilities",
              appID == nil || kind == "launchApp" || kind == "appLaunchResult",
              appRequestID == nil || kind == "launchApp" || kind == "appLaunchResult",
              appLaunchSucceeded == nil || kind == "appLaunchResult",
              appID.map({ !$0.isEmpty && $0.utf8.count <= 128 }) ?? true,
              appRequestID.map({ $0.utf8.count <= 64 && UUID(uuidString: $0) != nil }) ?? true,
              jpeg == nil || kind == "frame",
              displays == nil || kind == "displays",
              video == nil || kind == "video",
              videoCodec == nil || kind == "capabilities",
              wireFormat == nil || kind == "capabilities",
              keepsPairing == nil || kind == "status",
              testMode == nil || kind == "status",
              (wireFormat?.utf8.count ?? 0) <= Self.maximumWireFormatBytes,
              (text?.utf8.count ?? 0) <= 4_096,
              (status?.utf8.count ?? 0) <= 1_024,
              x.map(DisplayInfo.isNormalized) ?? true,
              y.map(DisplayInfo.isNormalized) ?? true,
              deltaX.map({ $0.isFinite && abs($0) <= 2_000 }) ?? true,
              deltaY.map({ $0.isFinite && abs($0) <= 2_000 }) ?? true else { return false }
        switch kind {
        case "keyboardFocus":
            return displayID.map { $0 != 0 } == true && textInputFocused != nil
                && focusID.map { $0.utf8.count <= 64 && UUID(uuidString: $0) != nil } == true
                && text == nil && status == nil && action == nil && x == nil && y == nil
                && deltaX == nil && deltaY == nil && controlEnabled == nil
        case "keyboardResult":
            return keyboardRequestID != nil && ["posted", "busy", "rejected", "uncertain"].contains(keyboardResult ?? "")
        case "apps":
            guard let dockApps, dockApps.count <= Self.maximumDockApps else { return false }
            return dockApps.allSatisfy(\.isValid) && Set(dockApps.map(\.id)).count == dockApps.count
        case "requestApps":
            return true
        case "requestClipboard":
            return true
        case "clipboard":
            return clipboardText != nil
        case "launchApp":
            return appID != nil && appRequestID != nil && (displayID.map { $0 != 0 } ?? true)
        case "appLaunchResult":
            return appID != nil && appRequestID != nil && status != nil && appLaunchSucceeded != nil
        case "displays":
            guard let displays, displays.count <= Self.maximumSharedDisplays else { return false }
            return displays.allSatisfy(\.isValid) && Set(displays.map(\.id)).count == displays.count
        case "frame":
            guard let displayID, displayID != 0, let jpeg else { return false }
            return !jpeg.isEmpty && jpeg.count <= Self.maximumJPEGBytes
        case "video":
            guard let displayID, displayID != 0, let video else { return false }
            return video.isValid
        case "capabilities":
            // An unrecognized codec is a rejection, never a silent downgrade: the peer has to
            // learn that its offer was refused rather than assume it was accepted.
            guard let videoCodec else { return false }
            return videoCodec == Self.supportedVideoCodec
        case "displayDemand":
            guard let ids = fullSizeDisplayIDs, ids.count <= Self.maximumSharedDisplays,
                  !ids.contains(0), Set(ids).count == ids.count else { return false }
            return displayID == nil && text == nil && status == nil && action == nil && x == nil && y == nil
                && deltaX == nil && deltaY == nil && controlEnabled == nil
        case "frameReceipt":
            guard let displayID, displayID != 0, let decodedSequence,
                  decodedSequence <= EncodedVideoFrame.maximumSequence else { return false }
            return text == nil && status == nil && action == nil && x == nil && y == nil
                && deltaX == nil && deltaY == nil && controlEnabled == nil
        case "keyframe":
            return displayID.map { $0 != 0 } ?? false
        case "input":
            guard let displayID, displayID != 0, let action,
                  keyboardRequestID == nil || action == "text" || action == "key" else { return false }
            switch action {
            case "primaryClick":
                return x != nil && y != nil && deltaX == nil && deltaY == nil
                    && text == nil && status == nil && controlEnabled == nil
            case "move", "leftDown", "leftUp", "rightClick", "doubleClick":
                return x != nil && y != nil
            case "scroll":
                return deltaX != nil && deltaY != nil
            case "text":
                return text?.isEmpty == false
            case "key":
                return text.map(Self.allSupportedKeys.contains) ?? false
            default:
                return false
            }
        case "status":
            // Keep a field older peers understand even when announcing a mode change.
            return status != nil || controlEnabled != nil || keepsPairing != nil
        case "heartbeat", "stop", "requestControl":
            return true
        default:
            return false
        }
    }
}
