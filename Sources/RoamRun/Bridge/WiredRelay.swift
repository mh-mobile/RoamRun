import dnssd
import Foundation
import Network
import os

private let usbLog = Logger(subsystem: AppID.bundle, category: "usb")

/// What the share says of itself when asked: its device, and the RemotePairing port that device
/// advertises on the USB link (nil while the share hasn't found it).
struct WiredAnswer: Equatable, Sendable {
    let udid: String
    let pairingPort: UInt16?
}

struct WiredPeer: Codable, Equatable, Sendable {
    /// Whether the share may be told anything, by the connection's own address (tests give theirs).
    typealias Tunnel = @Sendable (NWEndpoint?) -> Bool
    static let port: UInt16 = 42177
    let host: String

    /// Whether the share relays to the device's `port`. `sharePort`: the share's (tests listen
    /// on another).
    func check(udid: String, port: UInt16, sharePort: UInt16 = WiredPeer.port,
               through: @escaping Tunnel = {
                   throughTunnel($0)
               }) async -> Bool
    {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(host: .init(host), port: .init(rawValue: sharePort)!,
                                          using: DirectTCP.parameters())
            let once = WiredOnce()
            let finish: @Sendable (Bool) -> Void = { result in
                once.run {
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    continuation.resume(returning: result)
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: Self.negotiate(connection, udid: udid, port: port, through: through, completion: finish)
                // As in ReachabilityProbe.checkTCP: other .waiting (a path settling) may still turn .ready.
                case .failed, .cancelled, .waiting(.posix(.ECONNREFUSED)): finish(false)
                default: break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + 6) {
                finish(false)
            }
        }
    }

    /// The device the share serves and its RemotePairing port: for a saved device without a
    /// UDID, and to find the port again after the device restarted. `port`: the share's (tests
    /// listen on another).
    func ask(port: UInt16 = WiredPeer.port,
             through: @escaping Tunnel = {
                 throughTunnel($0)
             }) async -> WiredAnswer?
    {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(host: .init(host), port: .init(rawValue: port)!,
                                          using: DirectTCP.parameters())
            let once = WiredOnce()
            let finish: @Sendable (WiredAnswer?) -> Void = { answer in
                once.run {
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    continuation.resume(returning: answer)
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard through(connection.currentPath?.localEndpoint) else { finish(nil)
                        return
                    }
                    connection.send(content: WiredRequest.query, completion: .contentProcessed { error in
                        guard error == nil else { finish(nil)
                            return
                        }
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { size, _, _, error in
                            guard error == nil, let size, let count = size.first,
                                  (16 ... 64).contains(count)
                            else { finish(nil)
                                return
                            }
                            connection.receive(minimumIncompleteLength: Int(count) + 2,
                                               maximumLength: Int(count) + 2)
                            { body, _, _, error in
                                finish(error == nil ? body.flatMap {
                                    WiredRequest.answered(size + $0)
                                } : nil)
                            }
                        }
                    })
                case .failed, .cancelled, .waiting(.posix(.ECONNREFUSED)): finish(nil)
                default: break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + 6) {
                finish(nil)
            }
        }
    }

    /// Whether a connection leaves by Tailscale's interface (or stays on this Mac), told by its own
    /// address. With Tailscale off, the share's address goes out on the LAN or by another VPN, where
    /// anyone may answer: they are to be told no UDID.
    static func throughTunnel(_ local: NWEndpoint?, addresses: [(interface: String, ip: String)] =
        InterfaceMonitor.allIPv4Addresses()) -> Bool
    {
        if case .hostPort(.ipv4(let ip), _) = local {
            let same = addresses.filter {
                IPv4Address($0.ip)?.rawValue == ip.rawValue
            }
            // Every one that has it: a LAN may have handed this Mac the same address.
            if ip.isLoopback || !same.isEmpty && same.allSatisfy({
                $0.interface.hasPrefix("utun") && WiredShare.isTailnetIPv4($0.ip)
            }) {
                return true
            }
        }
        usbLog.debug("the share's address isn't reached through Tailscale: nothing sent")
        return false
    }

    static func negotiate(_ connection: NWConnection, udid: String, port: UInt16,
                          through: Tunnel = {
                              throughTunnel($0)
                          },
                          completion: @escaping @Sendable (Bool) -> Void)
    {
        let once = WiredOnce()
        let finish: @Sendable (Bool) -> Void = { result in
            once.run {
                completion(result)
            }
        }
        guard through(connection.currentPath?.localEndpoint),
              let request = WiredRequest(udid: udid, port: port).encoded
        else { finish(false)
            return
        }
        connection.send(content: request, completion: .contentProcessed { error in
            guard error == nil else { finish(false)
                return
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, error in
                finish(error == nil && data == Data([0]))
            }
        })
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            finish(false)
        }
    }
}

