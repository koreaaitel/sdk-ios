# KoreaAITelVerify for iOS · 0.3.0

Swift 6 · iOS 16 이상. 실제 인증은 승인된 시험 계정과 앱으로 제한됩니다.

기본형은 사용자가 직접 보낸 인증 문자의 발신번호와 앱 설치 키의 서명을 서버에서 확인합니다. 번호 명의자 확인(CI), 동일 SIM 또는 동일 단말에서의 문자 발송을 보장하지 않습니다. 전화 발신이나 발신번호 표시 권한을 부여하지 않습니다.

## 설치

`https://github.com/koreaaitel/sdk-ios.git`의 0.3.0 버전을 Xcode 패키지로 추가하고 앱 타깃에서 `KoreaAITelVerify` 제품을 선택합니다. WebRTC 의존성 해석까지 제외하려면 저장소를 체크아웃하고 `Verify/` 폴더를 로컬 Swift 패키지로 추가합니다. 두 방법 중 하나만 사용합니다.

## 앱 연동

로그인한 사용자별로 클라이언트 하나를 유지합니다. 다음은 고객사 앱이 로그인 상태와 HTTPS 서버 주소를 제공하는 경우의 예입니다.

```swift
import SwiftUI
import KoreaAITelVerify

@MainActor
func verificationScreen(
    backend: URL,
    userScope: String,
    userToken: @escaping () async throws -> String,
    bindingID: String?,
    onChange: @escaping (String?) -> Void
) throws -> some View {
    let client = try KoreaAITelVerify(
        backend: backend, userScope: userScope, accessToken: userToken
    )
    return VerificationView(client: client, bindingID: bindingID, onBindingChange: onChange)
}
```

- 앱이 신뢰하는 고정 HTTPS 주소와 현재 로그인 세션의 액세스 토큰을 사용합니다. 계정 API 키를 앱에 넣지 않습니다.
- `userScope`는 앱·사용자별로 안정적인 불투명 식별자입니다. 로그아웃 시 진행 중인 요청을 취소하고 클라이언트와 화면을 폐기합니다. 다른 사용자 토큰으로 교체하지 않습니다.
- 연결 ID는 로그인한 사용자의 서버 기록에서 복원합니다. 화면 콜백은 UI 갱신에만 사용합니다. 권한 결정 전에 고객사 서버가 직접 등록 및 재검증 결과를 확인합니다.
- 기기 키는 Secure Enclave에서 생성하고 백업에서 제외된 앱 저장소에 보호된 형태로 보관합니다. 키를 잃으면 새 번호 인증이 필요합니다.

## 고객사 서버 계약

SDK는 backend 경로 뒤에 아래 경로를 추가합니다. 고객사 서버에서 로그인과 소유권을 확인하고 한국AI통신 계정 인증으로 요청을 전달합니다. 허용한 경로와 필드만 전달하고 사용자 입력으로 앱이나 사용자 범위를 지정하지 않습니다. JSON 응답과 HTTP 상태, Retry-After를 유지합니다. 인증 응답을 캐시하거나 번호·토큰·인증 문자·서명을 로깅하지 않습니다.

| 경로 | 동작 |
| --- | --- |
| POST /v2/verification-sessions | 앱의 phoneNumber, platform, keyFingerprint, idempotencyKey에 서버가 결정한 appId, externalUserId를 추가합니다. |
| GET 또는 DELETE /v2/verification-sessions/{id} | 상태 조회 또는 취소 |
| GET 또는 DELETE /v2/device-bindings/{id} | 연결 조회 또는 해제 |
| POST /v2/device-bindings/{id}/challenges | 재검증 요청 |
| POST /v2/device-bindings/{id}/challenges/{challengeId}/verify | challenge와 signature 제출 |

