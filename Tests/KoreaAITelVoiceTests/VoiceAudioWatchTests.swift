import XCTest
@testable import KoreaAITelVoice

private final class WatchEngine: VoiceMediaEngine, @unchecked Sendable {
    var requests = 0
    var accept = true
    func makeSession(iceServers: [VoiceIceServer]) -> VoiceMediaSession { FakeMediaSession() }
    func recoverAudioSession() -> Bool {
        requests += 1
        return accept
    }
}

@MainActor
private final class WatchEvents: VoiceClientDelegate {
    var events: [VoiceAudioEvent] = []
    var onEvent: ((Call, VoiceAudioEvent) -> Void)?
    func voiceClient(_ client: VoiceClient, call: Call, audioEvent event: VoiceAudioEvent) {
        events.append(event)
        onEvent?(call, event)
    }
}

@MainActor
final class VoiceAudioWatchTests: XCTestCase {
    private func incoming(_ client: VoiceClient, media: FakeMediaSession) -> Call {
        let id = UUID()
        return Call(client: client, callID: id.uuidString, uuid: id, remote: nil, line: nil,
                    direction: .incoming, media: media)
    }

    private nonisolated static func frame(tx: Int, rx: Int) -> VoiceAudioStats {
        VoiceAudioStats(connected: true, sent: tx, received: rx, captureMs: tx * 20,
                        receivedSamples: rx * 160, playoutSamples: nil)
    }

    func testActivationOverridesLostInterruptionEndButInterruptionEndCannotOverrideDeactivation() {
        let state = VoiceAudioLifecycle(observeInterruptions: false)
        state.activate()
        state.setInterrupted(true)
        XCTAssertFalse(state.permitsRestart)
        state.activate()
        XCTAssertTrue(state.permitsRestart)
        state.deactivate()
        state.setInterrupted(false)
        XCTAssertFalse(state.permitsRestart)
        state.setInterrupted(true)
        state.prepare()
        XCTAssertFalse(state.permitsRestart)
        state.activate()
        XCTAssertTrue(state.permitsRestart)
    }

    func testOptedOutSecondLineStillPreventsRestartOfSharedDevice() {
        let first = VoiceClient(credential: testCredential, instanceID: UUID())
        let second = VoiceClient(credential: testCredential, instanceID: UUID())
        second.automaticAudioRecoveryEnabled = false
        let a = incoming(first, media: FakeMediaSession())
        let b = incoming(second, media: FakeMediaSession())
        a.update(.connected)
        XCTAssertTrue(VoiceAudioWatch.exclusivelyOwnsAudio(a))
        b.update(.connected)
        XCTAssertFalse(VoiceAudioWatch.exclusivelyOwnsAudio(a))
        a.stopAudioRecovery()
        XCTAssertFalse(VoiceAudioWatch.exclusivelyOwnsAudio(b))
        b.ended(.localHangup)
        XCTAssertTrue(VoiceAudioWatch.exclusivelyOwnsAudio(a))
        a.ended(.localHangup)
        XCTAssertFalse(VoiceAudioWatch.exclusivelyOwnsAudio(a))
    }

    #if os(iOS)
    func testBuiltInWatchStartsExactlyOnceWithoutHostPollingAndStopsAtHangup() async {
        let client = VoiceClient(credential: testCredential, instanceID: UUID())
        XCTAssertTrue(client.automaticAudioRecoveryEnabled)
        let events = WatchEvents()
        client.delegate = events
        let media = FakeMediaSession()
        media.statsRequest = { $0(Self.frame(tx: 100, rx: 100)) }
        let call = incoming(client, media: media)
        call.update(.connecting)
        XCTAssertTrue(events.events.isEmpty)
        call.update(.connected)
        call.update(.connected)
        for _ in 0..<100 where events.events.count < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        call.ended(.localHangup)
        XCTAssertEqual(events.events.map(\.kind), [.watchStarted, .sample])
        XCTAssertEqual(events.events.last?.stats?.sent, 100)
        client.automaticAudioRecoveryEnabled = false
        let second = incoming(client, media: FakeMediaSession())
        second.update(.connected)
        await Task.yield()
        XCTAssertEqual(events.events.count, 2)
        second.ended(.localHangup)
    }
    #endif