private final class WiredOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        let first = lock.withLock { () -> Bool in
            guard !done else { return false }
            done = true
            return true
        }
        if first {
            body()
        }
    }
}

struct WiredRequest: Equatable {
    let udid: String
    let port: UInt16
    static let headerSize = 9
    private static let magic = Data([0x52, 0x52, 0x55, 0x53, 0x42, 1])

    static func identity(_ udid: String) -> String? {
        let bytes = Array(udid.utf8)
        guard (16 ... 64).contains(bytes.count), bytes.allSatisfy({
            (48 ... 57).contains($0) || (65 ... 70).contains($0) || (97 ... 102).contains($0) || $0 == 45
        }) else { return nil }
        let identity = udid.replacingOccurrences(of: "-", with: "").lowercased()
        return identity.count >= 16 ? identity : nil
    }

    var encoded: Data? {
        guard port >= 49152, Self.identity(udid) != nil else { return nil }
        return Self.magic + Data([UInt8(port >> 8), UInt8(port & 255), UInt8(udid.utf8.count)]) + Data(udid.utf8)
    }

    /// Which device is shared? The header alone, with no port and no UDID.
    static let query = magic + Data([0, 0, 0])

    /// The share's reply to `query`: the UDID's length, the UDID, then the RemotePairing port
    /// (0 when not known).
    static func answer(_ udid: String, pairingPort: UInt16?) -> Data? {
        guard identity(udid) != nil else { return nil }
        let port = pairingPort ?? 0
        return Data([UInt8(udid.utf8.count)]) + Data(udid.utf8) + Data([UInt8(port >> 8), UInt8(port & 255)])
    }

    static func answered(_ data: Data) -> WiredAnswer? {
        let bytes = Array(data)
        guard let count = bytes.first, Int(count) == bytes.count - 3,
              let udid = String(data: Data(bytes[1 ... Int(count)]), encoding: .utf8),
              identity(udid) != nil else { return nil }
        let port = UInt16(bytes[bytes.count - 2]) << 8 | UInt16(bytes[bytes.count - 1])
        return .init(udid: udid, pairingPort: port >= 49152 ? port : nil)
    }

    static func bodySize(_ header: Data) -> Int? {
        let bytes = Array(header)
        guard bytes.count == headerSize, header.starts(with: magic),
              bytes[6] >= 192, (16 ... 64).contains(Int(bytes[8])) else { return nil }
        return Int(bytes[8])
    }

    static func decode(header: Data, body: Data, expectedUDID: String) -> WiredRequest? {
        guard bodySize(header) == body.count, let udid = String(data: body, encoding: .utf8),
              let identity = identity(udid), identity == self.identity(expectedUDID) else { return nil }
        let bytes = Array(header)
        return .init(udid: udid, port: UInt16(bytes[6]) << 8 | UInt16(bytes[7]))
    }
}

struct USBEndpoint: Equatable, Sendable {
    let udid: String
    let address: String

    static func parse(udid: String, device: String, connections: String) -> USBEndpoint? {
        func property(_ name: String) -> String? {
            USBDevice.property(name, in: device)
        }
        guard let id = property("UniqueDeviceID"), let expected = WiredRequest.identity(udid),
              WiredRequest.identity(id) == expected, let interface = property("InterfaceName") else { return nil }
        var addresses = Set<String>()
        for line in connections.split(separator: "\n") {
            let columns = line.split(separator: ",", omittingEmptySubsequences: false)
            guard columns.count >= 4, columns[2] == interface, columns[3] == "Established",
                  let peer = columns[1].components(separatedBy: "<->").last,
                  let dot = peer.lastIndex(of: "."), UInt16(peer[peer.index(after: dot)...]) != nil else { continue }
            let address = String(peer[..<dot])
            guard address.hasSuffix("%" + interface), address.lowercased().hasPrefix("fe80:"),
                  IPv6Address(String(address.split(separator: "%")[0])) != nil else { continue }
            addresses.insert(address)
        }
        guard addresses.count == 1, let address = addresses.first else { return nil }
        return .init(udid: id, address: address)
    }

    static func discover(udid: String) -> USBEndpoint? {
        of(udid, in: USBDevice.discover())
    }

    static func of(_ udid: String, in seen: [USBDevice]) -> USBEndpoint? {
        seen.first {
            WiredRequest.identity($0.id) == WiredRequest.identity(udid)
        }?.endpoint
    }
}

struct USBDevice: Identifiable, Equatable, Sendable {
    let name: String
    let endpoint: USBEndpoint
    var id: String {
        endpoint.udid
    }

