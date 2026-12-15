import XCTest
@testable import PayCrossCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private actor StubTransport: HTTPTransport {
    struct Reply {
        var status: Int = 200
        var body: Data = Data("{}".utf8)
    }

    private var replies: [Reply]
    private(set) var sent: [URLRequest] = []

    init(replies: [Reply]) {
        self.replies = replies
    }

    init(status: Int = 200, json: String = "{}") {
        self.replies = [Reply(status: status, body: Data(json.utf8))]
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        sent.append(request)
        let reply = replies.isEmpty ? Reply() : replies.removeFirst()
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: reply.status,
            httpVersion: nil,
            headerFields: nil
        )!
        return (reply.body, response)
    }
}

final class APIClientTests: XCTestCase {

    private let baseURL = URL(string: "https://checkout.test-pay-cross.com/api")!

    override func setUp() {
        super.setUp()
        ClientIdentity.reset()
    }

    override func tearDown() {
        ClientIdentity.reset()
        super.tearDown()
    }

    private func makeClient(_ transport: HTTPTransport) -> PayCrossAPIClient {
        PayCrossAPIClient(baseURL: baseURL, transport: transport, userAgent: "PayCross-iOS/test")
    }

    func testStatusRequestShape() async throws {
        let transport = StubTransport(json: #"{"transaction_id":"t1","status":"success"}"#)
        let response = try await makeClient(transport).status(transactionID: "t1")

        XCTAssertEqual(response.transactionID, "t1")
        let request = await transport.sent[0]
        XCTAssertEqual(request.url?.absoluteString, "https://checkout.test-pay-cross.com/api/status/t1")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "PayCross-iOS/test")
    }

