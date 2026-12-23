# 010 전화 예제

본인 명의 010 번호를 등록하고 그 번호로 전화를 거는 iPhone 앱입니다. 받는 사람에게는 등록한 010 번호가 표시됩니다.

**번호 등록 → 키패드 입력 → 전화 걸기 → 통화** 순서로 동작합니다. 고객사 서버 예제도 함께 들어 있습니다.

## 구성

| 위치 | 역할 |
| --- | --- |
| [RegisterNumber.swift](App/RegisterNumber.swift) | 번호 등록 화면 |
| [Dialer.swift](App/Dialer.swift) | 키패드와 통화 화면 |
| [Phone.swift](App/Phone.swift) | 등록 결과 보관, 통화 허가 요청, CallKit 발신 |
| [Server](Server/server.mjs) | 고객사 서버 예제. 로그인한 사용자의 요청만 한국AI통신 API로 전달합니다. |

번호 등록과 통화 화면은 SDK에 들어 있지 않습니다. 이 예제의 화면은 참고용이며, 그대로 가져가 고치거나 앱 디자인에 맞게 새로 만들면 됩니다.

앱에는 API 키를 넣지 않습니다. 이름과 주민등록번호 앞 7자리, 인증번호는 앱에서 한국AI통신으로 바로 가며 고객사 서버를 지나지 않습니다.

## 준비

