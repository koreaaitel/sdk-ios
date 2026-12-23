import CryptoKit
import Foundation

#if os(iOS)
  import MessageUI
#endif

@available(iOS 16.0, *)
public struct VerificationResult: Decodable, Sendable {
  public enum Status: String, Decodable, Sendable {
    case pending, verified, failed, expired, canceled
  }
  public let verificationSessionId: String
  public let status: Status
  public let deviceBindingId: String?
  public let phoneNumberVerified, deviceBound: Bool
  let channel, policyId, platform: String
  let policyVersion: Int
  func checked(_ id: String) throws -> Self {
    guard verificationSessionId == id, channel == "sms_inbound", platform == "ios",
      policyId == "mobile_basic", policyVersion == 1,
      phoneNumberVerified == (status == .verified), deviceBound == phoneNumberVerified,
      deviceBound
        ? deviceBindingId?.wholeMatch(of: /DB_[a-f0-9]{32}/) != nil : deviceBindingId == nil
    else { throw VerifyError.invalid }
    return self
  }
}

public struct DeviceBinding: Decodable, Sendable {
  public enum Status: String, Decodable, Sendable { case active, suspended, expired, revoked }
  public let deviceBindingId, verifiedAt, expiresAt: String
  public let status: Status
  let platform: String
  let bindingVerified: Bool?
  let challengeId: String?
}

struct Ticket: Decodable {
  let verificationSessionId: String
  let sessionToken: String?
}
private struct Challenge: Decodable {
  let challengeId, deviceBindingId, challenge, expiresAt: String
}

@available(iOS 16.0, *)
@MainActor public final class KoreaAITelVerify {
  var http: HTTP
  let key: (Bool) throws -> any SigningKey
  var busy = false
  public internal(set) var pendingSessionID: String?
  var caller: CallerNumberSession?
  private var pending: (VerificationRequest, String, any SigningKey)?

  #if os(iOS)
    public static var isSupported: Bool {
      SecureEnclave.isAvailable && MFMessageComposeViewController.canSendText()
    }
    public convenience init(
      backend: URL, userScope: String, accessToken: @escaping () async throws -> String
    ) throws {
      guard !userScope.isEmpty else { throw VerifyError.invalid }
      let scope = SHA256.hash(data: Data(userScope.utf8)).map { String(format: "%02x", $0) }
        .joined()
      let directory = URL.applicationSupportDirectory.appending(path: "KoreaAITelVerify/" + scope)
      try self.init(http: HTTP(backend: backend, accessToken: accessToken)) { create in
        guard SecureEnclave.isAvailable else { throw VerifyError.unavailable }
        do { return try Installation(directory: directory, create: create) } catch let error
          as CallerNumberError
        { throw error } catch { throw VerifyError.key }
      }
    }
  #endif
  init(http: HTTP, key: @escaping (Bool) throws -> any SigningKey) {
    self.http = http
    self.key = key
  }
  public func prepareInstallation() throws -> String { try key(true).fingerprint }

  public func verifyPhoneNumber(_ number: String, idempotencyKey: UUID = UUID()) async throws
    -> VerificationRequest
  {
    guard number.wholeMatch(of: /010[0-9]{8}/) != nil else { throw VerifyError.invalidPhone }
    guard !busy, pendingSessionID == nil else { throw VerifyError.busy }
    busy = true
    defer { busy = false }
    let signer = try key(true)
    let ticket: Ticket = try await http.call(
      "POST", "verification-sessions",
      [
        "keyFingerprint": signer.fingerprint, "phoneNumber": number, "platform": "ios",
        "idempotencyKey": idempotencyKey.uuidString,
      ])
    let id = ticket.verificationSessionId
    guard id.wholeMatch(of: /VS_[a-f0-9]{32}/) != nil else { throw VerifyError.invalid }
    pendingSessionID = id
    guard let token = ticket.sessionToken else { throw VerifyError.duplicate }
    let request: VerificationRequest = try await http.call(
      "POST", "verification-sessions/" + id + "/start",
      ["publicKey": signer.publicKey.base64EncodedString()], sdkToken: token)
    guard request.verificationSessionId == id, request.valid() else { throw VerifyError.invalid }
    pending = (request, token, signer)
    return request
  }