    func testEveryCallCarriesTheUserAgentAndKeepsItsOwnHeaders() async throws {
        let transport = StubTransport(replies: [
            .init(body: Data(#"{"session_id":"s1","status":"open"}"#.utf8)),
            .init(body: Data(#"{"success":true,"transaction_id":"t1"}"#.utf8)),
            .init(body: Data(#"{"transaction_id":"t1","status":"success"}"#.utf8)),
            .init(status: 204, body: Data()),
        ])
        let client = makeClient(transport)
        let body = SubmitCardRequest(
            session: "jwt",
            card: .newCard(
                cardholderName: "A PERSON",
                pan: "4111111111111111",
                expireMonth: "12",
                expireYear: "2030",
                cvv: "123"
            ),
            browserInfo: sampleBrowserInfo
        )

        _ = try await client.session(id: "s1", sessionToken: "jwt-here")
        _ = try await client.submitCard(body, idempotencyKey: "key-1")
        _ = try await client.status(transactionID: "t1")
        try await client.deleteSavedCard(uuid: "u1", sessionToken: "jwt-here")

        let sent = await transport.sent
        XCTAssertEqual(sent.count, 4)
        let suffixes = ["/session/s1", "/submit-card", "/status/t1", "/saved-cards/u1"]
        for (request, suffix) in zip(sent, suffixes) {
            XCTAssertTrue(
                request.url?.absoluteString.hasSuffix(suffix) == true,
                "unexpected URL \(String(describing: request.url))"
            )
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "PayCross-iOS/test")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        }
        XCTAssertEqual(sent[0].value(forHTTPHeaderField: "Authorization"), "Bearer jwt-here")
        XCTAssertEqual(sent[3].value(forHTTPHeaderField: "Authorization"), "Bearer jwt-here")
        XCTAssertEqual(sent[1].value(forHTTPHeaderField: "Idempotency-Key"), "key-1")
    }

    func testARegistrationMadeAfterTheClientWasBuiltShowsOnItsNextRequest() async throws {
        let reply = StubTransport.Reply(body: Data(#"{"transaction_id":"t1","status":"success"}"#.utf8))
        let transport = StubTransport(replies: Array(repeating: reply, count: 5))
        let client = PayCrossAPIClient(
            baseURL: baseURL,
            transport: transport,
            userAgentProvider: { ClientIdentity.current(platform: "iOS", version: "9.9.9") }
        )

        _ = try await client.status(transactionID: "t1")
        ClientIdentity.register(name: "Flutter", version: "0.9.0")
        _ = try await client.status(transactionID: "t1")
        ClientIdentity.register(name: "Flutter", version: "0.9.1")
        _ = try await client.status(transactionID: "t1")
        ClientIdentity.register(name: "Bad Name", version: "1")
        _ = try await client.status(transactionID: "t1")
        ClientIdentity.reset()
        _ = try await client.status(transactionID: "t1")

        let agents = await transport.sent.map { $0.value(forHTTPHeaderField: "User-Agent") ?? "" }
        XCTAssertEqual(agents, [
            "PayCross-iOS/9.9.9",
            "PayCross-Flutter/0.9.0 PayCross-iOS/9.9.9",
            "PayCross-Flutter/0.9.1 PayCross-iOS/9.9.9",
            "PayCross-Flutter/0.9.1 PayCross-iOS/9.9.9",
            "PayCross-iOS/9.9.9",
        ])
    }

    func testRequestsBypassURLCache() async throws {
        let transport = StubTransport(replies: [
            .init(body: Data(#"{"transaction_id":"t1","status":"success"}"#.utf8)),
            .init(body: Data(#"{"session_id":"s1","status":"open"}"#.utf8)),
            .init(body: Data(#"{"success":true,"transaction_id":"t1"}"#.utf8)),
        ])
        let client = makeClient(transport)

        _ = try await client.status(transactionID: "t1")
        _ = try await client.session(id: "s1", sessionToken: "jwt-here")
        _ = try await client.submitCard(
            SubmitCardRequest(
                session: "jwt",
                card: .newCard(
                    cardholderName: "A PERSON",
                    pan: "4111111111111111",
                    expireMonth: "12",
                    expireYear: "2030",
                    cvv: "123"
                ),
                browserInfo: sampleBrowserInfo
            ),
            idempotencyKey: "key-1"
        )

        let sent = await transport.sent
        XCTAssertEqual(sent.count, 3)
        for request in sent {
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        }
    }

    func testSessionRequestCarriesBearerToken() async throws {
        let transport = StubTransport(json: #"{"session_id":"s1","status":"open"}"#)
        _ = try await makeClient(transport).session(id: "s1", sessionToken: "jwt-here")

        let request = await transport.sent[0]
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer jwt-here")
    }

    func testSubmitCardSendsIdempotencyKeyAndJSONBody() async throws {
        let transport = StubTransport(json: #"{"success":true,"transaction_id":"t1"}"#)
        let body = SubmitCardRequest(
            session: "jwt",
            card: .newCard(
                cardholderName: "A PERSON",
                pan: "4111111111111111",
                expireMonth: "12",
                expireYear: "2030",
                cvv: "123"
            ),
            browserInfo: sampleBrowserInfo
        )

        let response = try await makeClient(transport).submitCard(body, idempotencyKey: "key-1")
        XCTAssertEqual(response.transactionID, "t1")

        let request = await transport.sent[0]
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), "key-1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")

        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any]
        )
        XCTAssertEqual(json["payment_method"] as? String, "card")
        let card = try XCTUnwrap(json["card"] as? [String: Any])
        XCTAssertEqual(card["pan"] as? String, "4111111111111111")
        XCTAssertEqual(card["expire_month"] as? String, "12")
        XCTAssertNotNil(json["browser_info"])
    }

    func testUnauthorizedBecomesSessionExpired() async {
        let transport = StubTransport(status: 401)
        do {
            _ = try await makeClient(transport).status(transactionID: "t1")
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? PayCrossError, .sessionExpired)
        }
    }

    func testNon2xxSurfacesStatusAndBody() async {
        let transport = StubTransport(status: 400, json: #"{"error":"bad"}"#)
        do {
            _ = try await makeClient(transport).status(transactionID: "t1")
            XCTFail("expected a throw")
        } catch let error as PayCrossError {
            guard case .http(let status, let body) = error else { return XCTFail("wrong case") }
            XCTAssertEqual(status, 400)
            XCTAssertEqual(body, #"{"error":"bad"}"#)
        } catch {
            XCTFail("wrong error type")
        }
    }

    func testOnlyConflictsAreRetryableRejections() {
        XCTAssertTrue(PayCrossError.http(status: 409, body: nil).isRetryableRejection)
        XCTAssertFalse(PayCrossError.http(status: 400, body: nil).isRetryableRejection)
        XCTAssertFalse(PayCrossError.transport("timed out").isRetryableRejection)
        XCTAssertFalse(PayCrossError.sessionExpired.isRetryableRejection)
    }

    func testMalformedBodyBecomesDecodingError() async {
        let transport = StubTransport(json: "not json at all")
        do {
            _ = try await makeClient(transport).status(transactionID: "t1")
            XCTFail("expected a throw")
        } catch let error as PayCrossError {
            guard case .decoding = error else { return XCTFail("wrong case: \(error)") }
        } catch {
            XCTFail("wrong error type")
        }
    }

    func testPathSegmentsArePercentEncoded() async throws {
        let transport = StubTransport(json: #"{"transaction_id":"t","status":"success"}"#)
        _ = try? await makeClient(transport).status(transactionID: "../session/secret")

        let sent = await transport.sent
        let path = try XCTUnwrap(sent.first?.url?.absoluteString)
        XCTAssertFalse(path.contains("/api/session/secret"), "path traversal: \(path)")
    }

    // MARK: - Removing a saved card

    func testDeleteSavedCardRequestShape() async throws {
        let transport = StubTransport(status: 204, json: "")
        try await makeClient(transport).deleteSavedCard(uuid: "card_1", sessionToken: "jwt-here")

        let request = await transport.sent[0]
        XCTAssertEqual(
            request.url?.absoluteString,
            "https://checkout.test-pay-cross.com/api/saved-cards/card_1"
        )
        XCTAssertEqual(request.httpMethod, "DELETE")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer jwt-here")
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
    }

    func testDeleteSavedCardTreats204AsSuccess() async throws {
        let transport = StubTransport(replies: [
            .init(status: 204, body: Data()),
            .init(status: 204, body: Data())
        ])
        let client = makeClient(transport)

        try await client.deleteSavedCard(uuid: "card_1", sessionToken: "jwt")
        try await client.deleteSavedCard(uuid: "card_1", sessionToken: "jwt")

        let sent = await transport.sent
        XCTAssertEqual(sent.count, 2)
    }

    func testDeleteSavedCardTreats404AsNotFound() async {
        let transport = StubTransport(status: 404, json: #"{"error":"not found"}"#)
        do {
            try await makeClient(transport).deleteSavedCard(uuid: "card_1", sessionToken: "jwt")
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? PayCrossError, .notFound)
        }
    }

    func testDeleteSavedCardTreats401AsSessionExpired() async {
        let transport = StubTransport(status: 401)
        do {
            try await makeClient(transport).deleteSavedCard(uuid: "card_1", sessionToken: "jwt")
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? PayCrossError, .sessionExpired)
        }
    }

    func testDeleteSavedCardSurfacesOtherFailures() async {
        let transport = StubTransport(status: 500, json: #"{"error":"boom"}"#)
        do {
            try await makeClient(transport).deleteSavedCard(uuid: "card_1", sessionToken: "jwt")
            XCTFail("expected a throw")
        } catch let error as PayCrossError {
            guard case .http(let status, _) = error else { return XCTFail("wrong case: \(error)") }
            XCTAssertEqual(status, 500)
        } catch {
            XCTFail("wrong error type")
        }
    }

    func testA404OnAPollIsStillAnHTTPFailure() async {
        let transport = StubTransport(status: 404, json: #"{"error":"not found"}"#)
        do {
            _ = try await makeClient(transport).status(transactionID: "t1")
            XCTFail("expected a throw")
        } catch let error as PayCrossError {
            guard case .http(let status, _) = error else { return XCTFail("wrong case: \(error)") }
            XCTAssertEqual(status, 404)
        } catch {
            XCTFail("wrong error type")
        }
    }

    // MARK: - browser_info

    func testTimezoneOffsetIsMinutesWestOfUTC() {
        let berlinSummer = TimeZone(identifier: "Europe/Berlin")!
        let july = Date(timeIntervalSince1970: 1_720_000_000)
        XCTAssertEqual(
            BrowserInfo.timezoneOffsetMinutes(timeZone: berlinSummer, at: july),
            -120
        )

        let newYork = TimeZone(identifier: "America/New_York")!
        XCTAssertEqual(
            BrowserInfo.timezoneOffsetMinutes(timeZone: newYork, at: july),
            240
        )

        XCTAssertEqual(
            BrowserInfo.timezoneOffsetMinutes(timeZone: TimeZone(identifier: "UTC")!, at: july),
            0
        )
    }

    func testBrowserInfoEncodesSnakeCase() throws {
        let data = try JSONEncoder().encode(sampleBrowserInfo)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["user_agent", "language", "accept_header"] {
            let value = json[key] as? String
            XCTAssertNotNil(value, "\(key) missing")
            XCTAssertFalse(
                (value ?? "").trimmingCharacters(in: .whitespaces).isEmpty,
                "\(key) is blank; the backend rejects it"
            )
        }
        XCTAssertNotNil(json["screen_width"])
        XCTAssertNotNil(json["timezone_offset"])
        XCTAssertEqual(json["java_enabled"] as? Bool, false)
        XCTAssertEqual(json["javascript_enabled"] as? Bool, true)
        XCTAssertEqual(json["color_depth"] as? Int, 24)
    }

    func testBrowserInfoOmitsIPAddressKeyWhenNil() throws {
        let info = BrowserInfo(
            userAgent: "test-agent", screenWidth: 390, screenHeight: 844,
            timezoneOffset: -120, language: "en-GB"
        )
        XCTAssertNil(info.ipAddress)

        let data = try JSONEncoder().encode(info)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertFalse(json.keys.contains("ip_address"), "ip_address must be absent, not null")
    }

    func testTheSubmitBodyCarriesTheDeviceFieldsOnlyWhenKnown() async throws {
        let base = [
            "user_agent", "screen_width", "screen_height", "color_depth", "timezone_offset",
            "language", "accept_header", "java_enabled", "javascript_enabled",
        ]
        let plain = BrowserInfo(
            userAgent: "test-agent", screenWidth: 390, screenHeight: 844,
            timezoneOffset: -120, language: "en-GB"
        )
        let full = BrowserInfo(
            userAgent: "test-agent", screenWidth: 390, screenHeight: 844,
            timezoneOffset: -120, language: "en-GB",
            deviceType: "phone", deviceOS: "iOS 17.4", deviceModel: "iPhone16,1"
        )
        let osOnly = BrowserInfo(
            userAgent: "test-agent", screenWidth: 390, screenHeight: 844,
            timezoneOffset: -120, language: "en-GB", deviceOS: "iOS 17.4"
        )
        let cases: [(name: String, info: BrowserInfo, device: [String: String])] = [
            ("no device value", plain, [:]),
            ("all three", full, ["device_type": "phone", "device_os": "iOS 17.4", "device_model": "iPhone16,1"]),
            ("OS only", osOnly, ["device_os": "iOS 17.4"]),
        ]

        for (name, info, device) in cases {
            let transport = StubTransport(json: #"{"success":true,"transaction_id":"t1"}"#)
            let body = SubmitCardRequest(
                session: "jwt",
                card: .newCard(
                    cardholderName: "A PERSON",
                    pan: "4111111111111111",
                    expireMonth: "12",
                    expireYear: "2030",
                    cvv: "123"
                ),
                browserInfo: info
            )
            _ = try await makeClient(transport).submitCard(body, idempotencyKey: "key-1")

            let request = await transport.sent[0]
            let json = try XCTUnwrap(
                JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any]
            )
            let browser = try XCTUnwrap(json["browser_info"] as? [String: Any], name)
            XCTAssertEqual(Set(browser.keys), Set(base).union(device.keys), name)
            for (key, value) in device {
                XCTAssertEqual(browser[key] as? String, value, "\(name): \(key)")
            }
        }
    }

    func testBrowserInfoEncodesIPAddressWhenPresent() throws {
        let info = BrowserInfo(
            userAgent: "test-agent", ipAddress: "192.0.2.1", screenWidth: 390,
            screenHeight: 844, timezoneOffset: -120, language: "en-GB"
        )

        let data = try JSONEncoder().encode(info)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["ip_address"] as? String, "192.0.2.1")
    }

    // MARK: - Redaction

    func testCardDataDescriptionRedactsPANAndCVV() {
        let card = CardData.newCard(
            cardholderName: "A PERSON",
            pan: "4111111111111111",
            expireMonth: "12",
            expireYear: "2030",
            cvv: "987"
        )
        let rendered = "\(card)"
        XCTAssertFalse(rendered.contains("4111111111111111"))
        XCTAssertFalse(rendered.contains("987"))
        XCTAssertTrue(rendered.contains("1111"), "last four is fine and useful")

        let request = SubmitCardRequest(session: "jwt", card: card, browserInfo: sampleBrowserInfo)
        XCTAssertFalse("\(request)".contains("4111111111111111"))
    }

    private var sampleBrowserInfo: BrowserInfo {
        BrowserInfo(
            userAgent: "test-agent",
            ipAddress: "192.0.2.1",
            screenWidth: 390,
            screenHeight: 844,
            timezoneOffset: -120,
            language: "en-GB"
        )
    }
}
