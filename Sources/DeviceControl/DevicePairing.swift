import dnssd
import Foundation
import RoamRunDevice

/// A pairing the device comes to make (iOS 27 and later): this Mac listens and names itself
/// on the local network, the device's user picks it in Settings and enters the code shown
/// here. One at a time; `accept` waits, `cancel` (any thread) makes it return.
/// The device lists the hosts it is paired with by the serial number and address each names:
/// every `host` has its own here, so it is an entry of its own there, removed alone.
public final class DevicePairing: @unchecked Sendable {
    public struct Paired: Equatable, Sendable {
        public var udid: String
        public var name: String
        public var model: String
        /// The pairing itself, with this Mac's private key: the caller's to keep safe.
        public var pairing: Data

        public init(udid: String, name: String, model: String, pairing: Data) {
            self.udid = udid
            self.name = name
            self.model = model
            self.pairing = pairing
        }
    }

    private let pairing: OpaquePointer
    private let advert: DNSServiceRef?
    /// What the device's Settings lists this Mac as: a long name is cut to what the pairing holds.
    public let name: String
    /// Where it listens and what would be announced of it: what another Mac announces in its stead.
    public let port: UInt16
    public let txt: [String: String]

    /// Listens on a socket of the caller's making, for connections from `only` alone, and
    /// announces nothing: another Mac stands in for this one where the device is.
    /// `socket` is this object's from the call on, whether or not it throws.
    public init(name: String, host: String, socket: Int32, only: String) throws {
        var said: UnsafeMutablePointer<CChar>?
        var error: UnsafeMutablePointer<CChar>?
        guard let listening = rr_pairing_listen_on(name, Self.model, host, socket, only, &said, &error) else {
            defer { rr_string_free(error) }
            throw DeviceSession.Failure.message(error.map {
                String(cString: $0)
            } ?? "can't listen")
        }
        defer { rr_string_free(said) }
        guard let said,
              let object = try? JSONSerialization.jsonObject(with: Data(String(cString: said).utf8)) as? [String: Any],
              let port = (object["port"] as? Int).flatMap(UInt16.init(exactly:)),
              let txt = object["txt"] as? [String: String]
        else {
            rr_pairing_free(listening)
            throw DeviceSession.Failure.message("unreadable advert")
        }
        self.pairing = listening
        self.advert = nil
        self.name = txt["name"] ?? name
        self.port = port
        self.txt = txt
    }

    /// Starts listening and advertising. Both networks have to be the same one: the device
    /// finds this by Bonjour. `host` is this Mac's own, the same each time: what the device
    /// knows it by, whatever it is named.
    public init(name: String, host: String) throws {
        var said: UnsafeMutablePointer<CChar>?
        var error: UnsafeMutablePointer<CChar>?
        guard let listening = rr_pairing_listen(name, Self.model, host, &said, &error) else {
            defer { rr_string_free(error) }
            throw DeviceSession.Failure.message(error.map {
                String(cString: $0)
            } ?? "can't listen")
        }
        defer { rr_string_free(said) }
        // This initializer's until the object is whole: every way out before that frees them here.
        var advert: DNSServiceRef?
        var whole = false
        defer {
            if !whole {
                if let advert {
                    DNSServiceRefDeallocate(advert)
                }
                rr_pairing_free(listening)
            }
        }
        guard let said,
              let object = try? JSONSerialization.jsonObject(with: Data(String(cString: said).utf8)) as? [String: Any],
              let port = object["port"] as? Int, let identifier = object["identifier"] as? String,
              let txt = object["txt"] as? [String: String]
        else {
            throw DeviceSession.Failure.message("unreadable advert")
        }
        // Held by mDNSResponder for as long as the reference lives; nothing to wait on.
        let record = Self.txtRecord(txt)
        let status = record.withUnsafeBytes {
            DNSServiceRegister(&advert, 0, 0, identifier, "_remotepairing-pairable-host._tcp", nil, nil,
                               UInt16(port).bigEndian, UInt16($0.count), $0.baseAddress, nil, nil)
        }
        guard status == kDNSServiceErr_NoError else {
            // NoAuth: macOS keeps this app from Bonjour (Local Network in Privacy & Security, or a
            // build whose Info.plist doesn't name the service).
            throw DeviceSession.Failure.message(status == kDNSServiceErr_NoAuth || status == kDNSServiceErr_PolicyDenied
                ? "macOS didn't let RoamRun announce itself on the local network. Allow it in System Settings › Privacy & Security › Local Network, then try again."
                : "can't announce on the local network (\(status))")
        }
        self.pairing = listening
        self.advert = advert
        self.name = txt["name"] ?? name
        self.port = UInt16(exactly: port) ?? 0
        self.txt = txt
        whole = true
    }

