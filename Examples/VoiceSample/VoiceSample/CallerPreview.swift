import KoreaAITelVerify
import SwiftUI

/// Replace the sample backend and login provider together. Never embed a service key.
struct CallerPreview: View {
    @ObservedObject var receiver: Receiver
    @State private var client = try? KoreaAITelVerify(
        backend: URL(string: "https://example.invalid")!, userScope: "sample-user"
    ) { throw VerifyError.unauthorized }
    @State private var binding: String?
    @State private var registration: CallerRegistration?
    @State private var destination = ""
    @State private var feedback = ""
    @State private var verifying = false
    @State private var busy = false
    @State private var selection: Selection?
    @State private var confirmRevoke = false
    private struct Selection: Identifiable {
        let id: UUID
        let registration: String
        let destination: String
    }

    var body: some View {
        if let client {
            DisclosureGroup("본인번호 통화 확인 · 미리보기") {
                VStack(alignment: .leading, spacing: 12) {
                    Text("등록된 070 착신 중에만 확인할 수 있습니다. 실제 발신은 차단됩니다.")
                    Button(binding == nil ? "번호 인증" : "인증 기기 관리") { verifying = true }
                    if let binding, registration == nil {
                        Button("공용 070 사용자 등록") {
                            run { try await client.registerCaller(deviceBindingID: binding) }
                        }
                    }
                    if let entry = registration {
                        Button("등록 상태 조회") {
                            run { try await client.getCallerRegistration(entry.registrationId) }
                        }
                        if entry.status == .active {
                            TextField("받는 번호", text: $destination)
                                .keyboardType(.numberPad).textFieldStyle(.roundedBorder)
                                .privacySensitive()
                            Button("통화 확인 화면 열기") {
                                guard let id = receiver.connectedIncomingCallID else { return }
                                selection = Selection(id: id, registration: entry.registrationId,
                                                      destination: destination)
                            }
                            .disabled(receiver.connectedIncomingCallID == nil ||
                                      destination.wholeMatch(of: /[0-9]{8,11}/) == nil)
                            Button("등록 중지") {
                                run { try await client.suspendCaller(entry.registrationId) }
                            }
                        }
                        Button("등록 해제", role: .destructive) { confirmRevoke = true }
                            .confirmationDialog("다시 등록하려면 새 인증이 필요합니다.", isPresented: $confirmRevoke) {
                                Button("해제", role: .destructive) {
                                    run { try await client.revokeCaller(entry.registrationId) }
                                }
                            }
                    }
                    if !feedback.isEmpty { Text(feedback).font(.footnote) }
                }
                .disabled(busy)
            }
            .sheet(isPresented: $verifying) {
                VerificationView(client: client, bindingID: binding) { updated in
                    if updated != binding { registration = nil; feedback = "" }
                    binding = updated
                }
            }
            .sheet(item: $selection) { item in
                CallConfirmationView(client: client, registrationID: item.registration,
                                     destination: item.destination, mediaID: item.id) { result in
                    switch result {
                    case .canceled: feedback = "취소했습니다. 발신하지 않았습니다."
                    case .expired: feedback = "확인 시간이 지나 발신하지 않았습니다."
                    case .blocked: feedback = "통화가 차단되었습니다."
                    case .approvalUnproven: feedback = "확인을 마쳤습니다. 미리보기에서는 발신하지 않습니다."
                    }
                    selection = nil
                }
            }
            .onChange(of: receiver.phase) { _, _ in
                if selection?.id != receiver.connectedIncomingCallID { selection = nil }
            }
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> CallerRegistration) {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                let value = try await operation()
                registration = value.status == .revoked ? nil : value
                switch value.status {
                case .active: feedback = "등록 완료"
                case .stopped: feedback = "서비스가 중지되었습니다."
                case .suspended: feedback = "등록이 중지되었습니다."
                case .expired: feedback = "인증이 만료되었습니다."
                case .revoked: feedback = "등록이 해제되었습니다."
                }
            } catch { feedback = error.localizedDescription }
        }
    }
}
