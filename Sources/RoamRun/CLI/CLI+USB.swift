import Foundation
import Network

extension CLI {
    /// The other Mac that `--allow` or `--via` names, by its Tailscale address or as `TailscaleClient.peer`
    /// reads names; throws what to tell the person instead.
    nonisolated static func tailnetMac(_ wanted: String, in mesh: TailscaleClient.Mesh) throws -> MeshDevice {
        var all = mesh // with this Mac, to say so when it is the one named
        all.peers.append(MeshDevice(id: mesh.ownID, name: "", os: "macOS", ips: mesh.ownIPs, online: true,
                                    dnsName: mesh.ownDNSName.trimmingCharacters(in: ["."])))
        let byAddress = all.peers.first {
            $0.ips.contains(wanted)
        }
        let named = byAddress.map(TailscaleClient.NamedPeer.one) ?? TailscaleClient.peer(named: wanted, in: all)
        let mac: MeshDevice
        switch named {
        case .one(let found): mac = found
        case .none: throw RelayError.bindFailed(
                "nothing named \(wanted) on this Mac's tailnet. Use the other Mac's Tailscale name (one of another tailnet: its whole name) or its Tailscale IPv4 address."
            )
        case .several(let names): throw RelayError.bindFailed(
                "\(wanted) names more than one machine (\(names.joined(separator: ", "))). Use the Mac's Tailscale IPv4 address."
            )
        }
        if mac == all.peers.last {
            throw RelayError.bindFailed("\(wanted) is this Mac. Name the other one.")
        }
        guard mac.isMac || mac.os.isEmpty else {
            throw RelayError.bindFailed("\(wanted) is not a Mac (Tailscale says \(mac.os)).")
        }
        guard mac.ipv4.map(WiredShare.isTailnetIPv4) == true else {
            throw RelayError.bindFailed("\(wanted) has no Tailscale IPv4 address, which USB sharing needs.")
        }
        return mac
    }

    /// `--via`'s Mac: a Tailscale IPv4 address as given, a name looked up on Tailscale.
    static func viaPeer(_ wanted: String) -> WiredPeer {
        if WiredShare.isTailnetIPv4(wanted) {
            return WiredPeer(host: wanted)
        }
        guard IPv4Address(wanted) == nil, IPv6Address(wanted) == nil else {
            fail("--via takes the USB Mac's Tailscale IPv4 address (100.64.0.0/10) or Tailscale name")
        }
        let mesh: TailscaleClient.Mesh
        do {
            mesh = try TailscaleClient.fromSettings().mesh()
        } catch {
            stop(
                "--via \(wanted): Tailscale couldn't list its machines (\(error.localizedDescription)). Use the Mac's Tailscale IPv4 address."
            )
        }
        do {
            return WiredPeer(host: try tailnetMac(wanted, in: mesh).ipv4!)
        } catch {
            stop("--via: \(error.localizedDescription)")
        }
    }

    /// The app's window, sidebar and device page show it, and stop it by its PID.
    private static var shareRecord: ShareRecord? {
        didSet {
            guard let shareRecord else {
                ShareRecord.remove(by: getpid())
                return
            }
            do { try shareRecord.write() } catch {
                note("roamrun: the app won't show this share (\(error.localizedDescription))")
            }
        }
    }

    /// The devices on USB with their UDIDs, which this Mac shows nowhere handy.
    nonisolated static func onUSB(_ seen: [USBDevice]) -> String {
        seen.isEmpty ? "No device is connected by USB now, or it is locked." : "Connected by USB now:" + seen.map {
            "\n  \($0.id)  \($0.name)"
        }
        .joined()
    }

    static func share(_ parsed: Parsed) {
        guard let udid = parsed.words.first, WiredRequest.identity(udid) != nil,
              let allowed = parsed.values["--allow"]
        else {
            fail("usage: roamrun share <udid> --allow <Tailscale Mac name or IPv4>\n" + onUSB(USBDevice.discover()))
        }
        Task {
            do {
                let resolved = await Blocking.run {
                    Result<(String, MeshDevice), Error> {
                        let client = TailscaleClient.fromSettings()
                        guard let own = try client.selfIPv4() else {
                            throw RelayError.bindFailed("This Mac has no Tailscale IPv4 address.")
                        }
                        let mesh = try client.mesh()
                        do {
                            return (own, try tailnetMac(allowed, in: mesh))
                        } catch {
                            throw RelayError.bindFailed("--allow: \(error.localizedDescription)")
                        }
                    }
                }
                let (own, peer) = try resolved.get()
                let allowedIP = peer.ipv4!
                let seen = await Blocking.run {
                    USBDevice.discover()
                }
                guard let endpoint = USBEndpoint.of(udid, in: seen) else {
                    stop("USB device \(udid) was not found. Connect and unlock it.\n" + onUSB(seen))
                }
                let client = TailscaleClient.fromSettings()
                let share = WiredShare(localIP: own, allowedIP: allowedIP, allowedID: peer.id, endpoint: endpoint,
                                       discover: {
                                           USBEndpoint.discover(udid: udid)
                                       },
                                       owner: {
                                           client.owner(of: $0)
                                       },
                                       onEndpoint: { endpoint in
                                           print(endpoint.map {
                                               "USB device seen at \($0.address)"
                                           } ?? "USB device not seen; nothing new is accepted until it is back.")
                                           Task { @MainActor in
                                               shareRecord?.connected = endpoint != nil
                                           }
                                       },
                                       onEvent: { message in
                                           print(message)
                                       },
                                       onTrouble: { trouble in
                                           Task { @MainActor in
                                               shareRecord?.trouble = trouble
                                           }
                                       })
                try await share.start()
                var sources: [AnyObject] = [share]
                for sig in Proc.ignoresHangup ? [SIGINT, SIGTERM] : [SIGINT, SIGTERM, SIGHUP] {
                    signal(sig, SIG_IGN)
                    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
                    source.setEventHandler {
                        share.stop()
                        shareRecord = nil
                        print("\nUSB sharing stopped.")
                        exit(0)
                    }
                    source.resume()
                    sources.append(source as AnyObject)
                }
                keepAlive = sources
                print("Sharing USB device \(udid) at \(endpoint.address)")
                print(
                    "Listening on \(own):\(WiredPeer.port); allowing only \(peer.dnsName.isEmpty ? peer.name : peer.dnsName) (\(allowedIP)). Ctrl-C to stop."
                )
                print("On the Xcode Mac: roamrun up <saved-device-name> --via \(own) -v")
                await share.check() // after those lines: what it finds wrong is said last
                // For the app, once it is known whether the device's port is there.
                let state = share.state
                shareRecord = ShareRecord(pid: getpid(), started: StatusFile.myStart, udid: endpoint.udid,
                                          device: seen.first {
                                              WiredRequest.identity($0.id) == WiredRequest.identity(udid)
                                          }?.name,
                                          mac: peer.name, connected: state.connected, trouble: state.trouble)
            } catch { stop(error.localizedDescription) }
        }
    }
}
