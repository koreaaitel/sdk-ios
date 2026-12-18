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
    /// 지금까지 보낸 음성 패킷 수. 모르면 nil. 송신 정체만으로 장치 상태를 단정할 수 없다.
    func sentAudioPackets() async -> Int?
    /// 한 시점의 오디오 누적값을 한 번 전달한다. 미지원 값은 nil.
    func requestAudioStats(_ completion: @escaping @Sendable (VoiceAudioStats?) -> Void)
    func setMuted(_ muted: Bool)
    /// RFC 4733 전화 이벤트(DTMF). 0-9 * # A-D.
    func sendDigits(_ digits: String)
    func close()
}

public protocol VoiceMediaEngine: Sendable {
    func makeSession(iceServers: [VoiceIceServer]) -> VoiceMediaSession
    // ⚠️ 프로토콜 요구로 둔다 — 확장에만 있으면 정적 디스패치라 엔진의 구현이 불리지 않는다.
    /// CallKit 받기·걸기 액션에서. 오디오 세션을 통화용으로 맞춘다(켜는 것은 CallKit).
    func prepareAudioSession()
    /// CallKit 이 오디오 세션을 켰을 때. WebRTC 엔진은 여기서 오디오 장치를 연다.
    func audioSessionDidActivate()
    func audioSessionDidDeactivate()
    /// WebRTC 수동 오디오가 허용돼 있는가. 실제 장치 활성화나 송수신 여부는 보장하지 않는다.
    var isAudioEnabled: Bool { get }
    /// 통화 중 장치 재시작을 요청했으면 true. 미디어가 다시 흐르는지는 이후 통계로 확인한다.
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
    func requestAudioStats(_ completion: @escaping @Sendable (VoiceAudioStats?) -> Void) { completion(nil) }
}

public extension VoiceMediaEngine {
    func prepareAudioSession() {}
    func audioSessionDidActivate() {}
    func audioSessionDidDeactivate() {}
    var isAudioEnabled: Bool { true }
    func recoverAudioSession() -> Bool { false }
}
