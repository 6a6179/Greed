#if os(iOS)
import Foundation
import GreedPhoneKit
import GreedProtocol
import GreedProxy
import GreedSupport
import GreedTestSupport
import Network
import Synchronization
import Testing

/// Runs the real controller and engine in the iOS Simulator and talks to it over loopback with raw HTTP.
extension SocketTests {
@Suite("PhoneController in the simulator")
@MainActor
struct PhoneControllerTests {
    struct Rig {
        var controller: PhoneController
        var dir: TempDirectory
        var defaults: UserDefaults
        var defaultsName: String
        var origin: LocalOrigin
    }

    func makeRig(smoke: Bool = true, labMode: Bool = true, autostart: Bool = false) async throws -> Rig {
        let origin = try await LocalOrigin.start(.http)
        let dir = TempDirectory()
        let (defaults, name) = makeDefaults()
        let endpoints = DiagnosticsEndpoints(
            publicIP: ProbeEndpoint(host: "127.0.0.1", port: origin.port, path: "/ip", tls: false),
            speed: ProbeEndpoint(host: "127.0.0.1", port: origin.port, path: "/bytes/1000?seed=1", tls: false)
        )
        let env = PhoneEnvironment(
            launch: LaunchOptions(autostart: autostart, smoke: smoke, labMode: labMode), defaults: defaults,
            instanceDirectory: dir.url.appendingPathComponent("support"), logDirectory: dir.url.appendingPathComponent("logs"),
            isSimulator: true, appVersion: "test", gitSHA: "abc123", signing: SigningInfo(bundleID: "test.bundle", backgroundModes: [], profile: nil),
            audit: InfoPlistAudit(backgroundModes: [], hasLocationUsageDescription: false), endpoints: endpoints, port: 0
        )
        return Rig(controller: PhoneController(environment: env), dir: dir, defaults: defaults, defaultsName: name, origin: origin)
    }

