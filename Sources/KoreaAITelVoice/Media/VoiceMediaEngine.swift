import Foundation

/// 통화 한 건의 미디어(오디오). SIP 코어는 SDP 문자열만 주고받는다 — WebRTC 는 이 경계 뒤에 있다.
/// 한국AI통신 미디어 서버는 WSS 단말에 DTLS-SRTP · ICE · rtcp-mux SDP 를 준다(브라우저와 같다).
public protocol VoiceMediaSession: AnyObject, Sendable {
    /// 발신: 보낼 offer.
    func createOffer() async throws -> String
    /// 착신: 받은 offer 에 대한 answer.
    func createAnswer(offer: String) async throws -> String
    /// 발신: 18x 의 SDP — 받기 전 소리(early media, RFC 3960)를 듣는 임시 answer(pranswer). 2xx 가 오면 `setRemoteAnswer`.
    func setRemoteProvisionalAnswer(_ sdp: String) async throws
    /// 발신: 2xx 의 answer.
    func setRemoteAnswer(_ sdp: String) async throws
    /// 지금까지 받은 음성 패킷 수. 모르면 nil(그때는 받기 전 SDP 만으로 소리가 있다고 본다).
    func receivedAudioPackets() async -> Int?
    /// 지금까지 보낸 음성 패킷 수. 모르면 nil. 소리 끔이어도 무음 프레임을 보내므로 늘어난다 — 멈춰 있으면 오디오 장치가 돌지 않는 것이다.
    func sentAudioPackets() async -> Int?
    func setMuted(_ muted: Bool)
    /// RFC 4733 전화 이벤트(DTMF). 0-9 * # A-D.
    func sendDigits(_ digits: String)
    func close()
}

public protocol VoiceMediaEngine: Sendable {
    func makeSession(iceServers: [VoiceIceServer]) -> VoiceMediaSession
    // ⚠️ 프로토콜 요구로 둔다 — 확장에만 있으면 정적 디스패치라 엔진의 구현이 불리지 않는다.
    /// CallKit 이 오디오 세션을 켰을 때. WebRTC 엔진은 여기서 오디오 장치를 연다.
    /// CallKit 받기·걸기 액션에서. 오디오 세션을 통화용으로 맞춘다(켜는 것은 CallKit).
    func prepareAudioSession()
    func audioSessionDidActivate()
    func audioSessionDidDeactivate()
    /// 통화 오디오가 켜져 있는가(CallKit 이 세션을 켠 뒤 true).
    var isAudioEnabled: Bool { get }
    /// 통화 중인데 오디오가 꺼져 있거나 내 음성이 나가지 않을 때 다시 켠다. 켰으면 true.
    /// CallKit 의 켜기 신호(didActivate)가 빠지거나 통화 중에 끄기 신호가 와서 오디오가 꺼진 채 남는 경우를 되살린다.
    func recoverAudioSession() -> Bool
}

public struct VoiceIceServer: Sendable, Equatable, CustomStringConvertible {
    public var description: String { "VoiceIceServer(<redacted>)" }
    public var urls: [String]
    public var username: String?
    public var credential: String?

    public init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }
}

// 공개 프로토콜에 더한 요구의 기본값 — 직접 만든 미디어 세션도 그대로 컴파일된다(요구로 둬야 동적 디스패치된다).
public extension VoiceMediaSession {
    /// 기본: 받기 전 소리를 듣지 않는다(2xx answer 로 연결).
    func setRemoteProvisionalAnswer(_ sdp: String) async throws {}
    func receivedAudioPackets() async -> Int? { nil }
    func sentAudioPackets() async -> Int? { nil }
}

public extension VoiceMediaEngine {
    func prepareAudioSession() {}
    func audioSessionDidActivate() {}
    func audioSessionDidDeactivate() {}
    var isAudioEnabled: Bool { true }
    func recoverAudioSession() -> Bool { false }
}
