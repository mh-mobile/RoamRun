import CryptoKit
import DeviceControl
import Foundation
import Security

/// The one key the saved pairings are sealed with, in the login Keychain: read by RoamRun
/// alone (another program is asked about by macOS), made when the first device is set up.
/// Read once a process, and once more whenever a device is set up — the Keychain may ask the
/// user, and waits for the answer: never on the main thread. A build signed ad hoc is asked
/// about anew after every rebuild.
final class DeviceControlKey: @unchecked Sendable {
    static let shared = DeviceControlKey()
    private let lock = NSLock()
    private var held: SymmetricKey?
    /// Why the key couldn't be had, kept: every try to connect asking again would have the
    /// Keychain ask the user again. Setting a device up asks anew. A Keychain that couldn't
    /// ask just now (locked, no session yet) isn't a refusal: the next try reads again.
    private var refused: Error?
    private let read: () -> (OSStatus, Data?)
    private let add: (Data) -> OSStatus

    /// The Keychain's own by default; tests give stand-ins.
    init(read: @escaping () -> (OSStatus, Data?) = {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(item.merging([kSecReturnData as String: true]) {
            $1
        } as CFDictionary, &found)
        return (status, found as? Data)
    }, add: @escaping (Data) -> OSStatus = { fresh in
        SecItemAdd(item.merging([kSecValueData as String: fresh, kSecAttrLabel as String: "RoamRun device control"]) {
            $1
        } as CFDictionary, nil)
    }) {
        self.read = read
        self.add = add
    }

    private static var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "io.github.mh-mobile.roamrun.device-control", kSecAttrAccount as String: "pairings"]
    }

    @Sendable func key(make: Bool) throws -> SymmetricKey {
        try lock.withLock {
            // To set a device up, the Keychain is asked even with the key at hand: one removed
            // from it meanwhile is put back, or what is saved now couldn't be read after a restart.
            if let held, !make {
                return held
            }
            if !make, let refused {
                throw refused
            }
            var last = errSecSuccess
            do {
                let key = try Self.key(make: make, read: {
                    let r = read()
                    last = r.0
                    return r
                }, add: add, atHand: held)
                held = key
                refused = nil
                return key
            } catch {
                refused = last == errSecInteractionNotAllowed ? nil : error
                // In the words of a call stopped: the session isn't refused, it reads again on its next try.
                if !make, last == errSecInteractionNotAllowed {
                    throw DeviceSession.Failure.message("\(DeviceSession.stopped) \(error)")
                }
                throw error
            }
        }
    }

    /// A key is made only when the Keychain says there is none: after a refusal (the user's, or
    /// a Keychain that can't ask) a new one would leave every saved pairing unreadable.
    /// `atHand`: the key this process already uses, which is what is saved then, not a new one.
    static func key(make: Bool, read: () -> (OSStatus, Data?), add: (Data) -> OSStatus,
                    atHand: SymmetricKey? = nil) throws -> SymmetricKey
    {
        func failure(_ status: OSStatus) -> DeviceSession.Failure {
            .message(
                "the Keychain didn't give RoamRun its key for device control (\(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)"))"
            )
        }
        // What the Keychain holds is taken only as a key of ours, and — with one at hand — only
        // as that one: another would seal new pairings apart from the saved ones.
        func taken(_ data: Data) throws -> SymmetricKey {
            guard data.count == 32 else {
                throw DeviceSession.Failure
                    .message("what the Keychain holds for device control isn't RoamRun's key (\(data.count) bytes)")
            }
            let key = SymmetricKey(data: data)
            guard atHand == nil || atHand == key else {
                throw DeviceSession.Failure
                    .message(
                        "RoamRun's key for device control was replaced in the Keychain while it ran: quit RoamRun and open it again, then set up the devices it no longer reads"
                    )
            }
            return key
        }
        let (status, data) = read()
        if status == errSecSuccess, let data {
            return try taken(data)
        }
        guard status == errSecItemNotFound else { throw failure(status) }
        guard make
        else {
            throw DeviceSession.Failure
                .message("this Mac's key for device control is gone from the Keychain: set device control up again")
        }
        let fresh = (atHand ?? SymmetricKey(size: .bits256)).withUnsafeBytes {
            Data($0)
        }
        switch add(fresh) {
        case errSecSuccess: return SymmetricKey(data: fresh)
        case errSecDuplicateItem: // made in between: that one is the key
            let (status, data) = read()
            guard status == errSecSuccess, let data else { throw failure(status) }
            return try taken(data)
        case let status: throw failure(status)
        }
    }
}
