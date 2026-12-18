import Foundation

@MainActor
public protocol VoiceClientDelegate: AnyObject {
    func voiceClient(_ client: VoiceClient, registrationStateDidChange state: VoiceRegistrationState)
    /// 푸시 없이 온 착신(앱이 연결돼 있을 때). 푸시로 온 착신은 `handleIncomingPush` 가 돌려준 초대에 이어진다.
    func voiceClient(_ client: VoiceClient, didReceive invite: CallInvite)
    /// 받기 전에 끝난 착신. CallKit 에 `reportCall(with:endedAt:reason:)` 로 알린다.
    func voiceClient(_ client: VoiceClient, inviteDidEnd invite: CallInvite, reason: VoiceCallEndReason)
    func voiceClient(_ client: VoiceClient, callDidChange call: Call)
    /// Local observation only. A restart request is distinct from verified media progress.
    func voiceClient(_ client: VoiceClient, call: Call, audioEvent event: VoiceAudioEvent)
}

public extension VoiceClientDelegate {
    func voiceClient(_ client: VoiceClient, registrationStateDidChange state: VoiceRegistrationState) {}
    func voiceClient(_ client: VoiceClient, didReceive invite: CallInvite) {}
    func voiceClient(_ client: VoiceClient, inviteDidEnd invite: CallInvite, reason: VoiceCallEndReason) {}
    func voiceClient(_ client: VoiceClient, callDidChange call: Call) {}
    func voiceClient(_ client: VoiceClient, call: Call, audioEvent event: VoiceAudioEvent) {}
}

/// 한국AI통신 음성 SDK 의 시작점. 설치 하나에 하나를 둔다.
///
/// 착신(RFC 8599):
/// 1. `register(push:)` — 받기를 켤 때·앱을 열 때·토큰이 바뀔 때.
/// 2. 푸시를 받으면 `handleIncomingPush(_:)` 를 **바로** 부르고, 돌려받은 초대를 CallKit 에 보고한다.
///    SDK 는 이어서 재등록하고, 엣지는 그 재등록을 보고 INVITE 를 보낸다.
/// 3. 사용자가 받으면 `CallInvite.accept()`. INVITE 가 아직 안 왔으면 올 때까지 기다린다.
@MainActor
public final class VoiceClient {
    public weak var delegate: VoiceClientDelegate?
    public let credential: VoiceCredential
    public let instanceID: UUID
    public private(set) var registrationState: VoiceRegistrationState = .unregistered

    /// Enabled by default for the built-in iOS engine. Set to false before
    /// connecting if the host already manages its own recovery.
    public var automaticAudioRecoveryEnabled: Bool {
        didSet {
            guard oldValue != automaticAudioRecoveryEnabled else { return }
            for call in calls.values {
                if automaticAudioRecoveryEnabled { startAudioRecovery(call) }
                else { call.stopAudioRecovery() }
            }
        }
    }

    func startAudioRecovery(_ call: Call) {
        guard call.state == .connected else { return }
        if media is WebRTCMediaEngine { VoiceAudioWatch.connected(call) }
        if automaticAudioRecoveryEnabled { call.monitorAudio(client: self, engine: media) }
    }

    private let media: VoiceMediaEngine
    private let makeTransport: @Sendable (URL) -> SIPTransport
    private let uaConfig: UAConfig
    private var ua: SIPUserAgent?
    private var eventTask: Task<Void, Never>?
    /// 여는 중인 연결(`connectedUA`). 동시에 부른 쪽들이 이것 하나를 기다린다.
    private var connecting: Task<SIPUserAgent, Error>?
    private var push: VoicePushBinding?
    /// Call-ID(소문자) → 받기 전 초대.
    private var invites: [String: CallInvite] = [:]
    private var calls: [String: Call] = [:]
    /// 푸시 뒤 INVITE 를 기다리는 여유(기한 뒤).
    var inviteGrace: TimeInterval = 2

    /// - Parameters:
    ///   - instanceID: 설치마다 한 번 만들어 저장해 둔 값(RFC 5626 `+sip.instance`).
    public convenience init(credential: VoiceCredential, instanceID: UUID, media: VoiceMediaEngine = WebRTCMediaEngine()) {
        self.init(credential: credential, instanceID: instanceID, media: media, config: UAConfig(credential: credential, instanceID: instanceID)) {
            WebSocketTransport(url: $0)
        }
    }

