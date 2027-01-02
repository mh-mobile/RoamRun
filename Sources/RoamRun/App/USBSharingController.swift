import Foundation
import Combine

/// The share running on this Mac: the app's own, or a `roamrun share`'s.
struct USBShareNow: Equatable {
    var udid: String
    var device: String?
    var mac: String
    var connected: Bool
    var trouble: ShareTrouble?
    /// Set for a share run in Terminal.
    var terminalPID: Int32?

    /// What keeps the other Mac from using it, and what to do; nil while nothing does.
    var problem: (short: String, advice: String)? {
        guard connected else {
            return ("Waiting for the cable", "Connect and unlock the device. Sharing goes on by itself.")
        }
        switch trouble {
        case nil: return nil
        case .offline:
            return (
                "Not reachable over Tailscale",
                "This Mac isn't listening on its Tailscale address now. Turn Tailscale on; "
                    + "if its address changed, stop sharing and start it again."
            )
        case .noPort:
            return (
                "The device's port isn't found",
                "The device is on the cable, but its RemotePairing port wasn't found, so "
                    + "the other Mac may not reach it now. Keep it unlocked; RoamRun keeps looking."
            )
        case .denied:
            return ("Local network blocked", "macOS is blocking access to the local network, so nothing reaches the "
                +
                "device. Turn on RoamRun\(terminalPID == nil ? "" : " and your terminal app") in System Settings › Privacy & Security › Local Network. If \(terminalPID == nil ? "it is" : "both are") already on, see Limitations and known issues in the README.")
        }
    }

    func shares(_ udid: String?) -> Bool {
        udid?.caseInsensitiveCompare(self.udid) == .orderedSame
    }
}

@MainActor
final class USBSharingController: ObservableObject {
    @Published private(set) var devices: [USBDevice] = []
    @Published private(set) var macs: [MeshDevice] = []
    /// This Mac as the other one lists it: "name (address)".
    @Published private(set) var thisMac: String?
    @Published private(set) var refreshing = false
    /// A look has ended: the later ones, every 10 s while the window is open, don't say "Looking…" again.
    @Published private(set) var looked = false
    @Published private(set) var starting = false
    @Published private(set) var sharedDevice: USBDevice?
    @Published private(set) var allowedMac: MeshDevice?
    @Published private(set) var connected = false
    @Published private(set) var trouble: ShareTrouble?
    @Published private(set) var error: String?
    @Published private(set) var discoveryError: String?
    /// A `roamrun share` in Terminal.
    @Published private(set) var terminal: ShareRecord?
    private var share: WiredShare?
    private var generation = UUID()

    var isSharing: Bool {
        sharedDevice != nil
    }

    var now: USBShareNow? {
        if let device = sharedDevice, let mac = allowedMac {
            return .init(udid: device.id, device: device.name, mac: mac.name, connected: connected, trouble: trouble)
        }
        return terminal.map {
            .init(udid: $0.udid, device: $0.device, mac: $0.mac, connected: $0.connected, trouble: $0.trouble,
                  terminalPID: $0.pid)
        }
    }

    /// With the coordinator's poll of the status file.
    func refreshTerminal(in dir: URL = ProfileStore.directory, live: ShareRecord.Liveness = ShareRecord.isLive) {
        guard Snapshot.fakeUSBDevices == nil else { return }
        let found = ShareRecord.read(in: dir, live: live).flatMap {
            $0.pid == getpid() ? nil : $0
        }
        if found != terminal {
            terminal = found
        }
        // A start that failed on a Terminal share's port: that share shows now.
        if found != nil, error != nil {
            error = nil
        }
    }

    /// The window closed on it: seen. One that comes later waits for the window to open.
    func forgetError() {
        error = nil
    }

    /// Stops what `now` shows; a Terminal share removes its record as it ends.
    func stopNow() {
        guard !isSharing, !starting else { stop()
            return
        }
        // Read and checked again: the PID must still be that share's.
        guard let record = ShareRecord.read(), record.pid != getpid() else { terminal = nil
            return
        }
        kill(record.pid, SIGTERM)
    }

