#if os(macOS)
import Dispatch
import Foundation
import GreedProtocol
import Network

public enum PhoneClientError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The stream could not be opened (see `UsbmuxError`).
    case dial(UsbmuxError)
    /// The stream opened and then no byte came back within the silence deadline: the app is suspended or wedged.
    case silent
    /// The phone accepted and then ended the connection (closed it, or reset it) before any byte of an answer came.
    case closedWithoutResponse
    case timeout
    case malformedResponse(String)
    case http(status: Int, error: ErrorResponse?)
    case decoding(String)

    public var description: String {
        switch self {
        case .dial(let e): "could not reach the phone: \(e)"
        case .silent: "phone accepted the connection but sent nothing"
        case .closedWithoutResponse: "phone closed the connection without answering"
        case .timeout: "phone answered too slowly"
        case .malformedResponse(let why): "malformed response (\(why))"
        case .http(let status, let error): "HTTP \(status)\(error.map { ": \($0.error)" } ?? "")"
        case .decoding(let why): "could not decode the response (\(why))"
        }
    }
}

public struct PhoneResponse: Sendable, Equatable {
    public var status: Int
    public var headers: [String: String]
    public var body: [UInt8]
}

/// Client for the phone's control API. Every call dials a fresh stream, because the API is `Connection: close`.
public struct PhoneClient: Sendable {
    public var dialer: PhoneDialer
    /// Total time for one request once the stream is open.
    public var deadline: Double
    /// How long the phone may stay completely silent after the request before it counts as suspended.
    public var silenceDeadline: Double
    /// Whether a reset, a missing connection or a broken pipe on the first request counts as the phone ending the
    /// connection instead of answering. Only a stream that was authenticated first (the LAN) can read it that way; on
    /// other streams such an error is trouble with the transport and stays a failure.
    public var readsHangUpAsClosed = false

    public init(dialer: PhoneDialer, deadline: Double = 10, silenceDeadline: Double = 2) {
        self.dialer = dialer
        self.deadline = deadline
        self.silenceDeadline = silenceDeadline
    }

    public static let maxResponseBytes = 64 << 20

    // MARK: Typed calls

    public func status() async throws -> StatusResponse { try await get(.status) }
    public func ping() async throws -> PingResponse { try await get(.ping) }
    public func time() async throws -> TimeResponse { try await get(.time) }
    public func survey() async throws -> SurveyResponse { try await get(.survey) }
    public func config() async throws -> ConfigResponse { try await get(.config) }
    public func pair() async throws -> PairResponse { try await get(.pair) }

    public func putConfig(_ lab: LabConfig) async throws -> ConfigResponse {
        try decode(try await send(.put, .config, body: try GreedJSON.encode(lab)))
    }

    @discardableResult
    public func mark(_ label: String) async throws -> PhoneResponse {
        try await send(.post, .mark, body: try GreedJSON.encode(MarkRequest(label: label)))
    }

    public func log(since: UInt64 = 0) async throws -> [UInt8] {
        try await send(.get, .log, query: "since=\(since)").body
    }

    public func export() async throws -> [UInt8] { try await send(.get, .export).body }

    /// The selftest body has no shared type, so it is returned as raw JSON bytes. It can take a while on the phone.
    /// With no `speed`, the request is exactly what older Macs send. A phone app that predates the speed query ignores
    /// it and answers without a `speed` field.
    public func selftest(speed: SelftestRequest? = nil, timeout: Double = 120) async throws -> [UInt8] {
        var patient = self
        patient.deadline = timeout
        patient.silenceDeadline = timeout
        return try await patient.send(.post, .selftest, query: speed?.queryString, body: []).body
    }

    public func get<T: Decodable>(_ route: ControlRoute, query: String? = nil) async throws -> T {
        try decode(try await send(.get, route, query: query))
    }

    private func decode<T: Decodable>(_ response: PhoneResponse) throws -> T {
        do {
            return try GreedJSON.decode(T.self, from: response.body)
        } catch {
            throw PhoneClientError.decoding("\(error)")
        }
    }

    // MARK: Transport

    public enum Method: String, Sendable { case get = "GET", put = "PUT", post = "POST" }

    /// One request and its complete response. Non-2xx answers throw `.http`.
    public func send(_ method: Method, _ route: ControlRoute, query: String? = nil, body: [UInt8]? = nil) async throws -> PhoneResponse {
        let response = try await raw(method: method.rawValue, path: route.path + (query.map { "?\($0)" } ?? ""), body: body)
        guard (200..<300).contains(response.status) else {
            throw PhoneClientError.http(status: response.status, error: try? GreedJSON.decode(ErrorResponse.self, from: response.body))
        }
        return response
    }