    func testConnectedCallRecoversWithoutPollingFromTheHost() async {
        let engine = WatchEngine()
        let client = VoiceClient(credential: testCredential, instanceID: UUID(), media: engine)
        client.automaticAudioRecoveryEnabled = true
        let events = WatchEvents()
        client.delegate = events
        let media = FakeMediaSession()
        media.statsRequest = { $0(Self.frame(tx: 0, rx: 0)) }
        events.onEvent = { _, event in
            if event.kind == .attempt {
                media.statsRequest = { $0(Self.frame(tx: 50, rx: 50)) }
            }
        }
        let call = incoming(client, media: media)
        call.update(.connected)
        defer { call.ended(.localHangup) }
        for _ in 0..<140 {
            if events.events.last?.kind == .verified { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(engine.requests, 1)
        XCTAssertEqual(events.events.filter { $0.kind != .sample }.map(\.kind),
                       [.watchStarted, .attempt, .verified])
        XCTAssertEqual(events.events.last?.reason, "tx_rx")
    }

    func testConnectedCallDrivesActualRecoveryAndEmitsProgressOnlyAfterMediaResumes() async {
        let engine = WatchEngine()
        let client = VoiceClient(credential: testCredential, instanceID: UUID(), media: engine)
        let events = WatchEvents()
        client.delegate = events
        let media = FakeMediaSession()
        let call = incoming(client, media: media)
        XCTAssertFalse(client.automaticAudioRecoveryEnabled)
        call.update(.connected)
        client.automaticAudioRecoveryEnabled = true
        let watch = VoiceAudioWatch(call: call, client: client, engine: engine)
        for i in 0...4 {
            let tx = i == 4 ? 50 : 0
            media.statsRequest = { $0(Self.frame(tx: tx, rx: i * 50)) }
            await watch.tick(at: Double(i))
        }
        XCTAssertEqual(engine.requests, 1)
        XCTAssertEqual(events.events.filter { $0.kind == .attempt }.map(\.reason), ["capture_stall"])
        XCTAssertEqual(events.events.filter { $0.kind == .verified }.map(\.reason), ["tx_rx"])
        call.ended(.localHangup)
        let stillRunning = await watch.tick(at: 5)
        XCTAssertFalse(stillRunning)
    }

    func testMuteInAttemptCallbackDoesNotRestartOrReportFalseSuccess() async {
        let engine = WatchEngine()
        let client = VoiceClient(credential: testCredential, instanceID: UUID(), media: engine)
        let events = WatchEvents()
        client.delegate = events
        let media = FakeMediaSession()
        let call = incoming(client, media: media)
        call.update(.connected)
        client.automaticAudioRecoveryEnabled = true
        let watch = VoiceAudioWatch(call: call, client: client, engine: engine)
        events.onEvent = { call, event in
            if event.kind == .attempt { call.setMuted(true) }
        }
        for i in 0...4 {
            if i == 3 { call.setMuted(false) }
            media.statsRequest = { $0(Self.frame(tx: i < 3 ? 0 : i * 50, rx: i * 50)) }
            await watch.tick(at: Double(i))
        }
        XCTAssertTrue(events.events.contains { $0.kind == .attempt })
        XCTAssertEqual(engine.requests, 0)
        XCTAssertFalse(events.events.contains { $0.kind == .verified })
        call.ended(.localHangup)
    }

    func testDelegateEndingCallFromSamplePreventsRestart() async {
        let engine = WatchEngine()
        let client = VoiceClient(credential: testCredential, instanceID: UUID(), media: engine)
        let events = WatchEvents()
        client.delegate = events
        let media = FakeMediaSession()
        let call = incoming(client, media: media)
        call.update(.connected)
        client.automaticAudioRecoveryEnabled = true
        let watch = VoiceAudioWatch(call: call, client: client, engine: engine)
        events.onEvent = { call, event in
            if event.stats?.received == 100 { call.ended(.localHangup) }
        }
        for i in 0...4 {
            media.statsRequest = { $0(Self.frame(tx: 0, rx: i * 50)) }
            await watch.tick(at: Double(i))
        }
        XCTAssertEqual(engine.requests, 0)
        XCTAssertEqual(events.events.count, 3)
    }
}
