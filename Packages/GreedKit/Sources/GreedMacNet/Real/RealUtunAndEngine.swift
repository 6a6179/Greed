#if os(macOS)
import Darwin
import Dispatch
import Foundation
import GreedMacShims

public struct RealUtunOpener: UtunOpening {
    public init() {}

    public func open() throws -> UtunDevice {
        var name = [CChar](repeating: 0, count: 32)
        let fd = greed_utun_open(&name, name.count)
        guard fd >= 0 else {
            let code = errno
            throw BackendError("could not create a utun device: \(String(cString: strerror(code))) (errno \(code))")
        }
        return UtunDevice(fd: fd, name: String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }

    public func close(_ device: UtunDevice) {
        Darwin.close(device.fd)
    }
}

/// Root runs this binary, so it must be where only root can change it.
public enum ExecutableTrust {
    public static func check(_ path: String, owner: uid_t = 0) throws {
        func problem(_ why: String) -> BackendError { BackendError("refusing to run \(path): \(why)") }
        var info = stat()
        guard lstat(path, &info) == 0 else { throw problem("it is missing") }
        guard info.st_mode & S_IFMT == S_IFREG else { throw problem("it is not a regular file (symlinks are refused)") }
        guard info.st_uid == owner else { throw problem("it is not owned by uid \(owner)") }
        guard info.st_mode & (S_IWGRP | S_IWOTH) == 0 else { throw problem("it is writable by group or others") }
        guard info.st_mode & S_IXUSR != 0 else { throw problem("it is not executable") }

        var parent = stat()
        let directory = (path as NSString).deletingLastPathComponent
        guard stat(directory, &parent) == 0, parent.st_uid == owner, parent.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
            throw problem("its directory is not owned by uid \(owner) or is writable by others")
        }
    }
}

public final class RealEngineProcess: EngineProcess, @unchecked Sendable {
    public let pid: Int32
    private let state: Guarded<(stdinFD: Int32, exited: Bool)>
    private let exitGroup = DispatchGroup()

    init(pid: Int32, stdinFD: Int32, onExit: @escaping @Sendable (Int32) -> Void) {
        self.pid = pid
        state = Guarded((stdinFD, false))
        exitGroup.enter()
        let group = exitGroup
        let state = self.state
        // One thread reaps the child. WNOWAIT waits for the exit without reaping it, so `exited` is set while the
        // zombie still holds the pid: terminate() can never signal a pid that has been recycled.
        DispatchQueue.global(qos: .utility).async {
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) < 0 && errno == EINTR {}
            state.with { $0.exited = true }
            var raw: Int32 = 0
            while waitpid(pid, &raw, 0) < 0 && errno == EINTR {}
            let status: Int32 = (raw & 0x7f) == 0 ? (raw >> 8) & 0xff : 128 + (raw & 0x7f)
            group.leave()
            onExit(status)
        }
    }

    public func writeConfig(_ yaml: Data) throws {
        let fd = state.with { $0.stdinFD }
        guard fd >= 0 else { throw BackendError("engine stdin is closed") }
        var offset = 0
        try yaml.withUnsafeBytes { raw in
            while offset < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw BackendError("could not write the engine config: errno \(errno)")
                }
                offset += n
            }
        }
    }

    private func closeStdin() {
        let fd = state.with { s -> Int32 in
            let fd = s.stdinFD
            s.stdinFD = -1
            return fd
        }
        if fd >= 0 { close(fd) }
    }

    /// Sends `signal` unless the child has already exited. Held under the lock that the reaper takes to mark the exit.
    private func signalIfRunning(_ signal: Int32) {
        state.with { s in
            if !s.exited { kill(pid, signal) }
        }
    }

    public func terminate() {
        // EOF on stdin already tells greed-tun to stop; the signals are for an engine that is stuck.
        closeStdin()
        signalIfRunning(SIGTERM)
        if exitGroup.wait(timeout: .now() + 2) == .timedOut {
            signalIfRunning(SIGKILL)
            _ = exitGroup.wait(timeout: .now() + 2)
        }
    }

    deinit { closeStdin() }
}

public struct RealEngineSpawner: EngineSpawning {
    private let requiredOwner: uid_t

    public init(requiredOwner: uid_t = 0) { self.requiredOwner = requiredOwner }

    public func spawn(executable: String, utun: UtunDevice, onExit: @escaping @Sendable (Int32) -> Void) throws -> any EngineProcess {
        try ExecutableTrust.check(executable, owner: requiredOwner)
        var pid: pid_t = 0
        var stdinFD: Int32 = -1
        let rc = greed_spawn_with_fd3(executable, utun.fd, &pid, &stdinFD)
        guard rc == 0 else { throw BackendError("could not start the engine: \(String(cString: strerror(rc))) (errno \(rc))") }
        return RealEngineProcess(pid: pid, stdinFD: stdinFD, onExit: onExit)
    }
}
#endif