생성을 제외한 요청은 서버가 X-Verify-App-Id와 X-Verify-User-Id를 설정합니다. 새 세션 응답의 sessionToken은 SDK가 한국AI통신의 start와 complete에만 직접 사용합니다. 중복 생성으로 ID만 반환되면 상태를 조회합니다.

## 화면을 직접 구현할 때

1. `verifyPhoneNumber(_:idempotencyKey:)`가 설치 키 지문을 준비하고 세션을 만듭니다. 동일한 생성 요청을 재시도할 때는 같은 UUID를 사용합니다.
2. 반환된 요청을 `SMSComposer`로 표시합니다. 사용자가 발신 회선을 선택하고 직접 전송합니다. 취소하거나 실패하면 `cancelVerification(_:)`을 호출합니다.
3. 전송 결과가 sent인 경우에만 `completeVerification()`을 호출합니다. 서버가 pending이면 2초 간격으로 확인합니다. 연결이 끊기면 `getVerification(_:)`으로 상태를 확인합니다. 세션 ID는 `pendingSessionID`로 조회할 수 있습니다. 앱 종료로 토큰을 잃으면 고객사 서버에서 상태를 복원하고 미완료 세션은 취소 후 다시 시작합니다.
4. 등록 후 `getBinding(_:)`, `verifyBinding(_:)`, `unbindDevice(_:)`에 연결 ID를 전달합니다. 해제 후 다시 등록하려면 새 번호 인증이 필요합니다.

## 010 발신번호 등록

010 번호로 전화를 걸기 전에 사용자가 그 번호의 주인인지 확인하고 이 기기를 등록합니다. 010 발신을 사용하도록 승인된 계정에서만 동작합니다. 웹 창이나 통신사 앱을 열지 않고 앱 안에서 진행합니다. 본인인증 결과를 회원가입이나 성인 확인에 사용할 수 없습니다.

화면은 앱에서 직접 만듭니다. SDK는 순서와 오류 처리를 함수로 제공합니다. [예제 화면](../Examples/PhoneSample/App/RegisterNumber.swift)을 가져가 고쳐 써도 됩니다.

```swift
// 1. 등록할 번호로 시작합니다.
try await client.beginCallerNumber("01012345678")

// 2. 동의를 받은 뒤 인증번호를 요청합니다. 입력 형식이 잘못되면 applicant가 nil입니다.
guard let applicant = CallerApplicant(
    name: name, birthDate: birthDate, genderDigit: genderDigit, carrier: .skt) else { return }
let delivery = try await client.sendCallerCode(
    to: applicant, consentVersion: CallerConsent.version)

// 3. 문자로 받은 6자리로 등록을 마칩니다.
let registration = try await client.completeCallerNumber(code: code)
saveBinding(registration.deviceBindingID)
```

### 화면에 필요한 것

| 입력 | 형식 |
| --- | --- |
| 이름 | 50자 이하 |
| 주민등록번호 | 앞 6자리와 뒤 첫 자리만. 나머지는 받지 않습니다. |
| 통신사 | `CallerOperator.allCases`와 `title` |
| 휴대폰 번호 | 010으로 시작하는 11자리 |
| 동의 | `CallerConsent.title`, `text`, `privacyPolicy` |
| 인증번호 | 6자리. `textContentType(.oneTimeCode)`를 쓰면 문자에서 자동으로 채워집니다. |

### 꼭 지킬 것

- **동의 문구는 바꾸지 않습니다.** `CallerConsent.text`를 그대로 보여 주고 동의를 받은 뒤, 그 문구의 `CallerConsent.version`을 `sendCallerCode`에 전달합니다. 디자인은 자유입니다.
- **입력값을 남기지 않습니다.** 이름, 주민등록번호 앞 7자리, 인증번호는 SDK가 한국AI통신으로 직접 보냅니다. 고객사 서버, 로그, 분석 도구에 보내거나 저장하지 않습니다.
- **인증번호를 자동으로 다시 보내지 않습니다.** `sendUnconfirmed`는 문자가 갔는지 알 수 없다는 뜻입니다. 인증번호 입력칸을 보여 주고, 사용자가 누를 때만 `resendCallerCode()`를 호출합니다. 다시 보내기는 `delivery.resendAfter` 이후에 가능합니다.

