import KoreaAITelVerify
import SwiftUI

@main struct Sample: App {
  // Replace with a trusted app backend and the signed-in user's token provider.
  private let client = try? KoreaAITelVerify(
    backend: URL(string: "https://example.invalid")!, userScope: "sample-user"
  ) {
    throw VerifyError.unauthorized
  }
  var body: some Scene {
    WindowGroup {
      NavigationStack {
        if let client { Home(client: client) } else { Text("서버 설정을 확인해 주세요.") }
      }
    }
  }
}

struct Home: View {
  let client: KoreaAITelVerify
  @State private var binding: String?
  #if DEBUG
    @State private var demo = KoreaAITelVerify.callerNumberDemo()
    @State private var registered: String?
    @State private var registering = false
  #endif
  @State private var diagnostic = ""
  var body: some View {
    List {
      Section("기기 준비") {
        Button("설치 키 확인") { check() }
        if !diagnostic.isEmpty { Text(diagnostic) }
        Text(KoreaAITelVerify.isSupported ? "인증 문자 작성 가능" : "문자를 보낼 수 있는 iPhone이 필요합니다.")
      }
      #if DEBUG
        Section {
          Button("010 번호 등록 (모의)") { registering = true }
          if let registered { Text("등록됨 " + registered.prefix(11) + "…") }
        } footer: {
          Text("외부로 요청하지 않습니다. 인증번호는 \(KoreaAITelVerify.demoCode)입니다.")
        }
      #endif
      Section {
        NavigationLink("번호 및 기기 인증") {
          VerificationView(client: client, bindingID: binding) { binding = $0 }
        }
      } footer: {
        Text("샘플에서 실제 인증을 진행하려면 고객사 서버와 로그인을 연결해 주세요.")
      }
    }
    .navigationTitle("Verify 샘플")
    #if DEBUG
      .navigationDestination(isPresented: $registering) {
        CallerNumberView(client: demo) {
          registered = $0.callerProfileID
          registering = false
        }
      }
    #endif
    .task {
      check()
      #if DEBUG
        print("Verify preflight: \(diagnostic), smsSupported=\(KoreaAITelVerify.isSupported)")
      #endif
    }
  }
  private func check() {
    do {
      let first = try client.prepareInstallation()
      guard first.count == 64, try client.prepareInstallation() == first else {
        throw VerifyError.key
      }
      diagnostic = "설치 키 저장 및 재사용 확인"
    } catch { diagnostic = "설치 키를 사용할 수 없습니다." }
  }
}