    init(credential: VoiceCredential, instanceID: UUID, media: VoiceMediaEngine, config: UAConfig, makeTransport: @escaping @Sendable (URL) -> SIPTransport) {
        self.credential = credential
        self.instanceID = instanceID
        self.media = media
        #if os(iOS)
        self.automaticAudioRecoveryEnabled = media is WebRTCMediaEngine
        #else
        self.automaticAudioRecoveryEnabled = false
        #endif
        self.uaConfig = config
        self.makeTransport = makeTransport
    }

    // MARK: 등록

    /// 연결(없으면)하고 등록한다. push 가 있으면 RFC 8599 바인딩을 함께 보낸다.
    @discardableResult
    public func register(push: VoicePushBinding?) async throws -> VoiceRegistrationState {
        self.push = push
        return try await registerOnCurrentConnection()
    }

    /// 지금 연결(없으면 새로)로 등록한다. 그새 연결이 바뀌었으면(착신 푸시가 새로 열었다) 새 연결로 한 번 더 —
    /// 버린 연결의 결과로 상태를 덮거나, 실패로 돌려주지 않는다.
    private func registerOnCurrentConnection(retry: Bool = true) async throws -> VoiceRegistrationState {
        let ua = try await connectedUA()
        do {
            let state = try await ua.register(push: push)
            guard self.ua === ua else {
                if retry { return try await registerOnCurrentConnection(retry: false) }
                return registrationState
            }
            setRegistration(state)
            return state
        } catch let e as VoiceError {
            guard self.ua === ua else {
                if retry { return try await registerOnCurrentConnection(retry: false) }
                return registrationState
            }
            setRegistration(.failed(e))
            throw e
        }
    }

    /// 푸시 바인딩만 바꾼다(등록은 하지 않는다). 꺼진 앱이 착신 푸시로 켜지면 등록 전에 푸시부터 오므로,
    /// `handleIncomingPush` 전에 불러 두면 그 재등록이 RFC 8599 바인딩을 싣는다.
    public func setPushBinding(_ push: VoicePushBinding?) {
        self.push = push
    }

    /// 착신 푸시 뒤의 재등록. 앱이 백그라운드에 있던 동안 iOS 가 WebSocket 을 끊어도 SDK 는 그걸 알 수 없다 —
    /// 멈춘 소켓으로 REGISTER를 보내면 착신 대기 시간 안에 재등록하지 못할 수 있다.
    /// 그래서 통화가 없으면 연결을 버리고 새로 열어 등록한다.
    func reregisterForIncomingPush() async {
        // 이 연결로 이미 울리는 INVITE 가 있으면 그 연결은 살아 있다 — 버리면 그 착신을 잃는다.
        if calls.isEmpty, !invites.values.contains(where: { $0.hasSIP }) { await dropConnection() }
        _ = try? await registerOnCurrentConnection()
    }

    /// 통화·착신이 없으면 연결을 닫는다(등록 해제는 하지 않는다 — 착신은 푸시가 깨운다).
    /// 앱이 백그라운드로 갈 때 부른다: iOS 가 곧 소켓을 끊는데 SDK 는 그걸 알 수 없어, 다음에 쓸 때 멈춘 소켓을 잡는다.
    /// 통화 중이면 그 연결은 살아 있고(오디오가 앱을 깨워 둔다), 착신이 있으면 그 INVITE 가 이 연결로 온다.
    public func disconnectIfIdle() async {
        guard calls.isEmpty, invites.isEmpty else { return }
        await dropConnection()
    }

    /// 등록 해제 없이 연결만 버린다. 버린 연결이 닫히며 내는 이벤트는 받지 않는다.
    private func dropConnection() async {
        guard let old = ua else { return }
        eventTask?.cancel()
        eventTask = nil
        ua = nil
        await old.stop()
    }

    /// 등록 해제(해제 REGISTER 에는 pn-prid 를 싣지 않는다) 후 연결을 닫는다.
    public func unregister() async {
        for call in calls.values { call.stopAudioRecovery() }
        guard let ua else { return }
        await ua.unregister()
        await ua.stop()
        self.ua = nil
        eventTask?.cancel()
        eventTask = nil
        setRegistration(.unregistered)
    }

    /// 연결은 하나만 연다 — 여는 중에 또 부르면(앞으로 나오며 등록 + 착신 푸시 재등록) 같은 연결을 기다린다.
    /// 둘이 따로 열면 INVITE 가 버려진 쪽으로 와서 받을 수 없게 된다.
    private func connectedUA() async throws -> SIPUserAgent {
        if let ua { return ua }
        if let connecting { return try await connecting.value }
        let task = Task { @MainActor in try await self.openUA() }
        connecting = task
        defer { if connecting == task { connecting = nil } }
        return try await task.value
    }

