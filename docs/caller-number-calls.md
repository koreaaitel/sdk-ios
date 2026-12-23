# 010 번호로 전화 걸기: 처음부터 끝까지

사용자가 본인 010 번호를 등록하고, 앱에서 그 번호로 전화를 거는 전체 과정입니다. 아래 순서대로 호출하면 통화까지 연결됩니다.

화면은 앱에서 직접 만듭니다. SDK는 기능만 제공합니다. 동작하는 전체 코드는 [010 전화 예제](../Examples/PhoneSample/README.md)에 있습니다.

## 전체 순서

| 순서 | 어디서 | 호출 | 결과 |
| --- | --- | --- | --- |
| 1 | 한국AI통신 | 앱과 070 번호 등록 | 이 앱의 010 발신이 열림 |
| 2 | 고객사 서버 | 요청 전달 경로 만들기 | 앱이 API 키 없이 등록을 시작할 수 있음 |
| 3 | 앱 | SDK 설치와 권한 설정 | |
| 4 | 앱 | `KoreaAITelVerify`, `VoiceCallKit` 만들기 | |
| 5 | 앱 | `beginCallerNumber` | 등록 시작 |
| 6 | 앱 | `sendCallerCode` | 사용자에게 인증번호 문자 발송 |
| 7 | 앱 | `completeCallerNumber` | `deviceBindingID` |
| 8 | 고객사 서버 | `GET /v2/verification-sessions/{id}` | 회원과 `callerProfileId` 연결 |
| 9 | 앱 | `authorizeCall` | 한 통화만 쓸 수 있는 접속 정보 |
| 10 | 앱 | `startCall` | 전화가 걸림 |
| 11 | 앱 | `onPhaseChange`, `end` | 통화 화면 표시와 종료 |

1~4는 처음 한 번, 5~8은 사용자마다 번호를 등록할 때, 9~11은 전화를 걸 때마다 합니다.

## 1. 앱 등록 요청하기

한국AI통신에 아래 정보를 알려 주세요.

| 정보 | 예 |
| --- | --- |
| Apple 팀 ID와 번들 ID | `ABCDE12345.com.example.phone` |
| 빌드 종류 | Xcode로 직접 설치하면 development, TestFlight와 App Store는 production |
| 앱 ID | `com.example.phone`. 고객사 서버가 2번에서 `appId`로 보냅니다. |
| 통화에 사용할 070 번호 | 계정에 발급된 번호 하나 |

등록한 앱만 전화를 걸 수 있습니다. 070 번호는 앱마다 하나로 고정되고 모든 사용자의 통화가 이 번호로 기록됩니다. 앱 코드에는 이 번호를 넣지 않습니다.

## 2. 고객사 서버 만들기

앱은 한국AI통신 API 키를 갖지 않습니다. 앱이 고객사 서버에 요청하면, 서버가 로그인한 회원을 확인하고 API 키를 붙여 `https://api.koreaaitel.com`으로 전달합니다.

| 앱이 부르는 경로 | 서버가 추가하는 값 |
| --- | --- |
| `POST /v2/verification-sessions` | 본문에 `appId`, `externalUserId` |
| `GET`, `DELETE /v2/verification-sessions/{id}` | 헤더 `X-Verify-App-Id`, `X-Verify-User-Id` |
| `GET`, `DELETE /v2/device-bindings/{id}` | 헤더 `X-Verify-App-Id`, `X-Verify-User-Id` |

`externalUserId`는 고객사의 회원 ID입니다. 전화번호나 이메일 대신 바뀌지 않는 내부 ID를 사용합니다. 앱이 보낸 회원 ID를 믿지 말고 로그인 정보에서 찾습니다.

등록을 시작할 때 서버가 보내는 요청은 다음과 같습니다. `phoneNumber`, `platform`, `keyFingerprint`, `idempotencyKey`, `policyId`는 앱이 보낸 값을 그대로 사용합니다.

```http
POST /v2/verification-sessions
Authorization: Bearer <API_KEY>
Content-Type: application/json

{
  "appId": "com.example.phone",
  "externalUserId": "member-1024",
  "policyId": "caller_number",
  "phoneNumber": "01012345678",
  "platform": "ios",
  "keyFingerprint": "<앱이 보낸 값>",
  "idempotencyKey": "<앱이 보낸 값>"
}
```

