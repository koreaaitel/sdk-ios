import Foundation
import XCTest

final class DeviceImportTests: XCTestCase {
    private let fixture = """
    {
        "number": "+8270\(String(repeating: "0", count: 8))",
        "sip": {
            "aor": "device@sip.example.invalid",
            "username": "device",
            "password": "fixture-only",
            "realm": "sip.example.invalid",
            "wsUrl": "wss://sip.example.invalid:5063"
        },
        "push": { "provider": "apns", "param": "A1B2C3D4E5.com.example.demo.voip" }
    }
    """

    private var issued: String {
        fixture.replacingOccurrences(of: "wss://sip.example.invalid:5063", with: "wss://sip.koreaaitel.com:5063")
            .replacingOccurrences(of: "sip.example.invalid", with: "test-account.sip.koreaaitel.com")
    }

    func testPublicEndpointAndAccountRealmAreDistinct() throws {
        let result = try DeviceStore.validate(Data(issued.utf8), bundleID: "com.example.demo")
        let credential = result.credential()
        XCTAssertEqual(credential.webSocketURL.absoluteString, "wss://sip.koreaaitel.com:5063")
        XCTAssertEqual(credential.realm, "test-account.sip.koreaaitel.com")
        XCTAssertEqual(credential.addressOfRecord, "device@test-account.sip.koreaaitel.com")
    }

    func testImportRejectsMismatchedAoRAndUntrustedHosts() {
        for (source, replacement) in [
            ("device@test-account.", "device@other."),
            ("wss://sip.", "wss://other."),
            ("wss://sip.", "wss://test-account.sip."),
            (":5063", ":443"),
            (":5063", ":5063?next=example.invalid"),
            ("wss://", "ws://")
        ] {
            let modified = issued.replacingOccurrences(of: source, with: replacement)
            XCTAssertThrowsError(try DeviceStore.validate(Data(modified.utf8), bundleID: "com.example.demo"))
        }
    }

    func testPublicEndpointRejectsInvalidAccountRealmsEvenWhenAoRMatches() {
        for realm in ["sip.koreaaitel.com", "nested.account.sip.koreaaitel.com", "account.sip.koreaaitel.com.invalid",
                      "account.sip.example.invalid", "-account.sip.koreaaitel.com", "account-.sip.koreaaitel.com",
                      String(repeating: "a", count: 64) + ".sip.koreaaitel.com"] {
            let modified = issued.replacingOccurrences(of: "test-account.sip.koreaaitel.com", with: realm)
            XCTAssertThrowsError(try DeviceStore.validate(Data(modified.utf8), bundleID: "com.example.demo"), realm)
        }
    }

    func testValidatedImportUsesOnlyApprovedEndpoint() throws {
        let data = Data(fixture.utf8)
        XCTAssertThrowsError(try DeviceStore.validate(data, bundleID: "com.example.demo"))
        let device = try DeviceStore.validate(data, bundleID: "com.example.demo", endpoint: "wss://sip.example.invalid:5063")
        XCTAssertEqual(device.credential().webSocketURL.host, "sip.example.invalid")
    }

    func testDifferentBundleOrExtraSecretsAreRejected() {
        XCTAssertThrowsError(try DeviceStore.validate(Data(fixture.utf8), bundleID: "com.example.other",
                                                      endpoint: "wss://sip.example.invalid:5063"))
        let extra = fixture.replacingOccurrences(of: "\"number\":", with: "\"apiKey\":\"fixture-only\", \"number\":")
        XCTAssertThrowsError(try DeviceStore.validate(Data(extra.utf8), bundleID: "com.example.demo",
                                                      endpoint: "wss://sip.example.invalid:5063"))
    }
}
