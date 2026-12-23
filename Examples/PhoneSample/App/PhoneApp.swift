import KoreaAITelVerify
import SwiftUI

@main struct PhoneApp: App {
  @State private var phone = Phone()

  var body: some Scene {
    WindowGroup {
      Root(phone: phone)
        .alert(
          "알림", isPresented: Binding(get: { phone.message != nil }, set: { if !$0 { phone.message = nil } })
        ) {
          Button("확인") {}
        } message: {
          Text(phone.message ?? "")
        }
    }
  }
}

private struct Root: View {
  let phone: Phone
  @State private var registering = false

  var body: some View {
    if let call = phone.call {
      CallScreen(phone: phone, call: call)
    } else if phone.bindingID != nil {
      Dialer(phone: phone)
    } else if let verify = phone.verify {
      NavigationStack {
        ContentUnavailableView {
          Label("내 번호로 전화 걸기", systemImage: "phone.badge.checkmark")
        } description: {
          Text("상대방에게 표시할 본인 명의 010 번호를 먼저 등록해 주세요.")
        } actions: {
          Button("010 번호 등록") { registering = true }.buttonStyle(.borderedProminent)
        }
        .navigationDestination(isPresented: $registering) {
          CallerNumberView(client: verify) {
            phone.registered($0)
            registering = false
          }
        }
      }
    } else {
      ContentUnavailableView(
        "서버 설정이 필요합니다", systemImage: "gearshape",
        description: Text("Config.xcconfig의 BACKEND_HOST를 확인해 주세요."))
    }
  }
}
