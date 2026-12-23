import Foundation

/// Failures specific to registering a 010 caller number. Shared failures stay `VerifyError`.
public enum CallerNumberError: String, LocalizedError, Equatable, Sendable {
  case notEnabled = "caller_number_not_enabled"
  case unavailable = "caller_number_unavailable"
  case refused = "caller_number_refused"
  case sendFailed = "identity_send_failed"
  /// The message may already have been sent. Offer the code field; never resend automatically.
  case sendUnconfirmed = "identity_send_unconfirmed"
  case codeInvalid = "identity_code_invalid"
  /// The result is unknown. Submitting the same code again is safe.
  case unconfirmed = "identity_unconfirmed"
  case inProgress = "identity_in_progress"
  case phoneMismatch = "phone_number_mismatch"
  /// This SDK does not contain the consent text the server requires.
  case updateRequired = "consent_required"
  /// The registration ended, expired or belongs to another app build. Register the number again.
  case registrationInvalid = "caller_unavailable"
  case destinationNotAllowed = "destination_not_allowed"
  case recipientBlocked = "recipient_blocked"
  case clockInvalid = "device_clock_invalid"

  public var errorDescription: String? {
    switch self {
    case .notEnabled, .unavailable: "지금은 번호를 등록할 수 없습니다."
    case .refused: "이 번호는 등록할 수 없습니다."
    case .sendFailed: "입력한 정보로 인증번호를 보내지 못했습니다. 이름, 주민등록번호, 통신사를 확인해 주세요."
    case .sendUnconfirmed: "발송을 확인하지 못했습니다. 문자가 왔다면 인증번호를 입력해 주세요."
    case .codeInvalid: "인증번호를 확인해 주세요."
    case .unconfirmed: "인증 결과를 확인하지 못했습니다. 잠시 후 다시 시도해 주세요."
    case .inProgress: "처리 중입니다. 잠시 후 다시 시도해 주세요."
    case .phoneMismatch: "인증한 번호가 입력한 번호와 다릅니다."
    case .updateRequired: "앱을 최신 버전으로 업데이트해 주세요."
    case .registrationInvalid: "번호 등록이 끝났습니다. 번호를 다시 등록해 주세요."
    case .destinationNotAllowed: "이 번호로는 전화를 걸 수 없습니다."
    case .recipientBlocked: "수신을 거부한 번호입니다."
    case .clockInvalid: "기기의 날짜와 시간을 확인해 주세요."
    }
  }

  init?(response: Data) {
    struct Body: Decodable { let code: String? }
    guard let code = (try? JSONDecoder().decode(Body.self, from: response))?.code,
      let value = Self(rawValue: code)
    else { return nil }
    self = value
  }
}

public enum CallerOperator: String, CaseIterable, Identifiable, Sendable {
  case skt = "SKT"
  case kt = "KT"
  case lgu = "LGU"
  case sktMVNO = "SKT_MVNO"
  case ktMVNO = "KT_MVNO"
  case lguMVNO = "LGU_MVNO"

  public var id: String { rawValue }
  public var title: String {
    switch self {
    case .skt: "SKT"
    case .kt: "KT"
    case .lgu: "LG U+"
    case .sktMVNO: "SKT 알뜰폰"
    case .ktMVNO: "KT 알뜰폰"
    case .lguMVNO: "LG U+ 알뜰폰"
    }
  }
}

/// Sent straight to KoreaAITel and kept only while the request runs. Do not store or log it.
public struct CallerApplicant: Sendable, CustomStringConvertible, CustomReflectable {
  let name: String
  let identityNumber: String
  let carrier: CallerOperator

  /// - Parameters:
  ///   - birthDate: First six digits of the resident registration number.
  ///   - genderDigit: The next single digit. Never ask for the remaining six.
  public init?(name: String, birthDate: String, genderDigit: String, carrier: CallerOperator) {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard (1...50).contains(name.count), Self.digits(birthDate, 6), Self.digits(genderDigit, 1),
      ("1"..."8").contains(genderDigit)
    else { return nil }
    self.name = name
    identityNumber = birthDate + genderDigit
    self.carrier = carrier
  }
  static func digits(_ value: String, _ count: Int) -> Bool {
    value.count == count && value.allSatisfy { $0.isASCII && $0.isNumber }
  }
  public var description: String { "CallerApplicant(redacted)" }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public struct CallerCodeDelivery: Equatable, Sendable {
  public let resendAfter: Date
  public let expiresAt: Date
}

public struct CallerNumberRegistration: Equatable, Sendable {
  /// Identifies this caller within your organization. Confirm it from your server before trusting it.
  public let callerProfileID: String
  public let deviceBindingID: String
}

struct CallerNumberSession {
  let id, token, challenge: String
  let expires: Double
  let signer: any SigningKey
}

private struct CallerStart: Decodable {
  let verificationSessionId, policyId, platform, challenge, consentVersion: String
  let policyVersion: Int
  let challenges: [VerificationChallenge]
  let expires: Double

