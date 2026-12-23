import Foundation

/// 받기 전 착신 하나. 푸시로 먼저 만들어지고, INVITE 가 오면 이어진다.
@MainActor
public final class CallInvite {
    /// CallKit UUID 로 쓴다. 푸시 `callUuid` = 그 레그 INVITE 의 Call-ID.
    public let uuid: UUID
    public let from: String?
    /// 걸려 온 회선.
    public let line: String?
    public let expiresAt: Date
    public private(set) var endReason: VoiceCallEndReason?

    let callID: String
    private weak var client: VoiceClient?
    private(set) var hasSIP = false
    var rejectOnArrival = false
    private var waiters: [CheckedContinuation<Void, Error>] = []

    init(client: VoiceClient, callID: String, uuid: UUID, from: String?, line: String?, expiresAt: Date) {
        self.client = client
        self.callID = callID
        self.uuid = uuid
        self.from = from
        self.line = line
        self.expiresAt = expiresAt
    }

    public var isExpired: Bool { endReason == .expired || expiresAt <= Date() }

    /// 받기. INVITE 가 아직 안 왔으면 올 때까지(기한까지) 기다린다.
    public func accept() async throws -> Call {
        guard let client else { throw VoiceError.invalidState("client released") }
        return try await client.accept(self)
    }

    /// 이 기기에서만 거절(603). 다른 기기는 계속 울린다.
    public func reject() async {
        await client?.reject(self)
    }

    func sipArrived() {
        hasSIP = true
        if rejectOnArrival {
            client?.rejectArrived(self)
            return
        }
        let w = waiters
        waiters.removeAll()
        w.forEach { $0.resume() }
    }

    func waitForSIP() async throws {
        if hasSIP { return }
        if let r = endReason { throw r == .expired ? VoiceError.timeout : VoiceError.invalidState("invite ended") }
        try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    func end(_ reason: VoiceCallEndReason) {
        guard endReason == nil else { return }
        endReason = reason
        let w = waiters
        waiters.removeAll()
        w.forEach { $0.resume(throwing: reason == .expired ? VoiceError.timeout : VoiceError.invalidState("invite ended")) }
    }
}

/// 성립 중이거나 성립한 통화 하나.
@MainActor
public final class Call {
    public enum Direction: Sendable { case incoming, outgoing }

    public enum State: Sendable, Equatable {
        case connecting
        /// 발신: 상대가 울리는 중(180/183).
        case ringing
        case connected
        case ended(VoiceCallEndReason)
    }

    public let uuid: UUID
    public let direction: Direction
    /// 상대 번호.
    public let remote: String?
    /// 착신: 걸려 온 회선 · 발신: 발신번호.
    public let line: String?
    public private(set) var state: State = .connecting
    public private(set) var isMuted = false
    public private(set) var connectedAt: Date?
    /// 발신: 상대 망이 받기 전 소리(183 + SDP — 통신사 연결음·컬러링·안내)를 보내 그 소리가 재생 중이다.
    /// false 인 채 `.ringing` 이면 소리가 없다 — 앱이 직접 연결음을 들려준다(RFC 3960 §2.1).
    public private(set) var hasEarlyMedia = false

    let callID: String
    private weak var client: VoiceClient?
    let media: VoiceMediaSession

    init(client: VoiceClient, callID: String, uuid: UUID, remote: String?, line: String?, direction: Direction, media: VoiceMediaSession) {
        self.client = client
        self.callID = callID
        self.uuid = uuid
        self.remote = remote
        self.line = line
        self.direction = direction
        self.media = media
    }

    public func setMuted(_ muted: Bool) {
        isMuted = muted
        media.setMuted(muted)
        client?.notify(self)
    }

    /// DTMF(RFC 4733). ARS 메뉴 등.
    public func sendDigits(_ digits: String) {
        media.sendDigits(digits)
    }

    private var audioWatch: VoiceAudioWatch?

    func monitorAudio(client: VoiceClient, engine: VoiceMediaEngine) {
        guard state == .connected, audioWatch == nil else { return }
        let watch = VoiceAudioWatch(call: self, client: client, engine: engine)
        audioWatch = watch
        watch.start()
    }

    /// Suspend the automatic monitor immediately, even if SIP hangup is still pending.
    public func stopAudioRecovery() {
        audioWatch?.stop()
        audioWatch = nil
    }

    private let sampler = VoiceAudioSampler()

    /// 연결된 통화의 통계. 800ms 안에 응답이 없거나 수집할 수 없으면 nil.
    public func audioStats() async -> VoiceAudioStats? {
        guard state == .connected else { return nil }
        return await sampler.read(media)
    }

    /// 지금까지 보낸 음성 패킷 수(모르면 nil). 입출력과 함께 보려면 `audioStats()`를 쓴다.
    public func sentAudioPackets() async -> Int? { await media.sentAudioPackets() }

    func closeMedia() { media.close() }

    public func hangup() async {
        if case .ended = state { return }
        stopAudioRecovery()
        // 종료 신호의 응답을 기다리는 동안 마이크가 나가지 않게 음성부터 닫는다.
        closeMedia()
        await client?.hangup(self)
    }

    func markEarlyMedia() {
        guard !hasEarlyMedia, state == .connecting || state == .ringing else { return }
        hasEarlyMedia = true
        client?.notify(self)
    }

    func update(_ s: State) {
        if case .ended = state { return }
        state = s
        if s == .connected, connectedAt == nil {
            connectedAt = Date()
            client?.startAudioRecovery(self)
        }
        client?.notify(self)
    }

    func ended(_ reason: VoiceCallEndReason) {
        if case .ended = state { return }
        state = .ended(reason)
        VoiceAudioWatch.disconnected(self)
        stopAudioRecovery()
        media.close()
        client?.notify(self)
    }
}
