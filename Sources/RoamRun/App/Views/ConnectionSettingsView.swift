import SwiftUI

struct ConnectionSettingsView: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @Environment(\.dismiss) private var dismiss
    let profile: DeviceProfile
    @State private var useUSB: Bool
    @State private var host: String
    @State private var proxy: SOCKSDraft
    @State private var progress: String?
    @State private var result: Feedback?

    private enum Feedback {
        case answered, failed(String)
    }

    /// Opens on the saved route, whatever a Terminal bridge runs through.
    init(profile: DeviceProfile) {
        self.profile = profile
        _useUSB = State(initialValue: profile.wiredPeer != nil)
        _host = State(initialValue: profile.wiredPeer?.host ?? "")
        _proxy = State(initialValue: SOCKSDraft(profile.socks))
    }

    private var chosen: WiredPeer? {
        useUSB ? WiredPeer(host: host) : nil
    }

    private var unchanged: Bool {
        chosen == profile.wiredPeer && proxy.unchanged(from: profile.socks)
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
            if #available(macOS 14, *) {
                proxyFields
            } else if profile.socks?.enabled == true {
                Toggle("Use SOCKS5 proxy (requires macOS 14)", isOn: $proxy.enabled)
            }
            Text("The connection is remembered. Changing it reconnects a running bridge.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if case .failed(let error) = result {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if case .answered = result {
                Label("Device answered through SOCKS5", systemImage: "checkmark.circle").foregroundStyle(.green)
            }
            Divider()
            HStack {
                if let progress {
                    ProgressView().controlSize(.small)
                    Text(progress).foregroundStyle(.secondary)
                } else if #available(macOS 14, *), proxy.enabled {
                    Button("Test Connection", action: testConnection).accessibilityIdentifier("test-socks5")
                }
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                Button("Save Connection") {
                    progress = "Updating connection…"
                    result = nil
                    Task {
                        defer { progress = nil }
                        if let error = await coordinator.setConnection(profile.id, via: chosen, draft: proxy) {
                            result = .failed(error)
                        } else {
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(unchanged || useUSB && !WiredShare.isTailnetIPv4(host))
                .accessibilityIdentifier("save-device-connection")
            }
        }
        .padding(24)
        .frame(width: 510)
        .disabled(progress != nil)
        .interactiveDismissDisabled(progress != nil)
        .onChange(of: proxy) { _ in
            result = nil
        }
        .onChange(of: chosen) { _ in
            result = nil
        }
        .onAppear {
            coordinator.refreshTailscale()
        }
    }

    @ViewBuilder private var proxyFields: some View {
        Toggle(useUSB ? "Use SOCKS5 proxy for device control" : "Use SOCKS5 proxy", isOn: $proxy.enabled)
            .accessibilityIdentifier("enable-socks5")
        if proxy.enabled {
            Form {
                LabeledContent("Server") {
                    TextField("Server", text: $proxy.host, prompt: Text("IP address or hostname")).labelsHidden()
                    Text("Port")
                    TextField("Port", text: $proxy.port, prompt: Text("1080")).labelsHidden().frame(width: 70)
                }
                Picker("Authentication", selection: $proxy.authenticate) {
                    Text("None").tag(false)
                    Text("Username and password").tag(true)
                }
                if proxy.authenticate {
                    TextField("Username", text: $proxy.username)
                    SecureField("Password", text: $proxy.password)
                    if let saved = profile.socks, saved.credentialID != nil,
                       proxy.host == saved.host, proxy.port == String(saved.port)
                    {
                        Text("Leave both fields blank to keep the Keychain login.").font(.caption)
                    }
                    if !SOCKSSettings.isLoopback(.init(proxy.host)) {
                        Text("SOCKS5 sends the login unencrypted. Use an encrypted connection to the proxy.")
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .formStyle(.columns)
        }
    }

    private func testConnection() {
        guard Snapshot.path == nil, Snapshot.fakeProfiles == nil else { return }
        progress = "Testing…"
        result = nil
        Task {
            defer { progress = nil }
            do {
                let edit = try proxy.connection(previous: profile.socks)
                guard let route = try await edit.settings?.proxy(for: profile, login: edit.login, retry: true)
                else { return }
                switch await ReachabilityProbe.probe(host: profile.providerIP, port: profile.remotePairingPort,
                                                     timeout: 8, proxy: route, handshake: true)
                {
                case .answered: result = .answered
                case .authenticationFailed: result = .failed(SOCKSError.authenticationFailed)
                case .unreachable: result =
                    .failed("No RemotePairing reply. Check the proxy, login and device connection.")
                }
            } catch {
                result = .failed(error.localizedDescription)
            }
        }
    }
}