    var label: String {
        "\(name) · \(id.suffix(8))"
    }

    static func property(_ name: String, in text: String) -> String? {
        for line in text.split(separator: "\n") {
            let parts = line.components(separatedBy: "=>").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if parts.count == 2, parts[0] == name, !parts[1].isEmpty {
                return parts[1]
            }
        }
        return nil
    }

    static func parse(_ properties: String, connections: String) -> USBDevice? {
        guard let udid = property("UniqueDeviceID", in: properties),
              let product = property("ProductType", in: properties),
              ["iPhone", "iPad", "iPod"].contains(where: product.hasPrefix),
              let endpoint = USBEndpoint.parse(udid: udid, device: properties, connections: connections)
        else { return nil }
        let name = property("DeviceName", in: properties) ?? property("DeviceClass", in: properties) ?? product
        return .init(name: name, endpoint: endpoint)
    }

    static func discover() -> [USBDevice] {
        let list = Proc.run("/usr/libexec/remotectl", ["list"], timeout: 3)
        guard list.status == 0 else { return [] }
        let devices = list.out.split(separator: "\n").compactMap { line -> String? in
            let words = line.split(whereSeparator: \.isWhitespace)
            guard words.count >= 2, words[1].hasPrefix("ncm-") else { return nil }
            return String(words[1])
        }
        let connections = Proc.run("/usr/bin/nettop", ["-L", "1", "-m", "tcp", "-p", "remoted", "-n"], timeout: 5)
        guard connections.status == 0 else { return [] }
        var found: [USBDevice] = []
        for name in devices.prefix(16) {
            let device = Proc.run("/usr/libexec/remotectl", ["show", name], timeout: 3)
            if device.status == 0, let phone = parse(device.out, connections: connections.out),
               !found.contains(where: {
                   $0.id == phone.id
               })
            {
                found.append(phone)
            }
        }
        return found.sorted {
            $0.label.localizedStandardCompare($1.label) == .orderedAscending
        }
    }
}

/// Whether the shared device is there, as the share's checks find it. A check that misses it
/// (remotectl or nettop timing out) ends no session: nothing new is taken meanwhile, and
/// sessions end when its address changes or after `missesBeforeDrop` misses in a row.
struct USBPresence: Equatable {
    static let missesBeforeDrop = 3
    private(set) var endpoint: USBEndpoint?
    private(set) var misses = 0

    init(_ endpoint: USBEndpoint) {
        self.endpoint = endpoint
    }

    /// Where new connections go; nil while the last check missed the device.
    var accepting: USBEndpoint? {
        misses == 0 ? endpoint : nil
    }

    struct Change: Equatable {
        /// The sessions lead nowhere now.
        var dropSessions = false
        /// `accepting` changed: no longer seen, or seen again (perhaps at a new address).
        var reported = false
    }

    mutating func note(_ found: USBEndpoint?) -> Change {
        guard let found else {
            misses += 1
            return .init(dropSessions: misses == Self.missesBeforeDrop, reported: misses == 1)
        }
        let change = Change(dropSessions: found != endpoint, reported: found != endpoint || misses > 0)
        endpoint = found
        misses = 0
        return change
    }
}

/// The route's names on the Connection card.
enum WiredRoute {
    static func name(_ peer: WiredPeer?, mac: (WiredPeer) -> String) -> String {
        peer.map {
            "USB on \(mac($0))"
        } ?? "Direct to device"
    }

    /// What runs, where it isn't the saved route: a Terminal bridge started with --via.
    static func thisRun(_ running: StatusFile.Entry?, saved: WiredPeer?, mac: (WiredPeer) -> String) -> String? {
        guard let running, running.wiredPeer != saved else { return nil }
        return "This run: \(name(running.wiredPeer, mac: mac)) "
            + (running.cli == true ? "(Terminal)" : "(another copy of RoamRun)")
    }

    /// What Manage asks before it takes over a bridge whose route isn't the saved one; nil: nothing to ask.
    static func manageQuestion(_ running: StatusFile.Entry, device: String, saved: WiredPeer?,
                               mac: (WiredPeer) -> String) -> String?
    {
        guard running.wiredPeer != saved else { return nil }
        return "\(device) is saved as \(name(saved, mac: mac)). "
            + "\(running.cli == true ? "The Terminal bridge" : "The other copy's bridge") uses "
            + "\(name(running.wiredPeer, mac: mac)). Either way that bridge stops and RoamRun starts its own. "
            + "Keep also saves that connection."
    }

    /// Whether what Manage showed may still be taken over: it runs through the same route, or has ended.
    static func isAsShown(_ shown: StatusFile.Entry, now: StatusFile.Entry?) -> Bool {
        now.map {
            $0.wiredPeer == shown.wiredPeer
        } ?? true
    }
}

