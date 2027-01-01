import Foundation
import Network
import Testing
@testable import RoamRun

// MARK: - Home / away rules (regressions from real runs)

private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

/// Holds whoever waits until it is opened.
private actor HeldUntilOpened {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false

    func wait() async {
        if opened {
            return
        }
        await withCheckedContinuation {
            continuation = $0
        }
    }

    func open() {
        opened = true
        continuation?.resume()
        continuation = nil
    }
}

extension TimingSensitive.RelayOnLocalhost {
    /// A rename while start() still looks for the device's address is kept, with the address it found.
    @MainActor @Test func aRenameWhileTheAddressIsLookedUpIsKept() async {
        let dir = scratchDir(), record = FakeRecord(), watcher = FakeWatcher()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gate = HeldUntilOpened(), checks = Counter()
        var p = inertProfile("Before")
        p.providerHostName = "phone"
        var env = inertEnv(record: record, watcher: watcher)
        env.checkTCP = { _, _, _ in
            checks.bump()
            await gate.wait()
            return .unreachable
        }
        env.listDevices = {
            [MeshDevice(id: "phone", name: "phone", os: "iOS", ips: ["127.0.0.2"], online: true)]
        }
        env.answers = { _, _ in
            .answered
        }
        let bridge = ProxyBridge(profile: p, statusDir: dir, statusLive: { _ in
            true
        }, env: env)
        defer { bridge.stop() }
        var saved: DeviceProfile?
        bridge.onProfileChange = {
            saved = $0
        }
        let pending = Task {
            await bridge.start(.manual)
        }
        #expect(await eventuallyOnMain {
            checks.value == 1
        })
        bridge.rename("After")
        await gate.open()
        await pending.value
        #expect(bridge.status == .waiting && bridge.profile.providerIP == "127.0.0.2")
        #expect(bridge.profile.displayName == "After" && saved?.displayName == "After")
        #expect(saved?.providerIP == "127.0.0.2")
    }

    /// The tunnel port a device reported stays its own when another device's next window covers it.
    @MainActor @Test func aReportedTunnelPortIsntTakenByAnotherDevicesLookahead() async throws {
        var other = inertProfile("B")
        other.providerIP = "127.0.0.2"
        let a = Rig(inertProfile("A")), b = Rig(other)
        b.world.answering = ["127.0.0.2"]
        defer { a.done()
            b.done()
        }
        await a.bridge.start(.manual)
        await b.bridge.start(.manual)
        let base = freeBase(in: 30000 ... 31999, count: 40)
        a.bridge.onTunnelPortDiscovered(base, localIP: "127.0.0.1")
        try #require(await eventuallyOnMain {
            a.bridge.tunnelRelayPorts.count == 17 && a.bridge.bindsInFlight == 0
        })
        b.bridge.onTunnelPortDiscovered(base + 5, localIP: "127.0.0.1")
        try #require(await eventuallyOnMain {
            b.bridge.tunnelRelayPorts.count == 17 && b.bridge.bindsInFlight == 0
        })
        #expect(!a.bridge.tunnelRelayPorts.contains(base + 5))
        // A retries on its next port while B's tunnel is still idle.
        a.bridge.onTunnelPortDiscovered(base + 1, localIP: "127.0.0.1")
        try #require(await eventuallyOnMain {
            a.bridge.tunnelRelayPorts.contains(base + 17) && a.bridge.bindsInFlight == 0
        })
        #expect(b.bridge.tunnelRelayPorts.contains(base + 5))
        #expect(!a.bridge.tunnelRelayPorts.contains(base + 5))
        // A's own device then reports that very port: the newest report wins.
        a.bridge.onTunnelPortDiscovered(base + 5, localIP: "127.0.0.1")
        #expect(await eventuallyOnMain {
            a.bridge.tunnelRelayPorts.contains(base + 5) && a.bridge.bindsInFlight == 0
        })
        #expect(!b.bridge.tunnelRelayPorts.contains(base + 5))
    }
}

/// Tunnel ports found faster than their relays open: the windows passed by give way to the newest.
@MainActor @Test func aBurstOfTunnelPortsKeepsTheNewestWindow() async {
    let rig = Rig()
    defer { rig.done() }
    await rig.bridge.start(.manual)
    let base = freeBase(in: 39_000 ... 39_600, count: 200) // above the bridges' bands (Ports), under the relays' own
    for offset in [0, 50, 100, 150] {
        rig.bridge.onTunnelPortDiscovered(base + UInt16(offset), localIP: "127.0.0.1")
    }
    let newest = base + 150
    #expect(await eventuallyOnMain {
        rig.bridge.tunnelRelayPorts.contains(newest)
    })
    #expect(rig.bridge.tunnelRelayPorts.isSubset(of: Set((newest - 32) ... (newest + 16))))
}

/// Waiting with its old address silent: Tailscale's name for the device is looked up, and another
/// address under it fails the bridge, so that the retry moves it there.
@MainActor @Test func aWaitingBridgeFollowsItsNameToANewAddress() async {
    var p = inertProfile("iPhone")
    p.providerHostName = "iphone"
    let rig = Rig(p)
    defer { rig.done() }
    await rig.bridge.start(.manual)
    #expect(rig.bridge.status == .waiting)
    rig.world.answering = ["127.0.0.2"]
    rig.world.advertAnswers = true
    rig.world.peers = [MeshDevice(id: "1", name: "iphone", os: "iOS", ips: ["127.0.0.2"], online: true)]
    for n in 1 ... 2 {
        rig.world.now += 61
        rig.bridge.tick()
        #expect(rig.record.renewed == n)
    }
    rig.world.now += 61
    rig.bridge.tick()
    #expect(await eventuallyOnMain {
        rig.bridge.status == .error
    })
    await rig.bridge.start(.retry)
    #expect(rig.bridge.status == .waiting && rig.bridge.profile.providerIP == "127.0.0.2")
}

/// The name given to another device while this one, renamed, keeps its address: it didn't move, it sleeps.
@MainActor @Test func aWaitingBridgeStaysWhereItsAddressIsStillAPeers() async {
    var p = inertProfile("iPhone")
    p.providerHostName = "iphone"
    let rig = Rig(p)
    defer { rig.done() }
    await rig.bridge.start(.manual)
    rig.world.answering = ["127.0.0.2"] // its own port silent, asleep
    rig.world.peers = [
        MeshDevice(id: "1", name: "iphone-1", os: "iOS", ips: [p.providerIP], online: false),
        MeshDevice(id: "2", name: "iphone", os: "iOS", ips: ["127.0.0.2"], online: true),
    ]
    for n in 1 ... 3 {
        rig.world.now += 61
        rig.bridge.tick()
        #expect(await eventuallyOnMain {
            rig.record.renewed == n
        })
    }
    #expect(rig.bridge.status == .waiting && rig.bridge.profile.providerIP == p.providerIP)
}

@Test func bridgingIgnoresAnAdvertLearnedBeforeLeaving() {
    // Learned at home at t0, bridge went active at t0+20 after leaving: not proof of home.
    let seen = (instance: "HOME-ADVERT", at: t0)
    #expect(HomeRule.bridgingAdvert(seen, activatedAt: t0 + 20, now: t0 + 40) == nil)
}

@Test func bridgingUsesAnAdvertSeenSinceItWentActive() {
    let seen = (instance: "BACK-HOME", at: t0 + 30)
    #expect(HomeRule.bridgingAdvert(seen, activatedAt: t0 + 20, now: t0 + 40) == "BACK-HOME")
    #expect(HomeRule.bridgingAdvert(seen, activatedAt: t0 + 20, now: t0 + 200) == nil) // stale after 90s
}

@Test func standingAsideProbesAKnownNameButReconfirmsEveryFiveMinutes() {
    #expect(HomeRule.useCheapProbe(known: "A", lastFullCheck: t0, now: t0 + 60))
    #expect(!HomeRule.useCheapProbe(known: "A", lastFullCheck: t0, now: t0 + 301))
    #expect(!HomeRule.useCheapProbe(known: nil, lastFullCheck: t0, now: t0 + 60))
}

@Test func oneMissedCheckAtHomeDoesNotResume() {
    #expect(!HomeRule.shouldResume(awayTicks: 1))
    #expect(!HomeRule.shouldResume(awayTicks: 2))
}

@Test func leavingResumesAfterSeveralMissesWhateverCoreDeviceSays() {
    // No CoreDevice input at all: a just-closed bridge's link can't hold it back.
    #expect(HomeRule.shouldResume(awayTicks: 3))
}

@Test func homeRuleBoundaries() {
    #expect(HomeRule.bridgingAdvert(nil, activatedAt: t0, now: t0 + 10) == nil)
    #expect(HomeRule
        .bridgingAdvert((instance: "A", at: t0), activatedAt: t0, now: t0 + 10) == nil) // must be after going active
    #expect(HomeRule
        .bridgingAdvert((instance: "A", at: t0 + 1), activatedAt: t0, now: t0 + 91) == "A") // 90 s still counts
}

@Test func automaticInterfaceKeepsEn0() {
    #expect(InterfaceMonitor
        .pickLAN(chosen: nil, available: ["en0", "en1", "utun3"]) == "en0") // unchanged for everyone with en0
    #expect(InterfaceMonitor
        .pickLAN(chosen: "", available: ["en10", "en2", "utun3"]) == "en2") // e.g. a Mac mini on Ethernet
    #expect(InterfaceMonitor.pickLAN(chosen: "en5", available: ["en0"]) == "en5") // Settings wins
    #expect(InterfaceMonitor.pickLAN(chosen: nil, available: []) == "en0")
}

@Test func theBridgesOwnDetailIsSeparateFromTheLocalNetworkAdvice() {
    #expect(LocalNetwork.withoutAdvice("Opening relays") == "Opening relays")
    #expect(LocalNetwork.withoutAdvice(LocalNetwork.advice).isEmpty)
    #expect(LocalNetwork.withoutAdvice("Opening relays — " + LocalNetwork.advice) == "Opening relays")
}

@Test func aBlockedLocalNetworkAgesOutInsteadOfBeingCleared() {
    let now = Date.now
    #expect(!LocalNetwork.isDenied(last: nil, now: now))
    #expect(LocalNetwork.isDenied(last: now.addingTimeInterval(-5), now: now))
    #expect(!LocalNetwork.isDenied(last: now.addingTimeInterval(-300), now: now))
    let policyDenied = NWConnection.State.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)))
    #expect(LocalNetwork.isDenial(nil, policyDenied)) // a Bonjour name, path satisfied
    #expect(LocalNetwork.isDenial(.localNetworkDenied, .waiting(.posix(.ENETUNREACH))))
    #expect(!LocalNetwork.isDenial(nil, .waiting(.posix(.ECONNREFUSED))))
    #expect(!LocalNetwork.isDenial(nil, .waiting(.dns(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord)))))
}

@Test func aStatusCardSaysLocalNetworkIsBlockedOnlyForItsOwnRunningBridge() {
    #expect(LocalNetwork.shownOnCard(denied: true, status: .waiting, external: false))
    #expect(LocalNetwork.shownOnCard(denied: true, status: .ready, external: false))
    #expect(!LocalNetwork.shownOnCard(denied: false, status: .waiting, external: false))
    // Off: nothing looks for the device, and `roamrun status` says nothing of it.
    #expect(!LocalNetwork.shownOnCard(denied: true, status: .off, external: false))
    // On this Wi‑Fi: Tailscale's path may have said so while the LAN is blocked.
    #expect(LocalNetwork.shownOnCard(denied: true, status: .local, external: false))
    // A `roamrun up` bridge's detail carries the advice itself.
    #expect(!LocalNetwork.shownOnCard(denied: true, status: .waiting, external: true))
}

@MainActor @Test func aStartStoppedWhileItAwaitedDoesntPutTheBridgeBack() {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let bridge = ProxyBridge(profile: profile("iPhone"), statusDir: dir)
    let started = bridge.generation
    bridge.stop() // Stop pressed while relocate() waited on Tailscale
    #expect(!bridge.step("Looking for the port", gen: started))
    #expect(bridge.state == .off)
    #expect(StatusFile.read(in: dir, live: { _ in
        true
    })
    .isEmpty) // and it doesn't hold the device
    // The current start still reports its progress.
    #expect(bridge.step("Looking for the port", gen: bridge.generation))
    #expect(bridge.state == .starting("Looking for the port"))
    bridge.stop()
}

/// The table agreed before `Link` was written: every row is a case the reviews found.
/// (from, control open, heard, control gone for, probe, keep on cellular) → to
private let linkT0 = Date(timeIntervalSince1970: 1_000)
private let linkTable: [(String, Link, Bool, Bool, TimeInterval, Link.Probe?, Bool, Link)] = [
    ("control open, from anywhere", .waiting, true, false, 0, nil, false, .wifi),
    ("control back while paused", .paused(since: linkT0), true, true, 0, nil, false, .wifi),
    ("a Wi‑Fi flap", .wifi, false, true, 1, nil, false, .wifi),
    ("control just closed, device quiet", .wifi, false, false, 2, nil, false, .wifi),
    ("control gone 5 s, device quiet", .wifi, false, false, 5, nil, false, .waiting),
    ("cellular, device gone quiet", .cellular, false, false, 60, nil, true, .waiting),
    ("port answers: Wi‑Fi without a control channel", .wifi, false, true, 40, .answers, false, .wifi),
    ("port answers again after cellular", .cellular, false, true, 90, .answers, true, .wifi),
    (
        "port silent, Tailscale reaches it, setting off",
        .wifi,
        false,
        true,
        40,
        .silentReachable,
        false,
        .paused(since: linkT0)
    ),
    ("port silent, Tailscale reaches it, setting on", .wifi, false, true, 40, .silentReachable, true, .cellular),
    ("Tailscale can't reach it: never cellular", .wifi, false, true, 40, .unreachable, false, .wifi),
    ("waiting for the probe, no answer yet", .wifi, false, true, 40, nil, false, .wifi),
    ("setting turned off while on cellular", .cellular, false, true, 90, nil, false, .paused(since: linkT0)),
    (
        "paused: a redial is heard, setting on",
        .paused(since: linkT0 - 60),
        false,
        true,
        90,
        nil,
        true,
        .paused(since: linkT0 - 60)
    ),
    ("paused: device quiet", .paused(since: linkT0 - 60), false, false, 90, nil, false, .paused(since: linkT0 - 60)),
    (
        "paused: a probe that answers changes nothing either",
        .paused(since: linkT0 - 60),
        false,
        true,
        90,
        .answers,
        false,
        .paused(since: linkT0 - 60)
    ),
    ("cellular, setting off, device gone quiet: gone, not paused", .cellular, false, false, 90, nil, false, .waiting),
    (
        "waiting, heard, Tailscale can't reach it: still waiting",
        .waiting,
        false,
        true,
        45,
        .unreachable,
        false,
        .waiting
    ),
    ("heard again at exactly 30 s: wait for the probe", .waiting, false, true, 30, nil, false, .waiting),
    ("heard again just under 30 s", .waiting, false, true, 29.9, nil, false, .wifi),
    (
        "paused: a probe result changes nothing, setting on",
        .paused(since: linkT0 - 60),
        false,
        true,
        90,
        .silentReachable,
        true,
        .paused(since: linkT0 - 60)
    ),
    ("heard again soon after a drop", .waiting, false, true, 10, nil, false, .wifi),
    ("heard again after a long silence: wait for the probe (B)", .waiting, false, true, 40, nil, false, .waiting),
    ("…and the probe says cellular", .waiting, false, true, 45, .silentReachable, true, .cellular),
    ("…or Wi‑Fi", .waiting, false, true, 45, .answers, false, .wifi),
]

