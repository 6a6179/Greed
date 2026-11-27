import Foundation
import GreedProtocol
import GreedTestSupport
import Testing

@testable import GreedLink

private func status(
    api: Int = Wire.apiVersion, cellular: CellularPathStatus = .satisfied, policy: EgressPolicy = .cellularRequired,
    hotspot: Bool = false, simulator: Bool = false
) -> StatusResponse {
    StatusResponse(
        apiVersion: api, appVersion: "1", gitSHA: "x", instanceID: "i", isSimulator: simulator, uptimeSeconds: 1, appState: .active,
        listener: ListenerStatus(state: .ready, bindStrategy: .loopbackOnly, restarts: 0, port: 1),
        sessions: SessionCounts(active: 0, total: 0, refused: 0), bytesUp: 0, bytesDown: 0, keepalive: KeepaliveStatus(),
        lastSuspensionGapSeconds: nil, suspensionCount: 0, egressPolicy: policy,
        cellular: CellularStatus(status: cellular, supportsIPv4: true, supportsIPv6: true), hotspotActive: hotspot, labMode: false,
        lanAccess: .off, bundleID: "b", signingExpiry: nil, backgroundModes: []
    )
}

extension LinkTests {
    @Suite struct PhoneStateTests {
        @Test func statusMapsToStates() {
            #expect(ProbeOutcome.status(status()).state == .ready)
            #expect(ProbeOutcome.status(status(hotspot: true)).state == .hotspotActive)
            #expect(ProbeOutcome.status(status(cellular: .unsatisfied)).state == .noCellular)
            #expect(ProbeOutcome.status(status(api: 2)).state == .apiMismatch)
            // Unsatisfied cellular does not matter when the phone is not using cellular at all.
            #expect(ProbeOutcome.status(status(cellular: .unsatisfied, policy: .systemDefault, simulator: true)).state == .ready)
            // No cellular beats a hotspot warning: it is the one that stops traffic.
            #expect(ProbeOutcome.status(status(cellular: .unsatisfied, hotspot: true)).state == .noCellular)
        }

        @Test func hotspotStillCountsAsServing() {
            #expect(PhoneState.hotspotActive.phoneIsServing)
            #expect(PhoneState.ready.phoneIsServing)
            #expect(PhoneState.noCellular.phoneIsServing)
            for state in [PhoneState.noDevice, .lockedOrUntrusted, .appNotListening, .phoneSuspended, .offNetwork, .apiMismatch] {
                #expect(!state.phoneIsServing)
            }
        }

        @Test func oneSuccessRecoversTwoFailuresDegrade() {
            var tracker = HealthTracker()
            #expect(tracker.state == .checking)
            tracker.record(.status(status()))
            #expect(tracker.state == .ready)

            let first = tracker.record(.refused)
            #expect(first == false)
            #expect(tracker.state == .ready)
            let second = tracker.record(.refused)
            #expect(second == true)
            #expect(tracker.state == .appNotListening)
            #expect(tracker.status == nil)

            // A different failure class takes over the label once the threshold is crossed.
            tracker.record(.silent)
            #expect(tracker.state == .phoneSuspended)

            tracker.record(.status(status()))
            #expect(tracker.state == .ready)
            #expect(tracker.consecutiveFailures == 0)
        }

        @Test func offNetworkIsAFailureWithTheSameHysteresis() {
            #expect(!ProbeOutcome.offNetwork("x").isSuccess)
            #expect(ProbeOutcome.offNetwork("x").state == .offNetwork)
            #expect(ProbeOutcome.offNetwork("x").detail == "x")
            #expect(!PhoneState.offNetwork.isReachable)
            var tracker = HealthTracker(failureThreshold: 3)
            tracker.record(.status(status()))
            tracker.record(.offNetwork("x"))
            tracker.record(.offNetwork("x"))
            #expect(tracker.state == .ready)
            #expect(tracker.consecutiveFailures == 2)
            tracker.record(.offNetwork("x"))
            #expect(tracker.state == .offNetwork)
            #expect(tracker.detail == "x")
            tracker.record(.status(status()))
            #expect(tracker.state == .ready)
        }

        @Test func theLatestMissOnceOverThresholdIsTheLabel() {
            var tracker = HealthTracker(failureThreshold: 2)
            tracker.record(.status(status()))
            tracker.record(.failed("a"))
            #expect(tracker.state == .ready)
            tracker.record(.offNetwork("b"))
            #expect(tracker.state == .offNetwork)
            tracker.record(.failed("c"))
            #expect(tracker.state == .phoneSuspended)
        }

        @Test func aSingleFailureIsAbsorbed() {
            var tracker = HealthTracker()
            tracker.record(.status(status()))
            tracker.record(.silent)
            tracker.record(.status(status()))
            tracker.record(.silent)
            #expect(tracker.state == .ready)
        }

        @Test func noDeviceIsImmediate() {
            var tracker = HealthTracker()
            tracker.record(.status(status()))
            let changed = tracker.record(.noDevice)
            #expect(changed)
            #expect(tracker.state == .noDevice)
            #expect(tracker.status == nil)
        }

