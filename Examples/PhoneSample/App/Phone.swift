import AVFAudio
import Foundation
import KoreaAITelVerify
import KoreaAITelVoice
import Observation

/// Registration, one-call authorization and the current call.
@MainActor @Observable final class Phone {
  struct Session: Identifiable {
    let id: UUID
    let number: String
    var connectedAt: Date?
  }

  let verify: KoreaAITelVerify?
  private(set) var bindingID = UserDefaults.standard.string(forKey: "deviceBindingID")
  private(set) var maskedCaller = UserDefaults.standard.string(forKey: "maskedCaller")
  private(set) var call: Session?
  private(set) var preparing = false
  private(set) var muted = false
  private(set) var speaker = false
  var number = ""
  var message: String?

  @ObservationIgnored private let calls = VoiceCallKit()
  @ObservationIgnored private var lastEvent: String?
  @ObservationIgnored private var hungUp = false
  // Identifies this installation to the SIP server. It is not a secret.
  @ObservationIgnored private let installationID: UUID = {
    let saved = UserDefaults.standard.string(forKey: "installationID").flatMap(UUID.init(uuidString:))
    let id = saved ?? UUID()
    UserDefaults.standard.set(id.uuidString, forKey: "installationID")
    return id
  }()

  init() {
    #if targetEnvironment(simulator) && DEBUG
      verify = KoreaAITelVerify.callerNumberDemo()
    #else
      let host = Self.info("BackendHost")
      let token = Self.info("LoginToken")
      // A real app uses the signed-in user's ID and access token here.
      verify = URL(string: "https://" + host).flatMap {
        try? KoreaAITelVerify(backend: $0, userScope: "phone-sample") { token }
      }
    #endif
    calls.onEvent = { [weak self] in self?.lastEvent = $0 }
    calls.onPhaseChange = { [weak self] phase in self?.changed(phase) }
  }

  func registered(_ registration: CallerNumberRegistration) {
    save(binding: registration.deviceBindingID, caller: nil)
    #if !targetEnvironment(simulator)
      Task { await confirmRegistration() }
    #endif
  }

  /// Your server looks the result up itself and links the caller to the member.
  private func confirmRegistration() async {
    guard let url = URL(string: "https://" + Self.info("BackendHost") + "/me/caller-number/confirm")
    else { return }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("Bearer " + Self.info("LoginToken"), forHTTPHeaderField: "Authorization")
    let response = try? await URLSession.shared.data(for: request).1 as? HTTPURLResponse
    if response?.statusCode != 200 { message = "등록 결과를 서버에 저장하지 못했습니다." }
  }

  private static func info(_ key: String) -> String {
    Bundle.main.object(forInfoDictionaryKey: key) as? String ?? ""
  }

  func forgetRegistration() async {
    guard let bindingID, let verify else { return }
    #if !targetEnvironment(simulator)
      do { try await verify.unbindDevice(bindingID) } catch {
        message = "등록을 해제하지 못했습니다. 잠시 후 다시 시도해 주세요."
        return
      }
    #endif
    save(binding: nil, caller: nil)
  }

  func dial() async {
    let destination = number.filter(\.isNumber)
    guard !preparing, call == nil, !destination.isEmpty, let bindingID, let verify else { return }
    preparing = true
    defer { preparing = false }
    guard await AVAudioApplication.requestRecordPermission() else {
      message = "설정에서 마이크를 허용해 주세요."
      return
    }
    #if targetEnvironment(simulator)
      await simulate(destination)
    #else
      do {
        let access = try await verify.authorizeCall(to: destination, deviceBindingID: bindingID)
        save(binding: bindingID, caller: access.maskedCaller)
        let client = VoiceClient(
          credential: VoiceCredential(
            username: access.username, password: access.password, realm: access.realm,
            webSocketURL: access.webSocketURL,
            iceServers: access.iceServers.map {
              VoiceIceServer(urls: $0.urls, username: $0.username, credential: $0.credential)
            }),
          instanceID: installationID)
        begin(access.callID, destination)
        guard
          calls.startCall(
            to: access.destination, line: access.line, callID: access.callID,
            expiresAt: access.expiresAt, client: client)
        else {
          call = nil
          message = "전화를 걸지 못했습니다. 다시 시도해 주세요."
          return
        }
      } catch CallerNumberError.registrationInvalid {
        save(binding: nil, caller: nil)
        message = CallerNumberError.registrationInvalid.errorDescription
      } catch {
        message = error.localizedDescription
      }
    #endif
  }

  func hangUp() {
    hungUp = true
    #if targetEnvironment(simulator)
      call = nil
    #else
      calls.end()
    #endif
  }

  func toggleMute() {
    muted.toggle()
    calls.setMuted(muted)
  }

  func toggleSpeaker() {
    do {
      try AVAudioSession.sharedInstance().overrideOutputAudioPort(speaker ? .none : .speaker)
      speaker.toggle()
    } catch { message = "스피커를 바꾸지 못했습니다." }
  }

  func send(digit: String) { calls.sendDigits(digit) }

  private func begin(_ id: UUID, _ destination: String) {
    muted = false
    speaker = false
    hungUp = false
    lastEvent = nil
    call = Session(id: id, number: destination)
  }

  private func changed(_ phase: VoiceCallKit.Phase) {
    switch phase {
    case .active: call?.connectedAt = Date()
    case .idle:
      guard let ended = call else { return }
      call = nil
      if ended.connectedAt == nil, !hungUp { message = lastEvent ?? "연결되지 않았습니다." }
    default: break
    }
  }

  private func save(binding: String?, caller: String?) {
    bindingID = binding
    maskedCaller = caller
    UserDefaults.standard.set(binding, forKey: "deviceBindingID")
    UserDefaults.standard.set(caller, forKey: "maskedCaller")
  }

  #if targetEnvironment(simulator)
    /// Shows the call screen only. App Attest and real calls need an iPhone.
    private func simulate(_ destination: String) async {
      begin(UUID(), destination)
      try? await Task.sleep(for: .seconds(2))
      call?.connectedAt = Date()
    }
  #endif
}