  func checked(_ id: String, now: Double = Date().timeIntervalSince1970) throws -> Self {
    let steps = challenges.map { [$0.type, $0.method, $0.provider] }
    guard verificationSessionId == id, policyId == "caller_number", policyVersion == 1,
      platform == "ios", challenges.count == 2, challenges.allSatisfy({ $0.required }),
      steps.contains(["identity", "carrier_sms", "koreaaitel"]),
      steps.contains(["device_binding", "device_signature", "koreaaitel"]),
      challenge.hasPrefix("kat-verify-v1."), challenge.utf8.count == 57,
      expires > now, expires <= now + 630
    else { throw VerifyError.invalid }
    guard consentVersion == CallerConsent.version else { throw CallerNumberError.updateRequired }
    return self
  }
}

private struct CallerSent: Decodable {
  let verificationSessionId, status: String
  let resendAfterSeconds: Int
  let expires: Double
}

@available(iOS 16.0, *)
struct CallerResult: Decodable {
  let verificationSessionId, policyId, platform, channel: String
  let policyVersion: Int
  let status: VerificationResult.Status
  let phoneNumberVerified, deviceBound: Bool
  let deviceBindingId, callerProfileId: String?

  func registration(_ id: String) throws -> CallerNumberRegistration? {
    guard verificationSessionId == id, policyId == "caller_number", policyVersion == 1,
      platform == "ios", channel == "carrier_sms",
      phoneNumberVerified == (status == .verified), deviceBound == phoneNumberVerified
    else { throw VerifyError.invalid }
    guard status == .verified else { return nil }
    guard let profile = callerProfileId, let binding = deviceBindingId,
      profile.wholeMatch(of: /CP_[a-f0-9]{32}/) != nil,
      binding.wholeMatch(of: /DB_[a-f0-9]{32}/) != nil
    else { throw VerifyError.invalid }
    return .init(callerProfileID: profile, deviceBindingID: binding)
  }
}

@available(iOS 16.0, *)
extension KoreaAITelVerify {
  /// Starts registration. Your server adds the app and user, and must forward `policyId`.
  public func beginCallerNumber(_ number: String, idempotencyKey: UUID = UUID()) async throws {
    guard number.wholeMatch(of: /010[0-9]{8}/) != nil else { throw VerifyError.invalidPhone }
    guard !busy, pendingSessionID == nil else { throw VerifyError.busy }
    busy = true
    defer { busy = false }
    let signer = try key(true)
    let ticket: Ticket = try await http.call(
      "POST", "verification-sessions",
      [
        "policyId": "caller_number", "keyFingerprint": signer.fingerprint, "phoneNumber": number,
        "platform": "ios", "idempotencyKey": idempotencyKey.uuidString,
      ])
    let id = ticket.verificationSessionId
    guard id.wholeMatch(of: /VS_[a-f0-9]{32}/) != nil else { throw VerifyError.invalid }
    pendingSessionID = id
    guard let token = ticket.sessionToken else { throw VerifyError.duplicate }
    let start: CallerStart = try await http.call(
      "POST", "verification-sessions/" + id + "/start",
      ["publicKey": signer.publicKey.base64EncodedString()], sdkToken: token)
    let checked = try start.checked(id)
    caller = CallerNumberSession(
      id: id, token: token, challenge: checked.challenge, expires: checked.expires, signer: signer)
  }

  /// Requests a code. Your screen shows `CallerConsent.text` first and the person agrees to it.
  /// - Parameter consentVersion: The `CallerConsent.version` of the text the person agreed to.
  public func sendCallerCode(
    to applicant: CallerApplicant, consentVersion: String
  ) async throws -> CallerCodeDelivery {
    guard consentVersion == CallerConsent.version else { throw CallerNumberError.updateRequired }
    return try await deliver(
      "send",
      [
        "name": applicant.name, "identityNumber": applicant.identityNumber,
        "operator": applicant.carrier.rawValue, "consentVersion": consentVersion,
      ])
  }

