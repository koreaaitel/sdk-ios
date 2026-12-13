#if os(iOS) && targetEnvironment(simulator)
@preconcurrency import WebRTC
import XCTest
@testable import KoreaAITelVoice

/// 실제 libwebrtc 두 세션을 맞붙여 SDP 모양과 DTLS·ICE 성립을 본다(시뮬레이터 루프백).
final class WebRTCMediaTests: XCTestCase {
    /// 받기 전 소리: 183 의 SDP 를 pranswer 로 먼저 걸면 그때부터 미디어가 이어지고, 2xx answer 로 확정해도 그대로다.
    func testProvisionalAnswerConnectsBeforeFinalAnswer() async throws {
        RTCInitializeSSL()
        let a = try ToneDevice(440).makeSession()
        let b = try ToneDevice(440).makeSession()
        defer { a.close(); b.close() }
        let offer = try await a.createOffer()
        let answer = try await b.createAnswer(offer: offer)
        try await a.setRemoteProvisionalAnswer(answer)
        let deadline = Date().addingTimeInterval(10)
        var state = await a.mediaStats().connection
        while state != .connected, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
            state = await a.mediaStats().connection
        }
        XCTAssertEqual(state, .connected, "pranswer 만으로 ICE·DTLS 가 성립해야 받기 전 소리가 들린다")
        try await a.setRemoteAnswer(answer)
        let after = await a.mediaStats().connection
        XCTAssertEqual(after, .connected, "같은 SDP 로 확정해도 연결이 유지된다")
    }

    func testOfferAnswerShapeAndLoopbackConnects() async throws {
        RTCInitializeSSL()
        let a = try ToneDevice(440).makeSession()
        let b = try ToneDevice(440).makeSession()
        defer { a.close(); b.close() }

        let offer = try await a.createOffer()
        // 미디어 서버가 WSS 단말에 기대하는 모양: DTLS-SRTP · ICE · rtcp-mux, 후보가 SDP 안에(트리클 없음).
        XCTAssertTrue(offer.contains("m=audio "), offer)
        XCTAssertTrue(offer.contains("UDP/TLS/RTP/SAVPF"))
        XCTAssertTrue(offer.contains("a=fingerprint:sha-256 "))
        XCTAssertTrue(offer.contains("a=setup:actpass"))
        XCTAssertTrue(offer.contains("a=rtcp-mux"))
        XCTAssertTrue(offer.contains("a=candidate:"), "SIP 에는 trickle 이 없어 후보가 offer 에 들어 있어야 한다")
        XCTAssertTrue(offer.contains("PCMU/8000") && offer.contains("opus/48000"))

        let answer = try await b.createAnswer(offer: offer)
        XCTAssertTrue(answer.contains("a=setup:active") || answer.contains("a=setup:passive"))
        XCTAssertTrue(answer.contains("a=candidate:"))
        try await a.setRemoteAnswer(answer)

        let deadline = Date().addingTimeInterval(10)
        var state = await a.mediaStats().connection
        while state != .connected, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
            state = await a.mediaStats().connection
        }
        XCTAssertEqual(state, .connected, "루프백에서 ICE·DTLS 가 성립해야 한다")

        a.setMuted(true)
        a.sendDigits("12#")
    }

    func testSendDigitsIgnoresInvalidCharacters() async throws {
        RTCInitializeSSL()
        let s = try ToneDevice(440).makeSession()
        defer { s.close() }
        s.sendDigits("x!") // 연결 전·허용되지 않은 문자 — 아무 일도 없어야 한다(크래시 없음)
    }
}

#endif
