/// What the caller should do after feeding bytes to a `HandshakeMachine`.
public enum HandshakeDecision: Sendable, Equatable {
    /// Nothing decidable yet; read more from the client.
    case needMore
    /// Write these bytes to the client (the SOCKS5 method-selection reply), then keep reading and feed the machine again.
    case sendAndContinue([UInt8])
    case proxy(ProxyRequest)
    case control(ControlRequest)
    /// Write `response` (possibly empty) and close.
    case reject(Rejection)
}

public struct ProxyRequest: Sendable, Equatable {
    public var proxyProtocol: ProxyProtocol
    public var target: Target
    /// Bytes the client sent after the request that the machine had already read. They belong to the upstream
    /// (TLS ClientHello after CONNECT, request body for forwarded HTTP) and must not be lost.
    public var residual: [UInt8]
    /// For `.httpForward`: the rewritten origin-form request head to send upstream before `residual`. Empty otherwise.
    public var upstreamHead: [UInt8]
    /// Bytes owed to the client before the engine's own reply: the SOCKS5 method-selection reply when the client
    /// pipelined its greeting and request in one read.
    public var clientPrefix: [UInt8]

    public init(
        proxyProtocol: ProxyProtocol, target: Target, residual: [UInt8] = [],
        upstreamHead: [UInt8] = [], clientPrefix: [UInt8] = []
    ) {
        self.proxyProtocol = proxyProtocol
        self.target = target
        self.residual = residual
        self.upstreamHead = upstreamHead
        self.clientPrefix = clientPrefix
    }

    /// Everything to write upstream first once it is connected.
    public var initialUpstreamBytes: [UInt8] { upstreamHead + residual }
}

public enum RejectReason: Sendable, Equatable {
    case unrecognizedProtocol
    case socks5NoAcceptableMethod
    case socks5UnsupportedCommand
    case socks5UnsupportedAddressType
    case socks5Malformed
    case socks4Malformed
    case socks4UnsupportedCommand
    case httpMalformed(HTTPParseError)
    case httpUnsupportedTarget
    case httpNotFound
    case httpBodyTooLarge
    case httpBodyFraming
    case invalidTarget
    case ambiguousTarget
    case bufferOverflow
}

public struct Rejection: Sendable, Equatable {
    public var reason: RejectReason
    /// Exact bytes to write before closing; empty means close silently.
    public var response: [UInt8]

    public init(reason: RejectReason, response: [UInt8]) {
        self.reason = reason
        self.response = response
    }
}

public struct HandshakeConfig: Sendable, Equatable {
    public var bufferCap: Int
    public var controlBodyCap: Int
    public var maxHeaders: Int

    public init(
        bufferCap: Int = Wire.Limits.handshakeBufferCap,
        controlBodyCap: Int = Wire.Limits.controlBodyCap,
        maxHeaders: Int = Wire.Limits.maxHeaderCount
    ) {
        self.bufferCap = bufferCap
        self.controlBodyCap = controlBodyCap
        self.maxHeaders = maxHeaders
    }
}

/// Socket-free protocol sniffer and handshake parser. Feed it whatever the transport delivers, in any chunking;
/// it accumulates bytes and answers with a decision. Split and merged reads give the same result by construction
/// because every step re-examines the accumulated buffer.
///
/// After `.proxy`, `.control` or `.reject` the machine is finished and ignores further input.
public struct HandshakeMachine: Sendable {
    private enum State {
        case sniffing
        case socks5Greeting
        case socks5Request
        case socks4
        case http
        case finished
    }

    private var state: State = .sniffing
    private var buffer: [UInt8] = []
    /// Reply bytes already decided but not yet handed to the caller.
    private var pendingClientBytes: [UInt8] = []
    /// Where the next search for the end of an HTTP head resumes, so one-byte reads stay linear.
    private var httpScanOffset = 0
    private let config: HandshakeConfig

    public init(config: HandshakeConfig = HandshakeConfig()) {
        self.config = config
    }

