import XCTest
@testable import KoreaAITelVoice

final class AudioStallDetectorTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_000)

    func testSendingIsNotStalled() {
        var d = AudioStallDetector(window: 2)
        for i in 0..<10 { XCTAssertFalse(d.sample(sent: i * 50, at: t0 + Double(i))) }
    }

    /// 연결 직후부터 보낸 패킷 수가 0에 머무는 경우.
    func testNeverSendingStallsAfterWindow() {
        var d = AudioStallDetector(window: 2)
        XCTAssertFalse(d.sample(sent: 0, at: t0))
        XCTAssertFalse(d.sample(sent: 0, at: t0 + 1))
        XCTAssertTrue(d.sample(sent: 0, at: t0 + 2))
    }

    /// 통화 중 멈춤(늦은 끄기 신호): 늘다가 멈춘 지 window 가 지나면.
    func testStopsMidCall() {
        var d = AudioStallDetector(window: 2)
        XCTAssertFalse(d.sample(sent: 50, at: t0))
        XCTAssertFalse(d.sample(sent: 100, at: t0 + 1))
        XCTAssertFalse(d.sample(sent: 100, at: t0 + 2))
        XCTAssertTrue(d.sample(sent: 100, at: t0 + 3))
    }

    func testUnknownCountIsIgnored() {
        var d = AudioStallDetector(window: 2)
        XCTAssertFalse(d.sample(sent: nil, at: t0))
        XCTAssertFalse(d.sample(sent: nil, at: t0 + 5))
    }

    func testRestartWaitsAnotherWindow() {
        var d = AudioStallDetector(window: 2)
        _ = d.sample(sent: 0, at: t0)
        XCTAssertTrue(d.sample(sent: 0, at: t0 + 2))
        d.restart(at: t0 + 2)
        XCTAssertFalse(d.sample(sent: 0, at: t0 + 3))
        XCTAssertTrue(d.sample(sent: 0, at: t0 + 4))
        // 되살아나면 다시 정상.
        XCTAssertFalse(d.sample(sent: 30, at: t0 + 5))
    }
}