  public func resendCallerCode() async throws -> CallerCodeDelivery {
    try await deliver("resend", [:])
  }

  private func active() throws -> CallerNumberSession {
    guard !busy, let caller else { throw VerifyError.busy }
    guard caller.expires > Date().timeIntervalSince1970 else { throw VerifyError.expired }
    return caller
  }

  private func deliver(_ step: String, _ body: [String: String]) async throws -> CallerCodeDelivery {
    let session = try active()
    busy = true
    defer { busy = false }
    let sent: CallerSent
    do {
      sent = try await http.call(
        "POST", "verification-sessions/" + session.id + "/identity/" + step, body,
        sdkToken: session.token, timeout: 25)
    } catch VerifyError.network {
      // No answer is not proof that nothing was sent.
      throw CallerNumberError.sendUnconfirmed
    } catch VerifyError.unauthorized {
      throw VerifyError.expired
    }
    guard sent.verificationSessionId == session.id, sent.status == "code_sent",
      (0...600).contains(sent.resendAfterSeconds)
    else { throw VerifyError.invalid }
    return .init(
      resendAfter: Date().addingTimeInterval(TimeInterval(sent.resendAfterSeconds)),
      expiresAt: Date(timeIntervalSince1970: session.expires))
  }

  /// Confirms the code and binds this installation to the number.
  public func completeCallerNumber(code: String) async throws -> CallerNumberRegistration {
    guard CallerApplicant.digits(code, 6) else { throw CallerNumberError.codeInvalid }
    let session = try active()
    busy = true
    defer { busy = false }
    let signature = try session.signer.sign(session.challenge).base64EncodedString()
    let result: CallerResult
    do {
      result = try await http.call(
        "POST", "verification-sessions/" + session.id + "/complete",
        ["challenge": session.challenge, "signature": signature, "code": code],
        sdkToken: session.token, timeout: 45)
    } catch let error as VerifyError where [.network, .unauthorized].contains(error) {
      // The registration may have finished and closed the token before its answer was lost.
      return try await settle(session)
    } catch let error as CallerNumberError
      where [.refused, .phoneMismatch].contains(error)
    {
      clear(session.id)
      throw error
    }
    guard let value = try result.registration(session.id) else { throw VerifyError.invalid }
    clear(session.id)
    return value
  }

  private func settle(_ session: CallerNumberSession) async throws -> CallerNumberRegistration {
    try Task.checkCancellation()
    let result: CallerResult
    do {
      result = try await http.call("GET", "verification-sessions/" + session.id)
    } catch { throw CallerNumberError.unconfirmed }
    if let value = try result.registration(session.id) {
      clear(session.id)
      return value
    }
    if result.status == .pending { throw CallerNumberError.unconfirmed }
    clear(session.id)
    throw VerifyError.expired
  }

  /// Ends an unfinished registration, for example when the person closes the screen.
  public func cancelCallerNumber() async throws {
    guard !busy else { throw VerifyError.busy }
    guard let id = pendingSessionID else { return }
    busy = true
    defer { busy = false }
    let result: CallerResult = try await http.call("DELETE", "verification-sessions/" + id)
    guard try result.registration(id) == nil, result.status != .pending else {
      throw VerifyError.invalid
    }
    clear(id)
  }
}

/// The exact text the person agrees to. A new text needs a new version on the server first.
public enum CallerConsent {
  public static let version = "2026-12-23"
  public static let title = "010 발신번호 등록을 위한 정보 수집·이용 동의"
  public static let text = """
    한국AI통신은 010 번호를 본인이 쓰는지 확인하고 발신번호 도용을 막기 위해 아래 정보를 처리합니다.

    항목: 이름, 생년월일, 성별, 내·외국인 구분, 통신사, 휴대전화번호, 연계정보(CI)
    처리 방법: 본인확인기관(㈜다날, 포트원)을 통해 휴대전화 본인확인을 진행합니다. 이름, 주민등록번호 앞 7자리, 인증번호는 저장하지 않습니다.
    보유기간: 휴대전화번호, 통신사, 연계정보를 변환한 값은 발신번호 등록을 해지할 때까지 보관합니다.

    동의를 거부할 수 있으나, 동의하지 않으면 010 번호로 전화를 걸 수 없습니다.
    """
  public static let privacyPolicy = URL(string: "https://koreaaitel.com/privacy")!
}