@Test(arguments: linkTable.indices)
func linkFollowsTheTable(_ row: Int) {
    let (name, from, open, heard, gone, probe, keep, to) = linkTable[row]
    let got = Link.next(from, .init(controlOpen: open, heard: heard, controlGoneFor: gone, probe: probe,
                                    keepOnCellular: keep, now: linkT0))
    #expect(got == to, "\(name): \(from) → \(got), expected \(to)")
}

/// Cellular needs a device the mesh still reaches. Only Tailscale can be pinged; with a
/// Manual IP mesh, the device's own bytes on the tunnel stand in — or a device on cellular
/// behind any other VPN would read as unreachable, and never be paused.
@Test func aSilentPortOnAnyMeshStillCountsAsReachedWhenTheDeviceTalks() async {
    let pinged = Counter()
    #expect(await ProxyBridge.stillReached(tailscale: false, heardJustNow: true, ping: {
        pinged.bump()
        return .noPong
    }))
    #expect(!(await ProxyBridge.stillReached(tailscale: false, heardJustNow: false, ping: {
        pinged.bump()
        return .pong
    })))
    #expect(pinged.value == 0) // Manual IP: never a tailscale ping
    #expect(await ProxyBridge.stillReached(tailscale: true, heardJustNow: false, ping: {
        .pong
    }))
    #expect(!(await ProxyBridge.stillReached(tailscale: true, heardJustNow: true, ping: {
        .noPong
    })))
    // A ping that couldn't run (no CLI, it hung) says nothing: the device's bytes decide (2b: F2).
    #expect(await ProxyBridge.stillReached(tailscale: true, heardJustNow: true, ping: {
        .couldNotRun("no tailscale CLI")
    }))
    #expect(!(await ProxyBridge.stillReached(tailscale: true, heardJustNow: false, ping: {
        .couldNotRun("no tailscale CLI")
    })))
}

/// Paused on cellular, the stuck-renewal path never looks for the device elsewhere, however
/// long: before, after 30 minutes it scanned (over cellular, finding nothing) and failed.
@Test func pausedOnCellularNeverRelocates() {
    #expect(HomeRule.relocatesWhenStuck(renewals: 3, paused: false))
    #expect(!HomeRule.relocatesWhenStuck(renewals: 2, paused: false))
    #expect(!HomeRule.relocatesWhenStuck(renewals: 3, paused: true))
    #expect(!HomeRule.relocatesWhenStuck(renewals: 300, paused: true))
}

/// Last seen on cellular, a start doesn't scan over cellular for a port it won't find;
/// back on Wi‑Fi, or Start, it does again (2b review).
@MainActor @Test func aDeviceLastSeenOnCellularIsntScannedFor() async {
    let rig = Rig()
    defer { rig.done() }
    rig.bridge.memory.onCellular = true
    rig.world.answering = []
    rig.world.ping = .pong
    await rig.bridge.start(.retry)
    #expect(rig.world.scans == 0 && rig.bridge.status == .error)
    await rig.bridge.start(.manual) // a person asked: look
    #expect(rig.world.scans == 1 && !rig.bridge.memory.onCellular)
}

/// Fruitless scans in a row on one endpoint wait longer each time, up to an hour; another endpoint
/// (a new Tailscale address) starts again at 10 minutes. Device control's own searches wait up to a day.
@MainActor @Test func theScanWaitGrowsOnOneEndpointOnly() {
    let m = DeviceMemory()
    let now = Date(timeIntervalSince1970: 0)
    #expect(m.scanFoundNothing(on: "a:1", now: now) == 600)
    #expect(m.scanFoundNothing(on: "a:1", now: now) == 2400)
    #expect(m.scanFoundNothing(on: "a:1", now: now) == 3600)
    #expect(m.scanFoundNothing(on: "a:1", now: now) == 3600)
    #expect(m.scanFoundNothing(on: "b:1", now: now) == 600)
    #expect(DeviceMemory.scanWait(afterMisses: 9) == 86400)
}

/// "Last seen on cellular" ends where Wi‑Fi is proved: standing aside on this Mac's Wi‑Fi,
/// and with another device's memory (2b review).
@MainActor @Test func standingAsideOrAnotherDeviceForgetsCellular() async {
    let rig = Rig()
    defer { rig.done() }
    rig.bridge.memory.onCellular = true
    let endpoint = "\(rig.bridge.profile.providerIP):\(rig.bridge.profile.remotePairingPort)"
    rig.bridge.memory.scanFoundNothing(on: endpoint, now: rig.world.now)
    rig.world.onLAN = true
    await rig.bridge.start(.retry)
    #expect(rig.bridge.status == .local && !rig.bridge.memory.onCellular)
    #expect(!rig.bridge.memory.scansPaused(of: endpoint, now: rig.world.now)) // its port may move meanwhile
    let m = DeviceMemory()
    m.adopt("00008130-000D00000000D004")
    m.onCellular = true
    m.adopt("00008101-000A00000000A001")
    #expect(!m.onCellular)
}

/// The status log follows what `status` says, change by change.
@MainActor @Test func eachStatusChangeIsSaidOnce() async {
    let rig = Rig()
    defer { rig.done() }
    #expect(rig.bridge.lastSaid == "off")
    rig.world.onLAN = true
    await rig.bridge.start(.retry)
    #expect(rig.bridge.status == .local && rig.bridge.lastSaid == "local")
    rig.bridge.stop()
    #expect(rig.bridge.lastSaid == "off")
    #expect(ProxyBridge.said(.ready, .cellular) == "ready/cellular" && ProxyBridge.said(.waiting, nil) == "waiting")
}

enum AfterReady: String, CaseIterable { case cellular, paused, stopped, helperDied }

/// From Ready on Wi‑Fi, the one line each change leaves — with what the relays showed
/// before it, and no "waiting" of teardown's own in between.
@MainActor @Test(arguments: AfterReady.allCases)
func whatFollowsReadyIsSaidAsOneChange(_ c: AfterReady) async {
    let rig = Rig()
    defer { rig.done() }
    var lines: [String] = []
    rig.bridge.onStatusLine = {
        lines.append($0)
    }
    await rig.bridge.start(.manual)
    rig.watcher.subscribers[rig.id]?.onPort(rig.bridge.profile.remotePairingPort + 2, "127.0.0.1")
    // Not all 17 of the window, necessarily: a parallel test's bridge may hold one of the ports.
    #expect(await eventuallyOnMain {
        rig.bridge.bindsInFlight == 0 && !rig.bridge.tunnelRelayPorts.isEmpty
    })
    let relays = rig.bridge.tunnelRelayPorts.count
    rig.bridge.setLinkForTests(.wifi)
    #expect(rig.bridge.status == .ready && lines.last?.contains("waiting -> ready/wifi") == true)
    lines = []
    switch c {
    case .cellular: rig.bridge.setLinkForTests(.cellular)
    case .paused: rig.bridge.setLinkForTests(.paused(since: rig.world.now))
    case .stopped: rig.bridge.stop()
    case .helperDied: rig.watcher.subscribers[rig.id]?.onExit("log stream exited")
    }
    let to = switch c {
    case .cellular: "ready/cellular"
    case .paused: "waiting/cellular"
    case .stopped: "off"
    case .helperDied: "error"
    }
    #expect(lines.count == 1, "\(c): \(lines)")
    #expect(lines.first?.contains("ready/wifi -> \(to) ") == true, "\(c): \(lines)")
    #expect(lines.first?.contains("of \(relays) tunnel relays") == true, "\(c): \(lines)") // as they were before it
}

/// A new address that doesn't answer at the known port: scanned (it pings), and taken only
/// with the port the scan found there; a scan that finds nothing keeps the old address.
@MainActor @Test(arguments: [true, false])
func aNewAddressAndPortAreFoundTogether(scanFinds: Bool) async {
    var p = inertProfile("iPhone")
    p.providerHostName = "iphone"
    let rig = Rig(p)
    defer { rig.done() }
    rig.world.answering = []
    rig.world.advertAnswers = false
    rig.world.ping = .pong
    let found = rig.bridge.profile.remotePairingPort + 20 // in this rig's own band
    rig.world.scan = scanFinds ? .found(found) : .notFound
    rig.world.peers = [MeshDevice(id: "1", name: "iphone", os: "iOS", ips: ["127.0.0.2"], online: true)]
    var saved: DeviceProfile?
    rig.bridge.onProfileChange = {
        saved = $0
    }
    await rig.bridge.start(.manual)
    #expect(rig.world.scannedHost == "127.0.0.2") // the new address is what was scanned
    if scanFinds {
        #expect(saved?.providerIP == "127.0.0.2" && saved?.remotePairingPort == found)
    } else {
        #expect(saved == nil && rig.bridge.profile.providerIP == "127.0.0.1")
    }
}

/// This Mac's Tailscale couldn't be asked twice in a row: the status says so, rather than
/// leaving it to read as the device's fault (2c: F34).
@MainActor @Test func aPingThatCantRunTwiceIsSaidInTheStatus() async {
    let rig = Rig()
    defer { rig.done() }
    rig.world.answering = []
    rig.world.ping = .couldNotRun("failed to connect to local Tailscale daemon")
    await rig.bridge.start(.manual)
    #expect(!(rig.entry()?.detail.contains("Tailscale on this Mac") ?? true)) // once: could be a blip
    await rig.bridge.start(.manual)
    #expect(rig.entry()?.detail.contains("Tailscale on this Mac couldn't be asked") == true)
    rig.world.ping = .noPong
    await rig.bridge.start(.manual)
    #expect(!(rig.entry()?.detail.contains("Tailscale on this Mac") ?? true))
    // Recovered with no ping made (the device answered straight away): no stale message.
    rig.world.ping = .couldNotRun("failed to connect to local Tailscale daemon")
    await rig.bridge.start(.manual)
    await rig.bridge.start(.manual)
    rig.world.answering = ["127.0.0.1"]
    await rig.bridge.start(.manual)
    #expect(rig.bridge.status == .waiting && !(rig.entry()?.detail.contains("Tailscale on this Mac") ?? true))
}

/// Recovered at a new address after two pings that couldn't run: the count starts over, so a
/// later error for another reason doesn't carry the stale Mac-side message (2c review).
@MainActor @Test func aRecoveryAtANewAddressClearsTheMacSideCount() async {
    var p = inertProfile("iPhone")
    p.providerHostName = "iphone"
    let rig = Rig(p)
    defer { rig.done() }
    rig.world.answering = []
    rig.world.ping = .couldNotRun("failed to connect to local Tailscale daemon")
    await rig.bridge.start(.manual)
    await rig.bridge.start(.manual)
    #expect(rig.entry()?.detail.contains("Tailscale on this Mac") == true)
    rig.world.peers = [MeshDevice(id: "1", name: "iphone", os: "iOS", ips: ["127.0.0.2"], online: true)]
    rig.world.advertAnswers = true // RemotePairing answers at the new address
    await rig.bridge.start(.manual)
    #expect(rig.bridge.status == .waiting)
    rig.bridge.fail("something else")
    #expect(!(rig.entry()?.detail.contains("Tailscale on this Mac") ?? true))
}

/// A status write that failed is made again on the next tick, as things are then (2c: F39).
@MainActor @Test func aFailedStatusWriteIsMadeAgain() async throws {
    let rig = Rig()
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rig.dir.path)
        rig.done()
    }
    await rig.bridge.start(.manual)
    try FileManager.default.removeItem(at: rig.dir.appendingPathComponent("status.lock"))
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rig.dir.path)
    try #require(!FileManager.default.isWritableFile(atPath: rig.dir.path)) // not running as root
    rig.bridge.fail("the device went away")
    #expect(rig.bridge.statusWritePending)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rig.dir.path)
    rig.bridge.retryStatusWriteIfPending()
    #expect(!rig.bridge.statusWritePending)
    #expect(rig.entry()?.state == BridgeStatus.error.rawValue)
}

/// While bridging, the 10 s home check asks Tailscale's path (a ping) once a minute at
/// most; in between it doesn't stand aside on that score (2b: F32/F4).
@MainActor @Test func theBridgingHomeCheckPingsOnceAMinute() async {
    let rig = Rig()
    defer { rig.done() }
    await rig.bridge.start(.manual)
    #expect(rig.world.pathChecks == 1) // starting always looks
    for _ in 0 ..< 12 { // two minutes of 10 s ticks
        rig.world.now += 10
        rig.bridge.tick()
        #expect(await eventuallyOnMain {
            !rig.bridge.checkingHomeForTests
        }) // its check ran
    }
    #expect(rig.world.pathChecks == 3, "\(rig.world.pathChecks)") // at 60 s and 120 s
}

