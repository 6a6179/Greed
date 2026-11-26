import Foundation
import GreedProtocol
import GreedSupport

/// Engine state a control handler may read, captured on the engine's queue.
public struct ControlContext: Sendable {
    public var snapshot: EngineSnapshot
    public var instanceID: String
    public var token: AuthToken?
    public var pingSequence: UInt64
    public var uptimeNanos: UInt64

    public init(snapshot: EngineSnapshot, instanceID: String, token: AuthToken?, pingSequence: UInt64, uptimeNanos: UInt64) {
        self.snapshot = snapshot
        self.instanceID = instanceID
        self.token = token
        self.pingSequence = pingSequence
        self.uptimeNanos = uptimeNanos
    }
}

/// Serves the `/greed/v1/` routes. It is a pure function of the request, the peer class and the engine context,
/// so it is tested without sockets as well as through the engine.
public struct ControlRouter: Sendable {
    public let provider: any ControlProvider

    public init(provider: any ControlProvider) {
        self.provider = provider
    }

    /// Builds the full response bytes. `applyLab` is called synchronously for an accepted `PUT config`.
    public func handle(
        _ request: ControlRequest,
        peer: PeerClass,
        context: ControlContext,
        applyLab: (LabConfig) -> Void,
        reply: @escaping @Sendable ([UInt8]) -> Void
    ) {
        if case .forbidden(let reason) = request.validate() {
            reply(Self.error(403, "forbidden", detail: "\(reason)"))
            return
        }
        switch request.resolve() {
        case .notFound:
            reply(Self.error(404, "not found"))
        case .methodNotAllowed(let allowed):
            reply(Self.error(405, "method not allowed", extra: [HTTPHeader(name: "Allow", value: allowed.joined(separator: ", "))]))
        case .route(let route):
            if route.loopbackOnly, peer != .loopback {
                reply(Self.error(403, "loopback only"))
                return
            }
            serve(route, request, context: context, applyLab: applyLab, reply: reply)
        }
    }

