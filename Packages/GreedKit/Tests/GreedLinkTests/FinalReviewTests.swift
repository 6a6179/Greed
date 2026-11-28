import Darwin
import Foundation
import GreedProtocol
import GreedTestSupport
import Network
import Synchronization
import Testing

@testable import GreedLink

private func canConnect(_ port: UInt16) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
}

func sampleStatus(instanceID: String, port: UInt16 = 1) -> StatusResponse {
    StatusResponse(
        apiVersion: Wire.apiVersion, appVersion: "1", gitSHA: "x", instanceID: instanceID, isSimulator: false, uptimeSeconds: 1, appState: .active,
        listener: ListenerStatus(state: .ready, bindStrategy: .loopbackOnly, restarts: 0, port: port),
        sessions: SessionCounts(active: 0, total: 0, refused: 0), bytesUp: 0, bytesDown: 0, keepalive: KeepaliveStatus(),
        lastSuspensionGapSeconds: nil, suspensionCount: 0, egressPolicy: .cellularRequired,
        cellular: CellularStatus(status: .satisfied, supportsIPv4: true, supportsIPv6: true), hotspotActive: false, labMode: false,
        lanAccess: .on, bundleID: "b", signingExpiry: nil, backgroundModes: [])
}

private struct OneSource: CandidateSource {
    var list: [LinkCandidate]
    func candidates() async -> [LinkCandidate] { list }
}

/// Regressions for the third review pass over the Mac link.
extension LinkTests {
    @Suite struct FinalReviewFixes {
        @Test func aRebindComesBackOnTheSamePortEveryTime() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await waitUntil { await supervisor.current().state == .ready })
            let before = try #require(await supervisor.current().forwarder.port)
            for round in 1...12 {
                supervisor.forwarder.deliverListenerStateForTesting(.failed(.posix(.ECONNABORTED)))
                #expect(await waitUntil { await supervisor.current().forwarder.phase == .listening && supervisor.forwarder.snapshot().phase == .listening })
                #expect(await supervisor.current().forwarder.port == before, "round \(round): the helper's proxy settings point at this port")
            }
        }

        @Test func aRebindThatLeftNoListenerIsTriedAgain() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            try await supervisor.start()
            defer { Task { await supervisor.stop() } }
            #expect(await waitUntil { await supervisor.current().state == .ready })
            let before = try #require(await supervisor.current().forwarder.port)
            // What a failed rebind leaves behind: started, but no listener and phase idle.
            supervisor.forwarder.stop()
            #expect(supervisor.forwarder.snapshot().phase == .idle)
            #expect(await waitUntil { supervisor.forwarder.snapshot().phase == .listening })
            #expect(supervisor.forwarder.snapshot().port == before)
        }

        @Test func aWaitingListenerGetsAGracePeriodBeforeItCountsAsFailed() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer())
            forwarder.waitGrace = 0.4
            _ = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            forwarder.deliverListenerStateForTesting(.waiting(.posix(.ENETDOWN)))
            #expect(forwarder.snapshot().phase == .listening, "a network flap must not tear the listener down")
            forwarder.deliverListenerStateForTesting(.ready)
            try await Task.sleep(for: .milliseconds(700))
            #expect(forwarder.snapshot().phase == .listening, "it recovered inside the grace period")
            forwarder.deliverListenerStateForTesting(.waiting(.posix(.ENETDOWN)))
            try await Task.sleep(for: .milliseconds(700))
            #expect(forwarder.snapshot().phase == .failed, "still waiting after the grace period")
        }

        @Test func twoConcurrentStartsAgreeOnThePortAndStopClosesIt() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let supervisor = LinkSupervisor(configuration: rig.supervisorConfiguration())
            async let first = supervisor.start()
            async let second = supervisor.start()
            let (a, b) = try await (first, second)
            #expect(a == b)
            await supervisor.stop()
            try await Task.sleep(for: .milliseconds(700))
            #expect(!canConnect(a), "the listener must be gone after stop()")
        }

        @Test func aSecondConcurrentForwarderStartIsRefused() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let forwarder = LinkForwarder(dialer: rig.dialer())
            defer { forwarder.stop() }
            async let first: Result<UInt16, any Error> = {
                do { return .success(try await forwarder.start(preferredPort: 0)) } catch { return .failure(error) }
            }()
            async let second: Result<UInt16, any Error> = {
                do { return .success(try await forwarder.start(preferredPort: 0)) } catch { return .failure(error) }
            }()
            var started = 0
            var refused = 0
            for result in await [first, second] {
                switch result {
                case .success: started += 1
                case .failure(let error): if case LinkForwarder.StartError.alreadyStarted = error { refused += 1 }
                }
            }
            #expect(started == 1 && refused == 1)
        }

        @Test func aWaitCancelledBeforeItStartsReturnsAtOnce() async throws {
            let wakeup = Wakeup()
            let started = ContinuousClock.now
            let task = Task {
                try? await Task.sleep(for: .seconds(5))  // returns at once once cancelled, with the task still cancelled
                await wakeup.wait(timeout: 3)
            }
            try await Task.sleep(for: .milliseconds(100))
            task.cancel()
            await task.value
            #expect(started.duration(to: .now) < .seconds(1), "the wait must not sleep out its timeout")
        }

        @Test func aFailingAddressRefreshIsNotRetriedEveryCycle() {
            var options = LanOptions()
            options.enabled = true
            let lan = LanState(options: options)
            let status = sampleStatus(instanceID: "phone-b")
            #expect(lan.needsRefresh(now: 100, status: status))
            lan.noteRefreshAttempt(now: 100)  // the survey failed, so the phone's addresses are still not known
            #expect(!lan.needsRefresh(now: 105, status: status))
            #expect(lan.needsRefresh(now: 111, status: status))
        }

        @Test func theLanPortIsTheOptionThenWhatThePhoneReportedThenTheDefault() {
            var options = LanOptions()
            let lan = LanState(options: options)
            #expect(lan.port == Wire.phoneProxyPort)
            lan.noteUsbStatus(sampleStatus(instanceID: "a", port: 5555))
            #expect(lan.port == 5555)
            options.port = 6666
            #expect(LanState(options: options).port == 6666)
            // A status that names no port leaves the last one alone.
            var unnamed = sampleStatus(instanceID: "a")
            unnamed.listener.port = nil
            lan.noteUsbStatus(unnamed)
            #expect(lan.port == 5555)
        }

        @Test func lanCandidatesUseThePortThePhoneReportedUnlessTheEntryIsManual() async throws {
            var options = LanOptions()
            options.connectTimeout = 0.2
            options.resolver = NoInterfaces()
            let routerLike = LinkCandidate(host: "10.0.0.9", interface: "en0", origin: .usbLearned)
            let manual = LinkCandidate(host: "10.0.0.10", interface: "en0", origin: .manual, port: 7777)
            options.discovery = { _, _ in LanDiscovery(sources: [OneSource(list: [routerLike, manual])], table: StaticTable(list: [])) }
            let result = await LanCycle.run(LanCycleInput(phoneAddresses: [], port: 5555, active: nil, options: options))
            #expect(result.candidates.map(\.port) == [5555, 7777])
        }
    }
}
