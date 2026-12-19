import AVFAudio
@preconcurrency import PushKit
import SwiftUI
import KoreaAITelVoice

@MainActor
final class Receiver: NSObject, ObservableObject, UIApplicationDelegate {
    struct Event: Identifiable {
        let id = UUID()
        let title: String
        let time = Date()
    }
    enum Phase: String {
        case idle = "대기 중", incoming = "전화가 왔어요", connecting = "연결 중", active = "통화 중"
    }

    var installationID: UUID { DeviceStore.installationID }
    private var delivery = IncomingDelivery()
    @Published private(set) var status = "기기 등록 필요"
    @Published private(set) var events = [Event]()
    @Published private(set) var phase = Phase.idle
    @Published private(set) var configured = false
    @Published private(set) var supported = false
    @Published private(set) var tokenAvailable = false
    @Published private(set) var microphone = false
    @Published private(set) var busy = false
    @Published var notice: String?
    private var session: DeviceStore.Session?
    private var device: VoiceDeviceRegistration?
    private var client: VoiceClient?
    private var registry: PKPushRegistry?
    var connectedIncomingCallID: UUID? { systemCalls.connectedIncomingCallID }
    private lazy var systemCalls = VoiceCallKit()
    private var refreshRequired = false

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        #if targetEnvironment(simulator)
        status = "모의 전화 준비 완료"
        log("네트워크 없이 시작")
        #else
        systemCalls.onEvent = { [weak self] in self?.log($0) }
        systemCalls.onRegistration = { [weak self] in self?.registrationChanged($0) }
        systemCalls.onPhaseChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .idle: self.reset()
            case .incoming: self.phase = .incoming
            case .connecting: self.phase = .connecting
            case .active: self.phase = .active
            }
        }
        // Set the PushKit delegate before reading protected data, even when the Keychain is locked.
        startPushKit()
        restore()
        #endif
        return true
    }

    private func log(_ title: String) {
        events.insert(Event(title: title), at: 0)
        events = Array(events.prefix(24))
    }

    private func startPushKit() {
        guard registry == nil else { return }
        let registry = PKPushRegistry(queue: .main)
        self.registry = registry
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        #if !targetEnvironment(simulator)
        guard session == nil else { return }
        restore()
        if application.applicationState == .active { refresh() }
        #endif
    }

    private func restore() {
        guard session == nil else { return }
        do {
            guard let saved = try DeviceStore.read() else { return }
            try configure(saved)
            log("저장한 기기 자격 복원")
        } catch { status = "기기 자격 복원 실패" }
    }

    private func configure(_ saved: DeviceStore.Session) throws {
        let device = try DeviceStore.validate(saved.registration)
        var saved = saved
        let latest = delivery.effectiveToken(saved: saved.voipToken)
        if latest != saved.voipToken {
            saved.voipToken = latest
            try DeviceStore.write(saved)
        }
        let client = VoiceClient(credential: device.credential(), instanceID: installationID)
        if let token = saved.voipToken {
            client.setPushBinding(try device.pushBinding(voipToken: token))
        }
        session = saved
        self.device = device
        self.client = client
        systemCalls.attach(client)
        configured = true
        tokenAvailable = saved.voipToken != nil
        status = tokenAvailable ? "등록 확인 중" : "VoIP 토큰 대기 중"
        startPushKit()
    }

    func didBecomeActive() {
        #if !targetEnvironment(simulator)
        restore()
        microphone = AVAudioApplication.shared.recordPermission == .granted
        refresh()
        #endif
    }

    func didEnterBackground() {
        guard !busy, phase == .idle else { return }
        Task { await client?.disconnectIfIdle() }
    }

    func importDevice(_ url: URL) async {
        #if !targetEnvironment(simulator)
        guard !busy, !configured else { return }
        busy = true
        defer {
            busy = false
            if configured { refresh() }
        }
        do {
            let raw = try await Task.detached { try DeviceStore.loadFile(url) }.value
            _ = try DeviceStore.validate(raw)
            microphone = await AVAudioApplication.requestRecordPermission()
            guard microphone else {
                notice = "아이폰 설정에서 마이크를 허용한 뒤 다시 가져오세요."
                return
            }
            let saved = DeviceStore.Session(registration: raw)
            try DeviceStore.write(saved)
            try configure(saved)
            log("기기 자격을 안전하게 저장")
        } catch DeviceStore.Problem.storage {
            notice = "키체인에 저장하지 못했습니다. 기기를 잠금 해제하고 다시 시도하세요."
        } catch {
            notice = "이 앱에 발급된 070 착신용 JSON인지 확인하세요. 번들 ID와 서버 주소가 일치해야 합니다."
        }
        #endif
    }

    func refresh() {
        guard let client, let device, let token = session?.voipToken else { return }
        guard !busy, phase == .idle else { refreshRequired = true; return }
        refreshRequired = false
        busy = true
        supported = false
        status = "서버에 등록 중"
        log("SIP 등록 요청")
        Task {
            do { _ = try await client.register(push: device.pushBinding(voipToken: token)) }
            catch { status = "등록 실패 · 다시 시도"; supported = false; log("등록 실패") }
            busy = false
            if refreshRequired { refresh() }
            else if UIApplication.shared.applicationState == .background { didEnterBackground() }
        }
    }

    func removeDevice() async {
        guard phase == .idle, !busy else { return }
        busy = true
        defer { busy = false }
        do { try DeviceStore.clear() }
        catch { notice = "키체인에서 삭제하지 못했습니다."; return }
        registry?.desiredPushTypes = []
        registry?.delegate = nil
        registry = nil
        delivery = IncomingDelivery()
        let old = client
        systemCalls.attach(nil)
        client = nil
        device = nil
        session = nil
        refreshRequired = false
        configured = false
        tokenAvailable = false
        supported = false
        status = "기기 등록 필요"
        await old?.unregister()
        log("기기에서 삭제 · 서버 철회 필요")
    }

    private func registrationChanged(_ state: VoiceRegistrationState) {
        let previous = status
        supported = false
        switch state {
        case let .registered(_, push):
            supported = push && tokenAvailable
            status = supported ? "푸시 착신 준비 완료" : "푸시 등록 필요"
        case .registering: status = "서버에 등록 중"
        case .unregistered: status = "연결 종료 · 등록 확인 필요"
        case .failed: status = "등록 실패 · 다시 시도"
        }
        if status != previous { log(status) }
    }

    private func reset() {
        phase = .idle
        if refreshRequired { refresh() }
    }

    func answer() {
        guard phase == .incoming else { return }
        #if targetEnvironment(simulator)
        log("모의 전화 수락")
        phase = .active
        #else
        systemCalls.answer()
        #endif
    }

    func end() {
        #if targetEnvironment(simulator)
        log(phase == .incoming ? "모의 전화 거절" : "모의 통화 종료")
        reset()
        #else
        systemCalls.end()
        #endif
    }

    #if targetEnvironment(simulator)
    func simulate() { phase = .incoming; log("모의 전화 수신") }
    func cancelSimulation() { reset(); log("발신자 취소") }
    #endif
}

