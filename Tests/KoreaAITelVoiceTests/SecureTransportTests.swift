import XCTest
@testable import KoreaAITelVoice

final class SecureTransportTests: XCTestCase {
    func testRequiresWSSWithoutEmbeddedCredentials() throws {
        for raw in ["ws://sip.example.invalid", "https://sip.example.invalid", "wss://name@sip.example.invalid",
                    "wss://name:password@sip.example.invalid", "wss://sip.example.invalid#fragment"] {
            XCTAssertFalse(WebSocketTransport.isSecureEndpoint(try XCTUnwrap(URL(string: raw))))
        }
        XCTAssertTrue(WebSocketTransport.isSecureEndpoint(try XCTUnwrap(URL(string: "wss://sip.example.invalid:5063"))))
    }

    func testTurnCredentialIsRedacted() {
        let server = VoiceIceServer(urls: ["turn:relay.example.invalid"], username: "test", credential: "fixture-only")
        XCTAssertFalse(String(reflecting: server).contains("fixture-only"))
    }
}