응답의 상태 코드, 본문, `Retry-After` 헤더를 앱에 그대로 돌려줍니다. 서버는 응답의 `verificationSessionId`를 회원과 함께 저장합니다. 8번에서 사용합니다. `sessionToken`과 전화번호는 로그에 남기지 않습니다.

바로 실행할 수 있는 서버는 [server.mjs](../Examples/PhoneSample/Server/server.mjs)에 있습니다.

## 3. 앱에 SDK 넣기

1. Xcode에서 `https://github.com/koreaaitel/sdk-ios.git` 패키지를 추가합니다. 버전은 한국AI통신이 안내한 값을 사용합니다.
2. 앱 타깃에 `KoreaAITelVerify`와 `KoreaAITelVoice`를 연결합니다.
3. **Signing & Capabilities**에서 **App Attest**와 **Background Modes → Audio, Voice over IP**를 켭니다.
4. Info.plist에 `NSMicrophoneUsageDescription`과 `NSCameraUsageDescription`을 적습니다. 카메라는 사용하지 않지만 WebRTC에 관련 코드가 들어 있어 필요합니다.

iOS 16 이상에서 동작합니다. 시뮬레이터에서는 전화를 걸 수 없습니다.

## 4. SDK 준비하기

로그인한 뒤 한 번 만들고 앱이 실행되는 동안 유지합니다. 로그아웃하면 버리고, 다른 회원이 로그인하면 새로 만듭니다.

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

    /// - backend: 고객사 서버의 HTTPS 주소
    /// - memberID: 로그인한 회원의 내부 ID
    /// - accessToken: 고객사 서버에 보낼 로그인 토큰
    /// - installationID: 앱 설치마다 한 번 만들어 저장한 UUID
    init(
        backend: URL, memberID: String, installationID: UUID,
        accessToken: @escaping () async throws -> String
    ) throws {
        verify = try KoreaAITelVerify(
            backend: backend, userScope: memberID, accessToken: accessToken)
        self.installationID = installationID
    }
}
```

## 5. 번호 등록 시작하기

사용자에게 이름, 주민등록번호 앞 6자리와 뒤 첫 자리, 통신사, 010 번호를 입력받고 동의를 받습니다. 동의 문구는 `CallerConsent.title`, `text`, `privacyPolicy`를 그대로 보여 줍니다.

```swift
extension CallService {
    func startRegistration(phoneNumber: String) async throws {
        // 이전에 끝내지 않은 등록이 있으면 먼저 정리합니다.
        if verify.pendingSessionID != nil { try await verify.cancelCallerNumber() }
        try await verify.beginCallerNumber(phoneNumber)
    }
}
```

앱이 고객사 서버를 거쳐 한국AI통신에 등록을 시작합니다. `phoneNumber`는 `01012345678`처럼 숫자만 넣습니다.

## 6. 인증번호 보내기

```swift
extension CallService {
    /// 입력 형식이 잘못되면 nil을 반환합니다.
    func sendCode(
        name: String, birthDate: String, genderDigit: String, carrier: CallerOperator
    ) async throws -> CallerCodeDelivery? {
        guard let applicant = CallerApplicant(
            name: name, birthDate: birthDate, genderDigit: genderDigit, carrier: carrier)
        else { return nil }
        return try await verify.sendCallerCode(
            to: applicant, consentVersion: CallerConsent.version)
    }