// MARK: - A bridge with nothing real behind it (BridgeEnv)

/// Stands in for the shared remotepairingd watcher: the test feeds its subscriber.
@MainActor private final class FakeWatcher {
    var subscribers: [UUID: TunnelCoordinator.Subscriber] = [:]
}

/// Every field replaced: a bridge on this env runs no tool and reads no setting. Its relays
/// are real, listening on 127.0.0.1, but nothing is told to connect to them.
/// The device answers on its port unless `reachable` says otherwise.
@MainActor private func inertEnv(record: FakeRecord, watcher: FakeWatcher, reachable: Bool = true,
                                 now: @escaping @Sendable () -> Date = {
                                     .now
                                 }) -> BridgeEnv
{
    var e = BridgeEnv()
    e.now = now
    e.relayClock = {
        Relay.continuousNow()
    }
    e.lanIPv4 = {
        "127.0.0.1"
    }
    e.keepOnCellular = {
        false
    }
    e.cliRunning = {
        false
    }
    e.localNetworkDenied = {
        false
    }
    e.checkTCP = { _, _, _ in
        reachable ? .answered : .unreachable
    }
    e.checkWiredTCP = { _, _, _ in
        reachable
    }
    e.findRemotePairingPort = { _, _ in
        .notFound
    }
    e.answers = { _, _ in
        .unreachable
    }
    e.isOnLAN = { _ in
        false
    }
    e.warmUp = { _ in
        Proc.Result(status: 0, out: "", err: "")
    }
    e.ping = { _ in
        .noPong
    }
    e.listDevices = {
        []
    }
    e.recentAdvert = { _, _ in
        nil
    }
    e.killOrphanedHelpers = {
        0
    }
    e.subscribe = { id, s in
        watcher.subscribers[id] = s
        return true
    }
    e.unsubscribe = { id in
        watcher.subscribers[id] = nil
    }
    e.makeRecord = {
        record
    }
    e.postClaim = { _ in }
    e.listenForClaims = {}
    return e
}

@MainActor @Test func aBridgeRunsEndToEndOnAnInertEnv() async {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let record = FakeRecord(), watcher = FakeWatcher()
    let p = inertProfile("iPhone")
    let bridge = ProxyBridge(profile: p, statusDir: dir, statusLive: { _ in
        true
    },
    env: inertEnv(record: record, watcher: watcher))
    defer { bridge.stop() }
    await bridge.start(.manual)
    #expect(bridge.state.isActive)
    #expect(record.registered == 1)
    #expect(watcher.subscribers[p.id] != nil)
    // The watcher says remotepairingd resolved our record: the UDID is learned.
    watcher.subscribers[p.id]?.onDevice(p.instanceName, "00008130-000D00000000D004")
    #expect(bridge.udid == "00008130-000D00000000D004")
    bridge.tick()
    #expect(bridge.status == .waiting) // no control channel through it
    bridge.stop()
    #expect(record.stopped >= 1)
    #expect(watcher.subscribers[p.id] == nil)
    #expect(StatusFile.read(in: dir, live: { _ in
        true
    })[p.id] == nil)
}

@MainActor @Test func socksBridgeUsesOneProxyForRemoteProbesAndLeavesBonjourLocal() async throws {
    guard #available(macOS 14, *) else { return }
    var p = profile("Phone", host: "phone")
    p.udid = "00008130-000D00000000D004"
    p.providerIP = "192.0.2.1"
    p.socks = SOCKSSettings(host: "proxy.invalid", port: 1080)
    let rig = Rig(p)
    defer { rig.done() }
    let w = rig.world
    w.advert = "nearby"
    w.peers = [MeshDevice(id: "phone", name: "phone", os: "iOS", ips: ["192.0.2.2"], online: true)]
    w.ping = .pong
    await rig.bridge.start(.manual)
    #expect(rig.bridge.status == .error && rig.bridge.profile.providerIP == p.providerIP)
    #expect(w.scannedHost == "192.0.2.2")
    #expect(w.localProbes == 1 && w.probes.count == 3)
    let route = try #require(w.probes.first)
    #expect(w.probes.allSatisfy {
        $0 === route
    })
}

@MainActor @Test(arguments: [true, false])
func socksLoginRejectionStopsScansAndRetries(duringScan: Bool) async {
    guard #available(macOS 14, *) else { return }
    var p = profile("Phone")
    p.providerIP = "192.0.2.1"
    p.socks = SOCKSSettings(host: "proxy.invalid", port: 1080)
    let rig = Rig(p)
    defer { rig.done() }
    rig.world.ping = .pong
    rig.world.rejectProxyLogin = !duringScan
    rig.world.scan = .authenticationFailed
    await rig.bridge.start(.manual)
    #expect(rig.entry()?.detail == SOCKSError.authenticationFailed && !rig.bridge.autoRetry)
    #expect(rig.world.scans == (duringScan ? 1 : 0))
    await rig.bridge.start(.retry)
    #expect(rig.world.portChecks == 1)
    rig.world.rejectProxyLogin = false
    rig.world.answering.insert(p.providerIP)
    await rig.bridge.start(.manual)
    #expect(rig.bridge.state.isActive && rig.bridge.autoRetry)
}

@MainActor @Test(arguments: [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed])
func socksKeychainRefusalWaitsForManualRetry(_ status: OSStatus) async throws {
    guard #available(macOS 14, *) else { return }
    var p = profile("Phone")
    p.providerIP = "192.0.2.1"
    p.socks = SOCKSSettings(host: "proxy.invalid", port: 1080, credentialID: UUID())
    let reads = Counter()
    let login = try JSONEncoder().encode(SOCKSLogin(username: "test", password: "fake"))
    let store = SOCKSKeychain(read: { _ in
        reads.bump()
        return reads.value == 1 ? (status, nil) : (errSecSuccess, login)
    })
    let rig = Rig(p, proxyKeychain: store)
    defer { rig.done() }
    rig.world.answering = [p.providerIP]
    await rig.bridge.start(.restore)
    #expect(rig.bridge.status == .error && rig.world.portChecks == 0)
    await rig.bridge.start(.retry)
    if status != errSecInteractionNotAllowed {
        #expect(!rig.bridge.autoRetry && reads.value == 1)
        let account = try #require(p.socks?.account(for: p.id))
        #expect(throws: SOCKSError.self) { try store.load(account) }
        #expect(reads.value == 1)
        await rig.bridge.start(.manual)
    }
    #expect(rig.bridge.state.isActive && reads.value == 2)
}

@MainActor @Test func aBridgeWithNoLANAddressSaysSoOnAnInertEnv() async {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let record = FakeRecord(), watcher = FakeWatcher()
    var env = inertEnv(record: record, watcher: watcher)
    env.lanIPv4 = {
        nil
    }
    let bridge = ProxyBridge(profile: inertProfile("iPhone"), statusDir: dir, statusLive: { _ in
        true
    }, env: env)
    defer { bridge.stop() }
    await bridge.start(.manual)
    #expect(bridge.status == .error)
    #expect(record.registered == 0)
}

@MainActor @Test(arguments: [true, false], [true, false])
func aWiredBridgeUsesOnlyItsSelectedUSBRoute(reachable: Bool, saved: Bool) async {
    let phoneA = "00008101-000A00000000A001"
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let record = FakeRecord(), watcher = FakeWatcher()
    var env = inertEnv(record: record, watcher: watcher)
    env.checkTCP = { _, _, _ in
        Issue.record("Probed the phone's VPN in USB mode")
        return .answered
    }
    env.answers = { _, _ in
        Issue.record("Checked Wi-Fi discovery in USB mode")
        return .answered
    }
    env.isOnLAN = { _ in
        Issue.record("Used Wi-Fi home detection in USB mode")
        return true
    }
    env.listDevices = {
        Issue.record("Tried to relocate onto the phone's VPN")
        return []
    }
    var p = inertProfile("Wired")
    p.socks = SOCKSSettings(host: "unused.invalid", port: 1080)
    let pairingPort = p.remotePairingPort
    env.checkWiredTCP = { peer, udid, port in
        #expect(peer.host == "127.0.0.1" && udid == phoneA && port == pairingPort)
        return reachable
    }
    p.udid = phoneA
    let peer = WiredPeer(host: "127.0.0.1")
    p.wiredPeer = saved ? peer : WiredPeer(host: "100.64.0.30") // --via goes before another saved route
    let bridge = ProxyBridge(profile: p, statusDir: dir, statusLive: { _ in
        true
    }, env: env, wiredPeer: saved ? nil : peer)
    defer { bridge.stop() }
    await bridge.start(.manual)
    #expect(bridge.state.isActive == reachable)
    #expect(record.registered == (reachable ? 1 : 0))
    #expect(StatusFile.read(in: dir, live: { _ in
        true
    })[p.id]?.wiredPeer == peer)
    if !reachable {
        guard case .error(let message) = bridge.state else { Issue.record("Expected a USB error")
            return
        }
        #expect(message.contains("USB via") && message.contains("keep USB sharing on that Mac"))
    }
}

/// A USB Mac's share, faked: the device it serves, which the test changes, and what it was
/// asked. Read from the env's closures, but never while the test writes it.
private final class FakeShare: @unchecked Sendable {
    var now = t0
    var device: String?
    /// The RemotePairing port it finds on USB; `open`: the one it relays to (nil: any).
    var pairingPort: UInt16?
    var open: UInt16?
    var asked = 0
    /// Asked for its RemotePairing port.
    var portAsks = 0
    var checked: [String] = []
    var pinged: [String] = []
    /// Written off the main actor while the test looks: under a lock.
    private let lock = NSLock()
    private var warmUps: [String] = []
    var warmedUp: [String] {
        lock.withLock {
            warmUps
        }
    }

    func warmUp(_ udid: String) {
        lock.withLock {
            warmUps.append(udid)
        }
    }
}

/// A bridge over USB on a faked share. `udid`: saved with the profile; `known`: learned earlier.
@MainActor private final class WiredRig {
    let share = FakeShare(), record = FakeRecord(), watcher = FakeWatcher()
    let dir = scratchDir()
    let bridge: ProxyBridge
    var saved: [String] = []

    init(sharing device: String?, udid: String? = nil, known: String? = nil) {
        share.device = device
        var env = inertEnv(record: record, watcher: watcher)
        let share = share
        env.now = {
            share.now
        }
        env.askWiredUDID = { _ in
            share.asked += 1
            return share.device
        }
        env.askWiredShare = { _ in
            share.portAsks += 1
            return share.device.map {
                WiredAnswer(udid: $0, pairingPort: share.pairingPort)
            }
        }
        // As the share: it takes a request for the device it serves, and no other.
        env.checkWiredTCP = { _, udid, port in
            share.checked.append(udid)
            return udid == share.device && share.open.map {
                $0 == port
            } ?? true
        }
        env.ping = { ip in
            share.pinged.append(ip)
            return .pong
        }
        env.warmUp = { udid in
            share.warmUp(udid)
            return Proc.Result(status: 0, out: "", err: "")
        }
        var p = inertProfile("No UDID")
        p.udid = udid
        bridge = ProxyBridge(profile: p, statusDir: dir, statusLive: { _ in
            true
        }, env: env, memory: DeviceMemory(udid: known), wiredPeer: WiredPeer(host: "127.0.0.1"))
        bridge.onUDID = { [unowned self] in
            self.saved.append($0)
        }
    }

    /// remotepairingd resolves the bridge's record to `udid`, as this start's watcher hears it.
    func sight(_ udid: String) {
        watcher.subscribers[bridge.profile.id]?.onDevice(bridge.profile.instanceName, udid)
    }

    func done() {
        bridge.stop()
        try? FileManager.default.removeItem(at: dir)
    }
}

private let wiredPad = "00008132-000A00000000A001", wiredPhone = "00008150-000B00000000B002"

/// A device saved without a UDID: the share says which device it serves, the check and the
/// relays ask for that one, and it is saved only once remotepairingd names the same device from
/// this Mac's pairing. From then on it is the device's own: the share isn't asked again.
@MainActor @Test func aWiredBridgeWithoutAUDIDLearnsItFromTheShare() async {
    let rig = WiredRig(sharing: wiredPad)
    defer { rig.done() }
    await rig.bridge.start(.manual)
    #expect(rig.bridge.state.isActive)
    #expect(rig.share.asked == 1 && rig.share.checked == [wiredPad])
    #expect(rig.bridge.relayUDIDsForTests == [wiredPad])
    #expect(rig.saved.isEmpty && rig.bridge.udid == nil) // the share's word alone isn't saved
    // Nor does it get a tunnel: with a control channel open, the bridge still isn't ready.
    let tunnel = freeBase(in: 39700 ... 39990)
    rig.bridge.setLinkForTests(.wifi)
    rig.bridge.onTunnelPortDiscovered(tunnel, localIP: "127.0.0.1")
    #expect(rig.bridge.coveredPortsForTests.count == 1 && rig.bridge.status == .preparing)
    rig.sight(wiredPad.lowercased()) // as remotectl and the log may spell it
    #expect(rig.saved == [wiredPad.lowercased()] && rig.bridge.udid == wiredPad.lowercased())
    #expect(rig.bridge.state.isActive)
    rig.bridge.onTunnelPortDiscovered(tunnel, localIP: "127.0.0.1")
    #expect(await eventuallyOnMain {
        rig.bridge.tunnelRelayPorts.count == 17 && rig.bridge.bindsInFlight == 0
    })
    #expect(rig.bridge.relayUDIDsForTests == Array(repeating: wiredPad, count: 18))
    #expect(rig.bridge.status == .ready)
    #expect(await eventuallyOnMain {
        rig.share.warmedUp.first == wiredPad.lowercased()
    })
    // Confirmed: whatever the share says later, this bridge asks for the device it learned.
    rig.share.device = wiredPhone
    rig.bridge.stop()
    await rig.bridge.start(.manual)
    #expect(rig.share.asked == 1 && rig.share.checked == [wiredPad, wiredPad])
    #expect(rig.bridge.status == .error && rig.bridge.autoRetry) // unavailable, as the share refuses it
    rig.share.device = wiredPad
    await rig.bridge.start(.manual)
    #expect(rig.share.asked == 1 && rig.bridge.relayUDIDsForTests == [wiredPad])
    #expect(rig.saved == [wiredPad.lowercased()])
}

