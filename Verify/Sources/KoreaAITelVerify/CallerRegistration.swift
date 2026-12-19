import Foundation

/// A management record. It is never a credential for VoiceClient.connect.
public struct CallerRegistration: Decodable, Sendable, Equatable {
  public enum Status: String, Decodable, Sendable {
    case active, stopped, suspended, expired, revoked
  }
  public let registrationId: String
  public let status: Status
}

@available(iOS 16.0, *)
extension KoreaAITelVerify {
  private func registration(
    _ method: String, id: String? = nil, suffix: String = "", body: [String: String]? = nil
  ) async throws -> CallerRegistration {
    if let id, id.wholeMatch(of: /CR_[a-f0-9]{32}/) == nil { throw VerifyError.invalid }
    let path = "caller-registrations" + (id.map { "/" + $0 } ?? "") + suffix
    let value: CallerRegistration = try await http.call(method, path, body)
    guard value.registrationId.wholeMatch(of: /CR_[a-f0-9]{32}/) != nil,
      id == nil || value.registrationId == id
    else { throw VerifyError.invalid }
    return value
  }

  /// The signed-in app backend must choose the shared 070 from the user's permissions.
  public func registerCaller(deviceBindingID: String) async throws -> CallerRegistration {
    guard deviceBindingID.wholeMatch(of: /DB_[a-f0-9]{32}/) != nil else {
      throw VerifyError.invalid
    }
    _ = try key(false)
    let value = try await registration("POST", body: ["deviceBindingId": deviceBindingID])
    guard value.status == .active else { throw VerifyError.stopped }
    return value
  }

  public func getCallerRegistration(_ id: String) async throws -> CallerRegistration {
    try await registration("GET", id: id)
  }

  public func suspendCaller(_ id: String) async throws -> CallerRegistration {
    let value = try await registration("POST", id: id, suffix: "/suspend")
    guard value.status == .suspended || value.status == .revoked else { throw VerifyError.invalid }
    return value
  }

  public func revokeCaller(_ id: String) async throws -> CallerRegistration {
    let value = try await registration("DELETE", id: id)
    guard value.status == .revoked else { throw VerifyError.invalid }
    return value
  }
}
