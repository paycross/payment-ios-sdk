import XCTest

final class PrivacyManifestTests: XCTestCase {
    private struct Entry: Equatable {
        let type: String
        let linked: Bool
        let tracking: Bool
        let purposes: [String]
    }

    private let coreManifest = "Sources/PayCrossCore/Resources/PrivacyInfo.xcprivacy"
    private let sdkManifest = "Sources/PayCross/Resources/PrivacyInfo.xcprivacy"

    private func manifest(_ relativePath: String) throws -> (plist: [String: Any], entries: [Entry]) {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent(relativePath))
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            relativePath
        )
        let items = try XCTUnwrap(plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]], relativePath)
        let entries = try items.map { item in
            Entry(
                type: try XCTUnwrap(item["NSPrivacyCollectedDataType"] as? String, relativePath),
                linked: try XCTUnwrap(item["NSPrivacyCollectedDataTypeLinked"] as? Bool, relativePath),
                tracking: try XCTUnwrap(item["NSPrivacyCollectedDataTypeTracking"] as? Bool, relativePath),
                purposes: try XCTUnwrap(item["NSPrivacyCollectedDataTypePurposes"] as? [String], relativePath)
            )
        }
        return (plist, entries)
    }

    func testEachPrivacyManifestDeclaresTheDeviceAttributes() throws {
        for path in [coreManifest, sdkManifest] {
            let (plist, entries) = try manifest(path)
            XCTAssertEqual(try XCTUnwrap(plist["NSPrivacyTracking"] as? Bool, path), false, path)
            XCTAssertEqual(
                Set(entries.map(\.type)),
                [
                    "NSPrivacyCollectedDataTypePaymentInfo",
                    "NSPrivacyCollectedDataTypeName",
                    "NSPrivacyCollectedDataTypeEmailAddress",
                    "NSPrivacyCollectedDataTypePhoneNumber",
                    "NSPrivacyCollectedDataTypePhysicalAddress",
                    "NSPrivacyCollectedDataTypeOtherDataTypes",
                ],
                path
            )
            let other = try XCTUnwrap(
                entries.first { $0.type == "NSPrivacyCollectedDataTypeOtherDataTypes" },
                path
            )
            XCTAssertEqual(
                other,
                Entry(
                    type: "NSPrivacyCollectedDataTypeOtherDataTypes",
                    linked: true,
                    tracking: false,
                    purposes: ["NSPrivacyCollectedDataTypePurposeAppFunctionality"]
                ),
                path
            )
        }
    }

    func testTheTwoPrivacyManifestsDeclareTheSameCollectedData() throws {
        let core = try manifest(coreManifest).entries.sorted { $0.type < $1.type }
        let sdk = try manifest(sdkManifest).entries.sorted { $0.type < $1.type }
        XCTAssertEqual(core, sdk)
    }
}
