# Voice Sample · v0.1.1 Preview

한 개의 070 회선을 받는 SwiftUI 예제입니다. 이 저장소 루트의 `KoreaAITelVoice` 패키지를 직접 사용합니다. Xcode 16 이상과 iOS 17 이상이 필요합니다.

## 시뮬레이터에서 실행

1. XcodeGen이 없다면 `brew install xcodegen`으로 설치합니다.
2. 저장소를 복제하거나 해당 버전의 소스 압축 파일을 풉니다. 예제는 저장소 루트를 가리키므로 예제 폴더만 따로 옮기지 마세요. 저장소 루트에서 다음 명령을 실행합니다.

```sh
cd Examples/VoiceSample
xcodegen generate
open VoiceSample.xcodeproj
```

3. **VoiceSample** 스킴과 iPhone 시뮬레이터를 선택한 뒤 실행합니다.
4. **모의 전화 받기**를 누르고 수락, 종료, 거절, 발신자 취소를 시험합니다. **Product → Test**로 같은 흐름과 토큰 갱신, 서버 주소와 번들 ID 검증도 확인할 수 있습니다.

시뮬레이터의 화면 시뮬레이션은 계정, 네트워크 연결, 마이크를 사용하지 않습니다. 첫 빌드에는 패키지 의존성 다운로드가 필요할 수 있습니다. 실제 PushKit 푸시와 CallKit 오디오 검증에는 별도 서명과 실기기가 필요합니다.

## 실기기 연동

1. [앱 서버 가이드](../../docs/integration.md)에 따라 사용자에게 허용된 번호와 앱의 APNs 발송 자격을 준비하세요. 계정 키와 APNs 서명 키는 서버에서만 관리합니다.
2. [project.yml](project.yml)의 앱 번들 ID를 본인 소유의 번들 ID로 변경하고 XcodeGen을 다시 실행합니다. 앱 타깃의 서명 팀, Push Notifications, Background Modes의 Voice over IP와 Audio를 확인합니다. 예제의 APNs 환경은 개발용입니다. 발송 자격과 설치 환경이 실제 서명과 일치해야 합니다.
3. [DeviceStore.swift](VoiceSample/DeviceStore.swift)는 가져오기와 저장값 복원 시 `wss://sip.koreaaitel.com:5063`만 허용합니다. 발급된 SIP 인증 영역은 `<account>.sip.koreaaitel.com` 형식이어야 하고, `sip.aor`는 `username@realm`과 일치해야 합니다. 발급 파일을 기준으로 허용 서버를 변경하지 마세요. 인증서 검증에는 시스템 기본 설정을 사용합니다.
4. 앱에 표시되는 **설치 ID**를 인증된 앱 서버에 전달합니다. 해당 설치에 발급한 JSON 파일을 기기에서 가져오고 마이크 권한을 허용합니다. 파일에는 `number`, `sip`, `push`만 넣습니다.
5. 등록 상태와 최근 기록을 확인합니다. `pushSupported`가 참일 때만 이 기기로 착신할 준비가 된 상태입니다. 번호가 보이거나 수신 화면이 표시되는 것만으로 실제 연결 여부를 판단하지 마세요.

기기 JSON 파일에는 SIP 비밀번호가 있습니다. 테스트용 파일은 신뢰하는 기기에서만 준비하고 가져오면 원본을 삭제하세요. 서비스에서는 인증된 앱 서버에서 응답을 직접 받아 Keychain에 저장하는 방식을 권장합니다.

## 처리 흐름

- [Receiver.swift](VoiceSample/Receiver.swift)가 앱을 시작할 때 PushKit과 CallKit을 준비하고 Keychain에서 기기 자격을 복원합니다. 기기가 재시작된 뒤 첫 잠금 해제 전이라면 잠금 해제 시 다시 시도합니다.
- [IncomingDelivery.swift](VoiceSample/IncomingDelivery.swift)가 토큰 교체와 무효화를 기록합니다. CallKit에 수신 보고를 하는 동안 취소되면 보고가 완료된 뒤 원래 사유로 종료합니다.
- 앱은 푸시를 받으면 SDK에 전달하고 즉시 CallKit에 보고합니다. 사용자가 받기를 눌렀을 때만 `accept()`를 호출합니다. 연결 후에는 CallKit의 오디오 활성화와 해제 이벤트를 SDK로 넘깁니다.
- `.callerCancelled`는 응답 대기 시간이 만료됐을 때도 전달될 수 있어 **응답 전 종료**로 표시합니다. 정확한 원인은 서버의 통화 기록에서 확인합니다.
- **기기 자격 삭제**는 로컬 정보를 지우고 등록 해제를 시도합니다. 로그아웃하거나 설치를 해제할 때는 앱 서버에서도 해당 자격을 철회하세요.

실제 APNs 도착, 사용자가 앱을 강제 종료한 뒤의 동작, 통화 품질은 이 예제의 자동 테스트로 확인할 수 없습니다.
