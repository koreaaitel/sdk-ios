# iOS에서 010 번호로 전화 걸기

사용자가 앱에서 본인 010 번호를 등록하고, 그 번호로 전화를 거는 방법입니다. 위에서부터 순서대로 따라 하면 통화까지 연결됩니다.

화면은 앱에서 직접 만들고, SDK는 등록과 통화 기능을 제공합니다.

전체 흐름

1. 한국AI통신에 앱을 등록합니다.
2. 고객사 서버를 준비합니다.
3. 앱에 SDK를 넣습니다.
4. 사용자가 010 번호를 등록합니다.
5. 고객사 서버가 등록 결과를 확인합니다.
6. 사용자가 전화를 걸고 통화합니다.

1~3은 처음 한 번만 합니다. 4~5는 사용자가 번호를 등록할 때, 6은 전화를 걸 때마다 합니다.

## 1. 한국AI통신에 앱 등록하기

아래 네 가지를 한국AI통신에 알려 주세요. 등록이 끝난 앱만 전화를 걸 수 있습니다.

- Apple 팀 ID와 번들 ID. 예: ABCDE12345.com.example.phone
- 빌드 종류. Xcode로 직접 설치하면 development, TestFlight와 App Store는 production
- 앱 ID. 고객사 서버가 앱을 구분하는 이름입니다. 예: com.example.phone
- 통화에 사용할 070 번호 하나

070 번호는 앱마다 하나로 고정됩니다. 모든 사용자의 통화가 이 번호로 기록되고, 앱 코드에는 넣지 않습니다.

## 2. 고객사 서버 준비하기

API 키는 앱에 넣지 않고 고객사 서버에만 둡니다. 앱이 고객사 서버에 요청하면 서버가 로그인한 회원을 확인하고, API 키를 붙여 한국AI통신으로 전달합니다.

서버에 아래 다섯 경로를 만듭니다. 전달할 주소는 https://api.koreaaitel.com 이고 경로는 같습니다.

```text
POST    /v2/verification-sessions
GET     /v2/verification-sessions/{id}
DELETE  /v2/verification-sessions/{id}
GET     /v2/device-bindings/{id}
DELETE  /v2/device-bindings/{id}
```

POST 요청은 앱이 보낸 본문에 앱 ID와 회원 ID를 추가해 전달합니다.

```http
POST https://api.koreaaitel.com/v2/verification-sessions
Authorization: Bearer API_KEY
Content-Type: application/json

{
  "appId": "com.example.phone",
  "externalUserId": "member-1024",

  "policyId": "앱이 보낸 값",
  "phoneNumber": "앱이 보낸 값",
  "platform": "앱이 보낸 값",
  "keyFingerprint": "앱이 보낸 값",
  "idempotencyKey": "앱이 보낸 값"
}
```

응답에 있는 verificationSessionId를 회원과 함께 저장합니다. 5단계에서 등록 결과를 확인할 때 씁니다.

GET과 DELETE 요청은 앱 ID와 회원 ID를 헤더에 넣어 전달합니다.

```http
GET https://api.koreaaitel.com/v2/device-bindings/DB_...
Authorization: Bearer API_KEY
X-Verify-App-Id: com.example.phone
X-Verify-User-Id: member-1024
```

서버에서 지킬 것

- 한국AI통신이 보낸 상태 코드, 본문, Retry-After 헤더를 앱에 그대로 돌려줍니다.
- 회원 ID는 앱이 보낸 값을 쓰지 않고 로그인 정보에서 찾습니다. 전화번호나 이메일 대신 바뀌지 않는 내부 ID를 씁니다.
- 전화번호와 응답의 sessionToken은 로그에 남기지 않습니다.

## 3. 앱에 SDK 넣기

Xcode에서 https://github.com/koreaaitel/sdk-ios.git 패키지를 추가하고 KoreaAITelVerify와 KoreaAITelVoice를 앱 타깃에 연결합니다. 버전은 한국AI통신이 안내한 값을 씁니다.

Signing & Capabilities에서 아래 기능을 켭니다.

