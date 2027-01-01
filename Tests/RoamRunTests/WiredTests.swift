import Foundation
import Network
import os
import Testing
@testable import RoamRun

private let wiredUDID = "00008150-0000000000000001"

@Test func wiredRequestsCannotSelectAnotherDeviceOrLowPort() throws {
    let request = try #require(WiredRequest(udid: wiredUDID, port: 50001).encoded)
    let header = Data(request.prefix(WiredRequest.headerSize))
    let body = Data(request.dropFirst(WiredRequest.headerSize))
    #expect(WiredRequest.decode(header: header, body: body, expectedUDID: wiredUDID)?.port == 50001)
    #expect(WiredRequest.decode(header: header, body: body, expectedUDID: "00008150-0000000000000002") == nil)
    #expect(WiredRequest.decode(header: header, body: body.dropLast(), expectedUDID: wiredUDID) == nil)
    #expect(WiredRequest(udid: wiredUDID, port: 22).encoded == nil)
    #expect(WiredRequest(udid: "../../pair-record", port: 50001).encoded == nil)
    #expect(WiredRequest(udid: "----------------", port: 50001).encoded == nil)
    var oversized = header
    oversized[8] = 255
    #expect(WiredRequest.bodySize(oversized) == nil)
    var futureVersion = header
    futureVersion[5] = 2
    #expect(WiredRequest.bodySize(futureVersion) == nil)
}

@Test func theShareSaysWhichDeviceItServesAndItsPairingPort() throws {
    #expect(WiredRequest.query.count == WiredRequest.headerSize)
    #expect(WiredRequest.bodySize(WiredRequest.query) == nil) // never taken for a relay request
    let answer = try #require(WiredRequest.answer(wiredUDID, pairingPort: 49152))
    #expect(WiredRequest.answered(answer) == WiredAnswer(udid: wiredUDID, pairingPort: 49152))
    #expect(WiredRequest.answered(answer.dropLast()) == nil)
    let unknown = try #require(WiredRequest.answer(wiredUDID, pairingPort: nil))
    #expect(WiredRequest.answered(unknown) == WiredAnswer(udid: wiredUDID, pairingPort: nil))
    #expect(WiredRequest.answer("../../pair-record", pairingPort: 49152) == nil)
    #expect(WiredRequest.answered(Data([17]) + Data("../../pair-record".utf8) + Data([192, 0])) == nil)
}

/// Only the RemotePairing port the device advertises on USB, and tunnel ports while a pairing
/// session is open or just closed. Lockdown, RemoteServiceDiscovery and low ports never.
@Test func theShareRoutesOnlyPairingAndTunnelPorts() {
    let now = Date()
    func route(_ port: UInt16, pairing: UInt16? = 49152, open: Bool = false, closed: TimeInterval? = nil)
        -> WiredRule.Route
    {
        WiredRule.route(port, pairingPort: pairing, pairingOpen: open,
                        pairingClosedAt: closed.map {
                            now.addingTimeInterval(-$0)
                        }, now: now)
    }
    #expect(route(49152) == .pairing)
    for port: UInt16 in [62078, 58783, 22, 1, 49151] {
        guard case .refused = route(port, open: true) else { Issue.record("port \(port) was routed")
            continue
        }
    }
    guard case .refused = route(62078, pairing: 62078) else { Issue.record("62078 as the pairing port")
        return
    }
    guard case .refused = route(49152, pairing: nil) else { Issue.record("routed before the port was known")
        return
    }
    #expect(route(55001, open: true) == .tunnel)
    #expect(route(55001, closed: WiredRule.tunnelGrace - 1) == .tunnel)
    guard case .refused = route(55001, closed: WiredRule.tunnelGrace) else { Issue.record("tunnel after grace")
        return
    }
    guard case .refused = route(55001) else { Issue.record("tunnel without pairing")
        return
    }
}

/// The address first, then whose it is on Tailscale; refused when Tailscale can't say.
@Test func theShareAdmitsTheAllowedMacByAddressAndIdentity() {
    let asked = OSAllocatedUnfairLock<[String]>(initialState: [])
    func admit(_ ip: String?, owner: String?) -> WiredRule.Admission {
        WiredRule.admit(from: ip, allowedIP: "100.64.0.2", allowedID: "nMac", owner: { ip in
            asked.withLock {
                $0.append(ip)
            }
            return owner
        })
    }
    #expect(admit("100.64.0.2", owner: "nMac") == .admitted)
    guard case .refused = admit("100.64.0.2", owner: "nOther") else { Issue.record("another machine admitted")
        return
    }
    guard case .refused = admit("100.64.0.2", owner: nil) else { Issue.record("admitted without whois")
        return
    }
    #expect(asked.withLock {
        $0
    } == ["100.64.0.2", "100.64.0.2", "100.64.0.2"])
    guard case .refused = admit("100.64.0.3", owner: "nMac") else { Issue.record("another address admitted")
        return
    }
    guard case .refused = admit(nil, owner: "nMac") else { Issue.record("no address admitted")
        return
    }
    #expect(asked.withLock {
        $0.count
    } == 3) // a stranger's address costs no question to Tailscale
}

/// `--via` and `--allow` take an address, or a name as the other commands do: the short one is
/// this tailnet's, and a machine shared in from another needs its whole name.
@Test func theOtherMacIsNamedByNameOrAddress() {
    func machine(_ id: String, _ dnsName: String, _ ips: [String], os: String = "macOS") -> MeshDevice {
        MeshDevice(id: id, name: dnsName.split(separator: ".").first.map(String.init) ?? "unnamed", os: os,
                   ips: ips, online: true, dnsName: dnsName)
    }
    let mesh = TailscaleClient.Mesh(ownIPs: ["100.64.0.1"], suffix: "mine.ts.net", peers: [
        machine("nBook", "macbook.mine.ts.net", ["100.64.0.3"]),
        machine("nTwin", "macbook.other.ts.net", ["100.64.0.4"]),
        machine("nStudio", "studio.other.ts.net", ["100.64.0.2", "fd7a::2"]),
        machine("nNoName", "", ["100.64.0.5"], os: ""),
        machine("nV6", "v6.mine.ts.net", ["fd7a::9"]),
        machine("nPhone", "phone.mine.ts.net", ["100.64.0.6"], os: "iOS"),
        machine("nOne", "twice.mine.ts.net", ["100.64.0.7"]),
        machine("nTwo", "twice.mine.ts.net", ["100.64.0.8"])
    ], ownID: "nOwn", ownDNSName: "home.mine.ts.net.")
    /// The Mac's id, or the error.
    func named(_ wanted: String) -> String {
        do { return try CLI.tailnetMac(wanted, in: mesh).id } catch { return error.localizedDescription }
    }
    #expect(named("macbook") == "nBook" && named("MacBook.mine.ts.net.") == "nBook")
    #expect(named("macbook.other.ts.net") == "nTwin" && named("studio.other.ts.net") == "nStudio")
    #expect(named("studio").hasPrefix("nothing named studio")) // the only one, and not this tailnet's
    #expect(named("100.64.0.2") == "nStudio" && named("fd7a::2") == "nStudio" && named("100.64.0.5") == "nNoName")
    for unknown in ["unnamed", "nowhere", "", "100.64.0.99"] {
        #expect(named(unknown).hasPrefix("nothing named"))
    }
    #expect(named("twice").contains("more than one machine"))
    #expect(named("home").contains("is this Mac") && named("100.64.0.1").contains("is this Mac"))
    #expect(named("phone").contains("is not a Mac (Tailscale says iOS)") && named("100.64.0.6").contains("not a Mac"))
    #expect(named("v6").contains("no Tailscale IPv4") && named("fd7a::9").contains("no Tailscale IPv4"))
}

