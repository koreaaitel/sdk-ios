import Foundation

/// 앱 서버가 이 설치에 발급한 iOS 착신 자격. 응답 본문은 Keychain에 보관한다.
public struct VoiceDeviceRegistration: Decodable, Sendable, CustomStringConvertible {
    public let number: String
    private let sip: SIP
    private let push: Push

    private struct SIP: Decodable, Sendable {
        let aor: String
        let username: String
        let password: String
        let realm: String
        let wsUrl: URL
    }

    private struct Push: Decodable, Sendable {
        let provider: String
        let param: String
    }

    private enum CodingKeys: CodingKey { case number, sip, push }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        number = try values.decode(String.self, forKey: .number)
        sip = try values.decode(SIP.self, forKey: .sip)
        push = try values.decode(Push.self, forKey: .push)

        guard number.range(of: #"^\+[1-9][0-9]{1,14}\z"#, options: .regularExpression) != nil else {
            throw DecodingError.dataCorruptedError(forKey: .number, in: values, debugDescription: "Expected E.164 number")
        }
        guard sip.aor == "\(sip.username)@\(sip.realm)",
              sip.username.range(of: #"^[a-zA-Z0-9._-]+\z"#, options: .regularExpression) != nil,
              sip.realm.range(of: #"^[a-zA-Z0-9.-]+\z"#, options: .regularExpression) != nil,
              !sip.password.isEmpty, WebSocketTransport.isSecureEndpoint(sip.wsUrl) else {
            throw DecodingError.dataCorruptedError(forKey: .sip, in: values, debugDescription: "Invalid device SIP credential")
        }
        guard push.provider == "apns",
              push.param.range(of: #"^[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+\.voip\z"#, options: .regularExpression) != nil else {
            throw DecodingError.dataCorruptedError(forKey: .push, in: values, debugDescription: "Expected APNs VoIP binding")
        }
    }

    public var description: String { "VoiceDeviceRegistration(<redacted>)" }

    /// ICE 서버는 앱이 별도로 받은 목록을 넘긴다.
    public func credential(iceServers: [VoiceIceServer] = []) -> VoiceCredential {
        VoiceCredential(username: sip.username, password: sip.password, realm: sip.realm,
                        webSocketURL: sip.wsUrl, iceServers: iceServers)
    }

    /// PushKit이 발급한 VoIP 토큰을 사용한다.
    public func pushBinding(voipToken: Data) throws -> VoicePushBinding {
        guard (32...2048).contains(voipToken.count) else { throw VoiceError.invalidState("Invalid VoIP token") }
        return VoicePushBinding(provider: .apns, param: push.param, token: VoicePushBinding.hexToken(voipToken))
    }
}

/// 단말 SIP 자격. 앱 서버에서 발급받은 단말별 자격만 사용한다.
public struct VoiceCredential: Sendable, Equatable, CustomStringConvertible {
    public var description: String { "VoiceCredential(<redacted>)" }

    /// SIP digest 사용자 이름. AoR 의 user 부분이기도 하다.
    public var username: String
    public var password: String
    /// 발급 응답의 AoR 도메인이자 digest realm.
    public var realm: String
    /// 발급 응답의 WSS 주소.
    public var webSocketURL: URL
    public var iceServers: [VoiceIceServer]

    public init(username: String, password: String, realm: String, webSocketURL: URL, iceServers: [VoiceIceServer] = []) {
        self.username = username
        self.password = password
        self.realm = realm
        self.webSocketURL = webSocketURL
        self.iceServers = iceServers
    }

    public var addressOfRecord: String { "\(username)@\(realm)" }
}

/// RFC 8599 푸시 바인딩. REGISTER Contact 에 `pn-provider` · `pn-param` · `pn-prid` 로 싣는다.
public struct VoicePushBinding: Sendable, Equatable, CustomStringConvertible {
    public var description: String { "VoicePushBinding(<redacted>)" }

    public enum Provider: String, Sendable {
        case apns, fcm
    }

    public var provider: Provider
    /// APNs: `<Team ID>.<bundle-id>.voip`, FCM: Firebase 프로젝트 ID. 발급 응답의 값을 그대로 쓴다.
    public var param: String
    /// 기기 토큰. iOS 는 PushKit VoIP 토큰(16진수).
    public var token: String

    public init(provider: Provider, param: String, token: String) {
        self.provider = provider
        self.param = param
        self.token = token
    }

    /// PushKit 이 주는 토큰 바이트를 16진수로.
    public static func hexToken(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}

public enum VoiceRegistrationState: Sendable, Equatable {
    case unregistered
    case registering
    /// `pushSupported`: 엣지가 `Feature-Caps: +sip.pns` 로 푸시 바인딩을 받았다(RFC 8599 §5.3).
    case registered(expires: TimeInterval, pushSupported: Bool)
    case failed(VoiceError)
}

/// 통화가 끝난 이유.
public enum VoiceCallEndReason: Sendable, Equatable {
    /// 이쪽에서 끊음.
    case localHangup
    /// 상대가 끊음.
    case remoteHangup
    /// 다른 기기가 먼저 받음(CANCEL Reason `SIP;cause=200`, RFC 3326).
    case answeredElsewhere
    /// 받기 전에 발신자가 끊음.
    case callerCancelled
    /// 이 기기에서 거절.
    case declined
    /// 푸시는 왔는데 기한 안에 INVITE 가 오지 않음.
    case expired
    /// 발신이 상대에게 닿지 않음(4xx~6xx).
    case rejected(code: Int, reason: String)
    case failed(VoiceError)
}

public enum VoiceError: Error, Sendable, Equatable {
    case notRegistered
    case authenticationFailed
    case timeout
    case transport(String)
    case invalidState(String)
    case media(String)
    case rejected(code: Int, reason: String)
}

/// 착신 푸시. APNs와 FCM에서 같은 필드를 사용한다.
public struct VoicePushPayload: Sendable, Equatable {
    public static let type = "incoming_call"

    /// 통화 UUID = 그 모바일 레그 INVITE 의 Call-ID. CallKit UUID 로도 쓴다.
    public var callUUID: UUID
    /// 걸려 온 회선(E.164).
    public var line: String
    /// 발신 번호(E.164). 표시제한이면 nil.
    public var from: String?
    /// 이 시각이 지나면 착신으로 다루지 않는다.
    public var expiresAt: Date

    public init(callUUID: UUID, line: String, from: String?, expiresAt: Date) {
        self.callUUID = callUUID
        self.line = line
        self.from = from
        self.expiresAt = expiresAt
    }

    /// PushKit `dictionaryPayload` 또는 FCM `data`. 착신 푸시가 아니면 nil.
    public init?(_ dictionary: [AnyHashable: Any]) {
        guard dictionary["type"] as? String == Self.type,
              let raw = dictionary["callUuid"] as? String, let uuid = UUID(uuidString: raw),
              let line = dictionary["line"] as? String,
              let expires = (dictionary["expiresAt"] as? String).flatMap(Double.init) ?? (dictionary["expiresAt"] as? Double),
              // Unix 밀리초를 대기 타이머의 나노초로 바꿀 수 있어야 한다.
              (0...Double(Int64.max / 1_000_000)).contains(expires)
        else { return nil }
        let from = dictionary["from"] as? String
        self.init(callUUID: uuid, line: line, from: (from?.isEmpty ?? true) ? nil : from, expiresAt: Date(timeIntervalSince1970: expires / 1000))
    }

    public var isExpired: Bool { expiresAt <= Date() }
}
