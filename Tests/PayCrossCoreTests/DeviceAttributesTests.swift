import XCTest
@testable import PayCrossCore

final class DeviceAttributesTests: XCTestCase {

    func testOSIsIOSPlusTheSystemVersion() {
        let cases: [(input: String, expected: String)] = [
            ("17.4", "iOS 17.4"),
            ("16.0", "iOS 16.0"),
            (" 17.4.1 ", "iOS 17.4.1"),
            ("26.4.1", "iOS 26.4.1"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(DeviceAttributes.os(systemVersion: input), expected, "systemVersion \(input)")
        }
    }

    func testABlankOrUnknownValueIsLeftOut() {
        let versions: [String?] = [nil, "", "   ", "\n", "unknown", "UNKNOWN"]
        for version in versions {
            XCTAssertNil(DeviceAttributes.os(systemVersion: version), "os of \(String(describing: version))")
        }

        let models: [(machine: String?, simulator: String?)] = [
            (nil, nil), ("", ""), ("unknown", nil), ("Unknown", "unknown"), ("\t", nil),
        ]
        for (machine, simulator) in models {
            XCTAssertNil(
                DeviceAttributes.model(machine: machine, simulatorModel: simulator),
                "model of \(String(describing: machine)), \(String(describing: simulator))"
            )
        }
    }

    func testTheSimulatorModelBeatsTheMachineName() {
        let cases: [(machine: String, simulator: String?, expected: String)] = [
            ("arm64", "iPhone16,1", "iPhone16,1"),
            ("iPhone16,1", nil, "iPhone16,1"),
            ("x86_64", "", "x86_64"),
            ("arm64", "unknown", "arm64"),
            (" iPhone14,5 ", nil, "iPhone14,5"),
        ]
        for (machine, simulator, expected) in cases {
            XCTAssertEqual(
                DeviceAttributes.model(machine: machine, simulatorModel: simulator),
                expected,
                "machine \(machine), simulator \(String(describing: simulator))"
            )
        }
    }

    func testControlFormatAndSeparatorCharactersBecomeSpaces() {
        XCTAssertEqual(DeviceAttributes.os(systemVersion: "17\t4"), "iOS 17 4")
        XCTAssertEqual(DeviceAttributes.os(systemVersion: "17.4\n"), "iOS 17.4")
        XCTAssertEqual(DeviceAttributes.model(machine: "iPhone\u{0}16,1", simulatorModel: nil), "iPhone 16,1")
        XCTAssertEqual(DeviceAttributes.model(machine: "iPhone\u{202E}16,1", simulatorModel: nil), "iPhone 16,1")
        XCTAssertEqual(DeviceAttributes.model(machine: "iPhone\u{2028}16,1", simulatorModel: nil), "iPhone 16,1")
        XCTAssertEqual(DeviceAttributes.model(machine: "iPhone\u{2029}16,1", simulatorModel: nil), "iPhone 16,1")
        XCTAssertEqual(DeviceAttributes.model(machine: nil, simulatorModel: "\u{200D}iPad14,3"), "iPad14,3")
    }

    func testAValueIsCutAtSixtyFourCharacters() {
        let sixtyFour = String(repeating: "a", count: 64)
        XCTAssertEqual(DeviceAttributes.model(machine: sixtyFour, simulatorModel: nil), sixtyFour)
        XCTAssertEqual(
            DeviceAttributes.model(machine: String(repeating: "a", count: 65), simulatorModel: nil),
            sixtyFour
        )
        XCTAssertEqual(
            DeviceAttributes.os(systemVersion: String(repeating: "x", count: 100)),
            "iOS " + String(repeating: "x", count: 60)
        )
        XCTAssertEqual(
            DeviceAttributes.model(machine: String(repeating: "a", count: 63) + " b", simulatorModel: nil),
            String(repeating: "a", count: 63)
        )
        let emoji = DeviceAttributes.model(machine: String(repeating: "\u{1F600}", count: 70), simulatorModel: nil)
        XCTAssertEqual(emoji, String(repeating: "\u{1F600}", count: 64))
        XCTAssertEqual(emoji?.unicodeScalars.count, 64)
    }
}
