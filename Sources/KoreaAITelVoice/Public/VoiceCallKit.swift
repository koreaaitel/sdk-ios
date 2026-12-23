#if os(iOS)
import AVFAudio
@preconcurrency import CallKit
import Foundation

struct PendingReports {
    /// CANCEL can arrive before CallKit's asynchronous incoming report has completed.
    /// In that case wait for CallKit to know the UUID and send the original end reason once.
    private enum Report {
        case submitting
        case ended(CXCallEndedReason)
    }
    private var pending: [UUID: Report] = [:]

    mutating func beginReport(_ id: UUID) {
        pending[id] = .submitting
    }

    mutating func deferEndIfPending(_ id: UUID, reason: CXCallEndedReason) -> Bool {
        guard let report = pending[id] else { return false }
        if case .submitting = report { pending[id] = .ended(reason) }
        return true
    }

    mutating func completeReport(_ id: UUID) -> CXCallEndedReason? {
        guard case .ended(let reason) = pending.removeValue(forKey: id) else { return nil }
        return reason
    }
}

// Correlates a system action only. Authorization belongs to the server.
struct OutgoingRequest {
    private(set) var id: UUID?
    private var destination = ""
    private var issued: TimeInterval = 0
    private var deadline: TimeInterval = 0

    mutating func reserve(_ destination: String, id value: UUID = UUID(), until deadline: TimeInterval, now: TimeInterval) -> UUID? {
        guard id == nil, deadline > now, deadline - now <= 60,
              destination.range(of: #"^\+?[0-9]{3,15}\z"#, options: .regularExpression) != nil else { return nil }
        self.destination = destination
        issued = now
        self.deadline = deadline
        id = value
        return value
    }

    mutating func consume(_ uuid: UUID, destination: String, now: TimeInterval) -> Bool {
        guard id == uuid else { return false }
        id = nil
        return self.destination == destination && now >= issued && now < deadline
    }
}

/// 앱에서 한 인스턴스를 보관한다. 직접 CXProvider를 관리하는 경우 함께 사용하지 않는다.
@MainActor
public final class VoiceCallKit: NSObject, VoiceClientDelegate, @preconcurrency CXProviderDelegate {
    public enum Phase: Sendable { case idle, incoming, connecting, active }
    public private(set) var phase = Phase.idle {
        didSet { if phase != oldValue { onPhaseChange?(phase) } }
    }
    public var onPhaseChange: ((Phase) -> Void)?
    public var onRegistration: ((VoiceRegistrationState) -> Void)?
    /// 연결된 통화의 로컬 오디오 상태. 녹음이나 원시 음성 데이터는 포함하지 않는다.
    public var onAudioEvent: ((VoiceAudioEvent) -> Void)?
    public var onEvent: ((String) -> Void)?
    private func log(_ message: String) { onEvent?(message) }

    private let provider: CXProvider
    private let controller = CXCallController()
    private var delivery = PendingReports()
    private var client: VoiceClient?
    private var oneCallClient: VoiceClient?
    private var restoreClient: VoiceClient?
    private var invite: CallInvite?
    private var call: Call?
    private var startSession: ((UUID) -> Call?)?
    private var outgoing = OutgoingRequest()
    private var currentID: UUID? { call?.uuid ?? invite?.uuid ?? outgoing.id }

