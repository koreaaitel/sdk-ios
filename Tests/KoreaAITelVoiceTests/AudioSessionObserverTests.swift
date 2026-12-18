#if os(iOS)
import XCTest
@preconcurrency import WebRTC
@testable import KoreaAITelVoice

private final class GateTransitions: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Bool] = []
    func append(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        items.append(value)
    }
    var values: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

final class AudioSessionObserverTests: XCTestCase {
    func testCreatingAnotherEngineDoesNotDisableAudioForAnExistingClient() throws {
        let session = RTCAudioSession.sharedInstance()
        guard !session.isActive else { throw XCTSkip("Requires an idle test process") }
        let first = WebRTCMediaEngine()
        XCTAssertTrue(session.useManualAudio)
        let original = session.isAudioEnabled
        defer { session.isAudioEnabled = original }
        // No PeerConnection or audio hardware. Only change WebRTC's manual gate.
        session.isAudioEnabled = true
        let second = WebRTCMediaEngine()
        XCTAssertTrue(first.isAudioEnabled)
        XCTAssertTrue(second.isAudioEnabled)
        XCTAssertFalse(session.isActive)
    }

    func testRecoveryCyclesAnAlreadyEnabledDeviceRatherThanJustSettingTrue() throws {
        let session = RTCAudioSession.sharedInstance()
        guard !session.isActive else { throw XCTSkip("Requires an idle test process") }
        let engine = WebRTCMediaEngine()
        let original = session.isAudioEnabled
        let category = session.session.category
        let mode = session.session.mode
        let options = session.categoryOptions
        defer {
            session.isAudioEnabled = original
            session.lockForConfiguration()
            defer { session.unlockForConfiguration() }
            try? session.setCategory(category, mode: mode, options: options)
        }
        engine.prepareAudioSession()
        session.isAudioEnabled = true
        let transitions = GateTransitions()
        let observer = VoiceAudioSessionObserver { event in
            if case .canPlay(let enabled) = event { transitions.append(enabled) }
        }
        defer { withExtendedLifetime(observer) {} }
        XCTAssertTrue(engine.recoverAudioSession())
        XCTAssertEqual(transitions.values, [false, true])
        XCTAssertFalse(session.isActive)
    }

    // These callbacks are optional in Objective-C. A spelling error silently loses telemetry.
    func testWebRTCDelegateSelectors() {
        let observer = VoiceAudioSessionObserver { _ in }
        for name in [
            "audioSessionDidBeginInterruption:",
            "audioSessionDidEndInterruption:shouldResumeSession:",
            "audioSessionDidChangeRoute:reason:previousRoute:",
            "audioSessionMediaServerTerminated:",
            "audioSessionMediaServerReset:",
            "audioSession:didChangeCanPlayOrRecord:",
            "audioSessionDidStartPlayOrRecord:",
            "audioSessionDidStopPlayOrRecord:",
            "audioSession:audioUnitStartFailedWithError:",
            "audioSession:failedToSetActive:error:"
        ] {
            XCTAssertTrue(observer.responds(to: NSSelectorFromString(name)), name)
        }
    }
}
#endif
