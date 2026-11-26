public enum HelperErrorCode: String, Codable, Sendable, CaseIterable {
    case badFrame = "bad-frame"
    case frameTooLarge = "frame-too-large"
    case badRequest = "bad-request"
    case unknownVerb = "unknown-verb"
    case badParams = "bad-params"
    case versionMismatch = "version-mismatch"
    case helloRequired = "hello-required"
    case unauthorized
    case busy
    case wrongMode = "wrong-mode"
    case portNotOwned = "port-not-owned"
    case noPrimaryService = "no-primary-service"
    case noServices = "no-services"
    case conflict
    case verifyFailed = "verify-failed"
    case backendFailure = "backend-failure"
    case internalError = "internal"
}

public struct HelperProtocolError: Error, Equatable, Sendable, CustomStringConvertible {
    public var code: HelperErrorCode
    public var message: String
    /// The request id when the frame was readable enough to carry one.
    public var requestID: Int?

    public init(_ code: HelperErrorCode, _ message: String, requestID: Int? = nil) {
        self.code = code
        self.message = message
        self.requestID = requestID
    }

    public var description: String { "\(code.rawValue): \(message)" }
}
