import DeviceControl
import Foundation
import os
import Network
import Security

/// Only these fields go in profiles.json. Switching a proxy off keeps its settings.
struct SOCKSSettings: Codable, Equatable, Sendable {
    var enabled = true
    var host: String
    var port: UInt16
    var credentialID: UUID?

    var endpoint: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    func checkDevice(_ ip: String) throws {
        if enabled, Self.isLoopback(.init(ip)) {
            throw SOCKSError("Use the device's mesh IP. Only the SOCKS5 server can be on localhost.")
        }
    }

    /// Build once per bridge or scan. Network.framework handles the SOCKS5 exchange.
    func proxy(for device: DeviceProfile, login: SOCKSLogin? = nil, retry: Bool = false,
               keychain: SOCKSKeychain = .shared) async throws -> SOCKSProxy?
    {
        guard enabled else { return nil }
        guard #available(macOS 14, *) else { throw SOCKSError("SOCKS5 requires macOS 14 or later.") }
        try checkDevice(device.providerIP)
        guard port != 0, let number = NWEndpoint.Port(rawValue: port) else { throw SOCKSError("Invalid SOCKS5 port.") }
        var credentials = login
        if credentials == nil, let account = account(for: device.id) {
            credentials = try await Blocking.run {
                Result {
                    try keychain.load(account, retry: retry)
                }
            }
            .get()
        }
        let server = NWEndpoint.hostPort(host: .init(host), port: number)
        var config = ProxyConfiguration(socksv5Proxy: server)
        if let credentials {
            config.applyCredential(username: credentials.username, password: credentials.password)
        }
        config.allowFailover = false
        let proxy = SOCKSProxy(serverWithoutLogin: credentials == nil ? server : nil)
        proxy.context.proxyConfigurations = [config]
        return proxy
    }

    // Never send a saved login to a different proxy or reuse it for another device.
    func account(for device: UUID) -> String? {
        credentialID.map {
            account(for: device, credential: $0)
        }
    }

    func account(for device: UUID, credential: UUID) -> String {
        "\(device.uuidString)/\(credential.uuidString)/\(endpoint)"
    }

    /// Network.framework can bypass an explicit proxy for a loopback destination.
    static func isLoopback(_ target: NWEndpoint.Host) -> Bool {
        switch target {
        case .ipv4(let ip): ip.rawValue.first == 127
        case .ipv6(let ip): ip.isLoopback || ip.asIPv4?.rawValue.first == 127
        case .name(let name, _): ["localhost", "localhost.", "[::1]"].contains(name.lowercased())
        @unknown default: false
        }
    }
}

/// A rejected login stops new dials on every relay of this bridge, without closing established tunnels.
final class SOCKSProxy: Sendable {
    let context = NWParameters.PrivacyContext(description: "RoamRun device bridge")
    private let serverWithoutLogin: NWEndpoint?
    private let rejected = OSAllocatedUnfairLock(initialState: false)

    init(serverWithoutLogin: NWEndpoint?) {
        self.serverWithoutLogin = serverWithoutLogin
    }

    /// Network.framework can report EINVAL for both a refused port and a missing login.
    func refusesAnonymousAccess(timeout: TimeInterval) async -> Bool {
        guard let serverWithoutLogin, timeout > 0, !Task.isCancelled else { return false }
        let connection = NWConnection(to: serverWithoutLogin, using: DirectTCP.parameters())
        let queue = DispatchQueue.global(qos: .utility)
        return await withCheckedContinuation { continuation in
            connection.start(queue: queue)
            // RFC 1928: offer only "no authentication". Only an explicit refusal stops the scan.
            connection.send(content: Data([5, 1, 0]), completion: .contentProcessed { _ in })
            connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { data, _, _, _ in
                connection.cancel()
                continuation.resume(returning: data == Data([5, 0xff]))
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                connection.cancel()
            }
        }
    }

    var loginRejected: Bool {
        rejected.withLock {
            $0
        }
    }

    func rejectLogin() {
        rejected.withLock {
            $0 = true
        }
    }
}

extension DeviceSession {
    /// Called on the control session's thread each time it opens a tunnel.
    convenience init(ip: String, port: UInt16, id: UUID, socks: SOCKSSettings?,
                     keychain: SOCKSKeychain = .shared, pairing: @escaping @Sendable () throws -> Data)
    {
        self.init(ip: ip, port: port, proxy: {
            guard let socks, socks.enabled else { return nil }
            try socks.checkDevice(ip)
            let login = try socks.account(for: id).map {
                try keychain.load($0)
            }
            return (socks.host, socks.port, login.map {
                ($0.username, $0.password)
            })
        }, pairing: pairing)
        if let account = socks?.account(for: id), socks?.enabled == true {
            onProxyRejection = {
                keychain.reject(account)
            }
        }
    }
}

struct SOCKSError: LocalizedError {
    static let authenticationFailed = "SOCKS5 authentication failed. Check the login method, username and password."

    let errorDescription: String?
    let stopsRetry: Bool
    init(_ message: String, stopsRetry: Bool = false) {
        errorDescription = message
        self.stopsRetry = stopsRetry
    }
}

/// A blank pair keeps the saved login only while its destination is unchanged.
struct SOCKSDraft: Equatable {
    var enabled: Bool
    var host: String
    var port: String
    var authenticate: Bool
    var username = ""
    var password = ""

