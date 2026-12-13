import CryptoKit
import Foundation

/// SIP digest 인증(RFC 3261 §22, RFC 2617). 한국AI통신 엣지는 MD5 · qop=auth(또는 qop 없음)를 쓴다.
struct DigestChallenge: Sendable, Equatable {
    var realm: String
    var nonce: String
    var opaque: String?
    var algorithm: String?
    var qop: [String]
    var stale: Bool

    /// `WWW-Authenticate` / `Proxy-Authenticate` 값. Digest 가 아니거나 realm·nonce 가 없으면 nil.
    init?(header: String) {
        let s = header.trimmingCharacters(in: .whitespaces)
        guard s.lowercased().hasPrefix("digest") else { return nil }
        var fields: [String: String] = [:]
        for part in splitCommaList(String(s.dropFirst("digest".count))) {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let k = part[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            fields[k] = SIPParams.unquote(part[part.index(after: eq)...].trimmingCharacters(in: .whitespaces))
        }
        guard let realm = fields["realm"], let nonce = fields["nonce"] else { return nil }
        self.realm = realm
        self.nonce = nonce
        opaque = fields["opaque"]
        algorithm = fields["algorithm"]
        qop = (fields["qop"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        stale = fields["stale"]?.lowercased() == "true"
    }

    var supported: Bool {
        guard let a = algorithm?.uppercased() else { return true }
        return a == "MD5"
    }
}

struct DigestCredentials: Sendable {
    var username: String
    var password: String
}

enum DigestAuth {
    /// Authorization 헤더 값. nc 는 같은 nonce 로 다시 쓸 때마다 올린다.
    static func authorization(
        challenge c: DigestChallenge,
        credentials: DigestCredentials,
        method: String,
        uri: String,
        nonceCount: UInt32 = 1,
        cnonce: String = SIPIdentifiers.random(16)
    ) -> String {
        let ha1 = md5("\(credentials.username):\(c.realm):\(credentials.password)")
        let ha2 = md5("\(method):\(uri)")
        var parts = [
            "username=\"\(credentials.username)\"",
            "realm=\"\(c.realm)\"",
            "nonce=\"\(c.nonce)\"",
            "uri=\"\(uri)\"",
        ]
        let response: String
        if c.qop.contains("auth") {
            let nc = String(format: "%08x", nonceCount)
            response = md5("\(ha1):\(c.nonce):\(nc):\(cnonce):auth:\(ha2)")
            parts += ["response=\"\(response)\"", "qop=auth", "nc=\(nc)", "cnonce=\"\(cnonce)\""]
        } else {
            response = md5("\(ha1):\(c.nonce):\(ha2)")
            parts.append("response=\"\(response)\"")
        }
        parts.append("algorithm=MD5")
        if let opaque = c.opaque { parts.append("opaque=\"\(opaque)\"") }
        return "Digest " + parts.joined(separator: ", ")
    }

    static func md5(_ s: String) -> String {
        Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
