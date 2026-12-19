import SwiftUI
import UniformTypeIdentifiers
import KoreaAITelVoice

@main
struct VoiceSampleApp: App {
    @UIApplicationDelegateAdaptor(Receiver.self) private var receiver
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup { Home(receiver: receiver) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { receiver.didBecomeActive() }
                if phase == .background { receiver.didEnterBackground() }
            }
    }
}

private struct Home: View {
    @ObservedObject var receiver: Receiver
    @State private var importing = false
    @State private var removing = false
    @State private var copied = false
    private let accent = Color(red: 0.12, green: 0.34, blue: 0.87)
    private let mint = Color(red: 0.49, green: 0.96, blue: 0.76)
    private var mode: String {
        #if targetEnvironment(simulator)
        "화면 시뮬레이션"
        #else
        "기기 착신"
        #endif
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("Voice Sample").font(.title.bold())
                    Spacer()
                    Text(mode).font(.caption.bold()).padding(.horizontal, 11).padding(.vertical, 7)
                        .background(.quaternary, in: Capsule())
                }
                panel
                #if targetEnvironment(simulator)
                Text("버튼으로 전화 화면을 연습합니다. 네트워크, 마이크와 실제 전화는 사용하지 않습니다.")
                    .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                #else
                deviceControls
                CallerPreview(receiver: receiver)
                #endif
                installation
                timeline
                Text("KoreaAITelVoice  \(KoreaAITelVoice.version)").font(.caption.monospaced()).foregroundStyle(.secondary)
            }.padding(20)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            if case .success(let file) = result { Task { await receiver.importDevice(file) } }
        }
        .confirmationDialog("기기 자격을 삭제할까요?", isPresented: $removing, titleVisibility: .visible) {
            Button("기기에서 삭제", role: .destructive) { Task { await receiver.removeDevice() } }
        } message: { Text("앱 서버에서도 이 설치를 철회해야 합니다.") }
        .alert("등록 확인", isPresented: Binding(get: { receiver.notice != nil }, set: { if !$0 { receiver.notice = nil } })) {
            Button("확인") { receiver.notice = nil }
        } message: { Text(receiver.notice ?? "") }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("070 착신", systemImage: "phone.arrow.down.left.fill").font(.headline).foregroundStyle(mint)
                Spacer()
                Image(systemName: "waveform").font(.title).foregroundStyle(mint)
            }
            Text(receiver.phase == .idle ? receiver.status : receiver.phase.rawValue)
                .font(.title2.bold()).accessibilityIdentifier("state")
            if receiver.phase == .idle {
                #if targetEnvironment(simulator)
                Button("모의 전화 받기") { receiver.simulate() }.accessibilityIdentifier("start")
                #else
                if receiver.configured {
                    Button("등록 다시 확인") { receiver.refresh() }.disabled(receiver.busy)
                } else {
                    Button("기기 JSON 가져오기") { importing = true }.disabled(receiver.busy)
                }
                #endif
            } else {
                HStack {
                    if receiver.phase == .incoming {
                        Button("받기") { receiver.answer() }.accessibilityIdentifier("answer")
                    }
                    Button(receiver.phase == .incoming ? "거절" : "종료") { receiver.end() }
                        .tint(.red).foregroundStyle(.white).accessibilityIdentifier("end")
                }
                #if targetEnvironment(simulator)
                if receiver.phase == .incoming {
                    Button("발신자 취소 재현") { receiver.cancelSimulation() }
                        .buttonStyle(.plain).foregroundStyle(.white).accessibilityIdentifier("cancel")
                }
                #endif
            }
        }
        .buttonStyle(.borderedProminent).controlSize(.large).tint(accent)
        .foregroundStyle(.white).padding(20)
        .background(Color(red: 0.06, green: 0.14, blue: 0.25), in: RoundedRectangle(cornerRadius: 22))
    }

    private var deviceControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if receiver.configured {
                Label(receiver.microphone ? "마이크 허용" : "설정에서 마이크를 허용하세요", systemImage: "mic")
                Label(receiver.tokenAvailable ? "VoIP 토큰 준비 완료" : "VoIP 토큰 대기 중", systemImage: "bell")
                Button("기기 자격 삭제", role: .destructive) { removing = true }
                    .disabled(receiver.busy || receiver.phase != .idle)
            } else {
                Text("앱 서버에 설치 ID를 전달한 뒤 이 기기용 JSON 파일을 가져오세요. 가져온 원본 파일은 삭제하세요.")
                    .foregroundStyle(.secondary)
            }
        }.font(.subheadline)
    }

    private var installation: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("설치 ID").font(.headline)
                Spacer()
                Button {
                    UIPasteboard.general.setItems([[UTType.plainText.identifier: receiver.installationID.uuidString]],
                        options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                    copied = true
                } label: { Label(copied ? "복사됨" : "복사", systemImage: copied ? "checkmark" : "doc.on.doc") }
                    .font(.subheadline.bold())
            }
            Text(receiver.installationID.uuidString.lowercased()).font(.footnote.monospaced())
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(18).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private var timeline: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("최근 기록").font(.headline)
            ForEach(receiver.events) { event in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(event.time, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute().second().secondFraction(.fractional(3)))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text(event.title).font(.subheadline)
                }
            }
        }
    }
}
