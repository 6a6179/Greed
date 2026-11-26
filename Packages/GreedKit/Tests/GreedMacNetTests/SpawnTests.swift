import Darwin
import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

extension MacNetTests {
    /// The real posix_spawn shim and the real engine process wrapper, with a socketpair standing in for the utun (a real
    /// one needs root) and small shell scripts standing in for greed-tun.
    @Suite struct SpawnTests {
        struct Rig {
            let dir: String
            let spawner = RealEngineSpawner(requiredOwner: getuid())

            init() throws {
                dir = try makeTempDirectory()
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir)
            }

            func script(_ name: String, _ body: String) throws -> String {
                let path = dir + "/" + name
                FileManager.default.createFile(atPath: path, contents: Data("#!/bin/sh\n\(body)\n".utf8), attributes: [.posixPermissions: 0o755])
                return path
            }

            func cleanup() { try? FileManager.default.removeItem(atPath: dir) }
        }

        func socketPair() throws -> (a: Int32, b: Int32) {
            var fds: [Int32] = [0, 0]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw TestFailure("socketpair") }
            return (fds[0], fds[1])
        }

        func readAll(_ fd: Int32, timeout: Double = 5) -> String {
            var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var out = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n <= 0 { break }
                out.append(contentsOf: buffer[0..<n])
            }
            return String(decoding: out, as: UTF8.self)
        }

        @Test func theChildGetsFd3AndAStdinPipeAndNothingElse() throws {
            let rig = try Rig()
            defer { rig.cleanup() }
            // Reads the config line from stdin, reports on fd 3, and lists the descriptors it holds.
            let path = try rig.script("engine", """
                read line
                echo "stdin:$line" >&3
                for f in /dev/fd/*; do echo "fd:${f##*/}" >&3; done
                exit 7
                """)
            let (mine, theirs) = try socketPair()
            defer { close(mine) }
            // A descriptor that must not leak into the child.
            var leak: [Int32] = [0, 0]
            #expect(pipe(&leak) == 0)
            defer { close(leak[0]); close(leak[1]) }

            let status = Guarded<Int32?>(nil)
            let process = try rig.spawner.spawn(executable: path, utun: UtunDevice(fd: theirs, name: "utun-test")) { s in status.with { $0 = s } }
            close(theirs)
            try process.writeConfig(Data("hello-config\n".utf8))

            let report = readAll(mine)
            #expect(report.contains("stdin:hello-config"))
            let fds = report.split(separator: "\n").compactMap { $0.hasPrefix("fd:") ? Int($0.dropFirst(3)) : nil }
            #expect(fds.contains(0) && fds.contains(3))
            #expect(!fds.contains(Int(leak[0])) && !fds.contains(Int(leak[1])), "no other descriptor is inherited: \(fds)")
            // 255 is the shell's handle on its own script and 4 its directory handle for the glob.
            #expect(Set(fds).isSubset(of: [0, 1, 2, 3, 4, 255]), "only the mapped descriptors exist: \(fds)")
            #expect(waitUntil { status.with { $0 } == 7 })
            #expect(process.pid > 0)
        }

        @Test func theHelpersCopyOfTheUtunStaysOpenForItToClose() throws {
            let rig = try Rig()
            defer { rig.cleanup() }
            let path = try rig.script("engine", "cat >/dev/null")
            let (mine, theirs) = try socketPair()
            defer { close(mine) }
            let process = try rig.spawner.spawn(executable: path, utun: UtunDevice(fd: theirs, name: "t")) { _ in }
            defer { process.terminate() }
            #expect(fcntl(theirs, F_GETFD) >= 0, "the spawn did not close the caller's descriptor")
            close(theirs)
        }

        @Test func closingStdinStopsAnEngineThatReadsIt() throws {
            let rig = try Rig()
            defer { rig.cleanup() }
            let path = try rig.script("engine", "cat >/dev/null")
            let (mine, theirs) = try socketPair()
            defer { close(mine) }
            let status = Guarded<Int32?>(nil)
            let process = try rig.spawner.spawn(executable: path, utun: UtunDevice(fd: theirs, name: "t")) { s in status.with { $0 = s } }
            close(theirs)
            let started = Date()
            process.terminate()
            #expect(status.with { $0 } != nil || waitUntil { status.with { $0 } != nil })
            #expect(Date().timeIntervalSince(started) < 2, "EOF or SIGTERM ended it well before the SIGKILL fallback")
        }

        @Test func childrenGetDefaultSignalDispositionsEvenWhenTheHelperIgnoresSIGTERM() throws {
            let rig = try Rig()
            defer { rig.cleanup() }
            let path = try rig.script("engine", "exec /bin/sleep 60")
            let (mine, theirs) = try socketPair()
            defer { close(mine) }
            // The daemon ignores SIGTERM (a dispatch source handles it); an ignored signal would survive exec.
            let previous = signal(SIGTERM, SIG_IGN)
            defer { signal(SIGTERM, previous) }
            let status = Guarded<Int32?>(nil)
            let process = try rig.spawner.spawn(executable: path, utun: UtunDevice(fd: theirs, name: "t")) { s in status.with { $0 = s } }
            close(theirs)
            Thread.sleep(forTimeInterval: 0.2)
            let started = Date()
            process.terminate()
            #expect(waitUntil { status.with { $0 } != nil })
            #expect(Date().timeIntervalSince(started) < 1.5, "SIGTERM worked, so the SIGKILL fallback was not needed")
            #expect(status.with { $0 } == 128 + SIGTERM)
        }

        @Test func aStuckEngineIsKilledAfterTwoSeconds() throws {
            let rig = try Rig()
            defer { rig.cleanup() }
            // The script says "ready" on fd 3 once the trap is installed. Without that, a loaded machine can deliver
            // SIGTERM before the shell reaches the trap, and the engine dies at once instead of being stuck.
            // It gives up by itself after a minute and closes its output: if the test process dies first, nothing is
            // left to kill it, and an immortal child holding the run's stdout would hang whatever reads that pipe.
            let path = try rig.script("engine", "trap '' TERM\nexec >/dev/null 2>&1\necho ready >&3\nn=0\nwhile [ $n -lt 60 ]; do sleep 1; n=$((n+1)); done")
            let (mine, theirs) = try socketPair()
            defer { close(mine) }
            let status = Guarded<Int32?>(nil)
            let process = try rig.spawner.spawn(executable: path, utun: UtunDevice(fd: theirs, name: "t")) { s in status.with { $0 = s } }
            close(theirs)
            var tv = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(mine, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var ready = [UInt8](repeating: 0, count: 16)
            try #require(read(mine, &ready, ready.count) > 0, "the script never installed its trap")
            let started = Date()
            process.terminate()
            let took = Date().timeIntervalSince(started)
            #expect(took >= 1.9 && took < 5, "took \(took)")
            #expect(waitUntil { status.with { $0 } != nil })
            #expect(status.with { $0 } == 128 + SIGKILL)
        }

        @Test func terminateAfterTheEngineAlreadyExitedIsHarmless() throws {
            let rig = try Rig()
            defer { rig.cleanup() }
            let path = try rig.script("engine", "exit 3")
            let (mine, theirs) = try socketPair()
            defer { close(mine) }
            let status = Guarded<Int32?>(nil)
            let process = try rig.spawner.spawn(executable: path, utun: UtunDevice(fd: theirs, name: "t")) { s in status.with { $0 = s } }
            close(theirs)
            #expect(waitUntil { status.with { $0 } == 3 })
            process.terminate()
            process.terminate()
        }

        @Test func theExitCallbackFiresOnceWithTheStatus() throws {
            let rig = try Rig()
            defer { rig.cleanup() }
            let path = try rig.script("engine", "exit 70")
            let (mine, theirs) = try socketPair()
            defer { close(mine) }
            let calls = Guarded<[Int32]>([])
            _ = try rig.spawner.spawn(executable: path, utun: UtunDevice(fd: theirs, name: "t")) { s in calls.with { $0.append(s) } }
            close(theirs)
            #expect(waitUntil { !calls.with { $0 }.isEmpty })
            Thread.sleep(forTimeInterval: 0.2)
            #expect(calls.with { $0 } == [70])
        }

        @Test func spawnRefusesWhatRootMustNotRun() throws {
            let rig = try Rig()
            defer { rig.cleanup() }
            let path = try rig.script("engine", "exit 0")
            let (mine, theirs) = try socketPair()
            defer { close(mine); close(theirs) }
            let wrongOwner = RealEngineSpawner(requiredOwner: getuid() &+ 1)
            #expect(throws: BackendError.self) { try wrongOwner.spawn(executable: path, utun: UtunDevice(fd: theirs, name: "t")) { _ in } }
            try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: path)
            #expect(throws: BackendError.self) { try rig.spawner.spawn(executable: path, utun: UtunDevice(fd: theirs, name: "t")) { _ in } }
            #expect(throws: BackendError.self) { try rig.spawner.spawn(executable: rig.dir + "/missing", utun: UtunDevice(fd: theirs, name: "t")) { _ in } }
        }

        @Test func aMissingExecutableFailsCleanlyWithoutLeakingDescriptors() throws {
            let rig = try Rig()
            defer { rig.cleanup() }
            let (mine, theirs) = try socketPair()
            defer { close(mine); close(theirs) }
            func openCount() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
            let before = openCount()
            for _ in 0..<20 {
                _ = try? rig.spawner.spawn(executable: rig.dir + "/missing", utun: UtunDevice(fd: theirs, name: "t")) { _ in }
            }
            #expect(openCount() <= before + 1)
        }

        @Test func aClosedUtunDescriptorIsAnError() throws {
            let rig = try Rig()
            defer { rig.cleanup() }
            let path = try rig.script("engine", "exit 0")
            #expect(throws: BackendError.self) { try rig.spawner.spawn(executable: path, utun: UtunDevice(fd: -1, name: "t")) { _ in } }
        }
    }
}
