import Darwin
import Dispatch
import dnssd
import Foundation
import GreedProtocol
import Synchronization

/// Looks up the AAAA answers for `ipv4only.arpa` on one interface, forced to IPv6.
public protocol NAT64PrefixSource: Sendable {
    /// `completion` is called once, on `queue`, with whatever AAAA answers arrived (empty on failure or timeout).
    func lookup(interfaceIndex: UInt32, queue: DispatchSerialQueue, completion: @escaping @Sendable ([GreedProtocol.IPv6Address]) -> Void)
}

/// RFC 7050 discovery through `DNSServiceGetAddrInfo` restricted to IPv6 and to the cellular interface index.
/// `getaddrinfo` cannot be scoped to an interface, which is why it is not the primary method.
public struct DNSServiceNAT64Source: NAT64PrefixSource {
    public var timeout: Double

    public init(timeout: Double = 3) { self.timeout = timeout }

    public func lookup(interfaceIndex: UInt32, queue: DispatchSerialQueue, completion: @escaping @Sendable ([GreedProtocol.IPv6Address]) -> Void) {
        let query = AddrInfoQuery(queue: queue, completion: completion)
        query.start(interfaceIndex: interfaceIndex, timeout: timeout)
    }
}

/// Owns one `DNSServiceRef`. Everything runs on the supplied queue, including the C callback, which is why this
/// class needs no locking and is not `Sendable`.
private final class AddrInfoQuery {
    private let queue: DispatchSerialQueue
    private var completion: (@Sendable ([IPv6Address]) -> Void)?
    private var service: DNSServiceRef?
    private var timer: (any DispatchSourceTimer)?
    private var answers: [IPv6Address] = []
    private var retainedSelf: Unmanaged<AddrInfoQuery>?

    init(queue: DispatchSerialQueue, completion: @escaping @Sendable ([GreedProtocol.IPv6Address]) -> Void) {
        self.queue = queue
        self.completion = completion
    }

    func start(interfaceIndex: UInt32, timeout: Double) {
        let context = Unmanaged.passRetained(self)
        retainedSelf = context
        var ref: DNSServiceRef?
        let flags = DNSServiceFlags(kDNSServiceFlagsTimeout)
        let err = DNSServiceGetAddrInfo(
            &ref, flags, interfaceIndex, DNSServiceProtocol(kDNSServiceProtocol_IPv6), NAT64Discovery.hostName,
            { _, flags, _, errorCode, _, address, _, context in
                guard let context else { return }
                let query = Unmanaged<AddrInfoQuery>.fromOpaque(context).takeUnretainedValue()
                query.received(flags: flags, error: errorCode, address: address)
            },
            context.toOpaque()
        )
        guard err == kDNSServiceErr_NoError, let ref else {
            finish()
            return
        }
        service = ref
        guard DNSServiceSetDispatchQueue(ref, queue) == kDNSServiceErr_NoError else {
            finish()
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { [self] in finish() }
        timer.resume()
        self.timer = timer
    }

    private func received(flags: DNSServiceFlags, error: DNSServiceErrorType, address: UnsafePointer<sockaddr>?) {
        guard completion != nil else { return }
        if error != kDNSServiceErr_NoError {
            finish()
            return
        }
        if flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0, let address, Int32(address.pointee.sa_family) == AF_INET6 {
            address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                let bytes = withUnsafeBytes(of: sin6.pointee.sin6_addr) { Array($0) }
                if let a = IPv6Address(bytes: bytes) { answers.append(a) }
            }
        }
        if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0, !answers.isEmpty { finish() }
    }

    private func finish() {
        guard let completion else { return }
        self.completion = nil
        timer?.cancel()
        timer = nil
        if let service {
            DNSServiceRefDeallocate(service)
            self.service = nil
        }
        retainedSelf?.release()
        retainedSelf = nil
        completion(answers)
    }
}

/// System-wide `getaddrinfo` synthesis for an IPv4 literal. It cannot be scoped to the cellular interface, so on a phone
/// with Wi-Fi up it describes the default network's DNS64, not necessarily the carrier's. Useful as a lab comparison.
public protocol AddressSynthesizer: Sendable {
    func synthesize(_ address: GreedProtocol.IPv4Address, queue: DispatchSerialQueue, completion: @escaping @Sendable ([GreedProtocol.IPv6Address]) -> Void)
}

public struct SystemAddressSynthesizer: AddressSynthesizer {
    public init() {}