- App Attest
- Background Modes의 Audio와 Voice over IP

Info.plist에 마이크와 카메라 사용 이유를 적습니다. 카메라는 쓰지 않지만 음성 통화 라이브러리에 관련 코드가 있어 필요합니다.

```xml
<key>NSMicrophoneUsageDescription</key>
<string>통화할 때 내 목소리를 상대방에게 전달합니다.</string>
<key>NSCameraUsageDescription</key>
<string>이 앱은 음성 통화만 지원하며 카메라를 켜지 않습니다.</string>
```

이제 등록과 통화를 맡을 객체를 만듭니다. 회원이 로그인한 뒤 한 번 만들고 로그아웃할 때까지 유지합니다.

```swift
import AVFAudio
import Foundation
import KoreaAITelVerify
import KoreaAITelVoice

@MainActor
final class CallService {
    let verify: KoreaAITelVerify
    let calls = VoiceCallKit()
    let installationID: UUID

    init(
        backend: URL,              // 고객사 서버의 HTTPS 주소
        memberID: String,          // 로그인한 회원의 내부 ID
        installationID: UUID,      // 앱을 설치할 때 한 번 만들어 저장한 값
        accessToken: @escaping () async throws -> String  // 고객사 로그인 토큰
    ) throws {
        verify = try KoreaAITelVerify(
            backend: backend, userScope: memberID, accessToken: accessToken)
        self.installationID = installationID
    }
}
```

iOS 17 이상 iPhone에서 시험합니다. 시뮬레이터에서는 전화를 걸 수 없습니다.

## 4. 010 번호 등록하기

등록 화면에서 아래 정보를 입력받습니다.

- 이름
- 주민등록번호 앞 6자리와 뒤 첫 자리
- 통신사
- 010 번호
- 정보 수집·이용 동의

통신사 목록은 CallerOperator.allCases에 있습니다. 동의 문구는 CallerConsent의 title, text, privacyPolicy를 바꾸지 않고 그대로 보여 줍니다.

인증번호 받기를 누르면 문자를 보냅니다.

```swift
extension CallService {
    func requestCode(
        phoneNumber: String,       // 01012345678
        name: String,              // 홍길동
        birthDate: String,         // 900101
        genderDigit: String,       // 1
        carrier: CallerOperator    // .skt
    ) async throws -> CallerCodeDelivery {
        guard let applicant = CallerApplicant(
            name: name, birthDate: birthDate, genderDigit: genderDigit, carrier: carrier)
        else { throw CallerNumberError.sendFailed }

        // 끝내지 않은 등록이 있으면 정리하고 새로 시작합니다.
        if verify.pendingSessionID != nil { try await verify.cancelCallerNumber() }
        try await verify.beginCallerNumber(phoneNumber)
        return try await verify.sendCallerCode(
            to: applicant, consentVersion: CallerConsent.version)
    }

    func resendCode() async throws -> CallerCodeDelivery {
        try await verify.resendCallerCode()
    }
}
```

반환값의 resendAfter가 지나면 다시 받기 버튼을 켭니다.

사용자가 문자로 받은 6자리를 입력하면 등록을 마칩니다.

```swift
extension CallService {
    func finishRegistration(code: String) async throws -> String {
        let registration = try await verify.completeCallerNumber(code: code)
        return registration.deviceBindingID
    }
}
```

반환된 deviceBindingID를 앱에 저장합니다. 전화를 걸 때마다 필요합니다.

사용자가 등록을 끝내지 않고 화면을 닫으면 cancelCallerNumber()를 호출합니다.

등록 화면에서 지킬 것

- 이름, 주민등록번호, 인증번호는 SDK가 한국AI통신으로 직접 보냅니다. 앱이나 고객사 서버에 저장하지 않고 로그에도 남기지 않습니다.
- 인증번호를 자동으로 다시 보내지 않습니다. 사용자가 다시 받기를 눌렀을 때만 보냅니다.

## 5. 고객사 서버에서 등록 확인하기