    private func openUA() async throws -> SIPUserAgent {
        let ua = SIPUserAgent(config: uaConfig, transport: makeTransport(credential.webSocketURL))
        let events = await ua.eventStream()
        let task = Task { [weak self] in
            for await e in events {
                // 기존 연결에서 이미 큐에 들어간 종료 이벤트가 새 연결을 지우지 않도록 한다.
                guard !Task.isCancelled else { break }
                self?.handle(e)
            }
        }
        do {
            try await ua.start()
        } catch {
            task.cancel()
            throw VoiceError.transport(String(describing: error))
        }
        eventTask = task
        self.ua = ua
        return ua
    }

    private func setRegistration(_ s: VoiceRegistrationState) {
        registrationState = s
        delegate?.voiceClient(self, registrationStateDidChange: s)
    }

    // MARK: 착신

    /// 착신 푸시를 받은 즉시 부른다. 착신 푸시가 아니면 nil.
    /// iOS: 기한이 지난 푸시라도 PushKit 규칙상 CallKit 에 보고해야 한다 — 그때는 `invite.isExpired` 를 보고 바로 끝낸다.
    public func handleIncomingPush(_ payload: [AnyHashable: Any]) -> CallInvite? {
        guard let p = VoicePushPayload(payload) else { return nil }
        let raw = (payload["callUuid"] as? String) ?? p.callUUID.uuidString
        let key = raw.lowercased()
        if let existing = invites[key] { return existing }
        let invite = CallInvite(client: self, callID: raw, uuid: p.callUUID, from: p.from, line: p.line, expiresAt: p.expiresAt)
        invites[key] = invite
        if p.isExpired {
            finishInvite(invite, reason: .expired)
            return invite
        }
        // 엣지는 이 설치 AoR 의 재등록을 기다린다 — 연결이 살아 보여도 새로 열어 다시 등록한다(`reregisterForIncomingPush`).
        Task { [weak self] in await self?.reregisterForIncomingPush() }
        let deadline = p.expiresAt.addingTimeInterval(inviteGrace).timeIntervalSinceNow
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, deadline) * 1_000_000_000))
            guard let self, let inv = self.invites[key], !inv.hasSIP else { return }
            self.finishInvite(inv, reason: .expired)
        }
        return invite
    }

    private func handle(_ e: UAEvent) {
        switch e {
        case let .registration(s):
            setRegistration(s)
        case let .incomingInvite(callID, from, to):
            let key = callID.lowercased()
            if let inv = invites[key] {
                inv.sipArrived()
            } else {
                let inv = CallInvite(client: self, callID: callID, uuid: UUID(uuidString: callID) ?? UUID(), from: from, line: to, expiresAt: .distantFuture)
                invites[key] = inv
                inv.sipArrived()
                delegate?.voiceClient(self, didReceive: inv)
            }
        case let .inviteEnded(callID, reason):
            if let inv = invites[callID.lowercased()] { finishInvite(inv, reason: reason) }
        case let .callConnected(callID):
            if let call = calls[callID.lowercased()] { call.update(.connected) }
        case let .callEnded(callID, reason):
            let key = callID.lowercased()
            if let call = calls.removeValue(forKey: key) { call.ended(reason) }
            if let inv = invites[key] { finishInvite(inv, reason: reason) }
        case .transportClosed:
            ua = nil
            eventTask = nil
            setRegistration(.unregistered)
            let reason = VoiceCallEndReason.failed(.transport("closed"))
            // INVITE 수신 후에는 만료 타이머 대신 SIP CANCEL을 기다리므로 연결 종료 시 직접 정리한다.
            for inv in invites.values.filter({ $0.hasSIP }) { finishInvite(inv, reason: reason) }
            for (_, call) in calls { call.ended(reason) }
            calls.removeAll()
        }
    }

    func finishInvite(_ inv: CallInvite, reason: VoiceCallEndReason) {
        let key = inv.callID.lowercased()
        guard invites[key] === inv else { return }
        invites[key] = nil
        guard inv.endReason == nil else { return } // INVITE 전 거절은 화면 종료를 이미 알렸다.
        inv.end(reason)
        delegate?.voiceClient(self, inviteDidEnd: inv, reason: reason)
    }

    func accept(_ inv: CallInvite) async throws -> Call {
        try await inv.waitForSIP()
        guard let ua, invites[inv.callID.lowercased()] === inv, let offer = await ua.inviteOffer(callID: inv.callID) else {
            throw VoiceError.invalidState("invite gone")
        }
        let session = media.makeSession(iceServers: credential.iceServers)
        let answer: String
        do {
            answer = try await session.createAnswer(offer: offer)
        } catch {
            session.close()
            await ua.rejectInvite(callID: inv.callID, code: 488, reason: "Not Acceptable Here")
            throw VoiceError.media(String(describing: error))
        }
        guard invites[inv.callID.lowercased()] === inv else {
            session.close()
            throw VoiceError.invalidState("invite gone")
        }
        let call = Call(client: self, callID: inv.callID, uuid: inv.uuid, remote: inv.from, line: inv.line, direction: .incoming, media: session)
        invites[inv.callID.lowercased()] = nil
        calls[inv.callID.lowercased()] = call
        call.update(.connecting)
        do {
            try await ua.acceptInvite(callID: inv.callID, answerSDP: answer)
        } catch {
            // ICE 수집 중에 거절·CANCEL 로 초대가 없어졌다 — 미디어를 닫고 통화를 지운다(마이크를 잡은 채 남지 않게).
            calls[inv.callID.lowercased()] = nil
            session.close()
            throw error
        }
        return call
    }

    func reject(_ inv: CallInvite) async {
        guard inv.endReason == nil, invites[inv.callID.lowercased()] === inv else { return }
        if inv.hasSIP, let ua {
            await ua.rejectInvite(callID: inv.callID)
        } else {
            // INVITE 가 아직 안 왔다 — 오면 바로 거절하도록 표시만 하고, 화면은 지금 끝낸다.
            inv.rejectOnArrival = true
            finishInvite(inv, reason: .declined)
            invites[inv.callID.lowercased()] = inv
        }
    }

    func rejectArrived(_ inv: CallInvite) {
        invites[inv.callID.lowercased()] = nil
        guard let ua else { return }
        Task { await ua.rejectInvite(callID: inv.callID) }
    }

    // MARK: 발신

    /// 발신. 바로 `Call` 을 돌려주고 진행은 `callDidChange` 로 알린다.
    /// - Parameters:
    ///   - destination: 받는 번호(국내 표기 또는 E.164 숫자).
    ///   - callerID: 발신번호. 이 SIP 자격에 허용된 번호여야 한다(엣지가 From user 를 검사한다).
    ///   - uuid: 통화 UUID. CallKit 발신(`CXStartCallAction`)이면 그 액션의 `callUUID` 를 넘긴다 — Call-ID 도 이 값에서 만든다.
    public func connect(to destination: String, callerID: String, uuid: UUID = UUID()) -> Call {
        let callID = uuid.uuidString.lowercased()
        let session = media.makeSession(iceServers: credential.iceServers)
        let call = Call(client: self, callID: callID, uuid: uuid, remote: destination, line: callerID, direction: .outgoing, media: session)
        calls[callID] = call
        call.update(.connecting)
        Task { [weak self] in
            guard let self else { return }
            do {
                let ua = try await self.connectedUA()
                // 연결을 여는 동안 끊었다 — INVITE 를 보내지 않는다.
                if case .ended = call.state { self.calls[callID] = nil; return }
                let offer = try await session.createOffer()
                // 받기 전 소리(183 + SDP, RFC 3960): 임시 answer(pranswer)로 먼저 적용해 그 소리를 듣는다. 적용은 하나씩
                // 차례로 — 최종 answer 는 앞선 pranswer 가 끝난 뒤에 건다. 같은 SDP 가 다시 와도(재전송) 한 번만.
                let early = EarlyMediaApplier(session: session, call: call)
                let answer = try await ua.invite(to: destination, callerID: callerID, offerSDP: offer, callID: callID) { _, sdp in
                    // 적용 순서는 응답이 온 순서 그대로 — 여기서 바로(동기) 줄을 세운다. 2xx 는 이 콜백이 끝난 뒤에 처리되므로
                    // 아래 settled() 가 이 183 을 놓치지 않는다(Task 로 넘기면 2xx 뒤에 pranswer 가 걸릴 수 있었다 — 코드리뷰).
                    if let sdp { early.apply(sdp) }
                    Task { @MainActor in if call.state == .connecting { call.update(.ringing) } }
                }
                let earlySDP = await early.settled()
                // 2xx 에 SDP 가 없으면(신뢰성 없는 183 만 answer 를 실었다) 받기 전 SDP 가 최종 answer 다.
                let final = answer.isEmpty ? (earlySDP ?? answer) : answer
                try await session.setRemoteAnswer(final)
                call.update(.connected)
            } catch let e as VoiceError {
                self.calls[callID] = nil
                if case let .rejected(code, reason) = e {
                    call.ended(code == 487 ? .localHangup : .rejected(code: code, reason: reason))
                } else {
                    call.ended(.failed(e))
                }
            } catch {
                self.calls[callID] = nil
                call.ended(.failed(.media(String(describing: error))))
            }
        }
        return call
    }

    func hangup(_ call: Call) async {
        guard let ua else {
            // 연결을 여는 중인 발신 — 끝난 것으로 두면 발신 작업이 INVITE 를 보내지 않는다.
            calls[call.callID.lowercased()] = nil
            call.ended(.localHangup)
            return
        }
        await ua.hangup(callID: call.callID)
        if calls.removeValue(forKey: call.callID.lowercased()) != nil { call.ended(.localHangup) }
    }

    func notify(_ call: Call) { delegate?.voiceClient(self, callDidChange: call) }

    // MARK: 오디오(CallKit)

    /// CallKit 받기(`CXAnswerCallAction`)·걸기(`CXStartCallAction`) 액션에서 부른다. 오디오 세션을 통화용으로 맞춘다.
    public func prepareAudioSession() { media.prepareAudioSession() }
    /// CallKit `provider(_:didActivate:)` 에서 부른다.
    public func audioSessionDidActivate() { media.audioSessionDidActivate() }
    /// CallKit `provider(_:didDeactivate:)` 에서 부른다.
    public func audioSessionDidDeactivate() { media.audioSessionDidDeactivate() }
    /// 통화 오디오가 켜져 있는가.
    public var isAudioEnabled: Bool { media.isAudioEnabled }
    /// 통화 중 장치 재시작 요청을 했으면 true. 실제 회복은 이후 미디어 통계로 확인한다.
    public func recoverAudioSession() -> Bool { media.recoverAudioSession() }
}

