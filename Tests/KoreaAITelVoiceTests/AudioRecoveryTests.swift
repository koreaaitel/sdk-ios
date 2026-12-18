import XCTest
@testable import KoreaAITelVoice

final class AudioRecoveryTests: XCTestCase {
    private func frame(_ tx: Int?, _ rx: Int?, input: Int? = nil, output: Int? = nil,
                       decoded: Int? = nil, connected: Bool = true) -> VoiceAudioStats {
        VoiceAudioStats(connected: connected, sent: tx, received: rx, captureMs: input,
                        receivedSamples: decoded, playoutSamples: output)
    }

    func testNoRecoveryFromSilenceOfRemoteOrUnsupportedCounters() {
        var recovery = AudioRecovery()
        for i in 0..<20 {
            let stats = i.isMultiple(of: 2) ? frame(i * 50, 0) : frame(nil, nil)
            XCTAssertNil(recovery.observe(stats, enabled: true, mayRestart: true, now: Double(i)))
        }
        for i in 20..<30 {
            XCTAssertNil(recovery.observe(frame(i * 50, 0, output: 0), enabled: true, mayRestart: true, now: Double(i)))
        }
    }

    func testCaptureStoppedAndRxGrowingDoesNotVerifyBeforeActualResume() {
        var recovery = AudioRecovery()
        let actions = (0..<6).compactMap { (i: Int) -> AudioRecovery.Action? in
            let sent: Int = i < 4 ? 0 : 50
            let input: Int = i < 4 ? 0 : 1000
            let stats = frame(sent, i * 50, input: input, output: i * 8000)
            return recovery.observe(stats, enabled: true, mayRestart: true, now: Double(i))
        }
        XCTAssertEqual(actions, [.attempt(.capture), .verified(.playout)])
    }

    func testInputCounterStopsBeforeFirstOutboundReportExists() {
        var recovery = AudioRecovery()
        let actions = (0..<6).compactMap { (i: Int) -> AudioRecovery.Action? in
            let sent: Int? = i < 3 ? nil : i * 50
            let input: Int = i < 3 ? 0 : i * 1000
            let stats = frame(sent, i * 50, input: input)
            return recovery.observe(stats, enabled: true, mayRestart: true, now: Double(i))
        }
        XCTAssertEqual(actions, [.attempt(.capture), .verified(.packets)])
    }

    func testPlayoutStallIsNotVerifiedByTransmitOrPacketCountersAlone() {
        for deviceSupported in [false, true] {
            var recovery = AudioRecovery()
            let actions = (0..<5).compactMap { (i: Int) -> AudioRecovery.Action? in
                let output = i < 4 ? 0 : 8000
                return recovery.observe(frame(i * 50, i * 50, input: i * 1000,
                                              output: deviceSupported ? output : nil,
                                              decoded: deviceSupported ? 8000 * i : output),
                                        enabled: true, mayRestart: true, now: Double(i))
            }
            XCTAssertEqual(actions, [.attempt(.playout), .verified(deviceSupported ? .playout : .packets)])
        }
    }

    func testBoundedRetriesEvenWhenRequestsReturnSuccessWithoutRTP() {
        var recovery = AudioRecovery()
        var ticks = [Int]()
        for i in 0..<25 {
            if let action = recovery.observe(frame(0, i * 50, input: i * 1000),
                                             enabled: true, mayRestart: true, now: Double(i)) {
                ticks.append(i)
                XCTAssertEqual(action, i < 11 ? .attempt(.transmit) : .exhausted(.transmit))
            }
        }
        XCTAssertEqual(ticks, [2, 5, 8, 11])
        XCTAssertEqual(recovery.attempts, 3)
        XCTAssertEqual(recovery.observe(frame(100, 1200, input: 25000),
                                        enabled: true, mayRestart: true, now: 25), .verified(.transmit))
        for i in 26...55 {
            XCTAssertNil(recovery.observe(frame(i * 50, i * 50), enabled: true, mayRestart: true, now: Double(i)))
        }
        XCTAssertEqual(recovery.attempts, 0)
    }

    func testCancelledInterruptedMutedAndDisconnectedWindowsDoNotCount() {
        var recovery = AudioRecovery()
        for i in 0..<12 {
            let stats = frame(0, 0, connected: i < 6)
            XCTAssertNil(recovery.observe(stats, enabled: false, mayRestart: i >= 6, now: Double(i)))
        }
        XCTAssertNil(recovery.observe(frame(0, 0), enabled: true, mayRestart: true, now: 12))
        XCTAssertNil(recovery.observe(frame(0, 0), enabled: true, mayRestart: true, now: 13))
        XCTAssertNil(recovery.observe(frame(0, 0), enabled: true, mayRestart: true, now: 25))
        XCTAssertNil(recovery.observe(frame(0, 0), enabled: true, mayRestart: true, now: 26))
    }

    func testDisabledAudioStillRecoversWhenStatisticsNeverRespond() {
        var recovery = AudioRecovery()
        let actions = (0..<15).compactMap { (i: Int) -> AudioRecovery.Action? in
            recovery.observe(nil, enabled: false, mayRestart: true, now: Double(i))
        }
        XCTAssertEqual(actions, [.attempt(.disabled), .attempt(.disabled), .attempt(.disabled), .exhausted(.disabled)])
        for i in 15..<20 {
            XCTAssertNil(recovery.observe(nil, enabled: true, mayRestart: true, now: Double(i)))
        }
        XCTAssertNil(recovery.observe(frame(0, 0), enabled: true, mayRestart: true, now: 20))
        XCTAssertEqual(recovery.observe(frame(50, 40), enabled: true, mayRestart: true, now: 21), .verified(.packets))
    }