### 오류와 종료

- `codeInvalid`: 인증번호를 다시 입력받습니다.
- `unconfirmed`: 결과를 알 수 없습니다. 같은 인증번호로 다시 호출해도 됩니다.
- 오류 뒤 `pendingSessionID`가 nil이면 인증이 끝난 상태입니다. 처음 입력 화면으로 돌아갑니다.
- 번호나 정보를 바꾸거나 화면을 닫으면 `cancelCallerNumber()`를 호출합니다.
- 나머지는 `errorDescription`을 보여 주면 됩니다.

### 고객사 서버

- `POST /v2/verification-sessions`의 `policyId`는 서버가 `caller_number`로 정합니다. 완료 후 `GET /v2/verification-sessions/{id}`로 `status`와 `callerProfileId`를 확인해 회원과 연결합니다. 앱이 보낸 결과만으로 등록 여부를 판단하지 않습니다.
- 해외에서도 인증 문자를 받아야 하므로 기존 010 회선이 켜져 있어야 합니다.

Debug 빌드에서는 `KoreaAITelVerify.callerNumberDemo()`로 외부 요청 없이 화면을 확인할 수 있습니다.

## 등록한 010 번호로 전화 걸기

통화할 때마다 서버가 등록 상태와 앱을 확인하고 한 통화만 쓸 수 있는 접속 정보를 발급합니다. 상대에게 표시할 번호는 서버가 정합니다. 국내 번호로만 걸 수 있습니다.

```swift
// 사용자가 통화 버튼을 누른 때 호출합니다.
let access = try await verify.authorizeCall(to: "01012345678", deviceBindingID: bindingID)
let client = VoiceClient(
    credential: VoiceCredential(
        username: access.username, password: access.password, realm: access.realm,
        webSocketURL: access.webSocketURL,
        iceServers: access.iceServers.map {
            VoiceIceServer(urls: $0.urls, username: $0.username, credential: $0.credential)
        }),
    instanceID: installationID)
let started = callKit.startCall(
    to: access.destination, line: access.line, callID: access.callID,
    expiresAt: access.expiresAt, client: client)
```

- 앱 타깃에 App Attest 기능을 추가하고 한국AI통신에 앱 ID(팀 ID와 번들 ID)를 알려 주세요. 시뮬레이터에서는 걸 수 없습니다.
- `VoiceCallKit` 하나로 착신과 발신을 함께 처리합니다. 발신이 끝나면 착신용 클라이언트로 돌아갑니다.
- `CallerNumberError.registrationInvalid`가 오면 번호를 다시 등록합니다.
- 접속 정보는 저장하지 않습니다. 30초 안에 시작하지 않으면 다시 받습니다.

처음부터 통화까지의 호출 순서는 [010 번호로 전화 걸기](../docs/caller-number-calls.md)에, 동작하는 앱은 [010 전화 예제](../Examples/PhoneSample/README.md)에 있습니다.

## 샘플과 테스트

```sh
swift test --package-path Verify
cd Examples/VerifySample
xcodegen generate
open VerifySample.xcodeproj
```

[샘플](../Examples/VerifySample/App/Sample.swift)은 기본 설정에서 외부 요청을 차단합니다. 실제 인증은 예제 주소와 토큰 공급자를 고객사 서버 및 로그인 구현으로 교체한 뒤 활성화된 환경에서 시험합니다. iPhone 실행 시 개발 팀과 고유 번들 ID를 설정합니다. Test 동작은 모의 HTTP 응답을 사용하며 실기기에서는 Secure Enclave 서명도 확인합니다. 실제 문자 발송은 사용자가 승인해야 합니다.
