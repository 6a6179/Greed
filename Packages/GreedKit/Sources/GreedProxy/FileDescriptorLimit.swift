import Darwin

public enum FileDescriptorLimit {
    /// Raises the soft `RLIMIT_NOFILE` toward `desired` (capped by the hard limit) and returns the soft limit in force.
    /// Each relayed session holds two descriptors, so the default 256 on macOS would cap a test run far below the session cap.
    @discardableResult
    public static func raise(toward desired: UInt64) -> UInt64 {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 256 }
        var target = min(desired, UInt64(limit.rlim_max))
        while target > UInt64(limit.rlim_cur) {
            var attempt = rlimit(rlim_cur: rlim_t(target), rlim_max: limit.rlim_max)
            if setrlimit(RLIMIT_NOFILE, &attempt) == 0 { return target }
            // Some kernels refuse values above OPEN_MAX; step down rather than give up.
            target = target > 10_240 ? 10_240 : target / 2
        }
        getrlimit(RLIMIT_NOFILE, &limit)
        return UInt64(limit.rlim_cur)
    }
}
