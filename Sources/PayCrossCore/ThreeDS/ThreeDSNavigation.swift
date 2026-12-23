import Foundation

package enum ThreeDSLink: Sendable, Equatable { case load, openApp, block }

package enum ThreeDSNavigation {
    package static func link(for url: String, ownSchemes: Set<String> = []) -> ThreeDSLink {
        switch scheme(of: url) {
        case nil, "http", "https", "about", "data", "blob":
            return .load
        case "file", "content", "javascript", "intent",
             "sms", "tel", "facetime", "mailto", "itms-apps", "itms", "itms-appss":
            return .block
        case let scheme?:
            return ownSchemes.contains(scheme) ? .block : .openApp
        }
    }

    // WHY: before iOS 17 URLComponents rejects a bank link holding a raw brace or pipe, so it cannot be asked.
    private static func scheme(of url: String) -> String? {
        guard let colon = url.firstIndex(of: ":") else { return nil }
        let scheme = url[..<colon]
        guard let first = scheme.first, first.isASCII, first.isLetter,
              scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) })
        else { return nil }
        return scheme.lowercased()
    }

    /// The URL schemes an Info.plist registers, lowercased.
    package static func declaredSchemes(in info: [String: Any]?) -> Set<String> {
        let types = info?["CFBundleURLTypes"] as? [[String: Any]] ?? []
        return Set(types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }.map { $0.lowercased() })
    }

    package static func endsStep(failingURL: String?, domain: String, code: Int) -> Bool {
        if let failingURL, link(for: failingURL) != .load { return false }
        // WHY: WebKit reports 102 for a load interrupted by our own cancel of a navigation.
        return !(domain == "WebKitErrorDomain" && code == 102)
    }

    package static let returnHostSuffixes = ["pay-cross.com", "test-pay-cross.com"]

    // EMV 3DS requires exact form field names, but some providers send variants such as `cReq`.
    static let fieldNormalisation = [
        "cReq": "creq",
        "CReq": "creq",
        "threeds_method_data": "threeDSMethodData"
    ]

    package static func isReturnURL(_ url: String) -> Bool {
        guard let host = URLComponents(string: url)?.host?.lowercased(), !host.isEmpty else {
            return false
        }
        return returnHostSuffixes.contains { host == $0 || host.hasSuffix(".\($0)") }
    }

    package static func isCompletionURL(_ url: String, actionURL: String) -> Bool {
        let normalise = { (value: String) in
            String(value.reversed().drop(while: { $0 == "/" }).reversed())
        }
        return normalise(url) != normalise(actionURL) && isReturnURL(url)
    }

    package static func encodeFormBody(_ data: [String: String]?) -> String {
        guard let data, !data.isEmpty else { return "" }

        return data
            .filter { !$0.value.isEmpty }
            .sorted { $0.key < $1.key }
            .map { key, value in
                let name = fieldNormalisation[key] ?? key
                return "\(formURLEncode(name))=\(formURLEncode(value))"
            }
            .joined(separator: "&")
    }

    static func formURLEncode(_ value: String) -> String {
        var out = ""
        for byte in Array(value.utf8) {
            let character = Character(UnicodeScalar(byte))
            switch character {
            case "a"..."z", "A"..."Z", "0"..."9", ".", "-", "*", "_":
                out.append(character)
            case " ":
                out.append("+")
            default:
                out.append(String(format: "%%%02X", byte))
            }
        }
        return out
    }
}
