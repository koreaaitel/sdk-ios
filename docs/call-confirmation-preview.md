# iOS 통화 확인 화면 미리보기

iOS 16 이상에서 KoreaAITelVerify의 기존 설치 키로 통화 확인 화면을 시험할 수 있습니다. 이 기능은 개발 브랜치에서만 제공하며 별도의 시험 서버 설정이 필요합니다. 현재 공개 버전의 070 착신은 그대로 동작합니다.

사용자가 고객사 앱에서 전화를 선택하면 시트에 전체 수신번호와 끝 네 자리만 보이는 발신번호를 표시합니다. 같은 화면에서 확인하거나 취소합니다. 다른 앱 설치나 통화마다 문자 전송은 필요하지 않습니다.

```swift
import KoreaAITelVerify
import SwiftUI

@available(iOS 16.0, *)
struct ReviewSheet: View {
    let client: KoreaAITelVerify
    let registrationID: String
    let destination: String
    let mediaID: UUID
    let finish: (CallReviewResult) -> Void

    var body: some View {
        CallConfirmationView(
            client: client,
            registrationID: registrationID,
            destination: destination,
            mediaID: mediaID,
            onFinish: finish
        )
    }
}
```

기존 번호 인증에 사용한 사용자 범위의 클라이언트와 시험 등록 ID를 사용합니다. 수신번호는 국내 숫자 형식으로 전달하고, 미디어 세션마다 고유한 UUID를 유지합니다. 새 요청에는 새 시트를 사용합니다. 결과를 받으면 시트를 닫습니다.

- `canceled`는 취소된 요청입니다.
- `expired`는 확인 시간이 지난 요청입니다.
- `blocked`는 요청을 처리할 수 없는 상태입니다.
- `approvalUnproven`은 기기 응답은 받았지만 사용자가 직접 승인했는지 확인할 수 없는 상태입니다.

모든 결과에서 실제 통화는 시작되지 않습니다. 결과를 기존 발신 API나 자동 재시도에 연결하지 마세요. 화면 응답으로 현재 SIM이나 번호 명의도 확인할 수 없습니다.

## 시뮬레이터 확인

XcodeGen이 설치된 Mac에서 `Verify/UITests`로 이동해 `xcodegen generate`를 실행합니다. 생성한 Review 프로젝트에서 Preview 스킴과 사용할 iPhone 시뮬레이터를 선택하고 테스트를 실행합니다. 시험 앱은 로컬 모의 응답만 사용합니다. 화면이 표시될 때 자동 제출하지 않는지, 확인과 취소가 구분되는지, 홈 화면에 다녀오면 취소되는지 확인합니다.
