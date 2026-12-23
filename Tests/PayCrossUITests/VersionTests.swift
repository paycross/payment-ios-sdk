#if os(iOS)
import XCTest
@testable @_spi(PayCrossWrapper) import PayCross
@testable import PayCrossCore

@MainActor
final class VersionTests: XCTestCase {

    override func setUp() {
        super.setUp()
        ClientIdentity.reset()
    }

    override func tearDown() {
        ClientIdentity.reset()
        super.tearDown()
    }

    func testTheHeaderOnTheWireCarriesTheShippedVersion() async throws {
        let transport = StubTransport(json: #"{"session_id":"sess_1","status":"open"}"#)
        let model = PaymentSheetModel(
            sessionToken: "header.payload.signature",
            claims: SessionClaims(
                sessionID: "sess_1", merchantID: "m1", customerID: "c1", brandingID: nil,
                amount: Amount(minorUnits: 2599, currencyCode: "EUR"), expiresAt: nil
            ),
            configuration: Configuration(
                environment: .sandbox, testCardPrefill: nil, applePayMerchantIdentifier: nil
            ),
            transport: transport,
            ledger: PaymentLedger()
        )

        await model.load()

        let sent = await transport.sent
        let request = try XCTUnwrap(sent.first, "the session was never fetched")
        let agent = try XCTUnwrap(request.value(forHTTPHeaderField: "User-Agent"))
        XCTAssertEqual(agent, "PayCross-iOS/\(PayCrossAPI.version)")
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._+/ -".unicodeScalars)
        XCTAssertTrue(agent.unicodeScalars.allSatisfy { allowed.contains($0) }, agent)
    }

    func testTheShippedVersionFitsTheVersionGrammar() {
        XCTAssertTrue(ClientIdentity.isValidVersion(PayCrossAPI.version), PayCrossAPI.version)
    }

    func testTheFallbackUserAgentCarriesTheShippedVersion() throws {
        XCTAssertTrue(
            DeviceInfo.defaultUserAgent.hasSuffix("(KHTML, like Gecko) PayCross-iOS/\(PayCrossAPI.version)"),
            "the fallback agent ends with the platform token: \(DeviceInfo.defaultUserAgent)"
        )
        XCTAssertFalse(DeviceInfo.defaultUserAgent.contains("PayCrossSDK"))
    }

    func testAWrapperRegisteredThroughTheSPIShowsOnTheSheetsRequest() async throws {
        PayCrossAPI.registerWrapper(name: "Flutter", version: "0.9.0")
        PayCrossAPI.configure(environment: .sandbox)
        PayCrossAPI.configure(environment: .sandbox)
        PayCrossAPI.registerWrapper(name: "bad name!", version: "1")
        let transport = StubTransport(json: #"{"session_id":"sess_1","status":"open"}"#)
        let model = PaymentSheetModel(
            sessionToken: "header.payload.signature",
            claims: SessionClaims(
                sessionID: "sess_1", merchantID: "m1", customerID: "c1", brandingID: nil,
                amount: Amount(minorUnits: 2599, currencyCode: "EUR"), expiresAt: nil
            ),
            configuration: Configuration(
                environment: .sandbox, testCardPrefill: nil, applePayMerchantIdentifier: nil
            ),
            transport: transport,
            ledger: PaymentLedger()
        )

        await model.load()

        let sent = await transport.sent
        let request = try XCTUnwrap(sent.first, "the session was never fetched")
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "User-Agent"),
            "PayCross-Flutter/0.9.0 PayCross-iOS/\(PayCrossAPI.version)"
        )
    }
}
#endif