/// Where these tests listen: a port from `band`, not whichever macOS hands out. One that was lately
/// a client's port in this process (the relay tests') is dialed from that connection's local port,
/// and fails ("Address already in use") for some seconds.
private func usbTestEndpoint(in band: ClosedRange<UInt16>) -> NWEndpoint {
    .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: freeBase(in: band, count: 1))!)
}

/// Starts `listener`: its port, or 0 if it didn't come up.
private func started(_ listener: NWListener, on queue: DispatchQueue) async -> UInt16 {
    await withCheckedContinuation { (continuation: CheckedContinuation<UInt16, Never>) in
        let once = OnceBox()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                once.run {
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                }
            case .failed, .waiting, .cancelled:
                once.run {
                    continuation.resume(returning: 0)
                }
            default: break
            }
        }
        listener.start(queue: queue)
    }
}

extension TimingSensitive {
    /// The share's own session, over sockets on this Mac. In all but the two tests of a whole share the
    /// session is made here for whoever connects, without WiredShare's admission (tested on its own).
    @Suite(.serialized) struct USBShareOnLocalhost {
        /// A listener on 127.0.0.1 handing each connection to a session for `udid`, whose device
        /// is at `device`; the port, and how many ended. `route`: the share's rule, by default
        /// with RemotePairing on 49152 and no pairing session open.
        private func share(
            of udid: String,
            device: String = "fe80::5%lo0",
            route: @escaping @Sendable (UInt16) -> WiredRule.Route = {
                WiredRule.route($0, pairingPort: 49152, pairingOpen: false, pairingClosedAt: nil, now: .now)
            }
        ) async throws -> (NWListener, UInt16, Counter) {
            try await share(of: udid, device: device, accepted: Counter(), route: route)
        }

        /// As above, counting the connections the listener took in `accepted`.
        private func share(
            of udid: String,
            device: String = "fe80::5%lo0",
            accepted: Counter,
            route: @escaping @Sendable (UInt16) -> WiredRule.Route = {
                WiredRule.route($0, pairingPort: 49152, pairingOpen: false, pairingClosedAt: nil, now: .now)
            }
        ) async throws -> (NWListener, UInt16, Counter) {
            // On 127.0.0.1, where the asker dials: bound to any address, a relay test's listener on
            // 127.0.0.1 at the same port would take the connection.
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = usbTestEndpoint(in: 12000 ... 17999)
            let listener = try NWListener(using: parameters)
            let queue = DispatchQueue(label: "roamrun.test.usb-share"), ended = Counter()
            // Kept as the share keeps them: a session nobody holds is gone before it reads a byte.
            let sessions = OSAllocatedUnfairLock<[WiredSession]>(initialState: [])
            listener.newConnectionHandler = { connection in
                accepted.bump()
                let session = WiredSession(connection, endpoint: USBEndpoint(udid: udid, address: device),
                                           queue: queue, pairingPort: {
                                               49152
                                           }, route: route) { _ in
                    ended.bump()
                }
                sessions.withLock {
                    $0.append(session)
                }
                session.start()
            }
            let port = await started(listener, on: queue)
            return (listener, try #require(port == 0 ? nil : port), ended)
        }

        /// A WiredShare that takes what connects to a port on 127.0.0.1 as from the allowed Mac. Its device is at
        /// `device`, looked for once here; whois answers once `answer` is signalled, and `asked` counts its questions.
        private func wholeShare(
            device: OSAllocatedUnfairLock<USBEndpoint?>, pairingPort: UInt16, asked: Counter, answer: DispatchSemaphore,
            limit: Int = 256
        ) async throws -> (share: WiredShare, listener: NWListener, port: UInt16) {
            let look: @Sendable () -> USBEndpoint? = {
                device.withLock {
                    $0
                }
            }
            let share = WiredShare(localIP: "100.64.0.1", allowedIP: "127.0.0.1", allowedID: "nMac",
                                   endpoint: try #require(look()), discover: look,
                                   findPairingPort: { _ in
                                       pairingPort
                                   },
                                   owner: { _ in
                                       asked.bump()
                                       answer.wait()
                                       return "nMac"
                                   },
                                   hasAddress: { _ in
                                       true
                                   }, limit: limit)
            await share.check()
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = usbTestEndpoint(in: 12000 ... 17999)
            let listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { connection in
                share.accept(connection)
            }
            let port = await started(listener, on: share.queue)
            return (share, listener, try #require(port == 0 ? nil : port))
        }

        /// While Tailscale is asked who connects, the device may move, or go: the connection goes where it is
        /// once the answer is there, or nowhere.
        @Test func aConnectionGoesWhereTheDeviceIsOnceItIsAdmitted() async throws {
            let echo = try await EchoListener.start()
            defer { echo.listener.cancel() }
            let peer = WiredPeer(host: "127.0.0.1")
            let here = USBEndpoint(udid: wiredUDID, address: "127.0.0.1")
            let nowhere = USBEndpoint(udid: wiredUDID, address: "127.0.0.2") // nothing listens there
            for (from, to) in [(here, nil), (nowhere, here)] {
                let device = OSAllocatedUnfairLock<USBEndpoint?>(initialState: from)
                let asked = Counter(), answer = DispatchSemaphore(value: 0)
                let (share, listener, port) = try await wholeShare(
                    device: device, pairingPort: echo.port, asked: asked, answer: answer
                )
                defer { listener.cancel() }
                async let reached = peer.check(udid: wiredUDID, port: echo.port, sharePort: port)
                #expect(try await eventually {
                    asked.value == 1
                })
                device.withLock {
                    $0 = to
                }
                await share.check()
                answer.signal()
                #expect(await reached == (to != nil))
                share.stop()
            }
        }