/// Who may use the share, and which of the device's ports.
enum WiredRule {
    /// After the last pairing session closed, tunnel ports stay open this long: remotepairingd
    /// rebuilds its control channel about every 40 s, and may dial a tunnel in between.
    static let tunnelGrace: TimeInterval = 30
    /// Lockdown and RemoteServiceDiscovery: never shared, whatever is asked.
    static let neverShared: Set<UInt16> = [62078, 58783]

    enum Route: Equatable {
        case pairing, tunnel
        case refused(String)
    }

    /// The RemotePairing port the device advertises on USB, and tunnel ports only while a
    /// pairing session is open (or closed less than `tunnelGrace` ago).
    static func route(_ port: UInt16, pairingPort: UInt16?, pairingOpen: Bool, pairingClosedAt: Date?,
                      now: Date) -> Route
    {
        if port < 49152 || neverShared.contains(port) {
            return .refused("port \(port) is never shared")
        }
        guard let pairingPort else { return .refused("the device's RemotePairing port isn't known yet") }
        if port == pairingPort {
            return .pairing
        }
        let recent = pairingClosedAt.map {
            now.timeIntervalSince($0) < tunnelGrace
        } ?? false
        return pairingOpen || recent ? .tunnel : .refused("no pairing session is open for port \(port)")
    }

    enum Admission: Equatable {
        case admitted
        case refused(String)
    }

    /// The address first (a stranger costs no question to Tailscale), then whose it is now:
    /// refused when Tailscale can't tell.
    static func admit(from ip: String?, allowedIP: String, allowedID: String,
                      owner: (String) -> String?) -> Admission
    {
        guard let ip, ip == allowedIP else { return .refused("\(ip ?? "an unknown address") isn't the allowed Mac") }
        guard let holder = owner(ip) else { return .refused("Tailscale couldn't tell whose \(ip) is") }
        return holder == allowedID ? .admitted : .refused("\(ip) belongs to another machine now")
    }
}

/// The RemotePairing port a device advertises on its USB link: Bonjour on that interface alone,
/// where only the cabled device answers.
enum USBPairingPort {
    private final class Lookup: @unchecked Sendable {
        let queue = DispatchQueue(label: "roamrun.usb-pairing-port")
        let found = DispatchSemaphore(value: 0)
        var refs: [DNSServiceRef] = []
        var port: UInt16?
    }

    static func find(on interface: String, within timeout: TimeInterval = 3) -> UInt16? {
        let index = if_nametoindex(interface)
        guard index != 0 else { return nil }
        let lookup = Lookup()
        let context = Unmanaged.passRetained(lookup)
        defer {
            lookup.queue.sync {
                lookup.refs.forEach(DNSServiceRefDeallocate)
                lookup.refs.removeAll()
            }
            context.release()
        }
        let browsed: DNSServiceBrowseReply = { _, flags, interface, error, name, type, domain, context in
            LocalNetwork.note(error)
            guard error == kDNSServiceErr_NoError, flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0,
                  let name, let type, let domain, let context else { return }
            let lookup = Unmanaged<Lookup>.fromOpaque(context).takeUnretainedValue()
            let resolved: DNSServiceResolveReply = { _, _, _, error, _, _, port, _, _, context in
                guard error == kDNSServiceErr_NoError, let context else { return }
                let lookup = Unmanaged<Lookup>.fromOpaque(context).takeUnretainedValue()
                let found = UInt16(bigEndian: port)
                guard lookup.port == nil, found >= 49152 else { return }
                lookup.port = found
                lookup.found.signal()
            }
            var ref: DNSServiceRef?
            guard DNSServiceResolve(&ref, 0, interface, name, type, domain, resolved, context) ==
                kDNSServiceErr_NoError,
                let ref else { return }
            lookup.refs.append(ref)
            DNSServiceSetDispatchQueue(ref, lookup.queue)
        }
        let started = lookup.queue.sync { () -> Bool in
            var ref: DNSServiceRef?
            guard DNSServiceBrowse(&ref, 0, index, "_remotepairing._tcp", "local.", browsed,
                                   context.toOpaque()) == kDNSServiceErr_NoError, let ref else { return false }
            lookup.refs.append(ref)
            DNSServiceSetDispatchQueue(ref, lookup.queue)
            return true
        }
        guard started else { return nil }
        _ = lookup.found.wait(timeout: .now() + timeout)
        return lookup.queue.sync {
            lookup.port
        }
    }

    /// The interface of a scoped link-local address (`fe80::5%anri1` → `anri1`).
    static func interface(of address: String) -> String? {
        address.split(separator: "%").dropFirst().first.map(String.init)
    }
}