        @Test func firstProbeStaysCheckingUntilTwoFailures() {
            var tracker = HealthTracker()
            tracker.record(.silent)
            #expect(tracker.state == .checking)
            tracker.record(.silent)
            #expect(tracker.state == .phoneSuspended)
        }

        @Test func mismatchCarriesAnExplanation() {
            var tracker = HealthTracker()
            tracker.record(.apiMismatch(version: 2))
            #expect(tracker.state == .apiMismatch)
            #expect(tracker.detail?.contains("2") == true)
        }

        @Test func errorsClassifyAsDocumented() {
            #expect(PhoneProbe.classify(UsbmuxError.connectionRefused) == .refused)
            #expect(PhoneProbe.classify(PhoneClientError.dial(.connectionRefused)) == .refused)
            #expect(PhoneProbe.classify(PhoneClientError.silent) == .silent)
            #expect(PhoneProbe.classify(PhoneClientError.closedWithoutResponse).state == .appNotListening)
            #expect(PhoneProbe.classify(UsbmuxError.badDevice).state == .lockedOrUntrusted)
            #expect(PhoneProbe.classify(UsbmuxError.badDevice).className == "muxError")
            #expect(ProbeOutcome.silent.className == "acceptedSilent")
        }
    }

    @Suite struct PhoneProbeLiveTests {
        @Test func healthyPhoneReportsReadyWithStatus() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let outcome = await PhoneProbe(dialer: rig.dialer()).probe()
            guard case .status(let s) = outcome else { Issue.record("expected status, got \(outcome)"); return }
            #expect(s.apiVersion == Wire.apiVersion)
            #expect(s.isSimulator)
            #expect(s.instanceID == rig.phone.instanceID)
            #expect(outcome.state == .ready)
        }

        @Test func hotspotAndNoCellularAreSurfaced() async throws {
            var options = FakePhone.Options()
            options.hotspotActive = true
            let hot = try await Rig.make(phone: options)
            defer { Task { await hot.stop() } }
            #expect(await PhoneProbe(dialer: hot.dialer()).probe().state == .hotspotActive)

            var noCell = FakePhone.Options()
            noCell.cellular = .unsatisfied
            let dark = try await Rig.make(phone: noCell)
            defer { Task { await dark.stop() } }
            let ok = await waitUntil {
                if case .status(let s) = await PhoneProbe(dialer: dark.dialer()).probe() { return s.cellular.status == .unsatisfied }
                return false
            }
            #expect(ok)
            #expect(await PhoneProbe(dialer: dark.dialer()).probe().state == .noCellular)
        }

