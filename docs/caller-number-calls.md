# iOS에서 010 번호로 전화 걸기

사용자가 앱에서 본인 010 번호를 한 번 등록하면, 그 번호로 전화를 걸 수 있습니다. 상대방 전화에는 등록한 010 번호가 표시됩니다.

## 전체 흐름

세 곳이 함께 동작합니다.

- 앱: 화면을 만들고 SDK를 호출합니다.
- 고객사 서버: 로그인한 회원을 확인하고 API 키를 붙여 요청을 전달합니다.
- 한국AI통신: 본인 확인을 하고 전화를 연결합니다.

번호 등록은 사용자마다 처음 한 번 합니다.

```text
사용자        이름, 주민등록번호 앞 7자리, 통신사, 010 번호를 입력하고 동의
              [인증번호 받기] 누름

앱            verify.beginCallerNumber("01012345678")
                → 고객사 서버        로그인 확인, API 키 추가
                → 한국AI통신         등록 시작
                ← verificationSessionId    고객사 서버가 회원과 함께 저장

앱            verify.sendCallerCode(입력한 정보)
                → 한국AI통신         사용자에게 인증번호 문자 발송

사용자        문자로 받은 6자리를 입력하고 [등록하기] 누름

앱            verify.completeCallerNumber("123456")
                → 한국AI통신         인증번호 확인, 이 아이폰을 등록
                ← deviceBindingID    앱에 저장

앱            고객사 서버에 등록이 끝났다고 알림
고객사 서버   한국AI통신에 결과 조회
                ← callerProfileId    회원 정보에 저장
```

전화는 걸 때마다 아래 순서로 진행합니다.

```text
사용자        상대방 번호를 누르고 [통화] 누름

앱            verify.authorizeCall(상대방 번호, deviceBindingID)
                → 한국AI통신         등록한 아이폰이 맞는지 확인
                ← access             이 통화에만 쓰는 접속 정보

앱            calls.startCall(access)
                → 한국AI통신         상대방에게 010 번호로 전화

상대방        전화를 받음
앱            통화 화면에 "통화 중" 표시

사용자        [종료] 누름
앱            calls.end()
```

주고받는 값은 네 개입니다.

- verificationSessionId: 등록 한 건의 번호입니다. 고객사 서버가 저장했다가 결과를 조회할 때 씁니다.
- deviceBindingID: 등록된 아이폰을 가리킵니다. 앱이 저장했다가 전화를 걸 때 씁니다.
- callerProfileId: 등록한 사람을 가리킵니다. 고객사 서버가 회원 정보에 저장합니다.
- access: 통화 한 건의 접속 정보입니다. 30초 안에 한 번만 쓸 수 있으므로 저장하지 않습니다.

## 1. 앱 등록 요청

개발을 시작하기 전에 한국AI통신에 아래 정보를 알려 주세요. 등록된 앱만 전화를 걸 수 있습니다.

```text
Apple 팀 ID와 번들 ID   ABCDE12345.com.example.phone
빌드 종류               development (Xcode로 직접 설치)
                        production  (TestFlight, App Store)
앱 ID                   com.example.phone
070 번호                통화 기록에 남을 번호 하나
```

070 번호는 한국AI통신에 등록한 번호로 고정됩니다. 앱이나 서버 코드에는 넣지 않습니다.

## 2. 고객사 서버

앱에는 API 키를 넣지 않습니다. 앱의 요청은 고객사 서버를 거쳐 한국AI통신으로 갑니다.

```text
KAT     = "https://api.koreaaitel.com"
API_KEY = 한국AI통신 API 키
APP_ID  = "com.example.phone"


# 앱이 beginCallerNumber를 호출하면 들어오는 요청
POST /v2/verification-sessions
    회원 = 로그인 토큰으로 찾기(요청)
    없으면 401 반환

    응답 = KAT에 POST /v2/verification-sessions
        헤더  Authorization: Bearer API_KEY
        본문  앱이 보낸 본문 + { appId: APP_ID, externalUserId: 회원.id }

    회원.verificationSessionId = 응답.verificationSessionId
    저장(회원)
    응답을 그대로 앱에 반환


# SDK가 상태를 확인하거나 취소, 해제할 때 들어오는 요청
GET, DELETE /v2/verification-sessions/{id}
GET, DELETE /v2/device-bindings/{id}
    회원 = 로그인 토큰으로 찾기(요청)
    없으면 401 반환

    응답 = KAT에 같은 방식, 같은 경로로 요청
        헤더  Authorization: Bearer API_KEY
              X-Verify-App-Id: APP_ID
              X-Verify-User-Id: 회원.id

    응답을 그대로 앱에 반환


# 앱이 등록을 마친 뒤 부르는 고객사 자체 API. 경로는 자유롭게 정합니다.
POST /me/caller-number/confirm
    회원 = 로그인 토큰으로 찾기(요청)
    없으면 401 반환

    결과 = KAT에 GET /v2/verification-sessions/{회원.verificationSessionId}
        헤더  위와 같음

    결과.status가 "verified"이면
        회원.callerProfileId = 결과.callerProfileId
        저장(회원)
        200 반환
    아니면 409 반환


# 회원이 탈퇴할 때
회원 탈퇴 처리
    KAT에 DELETE /v2/caller-profiles/{회원.callerProfileId}
        헤더  Authorization: Bearer API_KEY
```

