import AVFAudio
@preconcurrency import CallKit
@preconcurrency import PushKit
import SwiftUI
import KoreaAITelVoice

@MainActor
final class Receiver: NSObject, ObservableObject, UIApplicationDelegate, VoiceClientDelegate {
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
    private var provider: CXProvider?
    private let controller = CXCallController()
    private var invite: CallInvite?
    private var call: Call?
    private var currentID: UUID? { call?.uuid ?? invite?.uuid }
    private var refreshRequired = false

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        #if targetEnvironment(simulator)
        status = "모의 전화 준비 완료"
        log("네트워크 없이 시작")
        #else
        let config = CXProviderConfiguration()
        config.maximumCallsPerCallGroup = 1
        config.maximumCallGroups = 1
        config.includesCallsInRecents = false
        config.supportedHandleTypes = [.generic]
        provider = CXProvider(configuration: config)
        provider?.setDelegate(self, queue: .main)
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
        client.delegate = self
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
        old?.delegate = nil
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

    func voiceClient(_ client: VoiceClient, registrationStateDidChange state: VoiceRegistrationState) {
        guard self.client === client else { return }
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

    func voiceClient(_ client: VoiceClient, didReceive invite: CallInvite) {
        guard self.client === client, phase == .idle else {
            Task { await invite.reject() }
            return
        }
        log("SIP 초대 수신")
        report(invite, completion: {})
    }

    func voiceClient(_ client: VoiceClient, inviteDidEnd invite: CallInvite, reason: VoiceCallEndReason) {
        if self.client === client { finish(invite.uuid, reason: reason) }
    }

    func voiceClient(_ client: VoiceClient, callDidChange call: Call) {
        guard self.client === client, currentID == call.uuid else { return }
        switch call.state {
        case .connected: phase = .active; log("통화 연결")
        case .ended(let reason): finish(call.uuid, reason: reason)
        default: break
        }
    }

    private func finish(_ id: UUID, reason: VoiceCallEndReason) {
        guard currentID == id else { return }
        let ended: CXCallEndedReason
        switch reason {
        case .answeredElsewhere: ended = .answeredElsewhere; log("다른 기기에서 응답")
        case .callerCancelled: ended = .remoteEnded; log("응답 전 종료")
        case .expired: ended = .unanswered; log("응답 시간 만료")
        case .remoteHangup: ended = .remoteEnded; log("상대방이 종료")
        default: ended = .failed; log("연결 종료")
        }
        if !delivery.deferEndIfPending(id, reason: ended) {
            provider?.reportCall(with: id, endedAt: Date(), reason: ended)
        }
        reset()
    }

    private func reset() {
        call = nil
        invite = nil
        phase = .idle
        if refreshRequired { refresh() }
    }

    func answer() {
        guard phase == .incoming else { return }
        #if targetEnvironment(simulator)
        log("모의 전화 수락")
        phase = .active
        #else
        if let currentID { request(CXAnswerCallAction(call: currentID)) }
        #endif
    }

    func end() {
        #if targetEnvironment(simulator)
        log(phase == .incoming ? "모의 전화 거절" : "모의 통화 종료")
        reset()
        #else
        if let currentID { request(CXEndCallAction(call: currentID)) }
        #endif
    }

    private func request(_ action: CXAction) {
        controller.request(CXTransaction(action: action)) { error in
            if error != nil { Task { @MainActor in self.log("시스템 통화 요청 실패") } }
        }
    }

    #if targetEnvironment(simulator)
    func simulate() { phase = .incoming; log("모의 전화 수신") }
    func cancelSimulation() { reset(); log("발신자 취소") }
    #endif
}

extension Receiver: @preconcurrency PKPushRegistryDelegate, @preconcurrency CXProviderDelegate {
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
        let body = payload.dictionaryPayload
        guard self.registry === registry, type == .voIP, tokenAvailable, phase == .idle,
              let push = VoicePushPayload(body), push.line == device?.number, !push.isExpired,
              let incoming = client?.handleIncomingPush(body) else {
            report(nil, completion: completion)
            return
        }
        report(incoming, completion: completion)
    }

    @MainActor private final class PushCompletion {
        let finish: () -> Void
        init(_ finish: @escaping () -> Void) { self.finish = finish }
    }

    private func report(_ incoming: CallInvite?, completion: @escaping () -> Void) {
        guard let provider else { completion(); return }
        let callback = PushCompletion(completion)
        let id = incoming?.uuid ?? UUID()
        delivery.beginReport(id)
        if let incoming { invite = incoming; phase = .incoming }
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: "070 착신")
        update.supportsHolding = false
        update.supportsDTMF = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        provider.reportNewIncomingCall(with: id, update: update) { error in
            Task { @MainActor in
                let delayedEnd = self.delivery.completeReport(id)
                callback.finish()
                if let delayedEnd {
                    if error == nil { provider.reportCall(with: id, endedAt: nil, reason: delayedEnd) }
                    return
                }
                guard let incoming else {
                    if error == nil { provider.reportCall(with: id, endedAt: nil, reason: .unanswered) }
                    self.log("유효하지 않은 착신 종료")
                    return
                }
                guard self.currentID == id else {
                    if error == nil { provider.reportCall(with: id, endedAt: nil, reason: .remoteEnded) }
                    return
                }
                if error != nil {
                    self.reset()
                    self.log("시스템 수신 화면 표시 실패")
                    await incoming.reject()
                } else if incoming.isExpired {
                    self.finish(id, reason: .expired)
                    await incoming.reject()
                } else { self.log("CallKit 수신 보고 완료") }
            }
        }
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard let invite, invite.uuid == action.callUUID, phase == .incoming, !invite.isExpired,
              AVAudioApplication.shared.recordPermission == .granted, let client else {
            action.fail()
            if let invite, invite.uuid == action.callUUID {
                finish(invite.uuid, reason: .failed(.notRegistered))
                Task { await invite.reject() }
            }
            return
        }
        phase = .connecting
        log("수락 · 음성 연결 준비")
        client.prepareAudioSession()
        action.fulfill()
        Task {
            do {
                let connected = try await invite.accept()
                guard self.invite === invite else { await connected.hangup(); return }
                call = connected
                self.invite = nil
            } catch {
                finish(invite.uuid, reason: .failed(.notRegistered))
                await invite.reject()
            }
        }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard currentID == action.callUUID else { action.fail(); return }
        log(phase == .incoming ? "수신 거절" : "통화 종료")
        endLocally()
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard let call, call.uuid == action.callUUID else { action.fail(); return }
        call.setMuted(action.isMuted)
        action.fulfill()
    }

    func providerDidReset(_ provider: CXProvider) {
        endLocally()
        client?.audioSessionDidDeactivate()
    }

    private func endLocally() {
        let pending = invite
        let active = call
        reset()
        Task { await pending?.reject(); await active?.hangup() }
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        client?.audioSessionDidActivate()
        log("통화 오디오 활성화")
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        client?.audioSessionDidDeactivate()
        log("통화 오디오 종료")
    }
}
