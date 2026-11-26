/// Why a background activity session is not delivering, in words the UI can show.
public struct LocationDiagnosticFlags: Sendable, Equatable {
    public var authorizationDenied = false
    public var authorizationDeniedGlobally = false
    public var authorizationRestricted = false
    public var insufficientlyInUse = false

    public init(
        authorizationDenied: Bool = false, authorizationDeniedGlobally: Bool = false,
        authorizationRestricted: Bool = false, insufficientlyInUse: Bool = false
    ) {
        self.authorizationDenied = authorizationDenied
        self.authorizationDeniedGlobally = authorizationDeniedGlobally
        self.authorizationRestricted = authorizationRestricted
        self.insufficientlyInUse = insufficientlyInUse
    }

    public var blockingReason: String? {
        if authorizationDeniedGlobally { return "Location Services are switched off in Settings." }
        if authorizationDenied { return "Location permission is denied." }
        if authorizationRestricted { return "Location access is restricted on this device." }
        if insufficientlyInUse { return "iOS does not consider Greed in use." }
        return nil
    }
}
