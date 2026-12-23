import CryptoKit
import Foundation

#if canImport(DeviceCheck)
  import DeviceCheck
#endif

/// Access for exactly one call. Start it right away; it expires in 30 seconds and cannot be reused.
public struct CallerCallAccess: Sendable, CustomStringConvertible, CustomReflectable {
  public struct ICEServer: Sendable {
    public let urls: [String]
    public let username, credential: String?
  }
  /// Use as the call UUID. The server accepts no other value for this access.
  public let callID: UUID
  public let destination: String
  /// The number the other person sees, masked.
  public let maskedCaller: String
  public let line, username, password, realm: String
  public let webSocketURL: URL
  public let iceServers: [ICEServer]
  public let expiresAt: Date
  public var description: String { "CallerCallAccess(redacted)" }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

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

private struct ChallengeBody: Encodable {
  let issuedAt: Int64
  let signature: String
}
private struct ChallengeReply: Decodable {
  let registered: Bool
  let nonce, challenge: String?
}
private struct KeyBody: Encodable { let nonce, keyId, attestation, signature: String }
private struct KeyReply: Decodable { let registered: Bool }
private struct CallBody: Encodable {
  let destination, callUuid: String
  let issuedAt: Int64
  let signature, assertion: String
}
private struct CallReply: Decodable {
  struct SIP: Decodable { let wsUrl, realm, username, password, from: String }
  struct ICE: Decodable {
    let urls: [String]
    let username, credential: String?
    enum Keys: String, CodingKey { case urls, username, credential }
    init(from decoder: any Decoder) throws {
      let c = try decoder.container(keyedBy: Keys.self)
      if let one = try? c.decode(String.self, forKey: .urls) {
        urls = [one]
      } else {
        urls = try c.decode([String].self, forKey: .urls)
      }
      username = try c.decodeIfPresent(String.self, forKey: .username)
      credential = try c.decodeIfPresent(String.self, forKey: .credential)
    }
  }
  let callUuid, caller, expiresAt: String
  let sip: SIP
  let iceServers: [ICE]
}

@available(iOS 16.0, *)
extension KoreaAITelVerify {
  private static func hash(_ text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }
  private static func keyName(_ binding: String) -> String { "KoreaAITelVerify.callerKey." + binding }

  /// Asks to place one call from the registered 010 number. Call when the person taps the call button.
  /// The server chooses the number to show; the app cannot set it.
  public func authorizeCall(to destination: String, deviceBindingID: String) async throws
    -> CallerCallAccess
  {
    #if canImport(DeviceCheck) && os(iOS)
      try await authorizeCall(
        to: destination, deviceBindingID: deviceBindingID, attest: SystemAppAttest(),
        defaults: .standard)
    #else
      throw VerifyError.unavailable
    #endif
  }