/// After a restart the device advertises RemotePairing on another port: the share finds it on
/// USB, and the bridge takes it from there instead of scanning the device's VPN address. The profile
/// stays as it is: its port is the one the device answers on by itself.
@MainActor @Test func aUSBBridgeTakesTheRemotePairingPortItsShareFinds() async {
    let rig = WiredRig(sharing: wiredPad, udid: wiredPad)
    defer { rig.done() }
    rig.bridge.onProfileChange = { _ in
        Issue.record("saved")
    }
    let saved = rig.bridge.profile
    let moved = saved.remotePairingPort &+ 7
    rig.share.pairingPort = moved
    rig.share.open = moved
    await rig.bridge.start(.manual)
    #expect(rig.bridge.state.isActive)
    #expect(rig.bridge.pairingPort == moved && rig.bridge.profile == saved)
    #expect(rig.share.checked.count == 2) // the saved port, then the one found
    guard case .active(let local, _) = rig.bridge.state else { return }
    #expect(local >= moved && local <= moved + 20) // the control relay is that port's
}

/// A bridge set up anew knows only the saved port, which the share refuses. Waiting out a long retry, it
/// asks the share, so it comes back as soon as that is there again.
@MainActor @Test func aUSBBridgeWaitingToRetryAsksItsShareForThePort() async {
    let rig = WiredRig(sharing: wiredPad, udid: wiredPad)
    defer { rig.done() }
    let moved = rig.bridge.profile.remotePairingPort &+ 7
    rig.share.open = 1 // the cable is out
    await rig.bridge.start(.manual)
    #expect(rig.bridge.status == .error)
    rig.share.pairingPort = moved
    rig.share.open = moved
    let answered = await withCheckedContinuation { done in
        rig.bridge.lookForItsPort {
            done.resume(returning: $0)
        }
    }
    #expect(answered && rig.bridge.pairingPort == moved)
}

/// Stuck over USB, the sharing Mac answers a ping whatever the device does: unplugged, or the
/// share stopped, the bridge keeps waiting. Only the share finding RemotePairing on another
/// port (a restart) makes it look for the device again.
@MainActor @Test func aStuckUSBBridgeWaitsUnlessItsShareFindsAnotherPort() async throws {
    let rig = WiredRig(sharing: wiredPad, udid: wiredPad)
    defer { rig.done() }
    let saved = rig.bridge.profile.remotePairingPort
    rig.share.pairingPort = saved
    await rig.bridge.start(.manual)
    #expect(rig.bridge.state.isActive)
    func stuck(times: Int) async {
        for _ in 0 ..< times {
            rig.share.now += 61
            rig.bridge.setLinkForTests(.waiting)
            rig.bridge.tick()
            await Task.yield()
        }
    }
    rig.share.open = 1 // the device no longer answers through the share
    let asked = rig.share.portAsks
    await stuck(times: 3)
    #expect(await eventuallyOnMain {
        rig.share.portAsks > asked
    })
    try await Task.sleep(for: .milliseconds(200))
    #expect(rig.bridge.state.isActive && rig.share.pinged.isEmpty)
    rig.share.device = nil // the share stopped
    await stuck(times: 3)
    try await Task.sleep(for: .milliseconds(200))
    #expect(rig.bridge.state.isActive && rig.share.pinged.isEmpty)
    rig.share.device = wiredPad
    rig.share.pairingPort = saved &+ 7
    await stuck(times: 3)
    #expect(await eventuallyOnMain {
        rig.bridge.status == .error
    })
    #expect(rig.share.pinged.isEmpty)
}

/// The share serves another device than this Mac's pairing names for the record. Once can be a
/// forged line or a hiccup: the second sighting, 20 s or more later, stops the bridge with the
/// reason. Neither UDID is saved, and no tunnel is asked for.
@MainActor @Test func aShareOfAnotherDeviceStopsTheBridgeOnItsSecondSighting() async {
    let rig = WiredRig(sharing: wiredPhone)
    defer { rig.done() }
    await rig.bridge.start(.manual)
    #expect(rig.bridge.state.isActive && rig.bridge.relayUDIDsForTests == [wiredPhone])
    rig.sight(wiredPad)
    #expect(rig.bridge.state.isActive && rig.bridge.autoRetry)
    rig.bridge.onTunnelPortDiscovered(freeBase(in: 39700 ... 39990), localIP: "127.0.0.1")
    #expect(rig.bridge.coveredPortsForTests.count == 1) // no tunnel to a device that may be another
    rig.share.now += 10
    rig.sight(wiredPad)
    #expect(rig.bridge.state.isActive) // the same announcement again
    rig.share.now += 301
    rig.sight(wiredPad)
    #expect(rig.bridge.state.isActive) // too long after: a first sighting again
    #expect(rig.saved.isEmpty && rig.bridge.udid == nil)
    rig.share.now += 20
    rig.sight(wiredPad)
    guard case .error(let said) = rig.bridge.state else { Issue.record("Expected another device's error")
        return
    }
    #expect(said.contains("USB via 127.0.0.1 shares another device than No UDID"))
    #expect(rig.bridge.memory.block == .pairingLost && !rig.bridge.autoRetry)
    #expect(rig.saved.isEmpty && rig.bridge.udid == nil)
    try? await Task.sleep(for: .milliseconds(200)) // a warm-up would have begun by now
    #expect(rig.share.warmedUp.isEmpty)
}

/// One line naming another device, then the device the share serves: nothing came of the
/// first, and the UDID is saved once.
@MainActor @Test func oneSightingOfAnotherDeviceThanTheSharedOneIsNotBelieved() async {
    let rig = WiredRig(sharing: wiredPad)
    defer { rig.done() }
    await rig.bridge.start(.manual)
    rig.sight(wiredPhone)
    #expect(rig.bridge.state.isActive && rig.saved.isEmpty && rig.bridge.udid == nil)
    rig.share.now += 25
    rig.sight(wiredPad)
    #expect(rig.bridge.state.isActive && rig.saved == [wiredPad])
    rig.share.now += 25
    rig.sight(wiredPhone) // now the saved device's rule: a first sighting of another one
    #expect(rig.bridge.state.isActive && rig.saved == [wiredPad] && rig.bridge.udid == wiredPad)
}

/// The record's name belongs to another Mac's here: what is reported for it neither confirms the
/// device the share serves nor refutes it. Once the name is ours, it does.
@MainActor @Test func aTakenNameSaysNothingAboutTheSharedDevice() async {
    let rig = WiredRig(sharing: wiredPad)
    defer { rig.done() }
    await rig.bridge.start(.manual)
    let name = rig.bridge.profile.instanceName
    rig.record.onRegistered?("\(name) (2)")
    rig.sight(wiredPhone)
    rig.share.now += 25
    rig.sight(wiredPhone) // twice, as would stop it
    #expect(rig.bridge.state.isActive && rig.bridge.autoRetry)
    rig.sight(wiredPad)
    #expect(rig.saved.isEmpty && rig.bridge.udid == nil)
    rig.bridge.onTunnelPortDiscovered(freeBase(in: 39700 ... 39990), localIP: "127.0.0.1")
    #expect(rig.bridge.coveredPortsForTests.count == 1) // still not confirmed
    rig.record.onRegistered?(name)
    rig.sight(wiredPad)
    #expect(rig.saved == [wiredPad] && rig.bridge.udid == wiredPad)
}

/// Asked for again, a taken name isn't ours until dns-sd says so: "identity nil" reported for it in between,
/// at one renew and the next, is still the other record's. Nor does a channel that comes and goes put the asking off.
@MainActor @Test func aTakenNameStaysTakenThroughARenew() async {
    let rig = WiredRig(sharing: wiredPad)
    defer { rig.done() }
    await rig.bridge.start(.manual)
    let name = rig.bridge.profile.instanceName
    rig.record.onRegistered?("\(name) (2)")
    rig.record.quiet = true // dns-sd hasn't said yet
    for n in 1 ... 2 {
        rig.share.now += 40
        rig.bridge.setLinkForTests(.wifi)
        rig.bridge.setLinkForTests(.waiting) // closed again: that starts lastRenewal over
        rig.share.now += 25
        rig.bridge.renewIfStuck()
        #expect(rig.record.renewed == n)
        rig.bridge.setLinkForTests(.wifi) // the status is written meanwhile
        #expect(StatusFile.read(in: rig.dir, live: { _ in
            true
        })[rig.bridge.profile.id]?.detail.contains("Bonjour name taken") == true)
        rig.watcher.subscribers[rig.bridge.profile.id]?.onUnrecognized(name)
        #expect(rig.bridge.state.isActive && rig.bridge.autoRetry)
        rig.record.onRegistered?("\(name) (2)")
    }
}

/// Device control's pairing saves the UDID while the name is taken: the share's device is still
/// unconfirmed, and another record's device stops nothing.
@MainActor @Test func aTakenNameRefutesNoShareOnceTheUDIDIsSavedFromElsewhere() async {
    let rig = WiredRig(sharing: wiredPad)
    defer { rig.done() }
    await rig.bridge.start(.manual)
    rig.record.onRegistered?("\(rig.bridge.profile.instanceName) (2)")
    rig.bridge.memory.adopt(wiredPad)
    rig.sight(wiredPhone)
    rig.share.now += 25
    rig.sight(wiredPhone)
    #expect(rig.bridge.state.isActive && rig.bridge.autoRetry)
}

/// No tunnel is relayed over USB before the share's device is confirmed, which a taken name prevents:
/// the name is asked for again though a channel is open. Its record gone, the bridge no longer says the name is taken.
@MainActor @Test func aUSBBridgeAsksForItsTakenNameAgain() async {
    let rig = WiredRig(sharing: wiredPad)
    defer { rig.done() }
    func note() -> Bool {
        StatusFile.read(in: rig.dir, live: { _ in
            true
        })[rig.bridge.profile.id]?.detail.contains("Bonjour name taken") == true
    }
    let taken = "\(rig.bridge.profile.instanceName) (2)"
    await rig.bridge.start(.manual)
    rig.record.onRegistered?(taken)
    rig.bridge.setLinkForTests(.cellular) // a link up, without what re-announces on Wi‑Fi anyway
    rig.bridge.renewIfStuck()
    #expect(rig.record.renewed == 0 && note()) // not before a minute
    rig.share.now += 61
    rig.bridge.renewIfStuck()
    #expect(rig.record.renewed == 1) // and the fake's renew gets the name
    rig.sight(wiredPad)
    #expect(rig.saved == [wiredPad])
    rig.record.onRegistered?(taken)
    rig.share.now += 61
    rig.bridge.renewIfStuck()
    #expect(rig.record.renewed == 1) // confirmed: its tunnels work, and a renew could cut a session
    #expect(note())
    rig.record.onExit?(1) // dns-sd died: no record, so no name taken either
    #expect(await eventuallyOnMain {
        rig.bridge.status == .error
    })
    #expect(!note())
}

/// After a share of another device stopped the bridge, the share's word is gone: when the right
/// device is shared, Start on the same bridge asks again, bridges it and saves its UDID.
@MainActor @Test func afterAShareOfAnotherDeviceTheNextStartAsksTheShareAgain() async {
    let rig = WiredRig(sharing: wiredPhone)
    defer { rig.done() }
    await rig.bridge.start(.manual)
    rig.sight(wiredPad)
    rig.share.now += 30
    rig.sight(wiredPad)
    #expect(rig.bridge.status == .error && rig.bridge.memory.block == .pairingLost)
    #expect(rig.bridge.relayUDIDsForTests.isEmpty)
    rig.share.device = wiredPad
    // The UDID that was refuted is asked for by no later look either.
    var looked = false
    rig.bridge.lookForItsPort { _ in
        looked = true
    }
    #expect(await eventuallyOnMain {
        looked
    })
    #expect(rig.share.asked == 2 && rig.share.checked == [wiredPhone, wiredPad])
    await rig.bridge.start(.retry) // not for a retry to lift
    #expect(rig.bridge.status == .error && rig.share.asked == 2)
    await rig.bridge.start(.manual)
    #expect(rig.bridge.state.isActive && rig.bridge.memory.block == .none)
    #expect(rig.share.asked == 3 && rig.share.checked.last == wiredPad)
    #expect(rig.bridge.relayUDIDsForTests == [wiredPad])
    #expect(rig.saved.isEmpty)
    rig.sight(wiredPad)
    #expect(rig.saved == [wiredPad] && rig.bridge.state.isActive)
}

/// Not yet matched to this Mac's pairing, the share's word holds for one start: the share may
/// serve another device by the next, or none.
@MainActor @Test func anUnconfirmedShareIsAskedAgainAtEachStart() async {
    let rig = WiredRig(sharing: wiredPhone)
    defer { rig.done() }
    await rig.bridge.start(.manual)
    #expect(rig.bridge.relayUDIDsForTests == [wiredPhone])
    rig.share.device = wiredPad // before remotepairingd said anything
    rig.bridge.stop()
    await rig.bridge.start(.manual)
    #expect(rig.bridge.state.isActive)
    #expect(rig.share.asked == 2 && rig.share.checked == [wiredPhone, wiredPad])
    #expect(rig.bridge.relayUDIDsForTests == [wiredPad])
    rig.share.device = nil // the share is gone
    rig.bridge.stop()
    await rig.bridge.start(.manual)
    guard case .error(let said) = rig.bridge.state else { Issue.record("Expected a USB error")
        return
    }
    #expect(said.contains("USB via 127.0.0.1 is unavailable") && rig.bridge.autoRetry)
    #expect(rig.share.asked == 3 && rig.share.checked.count == 2) // no UDID: nothing to ask for
    rig.share.device = wiredPad
    await rig.bridge.start(.retry)
    rig.sight(wiredPad)
    #expect(rig.bridge.state.isActive && rig.saved == [wiredPad])
}

