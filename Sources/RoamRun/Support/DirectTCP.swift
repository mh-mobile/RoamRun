import Network

enum DirectTCP {
    static func parameters(keepalive: Bool = false) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        // Nagle plus delayed ACK adds a round trip to lldb's small requests.
        tcp.noDelay = true
        if keepalive {
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 10
            tcp.keepaliveInterval = 5
            tcp.keepaliveCount = 3 // a sleeping peer never sends FIN
        }
        let parameters = NWParameters(tls: nil, tcp: tcp)
        // Ignore system proxies unless a route is explicitly selected for this device.
        parameters.preferNoProxies = true
        return parameters
    }

    static func deviceConnection(to endpoint: NWEndpoint, proxy: SOCKSProxy?,
                                 keepalive: Bool = false) -> NWConnection?
    {
        let options = parameters(keepalive: keepalive)
        if let proxy {
            guard !proxy.loginRejected, case .hostPort(let target, _) = endpoint,
                  !SOCKSSettings.isLoopback(target) else { return nil }
            options.preferNoProxies = false
            options.setPrivacyContext(proxy.context)
        }
        return NWConnection(to: endpoint, using: options)
    }
}
