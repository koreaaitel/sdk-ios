import Foundation
@preconcurrency import WebRTC
#if os(iOS)
import AVFoundation
#endif

/// libwebrtc(Google M156) 오디오 엔진. 미디어 서버가 WSS 단말에 주는 DTLS-SRTP · ICE · rtcp-mux SDP 를 그대로 받는다.
///
/// SIP 에는 trickle ICE 가 없다 — offer/answer 를 만들면 후보 수집이 끝날 때까지(최대 `gatheringTimeout`) 기다렸다가
/// 후보가 든 SDP 를 돌려준다.
///
/// iOS + CallKit:
/// - 엔진을 만들 때 `RTCAudioSession` 을 수동 오디오로 둔다 — 오디오 세션은 CallKit 이 켠다.
/// - CallKit 의 받기·걸기 액션에서 `prepareAudioSession()` 을 부르고,
///   `provider(_:didActivate:)` · `didDeactivate` 에서 `VoiceClient.audioSessionDidActivate()` · `Deactivate()` 를 부른다.
public final class WebRTCMediaEngine: VoiceMediaEngine, @unchecked Sendable {
    /// 팩토리는 프로세스에 하나. 오디오만 쓰므로 영상 코덱 팩토리는 기본값.
    static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    let gatheringTimeout: TimeInterval

    public init(gatheringTimeout: TimeInterval = 2.5) {
        self.gatheringTimeout = gatheringTimeout
        #if os(iOS)
        _ = Self.configureManualAudio
        #endif
    }

    public func makeSession(iceServers: [VoiceIceServer]) -> VoiceMediaSession {
        guard let session = WebRTCMediaSession(factory: Self.factory, iceServers: iceServers, gatheringTimeout: gatheringTimeout)
        else { return UnavailableMediaSession() }
        return session
    }

    #if os(iOS)
    // RTCAudioSession은 모든 회선과 엔진이 공유한다. M156의 초기 enabled는 false다.
    // 이미 통화 중인 엔진을 새 클라이언트의 생성자가 끄지 않도록 한 번만 설정한다.
    private static let configureManualAudio: Void = {
        let session = RTCAudioSession.sharedInstance()
        guard !session.useManualAudio, !session.isActive else { return }
        session.useManualAudio = true
    }()

    private static var audioOptions: AVAudioSession.CategoryOptions {
        #if compiler(>=6.2)
        [.allowBluetoothHFP, .allowBluetoothA2DP]
        #else
        [.allowBluetooth, .allowBluetoothA2DP]
        #endif
    }

    /// CallKit 받기·걸기 액션에서 부른다. 오디오 세션을 통화용(playAndRecord · voiceChat)으로 맞춘다. 켜는 것은 CallKit 이 한다.
    public func prepareAudioSession() {
        VoiceAudioLifecycle.shared.prepare()
        let s = RTCAudioSession.sharedInstance()
        s.lockForConfiguration()
        defer { s.unlockForConfiguration() }
        // A different WebRTC owner may have been active during the first initialization.
        if !s.useManualAudio && !s.isActive { s.useManualAudio = true }
        try? s.setCategory(.playAndRecord, mode: .voiceChat, options: Self.audioOptions)
    }

    public func audioSessionDidActivate() {
        VoiceAudioLifecycle.shared.activate()
        let s = RTCAudioSession.sharedInstance()
        s.audioSessionDidActivate(AVAudioSession.sharedInstance())
        s.isAudioEnabled = true
    }

    public func audioSessionDidDeactivate() {
        VoiceAudioLifecycle.shared.deactivate()
        let s = RTCAudioSession.sharedInstance()
        s.audioSessionDidDeactivate(AVAudioSession.sharedInstance())
        s.isAudioEnabled = false
    }

    public var isAudioEnabled: Bool { RTCAudioSession.sharedInstance().isAudioEnabled }

    /// CallKit 활성화 통지와 setActive를 인위적으로 누적하지 않는다.
    /// 수동 오디오를 껐다 켜면 M156이 장치를 종료·재초기화하고 활성화 요청을 직접 관리한다.
    /// 반환값은 요청 여부만 나타낸다. 이후 실제 RTP와 입출력 카운터를 검증해야 한다.
    public func recoverAudioSession() -> Bool {
        let s = RTCAudioSession.sharedInstance()
        guard s.useManualAudio, VoiceAudioLifecycle.shared.permitsRestart else { return false }
        s.lockForConfiguration()
        defer { s.unlockForConfiguration() }
        do {
            try s.setCategory(.playAndRecord, mode: .voiceChat, options: Self.audioOptions)
        } catch {
            return false
        }
        s.isAudioEnabled = false
        s.isAudioEnabled = true
        return true
    }

