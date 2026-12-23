import CryptoKit
import Foundation

/// Installation key material remains bound to this device. Export only the public key.
@available(iOS 16.0, *)
struct Installation: SigningKey {
  private let key: SecureEnclave.P256.Signing.PrivateKey
  public var publicKey: Data { key.publicKey.derRepresentation }

  init(directory: URL, create: Bool) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.protectionKey: FileProtectionType.complete])
    var path = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try path.setResourceValues(values)
    let file = directory.appending(path: "wrapped")
    if FileManager.default.fileExists(atPath: file.path) {
      key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: Data(contentsOf: file))
    } else {
      // A new phone or a reinstalled app has no key. Only a new registration can replace it.
      guard create else { throw CallerNumberError.registrationInvalid }
      key = try SecureEnclave.P256.Signing.PrivateKey()
      try key.dataRepresentation.write(to: file, options: [.atomic, .completeFileProtection])
    }
  }

  func sign(_ challenge: String) throws -> Data {
    try key.signature(for: Data(challenge.utf8)).derRepresentation
  }
}
protocol SigningKey {
  var publicKey: Data { get }
  func sign(_ challenge: String) throws -> Data
}
extension SigningKey {
  var fingerprint: String {
    SHA256.hash(data: publicKey).map { String(format: "%02x", $0) }.joined()
  }
}