/// A UDID saved with the device, or learned for it earlier, is used as it is: the share isn't
/// asked, and what it serves doesn't replace it.
@MainActor @Test(arguments: [true, false])
func aWiredBridgeWithAUDIDDoesntAskTheShare(savedInProfile: Bool) async {
    let rig = WiredRig(sharing: wiredPhone, udid: savedInProfile ? wiredPad : nil,
                       known: savedInProfile ? nil : wiredPad)
    defer { rig.done() }
    await rig.bridge.start(.manual)
    #expect(rig.bridge.status == .error) // the share refuses the saved device: it serves another
    #expect(rig.share.asked == 0 && rig.share.checked == [wiredPad])
    rig.share.device = wiredPad
    await rig.bridge.start(.manual)
    #expect(rig.bridge.state.isActive)
    #expect(rig.share.asked == 0 && rig.bridge.relayUDIDsForTests == [wiredPad])
    #expect(rig.bridge.udid == wiredPad && rig.saved.isEmpty)
}

// MARK: - How a bridge behaves today (1.5b): pinned before 1.6 / 2a / 2b change it

/// What the faked world answers; the test turns these between steps. Read from the env's
/// closures, which may run off the main actor, but never while the test writes them.
private final class World: @unchecked Sendable {
    var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    var answering: Set<String> = ["127.0.0.1"] // hosts whose RemotePairing port answers
    var ping = TailscaleClient.Ping.noPong
    var onLAN = false
    var cli = false
    var lan: String? = "127.0.0.1"
    var advert: String?
    var localProbes = 0
    var probes: [SOCKSProxy] = []
    var rejectProxyLogin = false
    var advertAnswers = false
    var pathChecks = 0, portChecks = 0
    var scan = ReachabilityProbe.PortScan.notFound
    var scans = 0
    var scannedHost = ""
    var peers: [MeshDevice] = []
}

@MainActor private struct Rig {
    let world = World(), record = FakeRecord(), watcher = FakeWatcher()
    let dir = scratchDir()
    let bridge: ProxyBridge
    var id: UUID {
        bridge.profile.id
    }

    /// `keepPort`: a bridge rebuilt for a profile another rig ran keeps its endpoint.
    init(
        _ given: DeviceProfile = inertProfile("iPhone"),
        memory: DeviceMemory = DeviceMemory(),
        keepPort: Bool = false,
        proxyKeychain: SOCKSKeychain = .shared
    ) {
        var p = given
        if !keepPort {
            p.remotePairingPort = Ports.band()
        } // `given` may be one another rig runs
        var e = inertEnv(record: record, watcher: watcher)
        let w = world
        e.proxyKeychain = proxyKeychain
        e.now = {
            w.now
        }
        e.lanIPv4 = {
            w.lan
        }
        e.checkTCP = { host, _, proxy in
            if let proxy {
                w.probes.append(proxy)
            }
            w.portChecks += 1
            if proxy != nil && w.rejectProxyLogin {
                return .authenticationFailed
            }
            return w.answering.contains(host) ? .answered : .unreachable
        }
        e.ping = { _ in
            w.ping
        }
        e.isOnLAN = { _ in
            w.pathChecks += 1
            return w.onLAN
        }
        e.cliRunning = {
            w.cli
        }
        e.findRemotePairingPort = { host, proxy in
            if let proxy {
                w.probes.append(proxy)
            }
            w.scans += 1
            w.scannedHost = host
            return w.scan
        }
        e.listDevices = {
            w.peers
        }
        e.recentAdvert = { _, _ in
            w.advert
        }
        e.answers = { endpoint, proxy in
            if case .service = endpoint {
                #expect(proxy == nil)
                w.localProbes += 1
            } else if let proxy {
                w.probes.append(proxy)
            }
            return w.advertAnswers ? .answered : .unreachable
        }
        bridge = ProxyBridge(profile: p, statusDir: dir, statusLive: { _ in
            true
        }, env: e, memory: memory)
    }

    func entry() -> StatusFile.Entry? {
        StatusFile.read(in: dir, live: { _ in
            true
        })[id]
    }

    func done() {
        bridge.stop()
        try? FileManager.default.removeItem(at: dir)
    }
}

enum StartCase: String, CaseIterable {
    case answers, onThisWiFi, silentAndUnreached, silentScanFindsNothing, silentScanTimesOut, silentScanFindsAPort,
         noLANAddress
}

/// start() from Off, one row per situation it meets.
@MainActor @Test(arguments: StartCase.allCases)
func startOutcomes(_ c: StartCase) async {
    let rig = Rig()
    defer { rig.done() }
    let found = rig.bridge.profile.remotePairingPort + 20 // in this rig's own band
    switch c {
    case .answers: break
    case .onThisWiFi: rig.world.onLAN = true
    case .silentAndUnreached: rig.world.answering = []
    case .silentScanFindsNothing: rig.world.answering = []
        rig.world.ping = .pong
    case .silentScanTimesOut: rig.world.answering = []
        rig.world.ping = .pong
        rig.world.scan = .timedOut
    case .silentScanFindsAPort: rig.world.answering = []
        rig.world.ping = .pong
        rig.world.scan = .found(found)
    case .noLANAddress: rig.world.lan = nil
    }
    var saved: DeviceProfile?
    rig.bridge.onProfileChange = {
        saved = $0
    }
    await rig.bridge.start(.manual)
    let expected: (BridgeStatus, registered: Int, scans: Int) = switch c {
    case .answers: (.waiting, 1, 0)
    case .onThisWiFi: (.local, 0, 0)
    case .silentAndUnreached: (.error, 0, 0) // not pinged up: no scan
    case .silentScanFindsNothing, .silentScanTimesOut: (.error, 0, 1)
    case .silentScanFindsAPort: (.waiting, 1, 1)
    case .noLANAddress: (.error, 0, 0)
    }
    #expect(rig.bridge.status == expected.0, "\(c)")
    #expect(rig.record.registered == expected.registered, "\(c)")
    #expect(rig.world.scans == expected.scans, "\(c)")
    #expect(rig.bridge.autoRetry, "\(c)") // none of these stops the retries
    if c == .silentScanFindsAPort {
        #expect(rig.bridge.profile.remotePairingPort == found && saved?.remotePairingPort == found)
    } else {
        #expect(saved == nil, "\(c)")
    }
}

/// A scan that ran out of time isn't repeated for 10 minutes by an automatic start; one that
/// found nothing neither, and four times as long after each such scan in a row up to an hour, until the device
/// is back on Wi‑Fi. Start (and Find RemotePairing Port) scans regardless (2a: F3/R5). The pause
/// lives with the device's memory: a new device (removed and added again) scans at once.
@MainActor @Test(arguments: [ReachabilityProbe.PortScan.notFound, .timedOut])
func aFruitlessScanIsNotRepeatedSoonOnThisBridge(_ result: ReachabilityProbe.PortScan) async {
    let rig = Rig()
    defer { rig.done() }
    rig.world.answering = []
    rig.world.ping = .pong
    rig.world.scan = result
    await rig.bridge.start(.retry)
    #expect(rig.world.scans == 1)
    // The status says so, and what scans now: only the log did.
    #expect(rig.entry()?.detail.contains("searched for again until") == true)
    #expect(rig.entry()?
        .detail
        .contains("Find RemotePairing Port in the app, or `roamrun up` again, scans now") == true)
    rig.world.now += 599
    await rig.bridge.start(.retry)
    #expect(rig.world.scans == 1)
    await rig.bridge.start(.manual)
    #expect(rig.world.scans == 2) // a person asked
    rig.world.now += 601
    await rig.bridge.start(.retry)
    #expect(rig.world.scans == 3)
    // Up with no port anywhere again looks like cellular: 40 minutes now. A scan cut short says
    // nothing of that, and runs again after 10.
    rig.world.now += 601
    await rig.bridge.start(.retry)
    #expect(rig.world.scans == (result == .notFound ? 3 : 4))
    rig.world.now += 1800
    await rig.bridge.start(.retry)
    #expect(rig.world.scans == (result == .notFound ? 4 : 5))
    rig.world.answering = [rig.bridge.profile.providerIP] // back on Wi‑Fi at its port
    await rig.bridge.start(.retry)
    #expect(rig.bridge.status == .waiting)
    rig.bridge.setLinkForTests(.wifi) // proved there: scans may run again
    #expect(!rig.bridge.memory.scansPaused(
        of: "\(rig.bridge.profile.providerIP):\(rig.bridge.profile.remotePairingPort)",
        now: rig.world.now
    ))

    let fresh = Rig()
    defer { fresh.done() }
    fresh.world.answering = []
    fresh.world.ping = .pong
    fresh.world.scan = result
    await fresh.bridge.start(.manual)
    #expect(fresh.world.scans == 1)
}

/// A device added by its IP address is never scanned by a start: its error names what does, on cellular too.
@MainActor @Test(arguments: [true, false], [true, false])
func aDeviceAddedByAddressIsToldWhatFindsItsPort(onCellular: Bool, viaSOCKS: Bool) async {
    var p = inertProfile("iPhone")
    p.providerID = MeshProvider.manual.rawValue
    if viaSOCKS {
        guard #available(macOS 14, *) else { return }
        p.providerIP = "192.0.2.1"
        p.socks = SOCKSSettings(host: "proxy.invalid", port: 1080)
    }
    let rig = Rig(p)
    defer { rig.done() }
    rig.world.answering = []
    rig.world.ping = .pong
    rig.bridge.memory.onCellular = onCellular
    await rig.bridge.start(.retry)
    #expect(rig.world.scans == 0)
    let detail = rig.entry()?.detail ?? ""
    #expect(detail.contains("via SOCKS5") == viaSOCKS)
    #expect(detail
        .contains("Find RemotePairing Port in the app; for a bridge in Terminal, then `roamrun down iPhone` and")
        && !detail.contains("scans now"))
}

/// A scan that finds the port, even the one saved (its first check failed by chance), starts the count of
/// fruitless scans afresh: the next one waits 10 minutes, not 40.
@MainActor @Test func aScanThatFindsThePortStartsTheWaitsAfresh() async {
    let rig = Rig()
    defer { rig.done() }
    rig.world.answering = []
    rig.world.ping = .pong
    rig.world.scan = .notFound
    await rig.bridge.start(.retry)
    rig.world.now += 601
    rig.world.scan = .found(rig.bridge.profile.remotePairingPort)
    await rig.bridge.start(.retry)
    #expect(rig.world.scans == 2 && rig.bridge.status == .waiting)
    rig.bridge.stop()
    rig.world.scan = .notFound
    await rig.bridge.start(.retry)
    #expect(rig.world.scans == 3)
    rig.world.now += 601
    await rig.bridge.start(.retry)
    #expect(rig.world.scans == 4)
}

/// Found under its Tailscale name at a new address: followed and saved only once RemotePairing
/// answers there (2c: F37); a name now on a device that doesn't answer leaves the address alone.
@MainActor @Test(arguments: [true, false])
func aDeviceWithANewTailscaleAddressIsFollowed(answersThere: Bool) async {
    var p = inertProfile("iPhone")
    p.providerHostName = "iphone"
    let rig = Rig(p)
    defer { rig.done() }
    rig.world.answering = ["127.0.0.2"]
    rig.world.advertAnswers = answersThere // the RemotePairing handshake at the new address
    rig.world.peers = [MeshDevice(id: "1", name: "iphone", os: "iOS", ips: ["127.0.0.2"], online: true)]
    var saved: DeviceProfile?
    rig.bridge.onProfileChange = {
        saved = $0
    }
    await rig.bridge.start(.manual)
    if answersThere {
        #expect(rig.bridge.status == .waiting)
        #expect(rig.bridge.profile.providerIP == "127.0.0.2" && saved?.providerIP == "127.0.0.2")
    } else {
        #expect(rig.bridge.status == .error)
        #expect(rig.bridge.profile.providerIP == "127.0.0.1" && saved == nil)
    }
    #expect(rig.world.scans == 0)
}

/// What the command line saved while the app runs is taken in as a save takes it, without one.
@Test func whatTheCommandLineSavedIsTakenInAsASaveTakesIt() {
    let a = inertProfile("iPhone")
    var b = a
    b.instanceName += "-b"
    var c = a
    c.instanceName += "-c"
    // Saved anew twice while the app saves nothing: the second is what it holds, and its next save keeps.
    let first = AppCoordinator.takenIn(disk: [b], saved: [a], mine: [a])
    #expect(first.profiles == [b] && first.changed == [b] && first.new.isEmpty)
    let second = AppCoordinator.takenIn(disk: [c], saved: first.base, mine: first.profiles)
    #expect(second.profiles == [c] && ProfileStore.merge(base: second.base, wanted: second.profiles, disk: [c]) == [c])
    // What the app changed and couldn't save stays, with what the command line changed.
    var mine = a
    mine.providerIP = "100.64.0.99"
    let kept = AppCoordinator.takenIn(disk: [b], saved: [a], mine: [mine])
    #expect(kept.profiles.first?.providerIP == "100.64.0.99" && kept.profiles.first?.instanceName == b.instanceName)
    #expect(ProfileStore.merge(base: kept.base, wanted: kept.profiles, disk: [b]) == kept.profiles)
    // One never seen here comes in, and a save after keeps it.
    var other = inertProfile("iPad")
    other.providerIP = "127.0.0.9" // another device: another address
    let added = AppCoordinator.takenIn(disk: [other, a], saved: [a], mine: [a])
    #expect(added.new == [other] && added.profiles == [other, a] && added.changed.isEmpty)
    #expect(ProfileStore.merge(base: added.base, wanted: added.profiles, disk: [other, a]) == [other, a])
    // The app's own save read back: nothing to take in.
    let own = AppCoordinator.takenIn(disk: [a], saved: [a], mine: [a])
    #expect(own.new.isEmpty && own.changed.isEmpty)
}