        /// A connection counts toward the limit from before Tailscale is asked until it has ended.
        @Test func connectionsStillBeingCheckedCountTowardTheLimit() async throws {
            let echo = try await EchoListener.start()
            defer { echo.listener.cancel() }
            let peer = WiredPeer(host: "127.0.0.1"), asked = Counter(), answer = DispatchSemaphore(value: 0)
            let here = USBEndpoint(udid: wiredUDID, address: "127.0.0.1")
            let (share, listener, port) = try await wholeShare(
                device: .init(initialState: here), pairingPort: echo.port, asked: asked, answer: answer, limit: 1
            )
            defer { listener.cancel() }
            async let first = peer.check(udid: wiredUDID, port: echo.port, sharePort: port)
            #expect(try await eventually {
                asked.value == 1
            })
            #expect(await peer.check(udid: wiredUDID, port: echo.port, sharePort: port) == false)
            #expect(asked.value == 1) // turned away unasked
            answer.signal()
            #expect(await first)
            var again = false
            for _ in 0 ..< 50 where !again { // the first one's end may take a moment to arrive
                answer.signal()
                again = await peer.check(udid: wiredUDID, port: echo.port, sharePort: port)
                if !again {
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            #expect(again)
            share.stop()
        }

        @Test func theSessionAnswersTheQueryWithItsDeviceAndEnds() async throws {
            let accepted = Counter()
            let (listener, port, ended) = try await share(of: wiredUDID, accepted: accepted)
            defer { listener.cancel() }
            let peer = WiredPeer(host: "127.0.0.1")
            let answer = WiredAnswer(udid: wiredUDID, pairingPort: 49152)
            // Where it stopped, if it did: whether the listener took the connection, and its state.
            func state() -> Comment {
                "accepted \(accepted.value), ended \(ended.value), listener \(listener.state)"
            }
            #expect(await peer.ask(port: port) == answer, state())
            #expect(try await eventually {
                ended.value == 1
            }, state()) // the asking side closed: nothing is left open
            #expect(await peer.ask(port: port) == answer, state()) // each query is its own session
        }

        @Test func aSessionWithoutAUsableUDIDAnswersNothing() async throws {
            let (listener, port, ended) = try await share(of: "../../pair-record")
            defer { listener.cancel() }
            let began = Date()
            #expect(await WiredPeer(host: "127.0.0.1").ask(port: port) == nil)
            #expect(Date().timeIntervalSince(began) < 5) // closed by the session, not the asker's 6 s limit
            #expect(ended.value == 1)
        }

        /// Whoever answers outside the tunnel gets a connection and not one byte.
        @Test func nothingIsSentOutsideATunnel() async throws {
            let echo = try await EchoListener.start(in: 12000 ... 17999)
            defer { echo.listener.cancel() }
            let peer = WiredPeer(host: "127.0.0.1")
            let asked = Counter(), checked = Counter()
            func outside(_ consulted: Counter) -> WiredPeer.Tunnel {
                { _ in
                    consulted.bump()
                    return false
                }
            }
            // On a busy Mac one can end at its 6 s limit, not connected yet: that shows nothing, so again.
            for _ in 0 ..< 5 where asked.value == 0 {
                #expect(await peer.ask(port: echo.port, through: outside(asked)) == nil)
            }
            for _ in 0 ..< 5 where checked.value == 0 {
                #expect(await peer
                    .check(udid: wiredUDID, port: 49152, sharePort: echo.port, through: outside(checked)) == false)
            }
            #expect(asked.value > 0 && checked.value > 0)
            #expect(try await eventually {
                echo.ended.value >= 2 && echo.ended.value == echo.accepted.value
            })
            #expect(echo.heard.value == 0)
        }

        @Test func noShareListeningAnswersNothing() async throws {
            let (listener, port, _) = try await share(of: wiredUDID)
            listener.cancel()
            #expect(try await eventually {
                listener.state == .cancelled
            })
            #expect(await WiredPeer(host: "127.0.0.1").ask(port: port) == nil)
        }

        /// A session asks the share's rule before it dials the device: refused, it ends without
        /// its yes byte and the device sees nothing; routed, the device is dialed. (The ports the
        /// rule refuses, lockdown and RemoteServiceDiscovery among them, are tested on the rule.)
        @Test func aSessionDialsTheDeviceOnlyWhenTheRuleRoutesThePort() async throws {
            let echo = try await EchoListener.start()
            defer { echo.listener.cancel() }
            let pairingOpen = OSAllocatedUnfairLock(initialState: false)
            let (listener, port, ended) = try await share(of: wiredUDID, device: "127.0.0.1") { asked in
                WiredRule.route(asked, pairingPort: 49152, pairingOpen: pairingOpen.withLock {
                    $0
                }, pairingClosedAt: nil, now: .now)
            }
            defer { listener.cancel() }
            let peer = WiredPeer(host: "127.0.0.1")
            let began = Date()
            #expect(await peer.check(udid: wiredUDID, port: echo.port, sharePort: port) == false)
            #expect(Date().timeIntervalSince(began) < 5) // closed by the session, not the asker's limit
            #expect(try await eventually {
                ended.value == 1
            })
            #expect(echo.accepted.value == 0)
            for never: UInt16 in [62078, 58783] {
                #expect(await peer.check(udid: wiredUDID, port: never, sharePort: port) == false)
            }
            pairingOpen.withLock {
                $0 = true
            }
            #expect(await peer.check(udid: wiredUDID, port: echo.port, sharePort: port))
            #expect(try await eventually {
                echo.accepted.value == 1
            })
        }

        /// A routed session says yes, then carries bytes both ways to the device's port.
        @Test func aSessionRelaysBytesToTheDevicePort() async throws {
            let echo = try await EchoListener.start()
            defer { echo.listener.cancel() }
            let (listener, port, _) = try await share(of: wiredUDID, device: "127.0.0.1") { _ in
                .tunnel
            }
            defer { listener.cancel() }
            let request = try #require(WiredRequest(udid: wiredUDID, port: echo.port).encoded)
            let reply = try await roundTrip(port: port, sending: [request, Data("ping".utf8)], expecting: 5)
            #expect(reply == Data([0]) + Data("ping".utf8))
        }
    }
}

/// A TCP listener on 127.0.0.1 sending back whatever it is sent.
private struct EchoListener {
    let listener: NWListener
    let port: UInt16
    let accepted: Counter
    /// Reads that brought bytes, and connections that closed.
    let heard: Counter, ended: Counter

    /// `band`: from 49152 up where a request names the port; below it macOS hands out none to clients.
    static func start(in band: ClosedRange<UInt16> = 64000 ... 65400) async throws -> EchoListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = usbTestEndpoint(in: band)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "roamrun.test.echo"), accepted = Counter()
        let heard = Counter(), ended = Counter()
        listener.newConnectionHandler = { connection in
            accepted.bump()
            connection.start(queue: queue)
            @Sendable func echo() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                    guard error == nil, let data, !data.isEmpty else { connection.cancel()
                        ended.bump()
                        return
                    }
                    heard.bump()
                    connection.send(content: data, completion: .contentProcessed { _ in
                        if !complete {
                            echo()
                        }
                    })
                }
            }
            echo()
        }
        let port = await started(listener, on: queue)
        return .init(listener: listener, port: try #require(port == 0 ? nil : port), accepted: accepted,
                     heard: heard, ended: ended)
    }
}