앱이 등록을 마치면 고객사 서버가 결과를 직접 확인합니다. 2단계에서 저장한 verificationSessionId로 조회합니다.

```http
GET https://api.koreaaitel.com/v2/verification-sessions/VS_...
Authorization: Bearer API_KEY
X-Verify-App-Id: com.example.phone
X-Verify-User-Id: member-1024
```

응답

```json
{
  "verificationSessionId": "VS_...",
  "appId": "com.example.phone",
  "externalUserId": "member-1024",
  "platform": "ios",
  "policyId": "caller_number",
  "policyVersion": 1,
  "phoneNumber": "010****5678",
  "channel": "carrier_sms",
  "status": "verified",
  "phoneNumberVerified": true,
  "deviceBound": true,
  "deviceBindingId": "DB_...",
  "callerProfileId": "CP_...",
  "expiresAt": "2026-12-23T09:20:00.000Z",
  "verifiedAt": "2026-12-23T09:12:30.000Z"
}
```

status가 verified이면 callerProfileId를 회원 정보에 저장합니다. 고객사 안에서 이 사람을 구분하는 ID입니다. 같은 사람이 번호나 휴대폰을 바꿔 다시 등록해도 같은 ID가 나옵니다.

## 6. 전화 걸기

통화 화면을 먼저 연결합니다. 앱을 열어 둔 채 전화를 걸면 iOS가 통화 화면을 띄우지 않으므로 앱이 보여 줘야 합니다. 앱을 시작할 때 한 번만 호출합니다.

```swift
extension CallService {
    func observeCall(
        onConnecting: @escaping () -> Void,   // 거는 중
        onConnected: @escaping () -> Void,    // 상대방이 받음
        onEnded: @escaping () -> Void         // 통화 끝
    ) {
        calls.onPhaseChange = { phase in
            switch phase {
            case .connecting: onConnecting()
            case .active: onConnected()
            case .idle: onEnded()
            case .incoming: break
            }
        }
    }
}
```

사용자가 통화 버튼을 누르면 허가를 받고 바로 겁니다.

```swift
extension CallService {
    func call(_ number: String, deviceBindingID: String) async throws -> Bool {
        // 처음 한 번 마이크 권한을 묻습니다.
        guard #available(iOS 17.0, *),
            await AVAudioApplication.requestRecordPermission()
        else { return false }

        // 이 통화에만 쓸 수 있는 접속 정보를 받습니다.
        let access = try await verify.authorizeCall(
            to: number, deviceBindingID: deviceBindingID)

        // 받은 정보로 전화를 겁니다.
        let client = VoiceClient(
            credential: VoiceCredential(
                username: access.username,
                password: access.password,
                realm: access.realm,
                webSocketURL: access.webSocketURL,
                iceServers: access.iceServers.map {
                    VoiceIceServer(
                        urls: $0.urls, username: $0.username, credential: $0.credential)
                }),
            instanceID: installationID)
        return calls.startCall(
            to: access.destination, line: access.line, callID: access.callID,
            expiresAt: access.expiresAt, client: client)
    }
}
```

number에는 국내 번호를 숫자만 넣습니다. 예: 01098765432

true가 반환되면 전화를 걸기 시작한 것입니다. 상대방이 받으면 onConnected가 호출됩니다. false이면 마이크 권한이 없거나 이미 통화 중입니다.

접속 정보는 30초 동안 한 번만 쓸 수 있습니다. 저장하지 말고 전화를 걸 때마다 새로 받습니다.

통화 중에 쓰는 기능입니다.

```swift
extension CallService {
    func setMuted(_ on: Bool) { calls.setMuted(on) }

    func setSpeaker(_ on: Bool) throws {
        try AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
    }

    func pressKey(_ key: String) { calls.sendDigits(key) }   // 0~9, *, #

    func hangUp() { calls.end() }
}
```

상대방 전화에는 등록한 010 번호가 표시됩니다. 이 번호를 표시할 수 없으면 다른 번호로 걸지 않고 통화를 끝냅니다.