/// A device saved again elsewhere: a running bridge is rebuilt now only where the device is somewhere
/// else; at the same address it stays up and is rebuilt at its next start (#163).
@Test func aRunningBridgeSavedAgainAtTheSameAddressWaitsForItsNextStart() {
    var held = profile("iPhone")
    held.providerIP = "100.64.0.9"
    held.remotePairingPort = 50000
    var announced = held
    announced.instanceName = "renewed"
    announced.txt["identifier"] = "another"
    announced.udid = "00008130-000D00000000D004"
    var port = held
    port.remotePairingPort = 51000
    var ip = held
    ip.providerIP = "100.64.0.10"
    var wired = held
    wired.wiredPeer = WiredPeer(host: "100.64.0.20")
    let rows: [(String, saved: DeviceProfile, running: DeviceProfile?, waits: Bool)] = [
        ("running, announcement and UDID saved anew", announced, held, true),
        ("off", announced, nil, false),
        ("running, another port", port, held, false),
        ("running, another address", ip, held, false),
        ("running over USB, another port", port, wired, true),
    ]
    for row in rows {
        let decided = AppCoordinator.rebuilds([row.saved], running: row.running.map {
            [held.id: $0]
        } ?? [:])
        #expect(decided.atStart == (row.waits ? [held.id] : []), "\(row.0)")
        #expect(decided.now == (row.waits ? [] : [row.saved]), "\(row.0)")
    }
    // Two at once, each decided on its own.
    var other = profile("iPad")
    other.providerIP = "100.64.0.11"
    var otherMoved = other
    otherMoved.remotePairingPort = 51000
    let both = AppCoordinator.rebuilds([announced, otherMoved], running: [held.id: held, other.id: other])
    #expect(both.atStart == [held.id] && both.now == [otherMoved])

    // At its next start, the one waiting is rebuilt with what was saved; a start rebuilds nothing more.
    #expect(AppCoordinator.rebuiltAtStart(waiting: true, holding: held, saved: announced) == announced)
    #expect(AppCoordinator.rebuiltAtStart(waiting: false, holding: held, saved: announced) == nil)
    #expect(AppCoordinator.rebuiltAtStart(waiting: true, holding: announced, saved: announced) == nil)
    #expect(AppCoordinator.rebuiltAtStart(waiting: true, holding: held, saved: nil) == nil) // deleted meanwhile
    #expect(AppCoordinator.rebuiltAtStart(waiting: true, holding: nil, saved: announced) == nil)
}

/// A host name two peers have isn't followed: without MagicDNS, iPhones share "iPhone".
@MainActor @Test func aNameTwoPeersHaveIsntFollowed() async {
    var p = inertProfile("iPhone")
    p.providerHostName = "iPhone"
    let rig = Rig(p)
    defer { rig.done() }
    rig.world.answering = ["127.0.0.2", "127.0.0.3"]
    rig.world.advertAnswers = true
    rig.world.peers = [MeshDevice(id: "1", name: "iPhone", os: "iOS", ips: ["127.0.0.2"], online: true),
                       MeshDevice(id: "2", name: "iPhone", os: "iOS", ips: ["127.0.0.3"], online: true)]
    var saved: DeviceProfile?
    rig.bridge.onProfileChange = {
        saved = $0
    }
    await rig.bridge.start(.manual)
    #expect(rig.bridge.profile.providerIP == "127.0.0.1" && saved == nil)
}

enum ClaimCase: String, CaseIterable {
    case erroredCLIAutomatic, erroredCLIManual, readyCLIManual, readyCLIFromACLI, erroredAppAutomatic,
         erroredCLIAutomaticFromACLI
}

/// Who gets a device another process's `roamrun up` has in its entry.
@MainActor @Test(arguments: ClaimCase.allCases)
func claimOutcomes(_ c: ClaimCase) async {
    let rig = Rig()
    defer { rig.done() }
    let held: BridgeStatus = [.readyCLIManual, .readyCLIFromACLI].contains(c) ? .ready : .error
    let other = StatusFile.Entry(pid: 4242, cli: c != .erroredAppAutomatic, udid: nil, status: held.title, detail: "",
                                 ready: held == .ready, tunnelPorts: [], updated: .now, state: held.rawValue)
    #expect(StatusFile.write(rig.id, other, in: rig.dir, live: { _ in
        true
    }) == .written)
    rig.world.cli = [.readyCLIFromACLI, .erroredCLIAutomaticFromACLI].contains(c)
    await rig.bridge
        .start([.erroredCLIAutomatic, .erroredAppAutomatic, .erroredCLIAutomaticFromACLI]
            .contains(c) ? .retry : .manual)
    // Only the app's automatic start defers to a CLI; an errored entry is anyone's otherwise.
    let took = [.erroredCLIManual, .erroredAppAutomatic, .erroredCLIAutomaticFromACLI].contains(c)
    #expect(rig.bridge.status == (took ? .waiting : .error), "\(c)")
    #expect(rig.entry()?.pid == (took ? getpid() : 4242), "\(c)")
    #expect(rig.bridge.autoRetry == (c != .readyCLIFromACLI), "\(c)") // a refused CLI gives up
}

/// mDNS renamed the record (another record has the device's name here, e.g. another Mac bridging
/// it): the bridge stays up, but learns no UDID from what is reported for that name (#24), until a
/// renew gets the name back.
@MainActor @Test(arguments: [true, false])
func aRenamedRecordKeepsTheBridgeButLearnsNoUDID(renamed: Bool) async {
    let rig = Rig()
    defer { rig.done() }
    var lines: [String] = []
    rig.bridge.onLog = {
        lines.append($0)
    }
    rig.record.quiet = true
    await rig.bridge.start(.manual)
    #expect(rig.bridge.status == .waiting && rig.bridge.udid == nil)
    let name = rig.bridge.profile.instanceName, udid = "00008130-000D00000000D004"
    let stopped = rig.record.stopped // start() clears any earlier record
    // Before dns-sd says which name it got, what is reported for ours may be the other record's.
    rig.watcher.subscribers[rig.id]?.onDevice(name, udid)
    #expect(rig.bridge.udid == nil)
    rig.record.onRegistered?(renamed ? "\(name) (2)" : name)
    if renamed {
        #expect(await eventuallyOnMain {
            lines.contains {
                $0.contains("is taken on this network")
            }
        })
        #expect(rig.entry()?.detail.contains("Bonjour name taken on this network") == true)
        // Nor does what is reported for it stop the bridge.
        for _ in 0 ..< 2 {
            rig.watcher.subscribers[rig.id]?.onUnrecognized(name)
            rig.world.now += 21
        }
        #expect(rig.bridge.state.isActive)
    } else {
        #expect(await eventuallyOnMain {
            rig.watcher.subscribers[rig.id]?.onDevice(name, udid)
            return rig.bridge.udid == udid
        })
    }
    rig.watcher.subscribers[rig.id]?.onDevice(name, udid)
    #expect(rig.bridge.status == .waiting && rig.record.stopped == stopped)
    #expect((rig.bridge.udid == nil) == renamed)
    guard renamed else { return }
    rig.record.onRegistered?(name)
    #expect(await eventuallyOnMain {
        lines.contains {
            $0.contains("is ours again")
        }
    })
    rig.watcher.subscribers[rig.id]?.onDevice(name, udid)
    #expect(rig.bridge.udid == udid)
}

/// The three ways retries stop today, and that any start() turns them back on.
@MainActor @Test func whatStopsTheRetriesAndWhatResumesThem() async {
    let rig = Rig()
    defer { rig.done() }
    await rig.bridge.start(.manual)
    rig.record.onExit?(1) // dns-sd died
    #expect(await eventuallyOnMain {
        rig.bridge.status == .error
    })
    #expect(rig.bridge.autoRetry)

    await rig.bridge.start(.manual)
    rig.watcher.subscribers[rig.id]?.onExit("log stream exited (status 64): Must be admin to run 'stream' command")
    #expect(rig.bridge.status == .error && !rig.bridge.autoRetry)
    let blocked = rig.bridge.state
    for r in StartReason.allCases where r != .manual {
        await rig.bridge.start(r)
        #expect(!rig.bridge.autoRetry && rig.bridge.state == blocked, "\(r)") // left as it was (2a)
    }
    await rig.bridge.start(.manual)
    #expect(rig.bridge.autoRetry) // only Start lifts it

    let mine = rig.bridge.profile.instanceName
    rig.watcher.subscribers[rig.id]?.onUnrecognized(mine)
    #expect(rig.bridge.state.isActive) // once can be a hiccup
    rig.world.now += 301
    rig.watcher.subscribers[rig.id]?.onUnrecognized(mine)
    #expect(rig.bridge.state.isActive) // too long after: counts as a first sighting again
    rig.world.now += 10
    rig.watcher.subscribers[rig.id]?.onUnrecognized(mine)
    #expect(rig.bridge.state.isActive) // the same announcement again
    rig.world.now += 20
    rig.watcher.subscribers[rig.id]?.onUnrecognized(mine)
    #expect(rig.bridge.status == .error && !rig.bridge.autoRetry)
}

/// A record answered by another device than the one saved: its UDID is never taken, and the
/// second sighting stops the bridge with the reason, instead of leaving it at Connecting.
@MainActor @Test func aRecordAnsweredByAnotherDeviceIsSaidNotFollowed() async {
    let saved = "00008130-000D00000000D004", other = "00008027-000E00000000E005"
    var profile = inertProfile("iPhone")
    profile.udid = saved
    let rig = Rig(profile)
    defer { rig.done() }
    await rig.bridge.start(.manual)
    let mine = rig.bridge.profile.instanceName
    rig.watcher.subscribers[rig.id]?.onDevice(mine, other)
    #expect(rig.bridge.state.isActive && rig.bridge.udid == saved) // once can be a forged line
    rig.world.now += 10
    rig.watcher.subscribers[rig.id]?.onDevice(mine, other)
    #expect(rig.bridge.state.isActive) // the same announcement again
    rig.world.now += 5
    rig.watcher.subscribers[rig.id]?.onDevice(mine, saved)
    rig.world.now += 20
    rig.watcher.subscribers[rig.id]?.onDevice(mine, other)
    #expect(rig.bridge.state.isActive) // the saved one in between: counted anew
    rig.world.now += 301
    rig.watcher.subscribers[rig.id]?.onDevice(mine, other)
    #expect(rig.bridge.state.isActive) // too long after: a first sighting again
    rig.world.now += 20
    rig.watcher.subscribers[rig.id]?.onDevice(mine, other)
    #expect(rig.bridge.status == .error && !rig.bridge.autoRetry && rig.bridge.udid == saved)
    // The point of stopping is the reason: which device, what is wrong, what to do.
    guard case .error(let said) = rig.bridge.state else { Issue.record("no reason given")
        return
    }
    #expect(said.contains("another device") && said.contains("Remove iPhone") && said.contains("add it again"))
}

enum EarlySighting: String, CaseIterable { case unrecognized, otherDevice }

/// What is reported for the name before dns-sd says it is taken may be the other record's: it doesn't count
/// towards the two that stop the bridge. Before dns-sd says the name is ours, it does.
@MainActor @Test(arguments: EarlySighting.allCases, [true, false])
func aSightingBeforeTheNameIsSaidTakenIsForgotten(_ c: EarlySighting, taken: Bool) async {
    var profile = inertProfile("iPhone")
    profile.udid = "00008130-000D00000000D004"
    let rig = Rig(profile)
    defer { rig.done() }
    rig.record.quiet = true
    await rig.bridge.start(.manual)
    let name = rig.bridge.profile.instanceName
    func sight() {
        switch c {
        case .unrecognized: rig.watcher.subscribers[rig.id]?.onUnrecognized(name)
        case .otherDevice: rig.watcher.subscribers[rig.id]?.onDevice(name, "00008027-000E00000000E005")
        }
    }
    sight()
    if taken {
        rig.record.onRegistered?("\(name) (2)")
    }
    rig.record.onRegistered?(name)
    rig.world.now += 25
    sight()
    #expect(rig.bridge.state.isActive == taken && rig.bridge.autoRetry == taken)
}

/// A device's end on [::1]:`port` that says a byte to whoever connects, until its socket is closed.
/// An NWListener refuses a port another has on 127.0.0.1.
private func speakingDevice(onIPv6Loopback port: UInt16) -> Int32 {
    let fd = socket(AF_INET6, SOCK_STREAM, 0)
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in6()
    addr.sin6_family = sa_family_t(AF_INET6)
    addr.sin6_port = port.bigEndian
    addr.sin6_addr = in6addr_loopback
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
        }
    }
    #expect(bound == 0 && listen(fd, 8) == 0)
    Thread.detachNewThread {
        var taken: [Int32] = [], on: Int32 = 1
        while case let c = accept(fd, nil, nil), c >= 0 {
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = send(c, "x", 1, 0)
            taken.append(c)
        }
        for c in taken {
            close(c)
        }
    }
    return fd
}