/// Sends `chunks` in order to 127.0.0.1:`port` and returns the first `expecting` bytes back.
private func roundTrip(port: UInt16, sending chunks: [Data], expecting count: Int) async throws -> Data? {
    await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
        let connection = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .tcp)
        let once = OnceBox()
        let buffer = OSAllocatedUnfairLock<Data>(initialState: Data())
        let finish: @Sendable (Data?) -> Void = { data in
            once.run {
                connection.cancel()
                continuation.resume(returning: data)
            }
        }
        @Sendable func read() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                guard error == nil, let data, !data.isEmpty else { finish(nil)
                    return
                }
                let all = buffer.withLock {
                    $0.append(data)
                    return $0
                }
                if all.count >= count {
                    finish(all)
                } else {
                    read()
                }
            }
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                for chunk in chunks {
                    connection.send(content: chunk, completion: .idempotent)
                }
                read()
            case .failed, .cancelled: finish(nil)
            default: break
            }
        }
        connection.start(queue: .global())
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
            finish(nil)
        }
    }
}

/// A bridge over USB is checked through its share, with or without a UDID: never on the VPN.
@Test func doctorChecksAUSBBridgeThroughItsShareOnly() {
    let peer = WiredPeer(host: "100.64.0.20")
    func entry(_ state: BridgeStatus, udid: String?, peer: WiredPeer?) -> StatusFile.Entry {
        .init(pid: 4242, cli: true, udid: udid, status: state.title, detail: "", ready: state == .ready,
              tunnelPorts: [], updated: .now, state: state.rawValue, wiredPeer: peer)
    }
    var phone = profile("iPhone", provider: "manual")
    #expect(CLI.doctorPath(entry(.waiting, udid: nil, peer: peer), saved: phone) == .usb(peer)) // no UDID learned yet
    #expect(CLI.doctorPath(entry(.ready, udid: wiredUDID, peer: peer), saved: phone) == .usb(peer))
    #expect(CLI.doctorPath(entry(.error, udid: nil, peer: peer), saved: phone) == .usb(peer))
    #expect(CLI.doctorPath(entry(.ready, udid: wiredUDID, peer: nil), saved: phone) == .vpn)
    #expect(CLI.doctorPath(entry(.local, udid: wiredUDID, peer: nil), saved: phone) == .onThisWiFi)
    #expect(CLI.doctorPath(nil, saved: phone) == .vpn)
    // Saved: checked while nothing runs; a bridge that runs is checked as it runs.
    phone.wiredPeer = peer
    #expect(CLI.doctorPath(nil, saved: phone) == .usb(peer))
    #expect(CLI.doctorPath(entry(.ready, udid: wiredUDID, peer: nil), saved: phone) == .vpn)
    phone.wiredPeer = .init(host: "100.64.0.30")
    #expect(CLI.doctorPath(entry(.ready, udid: wiredUDID, peer: peer), saved: phone) == .usb(peer))
    // Checked with the share's own UDID, an answer is the shared device's: the line says so.
    let known = CLI.usbLine(via: peer.host, port: 49152, open: true, shared: nil)
    #expect(known == "USB via 100.64.0.20: RemotePairing port 49152 answers")
    let shared = CLI.usbLine(via: peer.host, port: 49152, open: true, shared: wiredUDID)
    #expect(shared.hasPrefix(known) && shared.contains("the device shared there") && shared.contains("not yet matched"))
    #expect(CLI.usbLine(via: peer.host, port: 49152, open: false, shared: nil).hasSuffix("is unavailable"))
}

@Test func usbDiscoveryPinsIdentityInterfaceAndPeerAddress() {
    let properties = """
        UniqueDeviceID => \(wiredUDID)
        InterfaceName => anri1
    """
    let rows = """
    time,,interface,state,
    16:00:00,tcp6 fe80::2%anri0.60000<->fe80::3%anri0.58783,anri0,Established,
    16:00:00,tcp6 fe80::4%anri1.63317<->fe80::5%anri1.58783,anri1,Established,
    16:00:00,tcp6 fe80::4%anri1.63318<->*.*,anri1,Listen,
    """
    #expect(USBEndpoint.parse(udid: wiredUDID, device: properties, connections: rows)?.address == "fe80::5%anri1")
    #expect(USBEndpoint.parse(udid: "00008150-0000000000000002", device: properties, connections: rows) == nil)
    #expect(USBEndpoint.parse(udid: wiredUDID, device: properties, connections: "") == nil)
    let ambiguous = rows + "\n16:00:00,tcp6 fe80::4%anri1.63320<->fe80::6%anri1.58783,anri1,Established,"
    #expect(USBEndpoint.parse(udid: wiredUDID, device: properties, connections: ambiguous) == nil)
}

/// With Tailscale off the share's address would be dialed on the LAN: nothing is sent there.
@Test func aShareIsToldNothingOutsideATunnel() {
    // A LAN may hand out such addresses too, and another VPN has its own.
    let addresses = [("en0", "100.80.0.9"), ("utun4", "100.64.0.1"), ("utun5", "10.8.0.5")]
    func through(_ ip: String) -> Bool {
        WiredPeer.throughTunnel(.hostPort(host: .init(ip), port: 50000), addresses: addresses)
    }
    #expect(through("100.64.0.1") && through("127.0.0.1"))
    #expect(!through("100.80.0.9") && !through("10.8.0.5") && !through("192.168.1.2"))
    #expect(!through("fe80::1"))
    #expect(!WiredPeer.throughTunnel(.hostPort(host: "100.64.0.1", port: 50000), // the LAN gave this Mac it too
                                     addresses: addresses + [("en0", "100.64.0.1"), ("en0", "192.168.1.2")]))
    #expect(!WiredPeer.throughTunnel(nil, addresses: addresses))
}

/// The share's new port is the one to check, unless it is another device's.
@Test func doctorAsksTheShareForThePortItNames() {
    let answer = WiredAnswer(udid: wiredUDID, pairingPort: 50123)
    #expect(CLI.usbPort(answer, known: wiredUDID, saved: 49152) == 50123)
    #expect(CLI.usbPort(answer, known: nil, saved: 49152) == 50123)
    #expect(CLI.usbPort(answer, known: "00008150-0000000000000002", saved: 49152) == 49152)
    #expect(CLI.usbPort(.init(udid: wiredUDID, pairingPort: nil), known: wiredUDID, saved: 49152) == 49152)
    #expect(CLI.usbPort(nil, known: wiredUDID, saved: 49152) == 49152)
    #expect(CLI.sharesAnother(answer, known: "00008150-0000000000000002"))
    #expect(!CLI.sharesAnother(answer, known: wiredUDID) && !CLI.sharesAnother(answer, known: nil))
    #expect(!CLI.sharesAnother(nil, known: wiredUDID)) // no answer says nothing of whose it is
}