    func testFailureDoesNotVerifySpontaneousResumeOrSkipRetryLimit() {
        var recovery = AudioRecovery()
        for i in 0..<3 {
            let result = recovery.observe(frame(0, i, input: 0), enabled: true, mayRestart: true, now: Double(i))
            XCTAssertEqual(result, i == 2 ? .attempt(.capture) : nil)
        }
        recovery.requestFailed()
        XCTAssertNil(recovery.observe(frame(40, 3, input: 1000), enabled: true, mayRestart: true, now: 3))
        var attempts = 0, exhausted = 0
        for i in 4..<25 {
            switch recovery.observe(frame(40, i, input: 1000), enabled: true, mayRestart: true, now: Double(i)) {
            case .attempt:
                recovery.requestFailed()
                attempts += 1
            case .exhausted: exhausted += 1
            case .verified: XCTFail("A rejected request must not be verified")
            case nil: break
            }
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(exhausted, 1)
    }

    func testSimultaneousInputAndOutputStallWaitsForBoth() {
        var recovery = AudioRecovery()
        let actions = (0...7).compactMap { (i: Int) -> AudioRecovery.Action? in
            let capture = max(0, i - 2)
            let decoded = max(0, i - 5) * 8000
            let stats = frame(capture * 50, i * 50, input: capture * 1000, decoded: decoded)
            return recovery.observe(stats, enabled: true, mayRestart: true, now: Double(i))
        }
        XCTAssertEqual(actions, [.attempt(.capture), .attempt(.playout), .verified(.packets)])
    }

    func testMissingOrResetCountersAfterAttemptAreNotEvidenceOfRecovery() {
        var recovery = AudioRecovery()
        let samples = [
            frame(150, 0, input: 3000, output: 12000),
            frame(150, 50, input: 3000, output: 12000),
            frame(150, 100, input: 3000, output: 12000),
            frame(200, 100),
            frame(250, 150, input: 200, output: 100),
            frame(300, 200, input: 100, output: 50),
            frame(350, 250, input: 1100, output: 8050),
        ]
        for (i, sample) in samples.enumerated() {
            let action = recovery.observe(sample, enabled: true, mayRestart: true, now: Double(i))
            switch i {
            case 2: XCTAssertEqual(action, .attempt(.capture))
            case 6: XCTAssertEqual(action, .verified(.playout))
            default: XCTAssertNil(action)
            }
        }
    }

    func testLosingDeviceCountersDoesNotUpgradeDecodedAudioToVerifiedPlayout() {
        var recovery = AudioRecovery()
        let outputs: [Int?] = [100, 100, 100, nil, nil, 0, 8000]
        for (i, output) in outputs.enumerated() {
            let stats = frame(i * 50, i * 50, input: i * 1000, output: output, decoded: i * 8000)
            let action = recovery.observe(stats, enabled: true, mayRestart: true, now: Double(i))
            switch i {
            case 2: XCTAssertEqual(action, .attempt(.playout))
            case 6: XCTAssertEqual(action, .verified(.playout))
            default: XCTAssertNil(action)
            }
        }
    }

    @MainActor
    func testLostRequestRetriesAndLateOrRepeatedCallbacksCannotReplaceFreshStats() async {
        let clock = SampleClock()
        let sampler = VoiceAudioSampler(now: { clock.seconds })
        let media = FakeMediaSession()
        let responses = SampleRequests()
        let old = frame(0, 0)
        let fresh = frame(50, 50)
        media.statsRequest = { callback in
            if responses.append(callback) >= 2 {
                responses.first?(old)
                responses.first?(old)
                callback(fresh)
            }
        }
        let expired = await sampler.read(media, timeoutNs: 50_000_000)
        XCTAssertNil(expired)
        clock.seconds = 1.99
        let blocked = await sampler.read(media, timeoutNs: 50_000_000)
        XCTAssertNil(blocked)
        XCTAssertEqual(responses.count, 1)
        clock.seconds = 2
        let retried = await sampler.read(media)
        XCTAssertEqual(retried, fresh)
        XCTAssertEqual(responses.count, 2)
    }

    @MainActor
    func testMissingCallbacksBackOffAndCannotQueueUnboundedNativeCalls() async {
        let clock = SampleClock()
        let sampler = VoiceAudioSampler(now: { clock.seconds })
        let media = FakeMediaSession()
        let responses = SampleRequests()
        media.statsRequest = { _ = responses.append($0) }
        for (now, expected) in [(0, 1), (1, 1), (2, 2), (5, 2), (6, 3), (30, 3), (3600, 3)] {
            clock.seconds = Double(now)
            let result = await sampler.read(media, timeoutNs: 50_000_000)
            XCTAssertNil(result)
            XCTAssertEqual(responses.count, expected)
        }
    }

    @MainActor
    func testSamplerCancelDoesNotWaitForCallback() async {
        let sampler = VoiceAudioSampler()
        let media = FakeMediaSession()
        let (stream, sink) = AsyncStream<Void>.makeStream()
        media.statsRequest = { _ in sink.yield(()) }
        let request = Task { await sampler.read(media, timeoutNs: 5_000_000_000) }
        var started = stream.makeAsyncIterator()
        _ = await started.next()
        sink.finish()
        request.cancel()
        let result = await request.value
        XCTAssertNil(result)
    }
}

@MainActor
private final class SampleClock {
    var seconds: TimeInterval = 0
}

private final class SampleRequests: @unchecked Sendable {
    typealias Response = @Sendable (VoiceAudioStats?) -> Void
    private let lock = NSLock()
    private var requests: [Response] = []

    var first: Response? {
        lock.lock()
        defer { lock.unlock() }
        return requests.first
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.count
    }

    func append(_ response: @escaping Response) -> Int {
        lock.lock()
        defer { lock.unlock() }
        requests.append(response)
        return requests.count
    }
}
