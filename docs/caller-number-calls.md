# iOS에서 010 번호로 전화 걸기

사용자가 앱에서 본인 010 번호를 한 번 등록하면 그 번호로 전화를 걸 수 있습니다. 상대방 전화에는 등록한 010 번호가 표시됩니다.

이 문서를 따라 하면 번호 등록부터 통화 종료까지 동작하는 앱을 만들 수 있습니다. 화면은 앱에서 직접 만들고, SDK는 등록과 통화 기능을 제공합니다.

## 동작 순서

파란 글자는 앱에서 호출하는 SDK 함수입니다. 그림의 번호는 아래 본문의 단계 번호와 같습니다.

### 번호 등록: 사용자마다 처음 한 번

![앱이 고객사 서버를 거쳐 등록을 시작하고, 인증번호로 등록을 마친 뒤, 고객사 서버가 결과를 확인하는 순서](images/caller-number-register.svg)

### 전화 걸기: 걸 때마다

![앱이 한 통화용 접속 정보를 받아 전화를 걸고, 등록한 010 번호로 상대방과 연결되는 순서](images/caller-number-call.svg)

### 고객사 서버가 필요한 이유

한국AI통신 API 키는 앱에 넣을 수 없습니다. 앱에서 꺼내면 누구나 고객사 계정을 쓸 수 있기 때문입니다. 그래서 등록을 시작할 때와 결과를 확인할 때는 고객사 서버가 로그인한 회원을 확인하고 API 키를 붙여 요청합니다.

이름과 주민등록번호, 인증번호는 고객사 서버를 거치지 않습니다. SDK가 한국AI통신으로 직접 보냅니다.

### 저장할 값

| 값 | 저장하는 곳 | 쓰는 곳 |
| --- | --- | --- |
| `verificationSessionId` | 고객사 서버 | 4단계에서 등록 결과를 조회할 때 |
| `deviceBindingID` | 앱 | 5단계에서 전화를 걸 때 |
| `callerProfileId` | 고객사 서버 | 회원이 탈퇴해 등록을 삭제할 때 |

## 준비

### 한국AI통신에 앱 등록 요청

아래 정보를 알려 주세요. 등록이 끝난 앱만 번호를 등록하고 전화를 걸 수 있습니다.

| 정보 | 예 |
| --- | --- |
| Apple 팀 ID와 번들 ID | ABCDE12345.com.example.phone |
| 빌드 종류 | Xcode로 직접 설치하면 development, TestFlight와 App Store는 production |
| 앱 ID | com.example.phone |
| 통화에 사용할 070 번호 | 계정에 발급된 번호 하나 |

070 번호는 앱마다 하나로 고정되고 모든 사용자의 통화가 이 번호로 기록됩니다. 코드에는 넣지 않습니다.

### 앱: SDK 설치

1. Xcode에서 `https://github.com/koreaaitel/sdk-ios.git` 패키지의 0.4.0 버전을 추가하고 `KoreaAITelVerify`와 `KoreaAITelVoice`를 연결합니다.
2. Signing & Capabilities에서 App Attest와 Background Modes의 Audio, Voice over IP를 켭니다.
3. Info.plist에 `NSMicrophoneUsageDescription`과 `NSCameraUsageDescription`을 적습니다. 카메라는 켜지 않지만 음성 통화 라이브러리에 관련 코드가 있어 필요합니다.

### 앱: SDK 만들기

회원이 로그인하면 한 번 만들고 로그아웃할 때까지 계속 사용합니다.

```swift
var verify: KoreaAITelVerify!
let calls = VoiceCallKit()

func didLogin() throws {
    verify = try KoreaAITelVerify(
        backend: URL(string: "https://api.example.com")!,  // 고객사 서버 주소
        userScope: memberID                                // 로그인한 회원 ID
    ) {
        try await self.loginToken()                        // 고객사 로그인 토큰
    }
}
```

이 문서의 앱 코드에서 `show`로 시작하는 함수와 `Field`로 끝나는 값은 고객사가 만드는 화면입니다.

### 고객사 서버: 공통 코드

Node.js와 Express로 적었습니다. 다른 언어에서도 같은 요청을 보내면 됩니다. `findMember`는 로그인 토큰으로 회원을 찾는 고객사 함수입니다.

