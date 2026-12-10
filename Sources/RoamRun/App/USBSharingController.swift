import Foundation
import Combine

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
    private var share: WiredShare?
    private var generation = UUID()

    var isSharing: Bool {
        sharedDevice != nil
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
        guard !starting, !isSharing, Snapshot.path == nil, Snapshot.fakeProfiles == nil else { return }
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
            let server = WiredShare(localIP: own, allowedIP: peer.ipv4!, endpoint: endpoint,
                                    discover: {
                                        USBEndpoint.discover(udid: device.id)
                                    },
                                    onEndpoint: { [weak self] endpoint in
                                        Task { @MainActor in
                                            guard let self, self.generation == mine else { return }
                                            self.connected = endpoint != nil
                                        }
                                    },
                                    onFailure: { [weak self] message in
                                        Task { @MainActor in
                                            guard let self, self.generation == mine else { return }
                                            self.stop()
                                            self.error = "USB sharing stopped: \(message). Start sharing again after Tailscale reconnects."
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
