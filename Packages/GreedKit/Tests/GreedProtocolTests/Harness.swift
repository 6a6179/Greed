import Foundation
import GreedProtocol
import Testing

func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }

/// Builds an HTTP head from lines; ends with the blank line.
func http(_ lines: String...) -> [UInt8] {
    bytes(lines.joined(separator: "\r\n") + "\r\n\r\n")
}

func hex(_ s: String) -> [UInt8] {
    let digits = s.filter { !$0.isWhitespace }
    precondition(digits.count % 2 == 0)
    var out: [UInt8] = []
    var i = digits.startIndex
    while i < digits.endIndex {
        let j = digits.index(i, offsetBy: 2)
        out.append(UInt8(digits[i..<j], radix: 16)!)
        i = j
    }
    return out
}

func target(_ host: String, _ port: UInt16) -> Target {
    switch Target.parseHost(host) {
    case .success(let h): Target(host: h, port: port)
    case .failure(let e): fatalError("bad test host \(host): \(e)")
    }
}

enum Kind: Equatable {
    case needMore
    case proxy(ProxyProtocol, Target, upstreamHead: [UInt8])
    case control(method: String, target: String, body: [UInt8])
    case reject(RejectReason)
}

struct Run: Equatable {
    var kind: Kind
    /// Everything the machine owed the client before its own reply or the reject bytes, plus the reject bytes.
    var clientBytes: [UInt8]
    /// Bytes for the upstream: the machine's residual plus chunks that were never fed because it had finished.
    var payload: [UInt8]
}

/// Feeds chunks until the machine finishes.
func feed(_ chunks: [[UInt8]], config: HandshakeConfig = HandshakeConfig()) -> Run {
    var machine = HandshakeMachine(config: config)
    var client: [UInt8] = []
    for (index, chunk) in chunks.enumerated() {
        switch machine.receive(chunk) {
        case .needMore:
            continue
        case .sendAndContinue(let reply):
            client += reply
        case .proxy(let request):
            client += request.clientPrefix
            let unfed = chunks[(index + 1)...].flatMap { $0 }
            return Run(
                kind: .proxy(request.proxyProtocol, request.target, upstreamHead: request.upstreamHead),
                clientBytes: client, payload: request.residual + unfed
            )
        case .control(let request):
            let unfed = chunks[(index + 1)...].flatMap { $0 }
            return Run(kind: .control(method: request.method, target: request.head.target, body: request.body), clientBytes: client, payload: unfed)
        case .reject(let rejection):
            client += rejection.response
            return Run(kind: .reject(rejection.reason), clientBytes: client, payload: [])
        }
    }
    return Run(kind: .needMore, clientBytes: client, payload: [])
}

/// Runs one fixture the three required ways plus every two-chunk split, and checks they all agree.
func expectConsistent(
    _ message: [UInt8], trailer: [UInt8] = bytes("trailing-payload"), kind: Kind, client: [UInt8],
    sourceLocation: SourceLocation = #_sourceLocation
) {
    let whole = feed([message])
    #expect(whole.kind == kind, "whole buffer", sourceLocation: sourceLocation)
    #expect(whole.clientBytes == client, "whole buffer client bytes", sourceLocation: sourceLocation)
    #expect(whole.payload.isEmpty, sourceLocation: sourceLocation)

    let single = feed(message.map { [$0] })
    #expect(single.kind == kind, "one byte at a time", sourceLocation: sourceLocation)
    #expect(single.clientBytes == client, "one byte at a time client bytes", sourceLocation: sourceLocation)

    let merged = feed([message + trailer])
    #expect(merged.kind == kind, "merged with trailing payload", sourceLocation: sourceLocation)
    #expect(merged.clientBytes == client, sourceLocation: sourceLocation)
    if case .control = kind {
        // The control API is one request per connection; trailing bytes are dropped.
    } else if case .reject = kind {
        // Nothing is relayed after a rejection.
    } else {
        #expect(merged.payload == trailer, "trailing payload must be surfaced", sourceLocation: sourceLocation)
    }

    let all = message + trailer
    for split in 1..<all.count {
        let run = feed([Array(all[..<split]), Array(all[split...])])
        #expect(run.kind == kind, "split at \(split)", sourceLocation: sourceLocation)
        #expect(run.clientBytes == client, "split at \(split) client bytes", sourceLocation: sourceLocation)
        if case .proxy = kind {
            #expect(run.payload == trailer, "split at \(split) payload", sourceLocation: sourceLocation)
        }
    }
}

/// Every strict prefix of a complete message must still be waiting.
func expectPrefixesWait(_ message: [UInt8], sourceLocation: SourceLocation = #_sourceLocation) {
    for n in 0..<message.count {
        let run = feed([Array(message[..<n])])
        #expect(run.kind == .needMore, "prefix of \(n) bytes", sourceLocation: sourceLocation)
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