extension Receiver: @preconcurrency PKPushRegistryDelegate {
    func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
        guard self.registry === registry, type == .voIP else { return }
        delivery.didUpdateToken(credentials.token)
        guard var session, let device else { return }
        do {
            let binding = try device.pushBinding(voipToken: credentials.token)
            if session.voipToken == credentials.token && (supported || busy) { return }
            session.voipToken = credentials.token
            try DeviceStore.write(session)
            self.session = session
            tokenAvailable = true
            client?.setPushBinding(binding)
            log("VoIP 토큰 준비 완료")
            refresh()
        } catch { notice = "VoIP 토큰을 저장하지 못했습니다. 등록을 다시 확인하세요." }
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        guard self.registry === registry, type == .voIP else { return }
        delivery.didUpdateToken(nil)
        guard var session else { return }
        session.voipToken = nil
        self.session = session
        do { try DeviceStore.write(session) }
        catch { notice = "키체인 갱신 실패 · 서버에서 설치를 철회하세요." }
        client?.setPushBinding(nil)
        tokenAvailable = false
        supported = false
        status = "VoIP 토큰 재발급 대기"
        log(status)
        if !busy, phase == .idle { Task { await client?.unregister() } }
    }

    // PushKit must receive a CallKit report immediately, even if this push is expired or misrouted.
    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType, completion: @escaping () -> Void) {
        log("VoIP 푸시 수신")
        // If iOS unlocked the Keychain since launch, bind the cached token before the SDK starts REGISTER.
        if self.registry === registry, type == .voIP, session == nil { restore() }
        let eligible = self.registry === registry && type == .voIP && tokenAvailable
        systemCalls.handleIncomingPush(eligible ? payload.dictionaryPayload : nil,
                                       line: device?.number, completion: completion)
    }
}
