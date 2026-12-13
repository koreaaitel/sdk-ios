import Foundation

/// `;이름=값` 목록. 순서를 지키고 이름은 대소문자를 가리지 않는다. 값이 없는 파라미터(`;lr`)는 nil.
struct SIPParams: Sendable, Equatable {
    var items: [(name: String, value: String?)] = []

    init() {}

    static func == (a: SIPParams, b: SIPParams) -> Bool {
        a.items.count == b.items.count && zip(a.items, b.items).allSatisfy { $0.name == $1.name && $0.value == $1.value }
    }

    /// `a=1;b;c="x;y"` 처럼 첫 `;` 를 뺀 문자열. 따옴표 안의 `;` 는 나누지 않는다.
    init(parsing s: Substring) {
        var parts: [String] = []
        var cur = ""
        var inQuote = false
        for ch in s {
            if ch == "\"" { inQuote.toggle() }
            if ch == ";" && !inQuote { parts.append(cur); cur = ""; continue }
            cur.append(ch)
        }
        parts.append(cur)
        for p in parts {
            let t = p.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { continue }
            if let eq = t.firstIndex(of: "=") {
                items.append((t[..<eq].trimmingCharacters(in: .whitespaces), t[t.index(after: eq)...].trimmingCharacters(in: .whitespaces)))
            } else {
                items.append((t, nil))
            }
        }
    }

    func has(_ name: String) -> Bool { items.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame } }

    func value(_ name: String) -> String? {
        items.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value.map(Self.unquote)
    }

    mutating func set(_ name: String, _ value: String?) {
        if let i = items.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            items[i].value = value
        } else {
            items.append((name, value))
        }
    }

    var description: String {
        items.map { item in item.value.map { ";\(item.name)=\($0)" } ?? ";\(item.name)" }.joined()
    }

    static func unquote(_ v: String) -> String {
        guard v.count >= 2, v.first == "\"", v.last == "\"" else { return v }
        return String(v.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"")
    }
}

/// SIP URI(RFC 3261 §19.1). 헤더 파라미터(`?`)는 다루지 않는다.
struct SIPURI: Sendable, Equatable, CustomStringConvertible {
    var scheme: String
    var user: String?
    var host: String
    var port: Int?
    var params: SIPParams

    init(scheme: String = "sip", user: String?, host: String, port: Int? = nil, params: SIPParams = SIPParams()) {
        self.scheme = scheme
        self.user = user
        self.host = host
        self.port = port
        self.params = params
    }

    init?(parsing raw: String) {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard let colon = s.firstIndex(of: ":") else { return nil }
        let scheme = s[..<colon].lowercased()
        guard scheme == "sip" || scheme == "sips" else { return nil }
        var rest = s[s.index(after: colon)...]
        if let q = rest.firstIndex(of: "?") { rest = rest[..<q] }
        var paramsPart: Substring = ""
        if let semi = rest.firstIndex(of: ";") {
            paramsPart = rest[rest.index(after: semi)...]
            rest = rest[..<semi]
        }
        var user: String?
        if let at = rest.lastIndex(of: "@") {
            user = String(rest[..<at])
            rest = rest[rest.index(after: at)...]
        }
        var host = String(rest)
        var port: Int?
        if host.hasPrefix("[") {
            if let close = host.firstIndex(of: "]") {
                let after = host[host.index(after: close)...]
                if after.hasPrefix(":") { port = Int(after.dropFirst()) }
                host = String(host[...close])
            }
        } else if let c = host.lastIndex(of: ":") {
            port = Int(host[host.index(after: c)...])
            host = String(host[..<c])
        }
        guard !host.isEmpty else { return nil }
        self.init(scheme: scheme, user: user, host: host, port: port, params: SIPParams(parsing: paramsPart))
    }

    var description: String {
        var s = "\(scheme):"
        if let user { s += "\(user)@" }
        s += host
        if let port { s += ":\(port)" }
        return s + params.description
    }

    /// AoR 비교용(user@host, host 는 소문자).
    var addressOfRecord: String { "\(user.map { "\($0)@" } ?? "")\(host.lowercased())" }
}

/// name-addr / addr-spec + 헤더 파라미터(From·To·Contact·Route 의 값).
struct SIPNameAddr: Sendable, Equatable, CustomStringConvertible {
    var displayName: String?
    var uri: String
    var params: SIPParams

    init(displayName: String? = nil, uri: String, params: SIPParams = SIPParams()) {
        self.displayName = displayName
        self.uri = uri
        self.params = params
    }

    init?(parsing raw: String) {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if let lt = s.firstIndex(of: "<"), let gt = s[lt...].firstIndex(of: ">") {
            let name = s[..<lt].trimmingCharacters(in: .whitespaces)
            displayName = name.isEmpty ? nil : SIPParams.unquote(name)
            uri = String(s[s.index(after: lt)..<gt])
            let after = s[s.index(after: gt)...].drop { $0 == " " }
            params = SIPParams(parsing: after.hasPrefix(";") ? after.dropFirst() : after)
        } else {
            // <> 없는 addr-spec 에서는 `;` 뒤가 헤더 파라미터다(RFC 3261 §20.10).
            displayName = nil
            if let semi = s.firstIndex(of: ";") {
                uri = String(s[..<semi])
                params = SIPParams(parsing: s[s.index(after: semi)...])
            } else {
                uri = s
                params = SIPParams()
            }
        }
        guard !uri.isEmpty else { return nil }
    }

    func param(_ name: String) -> String? { params.value(name) }

    var description: String {
        var s = ""
        if let displayName { s += "\"\(displayName.replacingOccurrences(of: "\"", with: "\\\""))\" " }
        return s + "<\(uri)>" + params.description
    }
}

/// Via 한 값(RFC 3261 §20.42).
struct SIPVia: Sendable, Equatable {
    var transport: String
    var sentBy: String
    var params: SIPParams

    init(transport: String, sentBy: String, params: SIPParams) {
        self.transport = transport
        self.sentBy = sentBy
        self.params = params
    }

    init?(parsing raw: String) {
        let s = raw.trimmingCharacters(in: .whitespaces)
        let parts = s.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].uppercased().hasPrefix("SIP/2.0/") else { return nil }
        transport = String(parts[0].dropFirst("SIP/2.0/".count)).uppercased()
        let rest = parts[1]
        if let semi = rest.firstIndex(of: ";") {
            sentBy = rest[..<semi].trimmingCharacters(in: .whitespaces)
            params = SIPParams(parsing: rest[rest.index(after: semi)...])
        } else {
            sentBy = rest.trimmingCharacters(in: .whitespaces)
            params = SIPParams()
        }
    }

    var branch: String? { params.value("branch") }
    var description: String { "SIP/2.0/\(transport) \(sentBy)\(params.description)" }
}

enum SIPIdentifiers {
    /// RFC 3261 §8.1.1.7 magic cookie 로 시작하는 branch.
    static func branch() -> String { "z9hG4bK" + random(16) }
    static func tag() -> String { random(10) }
    static func callID() -> String { random(24) }
    /// RFC 7118 §5 — WebSocket 클라이언트는 실제 주소를 모르므로 `<무작위>.invalid` 를 Via·Contact 에 쓴다.
    static func invalidHost() -> String { random(12).lowercased() + ".invalid" }

    static func random(_ n: Int) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var g = SystemRandomNumberGenerator()
        return String((0..<n).map { _ in chars.randomElement(using: &g)! })
    }
}
