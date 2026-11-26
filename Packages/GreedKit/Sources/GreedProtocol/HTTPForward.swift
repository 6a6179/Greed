public enum HTTPForward {
    /// Headers that apply to a single hop and are never forwarded. `Transfer-Encoding` and `Content-Length` are
    /// deliberately kept: the body is relayed as-is, so the upstream needs the original framing to read it.
    static let hopByHop: Set<String> = [
        "connection", "proxy-connection", "keep-alive", "proxy-authorization",
        "proxy-authenticate", "te", "trailer", "upgrade",
    ]
    private static let framing: Set<String> = ["content-length", "transfer-encoding", "host"]

    /// Origin-form request head for an absolute-form request: request line rewritten, `Host` replaced with the
    /// authority from the URI, hop-by-hop headers (including any the `Connection` header names) removed,
    /// and `Connection: close` added. The result ends with the blank line.
    public static func rewrite(head: HTTPHead, hostHeader: String, originForm: String) -> [UInt8] {
        var named: Set<String> = []
        for value in head.values(of: "Connection") {
            for token in value.split(separator: ",") {
                named.insert(token.trimmingASCIISpace().lowercasedASCII())
            }
        }

        var text = "\(head.method) \(originForm) HTTP/1.1\r\n"
        text += "Host: \(hostHeader)\r\n"
        for header in head.headers {
            let lower = header.name.lowercasedASCII()
            if lower == "host" { continue }
            if hopByHop.contains(lower) { continue }
            if named.contains(lower) && !framing.contains(lower) { continue }
            text += "\(header.name): \(header.value)\r\n"
        }
        text += "Connection: close\r\n\r\n"
        return Array(text.utf8)
    }
}

extension Substring {
    func trimmingASCIISpace() -> Substring {
        var s = self
        while let f = s.first, f == " " || f == "\t" { s = s.dropFirst() }
        while let l = s.last, l == " " || l == "\t" { s = s.dropLast() }
        return s
    }
}

extension Substring {
    func lowercasedASCII() -> String { String(self).lowercasedASCII() }
}

extension String {
    func lowercasedASCII() -> String {
        String(decoding: self.utf8.map(lowerASCII), as: UTF8.self)
    }
}