@Test func usbSharingRequiresTailnetAddresses() {
    #expect(WiredShare.isTailnetIPv4("100.64.0.1"))
    #expect(WiredShare.isTailnetIPv4("100.127.255.254"))
    for address in ["0.0.0.0", "127.0.0.1", "192.168.1.2", "100.63.255.255", "100.128.0.1", "::1", "example.com"] {
        #expect(!WiredShare.isTailnetIPv4(address))
    }
}

@Test func wiredCLIParsesTheHostIndependentlyOfTheDevice() throws {
    let up = try CLI.parse(["up", "iPhone", "--via", "macbook-pro", "-d"]).get()
    #expect(up.words == ["iPhone"] && up.values["--via"] == "macbook-pro" && up.flags.contains("-d"))
    let share = try CLI.parse(["share", wiredUDID, "--allow", "mac-studio"]).get()
    #expect(share.words == [wiredUDID] && share.values["--allow"] == "mac-studio")
}

@Test func usbDevicePickerExcludesMacsAndKeepsNamesWithSpaces() {
    let properties = """
        UniqueDeviceID => \(wiredUDID)
        InterfaceName => anri1
        ProductType => iPhone18,4
        DeviceClass => iPhone
        DeviceName => My Test iPhone
    """
    let connections = "16:00:00,tcp6 fe80::4%anri1.63317<->fe80::5%anri1.58783,anri1,Established,"
    let phone = USBDevice.parse(properties, connections: connections)
    #expect(phone?.name == "My Test iPhone")
    #expect(phone?.id == wiredUDID)
    #expect(USBDevice.parse(
        properties.replacingOccurrences(of: "iPhone18,4", with: "Mac16,10"),
        connections: connections
    ) == nil)
    #expect(USBDevice.parse(properties, connections: "") == nil)
}

@Test func savedUSBConnectionSurvivesConcurrentProfileUpdates() throws {
    let base = DeviceProfile(displayName: "Phone", instanceName: "test", serviceType: "_remotepairing._tcp",
                             domain: "local", remotePairingPort: 49152, bonjourHost: "phone.local", txt: [:],
                             providerID: "tailscale", providerHostName: "phone", providerIP: "100.64.0.11",
                             udid: wiredUDID)
    var chosen = base
    chosen.wiredPeer = WiredPeer(host: "100.64.0.20")
    var staleCLI = base
    staleCLI.remotePairingPort = 50000
    let merged = try #require(ProfileStore.merge(base: [base], wanted: [staleCLI], disk: [chosen]).first)
    #expect(merged.wiredPeer == chosen.wiredPeer)
    #expect(merged.remotePairingPort == 50000)
    #expect(merged.providerIP == base.providerIP)
    #expect(try JSONDecoder().decode(DeviceProfile.self, from: JSONEncoder().encode(merged)) == merged)
    var direct = merged
    direct.wiredPeer = nil
    #expect(ProfileStore.merge(base: [merged], wanted: [direct], disk: [merged]).first?.wiredPeer == nil)
    let legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as! [String: Any]
    #expect(legacy["wiredPeer"] == nil)
    #expect(try JSONDecoder()
        .decode(DeviceProfile.self, from: JSONSerialization.data(withJSONObject: legacy))
        .wiredPeer == nil)
}

/// The app shows a Terminal share from its record, while the process that wrote it runs.
@MainActor @Test func aTerminalShareIsShownFromItsRecordWhileItRuns() throws {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sharing = USBSharingController()
    sharing.refreshTerminal(in: dir) { _ in
        true
    }
    #expect(sharing.now == nil) // no record
    var record = ShareRecord(
        pid: 4242,
        started: 1,
        udid: wiredUDID,
        device: "Phone",
        mac: "Mac Studio",
        connected: true
    )
    try record.write(in: dir)
    let mode = try FileManager.default
        .attributesOfItem(atPath: dir.appendingPathComponent("usb-share.json").path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    sharing.refreshTerminal(in: dir) {
        $0.pid == 4242
    }
    let now = try #require(sharing.now)
    #expect(now == .init(udid: wiredUDID, device: "Phone", mac: "Mac Studio", connected: true, terminalPID: 4242))
    #expect(now.shares(wiredUDID.lowercased()) && !now.shares("00008150-0000000000000002") && !now.shares(nil))
    record.connected = false
    try record.write(in: dir)
    sharing.refreshTerminal(in: dir) { _ in
        true
    }
    #expect(sharing.now?.connected == false)
    sharing.refreshTerminal(in: dir) { _ in
        false // killed: its record is left behind
    }
    #expect(sharing.now == nil)
    // PID 1 is alive and no RoamRun: the check itself refuses it.
    #expect(!ShareRecord.isLive(.init(pid: 1, started: StatusFile.startTime(of: 1), udid: wiredUDID, mac: "",
                                      connected: true)))
    #expect(!ShareRecord.isLive(.init(pid: getpid(), udid: wiredUDID, mac: "", connected: true))) // no start time
    // One that names the app itself is no Terminal share.
    record.pid = getpid()
    try record.write(in: dir)
    sharing.refreshTerminal(in: dir) { _ in
        true
    }
    #expect(sharing.now == nil)
}

@Test func aShareRemovesOnlyItsOwnRecord() throws {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try ShareRecord(pid: 4242, udid: wiredUDID, mac: "Mac Studio", connected: true).write(in: dir)
    func read() -> ShareRecord? {
        ShareRecord.read(in: dir) { _ in
            true
        }
    }
    ShareRecord.remove(by: 4243, in: dir)
    #expect(read()?.pid == 4242)
    ShareRecord.remove(by: 4242, in: dir)
    #expect(read() == nil)
    try Data("{}".utf8).write(to: dir.appendingPathComponent("usb-share.json")) // unreadable: no share
    #expect(read() == nil)
}

/// The card names the saved route, and the running one only where it is another.
@Test func theCardNamesTheSavedRouteAndARunThroughAnother() {
    let usb = WiredPeer(host: "100.64.0.20"), other = WiredPeer(host: "100.64.0.30")
    func mac(_ peer: WiredPeer) -> String {
        peer == usb ? "MacBook" : peer.host
    }
    func run(_ peer: WiredPeer?, saved: WiredPeer?, cli: Bool? = true) -> String? {
        WiredRoute.thisRun(.init(pid: 4242, cli: cli, status: BridgeStatus.ready.title, detail: "", ready: true,
                                 tunnelPorts: [], updated: .now, wiredPeer: peer), saved: saved, mac: mac)
    }
    #expect(WiredRoute.name(nil, mac: mac) == "Direct to device")
    #expect(WiredRoute.name(usb, mac: mac) == "USB on MacBook")
    #expect(run(usb, saved: nil) == "This run: USB on MacBook (Terminal)")
    #expect(run(nil, saved: usb) == "This run: Direct to device (Terminal)")
    #expect(run(other, saved: usb, cli: nil) == "This run: USB on 100.64.0.30 (another copy of RoamRun)")
    #expect(run(usb, saved: usb) == nil && run(nil, saved: nil) == nil)
    #expect(WiredRoute.thisRun(nil, saved: usb, mac: mac) == nil) // nothing runs elsewhere
}