extension TimingSensitive.RelayOnLocalhost {
    @MainActor @Test func socksRejectionDuringDebuggingDoesNotIndicateCellular() async throws {
        guard #available(macOS 14, *) else { return }
        let port = freeBase(in: 39620 ... 39699)
        let proxy = try TestSOCKS(echoTunnel: port)
        var p = profile("Phone", provider: "manual")
        p.providerIP = "192.0.2.1"
        p.socks = SOCKSSettings(host: "127.0.0.1", port: await proxy.server.start())
        let rig = Rig(p)
        defer { rig.done()
            proxy.server.stop()
        }
        rig.world.answering = [p.providerIP]
        await rig.bridge.start(.manual)
        rig.watcher.subscribers[rig.id]?.onPort(port, "127.0.0.1")
        try #require(await eventuallyOnMain {
            rig.bridge.tunnelRelayPorts.contains(port)
        })
        let tunnel = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .tcp)
        tunnel.start(queue: .global())
        defer { tunnel.cancel() }
        try #require(await eventuallyOnMain {
            rig.bridge.tunnelCarriesTraffic
        })
        rig.bridge.setLinkForTests(.wifi)
        rig.world.rejectProxyLogin = true
        rig.world.now += 40
        rig.bridge.tick()
        try #require(await eventuallyOnMain {
            rig.bridge.proxyLoginRejected
        })
        rig.world.now += 61
        rig.bridge.tick()
        #expect(rig.world.portChecks == 2 && rig.bridge.link == .wifi)
        #expect(rig.bridge.tunnelCarriesTraffic && !rig.bridge.autoRetry)
        #expect(rig.entry()?.detail == SOCKSError.authenticationFailed)
        tunnel.cancel()
        try #require(await eventuallyOnMain {
            !rig.bridge.tunnelCarriesTraffic
        })
        rig.bridge.tick()
        #expect(rig.bridge.status == .error && !rig.bridge.autoRetry)
    }

    /// A device without a saved UDID isn't learned under a taken name: it is asked for again though a channel is
    /// open, but not under a tunnel in use, and nor is its port looked at more often while paused on cellular.
    @MainActor @Test func aBridgeWithoutAUDIDAsksForItsTakenNameAgain() async {
        var profile = inertProfile("iPhone")
        profile.providerIP = "::1" // the device's side, apart from the relays' own 127.0.0.1
        let rig = Rig(profile)
        defer { rig.done() }
        rig.world.answering = ["::1"]
        await rig.bridge.start(.manual)
        let taken = "\(rig.bridge.profile.instanceName) (2)"
        let port = freeBase(in: 39620 ... 39699) // no other test's, nor the last run's, which may not bind again yet
        rig.record.onRegistered?(taken)
        // The clock moves for the look alone: the bridge's own timer may run while this waits below.
        func lookAfter(_ seconds: TimeInterval) {
            rig.bridge.setLinkForTests(.cellular) // a link up, without what re-announces on Wi‑Fi anyway
            rig.world.now += seconds
            rig.bridge.renewIfStuck()
            rig.world.now -= seconds
            rig.bridge.setLinkForTests(.wifi)
        }
        lookAfter(61)
        #expect(rig.record.renewed == 0) // a tunnel may work: not every minute

        rig.watcher.subscribers[rig.id]?.onPort(port, "127.0.0.1")
        #expect(await eventuallyOnMain {
            rig.bridge.bindsInFlight == 0 && rig.bridge.tunnelRelayPorts.contains(port)
        })
        let device = speakingDevice(onIPv6Loopback: port)
        let tunnel = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .tcp)
        tunnel.start(queue: .global())
        #expect(await eventuallyOnMain {
            rig.bridge.tunnelCarriesTraffic
        })
        lookAfter(601)
        #expect(rig.record.renewed == 0) // in use: a renew could cut it
        tunnel.cancel()
        close(device) // wakes its accept
        #expect(await eventuallyOnMain {
            !rig.bridge.tunnelCarriesTraffic
        })
        lookAfter(601)
        #expect(rig.record.renewed == 1) // and the fake's renew gets the name

        rig.record.onRegistered?(taken)
        rig.world.answering = []
        rig.bridge.setLinkForTests(.paused(since: rig.world.now))
        rig.world.now += 1202 // from the look above, which was 601 ahead
        let looked = rig.world.portChecks
        for _ in 0 ..< 3 {
            rig.bridge.renewIfStuck()
        }
        #expect(await eventuallyOnMain {
            rig.world.portChecks > looked
        })
        try? await Task.sleep(for: .milliseconds(200)) // others would have begun with it
        #expect(rig.world.portChecks == looked + 1 && rig.record.renewed == 1)
    }
}

/// Waiting with the record up: re-announce each minute; on the third, a device the mesh
/// reaches but whose port is shut has moved, so the bridge fails and the retry finds it.
@MainActor @Test(arguments: [TailscaleClient.Ping.noPong, .couldNotRun("no tailscale CLI"), .pong])
func renewalsWhileWaiting(ping: TailscaleClient.Ping) async {
    let meshReachesIt = ping == .pong // today a ping that couldn't run counts as no answer (2b changes that)
    var p = inertProfile("iPhone")
    p.providerHostName = "iphone" // still at its address on Tailscale: asleep, not moved
    let rig = Rig(p)
    rig.world.peers = [MeshDevice(id: "1", name: "iphone", os: "iOS", ips: ["127.0.0.1"], online: true)]
    defer { rig.done() }
    await rig.bridge.start(.manual)
    #expect(rig.bridge.status == .waiting)
    rig.world.answering = []
    rig.world.ping = ping
    rig.bridge.tick()
    #expect(rig.record.renewed == 0) // within the first minute
    for n in 1 ... 2 {
        rig.world.now += 61
        rig.bridge.tick()
        #expect(rig.record.renewed == n)
    }
    rig.world.now += 61
    rig.bridge.tick()
    if meshReachesIt {
        #expect(await eventuallyOnMain {
            rig.bridge.status == .error
        })
        #expect(rig.bridge.autoRetry)
    } else {
        #expect(await eventuallyOnMain {
            rig.record.renewed == 3
        }) // asleep: keep nudging
        #expect(rig.bridge.status == .waiting)
    }
}

/// Back on this Mac's Wi‑Fi while bridged: the record goes, the bridge stands aside.
@MainActor @Test func aBridgedDeviceThatComesHomeStandsAside() async {
    let rig = Rig()
    defer { rig.done() }
    await rig.bridge.start(.manual)
    let stopsBefore = rig.record.stopped
    rig.world.onLAN = true
    rig.bridge.tick()
    try? await Task.sleep(for: .milliseconds(100))
    #expect(rig.bridge.status == .waiting) // the path was asked at start: not again yet (2b)
    rig.world.now += 60
    rig.bridge.tick()
    #expect(await eventuallyOnMain {
        rig.bridge.status == .local
    })
    #expect(rig.record.stopped > stopsBefore)
    #expect(rig.entry()?.state == BridgeStatus.local.rawValue)
}

/// After the Mac wakes: re-announce at once, and the minute restarts from then.
@MainActor @Test func wakingReannouncesAndRestartsTheMinute() async {
    let rig = Rig()
    defer { rig.done() }
    await rig.bridge.start(.manual)
    rig.world.now += 50
    rig.bridge.nudgeAfterWake()
    #expect(rig.record.renewed == 1)
    rig.world.now += 30 // 80 s since start, 30 since the nudge
    rig.bridge.tick()
    #expect(rig.record.renewed == 1)
}

/// Renamed on Tailscale at the same address: the new name is followed and saved.
@MainActor @Test func aTailscaleRenameIsFollowed() async {
    var p = inertProfile("iPhone")
    p.providerHostName = "iphone"
    let rig = Rig(p)
    defer { rig.done() }
    rig.world.answering = []
    rig.world.peers = [MeshDevice(id: "1", name: "iphone-2", os: "iOS", ips: ["127.0.0.1"], online: true)]
    var saved: DeviceProfile?
    rig.bridge.onProfileChange = {
        saved = $0
    }
    await rig.bridge.start(.manual)
    #expect(rig.bridge.status == .error) // still silent, and not pinged up
    #expect(saved?.providerHostName == "iphone-2" && rig.bridge.profile.providerHostName == "iphone-2")
}

/// While bridged, the device's own advert (another instance, same UDID) that answers means
/// it is home — if the watcher saw it within 90 s. HomeObservation's TTL will change this.
@MainActor @Test(arguments: [false, true])
func anAdvertSeenWhileBridgedSendsItHome(stale: Bool) async {
    let rig = Rig()
    defer { rig.done() }
    await rig.bridge.start(.manual)
    let udid = "00008130-000D00000000D004"
    rig.watcher.subscribers[rig.id]?.onDevice(rig.bridge.profile.instanceName, udid) // ours: learns the UDID
    rig.world.now += 1
    rig.watcher.subscribers[rig.id]?.onDevice("REAL-ADVERT", udid)
    rig.world.advertAnswers = true
    if stale {
        rig.world.now += 91
    }
    rig.bridge.tick()
    if stale {
        try? await Task.sleep(for: .milliseconds(200))
        #expect(rig.bridge.status == .waiting)
    } else {
        #expect(await eventuallyOnMain {
            rig.bridge.status == .local
        })
    }
}

/// Standing aside: three misses in a row before resuming, by an automatic start; and a
/// `roamrun up` watching the same device makes this one step back.
@MainActor @Test func standingAsideResumesAfterThreeMissesAndStepsBackForACLI() async {
    let rig = Rig()
    defer { rig.done() }
    rig.world.onLAN = true
    await rig.bridge.start(.manual)
    #expect(rig.bridge.status == .local)
    rig.world.onLAN = false
    await rig.bridge.resumeIfAway()
    await rig.bridge.resumeIfAway()
    #expect(rig.bridge.status == .local)
    await rig.bridge.resumeIfAway()
    #expect(rig.bridge.status == .waiting)

    let other = Rig()
    defer { other.done() }
    other.world.onLAN = true
    await other.bridge.start(.manual)
    let cli = StatusFile.Entry(
        pid: 4242,
        cli: true,
        udid: nil,
        status: BridgeStatus.local.title,
        detail: "",
        ready: false,
        tunnelPorts: [],
        updated: .now,
        state: BridgeStatus.local.rawValue
    )
    var yieldedTo: Int32?
    other.bridge.onYield = {
        yieldedTo = $0.pid
    }
    _ = StatusFile.write(other.id, nil, in: other.dir, live: { _ in
        true
    })
    #expect(StatusFile.write(other.id, cli, in: other.dir, live: { _ in
        true
    }) == .written)
    await other.bridge.resumeIfAway()
    #expect(other.bridge.status == .off && yieldedTo == 4242)

    // The app's bridge is started again by the app, which rebuilds one saved anew meanwhile.
    let app = Rig()
    defer { app.done() }
    app.world.onLAN = true
    await app.bridge.start(.manual)
    var resumed = 0
    app.bridge.onResume = {
        resumed += 1
    }
    app.world.onLAN = false
    for _ in 0 ..< 3 {
        await app.bridge.resumeIfAway()
    }
    #expect(resumed == 1 && app.bridge.status == .local)
}

// MARK: - What a device's memory keeps across its bridges (1.6)

/// Another known device clears it; learning the UDID for the first time doesn't.
@MainActor @Test func aDeviceMemoryForgetsOnlyForAnotherDevice() {
    let m = DeviceMemory()
    let checked = Date(timeIntervalSinceReferenceDate: 800_000_000)
    m.homeAdvert = "ADVERT"
    m.block = .pairingLost
    m.lastFullCheck = checked
    m.pauseScans(of: "100.64.0.10:49152", until: .distantFuture)
    m.adopt("00008130-000D00000000D004") // first learned: the same device
    #expect(m.homeAdvert == "ADVERT" && !m.autoRetry && m.lastFullCheck == checked)
    #expect(m.scansPaused(of: "100.64.0.10:49152", now: .now))
    m.adopt("00008130-000d00000000d004") // case only
    #expect(m.homeAdvert == "ADVERT")
    m.adopt(nil) // a profile without one says nothing
    #expect(m.udid == "00008130-000d00000000d004")
    m.adopt("00008101-000A00000000A001") // another device
    #expect(m.homeAdvert == nil && m.autoRetry && m.lastFullCheck == .distantPast)
    #expect(!m.scansPaused(of: "100.64.0.10:49152", now: .now))
    #expect(m.udid == "00008101-000A00000000A001")
}

/// A bridge rebuilt for the same device (an edited endpoint, a port found again) keeps
/// what the old one learned: the UDID, a block on retries, the device's advert name.
@MainActor @Test func aRebuiltBridgeKeepsWhatTheOldOneLearned() async {
    let memory = DeviceMemory()
    let first = Rig(memory: memory)
    await first.bridge.start(.manual)
    first.watcher.subscribers[first.id]?.onDevice(first.bridge.profile.instanceName, "00008130-000D00000000D004")
    first.watcher.subscribers[first.id]?.onExit("log stream exited (status 64): Must be admin")
    #expect(!first.bridge.autoRetry)
    first.done()

    let second = Rig(first.bridge.profile, memory: memory) // the profile never saved the UDID
    defer { second.done() }
    #expect(second.bridge.udid == "00008130-000D00000000D004")
    #expect(!second.bridge.autoRetry) // still blocked
    await second.bridge.start(.edit)
    #expect(!second.bridge.autoRetry && second.record.registered == 0) // an edit doesn't lift it (2a)
    await second.bridge.start(.manual)
    #expect(second.bridge.autoRetry && second.record.registered == 1) // Start does
}

/// Standing aside, the device's advert found the slow way is what the next bridge tries
/// first, and a profile that names another device starts it over.
@MainActor @Test func aRebuiltBridgeKeepsTheAdvertUnlessTheDeviceChanged() async {
    let memory = DeviceMemory()
    var p = inertProfile("iPhone")
    p.udid = "00008130-000D00000000D004"
    let first = Rig(p, memory: memory)
    first.world.onLAN = true
    await first.bridge.start(.manual) // standing aside
    memory.homeAdvert = "REAL-ADVERT" // what isHome learns from `log show`
    let checked = memory.lastFullCheck
    #expect(checked != .distantPast) // the stand-aside check ran the slow way
    first.done()

    let same = Rig(p, memory: memory)
    defer { same.done() }
    #expect(same.bridge.memory.homeAdvert == "REAL-ADVERT" && same.bridge.memory.lastFullCheck == checked)
    var other = p
    other.udid = "00008101-000A00000000A001"
    let replaced = Rig(other, memory: memory)
    defer { replaced.done() }
    #expect(memory.homeAdvert == nil && memory.udid == "00008101-000A00000000A001")
}

/// The scan pause belongs to the endpoint: kept by a rebuilt bridge at the same address and
/// port, gone once either changes.
@MainActor @Test func theScanPauseFollowsTheEndpointAcrossBridges() async {
    let memory = DeviceMemory()
    let first = Rig(memory: memory)
    first.world.answering = []
    first.world.ping = .pong
    await first.bridge.start(.manual)
    #expect(first.world.scans == 1)
    first.done()

    let same = Rig(first.bridge.profile, memory: memory, keepPort: true)
    same.world.answering = []
    same.world.ping = .pong
    same.world.now = first.world.now
    await same.bridge.start(.edit)
    #expect(same.world.scans == 0) // paused: same endpoint
    same.done()

    var moved = first.bridge.profile
    moved.remotePairingPort += 1
    let other = Rig(moved, memory: memory, keepPort: true)
    defer { other.done() }
    other.world.answering = []
    other.world.ping = .pong
    other.world.now = first.world.now
    await other.bridge.start(.edit)
    #expect(other.world.scans == 1) // another endpoint: not paused
}

