import SwiftUI

struct ConnectionSettingsView: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @Environment(\.dismiss) private var dismiss
    let profile: DeviceProfile
    @State private var useUSB: Bool
    @State private var host: String
    @State private var saving = false
    @State private var error: String?

    /// Opens on the saved route, whatever a Terminal bridge runs through.
    init(profile: DeviceProfile) {
        self.profile = profile
        _useUSB = State(initialValue: profile.wiredPeer != nil)
        _host = State(initialValue: profile.wiredPeer?.host ?? "")
    }

    private var chosen: WiredPeer? {
        useUSB ? WiredPeer(host: host) : nil
    }

    private var macs: [MeshDevice] {
        coordinator.tailscaleDevices
            .filter {
                $0.isMac && $0.ipv4.map(WiredShare.isTailnetIPv4) == true
            }
            .sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Connection").font(.title2.weight(.semibold))
            Text("Choose how this Mac reaches \(profile.displayName).")
                .foregroundStyle(.secondary)
            Picker("Connection", selection: $useUSB) {
                Text("Direct to device").tag(false)
                Text("USB on another Mac").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("device-connection-picker")

            if useUSB {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Mac with the USB cable").font(.headline)
                    HStack {
                        Picker("USB Mac", selection: $host) {
                            Text("Choose a Mac…").tag("")
                            if !host.isEmpty && !macs.contains(where: {
                                $0.ipv4 == host
                            }) {
                                Text("\(host) — saved Mac").tag(host)
                            }
                            ForEach(macs) { mac in
                                Text(mac.label).tag(mac.ipv4 ?? "")
                            }
                        }
                        .labelsHidden()
                        .accessibilityIdentifier("usb-host-picker")
                        Button {
                            coordinator.refreshTailscale()
                        } label: {
                            Label("Refresh Macs", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                        }
                        .help("Refresh Macs")
                    }
                    Text(
                        "On that Mac, open RoamRun → USB Sharing, choose the device and this Mac, then Start Sharing. Keep the device connected and unlocked."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    if let message = coordinator.tailscaleError {
                        Text(message)
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                Text("Reach the device through its own VPN connection. On the same Wi‑Fi, Xcode connects directly.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("The connection is remembered. Changing it reconnects a running bridge.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                if saving {
                    ProgressView().controlSize(.small)
                    Text("Updating connection…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                Button("Save Connection") {
                    saving = true
                    error = nil
                    Task {
                        error = await coordinator.setConnection(profile.id, via: chosen)
                        saving = false
                        if error == nil {
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(chosen == profile.wiredPeer || useUSB && !WiredShare.isTailnetIPv4(host))
                .accessibilityIdentifier("save-device-connection")
            }
        }
        .padding(24)
        .frame(width: 510)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .onChange(of: chosen) { _ in
            error = nil
        }
        .onAppear {
            coordinator.refreshTailscale()
        }
    }
}