/// Manage takes a bridge over at once only when it runs through the saved route.
@Test func manageAsksOnlyWhenTheRoutesDiffer() {
    let usb = WiredPeer(host: "100.64.0.20")
    func ask(_ peer: WiredPeer?, saved: WiredPeer?) -> String? {
        WiredRoute.manageQuestion(.init(pid: 4242, cli: true, status: BridgeStatus.ready.title, detail: "", ready: true,
                                        tunnelPorts: [], updated: .now, wiredPeer: peer),
                                  device: "iPhone", saved: saved)
        { _ in
            "MacBook"
        }
    }
    #expect(ask(nil, saved: nil) == nil && ask(usb, saved: usb) == nil)
    #expect(ask(usb, saved: nil)
        == "iPhone is saved as Direct to device. The Terminal bridge uses USB on MacBook. "
        + "Either way that bridge stops and RoamRun starts its own. Keep also saves that connection.")
    #expect(ask(nil, saved: usb)?
        .hasPrefix("iPhone is saved as USB on MacBook. The Terminal bridge uses Direct to device. ") == true)
}

/// The bridge Manage asked about can end, or another take its place, before the answer.
@Test func manageTakesOverOnlyTheRouteItShowed() {
    func running(_ pid: Int32, _ peer: WiredPeer?) -> StatusFile.Entry {
        .init(pid: pid, cli: true, status: BridgeStatus.ready.title, detail: "", ready: true,
              tunnelPorts: [], updated: .now, wiredPeer: peer)
    }
    let shown = running(4242, WiredPeer(host: "100.64.0.20"))
    #expect(WiredRoute.isAsShown(shown, now: nil)) // ended: the app's starts all the same
    #expect(WiredRoute.isAsShown(shown, now: running(4243, shown.wiredPeer))) // run anew, the same way
    #expect(!WiredRoute.isAsShown(shown, now: running(4243, WiredPeer(host: "100.64.0.21"))))
    #expect(!WiredRoute.isAsShown(shown, now: running(4243, nil)))
    #expect(!WiredRoute.isAsShown(running(4242, nil), now: shown))
}

/// `up` meeting a bridge on another route names both, whether --via was typed or the route saved.
@Test func upNamesBothRoutesWhenAnotherRuns() {
    let phone = inertProfile("My iPhone"), usb = WiredPeer(host: "100.64.0.20")
    let direct = CLI.otherRoute(phone, running: nil, wanted: usb)
    #expect(direct.contains("direct to the device") && direct.contains("USB via 100.64.0.20"))
    #expect(direct.contains("roamrun down 'My iPhone'") && !direct.contains("--via"))
    #expect(CLI.otherRoute(phone, running: WiredPeer(host: "100.64.0.30"), wanted: usb)
        .contains("USB via 100.64.0.30, not USB via 100.64.0.20"))
}

/// A device-control key goes to another Mac, which that USB share doesn't admit.
@Test func aDeviceControlKeyCarriesNoUSBRoute() throws {
    var phone = inertProfile("Phone")
    phone.providerIP = "100.64.0.11"
    phone.udid = wiredUDID
    phone.wiredPeer = WiredPeer(host: "100.64.0.20")
    var key = SharedPairing(device: phone, pairing: "<plist/>")
    #expect(key.device.wiredPeer == nil && key.device.udid == wiredUDID)
    key.device.wiredPeer = phone.wiredPeer // one written with it all the same
    let read = try #require(SharedPairing.read(JSONEncoder().encode(key)))
    #expect(read.device.wiredPeer == nil && read.device.providerIP == phone.providerIP)
}

/// One check that misses the device (a tool timing out) ends no session; the device at another
/// address, or gone for several checks in a row, does. Nothing new is taken while it isn't seen.
@Test func aMissedCheckKeepsUSBSessionsUntilTheDeviceMovesOrStaysGone() {
    let there = USBEndpoint(udid: wiredUDID, address: "fe80::5%anri1")
    let moved = USBEndpoint(udid: wiredUDID, address: "fe80::9%anri2")
    var presence = USBPresence(there)
    #expect(presence.note(there) == .init())
    #expect(presence.note(nil) == .init(dropSessions: false, reported: true))
    #expect(presence.accepting == nil)
    #expect(presence.note(there) == .init(dropSessions: false, reported: true))
    #expect(presence.accepting == there)
    for miss in 1 ... USBPresence.missesBeforeDrop {
        #expect(presence.note(nil) == .init(dropSessions: miss == USBPresence.missesBeforeDrop, reported: miss == 1))
    }
    #expect(presence.note(there) == .init(dropSessions: false, reported: true)) // already dropped
    #expect(presence.note(moved) == .init(dropSessions: true, reported: true))
    #expect(presence.accepting == moved)
}

/// The share's own check, on what its `discover` answers: never started, so nothing listens.
@Test func aShareReportsTheDeviceUnseenAndSeenAgain() async {
    let there = USBEndpoint(udid: wiredUDID, address: "fe80::5%anri1")
    let answers = OSAllocatedUnfairLock<[USBEndpoint?]>(initialState: [there, nil, there])
    let reports = OSAllocatedUnfairLock<[USBEndpoint?]>(initialState: [])
    let looks = OSAllocatedUnfairLock(initialState: 0)
    let share = WiredShare(localIP: "100.64.0.1", allowedIP: "100.64.0.2", allowedID: "nMac", endpoint: there,
                           discover: {
                               answers.withLock {
                                   $0.removeFirst()
                               }
                           },
                           findPairingPort: { _ in
                               looks.withLock {
                                   $0 += 1
                               }
                               return 49152
                           },
                           owner: { _ in
                               "nMac"
                           },
                           onEndpoint: { endpoint in
                               reports.withLock {
                                   $0.append(endpoint)
                               }
                           })
    await share.check()
    #expect(share.accepting == there)
    await share.check()
    #expect(share.accepting == nil)
    await share.check()
    #expect(share.accepting == there)
    #expect(reports.withLock {
        $0
    } == [nil, there])
    #expect(looks.withLock {
        $0
    } == 2) // back: its port is looked for at once, not 30 s after the last look
}