    public var isFinished: Bool {
        if case .finished = state { return true }
        return false
    }

    /// Bytes accumulated and not yet consumed.
    public var bufferedByteCount: Int { buffer.count }

    public mutating func receive<C: Collection>(_ bytes: C) -> HandshakeDecision where C.Element == UInt8 {
        if case .finished = state { return .needMore }
        buffer.append(contentsOf: bytes)
        return advance()
    }

    private mutating func advance() -> HandshakeDecision {
        while true {
            switch state {
            case .finished:
                return .needMore

            case .sniffing:
                guard let first = buffer.first else { return waiting() }
                switch first {
                case Wire.SOCKS.version5: state = .socks5Greeting
                case Wire.SOCKS.version4: state = .socks4
                case 0x41...0x5A: state = .http
                default: return finish(reject: .unrecognizedProtocol, response: [])
                }

            case .socks5Greeting:
                guard buffer.count >= 2 else { return waiting() }
                let methodCount = Int(buffer[1])
                guard methodCount > 0 else {
                    return finish(reject: .socks5NoAcceptableMethod, response: Replies.socks5NoAcceptableMethod)
                }
                guard buffer.count >= 2 + methodCount else { return waiting() }
                let offersNoAuth = buffer[2..<(2 + methodCount)].contains(0x00)
                buffer.removeFirst(2 + methodCount)
                guard offersNoAuth else {
                    return finish(reject: .socks5NoAcceptableMethod, response: Replies.socks5NoAcceptableMethod)
                }
                pendingClientBytes += Replies.socks5NoAuth
                state = .socks5Request

            case .socks5Request:
                return socks5Request()

            case .socks4:
                return socks4Request()

            case .http:
                return httpRequest()
            }
        }
    }

    // MARK: Completion helpers

    /// Out of input: hand over any reply that is owed, otherwise just ask for more.
    private mutating func waiting() -> HandshakeDecision {
        guard !pendingClientBytes.isEmpty else { return .needMore }
        let out = pendingClientBytes
        pendingClientBytes = []
        return .sendAndContinue(out)
    }

    private mutating func finish(reject reason: RejectReason, response: [UInt8]) -> HandshakeDecision {
        state = .finished
        let out = pendingClientBytes + response
        pendingClientBytes = []
        buffer = []
        return .reject(Rejection(reason: reason, response: out))
    }

    private mutating func finish(
        proxy proto: ProxyProtocol, target: Target, consumed: Int, upstreamHead: [UInt8] = []
    ) -> HandshakeDecision {
        state = .finished
        let request = ProxyRequest(
            proxyProtocol: proto, target: target, residual: Array(buffer[consumed...]),
            upstreamHead: upstreamHead, clientPrefix: pendingClientBytes
        )
        pendingClientBytes = []
        buffer = []
        return .proxy(request)
    }

    // MARK: SOCKS5

