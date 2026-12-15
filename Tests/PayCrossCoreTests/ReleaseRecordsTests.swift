import XCTest
@testable import PayCrossCore

final class ReleaseRecordsTests: XCTestCase {
    private struct Missing: Error {}

    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func read(_ relativePath: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    private func propertyList(_ relativePath: String) throws -> [String: Any] {
        let data = try Data(contentsOf: root.appendingPathComponent(relativePath))
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return plist as? [String: Any] ?? [:]
    }

    private func section(_ markdown: String, _ heading: String) throws -> String {
        let lines = markdown.components(separatedBy: "\n")
        let starts = lines.indices.filter { lines[$0] == heading }
        guard starts.count == 1, let start = starts.first else {
            XCTFail("the markdown must have the heading \(heading) exactly once")
            throw Missing()
        }
        let body = lines[(start + 1)...].prefix { !$0.hasPrefix("## ") }.joined(separator: "\n")
        XCTAssertFalse(body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "the section \(heading) is blank")
        return body
    }

    private func captures(_ pattern: String, in text: String) throws -> [[String]] {
        let expression = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (1..<match.numberOfRanges).map { index in
                Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
            }
        }
    }

    func testTheVersionInTheConstantTheReadmeSnippetAndTheNewestHeadingIsOne() throws {
        let swift = try read("Sources/PayCross/PayCrossAPI.swift")
        let readme = try read("README.md")
        let changelog = try read("CHANGELOG.md")
        let constants = try captures(#"^[ \t]*public static let version = "(\d+\.\d+\.\d+)"[ \t]*$"#, in: swift)
        let snippets = try captures(#"\.upToNextMinor\(from: "(\d+\.\d+\.\d+)"\)"#, in: readme)
        let headings = try captures(#"^## \[(\d+\.\d+\.\d+)\]"#, in: changelog)
        XCTAssertEqual(constants.count, 1, "Sources/PayCross/PayCrossAPI.swift must hold one public static let version line")
        XCTAssertEqual(snippets.count, 1, "README.md must hold one .upToNextMinor(from:) snippet")
        let constant = constants.first?.first ?? ""
        XCTAssertEqual(snippets.first?.first ?? "", constant, "README.md's .upToNextMinor(from:) differs from Sources/PayCross/PayCrossAPI.swift")
        XCTAssertEqual(headings.first?.first ?? "", constant, "the newest version heading in CHANGELOG.md differs from Sources/PayCross/PayCrossAPI.swift")
    }

    func testThePrivacySectionNamesEveryKeyTheSubmitBodyCarries() throws {
        let readme = try read("README.md")
        let privacy = try section(readme, "## Privacy")
        let browserInfo = BrowserInfo(
            userAgent: "PayCross-iOS/0.9.0",
            screenWidth: 1170,
            screenHeight: 2532,
            timezoneOffset: 0,
            language: "en-GB",
            deviceType: "phone",
            deviceOS: "iOS 17.4",
            deviceModel: "iPhone16,1"
        )
        let fieldGroups = ["customer": ["name": "A Person"]]
        let newCard = SubmitCardRequest(
            session: "session.jwt.here",
            card: CardData.newCard(
                cardholderName: "A Person",
                pan: "0000000000000000",
                expireMonth: "01",
                expireYear: "2030",
                cvv: "000",
                save: true
            ),
            browserInfo: browserInfo,
            fieldGroups: fieldGroups
        )
        let savedCard = SubmitCardRequest(
            session: "session.jwt.here",
            card: CardData.savedCard(uuid: "card_1", cvv: "000"),
            browserInfo: browserInfo
        )
        let walletToken = try XCTUnwrap(
            WalletToken.applePay(data: .object(["k": .string("v")]), merchantIdentifier: "merchant.example.com")
        )
        let wallet = SubmitCardRequest(
            session: "session.jwt.here",
            walletToken: walletToken,
            browserInfo: browserInfo
        )
        var keys = Set<String>()
        for request in [newCard, savedCard, wallet] {
            let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any] ?? [:]
            keys.formUnion(body.keys)
            for name in ["card", "wallet_token", "browser_info"] {
                keys.formUnion((body[name] as? [String: Any] ?? [:]).keys)
            }
        }
        let expected: Set<String> = ["device_model", "saved_uuid", "merchant_identifier", "field_groups", "wallet_token"]
        XCTAssertTrue(expected.isSubset(of: keys), "the submit body lacks a key this test expects")
        XCTAssertFalse(keys.contains("ip_address"), "the submit body carries ip_address, which the Privacy section says is not sent")
        let missing = keys.sorted().filter { !privacy.contains("`\($0)`") }
        XCTAssertTrue(missing.isEmpty, "the Privacy section does not name these submit keys: \(missing.joined(separator: ", "))")
    }

    func testThePrivacyTablesAndNotesMatchBothPrivacyManifests() throws {
        let labels = [
            "NSPrivacyCollectedDataTypePaymentInfo": "Payment Info",
            "NSPrivacyCollectedDataTypeName": "Name",
            "NSPrivacyCollectedDataTypeEmailAddress": "Email Address",
            "NSPrivacyCollectedDataTypePhoneNumber": "Phone Number",
            "NSPrivacyCollectedDataTypePhysicalAddress": "Physical Address",
            "NSPrivacyCollectedDataTypeOtherDataTypes": "Other Data Types",
        ]
        let purposeLabels = ["NSPrivacyCollectedDataTypePurposeAppFunctionality": "App Functionality"]
        let readme = try read("README.md")
        let privacy = try section(readme, "## Privacy")
        let lines = privacy.components(separatedBy: "\n")
        let start = try XCTUnwrap(
            lines.firstIndex(where: { $0.hasPrefix("| Data type |") }),
            "the Privacy section has no Apple table"
        )
        let rows = lines[start...].prefix { $0.hasPrefix("|") }.dropFirst(2).map { row -> [String] in
            row.split(separator: "|", omittingEmptySubsequences: false).dropFirst().dropLast().map { $0.trimmingCharacters(in: .whitespaces) }
        }
        var expected: [String: [String]] = [:]
        for path in ["Sources/PayCross/Resources/PrivacyInfo.xcprivacy", "Sources/PayCrossCore/Resources/PrivacyInfo.xcprivacy"] {
            let plist = try propertyList(path)
            XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false, "NSPrivacyTracking is not false in \(path)")
            XCTAssertTrue((plist["NSPrivacyTrackingDomains"] as? [String] ?? []).isEmpty, "NSPrivacyTrackingDomains is not empty in \(path)")
            let items = plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]] ?? []
            for item in items {
                let type = item["NSPrivacyCollectedDataType"] as? String ?? ""
                guard let label = labels[type] else {
                    XCTFail("\(path) collects a type with no README label: \(type)")
                    continue
                }
                let purposes = item["NSPrivacyCollectedDataTypePurposes"] as? [String] ?? []
                for purpose in purposes where purposeLabels[purpose] == nil {
                    XCTFail("\(path) declares a purpose with no README label: \(purpose)")
                }
                let linked = item["NSPrivacyCollectedDataTypeLinked"] as? Bool ?? false
                let tracking = item["NSPrivacyCollectedDataTypeTracking"] as? Bool ?? false
                let row = [
                    linked ? "Yes" : "No",
                    tracking ? "Yes" : "No",
                    purposes.map { purposeLabels[$0] ?? $0 }.joined(separator: ", "),
                ]
                XCTAssertEqual(expected[label] ?? row, row, "\(path) differs from the other manifest for \(type)")
                expected[label] = row
            }
            let accessedTypes = plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]]
            XCTAssertNotNil(accessedTypes, "NSPrivacyAccessedAPITypes is missing from \(path)")
            if path.hasPrefix("Sources/PayCrossCore/") {
                XCTAssertFalse(accessedTypes?.isEmpty ?? true, "NSPrivacyAccessedAPITypes is empty in \(path)")
            }
            let accessed = accessedTypes ?? []
            for item in accessed {
                let type = item["NSPrivacyAccessedAPIType"] as? String ?? ""
                XCTAssertTrue(privacy.contains("`\(type)`"), "the Privacy section does not name an accessed API type from \(path)")
                for reason in item["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? [] {
                    XCTAssertTrue(privacy.contains("`\(reason)`"), "the Privacy section does not name a reason for an accessed API from \(path)")
                }
            }
        }
        XCTAssertEqual(Set(rows.map { $0.first ?? "" }), Set(expected.keys), "the Apple table's first column differs from the collected types of the two manifests")
        for row in rows {
            XCTAssertEqual(row.count, 5, "an Apple table row has the wrong number of cells")
            guard row.count == 5 else { continue }
            XCTAssertFalse(row[1].isEmpty, "the Apple table row for \(row[0]) has no description")
            XCTAssertEqual(Array(row[2...]), expected[row[0]] ?? [], "the Apple table row for \(row[0]) differs from the privacy manifests")
        }
    }

    func testTheApplePayTextMatchesTheCode() throws {
        let decoder = JSONDecoder()
        let appleOff = try decoder.decode(SessionData.self, from: Data(#"{"wallets":{"apple_pay":false}}"#.utf8))
        let googleOff = try decoder.decode(SessionData.self, from: Data(#"{"wallets":{"google_pay":false}}"#.utf8))
        let gb = try decoder.decode(SessionData.self, from: Data(#"{"merchant_country":"gb"}"#.utf8))
        XCTAssertFalse(
            WalletGate.offersApplePay(data: appleOff, merchantIdentifier: "merchant.example.com", deviceCanPay: true),
            "a session that sets wallets.apple_pay to false still offers Apple Pay"
        )
        XCTAssertTrue(
            WalletGate.offersApplePay(data: googleOff, merchantIdentifier: "merchant.example.com", deviceCanPay: true),
            "a session that sets only wallets.google_pay to false hides Apple Pay"
        )
        XCTAssertTrue(
            WalletGate.offersApplePay(data: nil, merchantIdentifier: "merchant.example.com", deviceCanPay: true),
            "a session with no data hides Apple Pay"
        )
        let claims = SessionClaims(
            sessionID: "sess_1",
            merchantID: "merchant-uuid",
            customerID: "customer-uuid",
            brandingID: nil,
            amount: Amount(minorUnits: 1234, currencyCode: "GBP"),
            expiresAt: nil
        )
        let defaultSpec = ApplePayRequestSpec.make(claims: claims, data: nil, merchantIdentifier: "merchant.example.com")
        let gbSpec = ApplePayRequestSpec.make(claims: claims, data: gb, merchantIdentifier: "merchant.example.com")
        XCTAssertEqual(defaultSpec.countryCode, "US", "a session with no data does not default the Apple Pay country to US")
        XCTAssertEqual(gbSpec.countryCode, "GB", "the Apple Pay country is not the session's merchant_country")
        XCTAssertEqual(Set(defaultSpec.supportedNetworks), Set(ApplePayNetwork.allCases), "the Apple Pay request does not list every network")
        let names: [ApplePayNetwork: String] = [
            .visa: "Visa",
            .mastercard: "Mastercard",
            .amex: "American Express",
            .discover: "Discover",
            .jcb: "JCB",
        ]
        let readme = try read("README.md")
        let applePay = try section(readme, "## Apple Pay")
        for network in ApplePayNetwork.allCases {
            guard let name = names[network] else {
                XCTFail("ApplePayNetwork \(network.rawValue) has no README name")
                continue
            }
            XCTAssertTrue(applePay.contains(name), "## Apple Pay does not name the network \(network.rawValue)")
        }
        for term in ["applePayMerchantIdentifier", "wallets.apple_pay", "merchant_country", "US", "wallet_token"] {
            XCTAssertTrue(applePay.contains("`\(term)`"), "## Apple Pay does not name \(term) in backticks")
        }
    }

    func testTheAccessibilitySectionClaimsADesignGoalNotACertification() throws {
        let readme = try read("README.md")
        let accessibility = try section(readme, "## Accessibility")
        XCTAssertTrue(accessibility.contains("designed to meet WCAG 2.1 level AA"), "## Accessibility does not state the design goal")
        XCTAssertTrue(accessibility.contains("Not covered:"), "## Accessibility does not name what is not covered")
        let lowered = accessibility.lowercased()
        for word in ["certified", "compliant", "conforms"] {
            XCTAssertFalse(lowered.contains(word), "## Accessibility uses a certification word")
        }
    }
}
