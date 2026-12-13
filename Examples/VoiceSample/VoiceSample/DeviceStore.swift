import Foundation
import KoreaAITelVoice
import Security

/// One installation per app sandbox. Reinstalling the app must not restore the previous user's line.
enum DeviceStore {
    // Never derive the trusted endpoint from the imported JSON or from the SIP realm.
    static let trustedWebSocketURL = "wss://sip.koreaaitel.com:5063"

    enum Problem: Error { case storage, invalid }
    static let installationID: UUID = {
        let key = "installationID"
        if let id = UserDefaults.standard.string(forKey: key).flatMap(UUID.init(uuidString:)) { return id }
        let id = UUID()
        UserDefaults.standard.set(id.uuidString, forKey: key)
        return id
    }()

    struct Session: Codable {
        var installationID = DeviceStore.installationID
        let registration: Data
        var voipToken: Data?
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "VoiceSample") + ".device",
         kSecAttrAccount as String: "current"]
    }

    static func read() throws -> Session? {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        let result = SecItemCopyMatching(request as CFDictionary, &value)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let data = value as? Data else { throw Problem.storage }
        let session = try JSONDecoder().decode(Session.self, from: data)
        guard session.installationID == installationID else {
            try clear()
            return nil
        }
        return session
    }

    static func write(_ session: Session) throws {
        let attrs: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: try JSONEncoder().encode(session)
        ]
        var status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attrs) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Problem.storage }
    }

    static func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Problem.storage }
    }

    static func loadFile(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: 16_385), data.count <= 16_384 else { throw Problem.invalid }
        return data
    }

    static func validate(
        _ data: Data,
        bundleID: String? = Bundle.main.bundleIdentifier,
        endpoint: String = trustedWebSocketURL
    ) throws -> VoiceDeviceRegistration {
        // Accept only a device response. Never import an account API key or a push signing key.
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(json.keys) == ["number", "sip", "push"],
              let sip = json["sip"] as? [String: String],
              Set(sip.keys) == ["username", "realm", "aor", "password", "wsUrl"],
              let push = json["push"] as? [String: String], Set(push.keys) == ["provider", "param"],
              let bundle = bundleID, let param = push["param"],
              String(param.dropFirst(11)) == bundle + ".voip", param.prefix(11).last == "."
        else { throw Problem.invalid }
        let device = try JSONDecoder().decode(VoiceDeviceRegistration.self, from: data)
        let sipCredential = device.credential()
        guard device.number.range(of: #"^\+8270\d{8}$"#, options: .regularExpression) != nil,
              sipCredential.webSocketURL.absoluteString == endpoint
        else { throw Problem.invalid }
        if endpoint == trustedWebSocketURL {
            let accountRealm = #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.sip\.koreaaitel\.com\z"#
            guard sipCredential.realm.range(of: accountRealm, options: [.regularExpression, .caseInsensitive]) != nil
            else { throw Problem.invalid }
        }
        return device
    }
}
