import Darwin
import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

struct TestFailure: Error, CustomStringConvertible {
    var description: String
    init(_ d: String) { description = d }
}

/// The helper under test, wired to recording fakes and a clock that moves only when told to.
struct Rig {
    static let uid: UInt32 = 501
    static let clientPID: Int32 = 4242
    static let helperPID: Int32 = 777

    let fakes: FakeBackendSet
    let service: HelperService
    /// Every line the helper wrote to its log.
    let lines = Guarded<[String]>([])
    var log: OperationLog { fakes.log }

    init(allowedUID: UInt32 = Rig.uid, idleExit: Double? = nil, pingTimeout: Double = 60, primaryService: Bool = true, enginePath: String = "/Library/PrivilegedHelperTools/app.greed.greed-tun") {
        let fakes = FakeBackendSet()
        if primaryService { fakes.store.seedPrimaryService() }
        let counter = Guarded<Int>(0)
        let identity = HelperIdentity(bootID: "BOOT-A", pid: Rig.helperPID, makeServiceID: { counter.with { $0 += 1; return "SVC-T\($0)" } })
        self.fakes = fakes
        let lines = self.lines
        service = HelperService(
            config: HelperConfig(allowedUID: allowedUID, pingTimeout: pingTimeout, idleExit: idleExit, enginePath: enginePath),
            backends: fakes.backends, identity: identity, log: { line in lines.with { $0.append(line) } })
    }

    @discardableResult
    func connect(uid: UInt32 = Rig.uid, pid: Int32 = Rig.clientPID) throws -> SessionID {
        switch service.connect(peer: PeerIdentity(uid: uid, pid: pid)) {
        case .accepted(let id): return id
        case .rejected(let response): throw TestFailure("rejected: \(response.error?.code.rawValue ?? "?")")
        }
    }

    @discardableResult
    func send(_ session: SessionID, _ request: HelperRequest) -> HelperResponse {
        service.handle(session: session, envelope: HelperEnvelope(id: 1, request: request)).response
    }

    func reply(_ session: SessionID, _ request: HelperRequest) -> ServiceReply {
        service.handle(session: session, envelope: HelperEnvelope(id: 1, request: request))
    }

    /// Connect and say hello, the way the app does.
    func session(version: String = HelperProtocolInfo.version) throws -> SessionID {
        let id = try connect()
        let response = send(id, .hello(clientVersion: version))
        #expect(response.ok)
        return id
    }

    func state(_ session: SessionID) -> HelperState? { send(session, .status).result?.state }

    func enableProxy(_ session: SessionID, port: Int = 47080, bypass: [String] = []) throws -> HelperResponse {
        send(session, .proxyEnable(try ProxyParams(socksPort: port, extraBypass: bypass)))
    }

    func tunnelUp(_ session: SessionID, port: Int = 47080) throws -> HelperResponse {
        send(session, .tunnelUp(try TunnelParams(socksPort: port)))
    }
}

func isDir(_ path: String) -> Bool {
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
}

func makeTempDirectory() throws -> String {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("greed-net-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.path
}

func waitUntil(timeout: Double = 10, interval: Double = 0.02, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: interval)
    }
    return condition()
}

/// Everything in this target runs serially: several tests share process-wide resources (descriptors, child processes).
@Suite(.serialized) enum MacNetTests {}
