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
