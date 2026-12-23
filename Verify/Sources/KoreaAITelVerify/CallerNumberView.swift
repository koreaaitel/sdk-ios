#if os(iOS)
  import SwiftUI

  /// Registers a 010 number for outgoing calls inside your app. No browser or carrier app opens.
  @available(iOS 16.0, *)
  @MainActor public struct CallerNumberView: View {
    private enum Field: Hashable { case name, birthDate, genderDigit, phone, code }

    private let client: KoreaAITelVerify
    private let finished: (CallerNumberRegistration) -> Void
    @State private var name = ""
    @State private var birthDate = ""
    @State private var genderDigit = ""
    @State private var carrier: CallerOperator?
    @State private var phone = ""
    @State private var agreed = false
    @State private var showsConsent = false
    @State private var code = ""
    @State private var codeRequested = false
    @State private var resendAfter = Date.distantPast
    @State private var working = false
    @State private var message: String?
    @State private var job: Task<Void, Never>?
    @FocusState private var focus: Field?

    /// `onComplete` is for the interface only. Your server confirms the registration.
    public init(
      client: KoreaAITelVerify, onComplete: @escaping (CallerNumberRegistration) -> Void
    ) {
      self.client = client
      finished = onComplete
    }

    public var body: some View {
      Form {
        if codeRequested { codeSection } else { detailSections }
        if let message {
          Section { Text(message).foregroundStyle(.red) }
        }
      }
      .disabled(working)
      .scrollDismissesKeyboard(.interactively)
      .navigationTitle(codeRequested ? "인증번호 입력" : "010 번호 등록")
      .safeAreaInset(edge: .bottom) { action }
      .sheet(isPresented: $showsConsent) { ConsentSheet() }
      .onDisappear(perform: leave)
      .onChange(of: working) { busy in
        // A disabled form drops focus. Ask again once the enabled field is on screen.
        guard !busy, codeRequested else { return }
        Task {
          try? await Task.sleep(for: .milliseconds(100))
          focus = .code
        }
      }
    }

    @ViewBuilder private var detailSections: some View {
      Section {
        LabeledContent("이름") {
          TextField("홍길동", text: $name)
            .textContentType(.name).submitLabel(.next)
            .focused($focus, equals: .name)
            .onSubmit { focus = .birthDate }
            .multilineTextAlignment(.trailing)
        }
        LabeledContent("주민등록번호") {
          HStack(spacing: 6) {
            TextField("앞 6자리", text: $birthDate)
              .keyboardType(.numberPad)
              .focused($focus, equals: .birthDate)
              .multilineTextAlignment(.trailing)
              .accessibilityLabel("주민등록번호 앞 6자리")
            Text("-").accessibilityHidden(true)
            SecureField("0", text: $genderDigit)
              .keyboardType(.numberPad)
              .focused($focus, equals: .genderDigit)
              .frame(width: 18)
              .accessibilityLabel("주민등록번호 뒤 첫 자리")
            Text("••••••").foregroundStyle(.secondary).accessibilityHidden(true)
          }
        }
        Picker("통신사", selection: $carrier) {
          Text("선택").tag(CallerOperator?.none)
          ForEach(CallerOperator.allCases) { Text($0.title).tag(CallerOperator?.some($0)) }
        }
        LabeledContent("휴대폰 번호") {
          TextField("01012345678", text: $phone)
            .keyboardType(.numberPad).textContentType(.telephoneNumber)
            .focused($focus, equals: .phone)
            .multilineTextAlignment(.trailing)
        }
      } header: {
        Text("본인 명의 휴대폰 정보를 입력해 주세요.")
      } footer: {
        Text("전화를 걸 때 상대방에게 이 번호가 표시됩니다.")
      }
      .privacySensitive()
      .onChange(of: birthDate) { value in
        birthDate = digits(value, 6)
        if birthDate.count == 6, focus == .birthDate { focus = .genderDigit }
      }
      .onChange(of: genderDigit) { value in
        genderDigit = digits(value, 1)
        if !genderDigit.isEmpty, focus == .genderDigit { focus = carrier == nil ? nil : .phone }
      }
      .onChange(of: phone) { value in phone = digits(value, 11) }
      Section {
        Toggle("정보 수집·이용에 동의합니다", isOn: $agreed)
        Button("동의 내용 보기") { showsConsent = true }
      }
    }

    private var codeSection: some View {
      Section {
        codeField
        TimelineView(.periodic(from: Date(), by: 1)) { context in
          resendButton(at: context.date)
        }
        Button("정보 다시 입력") { restart() }
      } header: {
        Text("\(masked)에 보낸 인증번호를 입력해 주세요.")
      }
    }
    private var codeField: some View {
      TextField("숫자 6자리", text: $code)
        .keyboardType(.numberPad)
        .textContentType(.oneTimeCode)
        .focused($focus, equals: .code)
        .font(.title2.monospacedDigit())
        .privacySensitive()
        .accessibilityLabel("인증번호")
        .onChange(of: code) { value in code = digits(value, 6) }
    }
    private func resendButton(at now: Date) -> some View {
      let wait = Int(resendAfter.timeIntervalSince(now).rounded(.up))
      let title: String = wait > 0 ? "\(wait)초 뒤 다시 받기" : "인증번호 다시 받기"
      return Button(title) { resend() }.disabled(wait > 0)
    }

    private var canContinue: Bool {
      guard !working else { return false }
      return codeRequested ? code.count == 6 : isReady
    }
    private var action: some View {
      let title: String = codeRequested ? "등록하기" : "인증번호 받기"
      return Button {
        if codeRequested { submit() } else { request() }
      } label: {
        ZStack {
          Text(title).opacity(working ? 0 : 1)
          if working { ProgressView() }
        }
        .frame(maxWidth: .infinity, minHeight: 32)
      }
      .buttonStyle(.borderedProminent)
      .disabled(!canContinue)
      .padding()
      .background(.bar)
    }

    private var applicant: CallerApplicant? {
      carrier.flatMap {
        CallerApplicant(name: name, birthDate: birthDate, genderDigit: genderDigit, carrier: $0)
      }
    }
    private var isReady: Bool {
      applicant != nil && phone.count == 11 && phone.hasPrefix("010") && agreed
    }
    private var masked: String { "010-****-" + phone.suffix(4) }
    private func digits(_ value: String, _ limit: Int) -> String {
      String(value.filter { $0.isASCII && $0.isNumber }.prefix(limit))
    }

    private func request() {
      guard let applicant, isReady else { return }
      run {
        // The number is fixed for a session, so corrected details start a new one.
        if client.pendingSessionID != nil { try await client.cancelCallerNumber() }
        try await client.beginCallerNumber(phone)
        try await deliver { try await client.sendCallerCode(to: applicant) }
      }
    }
    private func resend() { run { try await deliver { try await client.resendCallerCode() } } }

    private func deliver(_ send: @MainActor () async throws -> CallerCodeDelivery) async throws {
      do {
        resendAfter = try await send().resendAfter
      } catch CallerNumberError.sendUnconfirmed {
        resendAfter = Date().addingTimeInterval(30)
        openCode()
        throw CallerNumberError.sendUnconfirmed
      }
      openCode()
    }
    private func openCode() {
      code = ""
      codeRequested = true
    }

    private func submit() {
      let value = code
      run {
        do {
          let registration = try await client.completeCallerNumber(code: value)
          forget()
          codeRequested = false
          finished(registration)
        } catch {
          // A closed session cannot accept another code.
          if client.pendingSessionID == nil { codeRequested = false }
          if error as? CallerNumberError == .codeInvalid { code = "" }
          throw error
        }
      }
    }
    private func restart() {
      run {
        try await client.cancelCallerNumber()
        codeRequested = false
        code = ""
      }
    }
    private func forget() {
      name = ""
      birthDate = ""
      genderDigit = ""
      code = ""
    }
    private func leave() {
      guard !showsConsent else { return }
      job?.cancel()
      forget()
      let client = client
      if client.pendingSessionID != nil { Task { try? await client.cancelCallerNumber() } }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
      guard !working else { return }
      working = true
      message = nil
      job = Task {
        defer { working = false }
        do { try await work() } catch {
          guard !Task.isCancelled else { return }
          message = (error as? LocalizedError)?.errorDescription ?? VerifyError.network.errorDescription
        }
      }
    }
  }

  @available(iOS 16.0, *)
  private struct ConsentSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
      NavigationStack {
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            Text(CallerConsent.title).font(.headline)
            Text(CallerConsent.text)
            Link("개인정보처리방침 보기", destination: CallerConsent.privacyPolicy)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding()
        }
        .toolbar {
          ToolbarItem(placement: .confirmationAction) { Button("닫기") { dismiss() } }
        }
      }
    }
  }
#endif
