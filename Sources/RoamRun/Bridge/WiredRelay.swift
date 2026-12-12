import Foundation
import Network

struct WiredPeer: Codable, Equatable, Sendable {
    static let port: UInt16 = 42177
    let host: String

    func check(udid: String, port: UInt16) async -> Bool {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(host: .init(host), port: .init(rawValue: Self.port)!,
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
                case .ready: Self.negotiate(connection, udid: udid, port: port, completion: finish)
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

    /// The UDID of the device the share serves, for a saved device that has none yet.
    /// `port`: the share's (tests listen on another).
    func sharedUDID(port: UInt16 = WiredPeer.port) async -> String? {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(host: .init(host), port: .init(rawValue: port)!,
                                          using: DirectTCP.parameters())
            let once = WiredOnce()
            let finish: @Sendable (String?) -> Void = { udid in
                once.run {
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    continuation.resume(returning: udid)
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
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
                            connection.receive(minimumIncompleteLength: Int(count),
                                               maximumLength: Int(count))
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

    static func negotiate(_ connection: NWConnection, udid: String, port: UInt16,
                          completion: @escaping @Sendable (Bool) -> Void)
    {
        let once = WiredOnce()
        let finish: @Sendable (Bool) -> Void = { result in
            once.run {
                completion(result)
            }
        }
        guard let request = WiredRequest(udid: udid, port: port).encoded else { finish(false)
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

    /// The share's reply to `query`: the UDID's length, then the UDID.
    static func answer(_ udid: String) -> Data? {
        identity(udid) == nil ? nil : Data([UInt8(udid.utf8.count)]) + Data(udid.utf8)
    }

    static func answered(_ data: Data) -> String? {
        guard let count = data.first, Int(count) == data.count - 1,
              let udid = String(data: data.dropFirst(), encoding: .utf8), identity(udid) != nil else { return nil }
        return udid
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
        USBDevice.discover()
            .first {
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

/// A single USB device, reachable only from one selected Tailscale peer.
final class WiredShare: @unchecked Sendable {
    private let queue = DispatchQueue(label: "roamrun.usb-share")
    private let localIP: String
    private let allowedIP: String
    private let udid: String
    private var presence: USBPresence
    private var checkedAt = Date()
    private var checking = false
    private var stopped = false
    private var started = false
    private var listener: NWListener?
    private var timer: DispatchSourceTimer?
    private var sessions: [UUID: WiredSession] = [:]
    private let discover: @Sendable () -> USBEndpoint?
    private let onEndpoint: @Sendable (USBEndpoint?) -> Void
    private let onFailure: @Sendable (String) -> Void

    init(localIP: String, allowedIP: String, endpoint: USBEndpoint,
         discover: @escaping @Sendable () -> USBEndpoint?,
         onEndpoint: @escaping @Sendable (USBEndpoint?) -> Void = { _ in },
         onFailure: @escaping @Sendable (String) -> Void = { _ in })
    {
        self.localIP = localIP
        self.allowedIP = allowedIP
        self.udid = endpoint.udid
        self.presence = USBPresence(endpoint)
        self.discover = discover
        self.onEndpoint = onEndpoint
        self.onFailure = onFailure
    }

    static func isTailnetIPv4(_ address: String) -> Bool {
        guard let bytes = IPv4Address(address)?.rawValue, bytes.count == 4 else { return false }
        return bytes[0] == 100 && (64 ... 127).contains(bytes[1])
    }

    func start() async throws {
        guard Self.isTailnetIPv4(localIP), Self.isTailnetIPv4(allowedIP), localIP != allowedIP else {
            throw RelayError.bindFailed("USB sharing needs this Mac's Tailscale IPv4 and a different allowed peer.")
        }
        // Keepalive: a peer Mac that sleeps never sends FIN, and its sessions would stay.
        let parameters = DirectTCP.parameters(keepalive: true)
        parameters.requiredLocalEndpoint = .hostPort(host: .init(localIP), port: .init(rawValue: WiredPeer.port)!)
        // A share stopped with sessions open leaves them closing on this port: start again at once.
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard !stopped else {
                    continuation.resume(throwing: RelayError.bindFailed("USB sharing stopped"))
                    return
                }
                self.listener = listener
                let once = WiredOnce()
                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        self?.started = true
                        once.run {
                            continuation.resume()
                        }
                    case .failed(let error), .waiting(let error):
                        once.run {
                            continuation.resume(throwing: error)
                        }
                        if let self, self.started, !self.stopped {
                            self.onFailure(error.localizedDescription)
                        }
                        self?.stopOnQueue()
                    case .cancelled:
                        once.run {
                            continuation.resume(throwing: RelayError.bindFailed("USB sharing stopped"))
                        }
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self else { connection.cancel()
                        return
                    }
                    self.accept(connection)
                }
                listener.start(queue: self.queue)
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

    /// One look for the device (internal for tests): returns once it has been taken in.
    func check() async {
        let begin = queue.sync { () -> Bool in
            guard !checking, !stopped else { return false }
            checking = true
            return true
        }
        guard begin else { return }
        let found = await Blocking.run(discover)
        let (reported, now) = queue.sync { () -> (Bool, USBEndpoint?) in
            checking = false
            guard !stopped else { return (false, nil) }
            checkedAt = .now
            let change = presence.note(found)
            if change.dropSessions {
                Array(sessions.values).forEach {
                    $0.stop()
                }
            }
            return (change.reported, presence.accepting)
        }
        if reported {
            onEndpoint(now)
        }
    }

    /// Where a connection would go now (internal for tests).
    var accepting: USBEndpoint? {
        queue.sync {
            presence.accepting
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, sessions.count < 256, Date().timeIntervalSince(checkedAt) < 20,
              let endpoint = presence.accepting, WiredRequest.identity(endpoint.udid) == WiredRequest.identity(udid),
              case .hostPort(let host, _) = connection.endpoint, case .ipv4(let ip) = host,
              ip.rawValue == IPv4Address(allowedIP)?.rawValue
        else { connection.cancel()
            return
        }
        let id = UUID()
        let session = WiredSession(connection, endpoint: endpoint, queue: queue) { [weak self] in
            self?.sessions[id] = nil
        }
        sessions[id] = session
        session.start()
    }
}

/// All state and callbacks stay on the share's serial queue. Internal for tests: only
/// WiredShare.accept makes one, for the allowed Mac.
final class WiredSession: @unchecked Sendable {
    private let inbound: NWConnection
    private var outbound: NWConnection?
    private let endpoint: USBEndpoint
    private let queue: DispatchQueue
    private let ended: @Sendable () -> Void
    private var stopped = false
    private var connected = false
    private var eofCount = 0

    init(_ inbound: NWConnection, endpoint: USBEndpoint, queue: DispatchQueue, ended: @escaping @Sendable () -> Void) {
        self.inbound = inbound
        self.endpoint = endpoint
        self.queue = queue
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
        guard let answer = WiredRequest.answer(endpoint.udid) else { stop()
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
        ended()
    }
}
