#if os(iOS)
import XCTest
import UIKit
@testable import PayCross
@testable import PayCrossCore

@MainActor
final class DeviceFieldsTests: XCTestCase {

    private var originalUserAgentProvider: UserAgentProvider!

    override func setUp() {
        super.setUp()
        originalUserAgentProvider = DeviceInfo.userAgentProvider
        DeviceInfo.userAgentProvider = { "Mozilla/5.0 (iPhone) StubAgent/1.0" }
    }

    override func tearDown() async throws {
        DeviceInfo.userAgentProvider = originalUserAgentProvider
        try await super.tearDown()
    }

    func testTheBrowserInfoCarriesTheDeviceTheSheetRunsOn() async throws {
        let info = await DeviceInfo.browserInfo()

        XCTAssertEqual(info.deviceOS, "iOS " + UIDevice.current.systemVersion)

        let simulatorModel = try XCTUnwrap(ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"])
        XCTAssertEqual(info.deviceModel, simulatorModel)
        let model = try XCTUnwrap(info.deviceModel)
        XCTAssertLessThanOrEqual(model.unicodeScalars.count, 64)

        XCTAssertEqual(info.deviceType, DeviceInfo.deviceType(for: UIDevice.current.userInterfaceIdiom))
        XCTAssertNotNil(info.deviceType)

        let data = try JSONEncoder().encode(info)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let expectedKeys: Set<String> = [
            "user_agent", "screen_width", "screen_height", "color_depth", "timezone_offset",
            "language", "accept_header", "java_enabled", "javascript_enabled",
            "device_type", "device_os", "device_model",
        ]
        XCTAssertEqual(Set(json.keys), expectedKeys)
    }

    func testTheIdiomDecidesTheDeviceType() {
        XCTAssertEqual(DeviceInfo.deviceType(for: .phone), "phone")
        XCTAssertEqual(DeviceInfo.deviceType(for: .pad), "tablet")
        let others: [UIUserInterfaceIdiom] = [.tv, .carPlay, .mac, .unspecified]
        for idiom in others {
            XCTAssertNil(DeviceInfo.deviceType(for: idiom), "idiom \(idiom.rawValue)")
        }
    }
}
#endif
