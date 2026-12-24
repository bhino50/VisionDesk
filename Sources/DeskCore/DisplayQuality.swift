import Foundation

/// Owner-selected picture quality. Profiles share the same wire, allocation, and queue bounds.
public enum DisplayQuality: String, CaseIterable, Sendable {
    case automatic
    case sharperText
    case efficient

    public init(savedValue: String?) {
        self = savedValue.flatMap(Self.init(rawValue:)) ?? .automatic
    }

    public var title: String {
        switch self {
        case .automatic: return "Automatic"
        case .sharperText: return "Sharper Text"
        case .efficient: return "Efficient"
        }
    }

    public var explanation: String {
        switch self {
        case .automatic: return "Keeps higher text detail on every shared screen, with a lower bitrate cap when connecting remotely. Choose Efficient if your connection needs less bandwidth."
        case .sharperText: return "Higher detail for reading, capped lower when connecting remotely. Uses more bandwidth and Mac resources on every shared screen."
        case .efficient: return "Lower bandwidth for slower connections or several shared screens, with a lower cap when connecting remotely."
        }
    }

    /// Resolve once before starting a capture generation. Adding screens never silently
    /// lowers detail; reduced bandwidth is an explicit owner choice through Efficient.
    public func profile(displayCount: Int) -> Profile {
        switch self {
        case .automatic: return .sharp
        case .sharperText: return .sharp
        case .efficient: return .efficient
        }
    }

    public enum Profile: String, CaseIterable, Sendable {
        case sharp
        case efficient

        public var maximumWidth: Int { self == .sharp ? 2_560 : 1_920 }
        public var maximumBitRate: Int { self == .sharp ? 30_000_000 : 10_000_000 }
        public var bitsPerPixelPerFrame: Double { self == .sharp ? 0.14 : 0.10 }

        public func maximumBitRate(remote: Bool) -> Int {
            remote ? (self == .sharp ? 14_000_000 : 6_000_000) : maximumBitRate
        }
    }
}

/// Owner-selected frame rate target for streamed screens.
public enum TargetFrameRate: Int, CaseIterable, Sendable, Equatable {
    case auto = 0
    case fps60 = 60
    case fps90 = 90
    case fps120 = 120

    public init(savedValue: Int) {
        self = Self(rawValue: savedValue) ?? .auto
    }

    public var title: String {
        switch self {
        case .auto: return "Auto (90 Hz)"
        case .fps60: return "60 Hz"
        case .fps90: return "90 Hz"
        case .fps120: return "120 Hz"
        }
    }

    public var explanation: String {
        switch self {
        case .auto: return "Targets up to 90 Hz on a local network and adapts for multiple screens or remote connections."
        case .fps60: return "Keeps streaming at up to 60 Hz to reduce bandwidth and Mac resources."
        case .fps90: return "Targets up to 90 Hz for smoother motion on fast local networks."
        case .fps120: return "Targets up to 120 Hz for the smoothest motion. Uses the most bandwidth and Mac resources."
        }
    }
}