    private static func ipv6(from sa: UnsafePointer<sockaddr>) -> GreedProtocol.IPv6Address? {
        sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
            GreedProtocol.IPv6Address(bytes: withUnsafeBytes(of: sin6.pointee.sin6_addr) { Array($0) })
        }
    }

    /// A v4-mapped answer is just the literal again; only a real synthesis helps.
    private static func isV4Mapped(_ a: GreedProtocol.IPv6Address) -> Bool {
        a.bytes[0..<10].allSatisfy { $0 == 0 } && a.bytes[10] == 0xff && a.bytes[11] == 0xff
    }

    public func synthesize(_ address: GreedProtocol.IPv4Address, queue: DispatchSerialQueue, completion: @escaping @Sendable ([GreedProtocol.IPv6Address]) -> Void) {
        let text = address.description
        DispatchQueue.global(qos: .userInitiated).async {
            var hints = addrinfo()
            hints.ai_family = AF_INET6
            hints.ai_socktype = SOCK_STREAM
            hints.ai_flags = AI_DEFAULT
            var result: UnsafeMutablePointer<addrinfo>?
            var out: [IPv6Address] = []
            if getaddrinfo(text, nil, &hints, &result) == 0 {
                var cursor = result
                while let info = cursor {
                    if info.pointee.ai_family == AF_INET6, let sa = info.pointee.ai_addr,
                       let a = Self.ipv6(from: sa), !Self.isV4Mapped(a) {
                        out.append(a)
                    }
                    cursor = info.pointee.ai_next
                }
                freeaddrinfo(result)
            }
            let answers = out
            queue.async { completion(answers) }
        }
    }
}

/// Caches the NAT64 prefix per path. A path change (new interface, Wi-Fi/cellular flip) invalidates it, and a lookup
/// that finds nothing is remembered briefly so a network without NAT64 is not queried for every connection.
public final class NAT64Resolver: Sendable {
    private struct State {
        var generation = 0
        var cache: [String: Entry] = [:]
        var inFlight: [String: [@Sendable (NAT64Prefix?) -> Void]] = [:]
        var learned: [NAT64Prefix] = []
    }

    private struct Entry {
        var prefix: NAT64Prefix?
        var expires: UInt64
    }

    private let source: any NAT64PrefixSource
    private let queue: DispatchSerialQueue
    private let negativeTTL: UInt64
    private let state = Mutex(State())

    public init(source: any NAT64PrefixSource, queue: DispatchSerialQueue, negativeTTL: Double = 15) {
        self.source = source
        self.queue = queue
        self.negativeTTL = UInt64(negativeTTL * 1e9)
    }

    /// Prefixes learned so far, for the target guard to see through carrier-specific NAT64 forms.
    public var learnedPrefixes: [NAT64Prefix] { state.withLock { $0.learned } }

    public func invalidate() {
        state.withLock {
            $0.generation += 1
            $0.cache.removeAll()
        }
    }

    /// `key` identifies the path (interface name); `interfaceIndex` scopes the DNS query to it.
    public func prefix(key: String, interfaceIndex: UInt32, completion: @escaping @Sendable (NAT64Prefix?) -> Void) {
        let now = DispatchTime.now().uptimeNanoseconds
        enum Step { case cached(NAT64Prefix?), joined, lead(Int) }
        let step = state.withLock { s -> Step in
            if let e = s.cache[key], e.prefix != nil || e.expires > now { return .cached(e.prefix) }
            let flightKey = "\(s.generation)|\(key)"
            if s.inFlight[flightKey] != nil {
                s.inFlight[flightKey]?.append(completion)
                return .joined
            }
            s.inFlight[flightKey] = [completion]
            return .lead(s.generation)
        }
        switch step {
        case .cached(let p): completion(p)
        case .joined: break
        case .lead(let generation):
            source.lookup(interfaceIndex: interfaceIndex, queue: queue) { [self] answers in
                let prefix = NAT64Discovery.infer(fromAAAA: answers)
                let waiting = state.withLock { s -> [@Sendable (NAT64Prefix?) -> Void] in
                    let waiting = s.inFlight.removeValue(forKey: "\(generation)|\(key)") ?? []
                    // A result for a path that has since changed is delivered but not remembered.
                    guard s.generation == generation else { return waiting }
                    s.cache[key] = Entry(prefix: prefix, expires: DispatchTime.now().uptimeNanoseconds + negativeTTL)
                    if let prefix, !s.learned.contains(prefix) { s.learned.append(prefix) }
                    return waiting
                }
                for w in waiting { w(prefix) }
            }
        }
    }
}