    func refresh() async {
        guard !refreshing else { return }
        if let fake = Snapshot.fakeUSBDevices {
            devices = fake
            looked = true
            macs = Snapshot.fakeMacs ?? []
            if let state = Snapshot.fakeUSBState {
                sharedDevice = fake.first
                allowedMac = macs.last
                trouble = ShareTrouble(rawValue: state)
                connected = state == "sharing" || trouble != nil
                thisMac = "macbook-pro (100.64.0.20)"
            }
            return
        }
        refreshing = true
        defer {
            refreshing = false
            looked = true
        }
        let client = TailscaleClient.fromSettings()
        async let found = Blocking.run {
            USBDevice.discover()
        }
        async let peers = Blocking.run {
            Result {
                try client.mesh()
            }
        }
        devices = await found
        switch await peers {
        case .success(let mesh):
            discoveryError = nil
            thisMac = Self.label(dnsName: mesh.ownDNSName, ips: mesh.ownIPs)
            macs = mesh.peers
                .filter {
                    $0.isMac && $0.ipv4.map(WiredShare.isTailnetIPv4) == true
                }
                .sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
        case .failure(let failure): discoveryError = failure.localizedDescription
        }
    }

    nonisolated static func label(dnsName: String, ips: [String]) -> String? {
        let name = String(dnsName.prefix {
            $0 != "."
        })
        guard let ip = ips.first(where: WiredShare.isTailnetIPv4) else { return name.isEmpty ? nil : name }
        return name.isEmpty ? ip : "\(name) (\(ip))"
    }

    func start(device: USBDevice, allowing mac: MeshDevice) async {
        guard !starting, now == nil, Snapshot.path == nil, Snapshot.fakeProfiles == nil else { return }
        let mine = UUID()
        generation = mine
        starting = true
        error = nil
        let client = TailscaleClient.fromSettings()
        do {
            let resolved = await Blocking.run {
                Result { () -> (String, MeshDevice, USBEndpoint) in
                    guard let own = try client.selfIPv4(),
                          let peer = try client.listDevices().first(where: {
                              $0.id == mac.id && $0.isMac
                          }),
                          let ip = peer.ipv4, WiredShare.isTailnetIPv4(ip), own != ip
                    else {
                        throw RelayError.bindFailed("Connect both Macs to Tailscale, then choose the Xcode Mac again.")
                    }
                    guard let endpoint = USBEndpoint.discover(udid: device.id) else {
                        throw RelayError.bindFailed("Connect and unlock the selected device, then try again.")
                    }
                    return (own, peer, endpoint)
                }
            }
            guard generation == mine else { return }
            let (own, peer, endpoint) = try resolved.get()
            let server = WiredShare(localIP: own, allowedIP: peer.ipv4!, allowedID: peer.id, endpoint: endpoint,
                                    discover: {
                                        USBEndpoint.discover(udid: device.id)
                                    },
                                    owner: {
                                        client.owner(of: $0)
                                    },
                                    onEndpoint: { [weak self] endpoint in
                                        Task { @MainActor in
                                            guard let self, self.generation == mine else { return }
                                            self.connected = endpoint != nil
                                        }
                                    },
                                    onTrouble: { [weak self] trouble in
                                        Task { @MainActor in
                                            guard let self, self.generation == mine else { return }
                                            self.trouble = trouble
                                        }
                                    })
            share = server
            connected = true
            try await server.start()
            guard generation == mine else { server.stop()
                return
            }
            await server.check() // "Starting" until it is known whether the device's port is there
            guard generation == mine else { return }
            allowedMac = peer
            sharedDevice = device
            starting = false
        } catch {
            guard generation == mine else { return }
            stop()
            self.error = "Couldn't start USB sharing: \(error.localizedDescription)"
        }
    }

    func stop() {
        generation = UUID()
        share?.stop()
        share = nil
        starting = false
        sharedDevice = nil
        allowedMac = nil
        connected = false
        trouble = nil
        error = nil
    }
}
