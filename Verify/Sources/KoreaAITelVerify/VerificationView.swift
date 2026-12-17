#if os(iOS)
  import SwiftUI
  import MessageUI

  @available(iOS 16.0, *)
  extension VerificationRequest: Identifiable {
    public var id: String { verificationSessionId }
  }

  @available(iOS 16.0, *)
  @MainActor public struct VerificationView: View {
    private let client: KoreaAITelVerify
    private let changed: (String?) -> Void
    @State private var number = ""
    @State private var binding: String?
    @State private var request: VerificationRequest?
    @State private var working = false
    @State private var waiting = false
    @State private var sent = false
    @State private var message = ""
    @State private var confirm = false
    @State private var job: Task<Void, Never>?
    public init(
      client: KoreaAITelVerify, bindingID: String? = nil,
      onBindingChange: @escaping (String?) -> Void = { _ in }
    ) {
      self.client = client
      _binding = State(initialValue: bindingID)
      changed = onBindingChange
    }
    public var body: some View {
      Form {
        if let id = client.pendingSessionID {
          Section("인증 진행 중") {
            if sent { Button("인증 결과 다시 확인") { complete() }.disabled(working) }
            Button("상태 조회") { run { show(try await client.getVerification(id)) } }.disabled(working)
            Button("인증 취소", role: .cancel) { cancel(id) }.disabled(working && !waiting)
          }
        } else if let binding {
          Section("등록된 기기") {
            Button("연결 상태 조회") {
              run {
                switch try await client.getBinding(binding).status {
                case .active: message = "등록된 기기입니다."
                case .suspended: message = "연결이 중지되었습니다. 번호를 다시 인증해 주세요."
                case .expired, .revoked:
                  update(nil)
                  message = "연결이 종료되었습니다."
                }
              }
            }
            Button("기기 재검증") {
              run { if try await client.verifyBinding(binding) { message = "기기 확인을 마쳤습니다." } }
            }
            Button("기기 연결 해제", role: .destructive) { confirm = true }
          }.disabled(working)
            .confirmationDialog("기기 연결을 해제할까요?", isPresented: $confirm) {
              Button("연결 해제", role: .destructive) {
                run {
                  try await client.unbindDevice(binding)
                  update(nil)
                  message = "연결을 해제했습니다."
                }
              }
            }
        }
        if client.pendingSessionID == nil {
          Section {
            TextField("010으로 시작하는 11자리", text: $number).keyboardType(.numberPad).privacySensitive()
            Button("문자로 번호 인증하기") {
              run {
                guard KoreaAITelVerify.isSupported else { throw VerifyError.unavailable }
                request = try await client.verifyPhoneNumber(number)
                number = ""
              }
            }
          } header: {
            Text("휴대폰 번호")
          } footer: {
            Text(
              "입력한 번호의 회선에서 인증 문자를 직접 보내 주세요. 문자 요금이 발생할 수 있습니다. 인증에 성공하면 이 기기가 등록되고 이전 연결은 해제됩니다.")
          }.disabled(working)
        }
        if working { ProgressView(waiting ? "문자 수신 확인 중" : "요청 중") }
        if !message.isEmpty { Text(message) }
      }
      .navigationTitle("번호 및 기기 인증")
      .sheet(item: $request) { item in
        SMSComposer(request: item) { result in
          request = nil
          if result == .sent {
            sent = true
            complete()
          } else {
            cancel(item.id)
          }
        }.interactiveDismissDisabled()
      }
      .onDisappear {
        if request == nil {
          job?.cancel()
          working = false
          waiting = false
        }
      }
    }
    private func update(_ value: String?) {
      binding = value
      changed(value)
    }
    private func show(_ value: VerificationResult) {
      sent = sent && value.status == .pending
      switch value.status {
      case .verified:
        update(value.deviceBindingId)
        message = "번호 인증과 기기 등록을 마쳤습니다."
      case .pending: message = "아직 인증이 완료되지 않았습니다."
      case .failed: message = "인증에 실패했습니다. 발신 회선을 확인해 주세요."
      case .expired: message = "인증 시간이 지났습니다."
      case .canceled: message = "인증을 취소했습니다."
      }
    }
    private func cancel(_ id: String) {
      let previous = job
      previous?.cancel()
      run {
        await previous?.value
        show(try await client.cancelVerification(id))
      }
    }
    private func complete() { run(poll: true) { show(try await client.completeVerification()) } }
    private func run(poll: Bool = false, _ work: @escaping @MainActor () async throws -> Void) {
      working = true
      waiting = poll
      message = ""
      job = Task {
        defer {
          if !Task.isCancelled {
            working = false
            waiting = false
          }
        }
        do { try await work() } catch {
          if !Task.isCancelled {
            message = (error as? VerifyError ?? .network).localizedDescription
          }
        }
      }
    }
  }
#endif
