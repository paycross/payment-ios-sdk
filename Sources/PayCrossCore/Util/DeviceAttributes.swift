import Foundation

package enum DeviceAttributes {
    package static let maxLength = 64

    package static func os(systemVersion: String?) -> String? {
        guard let version = cleaned(systemVersion) else { return nil }
        return cut("iOS " + version)
    }

    package static func model(machine: String?, simulatorModel: String?) -> String? {
        guard let name = cleaned(simulatorModel) ?? cleaned(machine) else { return nil }
        return cut(name)
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value else { return nil }
        var text = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            text.append(isUnsendable(scalar) ? " " : scalar)
        }
        let trimmed = String(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.lowercased() == "unknown" ? nil : trimmed
    }

    private static func isUnsendable(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }

    private static func cut(_ text: String) -> String {
        guard text.unicodeScalars.count > maxLength else { return text }
        var shortened = String.UnicodeScalarView()
        shortened.append(contentsOf: text.unicodeScalars.prefix(maxLength))
        return String(shortened).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