    func resendCode() async throws -> CallerCodeDelivery {
        try await verify.resendCallerCode()
    }
}
```

입력한 정보는 고객사 서버를 거치지 않고 한국AI통신으로 바로 갑니다. 앱에서도 저장하거나 로그에 남기지 않습니다.

- 통신사 목록은 `CallerOperator.allCases`, 표시할 이름은 `title`입니다.
- 다시 보내기 버튼은 `resendAfter`가 지난 뒤에 켭니다.
- `CallerNumberError.sendUnconfirmed`가 오면 문자가 갔는지 알 수 없는 상태입니다. 자동으로 다시 보내지 말고 인증번호 입력칸을 보여 줍니다.

## 7. 등록 마치기

```swift
extension CallService {
    func finishRegistration(code: String) async throws -> String {
        let registration = try await verify.completeCallerNumber(code: code)
        return registration.deviceBindingID
    }
}
```

`deviceBindingID`를 앱에 저장합니다. 전화를 걸 때마다 사용합니다. 이 값만으로는 다른 기기에서 전화를 걸 수 없습니다.

- `codeInvalid`: 인증번호를 다시 입력받습니다.
- `unconfirmed`: 결과를 알 수 없습니다. 같은 인증번호로 다시 호출합니다.
- 사용자가 등록 화면을 닫으면 `verify.cancelCallerNumber()`를 호출합니다.

## 8. 고객사 서버에서 등록 확인하기

앱이 보낸 결과만 믿지 않고 서버가 직접 확인합니다. 2번에서 저장한 `verificationSessionId`로 조회합니다.

```http
GET /v2/verification-sessions/VS_…
Authorization: Bearer <API_KEY>
X-Verify-App-Id: com.example.phone
X-Verify-User-Id: member-1024
```

```json
{
  "verificationSessionId": "VS_…",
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
  "deviceBindingId": "DB_…",
  "callerProfileId": "CP_…",
  "expiresAt": "2026-12-23T09:20:00.000Z",
  "verifiedAt": "2026-12-23T09:12:30.000Z"
}
```

`status`가 `verified`이면 `callerProfileId`를 회원에 저장합니다. 같은 사람은 번호나 기기가 바뀌어도 고객사 안에서 같은 `callerProfileId`를 받습니다. 이름, 생년월일, CI는 제공하지 않습니다.

앱에서 등록 완료를 알릴 때 조회하거나, 웹훅 `verification_session.verified`를 받아 조회합니다.

## 9. 전화 걸기 허가받기

사용자가 통화 버튼을 누르면 마이크 권한을 확인하고 허가를 받습니다. 전화를 걸 때마다 새로 받습니다.

```swift
extension CallService {
    func authorize(_ destination: String, deviceBindingID: String) async throws -> CallerCallAccess? {
        // iOS 17 이상. iOS 16은 AVAudioSession의 requestRecordPermission을 사용합니다.
        guard #available(iOS 17.0, *), await AVAudioApplication.requestRecordPermission()
        else { return nil }
        return try await verify.authorizeCall(
            to: destination, deviceBindingID: deviceBindingID)
    }
}
```

`destination`은 숫자만 있는 국내 번호입니다. SDK가 등록한 기기와 앱이 맞는지 서버에서 확인받고, 이 통화에만 쓸 수 있는 접속 정보를 돌려줍니다. 30초 안에 10번을 호출합니다. 접속 정보는 저장하지 않습니다.

`maskedCaller`는 상대방에게 표시될 번호입니다. 통화 화면에 보여 줄 수 있습니다.

## 10. 전화 걸기

```swift
extension CallService {
    func start(_ access: CallerCallAccess) -> Bool {
        let client = VoiceClient(
            credential: VoiceCredential(
                username: access.username, password: access.password, realm: access.realm,
                webSocketURL: access.webSocketURL,
                iceServers: access.iceServers.map {
                    VoiceIceServer(urls: $0.urls, username: $0.username, credential: $0.credential)
                }),
            instanceID: installationID)
        return calls.startCall(
            to: access.destination, line: access.line, callID: access.callID,
            expiresAt: access.expiresAt, client: client)
    }
}
```

`false`가 오면 이미 통화 중이거나, 마이크 권한이 없거나, 허가 시간이 지난 것입니다. 9번부터 다시 합니다.

`true`는 전화를 걸기 시작했다는 뜻입니다. 상대방이 받았는지는 11번에서 확인합니다.

## 11. 통화 화면과 종료

앱을 열어 둔 채 전화를 걸면 iOS가 통화 화면을 띄우지 않습니다. 앱에서 통화 화면을 보여 줍니다.

```swift
extension CallService {
    /// 전화를 걸기 전에 한 번 연결합니다.
    func observe(
        connecting: @escaping () -> Void, connected: @escaping () -> Void,
        ended: @escaping () -> Void
    ) {
        calls.onPhaseChange = { phase in
            switch phase {
            case .connecting: connecting()
            case .active: connected()
            case .idle: ended()
            case .incoming: break
            }
        }
    }

