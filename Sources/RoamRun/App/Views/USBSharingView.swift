import SwiftUI

struct USBSharingView: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @ObservedObject var sharing: USBSharingController
    @Environment(\.dismiss) private var dismiss
    @State private var deviceID = ""
    @State private var autoID = "" // the device chosen for the user, not by them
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

    /// The device chosen after a look, and the one chosen for the user. The only device is chosen for them; one that
    /// stayed chosen beside another, or that they chose, is never replaced while a look misses it.
    nonisolated static func choice(_ chosen: String, auto: String, among seen: [String]) -> (String, String) {
        if seen.count > 1 {
            return (chosen, "")
        }
        guard chosen == auto, let only = seen.first else { return (chosen, auto) }
        return (only, only)
    }

    private func look() async {
        await sharing.refresh()
        (deviceID, autoID) = Self.choice(deviceID, auto: autoID, among: sharing.devices.map(\.id))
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
                    Text("Use an iPhone or iPad plugged into this Mac from Xcode on another Mac.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let share = sharing.now {
                VStack(alignment: .leading, spacing: 10) {
                    Label(share.problem?.short ?? "Sharing \(coordinator.name(of: share))",
                          systemImage: share.problem == nil ? "checkmark.circle.fill" : "exclamationmark.triangle")
                        .font(.headline)
                        .foregroundStyle(share.problem == nil ? Color.green : .orange)
                    Text("Only \(share.mac) can use \(coordinator.name(of: share)) through this share.")
                        .fixedSize(horizontal: false, vertical: true)
                    Text(share.problem?.advice ?? (share.terminalPID == nil
                            ? "Keep RoamRun open and the device connected. Sharing continues when you close this window."
                            : "Keep the device connected."))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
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
                    "On \(share.mac), open RoamRun and select the device. Connection → Change… → USB on another Mac: choose \(sharing.thisMac ?? "this Mac"), then Save Connection. If the bridge is off, press Start Bridge."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Connected device").font(.headline)
                    if sharing.devices.isEmpty {
                        HStack(spacing: 8) {
                            if !sharing.looked {
                                ProgressView().controlSize(.small)
                            }
                            Text(sharing.looked ? "Connect and unlock your iPhone or iPad to see it here." :
                                "Looking for USB devices…")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Picker("Connected device", selection: $deviceID) {
                            Text("Choose a device…").tag("")
                            if !deviceID.isEmpty, device == nil {
                                Text("Selected device not found").tag(deviceID)
                            }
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
                    if sharing.macs.isEmpty, sharing.looked, sharing.discoveryError == nil {
                        Text(
                            "No other Macs found. Connect your Xcode Mac to Tailscale, then refresh. If Xcode is on this Mac, use Add Device instead."
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(
                        "Both Macs need Tailscale and the same version of RoamRun. The device must already be paired with your Xcode Mac and saved in RoamRun there."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
                        await look()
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
        .onDisappear {
            sharing.forgetError()
        }
        .task {
            while !Task.isCancelled {
                await look()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
}