## 처음부터 끝까지 이어 보기

지금까지 만든 함수를 순서대로 호출하면 됩니다.

```swift
@MainActor
func registerAndCall(
    service: CallService,
    codeFromUser: () async -> String,
    saveBinding: (String) -> Void
) async throws {
    // 앱을 시작할 때 한 번
    service.observeCall(
        onConnecting: { print("거는 중") },
        onConnected: { print("통화 중") },
        onEnded: { print("통화 종료") })

    // 번호를 등록할 때
    _ = try await service.requestCode(
        phoneNumber: "01012345678", name: "홍길동",
        birthDate: "900101", genderDigit: "1", carrier: .skt)
    let deviceBindingID = try await service.finishRegistration(code: await codeFromUser())
    saveBinding(deviceBindingID)

    // 전화를 걸 때마다
    _ = try await service.call("01098765432", deviceBindingID: deviceBindingID)
}
```

## 번호를 다시 등록해야 할 때

등록은 이 기기에서 30일 동안 유효합니다. 아래의 경우 4단계부터 다시 합니다.

- 등록한 지 30일이 지났을 때
- 앱을 다시 설치하거나 휴대폰을 바꿨을 때
- 전화를 걸 때 registrationInvalid 오류가 나왔을 때

앱을 열 때 남은 기간을 확인해 미리 안내할 수 있습니다.

```swift
extension CallService {
    func isRegistered(_ deviceBindingID: String) async throws -> Bool {
        try await verify.getBinding(deviceBindingID).status == .active
    }

    func unregister(_ deviceBindingID: String) async throws {
        try await verify.unbindDevice(deviceBindingID)
    }
}
```

회원이 탈퇴하면 고객사 서버에서 등록 정보를 삭제합니다. 등록한 번호와 기기가 모두 해제됩니다.

```http
DELETE https://api.koreaaitel.com/v2/caller-profiles/CP_...
Authorization: Bearer API_KEY
```

## 오류가 나왔을 때

오류의 localizedDescription을 그대로 사용자에게 보여 주면 됩니다. 아래 오류는 앱에서 따로 처리합니다.

번호를 등록할 때

- sendFailed: 이름, 주민등록번호, 통신사를 다시 입력받습니다.
- sendUnconfirmed: 문자가 갔는지 확인하지 못했습니다. 인증번호 입력칸을 보여 주고 기다립니다.
- codeInvalid: 인증번호를 다시 입력받습니다.
- unconfirmed: 같은 인증번호로 한 번 더 호출합니다.
- expired: 시간이 지났습니다. 처음부터 다시 등록합니다.
- updateRequired: 동의 문구가 바뀌었습니다. SDK를 업데이트합니다.

전화를 걸 때

- registrationInvalid: 저장한 deviceBindingID를 지우고 번호를 다시 등록합니다. 계속되면 팀 ID, 번들 ID, 빌드 종류가 1단계에서 알려 준 값과 같은지 확인합니다.
- destinationNotAllowed: 국내 번호인지 확인합니다.
- clockInvalid: iPhone의 자동 날짜 설정을 켜도록 안내합니다.

공통

- unauthorized: 로그인 상태와 고객사 서버의 API 키를 확인합니다.
- notEnabled, unavailable: 1단계 등록이 끝났는지 한국AI통신에 확인합니다.
- limited: 잠시 뒤 다시 시도합니다.

## 출시하기 전에

1. SKT, KT, LG유플러스 휴대폰으로 걸어 010 번호가 표시되는지 확인합니다.
2. 와이파이와 셀룰러에서 양쪽 소리가 모두 들리는지 확인합니다. 회사 와이파이가 5063 포트를 막으면 전화가 걸리지 않습니다.
3. 어느 쪽이 먼저 끊어도 통화가 바로 끝나는지 확인합니다.
4. TestFlight나 App Store에 올리기 전에 한국AI통신에 production 등록을 요청합니다.

바로 실행해 볼 수 있는 앱과 서버는 이 저장소의 Examples/PhoneSample 폴더에 있습니다.