    deinit {
        if let advert {
            DNSServiceRefDeallocate(advert)
        }
        rr_pairing_free(pairing)
    }

    /// Waits for a device to pair and gives the pairing back; nothing is written anywhere.
    /// `code` gets the six digits to show, and `note` lines for a log (they hold addresses), on
    /// another thread, while this waits.
    public func accept(
        note: @escaping @Sendable (String) -> Void,
        code: @escaping @Sendable (String) -> Void
    ) throws -> Paired {
        let box = Unmanaged.passRetained(Told(code: code, note: note))
        defer { box.release() }
        guard let json = rr_pairing_accept(pairing, { digits, context in
            guard let digits, let context else { return }
            Unmanaged<Told>.fromOpaque(context).takeUnretainedValue().code(String(cString: digits))
        }, { line, context in
            guard let line, let context else { return }
            Unmanaged<Told>.fromOpaque(context).takeUnretainedValue().note(String(cString: line))
        }, box.toOpaque()) else { throw DeviceSession.Failure.message("no answer") }
        defer { rr_string_free(json) }
        guard let object = try? JSONSerialization.jsonObject(with: Data(String(cString: json).utf8)) as? [String: Any]
        else {
            throw DeviceSession.Failure.message("unreadable answer")
        }
        guard object["ok"] as? Bool == true, let udid = object["udid"] as? String,
              let pairing = object["pairing"] as? String
        else {
            let why = object["error"] as? String ?? "failed"
            if object["incomplete"] as? Bool == true {
                throw NotCompleted(description: why)
            }
            throw DeviceSession.Failure.message(why)
        }
        return Paired(
            udid: udid,
            name: object["name"] as? String ?? "",
            model: object["model"] as? String ?? "",
            pairing: Data(pairing.utf8)
        )
    }

    /// The device came, was shown a code, and didn't take the pairing: a wrong code, a refusal,
    /// none entered in time. Nothing is in doubt after it, and it can be tried again — unlike a
    /// connection that broke, of which the device's side isn't known.
    public struct NotCompleted: Error, CustomStringConvertible, Sendable {
        public let description: String
        public init(description: String) {
            self.description = description
        }
    }

    public func cancel() {
        rr_pairing_cancel(pairing)
    }

    private final class Told {
        let code: @Sendable (String) -> Void
        let note: @Sendable (String) -> Void
        init(code: @escaping @Sendable (String) -> Void, note: @escaping @Sendable (String) -> Void) {
            self.code = code
            self.note = note
        }
    }

    /// DNS-SD's TXT form: each "key=value" behind its length.
    public static func txtRecord(_ pairs: [String: String]) -> Data {
        pairs.sorted {
            $0.key < $1.key
        }
        .reduce(into: Data()) { data, pair in
            // 255 bytes at most, cut between characters: half of one isn't text.
            var entry = "\(pair.key)=\(pair.value)"
            while entry.utf8.count > 255 {
                entry.removeLast()
            }
            data.append(UInt8(entry.utf8.count))
            data.append(contentsOf: entry.utf8)
        }
    }

    /// This Mac's model identifier ("Mac16,1"): the device shows a computer for it.
    static var model: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &bytes, &size, nil, 0)
        let model = bytes.withUnsafeBufferPointer {
            String(cString: $0.baseAddress!)
        }
        return model.isEmpty ? "Mac" : model
    }
}
