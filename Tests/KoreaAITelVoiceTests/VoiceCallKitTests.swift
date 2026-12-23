#if os(iOS)
import CallKit
import XCTest
@testable import KoreaAITelVoice

final class VoiceCallKitTests: XCTestCase {
    func testCancelBeforeReportCompletionPreservesOriginalReasonOnce() {
        let id = UUID()
        var delivery = PendingReports()
        delivery.beginReport(id)
        XCTAssertTrue(delivery.deferEndIfPending(id, reason: .answeredElsewhere))
        XCTAssertTrue(delivery.deferEndIfPending(id, reason: .remoteEnded))
        XCTAssertEqual(delivery.completeReport(id), .answeredElsewhere)
        XCTAssertNil(delivery.completeReport(id))
    }

    func testPendingReportDoesNotSwallowEndForAnotherCall() {
        let a = UUID(), b = UUID()
        var delivery = PendingReports()
        delivery.beginReport(a)
        delivery.beginReport(b)
        XCTAssertTrue(delivery.deferEndIfPending(a, reason: .remoteEnded))
        XCTAssertNil(delivery.completeReport(b))
        XCTAssertFalse(delivery.deferEndIfPending(b, reason: .unanswered))
        XCTAssertEqual(delivery.completeReport(a), .remoteEnded)
    }

    @MainActor
    func testInvalidPushStillReportsAndCompletesOnce() async {
        let kit = VoiceCallKit()
        var reports = 0
        var completions = 0
        kit.submitIncoming = { _, update, complete in
            reports += 1
            XCTAssertFalse(update.supportsGrouping)
            XCTAssertFalse(update.supportsHolding)
            complete(NSError(domain: "test", code: 1))
        }
        await withCheckedContinuation { done in
            kit.handleIncomingPush(nil, line: nil) {
                completions += 1
                done.resume()
            }
            XCTAssertEqual(reports, 1)
        }
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(kit.phase, .idle)
    }

    func testOnlyOneUnexpiredMatchingAction() throws {
        var request = OutgoingRequest()
        for value in ["", "000;ext=1", "000\n", "+1234567890123456"] {
            XCTAssertNil(request.reserve(value, until: 61, now: 1))
        }
        XCTAssertNil(request.reserve("000", until: 62, now: 1))
        let id = try XCTUnwrap(request.reserve("000", until: 61, now: 1))
        XCTAssertNil(request.reserve("000", until: 61, now: 1))
        XCTAssertFalse(request.consume(UUID(), destination: "000", now: 2))
        XCTAssertFalse(request.consume(id, destination: "000", now: 61))
        XCTAssertFalse(request.consume(id, destination: "000", now: 60))
    }

    @MainActor
    func testUnsolicitedChangedDeniedAndReplayedStartsDoNotConnect() async throws {
        let kit = VoiceCallKit()
        let (client, _, media, _) = makeClient()
        XCTAssertTrue(kit.attach(client))
        let until = Date.timeIntervalSinceReferenceDate + 30
        var starts = 0
        func action(_ id: UUID, _ number: String) -> CXStartCallAction {
            CXStartCallAction(call: id, handle: CXHandle(type: .phoneNumber, value: number))
        }
        kit.performStart(action(UUID(), "000"), microphone: true)
        for number in ["001", "000"] {
            let pending = try XCTUnwrap(kit.prepareStart(to: "000", deadline: until) { _ in starts += 1; return nil })
            XCTAssertFalse(kit.attach(nil))
            XCTAssertNil(kit.prepareStart(to: "000", deadline: until) { _ in nil })
            kit.performStart(action(pending.callUUID, number), microphone: number != "000")
            kit.performStart(pending, microphone: true)
            XCTAssertEqual(kit.phase, .idle)
        }
        XCTAssertEqual(starts, 0)
        let refused = try XCTUnwrap(kit.prepareStart(to: "000", deadline: until) { _ in starts += 1; return nil })
        kit.performStart(refused, microphone: true)
        kit.performStart(action(refused.callUUID, "000"), microphone: true)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(kit.phase, .idle)
        XCTAssertTrue(media.sessions.isEmpty)
        XCTAssertTrue(kit.attach(nil))
        XCTAssertNil(client.delegate)
    }