    private mutating func socks5Request() -> HandshakeDecision {
        func reject(_ reason: RejectReason, _ rep: Socks5Reply) -> HandshakeDecision {
            finish(reject: reason, response: Replies.socks5(rep))
        }
        // Checks follow byte order so the verdict does not depend on how the bytes were chunked.
        guard buffer.count >= 1 else { return waiting() }
        guard buffer[0] == Wire.SOCKS.version5 else { return reject(.socks5Malformed, .generalFailure) }
        guard buffer.count >= 2 else { return waiting() }
        guard buffer[1] == 0x01 else { return reject(.socks5UnsupportedCommand, .commandNotSupported) }
        guard buffer.count >= 3 else { return waiting() }
        guard buffer[2] == 0x00 else { return reject(.socks5Malformed, .generalFailure) }
        guard buffer.count >= 4 else { return waiting() }

        let addressLength: Int
        let addressStart: Int
        switch buffer[3] {
        case 0x01:
            addressStart = 4
            addressLength = 4
        case 0x04:
            addressStart = 4
            addressLength = 16
        case 0x03:
            guard buffer.count >= 5 else { return waiting() }
            addressStart = 5
            addressLength = Int(buffer[4])
        default:
            return reject(.socks5UnsupportedAddressType, .addressTypeNotSupported)
        }
        let total = addressStart + addressLength + 2
        guard buffer.count >= total else { return waiting() }

        let portOffset = addressStart + addressLength
        let port = UInt16(buffer[portOffset]) << 8 | UInt16(buffer[portOffset + 1])
        let addressBytes = buffer[addressStart..<portOffset]

        let host: TargetHost
        if buffer[3] == 0x03 {
            guard addressLength > 0 else { return reject(.socks5Malformed, .generalFailure) }
            guard let name = String(validating: addressBytes, as: UTF8.self), !addressBytes.contains(0x00) else {
                return reject(.socks5Malformed, .generalFailure)
            }
            switch Target.parseHost(name) {
            case .success(let h): host = h
            case .failure(.ambiguousNumericHost): return reject(.ambiguousTarget, .notAllowed)
            case .failure: return reject(.invalidTarget, .generalFailure)
            }
        } else {
            host = .ip(IPAddress(bytes: addressBytes)!)
        }
        guard port != 0 else { return reject(.invalidTarget, .generalFailure) }
        return finish(proxy: .socks5, target: Target(host: host, port: port), consumed: total)
    }

    // MARK: SOCKS4 / 4a

    private mutating func socks4Request() -> HandshakeDecision {
        func reject(_ reason: RejectReason) -> HandshakeDecision {
            finish(reject: reason, response: Replies.socks4(.rejected))
        }
        guard buffer.count >= 2 else { return waiting() }
        guard buffer[1] == 0x01 else { return reject(.socks4UnsupportedCommand) }
        guard buffer.count >= 8 else { return waiting() }

        let port = UInt16(buffer[2]) << 8 | UInt16(buffer[3])
        let ip = IPv4Address(bytes: buffer[4..<8])!
        let isFourA = buffer[4] == 0 && buffer[5] == 0 && buffer[6] == 0 && buffer[7] != 0
        let cap = Wire.Limits.socks4FieldCap

        // USERID, NUL-terminated.
        guard let userEnd = firstNUL(from: 8, limit: 8 + cap + 1) else {
            return buffer.count > 8 + cap ? reject(.socks4Malformed) : waiting()
        }
        var consumed = userEnd + 1

        let host: TargetHost
        if isFourA {
            guard let nameEnd = firstNUL(from: consumed, limit: consumed + cap + 1) else {
                return buffer.count > consumed + cap ? reject(.socks4Malformed) : waiting()
            }
            guard let name = String(validating: buffer[consumed..<nameEnd], as: UTF8.self) else {
                return reject(.socks4Malformed)
            }
            switch Target.parseHost(name) {
            case .success(let h): host = h
            case .failure(.ambiguousNumericHost): return reject(.ambiguousTarget)
            case .failure: return reject(.invalidTarget)
            }
            consumed = nameEnd + 1
        } else {
            host = .ip(.v4(ip))
        }
        guard port != 0 else { return reject(.invalidTarget) }
        return finish(proxy: .socks4, target: Target(host: host, port: port), consumed: consumed)
    }

    /// Index of the first NUL in `buffer[from..<min(limit, count)]`.
    private func firstNUL(from: Int, limit: Int) -> Int? {
        var i = from
        let end = min(limit, buffer.count)
        while i < end {
            if buffer[i] == 0 { return i }
            i += 1
        }
        return nil
    }

    // MARK: HTTP

