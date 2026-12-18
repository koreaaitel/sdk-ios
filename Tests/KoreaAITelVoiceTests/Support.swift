import Foundation
@testable import KoreaAITelVoice

/// SIP 서버 쪽을 흉내 내는 전송. 보낸 메시지를 쌓고, 테스트가 받은 메시지를 넣는다.
final class FakeTransport: SIPTransport, @unchecked Sendable {
    let viaTransport = "WSS"
    let contactTransport = "ws"

    private let lock = NSLock()
    private var continuation: AsyncStream<String>.Continuation?
    private var stream: AsyncStream<String>?
    private var sentMessages: [SIPMessage] = []
    private var cursor = 0

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    func incoming() -> AsyncStream<String> {
        locked {
            if let stream { return stream }
            let (s, c) = AsyncStream<String>.makeStream()
            stream = s
            continuation = c
            return s
        }
    }

    /// 연결을 연 횟수. 닫은 뒤 다시 열면 새 스트림을 준다(실제 WebSocket 을 새로 여는 것처럼).
    private var connectCount = 0
    var connects: Int { locked { connectCount } }

    func connect() async throws {
        _ = incoming()
        locked { connectCount += 1 }
    }

    func send(_ text: String) async throws {
        let m = try SIPMessage(parsing: text)
        locked { sentMessages.append(m) }
    }

    func close() {
        let c: AsyncStream<String>.Continuation? = locked {
            let c = continuation
            continuation = nil
            stream = nil
            return c
        }
        c?.finish()
    }

    /// 엣지가 보낸 것처럼 넣는다.
    func deliver(_ m: SIPMessage) { locked { continuation }?.yield(m.serialized()) }

    var sent: [SIPMessage] { locked { sentMessages } }

    /// 아직 읽지 않은 보낸 메시지 중 조건에 맞는 첫 것을 기다린다.
    func next(timeout: TimeInterval = 2, file: StaticString = #filePath, line: UInt = #line, _ match: @escaping @Sendable (SIPMessage) -> Bool) async throws -> SIPMessage {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let found: SIPMessage? = locked {
                while cursor < sentMessages.count {
                    let m = sentMessages[cursor]
                    cursor += 1
                    if match(m) { return m }
                }
                return nil
            }
            if let found { return found }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let seen = locked { sentMessages.map { $0.method ?? "\($0.statusCode ?? 0) \($0.cseq?.method ?? "")" } }
        throw TestError.timeout("기다린 메시지가 오지 않음 (\(file):\(line)) 보낸 것: \(seen)")
    }
}

enum TestError: Error { case timeout(String) }

final class FakeMediaSession: VoiceMediaSession, @unchecked Sendable {
    var offers = 0
    var answeredOffer: String?
    var remoteAnswer: String?
    var muted = false
    var digits = ""
    var closed = false
    /// answer 를 만드는 데 걸리는 시간(ICE 수집 흉내).
    var answerDelay: TimeInterval = 0

    func createOffer() async throws -> String { offers += 1; return "v=0\r\no=- 1 1 IN IP4 0.0.0.0\r\ns=offer\r\n" }
    func createAnswer(offer: String) async throws -> String {
        answeredOffer = offer
        if answerDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(answerDelay * 1_000_000_000)) }
        return "v=0\r\no=- 2 2 IN IP4 0.0.0.0\r\ns=answer\r\n"
    }
    var provisional: [String] = []
    /// pranswer·answer 를 건 순서.
    var sdpOrder: [String] = []
    func setRemoteProvisionalAnswer(_ sdp: String) async throws { provisional.append(sdp); sdpOrder.append("pr") }
    var statsRequest: (@Sendable (@escaping @Sendable (VoiceAudioStats?) -> Void) -> Void)?
    func requestAudioStats(_ completion: @escaping @Sendable (VoiceAudioStats?) -> Void) {
        guard let statsRequest else { return completion(nil) }
        statsRequest(completion)
    }
    /// 받기 전 소리 패킷 흉내 — nil 이면 모름(SDP 만으로 소리 있음).
    var audioPackets: Int? = nil
    func receivedAudioPackets() async -> Int? { audioPackets }
    func setRemoteAnswer(_ sdp: String) async throws { remoteAnswer = sdp; sdpOrder.append("answer") }
    func setMuted(_ muted: Bool) { self.muted = muted }
    func sendDigits(_ digits: String) { self.digits += digits }
    func close() { closed = true }
}

final class FakeMediaEngine: VoiceMediaEngine, @unchecked Sendable {
    var sessions: [FakeMediaSession] = []
    var answerDelay: TimeInterval = 0
    func makeSession(iceServers: [VoiceIceServer]) -> VoiceMediaSession {
        let s = FakeMediaSession()
        s.answerDelay = answerDelay
        sessions.append(s)
        return s
    }
}

@MainActor
final class RecordingDelegate: VoiceClientDelegate {
    var registrations: [VoiceRegistrationState] = []
    var received: [CallInvite] = []
    var ended: [(CallInvite, VoiceCallEndReason)] = []
    var callStates: [Call.State] = []