/// Why a share that runs may let nothing through, with the device on its cable.
enum ShareTrouble: String, Codable, Sendable {
    /// Its listener is lost, or this Mac no longer has the address it listens on.
    case offline
    /// The device's RemotePairing port isn't found; `denied`: while macOS blocks the local network.
    case noPort, denied
}

/// A single USB device, reachable only from one selected Tailscale peer.
final class WiredShare: @unchecked Sendable {
    let queue = DispatchQueue(label: "roamrun.usb-share") // internal for tests
    private let localIP: String
    private let allowedIP: String
    private let allowedID: String
    private let udid: String
    private var presence: USBPresence
    private var checkedAt = Date()
    private var checking = false
    private var stopped = false
    private var listener: NWListener?
    private var listening = false
    private var timer: DispatchSourceTimer?
    private var sessions: [UUID: WiredSession] = [:]
    private var asking = 0 // connections waiting for `owner`'s answer
    private var pairingPort: UInt16?
    private var pairingLookedAt: Date?
    /// Looks in a row without the port. None found yet, or the device gone or moved, counts as `tolerated` of them.
    private var pairingMisses = WiredShare.tolerated
    private static let tolerated = USBPresence.missesBeforeDrop
    private var pairingTrouble: ShareTrouble?
    private var said: ShareTrouble? // the last word of `onEvent` on the port
    private var lost = false // the listener, after it was up
    private var addressHere = true
    private var trouble: ShareTrouble?
    private var pairingSessions = 0
    private var pairingClosedAt: Date?
    private let discover: @Sendable () -> USBEndpoint?
    private let findPairingPort: @Sendable (USBEndpoint) -> UInt16?
    private let owner: @Sendable (String) -> String?
    private let onEndpoint: @Sendable (USBEndpoint?) -> Void
    private let onEvent: @Sendable (String) -> Void
    private let hasAddress: @Sendable (String) -> Bool
    private let onTrouble: @Sendable (ShareTrouble?) -> Void
    private let pairingEvery: TimeInterval
    private let limit: Int

    /// `allowedID`: the allowed Mac's Tailscale StableID, which `owner` (whois) must name for
    /// each connection's address. `onEvent`: refusals and listener changes, for the CLI.
    /// `onTrouble`: each change of what keeps it from working, for the app. `limit`: of connections at once.
    init(localIP: String, allowedIP: String, allowedID: String, endpoint: USBEndpoint,
         discover: @escaping @Sendable () -> USBEndpoint?,
         findPairingPort: @escaping @Sendable (USBEndpoint) -> UInt16? = {
             USBPairingPort.interface(of: $0.address).flatMap {
                 USBPairingPort.find(on: $0)
             }
         },
         owner: @escaping @Sendable (String) -> String?,
         onEndpoint: @escaping @Sendable (USBEndpoint?) -> Void = { _ in },
         onEvent: @escaping @Sendable (String) -> Void = { _ in },
         hasAddress: @escaping @Sendable (String) -> Bool = { ip in
             InterfaceMonitor.allIPv4Addresses().contains {
                 $0.ip == ip
             }
         },
         onTrouble: @escaping @Sendable (ShareTrouble?) -> Void = { _ in },
         pairingEvery: TimeInterval = 30, limit: Int = 256)
    {
        self.localIP = localIP
        self.allowedIP = allowedIP
        self.allowedID = allowedID
        self.udid = endpoint.udid
        self.presence = USBPresence(endpoint)
        self.discover = discover
        self.findPairingPort = findPairingPort
        self.owner = owner
        self.onEndpoint = onEndpoint
        self.onEvent = onEvent
        self.hasAddress = hasAddress
        self.onTrouble = onTrouble
        self.pairingEvery = pairingEvery
        self.limit = limit
    }

    static func isTailnetIPv4(_ address: String) -> Bool {
        guard let bytes = IPv4Address(address)?.rawValue, bytes.count == 4 else { return false }
        return bytes[0] == 100 && (64 ... 127).contains(bytes[1])
    }