    private func serve(
        _ route: ControlRoute, _ request: ControlRequest, context: ControlContext,
        applyLab: (LabConfig) -> Void, reply: @escaping @Sendable ([UInt8]) -> Void
    ) {
        let snap = context.snapshot
        switch route {
        case .ping:
            reply(Self.json(PingResponse(seq: context.pingSequence, uptimeNanos: context.uptimeNanos)))

        case .status:
            let phone = provider.phoneStatus()
            reply(Self.json(StatusResponse(
                appVersion: phone.appVersion, gitSHA: phone.gitSHA, instanceID: context.instanceID,
                isSimulator: phone.isSimulator, uptimeSeconds: snap.uptimeSeconds, appState: phone.appState,
                listener: snap.listener, sessions: snap.sessions, bytesUp: snap.bytesUp, bytesDown: snap.bytesDown,
                keepalive: phone.keepalive, lastSuspensionGapSeconds: snap.lastSuspensionGapSeconds,
                suspensionCount: snap.suspensionCount, egressPolicy: snap.lab.egressPolicy, cellular: snap.cellular,
                hotspotActive: phone.hotspotActive, labMode: provider.labMode, lanAccess: snap.security.lanAccess,
                bundleID: phone.bundleID, signingExpiry: phone.signingExpiry, backgroundModes: phone.backgroundModes,
                profileExpiry: phone.profileExpiry, certificateExpiry: phone.certificateExpiry
            )))

        case .survey:
            reply(Self.json(provider.survey()))

        case .selftest:
            provider.runSelftest(request: SelftestRequest(query: request.query)) { response in
                reply(Replies.http(
                    status: response.status,
                    headers: [HTTPHeader(name: "Content-Type", value: response.contentType), HTTPHeader(name: "Cache-Control", value: "no-store")],
                    body: response.body
                ))
            }

        case .config:
            if request.method == "GET" {
                reply(Self.json(ConfigResponse(labMode: provider.labMode, lab: snap.lab, security: snap.security)))
                return
            }
            guard provider.labMode else {
                reply(Self.error(403, "lab mode is off", detail: "switch Lab mode on in the phone app to change test settings"))
                return
            }
            guard let lab = try? GreedJSON.decode(LabConfig.self, from: request.body) else {
                reply(Self.error(400, "invalid config", detail: "the body must be a complete LabConfig object"))
                return
            }
            applyLab(lab)
            provider.labConfigApplied(lab)
            reply(Self.json(ConfigResponse(labMode: true, lab: lab, security: snap.security)))

        case .mark:
            guard let mark = try? GreedJSON.decode(MarkRequest.self, from: request.body), !mark.label.isEmpty,
                  mark.label.utf8.count <= 200 else {
                reply(Self.error(400, "invalid mark", detail: "label must be 1 to 200 bytes"))
                return
            }
            provider.recordMark(mark.label)
            reply(Replies.json(body: Array(#"{"ok":true}"#.utf8)))

        case .log:
            let query = request.query
            var since: UInt64 = 0
            if let text = query["since"] {
                guard let value = UInt64(text) else {
                    reply(Self.error(400, "invalid since"))
                    return
                }
                since = value
            }
            var limit = 500
            if let text = query["limit"] {
                guard let value = Int(text), (1...2000).contains(value) else {
                    reply(Self.error(400, "invalid limit"))
                    return
                }
                limit = value
            }
            reply(Self.json(provider.logEntries(since: since, limit: limit)))

        case .export:
            reply(Replies.http(
                status: 200,
                headers: [HTTPHeader(name: "Content-Type", value: "application/x-ndjson"), HTTPHeader(name: "Cache-Control", value: "no-store")],
                body: provider.exportLog()
            ))

        case .pair:
            guard let token = context.token else {
                reply(Self.error(503, "no token", detail: "LAN authentication has no token configured"))
                return
            }
            reply(Self.json(PairResponse(
                instanceID: context.instanceID, port: snap.listener.port ?? 0, token: token.base64URL,
                addresses: Self.lanAddresses()
            )))

        case .time:
            // Suspending first, so the continuous reading is never behind it, even on a device that has not slept.
            let suspending = MonotonicClock.suspendingNanoseconds()
            let continuous = MonotonicClock.continuousNanoseconds()
            reply(Self.json(TimeResponse(
                continuousNanos: continuous, suspendingNanos: suspending, wallClock: ISO8601DateFormatter().string(from: Date())
            )))
        }
    }

    /// Addresses a LAN client could dial: up, non-loopback interfaces carrying addresses a peer would be admitted from.
    static func lanAddresses() -> [PairAddress] {
        var out: [PairAddress] = []
        for iface in InterfaceInventory.snapshot() where iface.isUp && iface.functionalType != .loopback {
            for a in iface.addresses {
                guard PeerAdmission.classify(a.address) == .lan else { continue }
                switch a.address {
                case .v4(let v4): out.append(PairAddress(interface: iface.name, family: "ipv4", address: v4.description))
                case .v6(let v6): out.append(PairAddress(interface: iface.name, family: "ipv6", address: "\(v6)%\(iface.name)"))
                }
            }
        }
        return out
    }

    static func json<T: Encodable>(_ value: T, status: Int = 200) -> [UInt8] {
        let body = (try? GreedJSON.encode(value)) ?? Array("{}".utf8)
        return Replies.json(status: status, body: body)
    }

    static func error(_ status: Int, _ message: String, detail: String? = nil, extra: [HTTPHeader] = []) -> [UInt8] {
        let body = (try? GreedJSON.encode(ErrorResponse(error: message, detail: detail))) ?? []
        guard !extra.isEmpty else { return Replies.json(status: status, body: body) }
        return Replies.http(
            status: status,
            headers: [HTTPHeader(name: "Content-Type", value: Wire.controlContentType), HTTPHeader(name: "Cache-Control", value: "no-store")] + extra,
            body: body
        )
    }
}