```js
import express from 'express';

const app = express();
app.use(express.json());

const APP_ID = 'com.example.phone'; // 한국AI통신에 등록한 앱 ID

function kat(method, path, member, body) {
  return fetch('https://api.koreaaitel.com' + path, {
    method,
    headers: {
      Authorization: 'Bearer ' + process.env.KAT_API_KEY,
      'Content-Type': 'application/json',
      'X-Verify-App-Id': APP_ID,
      'X-Verify-User-Id': member.id,
    },
    body: body && JSON.stringify(body),
  });
}

// 로그인하지 않은 요청은 모두 거절합니다.
app.use(async (req, res, next) => {
  req.member = await findMember(req.get('Authorization'));
  if (!req.member) return res.status(401).json({ code: 'unauthorized' });
  next();
});

// 한국AI통신의 응답을 바꾸지 않고 앱에 돌려줍니다.
async function relay(res, response, text) {
  const retryAfter = response.headers.get('Retry-After');
  if (retryAfter) res.set('Retry-After', retryAfter);
  res.status(response.status).type('json').send(text ?? (await response.text()));
}
```

## 1단계. 등록 시작

### 앱

사용자에게 아래 정보를 입력받습니다.

- 이름
- 주민등록번호 앞 6자리와 뒤 첫 자리
- 통신사. 목록은 `CallerOperator.allCases`를 씁니다.
- 010 번호
- 동의. `CallerConsent.text`를 바꾸지 않고 보여 줍니다.

[인증번호 받기]를 누르면 등록을 시작합니다.

```swift
func didTapSendCode() async {
    do {
        // 정보를 고쳐 다시 누른 경우 이전 등록을 취소합니다.
        if verify.pendingSessionID != nil { try await verify.cancelCallerNumber() }

        try await verify.beginCallerNumber(phoneField)  // "01012345678"
        await sendCode()                                // 2단계
    } catch {
        showMessage(error.localizedDescription)
    }
}
```

### 고객사 서버

`beginCallerNumber`를 호출하면 고객사 서버로 `POST /v2/verification-sessions` 요청이 옵니다. 앱이 보낸 본문에 앱 ID와 회원 ID를 더해 전달합니다.

```js
app.post('/v2/verification-sessions', async (req, res) => {
  const response = await kat('POST', '/v2/verification-sessions', req.member, {
    ...req.body,
    policyId: 'caller_number', // 본인 확인이 필요한 010 등록
    appId: APP_ID,
    externalUserId: req.member.id,
  });
  const text = await response.text();
  if (response.ok) {
    // 4단계에서 결과를 조회할 때 씁니다.
    await db.saveSession(req.member.id, JSON.parse(text).verificationSessionId);
  }
  await relay(res, response, text);
});
```

SDK는 등록을 취소하거나 상태를 확인할 때 아래 경로도 부릅니다. 함께 만들어 둡니다.

```js
const relayed = ['/v2/verification-sessions/:id', '/v2/device-bindings/:id'];
const forward = async (req, res) =>
  relay(res, await kat(req.method, req.path, req.member));

app.get(relayed, forward);
app.delete(relayed, forward);
```

회원 ID는 전화번호나 이메일이 아닌 내부 ID를 씁니다. 전화번호와 응답의 `sessionToken`은 로그에 남기지 않습니다.

## 2단계. 인증번호 보내기

### 앱

입력받은 정보로 인증번호를 요청합니다. 한국AI통신이 사용자에게 문자를 보냅니다.

```swift
func sendCode() async {
    guard agreeField, let applicant = CallerApplicant(
        name: nameField,                // "홍길동"
        birthDate: birthDateField,      // "900101"
        genderDigit: genderDigitField,  // "1"
        carrier: carrierField)          // .skt
    else { return showMessage("입력한 정보를 확인해 주세요.") }

    do {
        _ = try await verify.sendCallerCode(
            to: applicant, consentVersion: CallerConsent.version)
        showCodeInput()
    } catch CallerNumberError.sendUnconfirmed {
        showCodeInput()  // 문자가 갔을 수 있으므로 다시 보내지 않습니다.
    } catch {
        showMessage(error.localizedDescription)
    }
}
```

문자가 오지 않으면 사용자가 [다시 받기]를 눌렀을 때 `verify.resendCallerCode()`를 호출합니다. 자동으로 다시 보내지 않습니다.

이름, 주민등록번호, 인증번호는 앱에 저장하거나 로그에 남기지 않습니다.

## 3단계. 등록 마치기

### 앱

사용자가 문자로 받은 6자리를 입력하고 [등록하기]를 누르면 등록을 마칩니다.

