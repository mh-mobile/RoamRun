import Foundation
import Network

/// macOS gates local-network access per app. With it off for RoamRun every probe
/// to this Wi-Fi fails at once, which looks exactly like the device being away —
/// so a "no" from the home check can't be trusted while this is set. Only a
/// local-network destination is ever refused this way, so any probe may report.
enum LocalNetwork {
    static let advice = "macOS is blocking RoamRun's access to the local network, so it can't tell whether the device is on this Wi-Fi. Allow RoamRun in System Settings › Privacy & Security › Local Network; if it is already on, the app has to be reinstalled (see Limitations in the README)."

    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastDenial: Date?

    static var denied: Bool {
        isDenied(last: lock.withLock {
            lastDenial
        }, now: .now)
    }

    /// The bridge's own detail, for callers that show the advice separately.
    static func withoutAdvice(_ detail: String) -> String {
        detail.replacingOccurrences(of: " — " + advice, with: "").replacingOccurrences(of: advice, with: "")
    }

    static func note(_ path: NWPath?, _ state: NWConnection.State) {
        guard isDenial(path?.status == .unsatisfied ? path?.unsatisfiedReason : nil, state) else { return }
        lock.withLock {
            lastDenial = .now
        }
    }

    /// What a Bonjour browse answered.
    static func note(_ error: DNSServiceErrorType) {
        guard error == policyDenied else { return }
        lock.withLock {
            lastDenial = .now
        }
    }

    /// A Bonjour name is refused before any path: its resolver says PolicyDenied while the path stays satisfied.
    static func isDenial(_ unsatisfied: NWPath.UnsatisfiedReason?, _ state: NWConnection.State) -> Bool {
        switch state {
        case .waiting(.dns(policyDenied)), .failed(.dns(policyDenied)): true
        default: unsatisfied == .localNetworkDenied
        }
    }

    private static let policyDenied = DNSServiceErrorType(kDNSServiceErr_PolicyDenied)

    /// Whether a status card shows the advice: for this app's own bridge while it runs (on this Wi‑Fi too), the
    /// statuses its status entry (and so `roamrun status`) says it for. The card follows the condition now; an
    /// entry is rewritten every 10 s, but an errored bridge's only at its next try. A `roamrun up` bridge's detail
    /// carries its own.
    static func shownOnCard(denied: Bool, status: BridgeStatus, external: Bool) -> Bool {
        denied && !external && status != .off
    }

    /// Ages out instead of being cleared: once access is allowed again no probe
    /// reports another denial, so nothing has to notice that it stopped.
    static func isDenied(last: Date?, now: Date) -> Bool {
        guard let last else { return false }
        return now.timeIntervalSince(last) < 120
    }
}

enum ReachabilityProbe {
    enum Reply: Equatable {
        case answered, unreachable, authenticationFailed
    }

    static func checkTCP(host: String, port: UInt16, timeout: TimeInterval = 4) async -> Bool {
        await probe(host: host, port: port, timeout: timeout, proxy: nil) == .answered
    }

    static func speaksRemotePairing(host: String, port: UInt16, timeout: TimeInterval = 4) async -> Bool {
        await probe(host: host, port: port, timeout: timeout, proxy: nil, handshake: true) == .answered
    }

    static func probe(host: String, port: UInt16, timeout: TimeInterval = 4, proxy: SOCKSProxy?,
                      handshake: Bool = false) async -> Reply
    {
        guard let p = NWEndpoint.Port(rawValue: port) else { return .unreachable }
        return await probe(.hostPort(host: .init(host), port: p), timeout: timeout, proxy: proxy, handshake: handshake)
    }

    /// An open port may belong to another service. Only RemotePairing replies with this magic.
    private static let payload: Data = {
        let hello = #"{"message":{"plain":{"_0":{"request":{"_0":{"handshake":{"_0":{"hostOptions":{"attemptPairVerify":true},"wireProtocolVersion":19}}}}}}},"originatedBy":"host","sequenceNumber":0}"#
        var frame = Data("RPPairing".utf8)
        frame.append(contentsOf: [UInt8(hello.utf8.count >> 8), UInt8(hello.utf8.count & 0xff)])
        frame.append(Data(hello.utf8))
        return frame
    }()