응답을 그대로 반환한다는 것은 상태 코드, 본문, Retry-After 헤더를 바꾸지 않는다는 뜻입니다. 전화번호와 sessionToken은 로그에 남기지 않습니다.

결과 조회의 응답은 다음과 같습니다.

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

실제 응답에는 다른 값도 함께 들어 있습니다. 위는 고객사 서버가 쓰는 값입니다.

## 3. 앱 준비

Xcode에서 https://github.com/koreaaitel/sdk-ios.git 패키지를 추가하고 KoreaAITelVerify와 KoreaAITelVoice를 연결합니다. 그다음 앱 타깃을 설정합니다.

```text
Signing & Capabilities
    App Attest
    Background Modes: Audio, Voice over IP

Info.plist
    NSMicrophoneUsageDescription   통화할 때 내 목소리를 전달합니다.
    NSCameraUsageDescription       음성 통화만 지원하며 카메라를 켜지 않습니다.
```

로그인한 뒤 SDK를 한 번 만들고 계속 사용합니다.

아래 코드에서 show로 시작하는 함수와 Field로 끝나는 값은 고객사가 만드는 화면입니다. myServer는 고객사 서버를 부르는 코드입니다.

```swift
var verify: KoreaAITelVerify!
let calls = VoiceCallKit()

func didLogin() throws {
    verify = try KoreaAITelVerify(
        backend: myServer.url,       // 2번에서 만든 서버의 HTTPS 주소
        userScope: myServer.memberID // 로그인한 회원 ID
    ) {
        try await self.myServer.loginToken()
    }

    // 통화 상태가 바뀔 때마다 호출됩니다.
    calls.onPhaseChange = { phase in
        switch phase {
        case .connecting: self.showCallScreen("거는 중")
        case .active: self.showCallScreen("통화 중")
        case .idle: self.showDialer()
        case .incoming: break
        }
    }
}
```

## 4. 번호 등록 화면

입력칸 다섯 개와 동의가 필요합니다. 통신사 목록은 CallerOperator.allCases, 동의 문구는 CallerConsent.text를 그대로 사용합니다.

```swift
// [인증번호 받기] 버튼
func didTapSendCode() async {
    // 입력 형식 확인. 주민등록번호는 앞 6자리와 뒤 첫 자리만 받습니다.
    guard agreeField, let applicant = CallerApplicant(
        name: nameField, birthDate: birthDateField,
        genderDigit: genderDigitField, carrier: carrierField)
    else { return showMessage("입력한 정보를 확인해 주세요.") }

    do {
        // 정보를 고쳐서 다시 누른 경우 이전 등록을 취소합니다.
        if verify.pendingSessionID != nil { try await verify.cancelCallerNumber() }

        // 고객사 서버를 거쳐 등록을 시작합니다.
        try await verify.beginCallerNumber(phoneField)

        // 한국AI통신이 사용자에게 문자를 보냅니다.
        _ = try await verify.sendCallerCode(
            to: applicant, consentVersion: CallerConsent.version)
        showCodeInput()
    } catch CallerNumberError.sendUnconfirmed {
        // 문자가 갔을 수 있으므로 다시 보내지 않고 입력칸을 보여 줍니다.
        showCodeInput()
    } catch {
        showMessage(error.localizedDescription)
    }
}

// [등록하기] 버튼
func didTapRegister() async {
    do {
        let registration = try await verify.completeCallerNumber(code: codeField)

        // 앱에 저장합니다. 전화를 걸 때마다 사용합니다.
        UserDefaults.standard.set(registration.deviceBindingID, forKey: "deviceBindingID")

        // 고객사 서버가 결과를 확인하고 회원 정보에 저장합니다.
        try await myServer.post("/me/caller-number/confirm")
        showDialer()
    } catch {
        showMessage(error.localizedDescription)
    }
}
```

