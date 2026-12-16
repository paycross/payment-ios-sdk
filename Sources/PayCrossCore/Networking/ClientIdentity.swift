import Foundation

package enum ClientIdentity {
    package static func userAgent(
        platform: String,
        version: String,
        wrapper: (name: String, version: String)?
    ) -> String {
        let platformToken = "PayCross-\(platform)/\(version)"
        guard let wrapper else { return platformToken }
        return "PayCross-\(wrapper.name)/\(wrapper.version) \(platformToken)"
    }

    package static func current(platform: String, version: String) -> String {
        userAgent(platform: platform, version: version, wrapper: store.get())
    }

    package static func register(name: String, version: String) {
        guard isValidName(name), isValidVersion(version) else { return }
        store.set((name: name, version: version))
    }

    package static func reset() {
        store.set(nil)
    }

    package static func isValidVersion(_ value: String) -> Bool {
        let scalars = Array(value.unicodeScalars)
        guard (1...32).contains(scalars.count), isAlphanumeric(scalars[0]) else { return false }
        return scalars.dropFirst().allSatisfy { isAlphanumeric($0) || $0 == "." || $0 == "+" || $0 == "-" }
    }

    private static func isValidName(_ value: String) -> Bool {
        let scalars = Array(value.unicodeScalars)
        guard (1...24).contains(scalars.count), isLetter(scalars[0]) else { return false }
        return scalars.dropFirst().allSatisfy { isAlphanumeric($0) }
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value)
    }

    private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        isLetter(scalar) || (0x30...0x39).contains(scalar.value)
    }

    private static let store = Store()
}

private final class Store: @unchecked Sendable {
    private let lock = NSLock()
    private var value: (name: String, version: String)?

    func get() -> (name: String, version: String)? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ new: (name: String, version: String)?) {
        lock.lock()
        defer { lock.unlock() }
        value = new
    }
}