    init(_ saved: SOCKSSettings?) {
        enabled = saved?.enabled ?? false
        host = saved?.host ?? "127.0.0.1"
        port = saved?.port.description ?? ""
        authenticate = saved?.credentialID != nil
    }

    func unchanged(from previous: SOCKSSettings?) -> Bool {
        guard let edit = try? connection(previous: previous) else { return false }
        return edit.settings == previous && edit.login == nil
    }

    func prepare(for device: DeviceProfile, keychain: SOCKSKeychain = .shared) async throws -> SOCKSSettings? {
        let edit = try connection(previous: device.socks)
        try edit.settings?.checkDevice(device.providerIP)
        guard var settings = edit.settings, let login = edit.login else { return edit.settings }
        let credential = UUID()
        try await keychain.save(login, account: settings.account(for: device.id, credential: credential))
        settings.credentialID = credential
        return settings
    }

    func connection(previous: SOCKSSettings?) throws -> (settings: SOCKSSettings?, login: SOCKSLogin?) {
        guard enabled else {
            var off = previous
            off?.enabled = false
            return (off, nil)
        }
        var server = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if server.hasPrefix("["), server.hasSuffix("]"), server.contains(":") {
            server = String(server.dropFirst().dropLast())
        }
        guard !server.isEmpty else { throw SOCKSError("Enter a SOCKS5 server.") }
        guard let number = UInt16(port), number > 0, port.allSatisfy(\.isNumber) else {
            throw SOCKSError("Enter a port from 1 to 65535.")
        }
        var settings = SOCKSSettings(host: server, port: number)
        guard authenticate else { return (settings, nil) }
        if username.isEmpty && password.isEmpty, let previous, let saved = previous.credentialID,
           previous.host == server, previous.port == number
        {
            settings.credentialID = saved
            return (settings, nil)
        }
        guard [username, password].allSatisfy({
            (1 ... 255).contains($0.utf8.count) && !$0.utf8.contains(0)
        }) else {
            throw SOCKSError("Enter a username and password for this server (1–255 UTF-8 bytes each).")
        }
        return (settings, SOCKSLogin(username: username, password: password))
    }
}

struct SOCKSLogin: Codable, Sendable {
    let username: String
    let password: String
}

/// Only remember a refusal, never the password. Automatic retries share this decision per account.
final class SOCKSKeychain: Sendable {
    static let shared = SOCKSKeychain()
    private let readLock = NSLock()
    private let denied = OSAllocatedUnfairLock(initialState: [String: SOCKSError]())
    private let read: @Sendable (String) -> (OSStatus, Data?)
    private let add: @Sendable (String, Data) -> OSStatus
    private let delete: @Sendable (String) -> OSStatus

    private static func item(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "io.github.mh-mobile.roamrun.socks5",
         kSecAttrAccount as String: account]
    }

    init(read: @escaping @Sendable (String) -> (OSStatus, Data?) = { account in
        var query = item(account)
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        return (status, value as? Data)
    }, add: @escaping @Sendable (String, Data) -> OSStatus = { account, data in
        var query = item(account)
        query[kSecAttrLabel as String] = "RoamRun SOCKS5"
        query[kSecValueData as String] = data
        return SecItemAdd(query as CFDictionary, nil)
    }, delete: @escaping @Sendable (String) -> OSStatus = {
        SecItemDelete(item($0) as CFDictionary)
    }) {
        self.read = read
        self.add = add
        self.delete = delete
    }

    func reject(_ account: String) {
        denied.withLock {
            $0[account] = SOCKSError(SOCKSError.authenticationFailed, stopsRetry: true)
        }
    }

    func load(_ account: String, retry: Bool = false) throws -> SOCKSLogin {
        try readLock.withLock {
            try denied.withLock { refusals in
                if retry {
                    refusals[account] = nil
                }
                if let refusal = refusals[account] {
                    throw refusal
                }
            }
            let (status, data) = read(account)
            guard status == errSecSuccess, let data else {
                let refusal = status == errSecUserCanceled || status == errSecAuthFailed || status == errSecItemNotFound
                let error = SOCKSError(
                    "Can't read the SOCKS5 login from Keychain (\(status)). Unlock it or enter the login again.",
                    stopsRetry: refusal
                )
                if refusal {
                    denied.withLock {
                        $0[account] = error
                    }
                }
                throw error
            }
            return try JSONDecoder().decode(SOCKSLogin.self, from: data)
        }
    }

    func save(_ login: SOCKSLogin, account: String) async throws {
        let data = try JSONEncoder().encode(login)
        let status = await Blocking.run {
            self.add(account, data)
        }
        guard status == errSecSuccess else {
            throw SOCKSError("Can't save the SOCKS5 login in Keychain (\(status)).")
        }
    }

    /// Only discard a previous login after the profile has been saved.
    static func unusedLogin(for device: DeviceProfile, replacingWith settings: SOCKSSettings?, saved: Bool) -> String? {
        let old = device.socks?.account(for: device.id)
        let new = settings?.account(for: device.id)
        return old == new ? nil : (saved ? old : new)
    }

    func remove(_ account: String) async -> Bool {
        await Blocking.run {
            let status = self.delete(account)
            self.denied.withLock {
                $0[account] = nil
            }
            return status == errSecSuccess || status == errSecItemNotFound
        }
    }
}
