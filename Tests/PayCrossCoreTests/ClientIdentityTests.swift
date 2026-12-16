import XCTest
@testable import PayCrossCore

private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func set() {
        lock.lock()
        defer { lock.unlock() }
        stopped = true
    }
}

final class ClientIdentityTests: XCTestCase {

    private let grammarScalars = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._+/ -".unicodeScalars
    )

    override func setUp() {
        super.setUp()
        ClientIdentity.reset()
    }

    override func tearDown() {
        ClientIdentity.reset()
        super.tearDown()
    }

    func testARegistrationIsKeptOnlyWhenTheNameAndVersionFitTheGrammar() {
        let valid: [(name: String, version: String)] = [
            ("Flutter", "0.9.0"),
            ("A", "0"),
            ("A" + String(repeating: "b", count: 23), "1" + String(repeating: "a", count: 31)),
            ("Flutter", "0.9.0-rc.1+build.5"),
        ]
        let invalid: [(name: String, version: String)] = [
            ("", "1"),
            ("1Flutter", "1"),
            ("A" + String(repeating: "b", count: 24), "1"),
            ("Flu tter", "1"),
            ("Flutter\n", "1"),
            ("Flutter\r\n", "1"),
            ("Flutter/x", "1"),
            ("Flütter", "1"),
            ("Flutter-x", "1"),
            ("Flutter\u{FF21}", "1"),
            ("Flutter", ""),
            ("Flutter", "-1"),
            ("Flutter", "1" + String(repeating: "a", count: 32)),
            ("Flutter", "1 0"),
            ("Flutter", "1.0\n"),
            ("Flutter", "1.0\r\nX-Evil: 1"),
            ("Flutter", "1.0_a"),
            ("Flutter", "1\u{0663}"),
        ]
        let starts: [(name: String, version: String)?] = [nil, ("Base", "1")]

        for start in starts {
            for pair in valid {
                ClientIdentity.reset()
                if let start { ClientIdentity.register(name: start.name, version: start.version) }
                ClientIdentity.register(name: pair.name, version: pair.version)
                let agent = ClientIdentity.current(platform: "iOS", version: "9.9.9")
                XCTAssertEqual(agent, "PayCross-\(pair.name)/\(pair.version) PayCross-iOS/9.9.9")
                XCTAssertTrue(agent.unicodeScalars.allSatisfy { grammarScalars.contains($0) }, agent)
            }

            for pair in invalid {
                ClientIdentity.reset()
                if let start { ClientIdentity.register(name: start.name, version: start.version) }
                let before = ClientIdentity.current(platform: "iOS", version: "9.9.9")
                ClientIdentity.register(name: pair.name, version: pair.version)
                let agent = ClientIdentity.current(platform: "iOS", version: "9.9.9")
                XCTAssertEqual(agent, before, "rejected pair \(pair) changed the agent")
                XCTAssertTrue(agent.unicodeScalars.allSatisfy { grammarScalars.contains($0) }, agent)
            }
        }
    }

    func testTheAgentIsThePlatformTokenPrecededByTheWrapperToken() {
        XCTAssertEqual(
            ClientIdentity.userAgent(platform: "iOS", version: "9.9.9", wrapper: nil),
            "PayCross-iOS/9.9.9"
        )
        XCTAssertEqual(
            ClientIdentity.userAgent(platform: "iOS", version: "9.9.9", wrapper: ("Flutter", "0.9.0")),
            "PayCross-Flutter/0.9.0 PayCross-iOS/9.9.9"
        )

        let longest = ClientIdentity.userAgent(
            platform: "iOS",
            version: "2" + String(repeating: "c", count: 31),
            wrapper: ("A" + String(repeating: "b", count: 23), "1" + String(repeating: "a", count: 31))
        )
        XCTAssertEqual(longest.count, 112)
        XCTAssertLessThanOrEqual(longest.count, 120)
        XCTAssertTrue(longest.hasPrefix("PayCross-"))
    }

    func testConcurrentRegistrationsNeverShowAMixOfTwoRegistrations() {
        let group = DispatchGroup()
        let stop = StopFlag()
        let deadline = Date().addingTimeInterval(20)
        for (name, version) in [("Alpha", "1"), ("Beta", "2")] {
            DispatchQueue.global().async(group: group) {
                while !stop.isSet && Date() < deadline {
                    ClientIdentity.register(name: name, version: version)
                }
            }
        }

        var seen = Set<String>()
        for _ in 0..<50_000 {
            seen.insert(ClientIdentity.current(platform: "iOS", version: "9.9.9"))
        }
        stop.set()

        XCTAssertEqual(group.wait(timeout: .now() + 20), .success)
        let allowed: Set<String> = [
            "PayCross-iOS/9.9.9",
            "PayCross-Alpha/1 PayCross-iOS/9.9.9",
            "PayCross-Beta/2 PayCross-iOS/9.9.9",
        ]
        XCTAssertTrue(seen.isSubset(of: allowed), "mixed agents: \(seen)")
    }
}
