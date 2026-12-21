import CryptoKit
import Foundation

#if canImport(DeviceCheck)
  import DeviceCheck
#endif

/// App Attest operations used by the customer SDK path. Injectable for tests.
protocol AppAttesting: Sendable {
  var isSupported: Bool { get }
  func generateKey() async throws -> String
  func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data
  func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data
}

#if canImport(DeviceCheck) && os(iOS)
  struct SystemAppAttest: AppAttesting {
    var isSupported: Bool { DCAppAttestService.shared.isSupported }
    func generateKey() async throws -> String { try await DCAppAttestService.shared.generateKey() }
    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data {
      try await DCAppAttestService.shared.attestKey(keyID, clientDataHash: clientDataHash)
    }
    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data {
      try await DCAppAttestService.shared.generateAssertion(keyID, clientDataHash: clientDataHash)
    }
  }
#endif

private struct AppKeyChallenge: Decodable {
  let nonce, challenge: String
  let expiresAt: Int64
}
private struct CallerState: Decodable {
  let state: String
  let callAllowed: Bool
}
private struct PreparedCall: Decodable {
  let confirmationId, destination, caller, nonce, context: String
  let expiresAt: Int64
}

/// Result of a per-call confirmation. `callAllowed` is the server's decision;
/// the SDK never infers dialing, billing or caller-ID display from it.
public struct CallerCallResult: Sendable, Equatable {
  public let state: String
  public let callAllowed: Bool
}

@available(iOS 16.0, *)
extension KoreaAITelVerify {
  private static func hash(_ text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }
  private static func appKeyDefaultsKey(_ registrationID: String) -> String {
    "KoreaAITelVerify.appKey." + registrationID
  }

  /// Pins this app's App Attest key to a caller registration once. Needs the
  /// MO-verified installation key on this device. No call is placed.
  public func enrollAppKey(registrationID: String) async throws {
    #if canImport(DeviceCheck) && os(iOS)
      try await enrollAppKey(registrationID: registrationID, attest: SystemAppAttest())
    #else
      throw VerifyError.unavailable
    #endif
  }

  func enrollAppKey(registrationID: String, attest: some AppAttesting) async throws {
    guard registrationID.wholeMatch(of: /CR_[a-f0-9]{32}/) != nil else { throw VerifyError.invalid }
    guard attest.isSupported else { throw VerifyError.unavailable }
    guard !busy else { throw VerifyError.busy }
    busy = true
    defer { busy = false }
    let signer = try key(false)
    let challenge: AppKeyChallenge = try await http.callerPost(
      "app-key/challenge",
      [
        "registrationId": registrationID,
        "signature": try signer.sign("kat-app-key-v1." + registrationID).base64EncodedString(),
      ])
    guard challenge.nonce.wholeMatch(of: /[0-9a-f]{64}/) != nil,
      challenge.challenge.hasPrefix("kat-app-key-v1.")
    else { throw VerifyError.invalid }
    let keyID = try await attest.generateKey()
    let attestation = try await attest.attestKey(
      keyID, clientDataHash: Self.hash(challenge.challenge))
    let result: CallerState = try await http.callerPost(
      "app-key",
      [
        "registrationId": registrationID, "nonce": challenge.nonce, "keyId": keyID,
        "attestation": attestation.base64EncodedString(),
        "signature": try signer.sign(
          ["kat-app-key-v1", registrationID, challenge.nonce, keyID].joined(separator: ".")
        ).base64EncodedString(),
      ])
    guard result.state == "pinned", !result.callAllowed else { throw VerifyError.invalid }
    UserDefaults.standard.set(keyID, forKey: Self.appKeyDefaultsKey(registrationID))
  }

  /// Confirms one call to `destination` on the live voice session `mediaID`
  /// (the KoreaAITelVoice call UUID = SIP Call-ID). No approval app and no
  /// biometric prompt. The server decides whether this call may be placed.
  public func confirmCall(
    to destination: String, registrationID: String, mediaID: UUID
  ) async throws -> CallerCallResult {
    #if canImport(DeviceCheck) && os(iOS)
      try await confirmCall(
        to: destination, registrationID: registrationID, mediaID: mediaID,
        attest: SystemAppAttest())
    #else
      throw VerifyError.unavailable
    #endif
  }

  func confirmCall(
    to destination: String, registrationID: String, mediaID: UUID, attest: some AppAttesting
  ) async throws -> CallerCallResult {
    guard registrationID.wholeMatch(of: /CR_[a-f0-9]{32}/) != nil,
      destination.wholeMatch(of: /[0-9]{8,11}/) != nil
    else { throw VerifyError.invalid }
    guard let keyID = UserDefaults.standard.string(forKey: Self.appKeyDefaultsKey(registrationID))
    else { throw VerifyError.key }
    guard !busy, pendingSessionID == nil else { throw VerifyError.busy }
    busy = true
    defer { busy = false }
    let signer = try key(false)
    let request = UUID().uuidString.lowercased()
    let media = mediaID.uuidString.lowercased()
    let statement = [registrationID, request, media, destination].joined(separator: ".")
    var body = [
      "registrationId": registrationID, "requestId": request, "mediaId": media,
      "destination": destination,
      "signature": try signer.sign("kat-prepare-v1." + statement).base64EncodedString(),
    ]
    let pending: PreparedCall = try await http.callerRequest(body)
    guard pending.destination == destination,
      pending.confirmationId.wholeMatch(of: /CC_[a-f0-9]{32}/) != nil,
      pending.caller.wholeMatch(of: /010\*{4}[0-9]{4}/) != nil,
      pending.nonce.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil,
      pending.context.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil
    else { throw VerifyError.invalid }
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    guard pending.expiresAt > now, pending.expiresAt <= now + 60_000 else {
      throw VerifyError.expired
    }
    let message = [
      "kat-response-v1", "confirm", statement, pending.confirmationId, pending.nonce,
      pending.context, pending.caller, String(pending.expiresAt),
    ].joined(separator: ".")
    let signature = try signer.sign(message).base64EncodedString()
    let assertion = try await attest.generateAssertion(
      keyID, clientDataHash: Self.hash(message + "." + signature))
    body["decision"] = "confirm"
    body["confirmationId"] = pending.confirmationId
    body["signature"] = signature
    body["assertion"] = assertion.base64EncodedString()
    try Task.checkCancellation()
    let result: CallerState = try await http.callerRequest(body, cancel: true)
    return CallerCallResult(state: result.state, callAllowed: result.callAllowed)
  }
}