    private mutating func httpRequest() -> HandshakeDecision {
        func reject(_ reason: RejectReason, status: Int) -> HandshakeDecision {
            finish(reject: reason, response: Replies.http(status: status))
        }

        switch HTTPHeadParser.scan(buffer, from: httpScanOffset) {
        case .notFound(let resume):
            httpScanOffset = resume
            if buffer.count >= config.bufferCap { return reject(.httpMalformed(.headTooLarge), status: 431) }
            return waiting()
        case .bareLineFeed:
            return reject(.httpMalformed(.bareLineFeed), status: 400)
        case .found:
            break
        }

        let head: HTTPHead
        switch HTTPHeadParser.parse(buffer, maxBytes: config.bufferCap, maxHeaders: config.maxHeaders) {
        case .incomplete: return waiting()
        case .invalid(let error): return reject(.httpMalformed(error), status: error.statusCode)
        case .complete(let h): head = h
        }

        if head.method == "CONNECT" {
            switch Target.parseAuthority(head.target, defaultPort: nil) {
            case .success(let target):
                return finish(proxy: .httpConnect, target: target, consumed: head.byteCount)
            case .failure(.ambiguousNumericHost): return reject(.ambiguousTarget, status: 403)
            case .failure: return reject(.invalidTarget, status: 400)
            }
        }

        if head.target.hasPrefix("/") {
            return controlRequest(head)
        }

        let lower = head.target.lowercasedASCII()
        guard lower.hasPrefix("http://") else { return reject(.httpUnsupportedTarget, status: 400) }
        return absoluteForm(head)
    }

    private mutating func controlRequest(_ head: HTTPHead) -> HandshakeDecision {
        func reject(_ reason: RejectReason, status: Int) -> HandshakeDecision {
            finish(reject: reason, response: Replies.http(status: status))
        }
        let path = head.target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard path.hasPrefix(Wire.controlPathPrefix) else { return reject(.httpNotFound, status: 404) }
        if head.hasHeader(named: "Transfer-Encoding") { return reject(.httpBodyFraming, status: 400) }

        var length = 0
        let lengths = head.values(of: "Content-Length")
        if let first = lengths.first {
            guard lengths.allSatisfy({ $0 == first }), (1...10).contains(first.utf8.count),
                  first.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let n = Int(first) else {
                return reject(.httpBodyFraming, status: 400)
            }
            length = n
        }
        guard length <= config.controlBodyCap else { return reject(.httpBodyTooLarge, status: 413) }
        guard buffer.count >= head.byteCount + length else { return waiting() }

        let body = Array(buffer[head.byteCount..<(head.byteCount + length)])
        state = .finished
        pendingClientBytes = []
        buffer = []
        return .control(ControlRequest(head: head, body: body))
    }

    private mutating func absoluteForm(_ head: HTTPHead) -> HandshakeDecision {
        func reject(_ reason: RejectReason, status: Int) -> HandshakeDecision {
            finish(reject: reason, response: Replies.http(status: status))
        }
        let afterScheme = head.target.dropFirst("http://".count)
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        var authority = afterScheme[..<authorityEnd]
        var rest = afterScheme[authorityEnd...]
        if let at = authority.lastIndex(of: "@") { authority = authority[authority.index(after: at)...] }
        if let hash = rest.firstIndex(of: "#") { rest = rest[..<hash] }

        let target: Target
        switch Target.parseAuthority(String(authority), defaultPort: 80) {
        case .success(let t): target = t
        case .failure(.ambiguousNumericHost): return reject(.ambiguousTarget, status: 403)
        case .failure: return reject(.invalidTarget, status: 400)
        }

        let originForm: String
        if rest.isEmpty {
            originForm = "/"
        } else if rest.hasPrefix("?") {
            originForm = "/" + rest
        } else {
            originForm = String(rest)
        }

        var hostHeader: String
        switch target.host {
        case .ip(.v6(let a)): hostHeader = "[\(a)]"
        case .ip(.v4(let a)): hostHeader = a.description
        case .domain(let name): hostHeader = name
        }
        if target.port != 80 { hostHeader += ":\(target.port)" }

        let rewritten = HTTPForward.rewrite(head: head, hostHeader: hostHeader, originForm: originForm)
        return finish(proxy: .httpForward, target: target, consumed: head.byteCount, upstreamHead: rewritten)
    }
}