        @Test func refusedMeansAppNotListening() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            rig.mux.unmapPort(phonePort: Wire.phoneProxyPort)
            let outcome = await PhoneProbe(dialer: rig.dialer()).probe()
            #expect(outcome == .refused)
            #expect(outcome.state == .appNotListening)
        }

        @Test func acceptedButSilentIsDetectedWithinItsDeadline() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            rig.mux.faults.acceptThenSilent = true
            let started = Date()
            let outcome = await PhoneProbe(dialer: rig.dialer(), silenceDeadline: 0.5).probe()
            let elapsed = Date().timeIntervalSince(started)
            #expect(outcome == .silent)
            #expect(outcome.state == .phoneSuspended)
            #expect(elapsed >= 0.45 && elapsed < 2.0, "took \(elapsed)s")
        }

        @Test func unknownDeviceIsLockedOrUntrusted() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let outcome = await PhoneProbe(dialer: rig.dialer(deviceID: 42)).probe()
            #expect(outcome.state == .lockedOrUntrusted)
        }

        @Test func apiVersionMismatchIsRecognisedEvenWhenTheBodyDoesNotDecode() async throws {
            let stub = try await StubServer(response: StubServer.http(json: #"{"apiVersion":2,"somethingNew":true}"#))
            defer { stub.stop() }
            let outcome = await PhoneProbe(dialer: .tcp(host: "127.0.0.1", port: stub.port)).probe()
            #expect(outcome == .apiMismatch(version: 2))
            #expect(outcome.state == .apiMismatch)
        }

        @Test func garbageIsAFailureNotACrash() async throws {
            let stub = try await StubServer(response: Array("not http at all\r\n\r\n".utf8))
            defer { stub.stop() }
            let outcome = await PhoneProbe(dialer: .tcp(host: "127.0.0.1", port: stub.port)).probe()
            guard case .failed = outcome else { Issue.record("expected failure, got \(outcome)"); return }
        }

        @Test func nothingListeningOnTCPIsRefused() async {
            // Bind and release a port to get one nobody listens on.
            let port = (try? await StubServer(response: [])).map { s -> UInt16 in s.stop(); return s.port } ?? 1
            try? await Task.sleep(for: .milliseconds(100))
            let outcome = await PhoneProbe(dialer: .tcp(host: "127.0.0.1", port: port)).probe()
            #expect(outcome == .refused)
        }
    }

    @Suite struct PhoneClientTests {
        @Test func typedCallsRoundTripThroughTheMux() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let client = PhoneClient(dialer: rig.dialer())

            let ping = try await client.ping()
            #expect(ping.ok && ping.apiVersion == Wire.apiVersion)
            _ = try await client.time()
            let config = try await client.config()
            #expect(config.labMode)
            #expect(config.lab.egressPolicy == .systemDefault)

            var lab = config.lab
            lab.ipv4LiteralStrategy = .pref64
            let updated = try await client.putConfig(lab)
            #expect(updated.lab.ipv4LiteralStrategy == .pref64)
            #expect(try await client.config().lab.ipv4LiteralStrategy == .pref64)

            try await client.mark("T-test phase one")
            #expect(rig.phone.provider.recordedMarks == ["T-test phase one"])
            _ = try await client.survey()
            #expect(String(decoding: try await client.selftest(), as: UTF8.self).contains("fake"))
            #expect(!(try await client.export()).isEmpty)
            #expect(try await client.pair().apiVersion == Wire.apiVersion)
        }

        @Test func theSpeedQueryIsSentOnlyWhenAsked() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let client = PhoneClient(dialer: rig.dialer())
            _ = try await client.selftest()
            _ = try await client.selftest(speed: SelftestRequest(speed: true, speedBytes: 4_000_000, speedSeconds: 7))
            #expect(rig.phone.provider.recordedSelftestRequests == [SelftestRequest(), SelftestRequest(speed: true, speedBytes: 4_000_000, speedSeconds: 7)])
        }

        @Test func aBareClientRequestCarriesNoQuery() {
            #expect(SelftestRequest(speed: false, speedBytes: 4_000_000).queryString == nil)
            #expect(SelftestRequest(speed: true).queryString == "speed=1&speedBytes=10000000&speedSeconds=12")
        }

        @Test func labModeOffRefusesConfigChanges() async throws {
            var options = FakePhone.Options()
            options.labMode = false
            let rig = try await Rig.make(phone: options)
            defer { Task { await rig.stop() } }
            let client = PhoneClient(dialer: rig.dialer())
            let config = try await client.config()
            do {
                _ = try await client.putConfig(config.lab)
                Issue.record("expected 403")
            } catch let PhoneClientError.http(status, _) {
                #expect(status == 403)
            }
        }

        @Test func requestsCarryTheControlHeaderAndAValidHost() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let client = PhoneClient(dialer: rig.dialer())
            // The router accepts this request, which it only does with X-Greed and a loopback Host.
            #expect(try await client.raw(method: "GET", path: "/greed/v1/ping").status == 200)
            // Adding an Origin header must be refused, proving the router really inspects what we send.
            let withOrigin = try await client.raw(method: "GET", path: "/greed/v1/ping", extraHeaders: [("Origin", "http://example.com")])
            #expect(withOrigin.status == 403)
            let unknown = try await client.raw(method: "GET", path: "/greed/v1/nope")
            #expect(unknown.status == 404)
        }

        @Test func failuresSurfaceAsTypedErrors() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            rig.mux.faults.acceptThenSilent = true
            var client = PhoneClient(dialer: rig.dialer())
            client.silenceDeadline = 0.4
            await #expect(throws: PhoneClientError.silent) { _ = try await client.ping() }

            rig.mux.faults.acceptThenSilent = false
            rig.mux.faults.connectResult = 3
            await #expect(throws: PhoneClientError.dial(.connectionRefused)) { _ = try await client.ping() }
        }
    }
}

@Suite("Phone speed reading")
struct PhoneSpeedReadingTests {
    private func reading(_ json: String) -> PhoneSpeedReading { PhoneSpeedReading(selftestBody: Array(json.utf8)) }

    @Test func aGoodSpeedObjectGivesMbit() {
        let r = reading(#"{"speed":{"ok":true,"bytes":10000000,"seconds":4,"bytesPerSecond":2500000,"interfaceName":"pdp_ip0"}}"#)
        #expect(r == .measured(mbps: 20, bytes: 10_000_000, seconds: 4, interface: "pdp_ip0", truncated: false))
        let cut = reading(#"{"speed":{"ok":true,"bytes":5000000,"seconds":12,"bytesPerSecond":500000,"truncated":true}}"#)
        #expect(cut == .measured(mbps: 4, bytes: 5_000_000, seconds: 12, interface: nil, truncated: true))
    }

    @Test func aFailedOrEmptyLegNeverBecomesANumber() {
        #expect(reading(#"{"speed":{"ok":false,"bytes":3000,"seconds":30,"bytesPerSecond":100,"error":"timeout"}}"#) == .failed("timeout"))
        #expect(reading(#"{"speed":{"ok":true,"bytes":0,"seconds":1,"bytesPerSecond":0}}"#) == .failed("no data"))
    }

    @Test func noSpeedObjectMeansAnOlderPhoneOrASkippedLeg() {
        #expect(reading(#"{"contexts":[],"notes":[]}"#) == .absent)
        #expect(reading(#"{"fake":true,"someMbps":50}"#) == .absent, "key names elsewhere in the body are not a speed")
        #expect(reading("not json") == .unreadable)
    }
}
