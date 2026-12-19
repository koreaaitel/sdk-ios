# KoreaAITelVerify for iOS · 0.3.0

Swift 6 · iOS 16 이상. 실제 인증은 승인된 시험 계정과 앱으로 제한됩니다.

사용자가 직접 보낸 인증 문자의 발신번호와 앱 설치 키의 서명을 서버에서 확인합니다. 번호 명의자 확인(CI), 동일 SIM 또는 동일 단말에서의 문자 발송을 보장하지 않습니다. 전화 발신이나 발신번호 표시 권한을 부여하지 않습니다.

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

## 샘플과 테스트

```sh
swift test --package-path Verify
cd Examples/VerifySample
xcodegen generate
open VerifySample.xcodeproj
```

[샘플](../Examples/VerifySample/App/Sample.swift)은 기본 설정에서 외부 요청을 차단합니다. 실제 인증은 예제 주소와 토큰 공급자를 고객사 서버 및 로그인 구현으로 교체한 뒤 활성화된 환경에서 시험합니다. iPhone 실행 시 개발 팀과 고유 번들 ID를 설정합니다. Test 동작은 모의 HTTP 응답을 사용하며 실기기에서는 Secure Enclave 서명도 확인합니다. 실제 문자 발송은 사용자가 승인해야 합니다.

## 본인번호 통화 확인 · iPhone 개발 미리보기

이 기능은 이 브랜치에서 시험할 수 있습니다. 출시된 0.3.0에는 포함되지 않습니다. 앱 서버는 로그인한 사용자의 등록만 관리합니다. 확인 화면의 결과로 실제 통화를 시작할 수 없습니다.

1. [VoiceSample](../Examples/VoiceSample/VoiceSample/CallerPreview.swift)의 서버 주소와 사용자별 로그인 토큰 공급자를 설정합니다. 로그아웃하거나 계정을 바꿀 때는 해당 사용자의 클라이언트와 화면 상태를 폐기합니다.
2. 번호 인증 후 받은 기기 연결 ID로 등록합니다. [서버 예제](../Examples/CallerBackend/registrations.mjs)의 인증 함수와 조직별 권한 조회 함수를 구현하세요. 공용 070은 로그인 사용자의 배정 정보에서 가져옵니다. 앱에는 서비스 키를 넣지 않습니다.
3. 실제 070 착신이 연결된 동안에만 VoiceCallKit의 연결 ID를 전달합니다. 연결이 바뀌거나 끊어지면 화면을 닫습니다. 이 ID만으로 사용자의 동의나 회선 소유가 증명되지 않습니다.

```swift
let entry = try await client.registerCaller(deviceBindingID: bindingID)
let current = try await client.getCallerRegistration(entry.registrationId)
if current.status == .active, let mediaID = callKit.connectedIncomingCallID {
    let screen = CallConfirmationView(
        client: client, registrationID: current.registrationId,
        destination: destination, mediaID: mediaID
    ) { result in
        // 취소, 만료, 차단 또는 독립 승인 미확인으로 종료됩니다.
        showReviewResult(result)
    }
    presentReview(screen)
}
```

| 고객사 서버 경로 | SDK 함수 |
|---|---|
| POST /v2/caller-registrations | registerCaller(deviceBindingID:) |
| GET /v2/caller-registrations/{id} | getCallerRegistration(_:) |
| POST /v2/caller-registrations/{id}/suspend | suspendCaller(_:) |
| DELETE /v2/caller-registrations/{id} | revokeCaller(_:) |

계정에 허용된 서버 키로 요청하고 앱과 사용자 헤더를 서버에서 설정하세요. 요청 본문의 deviceBindingId에 서버가 sharedNumber를 추가합니다. 동일한 활성 등록을 다시 요청하면 기존 등록 ID를 반환합니다. 중지된 등록은 해제 후 새 인증으로 등록합니다. 401·403은 로그인 및 서버 권한, 404는 기능 활성화, 409는 기기 연결과 번호 배정을 확인하세요. 결과를 받지 못한 요청은 상태를 먼저 조회합니다. 통화 확인을 자동 재시도하거나 일반 SIP 발신으로 대체하지 않습니다.