- App Attest를 쓸 수 있는 Apple Developer 팀
- iOS 17 이상 iPhone과 본인 명의 010 회선. 인증 문자를 받아야 하므로 회선이 켜져 있어야 합니다.
- Xcode 16 이상, [XcodeGen](https://github.com/yonaskolb/XcodeGen), Node.js 20 이상
- 010 발신이 열린 한국AI통신 계정과 API 키

시작하기 전에 한국AI통신에 아래 정보를 알려 주세요. 등록이 끝난 앱만 전화를 걸 수 있습니다.

| 알려 줄 정보 | 예 |
| --- | --- |
| Apple 팀 ID와 번들 ID | `ABCDE12345.com.example.phone` |
| 빌드 종류 | Xcode로 직접 설치하면 development, TestFlight와 App Store는 production |
| 앱을 구분할 이름(앱 ID) | `com.example.phone` |
| 통화에 사용할 070 번호 | 계정에 발급된 번호 한 개 |

070 번호는 앱마다 하나로 고정됩니다. 모든 사용자의 통화가 이 번호로 기록되며, 앱에는 이 번호를 설정하지 않습니다.

## 1. 고객사 서버 실행

`Server/.env`를 만들고 값을 채웁니다. 이 파일은 저장소에 올라가지 않습니다.

```
KAT_API_KEY=한국AI통신 API 키
KAT_APP_ID=한국AI통신에 등록한 앱 ID
SAMPLE_LOGIN_TOKEN=직접 만든 긴 임의 문자열
SAMPLE_USER_ID=member-1
```

```sh
node --env-file=Server/.env Server/server.mjs
```

서버는 `127.0.0.1:8787`에서만 요청을 받습니다. iPhone에서 접속하려면 HTTPS 주소가 필요합니다. 개발 중에는 cloudflared로 임시 주소를 열 수 있습니다.

```sh
cloudflared tunnel --url http://127.0.0.1:8787
```

화면에 나온 `https://….trycloudflare.com` 주소를 앱 설정에 사용합니다. 로그에 `Registered tunnel connection`이 나와야 연결된 상태입니다. 주소가 만들어진 뒤 접속되기까지 1분에서 2분 걸릴 수 있습니다. 다시 실행하면 주소가 바뀌므로 앱도 다시 설치합니다. 회사 네트워크가 7844 포트를 막으면 연결되지 않습니다.

임시 주소는 개발용입니다. 실제 서비스에서는 자체 HTTPS 서버를 사용합니다.

`SAMPLE_LOGIN_TOKEN`은 예제를 간단히 하려고 쓰는 값입니다. 실제 서비스에서는 로그인 토큰을 확인해 회원을 찾고, `signedInUser`를 그 결과로 바꿉니다.

## 2. 앱 설치

```sh
cp Config.example Config.xcconfig
xcodegen generate
open PhoneSample.xcodeproj
```

`Config.xcconfig`에 팀 ID, 번들 ID, 서버 주소, 로그인 토큰을 적습니다. iPhone을 연결하고 실행합니다.

시뮬레이터에서는 화면만 확인할 수 있습니다. 외부로 요청하지 않으며 인증번호는 `123456`입니다.

## 3. 전화 걸기

1. **010 번호 등록**을 누르고 본인 정보를 입력합니다.
2. 문자로 받은 인증번호 6자리를 입력합니다.
3. 키패드로 국내 번호를 누르고 통화 버튼을 누릅니다. 처음에는 마이크 권한을 묻습니다.
4. 상대방 전화에 등록한 010 번호가 표시되는지 확인합니다. 다른 휴대폰으로 걸어 화면과 양쪽 소리를 함께 확인합니다.

iPhone은 통화 서버의 5063 포트로 연결합니다. 회사 와이파이에서 전화가 걸리지 않으면 셀룰러로 바꿔 확인합니다.

등록은 이 기기에서 30일 동안 유효합니다. 앱을 지우거나 기간이 지나면 번호를 다시 등록합니다.

## 내 앱에 넣기

호출 순서와 코드는 [010 번호로 전화 걸기](../../docs/caller-number-calls.md)를 따라 하세요. 요약하면 다음과 같습니다.

1. Swift 패키지 `https://github.com/koreaaitel/sdk-ios.git`에서 `KoreaAITelVerify`와 `KoreaAITelVoice`를 추가합니다.
2. 앱 타깃에 **App Attest**와 **Background Modes → Audio, Voice over IP**를 켭니다.
3. `NSMicrophoneUsageDescription`과 `NSCameraUsageDescription`을 적습니다. 카메라는 사용하지 않지만 WebRTC에 관련 코드가 들어 있어 필요합니다.
4. [번호 등록 화면](../../Verify/README.md#010-발신번호-등록)을 만들고, 완료되면 `deviceBindingID`를 저장합니다.
5. 통화 버튼을 누를 때마다 `authorizeCall`로 허가를 받고 `VoiceCallKit.startCall`로 겁니다. 허가는 30초 동안 한 번만 쓸 수 있습니다.

6. 통화 화면을 만듭니다. 앱을 열어 둔 채 전화를 걸면 iOS가 통화 화면을 띄우지 않으므로 앱에 화면이 필요합니다.

전화를 거는 코드는 [Phone.swift](App/Phone.swift)의 `dial()`에 있습니다.

### 통화 화면에서 쓰는 기능

| 필요한 것 | 사용할 것 |
| --- | --- |
| 거는 중, 통화 중, 끝남 | `VoiceCallKit.onPhaseChange`의 `connecting`, `active`, `idle` |
| 끝난 이유 | `VoiceCallKit.onEvent` |
| 소리 끔 | `setMuted(_:)` |
| 통화 중 번호 입력 | `sendDigits(_:)` |
| 스피커 | `AVAudioSession.sharedInstance().overrideOutputAudioPort(_:)` |
| 끊기 | `end()` |

## 전화가 걸리지 않을 때

| 화면에 나온 말 | 확인할 것 |
| --- | --- |
| 로그인 상태와 인증 이용 권한을 확인해 주세요 | 앱의 `LOGIN_TOKEN`과 서버 값이 같은지, API 키가 맞는지 확인합니다. |
| 지금은 번호를 등록할 수 없습니다 | 계정에 010 발신이 열려 있는지 한국AI통신에 문의합니다. |
| 번호 등록이 끝났습니다 | 번호를 다시 등록합니다. 계속되면 팀 ID, 번들 ID, 빌드 종류가 등록한 값과 같은지 확인합니다. |
| 이 번호로는 전화를 걸 수 없습니다 | 국내 번호인지 확인합니다. |
| 기기의 날짜와 시간을 확인해 주세요 | iPhone의 자동 날짜 설정을 켭니다. |
| 연결 종료 | 네트워크를 확인하고 다시 겁니다. 010 번호를 표시할 수 없으면 다른 번호로 걸지 않고 통화를 끝냅니다. |

## 테스트

```sh
node --test Server/server.test.mjs
```