    /// Binds the listener and keeps looking for the device and its RemotePairing port: every 5 s, and first by
    /// `check()`, the caller's once it has said that it listens.
    /// Throws when the first bind fails; a listener lost later (Tailscale restarting) is bound
    /// again every 5 s until it succeeds or the share is stopped.
    func start() async throws {
        guard Self.isTailnetIPv4(localIP), Self.isTailnetIPv4(allowedIP), localIP != allowedIP else {
            throw RelayError.bindFailed("USB sharing needs this Mac's Tailscale IPv4 and a different allowed peer.")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard !stopped else {
                    continuation.resume(throwing: RelayError.bindFailed("USB sharing stopped"))
                    return
                }
                let once = WiredOnce()
                listen { error in
                    once.run {
                        if let error {
                            continuation.resume(throwing: Self.bindError(error))
                        } else {
                            continuation.resume()
                        }
                    }
                }
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + 5, repeating: 5)
                timer.setEventHandler { [weak self] in
                    Task {
                        await self?.check()
                    }
                }
                timer.resume()
                self.timer = timer
            }
        }
    }

    /// On the queue. `bound`: once, with nil when listening, else the first bind's error.
    private func listen(bound: @escaping @Sendable (Error?) -> Void) {
        guard !stopped else { return }
        // Keepalive: a peer Mac that sleeps never sends FIN, and its sessions would stay.
        let parameters = DirectTCP.parameters(keepalive: true)
        parameters.requiredLocalEndpoint = .hostPort(host: .init(localIP), port: .init(rawValue: WiredPeer.port)!)
        // A share stopped with sessions open leaves them closing on this port: start again at once.
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            bound(error)
            return
        }
        self.listener = listener
        listening = false
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready:
                if !self.listening {
                    self.listening = true
                    self.lost = false
                    self.noteTrouble()
                    bound(nil)
                }
            case .failed(let error), .waiting(let error):
                listener.cancel()
                self.listener = nil
                guard self.listening else { bound(error)
                    return
                }
                self.listening = false
                guard !self.stopped else { return }
                self.lost = true
                self.noteTrouble()
                self
                    .report(
                        "listener on \(self.localIP):\(WiredPeer.port) lost (\(error.localizedDescription)); binding again in 5 s"
                    )
                self.rebind()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel()
                return
            }
            self.accept(connection)
        }
        listener.start(queue: queue)
    }

    /// On the queue: binds again every 5 s until a listener is up or the share stops.
    private func rebind() {
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, !self.stopped, self.listener == nil else { return }
            self.listen { [weak self] error in
                guard let self, error != nil else {
                    self?.report("listening on \(self?.localIP ?? ""):\(WiredPeer.port) again")
                    return
                }
                self.queue.async {
                    self.rebind()
                }
            }
        }
    }

    /// The first bind's error. The port is fixed, so a second share on this Mac finds it taken.
    static func bindError(_ error: Error) -> Error {
        guard case .posix(.EADDRINUSE)? = error as? NWError else { return error }
        return RelayError.bindFailed("TCP port \(WiredPeer.port) is in use on this Mac, most likely by another "
            +
            "share (`roamrun share`, or the app's USB Sharing). One Mac shares one device at a time: stop that share first.")
    }

    /// Before the port is first found every connection is refused, though the share listens.
    static func portMissing(denied: Bool) -> String {
        "the device's RemotePairing port wasn't found on USB, so the other Mac may not reach the device now. " + (denied
            ? "macOS is blocking access to the local network: turn on every RoamRun, and your terminal "
            + "app, in System Settings › Privacy & Security › Local Network. If they are already on, see Limitations and known issues in the README."
            : "Keep the device unlocked; the share keeps looking.")
    }

    /// On the queue: tells of a change in what keeps the share from working.
    private func noteTrouble() {
        guard !stopped else { return }
        let now = lost || !addressHere ? .offline : pairingTrouble
        guard now != trouble else { return }
        trouble = now
        onTrouble(now)
    }

    private func report(_ message: String) {
        usbLog.info("\(Self.withoutAddresses(message), privacy: .public)")
        onEvent(message)
    }

    /// For the system log: the share listens on IPv4 alone, so no other kind is in what it says.
    static func withoutAddresses(_ message: String) -> String {
        message.replacing(#/\d+\.\d+\.\d+\.\d+/#, with: "<address>")
    }

    func stop() {
        queue.sync {
            stopOnQueue()
        }
    }

    private func stopOnQueue() {
        stopped = true
        timer?.cancel()
        timer = nil
        listener?.cancel()
        listener = nil
        let active = Array(sessions.values)
        active.forEach {
            $0.stop()
        }
        sessions.removeAll()
    }

    /// One look for the device and, when due, its RemotePairing port: returns once both have been taken in.
    func check() async {
        let begin = queue.sync { () -> Bool in
            guard !checking, !stopped else { return false }
            checking = true
            return true
        }
        guard begin else { return }
        let found = await Blocking.run(discover)
        let here = hasAddress(localIP)
        let (reported, now, lookFor) = queue.sync { () -> (Bool, USBEndpoint?, USBEndpoint?) in
            guard !stopped else {
                checking = false
                return (false, nil, nil)
            }
            checkedAt = .now
            addressHere = here
            let change = presence.note(found)
            if change.dropSessions {
                Array(sessions.values).forEach {
                    $0.stop()
                }
                pairingMisses = Self.tolerated
            }
            if change.reported {
                said = nil
                pairingLookedAt = nil
            }
            // Each 30 s, or at each check until found: a restarted device may advertise another port.
            let due = pairingMisses > 0 || pairingLookedAt.map {
                Date().timeIntervalSince($0) >= pairingEvery
            } ?? true
            return (change.reported, presence.accepting, due ? presence.accepting : nil)
        }
        var news: String?
        if let lookFor {
            let find = findPairingPort
            let port = await Blocking.run {
                find(lookFor)
            }
            news = queue.sync { () -> String? in
                pairingLookedAt = .now
                if let port {
                    let back = said != nil || pairingTrouble != nil
                    pairingMisses = 0
                    pairingTrouble = nil
                    said = nil
                    guard port != pairingPort || back else { return nil }
                    pairingPort = port
                    return "the device's RemotePairing port on USB is \(port)"
                }
                // A look or two may miss a port known at this address; macOS's denial counts at once.
                pairingMisses += 1
                let denied = LocalNetwork.denied
                pairingTrouble = denied ? .denied : pairingMisses >= Self.tolerated ? .noPort : nil
                guard pairingTrouble != nil, pairingTrouble != said, !stopped else { return nil }
                said = pairingTrouble
                return Self.portMissing(denied: denied)
            }
        }
        queue.sync {
            checking = false
            noteTrouble()
        }
        if reported {
            onEndpoint(now)
        }
        if let news {
            report(news)
        }
    }

    /// What `onEndpoint` and `onTrouble` told last.
    var state: (connected: Bool, trouble: ShareTrouble?) {
        queue.sync {
            (presence.accepting != nil, trouble)
        }
    }

    /// Where a connection would go now (internal for tests).
    var accepting: USBEndpoint? {
        queue.sync {
            presence.accepting
        }
    }

    /// On the queue: where a connection goes at this moment; nil when none is taken.
    private var destination: USBEndpoint? {
        guard !stopped, Date().timeIntervalSince(checkedAt) < 20, let endpoint = presence.accepting,
              WiredRequest.identity(endpoint.udid) == WiredRequest.identity(udid) else { return nil }
        return endpoint
    }

    /// On the queue (internal for tests).
    func accept(_ connection: NWConnection) {
        let from: String? = if case .hostPort(let host, _) = connection.endpoint, case .ipv4(let ip) = host {
            IPv4Address(ip.rawValue).map {
                "\($0)"
            }
        } else {
            nil
        }
        guard sessions.count + asking < limit, destination != nil else { connection.cancel()
            return
        }
        // Not the allowed address: refused here, without asking Tailscale.
        guard from == allowedIP else {
            connection.cancel()
            report("refused a connection from \(from ?? "an unknown address"): not the allowed Mac")
            return
        }
        let owner = owner, allowedIP = allowedIP, allowedID = allowedID
        asking += 1
        Task {
            let admission = await Blocking.run {
                WiredRule.admit(from: from, allowedIP: allowedIP, allowedID: allowedID, owner: owner)
            }
            self.queue.async {
                self.asking -= 1
                // Looked up only now: the device may have gone, or come back elsewhere, while Tailscale was asked.
                guard case .admitted = admission, let endpoint = self.destination else {
                    connection.cancel()
                    if case .refused(let why) = admission {
                        self.report("refused a connection: \(why)")
                    }
                    return
                }
                self.open(connection, to: endpoint)
            }
        }
    }

    /// On the queue: a session for an admitted connection.
    private func open(_ connection: NWConnection, to endpoint: USBEndpoint) {
        let id = UUID()
        let session = WiredSession(connection, endpoint: endpoint, queue: queue,
                                   pairingPort: { [weak self] in
                                       self?.pairingPort
                                   },
                                   route: { [weak self] port in
                                       guard let self else { return .refused("USB sharing stopped") }
                                       let route = WiredRule.route(port, pairingPort: self.pairingPort,
                                                                   pairingOpen: self.pairingSessions > 0,
                                                                   pairingClosedAt: self.pairingClosedAt, now: .now)
                                       switch route {
                                       case .pairing: self.pairingSessions += 1
                                       case .tunnel:
                                           if self.pairingSessions == 0, let closed = self.pairingClosedAt {
                                               // How long remotepairingd leaves between them: what tunnelGrace allows for.
                                               let gap = Int(Date().timeIntervalSince(closed))
                                               usbLog
                                                   .debug(
                                                       "tunnel port \(port, privacy: .public) routed \(gap, privacy: .public)s after the last pairing session closed"
                                                   )
                                           }
                                       case .refused(let why): self.report("refused port \(port): \(why)")
                                       }
                                       usbLog
                                           .debug(
                                               "session for port \(port, privacy: .public): \(String(describing: route), privacy: .public)"
                                           )
                                       return route
                                   }) { [weak self] route in
            guard let self else { return }
            self.sessions[id] = nil
            if route == .pairing {
                self.pairingSessions -= 1
                self.pairingClosedAt = .now
            }
        }
        sessions[id] = session
        session.start()
    }
}