    static func probe(_ endpoint: NWEndpoint, timeout: TimeInterval, proxy: SOCKSProxy?,
                      handshake: Bool) async -> Reply
    {
        guard !Task.isCancelled, let conn = DirectTCP.deviceConnection(to: endpoint, proxy: proxy)
        else { return .unreachable }
        return await withCheckedContinuation { cont in
            let box = ProbeBox()
            let finish: @Sendable (Reply) -> Void = { reply in
                box.done {
                    conn.stateUpdateHandler = nil
                    conn.cancel()
                    cont.resume(returning: reply)
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard handshake else { return finish(.answered) }
                    conn.send(content: payload, completion: .contentProcessed { _ in })
                    conn.receive(minimumIncompleteLength: 9, maximumLength: 64) { data, _, _, _ in
                        finish(data?.starts(with: "RPPairing".utf8) == true ? .answered : .unreachable)
                    }
                // Network.framework reports a rejected SOCKS5 login in .waiting, too.
                case .waiting(.posix(.EAUTH)) where proxy != nil, .failed(.posix(.EAUTH)) where proxy != nil:
                    finish(.authenticationFailed)
                // Other .waiting states may still turn .ready after wake or a network switch.
                case .failed, .cancelled, .waiting(.posix(.ECONNREFUSED)):
                    LocalNetwork.note(conn.currentPath, state)
                    finish(.unreachable)
                case .waiting: LocalNetwork.note(conn.currentPath, state)
                default: break
                }
            }
            conn.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(.unreachable)
            }
        }
    }
}

private final class ProbeBox: @unchecked Sendable {
    private var fired = false
    private let lock = NSLock()
    /// Runs `body` once; outside the lock, so cancel() or a resume can't re-enter it.
    func done(_ body: () -> Void) {
        let first = lock.withLock { () -> Bool in
            guard !fired else { return false }
            fired = true
            return true
        }
        if first {
            body()
        }
    }
}

extension ReachabilityProbe {
    enum PortScan: Equatable {
        case found(UInt16)
        case authenticationFailed
        case notFound // every port checked
        case timedOut // gave up before the end; the port may be further on
    }

    /// The device's RemotePairing port, which can change when it restarts: the
    /// usual range first (49152…), 256 ports at a time. An open port may be another
    /// service, so each is confirmed with the handshake as its batch comes in.
    /// Every probe gets only the time left: a host that drops probes would
    /// otherwise cost 1.2 s per batch, ~80 s in all, plus 4 s per silent port.
    /// `from` is for tests: 49152… is also the Mac's ephemeral range, where their servers listen.
    static func findRemotePairingPort(host: String, from first: UInt16 = 49152,
                                      limit: Duration = .seconds(30), proxy: SOCKSProxy? = nil) async -> PortScan
    {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        func left() -> TimeInterval {
            (deadline - clock.now) / .seconds(1)
        }
        var next = Int(first)
        while next <= 65535 {
            guard left() > 0, !Task.isCancelled else { return .timedOut }
            // Try the first port alone so a rejected login doesn't generate 256 failures.
            let count = proxy != nil && next == Int(first) ? 1 : 256
            let batch = UInt16(next) ... UInt16(min(next + count - 1, 65535))
            let timeout = min(1.2, left())
            let open = await withTaskGroup(of: (UInt16, Reply).self) { group -> [UInt16]? in
                for port in batch {
                    group.addTask {
                        (port, await probe(host: host, port: port, timeout: timeout, proxy: proxy))
                    }
                }
                var hits: [UInt16] = []
                for await (port, reply) in group {
                    switch reply {
                    case .authenticationFailed:
                        group.cancelAll()
                        return nil
                    case .answered: hits.append(port)
                    case .unreachable: break
                    }
                }
                return hits.sorted()
            }
            guard let open else { return .authenticationFailed }
            if next == Int(first), first < .max, open.isEmpty, let proxy,
               await proxy.refusesAnonymousAccess(timeout: min(1.2, left()))
            {
                return .authenticationFailed
            }
            for port in open {
                guard left() > 0, !Task.isCancelled else { return .timedOut }
                switch await probe(host: host, port: port, timeout: min(4, left()), proxy: proxy, handshake: true) {
                case .answered: return .found(port)
                case .authenticationFailed: return .authenticationFailed
                case .unreachable: break
                }
            }
            next += count
        }
        return .notFound
    }
}