이름, 주민등록번호, 인증번호는 SDK가 한국AI통신으로 직접 보냅니다. 고객사 서버로 보내거나 저장하지 않습니다.

## 5. 전화 화면

```swift
// [통화] 버튼
func didTapCall() async {
    guard let deviceBindingID = UserDefaults.standard.string(forKey: "deviceBindingID")
    else { return showRegistration() }

    guard await AVAudioApplication.requestRecordPermission()
    else { return showMessage("설정에서 마이크를 허용해 주세요.") }

    do {
        // 이 통화에만 쓸 접속 정보를 받습니다. 번호는 숫자만 넣습니다.
        let access = try await verify.authorizeCall(
            to: dialField, deviceBindingID: deviceBindingID)

        // 받은 정보로 바로 전화를 겁니다.
        let client = VoiceClient(
            credential: VoiceCredential(
                username: access.username, password: access.password,
                realm: access.realm, webSocketURL: access.webSocketURL,
                iceServers: access.iceServers.map {
                    VoiceIceServer(
                        urls: $0.urls, username: $0.username, credential: $0.credential)
                }),
            instanceID: installationID)

        let started = calls.startCall(
            to: access.destination, line: access.line, callID: access.callID,
            expiresAt: access.expiresAt, client: client)
        if !started { showMessage("전화를 걸지 못했습니다. 다시 시도해 주세요.") }
    } catch CallerNumberError.registrationInvalid {
        // 등록이 끝났습니다. 번호를 다시 등록합니다.
        UserDefaults.standard.removeObject(forKey: "deviceBindingID")
        showRegistration()
    } catch {
        showMessage(error.localizedDescription)
    }
}

// 앱을 설치할 때 한 번 만들어 계속 사용하는 값입니다.
var installationID: UUID {
    if let saved = UserDefaults.standard.string(forKey: "installationID"),
        let id = UUID(uuidString: saved) { return id }
    let id = UUID()
    UserDefaults.standard.set(id.uuidString, forKey: "installationID")
    return id
}
```

startCall이 끝나면 3번에서 연결한 onPhaseChange가 통화 상태를 알려 줍니다. 앱을 열어 둔 채 전화를 걸면 iOS가 통화 화면을 띄우지 않으므로 앱이 직접 보여 줍니다.

```swift
// 통화 화면의 버튼
func didTapEnd() { calls.end() }
func didTapMute(_ on: Bool) { calls.setMuted(on) }
func didTapKey(_ key: String) { calls.sendDigits(key) }
func didTapSpeaker(_ on: Bool) throws {
    try AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
}
```

위 코드는 iOS 17 이상 기준입니다. 전화는 실제 iPhone에서만 걸 수 있습니다.

## 6. 번호를 다시 등록해야 할 때

등록은 그 아이폰에서 30일 동안 유효합니다. 30일이 지나거나, 앱을 다시 설치하거나, 휴대폰을 바꾸면 4번부터 다시 합니다. 이때 authorizeCall이 registrationInvalid 오류를 냅니다.

계속 같은 오류가 나오면 팀 ID, 번들 ID, 빌드 종류가 1번에서 알려 준 값과 같은지 확인하세요.

## 7. 오류 처리

대부분의 오류는 error.localizedDescription을 그대로 보여 주면 됩니다. 앱이 다르게 처리할 오류는 다음과 같습니다.

```text
인증번호를 보낼 때
    sendFailed         이름, 주민등록번호, 통신사를 다시 입력받기
    sendUnconfirmed    인증번호 입력칸 보여 주기, 자동으로 다시 보내지 않기
    updateRequired     SDK 업데이트하기

등록을 마칠 때
    codeInvalid        인증번호 다시 입력받기
    unconfirmed        같은 인증번호로 [등록하기] 다시 누르게 하기
    expired            처음부터 다시 등록하기

전화를 걸 때
    registrationInvalid      번호 다시 등록하기
    destinationNotAllowed    국내 번호인지 확인하기
    clockInvalid             아이폰의 자동 날짜 설정 켜기

어디서나
    unauthorized             로그인 토큰과 API 키 확인하기
    notEnabled, unavailable  1번 등록이 끝났는지 한국AI통신에 확인하기
    limited                  잠시 뒤 다시 하기
```

## 실행해 볼 수 있는 예제

이 저장소의 Examples/PhoneSample 폴더에 위 흐름으로 동작하는 앱과 서버가 있습니다.