/// All state and callbacks stay on the share's serial queue. Internal for tests: only
/// WiredShare makes one, for an admitted connection.
final class WiredSession: @unchecked Sendable {
    private let inbound: NWConnection
    private var outbound: NWConnection?
    private let endpoint: USBEndpoint
    private let queue: DispatchQueue
    private let pairingPort: () -> UInt16?
    private let route: (UInt16) -> WiredRule.Route
    private let ended: (WiredRule.Route?) -> Void
    private var taken: WiredRule.Route?
    private var stopped = false
    private var connected = false
    private var eofCount = 0

    /// `pairingPort`: what a query is answered. `route`: whether a request's port may be
    /// reached, asked once per session. `ended`: with what `route` gave, if it was asked.
    init(_ inbound: NWConnection, endpoint: USBEndpoint, queue: DispatchQueue,
         pairingPort: @escaping () -> UInt16?, route: @escaping (UInt16) -> WiredRule.Route,
         ended: @escaping (WiredRule.Route?) -> Void)
    {
        self.inbound = inbound
        self.endpoint = endpoint
        self.queue = queue
        self.pairingPort = pairingPort
        self.route = route
        self.ended = ended
    }

    func start() {
        inbound.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.stop()
            default: break
            }
        }
        inbound.start(queue: queue)
        inbound
            .receive(minimumIncompleteLength: WiredRequest.headerSize,
                     maximumLength: WiredRequest.headerSize)
            { [weak self] header, _, _, error in
                guard let self else { return }
                if error == nil, header == WiredRequest.query {
                    self.answerQuery()
                    return
                }
                guard error == nil, let header, let count = WiredRequest.bodySize(header) else { self.stop()
                    return
                }
                self.inbound
                    .receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] body, _, _, error in
                        guard let self else { return }
                        guard error == nil, let body,
                              let request = WiredRequest.decode(
                                  header: header,
                                  body: body,
                                  expectedUDID: self.endpoint.udid
                              )
                        else { self.stop()
                            return
                        }
                        let route = self.route(request.port)
                        self.taken = route
                        if case .refused = route {
                            self.stop()
                            return
                        }
                        self.connect(port: request.port)
                    }
            }
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, !self.connected else { return }
            self.stop()
        }
    }

    /// Only the allowed Mac gets here; it learns which device it reaches, then the session ends.
    private func answerQuery() {
        guard let answer = WiredRequest.answer(endpoint.udid, pairingPort: pairingPort()) else { stop()
            return
        }
        inbound.send(content: answer, completion: .contentProcessed { [weak self] _ in
            // Ends when the asking Mac closes, or at the 5 s limit for an unconnected session.
            self?.inbound.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
                self?.stop()
            }
        })
    }

    private func connect(port: UInt16) {
        guard !stopped else { return }
        let outbound = NWConnection(host: .init(endpoint.address), port: .init(rawValue: port)!,
                                    using: DirectTCP.parameters(keepalive: true))
        self.outbound = outbound
        outbound.stateUpdateHandler = { [weak self] state in
            guard let self, !self.stopped else { return }
            switch state {
            case .ready:
                guard !self.connected else { return }
                self.connected = true
                self.inbound.send(content: Data([0]), completion: .contentProcessed { [weak self] error in
                    guard let self, !self.stopped else { return }
                    guard error == nil else { self.stop()
                        return
                    }
                    self.pump(self.inbound, outbound)
                    self.pump(outbound, self.inbound)
                })
            case .failed, .waiting, .cancelled: self.stop()
            default: break
            }
        }
        outbound.start(queue: queue)
    }

    private func pump(_ from: NWConnection, _ to: NWConnection) {
        guard !stopped else { return }
        from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, !self.stopped else { return }
            guard error == nil else { self.stop()
                return
            }
            to.send(content: data, contentContext: complete ? .finalMessage : .defaultMessage,
                    isComplete: complete, completion: .contentProcessed { [weak self] error in
                        guard let self, !self.stopped else { return }
                        guard error == nil else { self.stop()
                            return
                        }
                        if complete {
                            self.eofCount += 1
                            if self.eofCount == 2 {
                                self.stop()
                            }
                        } else {
                            self.pump(from, to)
                        }
                    })
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        inbound.stateUpdateHandler = nil
        outbound?.stateUpdateHandler = nil
        inbound.cancel()
        outbound?.cancel()
        ended(taken)
    }
}