/// Over USB a closed control channel gets the same wait as any other before the link reads
/// as waiting, and a tunnel the device answers on is never cellular or paused.
@Test func aWiredLinkWaitsOutAClosedControlChannel() {
    func next(_ link: Link, open: Bool = false, heard: Bool = false, gone: TimeInterval) -> Link {
        Link.next(link, .init(controlOpen: open, heard: heard, controlGoneFor: gone, probe: nil,
                              keepOnCellular: false, now: .now, wired: true))
    }
    #expect(next(.wifi, gone: Link.waitAfter - 1) == .wifi)
    #expect(next(.wifi, gone: Link.waitAfter) == .waiting)
    #expect(next(.waiting, gone: 0) == .waiting)
    #expect(next(.waiting, open: true, gone: 0) == .wifi)
    #expect(next(.wifi, heard: true, gone: 600) == .wifi)
    #expect(next(.waiting, heard: true, gone: 600) == .wifi)
}

/// `vpnAddress` stays the device's own; the USB Mac has its key: a running bridge's route,
/// else the saved connection.
@MainActor @Test func statusJSONNamesTheUSBMacBesideTheVPNAddress() throws {
    var direct = inertProfile("Phone")
    direct.udid = wiredUDID
    var saved = direct
    saved.wiredPeer = WiredPeer(host: "100.64.0.20")
    func entry(_ peer: WiredPeer?) -> StatusFile.Entry {
        .init(pid: 4242, cli: true, udid: wiredUDID, status: BridgeStatus.ready.title, detail: "", ready: true,
              tunnelPorts: [], updated: .now, state: BridgeStatus.ready.rawValue, network: peer == nil ? "wifi" : "usb",
              wiredPeer: peer)
    }
    func json(_ p: DeviceProfile, _ e: StatusFile.Entry?) throws -> [String: Any] {
        try #require(try JSONSerialization
            .jsonObject(with: JSONEncoder().encode(CLI.row(p, e, deep: false))) as? [String: Any])
    }
    let off = try json(direct, nil)
    #expect(off["vpnAddress"] as? String == direct.providerIP && off["usbVia"] is NSNull)
    let via = try json(direct, entry(WiredPeer(host: "100.64.0.30"))) // up --via, nothing saved
    #expect(via["vpnAddress"] as? String == direct.providerIP)
    #expect(via["usbVia"] as? String == "100.64.0.30" && via["network"] as? String == "usb")
    #expect(try json(saved, nil)["usbVia"] as? String == "100.64.0.20")
    #expect(try json(saved, entry(nil))["usbVia"] is NSNull) // what runs, not what is saved
}

@Test func theShareLogsWhatItSaysWithoutAddresses() {
    #expect(WiredShare.withoutAddresses("refused a connection from 100.64.0.9: not the allowed Mac")
        == "refused a connection from <address>: not the allowed Mac")
    #expect(WiredShare
        .withoutAddresses("listening on 100.101.102.103:42177 again") == "listening on <address>:42177 again")
    let port = "the device's RemotePairing port on USB is 50123"
    #expect(WiredShare.withoutAddresses(port) == port)
}

/// A second share on one Mac finds the fixed port taken; any other error stays as it is.
@Test func aSecondShareSaysOneMacSharesOneDevice() {
    let taken = WiredShare.bindError(NWError.posix(.EADDRINUSE)).localizedDescription
    #expect(taken.contains("42177") && taken.contains("one device at a time"))
    #expect(WiredShare.bindError(NWError.posix(.EADDRNOTAVAIL)) as? NWError == .posix(.EADDRNOTAVAIL))
}

@Test func shareListsTheDevicesOnUSBWithTheirUDIDs() {
    let phone = USBDevice(name: "Phone", endpoint: .init(udid: wiredUDID, address: "fe80::5%anri1"))
    #expect(CLI.onUSB([phone]).hasSuffix(":\n  \(wiredUDID)  Phone"))
    #expect(CLI.onUSB([]).hasPrefix("No device"))
    #expect(USBEndpoint.of(wiredUDID.lowercased(), in: [phone]) == phone.endpoint)
    #expect(USBEndpoint.of("00008150-0000000000000002", in: [phone]) == nil)
}

/// A share that listens but has no RemotePairing port to pass on says so, once, and the port when it comes.
@Test func aShareSaysOnceThatThePortIsMissing() async {
    let there = USBEndpoint(udid: wiredUDID, address: "fe80::5%anri1")
    let ports = OSAllocatedUnfairLock<[UInt16?]>(initialState: [nil, nil, 50123])
    let said = OSAllocatedUnfairLock<[String]>(initialState: [])
    let share = WiredShare(localIP: "100.64.0.1", allowedIP: "100.64.0.2", allowedID: "nMac", endpoint: there,
                           discover: {
                               there
                           },
                           findPairingPort: { _ in
                               ports.withLock {
                                   $0.removeFirst()
                               }
                           },
                           owner: { _ in
                               "nMac"
                           },
                           onEvent: { message in
                               said.withLock {
                                   $0.append(message)
                               }
                           })
    for _ in 0 ..< 3 {
        await share.check()
    }
    let heard = said.withLock {
        $0
    }
    #expect(heard.count == 2 && heard.first?.contains("wasn't found on USB") == true)
    #expect(heard.last == "the device's RemotePairing port on USB is 50123")
    #expect(WiredShare.portMissing(denied: true).contains("Local Network"))
    #expect(!WiredShare.portMissing(denied: false).contains("Local Network"))
}

/// What the app shows of a share that runs, with the device there: each change of what keeps it from working, once.
@Test func aShareTellsWhatKeepsItFromWorking() async {
    let there = USBEndpoint(udid: wiredUDID, address: "fe80::5%anri1")
    let ports = OSAllocatedUnfairLock<[UInt16?]>(initialState: [nil, nil, 50123])
    let here = OSAllocatedUnfairLock<[Bool]>(initialState: [true, true, true, false, true])
    let told = OSAllocatedUnfairLock<[ShareTrouble?]>(initialState: [])
    let share = WiredShare(localIP: "100.64.0.1", allowedIP: "100.64.0.2", allowedID: "nMac", endpoint: there,
                           discover: {
                               there
                           },
                           findPairingPort: { _ in
                               ports.withLock {
                                   $0.removeFirst()
                               }
                           },
                           owner: { _ in
                               "nMac"
                           },
                           hasAddress: { _ in
                               here.withLock {
                                   $0.removeFirst()
                               }
                           },
                           onTrouble: { trouble in
                               told.withLock {
                                   $0.append(trouble)
                               }
                           })
    for _ in 0 ..< 5 {
        await share.check()
    }
    let heard = told.withLock {
        $0
    }
    #expect(heard.count == 4)
    #expect(heard.first == .noPort || heard.first == .denied) // denied: another test's note
    #expect(Array(heard.dropFirst()) == [nil, .offline, nil])
}