    /// Lowest level, also used to send deliberately malformed control requests in tests.
    public func raw(method: String, path: String, extraHeaders: [(String, String)] = [], body: [UInt8]? = nil) async throws -> PhoneResponse {
        let queue = DispatchQueue(label: "app.greed.phone-client")
        let connection: NWConnection
        do {
            connection = try await dialer.dial(queue)
        } catch {
            throw PhoneClientError.dial(UsbmuxError(error))
        }
        defer { connection.cancel() }

        var head = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\(Wire.controlHeaderName): \(Wire.controlHeaderValue)\r\nAccept: application/json\r\nConnection: close\r\n"
        for (name, value) in extraHeaders { head += "\(name): \(value)\r\n" }
        if let body { head += "Content-Type: \(Wire.controlContentType)\r\nContent-Length: \(body.count)\r\n" }
        head += "\r\n"
        let request = Array(head.utf8) + (body ?? [])

        let silence = silenceDeadline
        let total = deadline
        let hangUpIsClosed = readsHangUpAsClosed
        do {
            return try await withDeadline(total, onExpire: { connection.cancel() }) {
                // A connection the phone has already dropped fails the write instead of the read; it is the same event.
                do {
                    try await connection.sendAll(request)
                } catch StreamError.peerEnded where hangUpIsClosed {
                    throw PhoneClientError.closedWithoutResponse
                }
                return try await Self.readResponse(from: connection, silenceDeadline: silence, hangUpIsClosed: hangUpIsClosed)
            }
        } catch let error as PhoneClientError {
            throw error
        } catch {
            switch StreamError.from(error) {
            case .timeout: throw PhoneClientError.timeout
            case .closed: throw PhoneClientError.closedWithoutResponse
            default: throw PhoneClientError.dial(UsbmuxError(error))
            }
        }
    }

    private static func readResponse(from connection: NWConnection, silenceDeadline: Double, hangUpIsClosed: Bool) async throws -> PhoneResponse {
        var buffer: [UInt8] = []
        var parsed: (status: Int, headers: [String: String], bodyStart: Int)?
        var first = true
        while true {
            if let parsed {
                let want = Int(parsed.headers["content-length"] ?? "") ?? -1
                if want >= 0, buffer.count - parsed.bodyStart >= want {
                    return PhoneResponse(status: parsed.status, headers: parsed.headers, body: Array(buffer[parsed.bodyStart..<(parsed.bodyStart + want)]))
                }
            }
            let chunk: [UInt8]?
            if first {
                do {
                    chunk = try await withDeadline(silenceDeadline, onExpire: { connection.cancel() }) {
                        try await connection.receiveSome(max: 64 * 1024)
                    }
                } catch StreamError.timeout {
                    throw PhoneClientError.silent
                } catch StreamError.peerEnded where hangUpIsClosed {
                    // Reset before any byte of the response: the phone ended the connection instead of answering.
                    throw PhoneClientError.closedWithoutResponse
                }
                first = false
            } else {
                chunk = try await connection.receiveSome(max: 256 * 1024)
            }
            guard let chunk else {
                if buffer.isEmpty { throw PhoneClientError.closedWithoutResponse }
                guard let parsed else { throw PhoneClientError.malformedResponse("ended inside the header") }
                if parsed.headers["content-length"] != nil { throw PhoneClientError.malformedResponse("body shorter than Content-Length") }
                return PhoneResponse(status: parsed.status, headers: parsed.headers, body: Array(buffer[parsed.bodyStart...]))
            }
            buffer += chunk
            if buffer.count > maxResponseBytes { throw PhoneClientError.malformedResponse("response too large") }
            if parsed == nil { parsed = try parseHead(buffer) }
        }
    }

    static func parseHead(_ buffer: [UInt8]) throws -> (status: Int, headers: [String: String], bodyStart: Int)? {
        let terminator: [UInt8] = [13, 10, 13, 10]
        guard let end = buffer.firstRange(of: terminator) else {
            if buffer.count > 64 * 1024 { throw PhoneClientError.malformedResponse("header too large") }
            return nil
        }
        let text = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        var lines = text.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ", maxSplits: 2)
        guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/"), let status = Int(statusLine[1]) else {
            throw PhoneClientError.malformedResponse("bad status line")
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { throw PhoneClientError.malformedResponse("bad header line") }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil { throw PhoneClientError.malformedResponse("unexpected Transfer-Encoding") }
        return (status, headers, end.upperBound)
    }
}

extension StreamError {
    static func from(_ error: any Error) -> StreamError {
        if let e = error as? StreamError { return e }
        if error is CancellationError { return .cancelled }
        return .failed("\(error)")
    }
}
#endif