    @MainActor
    func testRefusedOneCallClientRestoresTheIncomingLine() async throws {
        let kit = VoiceCallKit()
        let (incoming, _, _, _) = makeClient()
        let (oneCall, _, media, _) = makeClient()
        kit.attach(incoming)
        XCTAssertFalse(kit.startCall(to: "01000000000", line: "07000000000", callID: UUID(),
                                     expiresAt: Date().addingTimeInterval(-1), client: oneCall))
        XCTAssertEqual(kit.phase, .idle)
        XCTAssertTrue(incoming.delegate === kit)
        XCTAssertNil(oneCall.delegate)
        XCTAssertTrue(media.sessions.isEmpty)
    }

    @MainActor
    func testLogoutWhenAOneCallSessionEndsIsNotUndone() async throws {
        for logsOut in [true, false] {
            let kit = VoiceCallKit()
            let (incoming, _, _, _) = makeClient()
            let (oneCall, _, _, _) = makeClient()
            kit.attach(incoming)
            kit.useForOneCall(oneCall)
            XCTAssertTrue(oneCall.delegate === kit)
            XCTAssertNil(incoming.delegate)
            var restoredBeforeIdle = false
            kit.onPhaseChange = { phase in
                guard phase == .idle else { return }
                restoredBeforeIdle = incoming.delegate === kit
                if logsOut { XCTAssertTrue(kit.attach(nil)) }
            }
            _ = try XCTUnwrap(kit.prepareStart(to: "000", deadline: Date.timeIntervalSinceReferenceDate + 30) { _ in nil })
            kit.end()
            XCTAssertTrue(restoredBeforeIdle)
            XCTAssertNil(oneCall.delegate)
            XCTAssertEqual(incoming.delegate === kit, !logsOut)
        }
    }

    @MainActor
    func testSystemActionsWithOfflineMedia() async throws {
        let kit = VoiceCallKit()
        let provider = CXProvider(configuration: CXProviderConfiguration())
        let (client, _, _, _) = makeClient()
        kit.attach(client)
        let session = FakeMediaSession()
        var phases: [VoiceCallKit.Phase] = []
        kit.onPhaseChange = { phases.append($0) }
        var active: Call?
        let until = Date.timeIntervalSinceReferenceDate + 30
        let pending = try XCTUnwrap(kit.prepareStart(to: "000", deadline: until) { id in
            active = Call(client: client, callID: id.uuidString, uuid: id, remote: "000",
                          line: nil, direction: .outgoing, media: session)
            return active
        })
        kit.performStart(pending, microphone: true)
        let call = try XCTUnwrap(active)
        var samples = 0
        kit.onAudioEvent = { _ in samples += 1 }
        let event = VoiceAudioEvent(kind: .sample, stats: nil, enabled: true, attempt: 0, reason: nil)
        kit.voiceClient(client, call: call, audioEvent: event)
        XCTAssertEqual(samples, 0)
        call.update(.connected)
        kit.voiceClient(client, call: call, audioEvent: event)
        XCTAssertEqual(samples, 1)
        kit.provider(provider, perform: CXSetMutedCallAction(call: UUID(), muted: true))
        XCTAssertFalse(session.muted)
        kit.provider(provider, perform: CXSetMutedCallAction(call: call.uuid, muted: true))
        XCTAssertTrue(session.muted)
        kit.provider(provider, perform: CXEndCallAction(call: call.uuid))
        kit.voiceClient(client, call: call, audioEvent: event)
        XCTAssertEqual(samples, 1)
        XCTAssertEqual(phases, [.connecting, .active, .idle])
        let next = try XCTUnwrap(kit.prepareStart(to: "000", deadline: until) { _ in
            XCTFail("late action"); return nil
        })
        kit.providerDidReset(provider)
        kit.performStart(next, microphone: true)
        XCTAssertEqual(kit.phase, .idle)
        let canceled = try XCTUnwrap(kit.prepareStart(to: "000", deadline: until) { _ in
            XCTFail("canceled action"); return nil
        })
        kit.end()
        kit.performStart(canceled, microphone: true)
        XCTAssertEqual(kit.phase, .idle)
    }
}
#endif