    public override init() {
        let config = CXProviderConfiguration()
        config.maximumCallsPerCallGroup = 1
        config.maximumCallGroups = 1
        config.includesCallsInRecents = false
        config.supportedHandleTypes = [.generic, .phoneNumber]
        provider = CXProvider(configuration: config)
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    /// 통화 중 교체하지 않는다. delegate는 이 객체가 담당한다.
    @discardableResult
    public func attach(_ next: VoiceClient?) -> Bool {
        guard phase == .idle else { return false }
        // 앱이 정한 회선이 우선이다. 발신이 끝난 뒤 되돌리려던 회선은 버린다(로그아웃 뒤 이전 회선이 붙지 않게).
        restoreClient = nil
        if let used = oneCallClient {
            oneCallClient = nil
            closeLater(used)
        }
        swap(to: next)
        return true
    }

    private func swap(to next: VoiceClient?) {
        if client?.delegate === self { client?.delegate = nil }
        client = next
        next?.delegate = self
    }

    /// PushKit 콜백에서 즉시 호출한다. 잘못된 푸시도 nil로 전달해 보고 후 종료한다.
    public func handleIncomingPush(_ payload: [AnyHashable: Any]?, line: String?, completion: @escaping () -> Void) {
        guard phase == .idle, let payload, let line, let push = VoicePushPayload(payload),
              push.line == line, !push.isExpired, let incoming = client?.handleIncomingPush(payload) else {
            report(nil, completion: completion)
            return
        }
        report(incoming, completion: completion)
    }

    public func voiceClient(_ client: VoiceClient, registrationStateDidChange state: VoiceRegistrationState) {
        if self.client === client { onRegistration?(state) }
    }

    public func voiceClient(_ client: VoiceClient, didReceive invite: CallInvite) {
        guard self.client === client, phase == .idle else {
            Task { await invite.reject() }
            return
        }
        log("SIP 초대 수신")
        report(invite, completion: {})
    }

    public func voiceClient(_ client: VoiceClient, inviteDidEnd invite: CallInvite, reason: VoiceCallEndReason) {
        if self.client === client { finish(invite.uuid, reason: reason) }
    }

    public func voiceClient(_ client: VoiceClient, call: Call, audioEvent event: VoiceAudioEvent) {
        guard self.client === client, phase == .active, self.call === call else { return }
        onAudioEvent?(event)
    }

    public func voiceClient(_ client: VoiceClient, callDidChange call: Call) {
        guard self.client === client, currentID == call.uuid else { return }
        switch call.state {
        case .connected:
            if call.direction == .outgoing, phase != .active {
                provider.reportOutgoingCall(with: call.uuid, connectedAt: call.connectedAt ?? Date())
            }
            guard phase != .active else { return }
            phase = .active
            log("통화 연결")
        case .ended(let reason): finish(call.uuid, reason: reason)
        default: break
        }
    }

    private func finish(_ id: UUID, reason: VoiceCallEndReason) {
        guard currentID == id else { return }
        let ended: CXCallEndedReason
        switch reason {
        case .answeredElsewhere: ended = .answeredElsewhere; log("다른 기기에서 응답")
        case .callerCancelled: ended = .remoteEnded; log("응답 전 종료")
        case .expired: ended = .unanswered; log("응답 시간 만료")
        case .remoteHangup: ended = .remoteEnded; log("상대방이 종료")
        default: ended = .failed; log("연결 종료")
        }
        if !delivery.deferEndIfPending(id, reason: ended) {
            provider.reportCall(with: id, endedAt: Date(), reason: ended)
        }
        reset()
    }

    private func reset() {
        call = nil
        invite = nil
        startSession = nil
        outgoing = OutgoingRequest()
        // 회선을 먼저 되돌린다. idle 알림을 받은 앱이 회선을 바꾸면 그 결정이 마지막이 된다.
        restoreAfterCall()
        phase = .idle
    }

    /// 서버가 허가한 통화 한 건을 시스템 통화 화면으로 건다. 착신용 클라이언트는 통화가 끝나면 되돌린다.
    ///
    /// - Parameters:
    ///   - client: 이 통화 전용 자격으로 만든 클라이언트. 다시 쓰지 않는다.
    ///   - line: 허가 응답의 회선 번호. 상대에게 보이는 번호는 서버가 정한다.
    ///   - callID: 허가 응답의 통화 ID. 다른 값을 쓰면 서버가 받지 않는다.
    /// - Returns: 다른 통화 중이거나 마이크 권한이 없거나 허가 시간이 지났으면 `false`.
    @discardableResult
    public func startCall(to destination: String, line: String, callID: UUID, expiresAt: Date,
                          client next: VoiceClient) -> Bool {
        guard phase == .idle, oneCallClient == nil else { return false }
        useForOneCall(next)
        let started = requestOutgoing(to: destination, id: callID, deadline: expiresAt.timeIntervalSinceReferenceDate) { id in
            next.connect(to: destination, callerID: line, uuid: id)
        }
        if !started, phase == .idle { restoreAfterCall() }
        return started
    }

    func useForOneCall(_ next: VoiceClient) {
        restoreClient = client
        oneCallClient = next
        swap(to: next)
    }

    private func restoreAfterCall() {
        guard let used = oneCallClient else { return }
        let previous = restoreClient
        oneCallClient = nil
        restoreClient = nil
        swap(to: previous)
        closeLater(used)
    }

    /// BYE 가 나갈 시간을 준 뒤 한 통화용 연결을 닫는다.
    private func closeLater(_ used: VoiceClient) {
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await used.disconnectIfIdle()
        }
    }

