import Foundation

/// SIP 메시지 한 건(RFC 3261 §7). WSS 에서는 WebSocket 메시지 하나가 SIP 메시지 하나다(RFC 7118 §5.2) — 스트림 프레이밍이 없다.
struct SIPMessage: Sendable, Equatable {
    enum StartLine: Sendable, Equatable {
        case request(method: String, uri: String)
        case response(code: Int, reason: String)
    }

    var startLine: StartLine
    var headers: SIPHeaders
    var body: String

    init(startLine: StartLine, headers: SIPHeaders = SIPHeaders(), body: String = "") {
        self.startLine = startLine
        self.headers = headers
        self.body = body
    }

    var isRequest: Bool { if case .request = startLine { true } else { false } }
    var method: String? { if case let .request(m, _) = startLine { m } else { nil } }
    var requestURI: String? { if case let .request(_, u) = startLine { u } else { nil } }
    var statusCode: Int? { if case let .response(c, _) = startLine { c } else { nil } }

    var callID: String? { headers.first("Call-ID") }
    var cseq: (number: UInt32, method: String)? {
        guard let raw = headers.first("CSeq") else { return nil }
        let parts = raw.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 2, let n = UInt32(parts[0]) else { return nil }
        return (n, String(parts[1]).uppercased())
    }
    /// 맨 위 Via 의 branch — 트랜잭션 짝짓기(RFC 3261 §17.1.3, §17.2.3).
    var topViaBranch: String? { headers.values("Via").first.flatMap { SIPVia(parsing: $0)?.branch } }
    var fromTag: String? { headers.first("From").flatMap { SIPNameAddr(parsing: $0)?.param("tag") } }
    var toTag: String? { headers.first("To").flatMap { SIPNameAddr(parsing: $0)?.param("tag") } }

    func serialized() -> String {
        var out: String
        switch startLine {
        case let .request(method, uri): out = "\(method) \(uri) SIP/2.0\r\n"
        case let .response(code, reason): out = "SIP/2.0 \(code) \(reason)\r\n"
        }
        for field in headers.fields where field.name.caseInsensitiveCompare("Content-Length") != .orderedSame {
            out += "\(field.name): \(field.value)\r\n"
        }
        out += "Content-Length: \(body.utf8.count)\r\n\r\n"
        out += body
        return out
    }
}

/// 헤더 목록. 순서를 지키고 이름은 대소문자를 가리지 않는다. 축약형(RFC 3261 §7.3.3)은 읽을 때 정식 이름으로 바꾼다.
struct SIPHeaders: Sendable, Equatable {
    private(set) var fields: [(name: String, value: String)] = []

    init() {}

    static func == (a: SIPHeaders, b: SIPHeaders) -> Bool {
        a.fields.count == b.fields.count && zip(a.fields, b.fields).allSatisfy { $0.name == $1.name && $0.value == $1.value }
    }

    static let compactForms: [String: String] = [
        "i": "Call-ID", "m": "Contact", "e": "Content-Encoding", "l": "Content-Length",
        "c": "Content-Type", "f": "From", "s": "Subject", "k": "Supported", "t": "To", "v": "Via",
        "o": "Event", "r": "Refer-To", "b": "Referred-By", "u": "Allow-Events", "x": "Session-Expires",
    ]

    static func canonical(_ name: String) -> String {
        if name.count == 1, let full = compactForms[name.lowercased()] { return full }
        return name
    }

    private static func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }

    mutating func add(_ name: String, _ value: String) { fields.append((Self.canonical(name), value)) }

    /// 같은 이름을 모두 지우고 하나로 둔다.
    mutating func set(_ name: String, _ value: String) {
        remove(name)
        add(name, value)
    }

    mutating func remove(_ name: String) {
        let n = Self.canonical(name)
        fields.removeAll { Self.same($0.name, n) }
    }

    /// 그 이름의 첫 헤더 줄 값(쉼표로 나누지 않음).
    func first(_ name: String) -> String? {
        let n = Self.canonical(name)
        return fields.first { Self.same($0.name, n) }?.value
    }

    /// 그 이름의 모든 값. 쉼표로 이어 쓴 값(Via·Route·Record-Route·Contact 등)은 하나씩 나눈다(RFC 3261 §7.3.1).
    func values(_ name: String) -> [String] {
        let n = Self.canonical(name)
        return fields.filter { Self.same($0.name, n) }.flatMap { splitCommaList($0.value) }
    }

    /// 헤더 줄 그대로(나누지 않음) — Record-Route 를 그대로 복사할 때.
    func lines(_ name: String) -> [String] {
        let n = Self.canonical(name)
        return fields.filter { Self.same($0.name, n) }.map(\.value)
    }
}