    /// 스피커로 내보내기(켜기) · 기본 경로로 되돌리기(끄기 — 수화부·이어폰·블루투스).
    public func setSpeaker(_ on: Bool) {
        let s = RTCAudioSession.sharedInstance()
        s.lockForConfiguration()
        defer { s.unlockForConfiguration() }
        try? s.overrideOutputAudioPort(on ? .speaker : .none)
    }

    /// 지금 소리가 스피커로 나가는가.
    public var isSpeakerOn: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
    }
    #else
    public func setSpeaker(_ on: Bool) {}
    public var isSpeakerOn: Bool { false }
    public func prepareAudioSession() {}
    public func audioSessionDidActivate() {}
    public func audioSessionDidDeactivate() {}
    public var isAudioEnabled: Bool { true }
    public func recoverAudioSession() -> Bool { false }
    #endif
}

public enum VoiceMediaError: Error, Equatable {
    case peerConnection
    case sdp(String)
}

/// Preserve the non-throwing factory API and return a recoverable error during negotiation.
private final class UnavailableMediaSession: VoiceMediaSession {
    func createOffer() async throws -> String { throw VoiceMediaError.peerConnection }
    func createAnswer(offer: String) async throws -> String { throw VoiceMediaError.peerConnection }
    func setRemoteAnswer(_ sdp: String) async throws { throw VoiceMediaError.peerConnection }
    func setMuted(_ muted: Bool) {}
    func sendDigits(_ digits: String) {}
    func close() {}
}

/// 통화 한 건의 RTCPeerConnection.
final class WebRTCMediaSession: NSObject, VoiceMediaSession, RTCPeerConnectionDelegate, @unchecked Sendable {
    private let pc: RTCPeerConnection
    private let track: RTCAudioTrack
    private let gatheringTimeout: TimeInterval
    private let lock = NSLock()
    private var gatheringDone = false
    private var gatheringWaiters: [CheckedContinuation<Void, Never>] = []

