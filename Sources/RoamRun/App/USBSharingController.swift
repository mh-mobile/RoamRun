import Foundation
import Combine

/// The share running on this Mac: the app's own, or a `roamrun share`'s.
struct USBShareNow: Equatable {
    var udid: String
    var device: String?
    var mac: String
    var connected: Bool
    /// Set for a share run in Terminal.
    var terminalPID: Int32?

    func shares(_ udid: String?) -> Bool {
        udid?.caseInsensitiveCompare(self.udid) == .orderedSame
    }
}

@MainActor
final class USBSharingController: ObservableObject {
    @Published private(set) var devices: [USBDevice] = []
    @Published private(set) var macs: [MeshDevice] = []
    @Published private(set) var refreshing = false
    @Published private(set) var starting = false
    @Published private(set) var sharedDevice: USBDevice?
    @Published private(set) var allowedMac: MeshDevice?
    @Published private(set) var connected = false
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
            return .init(udid: device.id, device: device.name, mac: mac.name, connected: connected)
        }
        return terminal.map {
            .init(udid: $0.udid, device: $0.device, mac: $0.mac, connected: $0.connected, terminalPID: $0.pid)
        }
    }

    /// With the coordinator's poll of the status file.
    func refreshTerminal(in dir: URL = ProfileStore.directory, live: ShareRecord.Liveness = ShareRecord.isLive) {
        guard Snapshot.fakeUSBDevices == nil else { return }
        let found = ShareRecord.read(in: dir, live: live)
        if found != terminal {
            terminal = found
        }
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
            macs = Snapshot.fakeMacs ?? []
            if let state = Snapshot.fakeUSBState {
                sharedDevice = fake.first
                allowedMac = macs.last
                connected = state == "sharing"
            }
            return
        }
        refreshing = true
        defer { refreshing = false }
        let client = TailscaleClient.fromSettings()
        async let found = Blocking.run {
            USBDevice.discover()
        }
        async let peers = Blocking.run {
            Result {
                try client.listDevices()
            }
        }
        devices = await found
        switch await peers {
        case .success(let all):
            discoveryError = nil
            macs = all.filter {
                $0.isMac && $0.ipv4.map(WiredShare.isTailnetIPv4) == true
            }
            .sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        case .failure(let failure): discoveryError = failure.localizedDescription
        }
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
                        throw RelayError.bindFailed("Connect and unlock the selected iPhone, then try again.")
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
                                    })
            share = server
            connected = true
            try await server.start()
            guard generation == mine else { server.stop()
                return
            }
            allowedMac = peer
            sharedDevice = device
            starting = false
        } catch {
            guard generation == mine else { return }
            stop()
            self.error = "Couldn't start USB sharing: \(error.localizedDescription). If a sharing command is running in Terminal, stop it first."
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
        error = nil
    }
}