  public func completeVerification() async throws -> VerificationResult {
    guard !busy, let (request, token, signer) = pending else { throw VerifyError.busy }
    busy = true
    defer { busy = false }
    let id = request.verificationSessionId
    guard request.valid() else { throw VerifyError.expired }
    let signature = try signer.sign(request.challenge).base64EncodedString()
    while request.valid() {
      try Task.checkCancellation()
      let result: VerificationResult
      do {
        result = try await http.call(
          "POST", "verification-sessions/" + id + "/complete",
          ["challenge": request.challenge, "signature": signature], sdkToken: token)
      } catch VerifyError.network {
        try Task.checkCancellation()
        return try await session("GET", id)
      }
      let checked = try result.checked(id)
      if checked.status != .pending {
        clear(id)
        return checked
      }
      try await Task.sleep(for: .seconds(2))
    }
    throw VerifyError.expired
  }
  func clear(_ id: String) {
    if pendingSessionID == id {
      pending = nil
      caller = nil
      pendingSessionID = nil
    }
  }
  private func session(_ method: String, _ id: String) async throws -> VerificationResult {
    guard id.wholeMatch(of: /VS_[a-f0-9]{32}/) != nil else { throw VerifyError.invalid }
    let result: VerificationResult = try await http.call(method, "verification-sessions/" + id)
    let checked = try result.checked(id)
    if checked.status != .pending { clear(id) }
    return checked
  }
  public func getVerification(_ id: String) async throws -> VerificationResult {
    try await session("GET", id)
  }
  @discardableResult public func cancelVerification(_ id: String) async throws -> VerificationResult
  {
    let result = try await session("DELETE", id)
    guard [.canceled, .expired, .failed].contains(result.status) else { throw VerifyError.invalid }
    return result
  }

  private func path(_ id: String) throws -> String {
    guard id.wholeMatch(of: /DB_[a-f0-9]{32}/) != nil else { throw VerifyError.invalid }
    return "device-bindings/" + id
  }
  private func binding(_ method: String, _ id: String) async throws -> DeviceBinding {
    let value: DeviceBinding = try await http.call(method, path(id))
    guard value.deviceBindingId == id, value.platform == "ios" else { throw VerifyError.invalid }
    return value
  }
  public func getBinding(_ id: String) async throws -> DeviceBinding {
    try await binding("GET", id)
  }
  public func unbindDevice(_ id: String) async throws {
    let value = try await binding("DELETE", id)
    guard value.status == .revoked || value.status == .expired else { throw VerifyError.invalid }
  }
  public func verifyBinding(_ id: String) async throws -> Bool {
    let route = try path(id) + "/challenges"
    let signer = try key(false)
    let proof: Challenge = try await http.call("POST", route)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard proof.deviceBindingId == id, proof.challengeId.wholeMatch(of: /VC_[a-f0-9]{32}/) != nil,
      proof.challenge.wholeMatch(of: /kat-binding-v1\.[A-Za-z0-9_-]{43}/) != nil,
      let expiry = formatter.date(from: proof.expiresAt), expiry > Date(),
      expiry.timeIntervalSinceNow <= 120
    else { throw VerifyError.invalid }
    let result: DeviceBinding = try await http.call(
      "POST", route + "/" + proof.challengeId + "/verify",
      [
        "challenge": proof.challenge,
        "signature": try signer.sign(proof.challenge).base64EncodedString(),
      ])
    guard result.platform == "ios", result.deviceBindingId == id,
      result.challengeId == proof.challengeId, result.status == .active,
      result.bindingVerified == true
    else { throw VerifyError.invalid }
    return true
  }
}
