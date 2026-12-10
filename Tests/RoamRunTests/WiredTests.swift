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

@Test func theShareSaysWhichDeviceItServes() throws {
    #expect(WiredRequest.query.count == WiredRequest.headerSize)
    #expect(WiredRequest.bodySize(WiredRequest.query) == nil) // never taken for a relay request
    let answer = try #require(WiredRequest.answer(wiredUDID))
    #expect(WiredRequest.answered(answer) == wiredUDID)
    #expect(WiredRequest.answered(answer.dropLast()) == nil)
    #expect(WiredRequest.answer("../../pair-record") == nil)
    #expect(WiredRequest.answered(Data([17]) + Data("../../pair-record".utf8)) == nil)
}

extension TimingSensitive {
    /// `sharedUDID()` against the share's own session, over a socket on this Mac. The session is
    /// made here for whoever connects: WiredShare.accept, which lets in the allowed Mac alone and
    /// only on a Tailscale address, isn't run.
    @Suite(.serialized) struct USBShareOnLocalhost {
        /// A listener handing each connection to a session for `udid`; the port, and how many ended.
        private func share(of udid: String) async throws -> (NWListener, UInt16, Counter) {
            let listener = try NWListener(using: .tcp, on: .any)
            let queue = DispatchQueue(label: "roamrun.test.usb-share"), ended = Counter()
            // Kept as the share keeps them: a session nobody holds is gone before it reads a byte.
            let sessions = OSAllocatedUnfairLock<[WiredSession]>(initialState: [])
            listener.newConnectionHandler = { connection in
                let session = WiredSession(connection, endpoint: USBEndpoint(udid: udid, address: "fe80::5%lo0"),
                                           queue: queue)
                {
                    ended.bump()
                }
                sessions.withLock {
                    $0.append(session)
                }
                session.start()
            }
            let port = await withCheckedContinuation { (continuation: CheckedContinuation<UInt16, Never>) in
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
            return (listener, try #require(port == 0 ? nil : port), ended)
        }

        @Test func theSessionAnswersTheQueryWithItsDeviceAndEnds() async throws {
            let (listener, port, ended) = try await share(of: wiredUDID)
            defer { listener.cancel() }
            let peer = WiredPeer(host: "127.0.0.1")
            #expect(await peer.sharedUDID(port: port) == wiredUDID)
            #expect(try await eventually {
                ended.value == 1
            }) // the asking side closed: nothing is left open
            #expect(await peer.sharedUDID(port: port) == wiredUDID) // each query is its own session
        }

        @Test func aSessionWithoutAUsableUDIDAnswersNothing() async throws {
            let (listener, port, ended) = try await share(of: "../../pair-record")
            defer { listener.cancel() }
            let began = Date()
            #expect(await WiredPeer(host: "127.0.0.1").sharedUDID(port: port) == nil)
            #expect(Date().timeIntervalSince(began) < 5) // closed by the session, not the asker's 6 s limit
            #expect(ended.value == 1)
        }

        @Test func noShareListeningAnswersNothing() async throws {
            let (listener, port, _) = try await share(of: wiredUDID)
            listener.cancel()
            #expect(try await eventually {
                listener.state == .cancelled
            })
            #expect(await WiredPeer(host: "127.0.0.1").sharedUDID(port: port) == nil)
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
    #expect(CLI.doctorPath(entry(.waiting, udid: nil, peer: peer)) == .usb(peer)) // no UDID learned yet
    #expect(CLI.doctorPath(entry(.ready, udid: wiredUDID, peer: peer)) == .usb(peer))
    #expect(CLI.doctorPath(entry(.error, udid: nil, peer: peer)) == .usb(peer))
    #expect(CLI.doctorPath(entry(.ready, udid: wiredUDID, peer: nil)) == .vpn)
    #expect(CLI.doctorPath(entry(.local, udid: wiredUDID, peer: nil)) == .onThisWiFi)
    #expect(CLI.doctorPath(nil) == .vpn)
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
    let share = WiredShare(localIP: "100.64.0.1", allowedIP: "100.64.0.2", endpoint: there,
                           discover: {
                               answers.withLock {
                                   $0.removeFirst()
                               }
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
