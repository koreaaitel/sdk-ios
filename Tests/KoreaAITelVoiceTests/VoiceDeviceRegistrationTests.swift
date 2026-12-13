import XCTest
import KoreaAITelVoice

final class VoiceDeviceRegistrationTests: XCTestCase {
    private let response = """
    {
      "number": "+12025550102",
      "sip": {
        "aor": "mrd_example@example.com",
        "username": "mrd_example",
        "password": "test-device-secret",
        "realm": "example.com",
        "wsUrl": "wss://sip.example.com:5063"
      },
      "push": {
        "provider": "apns",
        "param": "TEAM123456.com.example.calls.voip"
      }
    }
    """

    func testBuildsCredentialAndBindingFromDeviceResponse() throws {
        let device = try JSONDecoder().decode(VoiceDeviceRegistration.self, from: Data(response.utf8))
        XCTAssertEqual(device.number, "+12025550102")
        XCTAssertTrue(device.credential().iceServers.isEmpty)
        let servers = [VoiceIceServer(urls: ["stun:stun.example.com"])]
        let credential = device.credential(iceServers: servers)
        XCTAssertEqual(credential.iceServers, servers)
        XCTAssertEqual(credential.addressOfRecord, "mrd_example@example.com")
        XCTAssertEqual(credential.webSocketURL.absoluteString, "wss://sip.example.com:5063")
        XCTAssertEqual(credential.password, "test-device-secret")
        let binding = try device.pushBinding(voipToken: Data(repeating: 0x0a, count: 32))
        XCTAssertEqual(binding.provider, .apns)
        XCTAssertEqual(binding.param, "TEAM123456.com.example.calls.voip")
        XCTAssertEqual(binding.token, String(repeating: "0a", count: 32))
        XCTAssertThrowsError(try device.pushBinding(voipToken: Data()))
        XCTAssertFalse(String(reflecting: device).contains(credential.password))
        XCTAssertFalse(String(reflecting: credential).contains(credential.password))
        XCTAssertFalse(String(reflecting: binding).contains(binding.token))
    }

    func testRejectsMismatchedOrIncompleteDeviceCredentials() {
        for (field, replacement) in [
            ("+12025550102", "2025550102"),
            ("mrd_example@", "other@"),
            ("test-device-secret", ""),
            ("wss://", "ws://"),
            ("wss://", "wss://user@"),
            ("apns", "fcm"),
            (".voip", ""),
            (".voip", ".voip;pn-prid=other"),
        ] {
            let invalid = response.replacingOccurrences(of: field, with: replacement)
            XCTAssertThrowsError(try JSONDecoder().decode(VoiceDeviceRegistration.self, from: Data(invalid.utf8)), field)
        }
    }
}
