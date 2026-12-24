import Foundation

/// A human-readable identity for a currently enumerated Mac display. The display ID
/// disambiguates identical monitor models without depending on enumeration order.
/// macOS may assign a different ID after reconnection; this is not a hardware serial.
public enum DisplayIdentity {
    public static func name(localizedName: String, displayID: UInt32, builtIn: Bool,
                            main: Bool, width: Int, height: Int) -> String {
        let model = localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = builtIn ? "Built-in" : "External"
        let orientation = height > width ? "Portrait" : "Landscape"
        let role = main ? ", Main" : ""
        let prefix = "\(source) · "
        let suffix = " · \(orientation)\(role) · ID \(displayID)"
        // Preserve the distinguishing ID even for a very long localized display name.
        let budget = DisplayInfo.maximumNameBytes - prefix.utf8.count - suffix.utf8.count
        guard model.utf8.count > budget else { return prefix + (model.isEmpty ? "Display" : model) + suffix }
        var label = ""
        for character in model {
            guard label.utf8.count + character.utf8.count + "…".utf8.count <= budget else { break }
            label.append(character)
        }
        return prefix + (label.isEmpty ? "Display" : label + "…") + suffix
    }
}
