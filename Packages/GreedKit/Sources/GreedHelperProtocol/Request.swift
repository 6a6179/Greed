import Foundation

public enum HelperVerb: String, CaseIterable, Codable, Sendable {
    case hello
    case ping
    case status
    case proxyEnable = "proxy.enable"
    case proxyDisable = "proxy.disable"
    case tunnelUp = "tunnel.up"
    case tunnelDown = "tunnel.down"
    case restore
    case uninstall

    /// Verbs that put the Mac into a Greed-controlled state. They need a `hello` with a matching major version; the
    /// verbs that undo state stay available to any client so a version skew can never strand the user.
    public var needsCompatibleVersion: Bool { self == .proxyEnable || self == .tunnelUp }
}

public enum HelperRequest: Equatable, Sendable {
    case hello(clientVersion: String)
    case ping
    case status
    case proxyEnable(ProxyParams)
    case proxyDisable
    case tunnelUp(TunnelParams)
    case tunnelDown
    case restore
    case uninstall

    public var verb: HelperVerb {
        switch self {
        case .hello: .hello
        case .ping: .ping
        case .status: .status
        case .proxyEnable: .proxyEnable
        case .proxyDisable: .proxyDisable
        case .tunnelUp: .tunnelUp
        case .tunnelDown: .tunnelDown
        case .restore: .restore
        case .uninstall: .uninstall
        }
    }
}

/// A request plus the id the reply must echo.
public struct HelperEnvelope: Equatable, Sendable {
    public var id: Int
    public var request: HelperRequest

    public init(id: Int, request: HelperRequest) {
        self.id = id
        self.request = request
    }

    /// The JSON body of the frame (without the length prefix).
    public func encodedBody() throws -> Data {
        var object: [String: HelperJSON] = ["id": .int(id), "verb": .string(request.verb.rawValue)]
        switch request {
        case .hello(let v): object["params"] = .object(["clientVersion": .string(v)])
        case .proxyEnable(let p):
            object["params"] = .object(["socksPort": .int(Int(p.socksPort)), "extraBypass": .array(p.extraBypass.map { .string($0) })])
        case .tunnelUp(let p): object["params"] = .object(["socksPort": .int(Int(p.socksPort))])
        default: break
        }
        return try JSONEncoder().encode(HelperJSON.object(object))
    }

    public func encodedFrame() throws -> Data {
        try HelperFraming.encode(try encodedBody())
    }
}

public enum HelperRequestParser {
    private static let envelopeKeys: Set<String> = ["id", "verb", "params"]

    /// Parses one frame body. Unknown keys anywhere are refused so nothing can be smuggled past the validators.
    public static func parse(_ body: Data) throws -> HelperEnvelope {
        let value: HelperJSON
        do {
            value = try JSONDecoder().decode(HelperJSON.self, from: body)
        } catch {
            throw HelperProtocolError(.badRequest, "body is not valid JSON")
        }
        guard case .object(let object) = value else {
            throw HelperProtocolError(.badRequest, "body must be a JSON object")
        }
        guard case .int(let id)? = object["id"] else {
            throw HelperProtocolError(.badRequest, "id must be an integer")
        }
        func fail(_ code: HelperErrorCode, _ message: String) -> HelperProtocolError {
            HelperProtocolError(code, message, requestID: id)
        }
        guard Set(object.keys).isSubset(of: envelopeKeys) else {
            throw fail(.badRequest, "unknown top-level key")
        }
        guard case .string(let name)? = object["verb"] else {
            throw fail(.badRequest, "verb must be a string")
        }
        guard let verb = HelperVerb(rawValue: name) else {
            throw fail(.unknownVerb, "unknown verb")
        }

        var params: [String: HelperJSON] = [:]
        switch object["params"] {
        case nil, .null?: break
        case .object(let p)?: params = p
        default: throw fail(.badParams, "params must be an object")
        }

        func requireKeys(_ allowed: Set<String>) throws {
            guard Set(params.keys).isSubset(of: allowed) else { throw fail(.badParams, "unknown parameter") }
        }
        func port() throws -> Int {
            guard case .int(let p)? = params["socksPort"] else { throw fail(.badParams, "socksPort must be an integer") }
            return p
        }

        do {
            switch verb {
            case .hello:
                try requireKeys(["clientVersion"])
                guard case .string(let v)? = params["clientVersion"], HelperValidation.majorVersion(of: v) != nil else {
                    throw fail(.badParams, "clientVersion must look like 1.0.0")
                }
                return HelperEnvelope(id: id, request: .hello(clientVersion: v))
            case .proxyEnable:
                try requireKeys(["socksPort", "extraBypass"])
                var bypass: [String] = []
                switch params["extraBypass"] {
                case nil, .null?: break
                case .array(let items)?:
                    for item in items {
                        guard case .string(let s) = item else { throw fail(.badParams, "extraBypass entries must be strings") }
                        bypass.append(s)
                    }
                default: throw fail(.badParams, "extraBypass must be an array")
                }
                return HelperEnvelope(id: id, request: .proxyEnable(try ProxyParams(socksPort: try port(), extraBypass: bypass)))
            case .tunnelUp:
                try requireKeys(["socksPort"])
                return HelperEnvelope(id: id, request: .tunnelUp(try TunnelParams(socksPort: try port())))
            case .ping, .status, .proxyDisable, .tunnelDown, .restore, .uninstall:
                try requireKeys([])
                let request: HelperRequest = switch verb {
                case .ping: .ping
                case .status: .status
                case .proxyDisable: .proxyDisable
                case .tunnelDown: .tunnelDown
                case .restore: .restore
                default: .uninstall
                }
                return HelperEnvelope(id: id, request: request)
            }
        } catch var error as HelperProtocolError {
            error.requestID = id
            throw error
        }
    }
}