/// 발신 한 건의 받기 전 소리 적용(pranswer). 18x 콜백(UA 액터)에서 동기로 줄을 세우고, 적용은 차례로 돈다.
/// `settled()` 뒤로는 더 걸지 않는다 — 최종 answer 다음에 pranswer 가 걸리면 안 된다(코드리뷰).
final class EarlyMediaApplier: @unchecked Sendable {
    private let session: VoiceMediaSession
    private weak var call: Call?
    private let lock = NSLock()
    /// pranswer 적용 줄. settled() 가 기다린다.
    private var chain: Task<Void, Never>?
    private var lastSDP: String?
    private var closed = false

    init(session: VoiceMediaSession, call: Call) {
        self.session = session
        self.call = call
    }

    func apply(_ sdp: String) {
        lock.lock(); defer { lock.unlock() }
        guard !closed, sdp != lastSDP else { return }
        lastSDP = sdp
        let prev = chain
        chain = Task { [session, weak call] in
            await prev?.value
            do {
                try await session.setRemoteProvisionalAnswer(sdp)
            } catch {
                return  // 받기 전 소리를 못 열어도 통화는 계속 — 200 의 answer 로 연결된다.
            }
            // 소리 확인은 따로 돈다(settled 가 기다리지 않는다).
            guard let call else { return }
            Task { await Self.watchAudio(session: session, call: call) }
        }
    }

    /// 소리가 실제로 들어올 때 「받기 전 소리 있음」 — SDP 만 주고 RTP 를 안 보내는 상대(PBX 등)면 앱 연결음을 유지한다
    /// (RFC 3960: 받기 전 소리가 없으면 단말이 연결음을 낸다). 받거나 끝나면 그만 본다. 최대 30초.
    private static func watchAudio(session: VoiceMediaSession, call: Call?) async {
        for _ in 0..<150 {
            let state = await MainActor.run { call?.state }
            guard state == .connecting || state == .ringing else { return }
            if let n = await session.receivedAudioPackets(), n == 0 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                continue
            }
            await MainActor.run { call?.markEarlyMedia() }
            return
        }
    }

    /// 지금까지 줄 선 pranswer 적용이 끝날 때까지 기다리고 마지막 받기 전 SDP 를 돌려준다. 그 뒤 온 18x 는 걸지 않는다.
    func settled() async -> String? {
        let (sdp, pending): (String?, Task<Void, Never>?) = {
            lock.lock(); defer { lock.unlock() }
            closed = true
            return (lastSDP, chain)
        }()
        await pending?.value
        return sdp
    }
}