    init?(factory: RTCPeerConnectionFactory, iceServers: [VoiceIceServer], gatheringTimeout: TimeInterval) {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.iceServers = iceServers.map { RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential) }
        // 브라우저 기본값과 같은 balanced. 엣지의 SDP 에는 a=group:BUNDLE 이 없다 — max-bundle 이면 착신 offer 와
        // 발신 answer 를 WebRTC 가 거절한다(RFC 8843: BUNDLE 은 협상 결과이지 필수가 아니다).
        config.bundlePolicy = .balanced
        config.rtcpMuxPolicy = .require
        config.continualGatheringPolicy = .gatherOnce
        config.tcpCandidatePolicy = .disabled
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: ["DtlsSrtpKeyAgreement": "true"])
        // delegate 는 super.init 뒤에 단다(그 전엔 self 를 넘길 수 없다).
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: nil) else {
            return nil
        }
        self.pc = pc
        let source = factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        track = factory.audioTrack(with: source, trackId: "kat-audio")
        self.gatheringTimeout = gatheringTimeout
        super.init()
        pc.delegate = self
        pc.add(track, streamIds: ["kat"])
    }

    private var audioConstraints: RTCMediaConstraints {
        RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "true", "OfferToReceiveVideo": "false"], optionalConstraints: nil)
    }

    func createOffer() async throws -> String {
        let offer = try await describe { pc.offer(for: audioConstraints, completionHandler: $0) }
        try await apply { pc.setLocalDescription(offer, completionHandler: $0) }
        return try await gatheredLocalSDP()
    }

    func createAnswer(offer: String) async throws -> String {
        try await apply { pc.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer), completionHandler: $0) }
        let answer = try await describe { pc.answer(for: audioConstraints, completionHandler: $0) }
        try await apply { pc.setLocalDescription(answer, completionHandler: $0) }
        return try await gatheredLocalSDP()
    }

    func setRemoteProvisionalAnswer(_ sdp: String) async throws {
        try await apply { pc.setRemoteDescription(RTCSessionDescription(type: .prAnswer, sdp: sdp), completionHandler: $0) }
    }

    func receivedAudioPackets() async -> Int? { await mediaStats().packetsReceived }
    func sentAudioPackets() async -> Int? { await mediaStats().packetsSent }

    func setRemoteAnswer(_ sdp: String) async throws {
        try await apply { pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp), completionHandler: $0) }
    }

    func setMuted(_ muted: Bool) { track.isEnabled = !muted }

    func sendDigits(_ digits: String) {
        let allowed = Set("0123456789*#ABCDabcd")
        let tones = String(digits.filter { allowed.contains($0) })
        guard !tones.isEmpty, let dtmf = pc.senders.first(where: { $0.track?.kind == kRTCMediaStreamTrackKindAudio })?.dtmfSender, dtmf.canInsertDtmf else { return }
        dtmf.insertDtmf(tones, duration: 0.1, interToneGap: 0.07)
    }

    func close() { pc.close() }

    func requestAudioStats(_ completion: @escaping @Sendable (VoiceAudioStats?) -> Void) {
        pc.statistics { [weak self] report in
            guard let self else { completion(nil); return }
            completion(VoiceAudioStats(report: report, connected: self.pc.connectionState == .connected))
        }
    }

    /// 시험·진단용: 지금 연결 상태와 RTP 패킷 수.
    func mediaStats() async -> (connection: RTCPeerConnectionState, packetsReceived: Int, packetsSent: Int) {
        let report: RTCStatisticsReport = await withCheckedContinuation { c in pc.statistics { c.resume(returning: $0) } }
        let state = pc.connectionState
        let stats = VoiceAudioStats(report: report, connected: state == .connected)
        return (state, stats.received ?? 0, stats.sent ?? 0)
    }

    // MARK: 도우미

    private func describe(_ start: (@escaping @Sendable (RTCSessionDescription?, Error?) -> Void) -> Void) async throws -> RTCSessionDescription {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<RTCSessionDescription, Error>) in
            start { sdp, error in
                if let sdp { c.resume(returning: sdp) } else { c.resume(throwing: error ?? VoiceMediaError.sdp("no description")) }
            }
        }
    }

    private func apply(_ start: (@escaping @Sendable (Error?) -> Void) -> Void) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            start { error in if let error { c.resume(throwing: error) } else { c.resume() } }
        }
    }

    /// 후보 수집이 끝나거나 시간이 다 되면 그때의 local SDP(후보 포함).
    private func gatheredLocalSDP() async throws -> String {
        let timeout = gatheringTimeout
        await withTaskGroup(of: Void.self) { g in
            g.addTask { await self.waitGathering() }
            g.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) }
            await g.next()
            g.cancelAll()
            self.releaseGatheringWaiters()
        }
        guard let sdp = pc.localDescription?.sdp else { throw VoiceMediaError.sdp("no local description") }
        return sdp
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    private func waitGathering() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let done = locked { () -> Bool in
                if gatheringDone { return true }
                gatheringWaiters.append(c)
                return false
            }
            if done { c.resume() }
        }
    }

    private func releaseGatheringWaiters() {
        let w = locked { () -> [CheckedContinuation<Void, Never>] in defer { gatheringWaiters.removeAll() }; return gatheringWaiters }
        w.forEach { $0.resume() }
    }

    // MARK: RTCPeerConnectionDelegate

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete {
            locked { gatheringDone = true }
            releaseGatheringWaiters()
        } else if newState == .gathering {
            locked { gatheringDone = false }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

extension VoiceAudioStats {
    init(report: RTCStatisticsReport, connected: Bool) {
        func total(_ type: String, _ key: String, scale: Double = 1) -> Int? {
            let numbers = report.statistics.values.compactMap { stat -> Double? in
                guard stat.type == type, let value = stat.values[key] as? NSNumber else { return nil }
                return value.doubleValue
            }
            guard !numbers.isEmpty else { return nil }
            return Int(exactly: (numbers.reduce(0, +) * scale).rounded())
        }
        self.init(
            connected: connected,
            sent: total("outbound-rtp", "packetsSent"),
            received: total("inbound-rtp", "packetsReceived"),
            captureMs: total("media-source", "totalSamplesDuration", scale: 1000),
            receivedSamples: total("inbound-rtp", "totalSamplesReceived"),
            playoutSamples: total("media-playout", "totalSamplesCount")
        )
    }
}