/// 따옴표와 <> 안의 쉼표는 나누지 않는다.
func splitCommaList(_ s: String) -> [String] {
    var out: [String] = []
    var cur = ""
    var inQuote = false
    var inAngle = false
    var escaped = false
    for ch in s {
        if escaped { cur.append(ch); escaped = false; continue }
        switch ch {
        case "\\" where inQuote: escaped = true; cur.append(ch)
        case "\"": inQuote.toggle(); cur.append(ch)
        case "<" where !inQuote: inAngle = true; cur.append(ch)
        case ">" where !inQuote: inAngle = false; cur.append(ch)
        case "," where !inQuote && !inAngle:
            let t = cur.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { out.append(t) }
            cur = ""
        default: cur.append(ch)
        }
    }
    let t = cur.trimmingCharacters(in: .whitespaces)
    if !t.isEmpty { out.append(t) }
    return out
}

enum SIPParseError: Error, Equatable {
    case empty, badStartLine, badHeader(String), lengthMismatch
}

extension SIPMessage {
    /// 텍스트 하나를 메시지로 읽는다. 접힌 헤더 줄(앞이 공백)은 이어 붙인다.
    init(parsing text: String) throws {
        guard let split = text.range(of: "\r\n\r\n") ?? text.range(of: "\n\n") else {
            // 본문 없는 메시지가 빈 줄 없이 끝난 경우도 받는다.
            try self.init(head: text, body: "")
            return
        }
        try self.init(head: String(text[..<split.lowerBound]), body: String(text[split.upperBound...]))
    }

    private init(head: String, body rawBody: String) throws {
        var lines = head.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        while let f = lines.first, f.isEmpty { lines.removeFirst() } // RFC 3261 §7.5 앞쪽 빈 줄은 무시
        guard let first = lines.first else { throw SIPParseError.empty }

        let start: StartLine
        if first.hasPrefix("SIP/2.0 ") {
            let rest = first.dropFirst("SIP/2.0 ".count)
            let parts = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard let code = Int(parts.first ?? ""), (100...699).contains(code) else { throw SIPParseError.badStartLine }
            start = .response(code: code, reason: parts.count > 1 ? String(parts[1]) : "")
        } else {
            let parts = first.split(separator: " ")
            guard parts.count == 3, parts[2] == "SIP/2.0" else { throw SIPParseError.badStartLine }
            start = .request(method: String(parts[0]).uppercased(), uri: String(parts[1]))
        }

        var headers = SIPHeaders()
        var pending: (String, String)?
        for line in lines.dropFirst() {
            if line.first == " " || line.first == "\t" {
                guard pending != nil else { throw SIPParseError.badHeader(line) }
                pending!.1 += " " + line.trimmingCharacters(in: .whitespaces)
                continue
            }
            if let p = pending { headers.add(p.0, p.1) }
            guard let colon = line.firstIndex(of: ":") else { throw SIPParseError.badHeader(line) }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { throw SIPParseError.badHeader(line) }
            pending = (name, line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        if let p = pending { headers.add(p.0, p.1) }

        var body = rawBody
        if let lenText = headers.first("Content-Length") {
            // 음수·숫자 아님은 거절한다(음수로 prefix 를 부르면 프로세스가 죽는다).
            guard let len = Int(lenText.trimmingCharacters(in: .whitespaces)), len >= 0 else { throw SIPParseError.badHeader("Content-Length") }
            let bytes = Array(rawBody.utf8)
            guard bytes.count >= len else { throw SIPParseError.lengthMismatch }
            body = String(decoding: bytes.prefix(len), as: UTF8.self)
        }
        self.init(startLine: start, headers: headers, body: body)
    }
}