    func voiceClient(_ client: VoiceClient, registrationStateDidChange state: VoiceRegistrationState) { registrations.append(state) }
    func voiceClient(_ client: VoiceClient, didReceive invite: CallInvite) { received.append(invite) }
    func voiceClient(_ client: VoiceClient, inviteDidEnd invite: CallInvite, reason: VoiceCallEndReason) { ended.append((invite, reason)) }
    func voiceClient(_ client: VoiceClient, callDidChange call: Call) { callStates.append(call.state) }
}

let testCredential = VoiceCredential(
    username: "mrd_abc123",
    password: "fixture-only",
    realm: "account.sip.example.invalid",
    webSocketURL: URL(string: "wss://sip.example.invalid:5063")!
)

@MainActor
func makeClient(t1: TimeInterval = 0.05, credential: VoiceCredential = testCredential) -> (VoiceClient, FakeTransport, FakeMediaEngine, RecordingDelegate) {
    let transport = FakeTransport()
    let media = FakeMediaEngine()
    var cfg = UAConfig(credential: credential, instanceID: UUID(uuidString: "6F1E1F1C-1A2B-4C3D-8E9F-0A1B2C3D4E5F")!)
    cfg.t1 = t1
    cfg.t2 = t1 * 8
    let client = VoiceClient(credential: credential, instanceID: cfg.instanceID, media: media, config: cfg) { _ in transport }
    let delegate = RecordingDelegate()
    client.delegate = delegate
    return (client, transport, media, delegate)
}

/// 요청에 대한 엣지 응답.
func reply(to req: SIPMessage, _ code: Int, _ reason: String, toTag: String? = "edge1", extra: [(String, String)] = [], body: String = "") -> SIPMessage {
    var h = SIPHeaders()
    for v in req.headers.lines("Via") { h.add("Via", v) }
    h.add("From", req.headers.first("From")!)
    var to = req.headers.first("To")!
    if let toTag, !to.contains("tag=") { to += ";tag=\(toTag)" }
    h.add("To", to)
    h.add("Call-ID", req.callID!)
    h.add("CSeq", req.headers.first("CSeq")!)
    for (k, v) in extra { h.add(k, v) }
    return SIPMessage(startLine: .response(code: code, reason: reason), headers: h, body: body)
}

/// 엣지가 앱 설치 AoR 로 보내는 착신 INVITE(Record-Route 두 개: WSS 쪽·안쪽).
func edgeInvite(callID: String, from: String = "2025550101", branch: String = "z9hG4bKedgeinv1") -> SIPMessage {
    var h = SIPHeaders()
    h.add("Via", "SIP/2.0/WSS 192.0.2.3:45063;branch=\(branch)")
    h.add("Via", "SIP/2.0/UDP 192.0.2.5:5080;branch=z9hG4bKast1")
    h.add("Record-Route", "<sip:192.0.2.3:45063;transport=ws;r2=on;lr>")
    h.add("Record-Route", "<sip:192.0.2.3;r2=on;lr>")
    h.add("From", "<sip:\(from)@account.sip.example.invalid>;tag=peer-from")
    h.add("To", "<sip:mrd_abc123@account.sip.example.invalid>")
    h.add("Call-ID", callID)
    h.add("CSeq", "102 INVITE")
    h.add("Contact", "<sip:peer@192.0.2.5:5080>")
    h.add("Content-Type", "application/sdp")
    return SIPMessage(startLine: .request(method: "INVITE", uri: "sip:mrd_abc123@abc.invalid;transport=ws"), headers: h, body: "v=0\r\ns=edge-offer\r\n")
}

/// INVITE 와 같은 다이얼로그 안에서 엣지가 보내는 요청(ACK·BYE·CANCEL).
func edgeRequest(_ method: String, for invite: SIPMessage, localTag: String?, branch: String, cseq: String? = nil, extra: [(String, String)] = []) -> SIPMessage {
    var h = SIPHeaders()
    h.add("Via", "SIP/2.0/WSS 192.0.2.3:45063;branch=\(branch)")
    h.add("From", invite.headers.first("From")!)
    var to = invite.headers.first("To")!
    if let localTag { to += ";tag=\(localTag)" }
    h.add("To", to)
    h.add("Call-ID", invite.callID!)
    h.add("CSeq", cseq ?? "\(invite.cseq!.number) \(method)")
    for (k, v) in extra { h.add(k, v) }
    return SIPMessage(startLine: .request(method: method, uri: "sip:mrd_abc123@abc.invalid;transport=ws"), headers: h)
}

func pushPayload(callID: String, expiresIn: TimeInterval = 10) -> [AnyHashable: Any] {
    [
        "type": "incoming_call",
        "callUuid": callID,
        "line": "+12025550102",
        "from": "+12025550101",
        "expiresAt": String(Int((Date().timeIntervalSince1970 + expiresIn) * 1000)),
    ]
}

@MainActor
func eventually(timeout: TimeInterval = 2, _ cond: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if cond() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return cond()
}
