import Foundation

extension CLI {
    static func share(_ parsed: Parsed) {
        guard let udid = parsed.words.first, WiredRequest.identity(udid) != nil,
              let allowed = parsed.values["--allow"]
        else {
            fail("usage: roamrun share <udid> --allow <Tailscale Mac name or IPv4>")
        }
        Task {
            do {
                let resolved = await Blocking.run {
                    Result<(String, String), Error> {
                        let client = TailscaleClient.fromSettings()
                        guard let own = try client.selfIPv4() else {
                            throw RelayError.bindFailed("This Mac has no Tailscale IPv4 address.")
                        }
                        let peers = try client.listDevices().filter {
                            $0.name.caseInsensitiveCompare(allowed) == .orderedSame || $0.ips.contains(allowed)
                        }
                        guard peers.count == 1, let peer = peers.first?.ipv4 else {
                            throw RelayError
                                .bindFailed(
                                    "No unique Tailscale peer named \(allowed). Use its Tailscale IPv4 address."
                                )
                        }
                        return (own, peer)
                    }
                }
                let addresses = try resolved.get()
                guard let endpoint = await Blocking.run({
                    USBEndpoint.discover(udid: udid)
                }) else {
                    stop(
                        "USB device \(udid) was not found. Connect and unlock it, then check /usr/libexec/remotectl list."
                    )
                }
                let share = WiredShare(localIP: addresses.0, allowedIP: addresses.1, endpoint: endpoint,
                                       discover: {
                                           USBEndpoint.discover(udid: udid)
                                       },
                                       onEndpoint: { endpoint in
                                           print(endpoint.map {
                                               "USB device seen at \($0.address)"
                                           } ?? "USB device not seen; nothing new is accepted until it is back.")
                                       },
                                       onFailure: { message in
                                           Task { @MainActor in
                                               stop("USB sharing stopped: " + message)
                                           }
                                       })
                try await share.start()
                var sources: [AnyObject] = [share]
                for sig in [SIGINT, SIGTERM, SIGHUP] {
                    signal(sig, SIG_IGN)
                    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
                    source.setEventHandler {
                        share.stop()
                        print("\nUSB sharing stopped.")
                        exit(0)
                    }
                    source.resume()
                    sources.append(source as AnyObject)
                }
                keepAlive = sources
                print("Sharing USB device \(udid) at \(endpoint.address)")
                print("Listening on \(addresses.0):\(WiredPeer.port); allowing only \(addresses.1). Ctrl-C to stop.")
                print("On the Xcode Mac: roamrun up <saved-device-name> --via \(addresses.0) -v")
            } catch { stop(error.localizedDescription) }
        }
    }
}