```swift
func didTapRegister() async {
    do {
        let registration = try await verify.completeCallerNumber(code: codeField)

        UserDefaults.standard.set(registration.deviceBindingID, forKey: "deviceBindingID")
        try await postToMyServer("/me/caller-number/confirm")  // 4단계
        showDialer()
    } catch {
        showMessage(error.localizedDescription)
    }
}
```

이제 이 아이폰에서 등록한 번호로 전화를 걸 수 있습니다. 등록은 30일 동안 유효합니다.

한 앱에서 한 사람은 번호 하나를 휴대폰 한 대에 등록합니다. 다른 휴대폰이나 다른 번호로 다시 등록하면 이전 등록은 해제됩니다.

## 4단계. 결과 확인

### 고객사 서버

앱이 등록을 마쳤다고 알리면, 고객사 서버가 한국AI통신에 직접 확인합니다. 앱이 보낸 결과만 믿고 회원을 인증 처리하지 않습니다. 이 경로는 고객사가 자유롭게 정합니다.

```js
app.post('/me/caller-number/confirm', async (req, res) => {
  const sessionId = await db.findSession(req.member.id);
  const response = await kat('GET', '/v2/verification-sessions/' + sessionId, req.member);
  const result = await response.json();

  // callerProfileId는 010 본인 확인을 마친 등록에만 있습니다.
  if (result.status !== 'verified' || !result.callerProfileId)
    return res.status(409).json({ code: 'not_verified' });
  await db.saveCallerProfile(req.member.id, result.callerProfileId);
  res.json({ registered: true });
});
```

한국AI통신의 응답은 다음과 같습니다. 주요 값만 적었습니다.

```json
{
  "verificationSessionId": "VS_...",
  "externalUserId": "member-1024",
  "phoneNumber": "010****5678",
  "status": "verified",
  "deviceBindingId": "DB_...",
  "callerProfileId": "CP_...",
  "verifiedAt": "2026-12-23T09:12:30.000Z"
}
```

`callerProfileId`는 고객사 안에서 이 사람을 구분하는 ID입니다. 같은 사람이 번호나 휴대폰을 바꿔 다시 등록해도 같은 값이 나옵니다. 이름이나 생년월일은 제공하지 않습니다.

## 5단계. 통화 허가받기

### 앱

사용자가 상대방 번호를 누르고 [통화]를 누르면 이 통화에만 쓸 접속 정보를 받습니다.

```swift
func didTapCall() async {
    guard let deviceBindingID = UserDefaults.standard.string(forKey: "deviceBindingID")
    else { return showRegistration() }

    guard await AVAudioApplication.requestRecordPermission()
    else { return showMessage("설정에서 마이크를 허용해 주세요.") }

    do {
        let access = try await verify.authorizeCall(
            to: dialField,  // "01098765432"
            deviceBindingID: deviceBindingID)
        startCall(access)   // 6단계
    } catch CallerNumberError.registrationInvalid {
        // 등록이 만료됐거나, 앱을 다시 설치했거나, 다른 휴대폰이나 번호로 다시 등록했습니다. 번호를 다시 등록합니다.
        UserDefaults.standard.removeObject(forKey: "deviceBindingID")
        showRegistration()
    } catch {
        showMessage(error.localizedDescription)
    }
}
```

접속 정보는 30초 안에 한 번만 쓸 수 있습니다. 저장하지 않고 전화를 걸 때마다 새로 받습니다.

`AVAudioApplication`은 iOS 17부터 사용할 수 있습니다. iOS 16에서는 `AVAudioSession`의 `requestRecordPermission`을 사용합니다.

## 6단계. 전화 걸기

### 앱

받은 접속 정보로 전화를 겁니다.

```swift
func startCall(_ access: CallerCallAccess) {
    calls.onPhaseChange = { phase in
        switch phase {
        case .connecting: self.showCallScreen("거는 중")
        case .active: self.showCallScreen("통화 중")  // 상대방이 받음
        case .idle: self.showDialer()                 // 통화가 끝남
        case .incoming: break
        }
    }

    let client = VoiceClient(
        credential: VoiceCredential(
            username: access.username, password: access.password,
            realm: access.realm, webSocketURL: access.webSocketURL,
            iceServers: access.iceServers.map {
                VoiceIceServer(urls: $0.urls, username: $0.username, credential: $0.credential)
            }),
        instanceID: installationID)

    let started = calls.startCall(
        to: access.destination, line: access.line, callID: access.callID,
        expiresAt: access.expiresAt, client: client)
    if !started { showMessage("전화를 걸지 못했습니다. 다시 시도해 주세요.") }
}

// 앱을 설치할 때 한 번 만들어 계속 사용합니다.
var installationID: UUID {
    if let saved = UserDefaults.standard.string(forKey: "installationID"),
        let id = UUID(uuidString: saved) { return id }
    let id = UUID()
    UserDefaults.standard.set(id.uuidString, forKey: "installationID")
    return id
}
```

