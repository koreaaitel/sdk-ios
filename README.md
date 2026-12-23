# KoreaAITel iOS SDK

한국AI통신 전화를 iPhone 앱에 넣는 SDK입니다.

- 사용자의 010 번호로 전화 걸기: [연동 문서](docs/caller-number-calls.md), [예제 앱](Examples/PhoneSample/README.md)
- 070 번호로 걸려 온 전화 받기: 이 문서의 아래 내용

`KoreaAITelVerify`는 번호 등록과 통화 허가를, `KoreaAITelVoice`는 통화를 맡습니다. 한국AI통신에 등록한 계정과 앱에서만 동작합니다.

**v0.4.0 Preview** · Swift 6 · iOS 15 이상 · MIT

한국AI통신 070 번호로 걸려 온 전화를 iPhone 앱에서 받는 Swift 패키지입니다. 앱이 PushKit으로 받은 푸시를 전달하면 SDK가 CallKit, SIP 등록과 WebRTC 음성을 처리합니다. 이 가이드에서 발급하는 기기 자격은 **착신 전용**입니다.

[시뮬레이터 예제](Examples/VoiceSample/README.md) · [앱 서버 연동](docs/integration.md) · [공개 API 소스](Sources/KoreaAITelVoice/Public)

> 프리뷰에서는 API가 바뀔 수 있습니다. 실제 착신은 계정과 회선에 해당 기능이 활성화되고 앱의 APNs 발송 자격이 등록되어 있어야 합니다. 시뮬레이터에서는 화면 흐름과 SDK를 시험할 수 있습니다. 실기기 푸시 전달과 백그라운드 착신은 별도 검증이 필요합니다.

## 설치

Xcode 16 이상에서 **File → Add Package Dependencies**를 열고 `https://github.com/koreaaitel/sdk-ios.git`를 입력합니다. 버전 **0.4.0**(태그 `v0.4.0`)을 선택하고 앱 타깃에 **KoreaAITelVoice**를 추가합니다.

`Package.swift`를 쓰는 앱에서는 다음 의존성을 등록합니다.

```swift
dependencies: [
    .package(url: "https://github.com/koreaaitel/sdk-ios.git", exact: "0.4.0")
]
```

앱 타깃의 `dependencies`에 다음 제품을 추가합니다.

```swift
.product(name: "KoreaAITelVoice", package: "sdk-ios")
```

Swift Package Manager가 WebRTC 156.0.0을 함께 가져옵니다. 앱에 다른 WebRTC 바이너리가 있다면 중복으로 연결되지 않도록 의존성을 확인하세요.

## 먼저 화면을 확인하려면

이 저장소를 내려받고 [예제 앱](Examples/VoiceSample/README.md)을 실행합니다. 예제는 iOS 17 이상과 XcodeGen이 필요합니다. 시뮬레이터에서는 계정이나 마이크 없이 받기, 거절, 종료, 발신자 취소를 확인할 수 있습니다.

## 앱에 연결하기

### 1. 앱 서버와 서명 준비

- 앱 서버가 로그인한 사용자의 회선 권한을 확인한 뒤 [설치별 기기 자격을 발급](docs/integration.md)합니다. 앱은 설치 UUID를 한 번 생성하고 같은 설치에서 계속 사용합니다.
- 앱 서버는 해당 기기의 `number`, `sip`, `push`만 앱에 전달합니다. 계정 API 키와 APNs 서명 키는 서버에서만 관리합니다. 앱은 설치 자격과 VoIP 토큰을 Keychain에 보관합니다.
- Xcode에 **Push Notifications**와 **Background Modes → Voice over IP, Audio**를 설정합니다. 서명한 번들 ID와 APNs 환경을 서버 설정과 일치시킵니다.
- 마이크 사용 목적을 `NSMicrophoneUsageDescription`에 적고 사용자가 착신을 켤 때 권한을 받습니다. 예제에는 WebRTC 바이너리의 영상 관련 코드 때문에 `NSCameraUsageDescription`도 포함했습니다. 예제는 카메라를 열지 않습니다.

### 2. 설치 자격을 복원하고 등록하기

앱이 시작할 때 메인 액터에서 `let calls = VoiceCallKit()`과 `PKPushRegistry(queue: .main)`를 준비합니다. PushKit 델리게이트를 설정한 뒤 `desiredPushTypes = [.voIP]`로 지정합니다. 아래 코드는 앱 서버에서 받은 응답을 복원하고 PushKit 토큰을 등록하는 최소 예제입니다. 반환한 클라이언트와 VoiceCallKit, PushKit 객체를 앱에서 계속 보관하세요.

```swift
import Foundation
import KoreaAITelVoice

@MainActor
func restoreClient(
    data: Data,
    installationID: UUID,
    savedVoIPToken: Data?,
    calls: VoiceCallKit,
    iceServers: [VoiceIceServer] = []
) throws -> (VoiceDeviceRegistration, VoiceClient) {
    let device = try JSONDecoder().decode(VoiceDeviceRegistration.self, from: data)
    let credential = device.credential(iceServers: iceServers)
    let accountRealm = #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.sip\.koreaaitel\.com\z"#
    guard credential.webSocketURL.absoluteString == "wss://sip.koreaaitel.com:5063",
          credential.realm.range(of: accountRealm, options: [.regularExpression, .caseInsensitive]) != nil
    else { throw VoiceError.invalidState("Untrusted SIP endpoint") }
    let client = VoiceClient(credential: credential, instanceID: installationID)
    if let token = savedVoIPToken {
        client.setPushBinding(try device.pushBinding(voipToken: token))
    }
    guard calls.attach(client) else { throw VoiceError.invalidState("Call in progress") }
    return (device, client)
}

@MainActor
func register(device: VoiceDeviceRegistration, client: VoiceClient, voipToken: Data) async throws -> Bool {
    let binding = try device.pushBinding(voipToken: voipToken)
    let state = try await client.register(push: binding)
    guard case .registered(_, let pushSupported) = state else {
        throw VoiceError.notRegistered
    }
    return pushSupported
}
```