    // Deadline uses Date.timeIntervalSinceReferenceDate.
    func requestOutgoing(to destination: String, id: UUID = UUID(), deadline: TimeInterval,
                         start: @escaping (UUID) -> Call?) -> Bool {
        guard hasMicrophone, let action = prepareStart(to: destination, id: id, deadline: deadline, start: start) else { return false }
        let id = action.callUUID
        guard outgoing.id == id else { return false }
        controller.request(CXTransaction(action: action)) { [weak self] error in
            if error != nil { Task { @MainActor in self?.failPending(id) } }
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, min(60, deadline - Date.timeIntervalSinceReferenceDate)) * 1_000_000_000))
            self?.failPending(id)
        }
        return true
    }

    func prepareStart(to destination: String, id: UUID = UUID(), deadline: TimeInterval,
                      start: @escaping (UUID) -> Call?) -> CXStartCallAction? {
        let now = Date.timeIntervalSinceReferenceDate
        guard phase == .idle, client != nil,
              let id = outgoing.reserve(destination, id: id, until: deadline, now: now) else { return nil }
        startSession = start
        let action = CXStartCallAction(call: id, handle: CXHandle(type: .phoneNumber, value: destination))
        phase = .connecting
        return action
    }

    private func failPending(_ id: UUID) {
        guard outgoing.id == id else { return }
        finish(id, reason: .expired)
    }

    public func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        performStart(action, microphone: hasMicrophone)
    }

    func performStart(_ action: CXStartCallAction, microphone: Bool) {
        let id = action.callUUID
        guard outgoing.id == id else { action.fail(); return }
        guard action.handle.type == .phoneNumber, !action.isVideo, microphone,
              let client, let startSession,
              outgoing.consume(id, destination: action.handle.value, now: Date.timeIntervalSinceReferenceDate)
        else { reset(); action.fail(); return }
        self.startSession = nil
        client.prepareAudioSession()
        guard let session = startSession(id) else { reset(); action.fail(); return }
        guard session.uuid == id, session.direction == .outgoing, session.remote == action.handle.value,
              session.state == .connecting else {
            reset()
            action.fail()
            Task { await session.hangup() }
            return
        }
        call = session
        provider.reportOutgoingCall(with: id, startedConnectingAt: Date())
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        if let start = action as? CXStartCallAction { failPending(start.callUUID) }
    }

    public func answer() {
        if phase == .incoming, let currentID { request(CXAnswerCallAction(call: currentID)) }
    }

    public func end() {
        if let id = outgoing.id {
            reset()
            provider.reportCall(with: id, endedAt: Date(), reason: .remoteEnded)
        } else if let currentID { request(CXEndCallAction(call: currentID)) }
    }

    public func setMuted(_ muted: Bool) {
        if let call { request(CXSetMutedCallAction(call: call.uuid, muted: muted)) }
    }

    /// 통화 중 키패드 입력(DTMF). 0-9, *, # 을 보낸다.
    public func sendDigits(_ digits: String) {
        guard phase == .active, digits.range(of: #"^[0-9*#]+\z"#, options: .regularExpression) != nil else { return }
        call?.sendDigits(digits)
    }

    private func request(_ action: CXAction) {
        controller.request(CXTransaction(action: action)) { error in
            if error != nil { Task { @MainActor in self.log("시스템 통화 요청 실패") } }
        }
    }

    @MainActor private final class PushCompletion {
        let finish: () -> Void
        init(_ finish: @escaping () -> Void) { self.finish = finish }
    }

    typealias IncomingReport = (UUID, CXCallUpdate, @escaping @Sendable (Error?) -> Void) -> Void
    lazy var submitIncoming: IncomingReport = { [provider] id, update, completion in
        provider.reportNewIncomingCall(with: id, update: update, completion: completion)
    }

    private func report(_ incoming: CallInvite?, completion: @escaping () -> Void) {
        let callback = PushCompletion(completion)
        let id = incoming?.uuid ?? UUID()
        delivery.beginReport(id)
        if let incoming { invite = incoming; phase = .incoming }
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: "070 착신")
        update.supportsHolding = false
        update.supportsDTMF = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        submitIncoming(id, update) { error in
            Task { @MainActor in
                let delayedEnd = self.delivery.completeReport(id)
                callback.finish()
                if let delayedEnd {
                    if error == nil { self.provider.reportCall(with: id, endedAt: nil, reason: delayedEnd) }
                    return
                }
                guard let incoming else {
                    if error == nil { self.provider.reportCall(with: id, endedAt: nil, reason: .unanswered) }
                    self.log("유효하지 않은 착신 종료")
                    return
                }
                guard self.currentID == id else {
                    if error == nil { self.provider.reportCall(with: id, endedAt: nil, reason: .remoteEnded) }
                    return
                }
                if error != nil {
                    self.reset()
                    self.log("시스템 수신 화면 표시 실패")
                    await incoming.reject()
                } else if incoming.isExpired {
                    self.finish(id, reason: .expired)
                    await incoming.reject()
                } else { self.log("CallKit 수신 보고 완료") }
            }
        }
    }

    public func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard let invite, invite.uuid == action.callUUID, phase == .incoming else {
            action.fail()
            return
        }
        guard !invite.isExpired, hasMicrophone, let client else {
            action.fail()
            finish(invite.uuid, reason: .failed(.notRegistered))
            Task { await invite.reject() }
            return
        }
        phase = .connecting
        log("수락 · 음성 연결 준비")
        client.prepareAudioSession()
        action.fulfill()
        Task {
            do {
                let connected = try await invite.accept()
                guard self.invite === invite else { await connected.hangup(); return }
                call = connected
                self.invite = nil
            } catch {
                finish(invite.uuid, reason: .failed(.notRegistered))
                await invite.reject()
            }
        }
    }

    public func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard currentID == action.callUUID else { action.fail(); return }
        log(phase == .incoming ? "수신 거절" : "통화 종료")
        endLocally()
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard let call, call.uuid == action.callUUID else { action.fail(); return }
        call.setMuted(action.isMuted)
        action.fulfill()
    }

    private var hasMicrophone: Bool {
        if #available(iOS 17, *) { return AVAudioApplication.shared.recordPermission == .granted }
        return AVAudioSession.sharedInstance().recordPermission == .granted
    }

    public func providerDidReset(_ provider: CXProvider) {
        endLocally()
        client?.audioSessionDidDeactivate()
    }

    private func endLocally() {
        let pending = invite
        let active = call
        active?.stopAudioRecovery()
        // 바로 다시 걸면 마이크가 켜진다. 종료 신호를 주고받는 동안 이 통화로 소리가 새지 않게 먼저 닫는다.
        active?.closeMedia()
        reset()
        Task { await pending?.reject(); await active?.hangup() }
    }

    public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        client?.audioSessionDidActivate()
        log("통화 오디오 활성화")
    }

    public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        client?.audioSessionDidDeactivate()
        log("통화 오디오 종료")
    }
}
#endif
