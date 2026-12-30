import SwiftUI

struct USBSharingView: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @ObservedObject var sharing: USBSharingController
    @Environment(\.dismiss) private var dismiss
    @State private var deviceID = ""
    @State private var macID = ""

    private var device: USBDevice? {
        sharing.devices.first {
            $0.id == deviceID
        }
    }

    private var mac: MeshDevice? {
        sharing.macs.first {
            $0.id == macID
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                Image(systemName: "cable.connector")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("USB Sharing").font(.title2.weight(.semibold))
                    Text("Use an iPhone plugged into this Mac from Xcode on another Mac.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let share = sharing.now {
                VStack(alignment: .leading, spacing: 10) {
                    Label(share.connected ? "Sharing \(coordinator.name(of: share))" : "Waiting for the USB device",
                          systemImage: share.connected ? "checkmark.circle.fill" : "cable.connector")
                        .font(.headline)
                        .foregroundStyle(share.connected ? Color.green : .orange)
                    Text("Only \(share.mac) can use this device.")
                    Text(!share.connected
                        ? "Reconnect and unlock the device. Sharing resumes when it becomes available."
                        : share.terminalPID == nil
                        ? "Keep RoamRun open and the device connected. Sharing continues when you close this window."
                        : "Keep the device connected.")
                        .foregroundStyle(.secondary)
                    if let pid = share.terminalPID {
                        Label("Running from Terminal (roamrun share, pid \(String(pid)))", systemImage: "terminal")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12).fill(.quaternary.opacity(0.5)))
                Text(
                    "On \(share.mac), select the saved device in RoamRun. Under Connection, choose USB on another Mac and select this Mac."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Connected device").font(.headline)
                    if sharing.devices.isEmpty {
                        HStack(spacing: 8) {
                            if sharing.refreshing {
                                ProgressView().controlSize(.small)
                            }
                            Text(sharing
                                .refreshing ? "Looking for USB devices…" :
                                "Connect and unlock your iPhone to see it here.")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Picker("Connected device", selection: $deviceID) {
                            Text("Choose a device…").tag("")
                            ForEach(sharing.devices) {
                                Text($0.label).tag($0.id)
                            }
                        }
                        .labelsHidden()
                        .accessibilityIdentifier("usb-device-picker")
                    }
                }
                .disabled(sharing.starting)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Allow Xcode on").font(.headline)
                    Picker("Xcode Mac", selection: $macID) {
                        Text("Choose a Mac…").tag("")
                        ForEach(sharing.macs) {
                            Text($0.label).tag($0.id)
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("usb-allowed-mac-picker")
                    if sharing.macs.isEmpty, !sharing.refreshing, sharing.discoveryError == nil {
                        Text("No other Macs found. Connect your Xcode Mac to Tailscale, then refresh.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Text(
                        "Both Macs need Tailscale. The iPhone must already be paired with your Xcode Mac and saved in RoamRun there."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                .disabled(sharing.starting)
            }

            if let error = sharing.error ?? sharing.discoveryError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button {
                    Task {
                        await sharing.refresh()
                    }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(sharing.refreshing || sharing.starting)
                Spacer()
                Button("Done") {
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                if sharing.now != nil || sharing.starting {
                    Button(sharing.starting ? "Cancel Sharing" : "Stop Sharing", role: .destructive) {
                        sharing.stopNow()
                    }
                } else {
                    Button("Start Sharing") {
                        guard let device, let mac else { return }
                        Task {
                            await sharing.start(device: device, allowing: mac)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(device == nil || mac == nil)
                    .accessibilityIdentifier("usb-start-sharing")
                }
            }
            if sharing.starting {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Starting USB sharing…").foregroundStyle(.secondary)
                }
            }
        }
        .padding(24)
        .frame(width: 510)
        .task {
            while !Task.isCancelled {
                await sharing.refresh()
                if deviceID.isEmpty, sharing.devices.count == 1 {
                    deviceID = sharing.devices[0].id
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
}