    func mute(_ on: Bool) { calls.setMuted(on) }
    func press(_ digit: String) { calls.sendDigits(digit) }
    func speaker(_ on: Bool) throws {
        try AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
    }
    func hangUp() { calls.end() }
}
```

통화 시간은 `active`가 된 때부터 셉니다. 어느 쪽이 먼저 끊어도 `idle`이 됩니다. 끝난 이유를 화면에 보여 주려면 `calls.onEvent`로 받은 마지막 문구를 사용합니다.

등록한 010 번호를 표시할 수 없으면 다른 번호로 걸지 않고 통화를 끝냅니다.

## 순서대로 이어 붙이면

```swift
@MainActor
func registerAndCall(
    service: CallService, askCode: () async -> String,
    saveBinding: (String) -> Void
) async throws {
    // 번호 등록: 사용자마다 처음 한 번
    try await service.startRegistration(phoneNumber: "01012345678")
    guard try await service.sendCode(
        name: "홍길동", birthDate: "900101", genderDigit: "1", carrier: .skt) != nil
    else { return }
    let binding = try await service.finishRegistration(code: await askCode())
    saveBinding(binding)

    // 전화 걸기: 통화할 때마다
    service.observe(
        connecting: { print("거는 중") }, connected: { print("통화 중") }, ended: { print("종료") })
    guard let access = try await service.authorize("01098765432", deviceBindingID: binding),
        service.start(access)
    else { return }
}
```

## 등록이 끝나는 경우

번호 등록은 이 기기에서 30일 동안 유효합니다. 아래의 경우 5번부터 다시 등록합니다.

- 등록한 지 30일이 지났을 때
- 앱을 지우고 다시 설치했거나 휴대폰을 바꿨을 때
- 전화를 걸 때 `CallerNumberError.registrationInvalid`가 왔을 때

앱을 열 때 `verify.getBinding(deviceBindingID)`로 `status`와 `expiresAt`을 확인하면 만료 전에 미리 안내할 수 있습니다.

| 하고 싶은 일 | 호출 |
| --- | --- |
| 이 기기만 해제 | 앱에서 `verify.unbindDevice(deviceBindingID)` |
| 회원 탈퇴 등으로 등록한 번호와 기기 모두 삭제 | 고객사 서버에서 `DELETE /v2/caller-profiles/{callerProfileId}` |

## 오류 처리

모든 오류는 `localizedDescription`에 사용자에게 보여 줄 문구가 들어 있습니다. 아래는 앱이 따로 처리해야 하는 오류입니다.

| 단계 | 오류 | 할 일 |
| --- | --- | --- |
| 5~7 | `VerifyError.unauthorized` | 로그인 상태와 고객사 서버의 API 키를 확인합니다. |
| 5~7 | `VerifyError.expired` | 인증 시간이 지났습니다. 5번부터 다시 합니다. |
| 5~9 | `CallerNumberError.notEnabled`, `unavailable` | 1번 등록이 끝났는지 한국AI통신에 확인합니다. |
| 6 | `CallerNumberError.sendFailed` | 이름, 주민등록번호, 통신사를 다시 입력받습니다. |
| 6 | `CallerNumberError.sendUnconfirmed` | 인증번호 입력칸을 보여 줍니다. 자동으로 다시 보내지 않습니다. |
| 6 | `CallerNumberError.updateRequired` | 동의 문구가 바뀌었습니다. SDK를 업데이트합니다. |
| 7 | `CallerNumberError.codeInvalid` | 인증번호를 다시 입력받습니다. |
| 7 | `CallerNumberError.unconfirmed` | 같은 인증번호로 다시 호출합니다. |
| 9 | `CallerNumberError.registrationInvalid` | 저장한 `deviceBindingID`를 지우고 5번부터 다시 합니다. 계속되면 팀 ID, 번들 ID, 빌드 종류가 1번에서 등록한 값과 같은지 확인합니다. |
| 9 | `CallerNumberError.destinationNotAllowed` | 국내 번호인지 확인합니다. |
| 9 | `CallerNumberError.clockInvalid` | iPhone의 자동 날짜 설정을 켜도록 안내합니다. |
| 모두 | `VerifyError.limited` | 안내된 시간이 지난 뒤 다시 합니다. |

## 출시 전에 확인하기

- [ ] 여러 통신사의 휴대폰으로 걸어 화면에 010 번호가 표시되는지 확인했습니다.
- [ ] 와이파이와 셀룰러에서 양쪽 소리가 들립니다. iPhone은 통화 서버의 5063 포트로 연결하므로 일부 회사 와이파이에서는 막힐 수 있습니다.
- [ ] 어느 쪽이 끊어도 양쪽 통화가 바로 끝납니다.
- [ ] 이름, 주민등록번호, 인증번호, 토큰이 앱과 서버 로그에 남지 않습니다.
- [ ] TestFlight나 App Store 빌드용으로 production 등록을 요청했습니다.