/// A tunnel port far from the old window: the idle relays left behind are closed, and the
/// count of covered ports matches what listens.
/// Not tested here: a relay outside the window that still carries traffic stays. That needs a
/// device end that answers, which the faked env doesn't have.
@MainActor @Test func tunnelRelaysLeftBehindAreReaped() async {
    let rig = Rig()
    defer { rig.done() }
    await rig.bridge.start(.manual)
    let a = freeBase(in: 38_000 ... 38_900, count: 140)
    let b = a + 20, far = a + 120
    rig.bridge.onTunnelPortDiscovered(a, localIP: "127.0.0.1")
    #expect(await eventuallyOnMain {
        rig.bridge.bindsInFlight == 0 && rig.bridge.tunnelRelayPorts.count == 17
    })
    // A step ahead: the old ones are still inside newest-32…newest+16, so they stay.
    rig.bridge.onTunnelPortDiscovered(b, localIP: "127.0.0.1")
    #expect(await eventuallyOnMain {
        rig.bridge.bindsInFlight == 0 && rig.bridge.tunnelRelayPorts == Set(a ... (a + 16)).union(b ... (b + 16))
    })
    // A jump: everything idle outside the new window goes.
    rig.bridge.onTunnelPortDiscovered(far, localIP: "127.0.0.1")
    #expect(await eventuallyOnMain {
        rig.bridge.bindsInFlight == 0 && rig.bridge.tunnelRelayPorts.min() == far
    })
    #expect(rig.bridge.tunnelRelayPorts == Set(far ... (far + 16)))
    guard case .active(let control, _) = rig.bridge.state else { Issue.record("not active")
        return
    }
    #expect(rig.bridge.coveredPortsForTests == rig.bridge.tunnelRelayPorts.union([control]))
}

// MARK: - Start reasons and the shared supervisor (1.5c)

/// One table for what each reason may do (2a). Only Start lifts a retry block or takes from
/// a `roamrun up`; Find RemotePairing Port and Start skip the scan pause; what a person did,
/// or a new network, starts the retries short again; only a new address restarts.
@Test(arguments: StartReason.allCases)
func startPolicyTable(_ r: StartReason) {
    let p = StartPolicy.of(r)
    #expect(p.mayTakeFromCLI == (r == .manual), "\(r)")
    #expect(p.clears == (r == .manual ? Set(RetryBlock.allCases) : []), "\(r)")
    #expect(p.clearsScanPause == [.manual, .rescan].contains(r), "\(r)")
    #expect(p.resetsBackoff == [.manual, .rescan, .edit, .networkChange].contains(r), "\(r)")
    #expect(p.restarts == (r == .networkChange), "\(r)")
}

/// Retries wait longer after each failure in a row: 30 s, 1, 2, 4, 8 minutes, then 10.
@MainActor @Test func retriesBackOffUpToTenMinutes() {
    #expect((1 ... 7).map {
        DeviceMemory.backoff(afterFailures: $0)
    } == [30, 60, 120, 240, 480, 600, 600])
    let m = DeviceMemory(), t = Date(timeIntervalSinceReferenceDate: 800_000_000)
    m.failed(at: t, unreachable: true)
    m.failed(at: t, unreachable: true)
    #expect(!m.retryDue(now: t + 59) && m.retryDue(now: t + 60))
    m.resetBackoff()
    #expect(m.retryDue(now: t) && m.failures == 0)
}

/// Waiting for a `roamrun up` to end, the start keeps what the strongest reason meant: a
/// rescan or an edit made meanwhile isn't lost to a plain retry.
@Test func aStartWaitingForTheCLIKeepsTheStrongestReason() {
    #expect(StartReason.stronger(.retry, .edit) == .edit)
    #expect(StartReason.stronger(.edit, .retry) == .edit)
    #expect(StartReason.stronger(.networkChange, .rescan) == .rescan)
    #expect(StartReason.stronger(.rescan, .edit) == .rescan)
    #expect(StartReason.stronger(.edit, .networkChange) == .networkChange) // a tie: the later
    #expect(StartReason.stronger(.resume, .retry) == .retry)
}

/// The wait runs from when the failed attempt began (a tick), so it is never shorter than
/// the step it is on, however long the attempt took to fail.
@MainActor @Test func theWaitRunsFromTheAttemptsStart() {
    let m = DeviceMemory(), tick = Date(timeIntervalSinceReferenceDate: 800_000_000)
    m.failed(at: tick + 12, since: tick, unreachable: true)
    #expect(!m.retryDue(now: tick + 28) && m.retryDue(now: tick + 30))
    m.failed(at: tick + 40, since: tick + 30, unreachable: true) // second: 60 s
    #expect(!m.retryDue(now: tick + 88) && m.retryDue(now: tick + 90))
}

/// Failing while up (a helper died, the device stopped answering), the first retry is the
/// next tick, as in 0.1.19, not 30 s from the failure, which misses that tick.
@MainActor @Test func failingWhileUpRetriesAtTheNextTick() async {
    let rig = Rig()
    defer { rig.done() }
    await rig.bridge.start(.retry)
    #expect(rig.bridge.memory.failures == 0)
    rig.bridge.fail("the log stream ended")
    #expect(rig.bridge.memory.failures == 1 && rig.bridge.memory.retryDue(now: rig.world.now))
}

/// A bridge that keeps failing to start counts it, and one that comes up starts over.
@MainActor @Test func aFailedStartGrowsTheWaitAndASuccessResetsIt() async {
    let rig = Rig()
    defer { rig.done() }
    rig.world.lan = nil // no LAN address: every start fails
    await rig.bridge.start(.retry)
    await rig.bridge.start(.retry)
    await rig.bridge.start(.retry)
    #expect(rig.bridge.memory.failures == 3)
    #expect(!rig.bridge.memory.retryDue(now: rig.world.now + 119) && rig.bridge
        .memory
        .retryDue(now: rig.world.now + 120))
    rig.world.lan = "127.0.0.1"
    await rig.bridge.start(.retry)
    #expect(rig.bridge.status == .waiting && rig.bridge.memory.failures == 0)
}

/// The supervisor's tick: a bridge still in its wait isn't restarted, unless a cheap look
/// finds the port of a device that didn't answer answering again — then at once.
@MainActor @Test func theSupervisorWaitsOutTheBackoffButNotAnAnsweringPort() async {
    let rig = Rig()
    defer { rig.done() }
    rig.world.answering = [] // the device doesn't answer: unreachable
    await rig.bridge.start(.manual)
    await rig.bridge.start(.retry) // two failures: 60 s to wait
    #expect(rig.bridge.memory.failures == 2 && rig.bridge.memory.lastFailureUnreachable)
    var started: [StartReason] = []
    let sup = BridgeSupervisor(all: {
        [rig.bridge]
    }, wanted: { _ in
        true
    },
    start: { _, r in
        started.append(r)
    }, now: {
        rig.world.now
    })
    sup.retry()
    try? await Task.sleep(for: .milliseconds(200)) // its look at the port, still shut
    #expect(started.isEmpty)
    rig.world.answering = ["127.0.0.1"]
    #expect(await eventuallyOnMain {
        sup.retry()
        return started.contains(.retry)
    })
    #expect(rig.bridge.memory.failures == 0)
}

/// A failure on this Mac's side (here: no LAN address) isn't fixed by the device answering,
/// so its wait isn't cut short by a port that answers.
@MainActor @Test func aPortThatAnswersDoesntCutAWaitForThisMacsOwnFailure() async {
    let rig = Rig()
    defer { rig.done() }
    rig.world.lan = nil
    await rig.bridge.start(.manual)
    await rig.bridge.start(.retry)
    #expect(!rig.bridge.memory.lastFailureUnreachable)
    var started = 0
    let sup = BridgeSupervisor(all: {
        [rig.bridge]
    }, wanted: { _ in
        true
    },
    start: { _, _ in
        started += 1
    }, now: {
        rig.world.now
    })
    for _ in 0 ..< 3 {
        sup.retry()
        try? await Task.sleep(for: .milliseconds(50))
    }
    #expect(started == 0)
    rig.world.now += 61
    sup.retry()
    #expect(started == 1) // waited out, then retried
}

/// A failure just after a tick is still due on the tick its wait points at, not the one after
/// (the timer's drift is within the second of slack).
@MainActor @Test func aRetryIsntPushedToTheTickAfter() {
    let m = DeviceMemory(), tick = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let rig = Rig(memory: m)
    defer { rig.done() }
    rig.bridge.fail("down") // errored, as it would be
    m.resetBackoff()
    m.failed(at: tick + 0.4, unreachable: true) // the retry started at the tick failed soon after
    var started = 0
    let sup = BridgeSupervisor(all: {
        [rig.bridge]
    }, wanted: { _ in
        true
    },
    start: { _, _ in
        started += 1
    }, now: {
        tick + 30
    })
    sup.retry()
    #expect(started == 1)
}

/// A blocked bridge stopped for a new address, or rebuilt: its start is turned away, it says
/// why again, and stays an error — so `roamrun up` still gives up instead of sitting at Off.
@MainActor @Test func aBlockedBridgeTurnedAwayKeepsItsErrorAndTheCLIStillGivesUp() async {
    let rig = Rig()
    defer { rig.done() }
    await rig.bridge.start(.manual)
    rig.watcher.subscribers[rig.id]?.onExit("log stream exited (status 64): Must be admin")
    guard case .error(let why) = rig.bridge.state else { Issue.record("not an error")
        return
    }
    var gaveUp = 0
    let sup = BridgeSupervisor(all: {
        [rig.bridge]
    }, wanted: { _ in
        true
    }, start: { list, reason in
        for b in list { // as roamrun up's start does
            if StartPolicy.of(reason).restarts {
                b.stop()
            }
            b.requestStart(reason)
        }
    }, gaveUp: { _ in
        gaveUp += 1
    })
    sup.lanAddressChanged()
    #expect(await eventuallyOnMain {
        rig.bridge.state == .error(why)
    })
    sup.retry()
    #expect(gaveUp == 1)
}

/// Waking: whatever failed before the sleep, the next retry is a short wait again.
@MainActor @Test func wakingStartsTheRetriesShortAgain() async {
    let rig = Rig()
    defer { rig.done() }
    rig.world.lan = nil
    await rig.bridge.start(.manual)
    await rig.bridge.start(.retry)
    #expect(rig.bridge.memory.failures == 2)
    BridgeSupervisor(all: {
        [rig.bridge]
    }, wanted: { _ in
        true
    }, start: { _, _ in }).woke()
    #expect(rig.bridge.memory.failures == 0)
}

/// The claim follows the reason: against an errored `roamrun up` entry, the app's only Start
/// takes the device; a `roamrun up` takes it whatever the reason.
@MainActor @Test(arguments: StartReason.allCases, [false, true])
func claimByReason(_ r: StartReason, fromCLI: Bool) {
    let rig = Rig()
    rig.world.cli = fromCLI
    defer { rig.done() }
    let other = StatusFile.Entry(
        pid: 4242,
        cli: true,
        udid: nil,
        status: BridgeStatus.error.title,
        detail: "",
        ready: false,
        tunnelPorts: [],
        updated: .now,
        state: BridgeStatus.error.rawValue
    )
    #expect(StatusFile.write(rig.id, other, in: rig.dir, live: { _ in
        true
    }) == .written)
    let takes = fromCLI || r == .manual // 2a: Find RemotePairing Port no longer takes (F16)
    #expect((rig.bridge.claimDevice(r) == .written) == takes, "\(r) fromCLI: \(fromCLI)")
}

/// Which bridges the supervisor hands back, and with which reason.
@MainActor @Test func theSupervisorRetriesRestartsPausesAndNudgesTheRightBridges() async {
    let on = Rig(), off = Rig(), stuck = Rig(), active = Rig()
    defer { [on, off, stuck, active].forEach {
        $0.done()
    } }
    for r in [on, off, stuck] {
        r.world.lan = nil
        await r.bridge.start(.manual)
    } // errored: no LAN address
    await active.bridge.start(.manual)
    // A block retrying can't clear, on `stuck`: no admin rights for `log stream`.
    stuck.world.lan = "127.0.0.1"
    await stuck.bridge.start(.manual)
    stuck.watcher.subscribers[stuck.id]?.onExit("log stream exited (status 64): Must be admin")
    #expect(!stuck.bridge.autoRetry && stuck.bridge.status == .error)

    var started: [(UUID, StartReason)] = []
    var gaveUp: [UUID] = []
    let wanted: Set<UUID> = [on.id, stuck.id, active.id]
    let sup = BridgeSupervisor(all: {
                                   [on.bridge, off.bridge, stuck.bridge, active.bridge]
                               },
                               wanted: {
                                   wanted.contains($0.profile.id)
                               },
                               start: { list, reason in
                                   started += list.map {
                                       ($0.profile.id, reason)
                                   }
                               },
                               gaveUp: {
                                   gaveUp.append($0.profile.id)
                               })
    sup.retry()
    #expect(started.map(\.0) == [on.id] && started.allSatisfy {
        $0.1 == .retry
    }) // not `off`: not left on
    #expect(gaveUp == [stuck.id])

    started = []
    sup.lanAddressChanged()
    #expect(Set(started.map(\.0)) == [on.id, stuck.id, active.id] && started.allSatisfy {
        $0.1 == .networkChange
    })

    let renewedBefore = active.record.renewed
    sup.woke()
    #expect(active.record.renewed == renewedBefore + 1) // only an active one re-announces

    sup.lanAddressLost()
    #expect(active.bridge.status == .error)
    #expect(on.bridge.status == .error) // already errored: left as it was
}

/// Standing aside, the supervisor's 10 s look goes to resumeIfAway.
@MainActor @Test func theSupervisorLooksAgainAtBridgesStandingAside() async {
    let rig = Rig()
    defer { rig.done() }
    rig.world.onLAN = true
    await rig.bridge.start(.manual)
    rig.world.onLAN = false
    let sup = BridgeSupervisor(all: {
        [rig.bridge]
    }, wanted: { _ in
        true
    }, start: { _, _ in })
    // As the 10 s timer would: again and again until three misses in a row resume it. A look
    // while the last one still runs is skipped, as it is in the app.
    #expect(await eventuallyOnMain {
        sup.lookAgainIfAway()
        return rig.bridge.status == .waiting
    })
}