    /// Looks at `condition` every 50 ms, `timeout` seconds' worth of times. The wait is counted in looks, not on the
    /// clock: a busy simulator can hold the main actor for longer than the whole timeout, and a deadline on the clock
    /// would then pass without the condition being looked at again.
    func waitUntil(_ what: String, timeout: Double = 20, _ condition: () -> Bool) async -> Bool {
        for _ in 0..<Int(timeout / 0.05) {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if condition() { return true }
        Issue.record("timed out waiting for \(what)")
        return false
    }

    func request(_ port: UInt16, _ method: String, _ path: String, body: Data = Data()) async -> (status: Int, body: Data) {
        await RawHTTP.request(port: port, method: method, path: path, body: body)
    }

    @Test func smokeStartServesTheControlAPIAndStops() async throws {
        let rig = try await makeRig()
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let c = rig.controller
        c.launchApp()
        c.scenePhaseChanged(.active)
        c.start()
        #expect(c.isStarting)
        guard await waitUntil("running with a port", { c.isRunning && c.listener.port != nil && c.listener.state == .ready }) else { return }
        let port = try #require(c.listener.port)

        let status = await request(port, "GET", "/greed/v1/status")
        #expect(status.status == 200)
        let decoded = try GreedJSON.decode(StatusResponse.self, from: status.body)
        #expect(decoded.apiVersion == Wire.apiVersion)
        #expect(decoded.instanceID == c.instanceID)
        #expect(decoded.isSimulator && decoded.labMode)
        #expect(decoded.appVersion == "test" && decoded.gitSHA == "abc123" && decoded.bundleID == "test.bundle")
        #expect(decoded.appState == .active)
        #expect(decoded.signingExpiry == nil && decoded.backgroundModes.isEmpty)
        #expect(decoded.keepalive == KeepaliveStatus())
        #expect(decoded.egressPolicy == .systemDefault)
        #expect(decoded.listener.bindStrategy == .loopbackOnly)

        let time = await request(port, "GET", "/greed/v1/time")
        #expect(time.status == 200)
        _ = try GreedJSON.decode(TimeResponse.self, from: time.body)

        let survey = await request(port, "GET", "/greed/v1/survey")
        #expect(try GreedJSON.decode(SurveyResponse.self, from: survey.body).interfaces.contains { $0.name == "lo0" })

        c.stop()
        #expect(!c.isRunning)
        #expect(c.listener.state == .idle)
    }

    @Test func nothingServesATokenAndTheLogStillScrubsRegisteredSecrets() async throws {
        let rig = try await makeRig()
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let c = rig.controller
        c.launchApp()
        c.start()
        guard await waitUntil("listener", { c.listener.port != nil && c.listener.state == .ready }) else { return }
        let port = try #require(c.listener.port)

        #expect(await request(port, "GET", "/greed/v1/pair").status == 404)
        let status = try GreedJSON.decode(StatusResponse.self, from: await request(port, "GET", "/greed/v1/status").body)
        #expect(status.instanceID == c.instanceID)

        let secret = "sekret-" + UUID().uuidString
        c.log.redaction = RedactionPolicy(hostnames: c.log.redaction.hostnames, secrets: [secret])
        c.log.info("test", "the value is \(secret) honestly", fields: ["t": secret])
        let export = String(decoding: Data(try Data(contentsOf: c.makeLogExportFile())), as: UTF8.self)
        #expect(!export.contains(secret))
        #expect(export.contains("[redacted]"))
        c.stop()
    }

    @Test func labConfigOverTheAPIIsAdoptedButNotPersistedInSmoke() async throws {
        let rig = try await makeRig()
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let c = rig.controller
        c.launchApp()
        c.start()
        guard await waitUntil("listener", { c.listener.port != nil && c.listener.state == .ready }) else { return }
        let port = try #require(c.listener.port)

        var lab = c.lab
        lab.ipv4LiteralStrategy = .gaiSynthesis
        lab.keepalive = .allOff
        let put = await request(port, "PUT", "/greed/v1/config", body: Data(try GreedJSON.encode(lab)))
        #expect(put.status == 200)
        guard await waitUntil("lab adoption", { c.lab.ipv4LiteralStrategy == .gaiSynthesis }) else { return }
        #expect(rig.defaults.data(forKey: PhoneSettingsStore.labKey) == nil)

        // Security fields smuggled into the body are ignored, in either direction.
        c.updateSecurity { $0.lanAccess = .off }
        let sneaky = #"{"egressPolicy":"systemDefault","ipv4LiteralStrategy":"direct","verifyCellularOnReady":false,"keepalive":{"foregroundHold":false,"stayAwakeWhileCharging":false,"silentAudio":false,"location":false,"audioVariant":"silence"},"lanAccess":"open"}"#
        let second = await request(port, "PUT", "/greed/v1/config", body: Data(sneaky.utf8))
        #expect(second.status == 200)
        #expect(c.security.lanAccess == .off, "a config PUT can never switch Hotspot access on")

        c.updateSecurity { $0.lanAccess = .on }
        let off = sneaky.replacingOccurrences(of: #""lanAccess":"open""#, with: #""lanAccess":"off""#)
        #expect(off != sneaky)
        let third = await request(port, "PUT", "/greed/v1/config", body: Data(off.utf8))
        #expect(third.status == 200)
        #expect(c.security.lanAccess == .on, "a config PUT can never switch Hotspot access off")

        c.setLabMode(false)
        let denied = await request(port, "PUT", "/greed/v1/config", body: Data(try GreedJSON.encode(lab)))
        #expect(denied.status == 403)
        c.stop()
    }

    @Test func nonSmokeRunPersistsLabAndSecurityIncludingHotspotAccess() async throws {
        let rig = try await makeRig(smoke: false, labMode: false)
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let c = rig.controller
        c.updateLab { $0.keepalive = .allOff; $0.ipv4LiteralStrategy = .pref64 }
        c.updateSecurity { $0.lanAccess = .off }
        #expect(c.security.lanAccess == .off)
        let store = PhoneSettingsStore(defaults: rig.defaults)
        let loaded = store.load(isSimulator: true)
        #expect(loaded.lab.ipv4LiteralStrategy == .pref64)
        #expect(loaded.security.lanAccess == .off, "the switch stays where the user put it")
    }

    @Test func selftestOverTheAPIReturnsAReportAndFeedsTheExport() async throws {
        let rig = try await makeRig()
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let c = rig.controller
        c.launchApp()
        c.start()
        guard await waitUntil("listener", { c.listener.port != nil && c.listener.state == .ready }) else { return }
        let port = try #require(c.listener.port)

        let reply = await request(port, "POST", "/greed/v1/selftest")
        #expect(reply.status == 200)
        let report = try GreedJSON.decode(SelftestReport.self, from: reply.body)
        #expect(report.isSimulator)
        #expect(report.contexts.first?.result?.address == "198.51.100.7")
        #expect(c.lastSelftest == report)

        let export = await request(port, "GET", "/greed/v1/export")
        #expect(export.status == 200)
        #expect(String(decoding: export.body, as: UTF8.self).contains("198.51.100.7"))
        c.stop()
    }

    @Test func theAPIAsksForSpeedOnlyWhenTheQueryDoes() async throws {
        let rig = try await makeRig()
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let c = rig.controller
        c.launchApp()
        c.start()
        guard await waitUntil("listener", { c.listener.port != nil && c.listener.state == .ready }) else { return }
        let port = try #require(c.listener.port)

        let plain = await request(port, "POST", "/greed/v1/selftest")
        #expect(try GreedJSON.decode(SelftestReport.self, from: plain.body).speed == nil)

        let asked = await request(port, "POST", "/greed/v1/selftest?speed=1&speedBytes=1000000&speedSeconds=5")
        #expect(asked.status == 200)
        let report = try GreedJSON.decode(SelftestReport.self, from: asked.body)
        #expect(report.speed?.ok == true, "the rig's speed endpoint is a loopback origin")
        c.stop()
    }

    @Test func aSpeedRequestWaitsForARunningNoSpeedSelftestThenRunsItsOwn() async throws {
        let rig = try await makeRig()
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let c = rig.controller
        async let first = c.runSelftest()
        await Task.yield()
        async let second = c.runSelftest(options: SelftestOptions(includeSpeed: true, speedBytes: 1_000_000, speedSeconds: 5))
        let (a, b) = await (first, second)
        #expect(a.speed == nil)
        #expect(b.speed != nil)
        #expect(c.lastSelftest?.speed != nil)
        #expect(!c.isRunningSelftest)
    }

    @Test func restartAfterStopWorksAndWipeResetsIdentity() async throws {
        let rig = try await makeRig()
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let c = rig.controller
        c.launchApp()
        for _ in 0..<2 {
            c.start()
            guard await waitUntil("listener", { c.isRunning && c.listener.state == .ready }) else { return }
            c.stop()
            guard await waitUntil("idle", { c.listener.state == .idle && !c.isRunning }) else { return }
        }
        let before = c.instanceID
        c.updateSecurity { $0.lanAccess = .off }
        c.wipeData()
        #expect(c.instanceID != before)
        #expect(c.lab == .simulatorDefault)
        #expect(c.security.lanAccess == .on, "a wipe brings the switch back to on")
    }

    @Test func aHotspotSampleThatFinishesAfterStopDoesNotComeBack() async throws {
        let rig = try await makeRig()
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let c = rig.controller
        c.hotspotSampler = {
            try? await Task.sleep(for: .milliseconds(800))
            return true
        }
        c.start()
        guard await waitUntil("running", { c.isRunning }) else { return }
        // The first sample is under way (the heartbeat samples on its first beat) when the app is stopped.
        try await Task.sleep(for: .milliseconds(300))
        c.stop()
        try await Task.sleep(for: .milliseconds(1200))
        #expect(!c.hotspotActive, "a sample that was in flight at stop must not put a stale hotspot back")
    }

    @Test func stopClearsSampledStateAndLeavesHotspotAccessWhereItWas() async throws {
        let rig = try await makeRig()
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let c = rig.controller
        c.start()
        guard await waitUntil("running", { c.isRunning }) else { return }
        c.updateSecurity { $0.lanAccess = .off }
        #expect(c.security.lanAccess == .off)
        c.stop()
        #expect(c.security.lanAccess == .off)
        #expect(!c.hotspotActive)
        #expect(c.cellular == .unknown)
        guard await waitUntil("idle", { c.listener.state == .idle }) else { return }

        // A second start comes up with the switch still off.
        c.start()
        // `listener` can still hold the first run's last event for a moment: stop() sets it to idle at once, and the
        // engine's own events from before the stop are delivered after that. A port read too early is then the old,
        // closed one, so ask until the new listener answers.
        var answer: (status: Int, body: Data)?
        // Counted in looks, for the same reason as `waitUntil`.
        var looks = 0
        while answer == nil, looks < 400 {
            looks += 1
            if c.isRunning, c.listener.state == .ready, let port = c.listener.port {
                let reply = await request(port, "GET", "/greed/v1/status")
                if reply.status == 200 { answer = reply }
            }
            if answer == nil { try? await Task.sleep(for: .milliseconds(50)) }
        }
        let status = try #require(answer, "the second start never answered")
        #expect(try GreedJSON.decode(StatusResponse.self, from: status.body).lanAccess == .off)
        c.stop()
    }

    @Test func hotspotAccessChosenWhileStoppedIsServedFromTheFirstStart() async throws {
        let rig = try await makeRig()
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let c = rig.controller
        c.updateSecurity { $0.lanAccess = .off }
        c.start()
        #expect(c.security.lanAccess == .off)
        guard await waitUntil("listener", { c.isRunning && c.listener.state == .ready && c.listener.port != nil }) else { return }
        let port = try #require(c.listener.port)
        let reply = await request(port, "GET", "/greed/v1/status")
        #expect(reply.status == 200)
        #expect(try GreedJSON.decode(StatusResponse.self, from: reply.body).lanAccess == .off)
        c.stop()
    }

    @Test func smokeRunsWriteNoExitMarkerAndClearAStaleOne() async throws {
        let rig = try await makeRig(smoke: true)
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let store = ExitMarkerStore(defaults: rig.defaults)
        store.write(ExitMarker(phase: .active, serving: true, cleanTermination: false))
        let c = rig.controller
        c.launchApp()
        #expect(store.read() == nil, "a marker left by an earlier smoke build is cleared")
        c.scenePhaseChanged(.active)
        c.start()
        guard await waitUntil("running", { c.isRunning }) else { return }
        c.scenePhaseChanged(.background)
        #expect(store.read() == nil, "a smoke run must not leave serving:true behind for the next real launch")
        c.stop()
    }

    @Test func returningToTheForegroundIsJournalledEvenThroughInactive() async throws {
        let rig = try await makeRig()
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let c = rig.controller
        c.launchApp()
        c.scenePhaseChanged(.active)
        c.start()
        guard await waitUntil("running", { c.isRunning }) else { return }
        c.scenePhaseChanged(.background)
        c.scenePhaseChanged(.inactive)
        c.scenePhaseChanged(.active)
        #expect(c.journal.entries.contains { $0.kind == "resume" })
        c.stop()
    }

    @Test func journalWritesTheExitMarkerAndClassifiesTheNextLaunch() async throws {
        let rig = try await makeRig(smoke: false, labMode: false)
        defer { rig.origin.stop(); rig.defaults.removePersistentDomain(forName: rig.defaultsName) }
        let c = rig.controller
        c.launchApp()
        #expect(c.journal.previousExit == .firstLaunch)
        c.scenePhaseChanged(.active)
        c.scenePhaseChanged(.background)
        let marker = ExitMarkerStore(defaults: rig.defaults).read()
        #expect(marker == ExitMarker(phase: .background, serving: false))
        #expect(ExitMarker.classify(marker) == .terminatedInBackground)
        #expect(c.journal.entries.contains { $0.kind == "scene" && $0.detail == "background" })
    }
}

}

/// A bare-bones HTTP/1.1 client over `NWConnection`, enough to read one `Connection: close` response.
enum RawHTTP {
    static func request(port: UInt16, method: String, path: String, body: Data) async -> (status: Int, body: Data) {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let queue = DispatchQueue(label: "app.greed.test.rawhttp")
        var head = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Greed: 1\r\nConnection: close\r\n"
        if !body.isEmpty { head += "Content-Length: \(body.count)\r\nContent-Type: application/json\r\n" }
        head += "\r\n"
        let payload = Data(head.utf8) + body
        let received = Mutex(Data())

        return await withCheckedContinuation { (continuation: CheckedContinuation<(status: Int, body: Data), Never>) in
            let finished = Mutex(false)
            let finish: @Sendable () -> Void = {
                guard finished.withLock({ done in
                    if done { return false }
                    done = true
                    return true
                }) else { return }
                connection.cancel()
                let data = received.withLock { $0 }
                continuation.resume(returning: parse(data))
            }
            @Sendable func readMore() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    if let data { received.withLock { $0.append(data) } }
                    if isComplete || error != nil { finish() } else { readMore() }
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: payload, completion: .contentProcessed { _ in })
                    readMore()
                case .failed, .cancelled:
                    finish()
                default: break
                }
            }
            connection.start(queue: queue)
            // A hosted simulator can stall for twenty seconds at a time, so the limit is well beyond any real answer.
            queue.asyncAfter(deadline: .now() + 60) { finish() }
        }
    }

    static func parse(_ data: Data) -> (status: Int, body: Data) {
        let separator = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: separator) else { return (0, Data()) }
        let head = String(decoding: data[..<range.lowerBound], as: UTF8.self)
        let status = head.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
        return (status, data[range.upperBound...])
    }
}

@Suite("Smoke launches")
struct SmokeDefaultsTests {
    @Test func aSmokeLaunchDoesNotShareTheRealAppsDefaults() {
        let real = PhoneEnvironment.live(arguments: [])
        let smoke = PhoneEnvironment.live(arguments: ["-greed.smoke", "YES"])
        defer { smoke.defaults.removePersistentDomain(forName: "app.greed.smoke") }
        let before = ExitMarkerStore(defaults: real.defaults).read()
        ExitMarkerStore(defaults: smoke.defaults).write(ExitMarker(phase: .active, serving: true, cleanTermination: false))
        ExitMarkerStore(defaults: smoke.defaults).clear()
        #expect(ExitMarkerStore(defaults: real.defaults).read() == before, "a smoke launch clears its own marker, never the real one")
        #expect(smoke.defaults !== real.defaults)
    }
}
#endif