상대방 전화에 등록한 010 번호가 표시됩니다. 이 번호를 표시할 수 없으면 다른 번호로 걸지 않고 통화를 끝냅니다.

앱을 열어 둔 채 전화를 걸면 iOS가 통화 화면을 띄우지 않습니다. `onPhaseChange`에 맞춰 앱이 통화 화면을 보여 줍니다.

## 7단계. 통화하고 끊기

### 앱

통화 화면의 버튼에 아래 기능을 연결합니다.

```swift
func didTapEnd() { calls.end() }
func didTapMute(_ on: Bool) { calls.setMuted(on) }
func didTapKey(_ key: String) { calls.sendDigits(key) }  // 숫자, *, #

func didTapSpeaker(_ on: Bool) throws {
    try AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
}
```

어느 쪽이 먼저 끊어도 `onPhaseChange`가 `idle`이 됩니다.

## 등록 해제

이 아이폰만 해제하려면 앱에서 `verify.unbindDevice(deviceBindingID)`를 호출합니다.

회원이 탈퇴하면 고객사 서버에서 등록한 번호와 기기를 모두 삭제합니다.

```js
async function deleteCallerNumber(member) {
  await kat('DELETE', '/v2/caller-profiles/' + member.callerProfileId, member);
}
```

## 오류 처리

`error.localizedDescription`에는 사용자에게 보여 줄 문구가 들어 있습니다. 문구를 보여 주는 것 외에 따로 할 일이 있는 오류는 다음과 같습니다.

| 언제 | 오류 | 할 일 |
| --- | --- | --- |
| 1, 2단계 | `notEnabled`, `unavailable` | 앱 등록이 끝났는지 한국AI통신에 확인합니다. |
| 2단계 | `sendFailed` | 이름, 주민등록번호, 통신사를 다시 입력받습니다. |
| 2단계 | `sendUnconfirmed` | 인증번호 입력칸을 보여 줍니다. 자동으로 다시 보내지 않습니다. |
| 2단계 | `updateRequired` | 동의 문구가 바뀌었습니다. SDK를 업데이트합니다. |
| 3단계 | `codeInvalid` | 인증번호를 다시 입력받습니다. |
| 3단계 | `unconfirmed` | 같은 인증번호로 다시 시도하게 합니다. |
| 3단계 | `expired` | 1단계부터 다시 합니다. |
| 5단계 | `registrationInvalid` | 1단계부터 다시 등록합니다. 계속되면 팀 ID, 번들 ID, 빌드 종류가 등록한 값과 같은지 확인합니다. |
| 5단계 | `destinationNotAllowed` | 국내 번호를 숫자로만 넣었는지 확인합니다. |
| 5단계 | `clockInvalid` | 아이폰의 자동 날짜 설정을 켜도록 안내합니다. |
| 모든 단계 | `unauthorized` | 로그인 토큰과 고객사 서버의 API 키를 확인합니다. |
| 모든 단계 | `limited` | 잠시 뒤 다시 시도합니다. |

## 시험하기

시뮬레이터에서는 전화를 걸 수 없습니다. 실제 아이폰에서 확인합니다.

| 확인할 것 | 방법 |
| --- | --- |
| 010 번호 표시 | SKT, KT, LG유플러스 휴대폰으로 각각 겁니다. |
| 양쪽 소리 | 와이파이와 셀룰러에서 각각 통화합니다. |
| 통화 종료 | 앱에서 한 번, 상대방이 한 번 끊어 봅니다. |
| 재등록 | 앱을 지우고 다시 설치한 뒤 번호를 다시 등록합니다. |

회사 와이파이에서 전화가 걸리지 않으면 5063 포트가 막혀 있는지 확인합니다.

앱을 TestFlight나 App Store에 올리기 전에 한국AI통신에 production 등록을 요청합니다.

## 예제

바로 실행해 볼 수 있는 앱과 서버는 [Examples/PhoneSample](../Examples/PhoneSample/README.md)에 있습니다.