  func authorizeCall(
    to destination: String, deviceBindingID binding: String, attest: some AppAttesting,
    defaults: UserDefaults, callID: UUID = UUID()
  ) async throws -> CallerCallAccess {
    guard binding.wholeMatch(of: /DB_[a-f0-9]{32}/) != nil else { throw VerifyError.invalid }
    guard destination.wholeMatch(of: /[0-9]{8,11}/) != nil else {
      throw CallerNumberError.destinationNotAllowed
    }
    guard attest.isSupported else { throw VerifyError.unavailable }
    guard !busy else { throw VerifyError.busy }
    busy = true
    defer { busy = false }
    let signer = try key(false)
    let appKey = try await enrolledKey(binding, signer, attest, defaults)
    let id = callID.uuidString.lowercased()
    let issuedAt = Int64(Date().timeIntervalSince1970 * 1000)
    let statement = ["kat-caller-call-v1", binding, id, destination, String(issuedAt)]
      .joined(separator: ".")
    let signature = try signer.sign(statement).base64EncodedString()
    let assertion: Data
    do {
      assertion = try await attest.generateAssertion(
        appKey, clientDataHash: Self.hash(statement + "." + signature))
    } catch {
      // The system lost this key, for example after a restore. Only a new registration can replace it.
      if Self.isInvalidKey(error) {
        defaults.removeObject(forKey: Self.keyName(binding))
        throw CallerNumberError.registrationInvalid
      }
      throw VerifyError.network
    }
    try Task.checkCancellation()
    let reply: CallReply = try await http.device(
      binding + "/calls",
      CallBody(
        destination: destination, callUuid: id, issuedAt: issuedAt, signature: signature,
        assertion: assertion.base64EncodedString()))
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard reply.callUuid == id, let url = URL(string: reply.sip.wsUrl), url.scheme == "wss",
      let host = url.host, host.hasSuffix(".koreaaitel.com") || host.hasSuffix(".claw-ops.com"),
      reply.sip.username.wholeMatch(of: /cncall_[a-f0-9]{32}/) != nil, !reply.sip.password.isEmpty,
      reply.sip.from.wholeMatch(of: /070[0-9]{8}/) != nil,
      reply.caller.wholeMatch(of: /010\*{4}[0-9]{4}/) != nil,
      let expiry = formatter.date(from: reply.expiresAt)
    else { throw VerifyError.invalid }
    return CallerCallAccess(
      callID: callID, destination: destination, maskedCaller: reply.caller, line: reply.sip.from,
      username: reply.sip.username, password: reply.sip.password, realm: reply.sip.realm,
      webSocketURL: url,
      iceServers: reply.iceServers.map {
        .init(urls: $0.urls, username: $0.username, credential: $0.credential)
      },
      expiresAt: expiry)
  }

  /// Attests this app once per registration, on the first call.
  private func enrolledKey(
    _ binding: String, _ signer: any SigningKey, _ attest: some AppAttesting, _ defaults: UserDefaults
  ) async throws -> String {
    if let saved = defaults.string(forKey: Self.keyName(binding)) { return saved }
    let issuedAt = Int64(Date().timeIntervalSince1970 * 1000)
    let reply: ChallengeReply = try await http.device(
      binding + "/key-challenge",
      ChallengeBody(
        issuedAt: issuedAt,
        signature: try signer.sign("kat-caller-key-v1." + binding + "." + String(issuedAt))
          .base64EncodedString()))
    // The server already pinned a key this installation no longer has.
    guard !reply.registered else { throw CallerNumberError.registrationInvalid }
    guard let nonce = reply.nonce, let challenge = reply.challenge,
      nonce.wholeMatch(of: /[a-f0-9]{64}/) != nil,
      challenge.wholeMatch(of: /kat-caller-key-v1\.[a-f0-9]{64}/) != nil
    else { throw VerifyError.invalid }
    let keyID: String
    let attestation: Data
    do {
      keyID = try await attest.generateKey()
      attestation = try await attest.attestKey(keyID, clientDataHash: Self.hash(challenge))
    } catch { throw VerifyError.network }
    // Save first. If the reply is lost the server may already have pinned this key.
    defaults.set(keyID, forKey: Self.keyName(binding))
    do {
      let result: KeyReply = try await http.device(
        binding + "/key",
        KeyBody(
          nonce: nonce, keyId: keyID, attestation: attestation.base64EncodedString(),
          signature: try signer.sign(
            ["kat-caller-key-v1", binding, nonce, keyID].joined(separator: ".")
          ).base64EncodedString()))
      guard result.registered else { throw VerifyError.invalid }
    } catch let error as VerifyError where error == .network {
      throw error
    } catch {
      defaults.removeObject(forKey: Self.keyName(binding))
      throw error
    }
    return keyID
  }

  private static func isInvalidKey(_ error: any Error) -> Bool {
    #if canImport(DeviceCheck) && os(iOS)
      (error as? DCError)?.code == .invalidKey
    #else
      false
    #endif
  }
}