앱에 인증된 서버가 발급한 응답만 전달하세요. 공개 서버를 사용하는 경우 WSS 주소는 `wss://sip.koreaaitel.com:5063`, SIP 인증 영역은 `<account>.sip.koreaaitel.com`입니다. `sip.aor`는 발급된 `username@realm`과 일치해야 합니다. REGISTER와 Digest 인증에는 응답의 `sip.realm`을 그대로 사용합니다. WSS 호스트를 인증 영역으로 사용하거나 입력 파일을 근거로 신뢰 대상을 변경하지 마세요. ICE 서버가 필요하면 앱 서버가 별도로 제공한 값을 사용합니다. 인증 정보와 토큰을 로그, 저장소, 이슈에 남기지 마세요.

PushKit 토큰이 갱신되거나 앱이 다시 활성화될 때 등록을 확인합니다. `pushSupported == true`일 때만 착신 가능으로 표시합니다. 이 설치 자격은 포그라운드에서도 푸시 바인딩이 필요합니다.

### 3. 사용자가 받을 때 연결하기

[Receiver.swift](Examples/VoiceSample/VoiceSample/Receiver.swift)처럼 앱 시작 시 생성한 `VoiceCallKit` 하나를 유지합니다. PushKit의 VoIP 수신 콜백에서 네트워크 응답을 기다리지 않고 바로 전달합니다. 복원 전이거나 토큰이 무효이면 payload에 nil을 전달합니다.

```swift
calls.handleIncomingPush(payload.dictionaryPayload, line: device?.number, completion: completion)
```

SDK가 CallKit에 보고하고 완료 콜백을 호출합니다. 유효하지 않은 푸시도 보고 후 종료합니다. 한 번에 통화 한 건만 처리하고 최근 통화 목록에 추가하지 않습니다.

| 시점 | 앱에서 할 일 |
| --- | --- |
| 앱 화면 갱신 | `calls.onPhaseChange`에서 idle, incoming, connecting, active를 처리합니다. 등록 상태는 `calls.onRegistration`으로 받습니다. |
| 앱 내 통화 버튼 | `calls.answer()`, `calls.setMuted(true)`, `calls.end()`를 호출합니다. 잠금 화면의 시스템 동작은 SDK가 처리합니다. |
| 백그라운드 진입 | 대기 중이면 `await client.disconnectIfIdle()`로 연결을 닫습니다. 푸시 바인딩은 유지합니다. |
| 로그아웃 | 통화 종료 후 `calls.attach(nil)`이 성공하면 `await client.unregister()`를 호출하고 서버에서 설치 자격을 철회한 뒤 저장된 자격과 토큰을 삭제합니다. |

`attach`는 통화 중에는 false를 반환합니다. 연결하면 SDK가 `client.delegate`를 담당하므로 앱에서 덮어쓰지 마세요. 이미 자체 CallKit을 쓰는 앱은 기존 `VoiceClientDelegate`와 직접 보고 방식을 유지할 수 있습니다. 같은 푸시를 두 방식으로 중복 보고하지 마세요. 이 통합으로 발신 자격이 추가되지는 않습니다.

`.callerCancelled`는 발신자가 먼저 끊었거나 서버의 응답 대기 시간이 만료된 경우에 모두 전달될 수 있습니다. 정확한 원인은 서버의 통화 기록에서 확인합니다.

### 4. 통화 음성 확인하기

기본 iOS WebRTC 엔진은 연결된 통화의 송수신 패킷과 오디오 입출력 진행 상태를 기기에서 확인합니다. 앱이 직접 오디오 복구를 관리한다면 연결 전 `client.automaticAudioRecoveryEnabled = false`로 중복 실행을 피하세요. 시스템이 오디오를 비활성화하거나 사용자 음소거, 인터럽트, 다른 SDK 통화가 진행 중인 경우 자동 재시작을 보류합니다.

```swift
calls.onAudioEvent = { event in
    switch event.kind {
    case .attempt: print("통화 오디오 복구 시도")
    case .verified: print("미디어 통계에서 진행 확인")
    case .exhausted: print("통화 음성 확인 필요")
    default: break
    }
}
```

이 이벤트는 로컬에서만 처리합니다. 복구 요청과 실제 미디어 재개를 구분하세요. 입출력 통계가 증가해도 상대가 목소리를 들었는지는 실통화로 확인해야 합니다.

## 테스트

```sh
swift test
```

macOS 13 이상에서는 모의 전송을 통해 SIP 메시지, 인증, 토큰 등록, 착신 상태 전이를 확인합니다. Xcode에서 패키지를 열고 iPhone 시뮬레이터를 선택해 **Product → Test**를 실행하면 합성 오디오 검사도 포함됩니다. 각 방향에서 서로 다른 음을 생성하고 상대편 WebRTC 세션이 복호화한 PCM에서 주파수를 확인합니다. 이 시험은 마이크나 전화 회선을 사용하지 않습니다.

## 라이선스

SDK와 예제 앱에는 [MIT 라이선스](LICENSE)가 적용됩니다. WebRTC의 저작권 및 배포 고지는 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)를 확인하세요.