/// Green only while nothing keeps the other Mac from the device; the icon's words name the share.
@Test func aShareThatCantWorkDoesntReadAsSharing() {
    func share(connected: Bool = true, _ trouble: ShareTrouble? = nil) -> USBShareNow {
        .init(udid: wiredUDID, mac: "Mac Studio", connected: connected, trouble: trouble)
    }
    #expect(share().problem == nil)
    #expect(share(connected: false, .noPort).problem?.short == "Waiting for the cable")
    #expect(share(.offline).problem?.short.contains("Tailscale") == true)
    #expect(share(.noPort).problem != nil)
    #expect(share(.denied).problem?.advice.contains("Local Network") == true)

    let alone = AppCoordinator.menuBarIcon(.off, share: share())
    #expect(alone.symbol == "cable.connector" && alone.label == "RoamRun: USB sharing: shared with Mac Studio")
    let both = AppCoordinator.menuBarIcon(.waiting, share: share(.noPort))
    #expect(both.symbol == "iphone" && both.label.contains(BridgeStatus.waiting.title))
    #expect(both.label.hasSuffix("The device's port isn't found"))
    #expect(AppCoordinator.menuBarIcon(.off, share: nil).symbol == "iphone.slash")
}

/// The only device is chosen for the user, and never replaced by one plugged in beside it.
@Test func aDeviceMissedByALookIsntReplacedInThePicker() {
    var now = ("", "")
    func look(_ seen: String...) -> String {
        now = USBSharingView.choice(now.0, auto: now.1, among: seen)
        return now.0
    }
    #expect(look() == "" && look("A") == "A")
    #expect(look("A", "B") == "A" && look("B") == "A" && look("A") == "A")
    now = ("A", "A")
    #expect(look() == "A" && look("B") == "B") // the cable moved to another device
    now = ("A", "B") // chosen by hand
    #expect(look("B") == "A")
    now = ("", "")
    #expect(look("A", "B") == "")
}

/// Out and in again with the port missing: its return is said, though "wasn't found" came before the replug.
@Test func aPortBackAfterAReplugIsSaid() async {
    let there = USBEndpoint(udid: wiredUDID, address: "fe80::5%anri1")
    let answers = OSAllocatedUnfairLock<[USBEndpoint?]>(initialState: [there, there, there, there, nil, there])
    let ports = OSAllocatedUnfairLock<[UInt16?]>(initialState: [50123, nil, nil, nil, 50123])
    let said = OSAllocatedUnfairLock<[String]>(initialState: [])
    let share = WiredShare(localIP: "100.64.0.1", allowedIP: "100.64.0.2", allowedID: "nMac", endpoint: there,
                           discover: {
                               answers.withLock {
                                   $0.removeFirst()
                               }
                           },
                           findPairingPort: { _ in
                               ports.withLock {
                                   $0.removeFirst()
                               }
                           },
                           owner: { _ in
                               "nMac"
                           },
                           onEvent: { message in
                               said.withLock {
                                   $0.append(message)
                               }
                           },
                           hasAddress: { _ in
                               true
                           },
                           pairingEvery: 0)
    for _ in 0 ..< 6 {
        await share.check()
    }
    #expect(said.withLock {
        $0.last
    } == "the device's RemotePairing port on USB is 50123")
    #expect(said.withLock {
        $0.count
    } >= 3)
}

/// A port known at this address may be missed twice; the third look tells, and so does the one that finds it again.
@Test func aPortThatStaysMissingIsToldAndItsReturnToo() async {
    let there = USBEndpoint(udid: wiredUDID, address: "fe80::5%anri1")
    let ports = OSAllocatedUnfairLock<[UInt16?]>(initialState: [50123, nil, nil, nil, 50123, nil, 50123])
    let told = OSAllocatedUnfairLock<[ShareTrouble?]>(initialState: [])
    let said = OSAllocatedUnfairLock<[String]>(initialState: [])
    let share = WiredShare(localIP: "100.64.0.1", allowedIP: "100.64.0.2", allowedID: "nMac", endpoint: there,
                           discover: {
                               there
                           },
                           findPairingPort: { _ in
                               ports.withLock {
                                   $0.removeFirst()
                               }
                           },
                           owner: { _ in
                               "nMac"
                           },
                           onEvent: { message in
                               said.withLock {
                                   $0.append(message)
                               }
                           },
                           hasAddress: { _ in
                               true
                           },
                           onTrouble: { trouble in
                               told.withLock {
                                   $0.append(trouble)
                               }
                           },
                           pairingEvery: 0)
    for look in 1 ... 7 {
        await share.check()
        if look == 3 {
            #expect(share.state.trouble != .noPort)
        }
        if look == 4 {
            #expect(share.state.connected && share.state.trouble != nil)
        }
    }
    let heard = said.withLock {
        $0
    }
    let port = "the device's RemotePairing port on USB is 50123"
    // Another test's denial makes each miss count at once: the first and last words are the same.
    #expect(heard.first == port && heard.last == port && heard.contains {
        $0.contains("wasn't found on USB")
    })
    #expect(share.state.trouble == nil && told.withLock {
        $0.count
    } >= 2)
}

@Test func thisMacIsNamedAsTheOtherOneListsIt() {
    #expect(USBSharingController.label(dnsName: "macbook-pro.tail1234.ts.net.", ips: ["fd7a::1", "100.64.0.20"])
        == "macbook-pro (100.64.0.20)")
    #expect(USBSharingController.label(dnsName: "", ips: ["100.64.0.20"]) == "100.64.0.20")
    #expect(USBSharingController.label(dnsName: "", ips: []) == nil)
}

/// A port once found doesn't hide that the device, back at another address, isn't reached there; one missed look
/// at the same address says nothing.
@Test func aDeviceBackElsewhereIsntReadAsReachedByItsOldPort() async {
    let there = USBEndpoint(udid: wiredUDID, address: "fe80::5%anri1")
    let moved = USBEndpoint(udid: wiredUDID, address: "fe80::6%anri2")
    let answers = OSAllocatedUnfairLock<[USBEndpoint]>(initialState: [there, moved, moved, moved])
    let ports = OSAllocatedUnfairLock<[UInt16?]>(initialState: [50123, nil, 50123])
    let said = OSAllocatedUnfairLock<[String]>(initialState: [])
    let told = OSAllocatedUnfairLock<[ShareTrouble?]>(initialState: [])
    let share = WiredShare(localIP: "100.64.0.1", allowedIP: "100.64.0.2", allowedID: "nMac", endpoint: there,
                           discover: {
                               answers.withLock {
                                   $0.removeFirst()
                               }
                           },
                           findPairingPort: { _ in
                               ports.withLock {
                                   $0.removeFirst()
                               }
                           },
                           owner: { _ in
                               "nMac"
                           },
                           onEvent: { message in
                               said.withLock {
                                   $0.append(message)
                               }
                           },
                           hasAddress: { _ in
                               true
                           },
                           onTrouble: { trouble in
                               told.withLock {
                                   $0.append(trouble)
                               }
                           })
    for _ in 0 ..< 4 { // the last isn't due a look: the port is known there again
        await share.check()
    }
    #expect(said.withLock {
        $0.count
    } == 3) // found, not found there, found again on the same port
    let heard = told.withLock {
        $0
    }
    #expect(heard.count == 2 && heard.first != .some(nil) && heard.last == .some(nil))
}
