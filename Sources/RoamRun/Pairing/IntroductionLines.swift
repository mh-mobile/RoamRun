import Foundation

// The Introducer app compiles this file too (iOS/project.yml): Foundation only.

/// What one Mac hands another, as a line a person carries, so that a Mac that never shared a
/// network with a device can be introduced to it. Neither holds a key, and neither says where
/// anything is to go: the Mac that reads one finds that out from its own Tailscale.
enum Introduction {
    /// A Mac's offer to pair, as Xcode announces it: what to announce in its place, and the
    /// port it listens on.
    struct Offer: Codable, Equatable, Sendable {
        var v = 1
        var port: UInt16
        var txt: [String: String]

        static let prefix = "rr-xcode-offer-v1:"
        static let keys: Set<String> = ["identifier", "authTag", "model", "name", "flags", "ver", "minVer"]
    }

    /// A saved device without its UDID or any key: what a bridge announces for it, and the
    /// name Tailscale knows it by.
    struct Device: Codable, Equatable, Sendable {
        var v = 1
        var name: String
        var peer: String
        var port: UInt16
        var txt: [String: String]

        static let prefix = "rr-device-v1:"
        static let keys: Set<String> = ["identifier", "authTag", "flags", "ver", "minVer"]
    }

    /// A device that waits to be picked by a Mac (Apple Vision Pro, Apple TV, with the screen where it waits open): what
    /// it announces. The reverse of an offer: the Mac far from it announces this in the device's place.
    /// Which device it is isn't in it: that is the device handed over beside it.
    struct Pairable: Codable, Equatable, Sendable {
        var v = 1
        var instance: String
        var port: UInt16
        var txt: [String: String]

        static let prefix = "rr-pairable-v1:"
        static let keys: Set<String> = ["identifier", "authTag", "model", "name", "ver", "minVer"]
    }

    static func line(_ pairable: Pairable) -> String {
        Pairable.prefix + packed(pairable)
    }

    static func pairable(from line: String) -> Result<Pairable, Unreadable> {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix(Device.prefix) {
            return .failure(.another("a saved device (for `roamrun devices add`)"))
        }
        if line
            .hasPrefix(Offer.prefix)
        {
            return .failure(.another("a Mac's offer to pair (for `roamrun pair introduce`)"))
        }
        guard line.hasPrefix(Pairable.prefix), let read: Pairable = unpacked(line.dropFirst(Pairable.prefix.count)),
              read.v == 1
        else {
            return .failure(.notOne)
        }
        if let problem = portProblem(read.port) ??
            txtProblem(read.txt, keys: Pairable.keys)
        {
            return .failure(.refused(problem))
        }
        guard !read.instance.isEmpty, read.instance.utf8.count <= 63, canAnnounce(read.instance) else {
            return .failure(.refused("the name it announces under can't be used as it is"))
        }
        return .success(read)
    }

    static func line(_ offer: Offer) -> String {
        Offer.prefix + packed(offer)
    }

    static func line(_ device: Device) -> String {
        Device.prefix + packed(device)
    }

    enum Unreadable: Error, Equatable {
        /// The other kind of line, or a key file's path: named, so the message can say which.
        case another(String)
        case notOne
        case refused(String)
    }

    static func offer(from line: String) -> Result<Offer, Unreadable> {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix(Device.prefix) {
            return .failure(.another("a saved device (for `roamrun devices add`)"))
        }
        guard line.hasPrefix(Offer.prefix), let offer: Offer = unpacked(line.dropFirst(Offer.prefix.count)),
              offer.v == 1
        else {
            return .failure(.notOne)
        }
        if let problem = portProblem(offer.port) ??
            txtProblem(offer.txt, keys: Offer.keys)
        {
            return .failure(.refused(problem))
        }
        return .success(offer)
    }

    static func device(from line: String) -> Result<Device, Unreadable> {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if line
            .hasPrefix(Offer.prefix)
        {
            return .failure(.another("a Mac's offer to pair (for `roamrun pair introduce`)"))
        }
        guard line.hasPrefix(Device.prefix), let device: Device = unpacked(line.dropFirst(Device.prefix.count)),
              device.v == 1
        else {
            return .failure(.notOne)
        }
        if let problem = portProblem(device.port) ??
            txtProblem(device.txt, keys: Device.keys)
        {
            return .failure(.refused(problem))
        }
        if let problem = nameProblem(device.name) {
            return .failure(.refused("its name: \(problem)"))
        }
        guard device.name.utf8.count <= 64,
              shows(device.name) else { return .failure(.refused("its name can't be shown as it is")) }
        let peer = device.peer.lowercased()
        guard (1 ... 253).contains(peer.utf8.count), !peer.hasPrefix("-"), !peer.hasPrefix("."),
              peer.unicodeScalars.allSatisfy({
                  $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == ".")
              })
        else {
            return .failure(.refused("its Tailscale name isn't one"))
        }
        return .success(device)
    }

    /// Why a saved device's name can't be used, but for being taken: `[DeviceProfile].nameProblem`
    /// asks that too. The CLI takes a leading "-" for an option.
    static func nameProblem(_ name: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty {
            return "Enter a name."
        }
        if n.hasPrefix("-") {
            return "A name can't start with “-” (the CLI would read it as an option)."
        }
        if n.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .control
        }) {
            return "A name can't contain control characters."
        }
        return nil
    }

    /// Nothing below 1024 is a port either kind of listener takes.
    private static func portProblem(_ port: UInt16) -> String? {
        port >= 1024 ? nil : "port \(port) isn't one a pairing listens on"
    }

    /// Exactly the keys this was built for, each a value of its kind. A record made of these
    /// is announced on a LAN and its name shown on a device: nothing that isn't plainly a
    /// value gets there.
    static func txtProblem(_ txt: [String: String], keys: Set<String>) -> String? {
        let given = Set(txt.keys)
        if given != keys {
            let missing = keys.subtracting(given).sorted(), extra = given.subtracting(keys).sorted()
            return "its announcement isn't the kind this RoamRun knows"
                + (missing.isEmpty ? "" : " (missing: \(missing.joined(separator: ", ")))")
                + (extra.isEmpty ? "" : " (not known: \(extra.count))")
        }
        for (key, value) in txt {
            let ok: Bool
            switch key {
            case "identifier": ok = UUID(uuidString: value) != nil
            case "authTag": ok = (1 ... 32).contains(value.utf8.count) && value.unicodeScalars.allSatisfy {
                    $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "+" || $0 == "/")
                }
            case "model": ok = (1 ... 40).contains(value.utf8.count) && value.unicodeScalars.allSatisfy {
                    $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ",._-".unicodeScalars.contains($0))
                }
            case "name": ok = (1 ... 63).contains(value.utf8.count) && canAnnounce(value)
            default: ok = (1 ... 6).contains(value.utf8.count) && value.unicodeScalars.allSatisfy {
                    ("0" ... "9").contains($0)
                }
            }
            if !ok {
                return "its announcement's \(key) isn't one"
            }
        }
        return nil
    }

    /// A name this Mac may offer to pair under, made of the one wanted: what an offer's name may
    /// not hold is left out, and it is cut — between characters — to the length one may have.
    static func hostName(_ wanted: String) -> String {
        var name = ""
        for character in wanted where canAnnounce(String(character)) {
            guard name.utf8.count + String(character).utf8.count <= 63 else { break }
            name.append(character)
        }
        return name.isEmpty ? "RoamRun" : name
    }

    /// What a line is given of a name. One of 64 is read too, but roamrunctl keeps a device under 63 at most.
    static let deviceNameMost = 63

    /// A device's name as its line may hold it, made of the one it has here: joined emoji come apart, a long
    /// name is cut between characters. `other` when nothing that shows is left.
    static func deviceName(_ wanted: String, or other: String) -> String {
        var shown = String.UnicodeScalarView()
        shown.append(contentsOf: wanted.unicodeScalars
            .filter {
                shows(String($0))
            }
            .drop {
                $0 == "-" || $0.properties.isWhitespace || $0.properties.isDefaultIgnorableCodePoint
            })
        var name = ""
        for character in String(shown) {
            guard name.utf8.count + String(character).utf8.count <= deviceNameMost else { break }
            name.append(character)
        }
        name = name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? other : name
    }

    /// Whether text reads on a screen as what it is: no control characters, none that format
    /// or reorder what is around them, and no line breaks.
    static func shows(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse,
                 .unassigned: return false
            default: return true
            }
        }
    }

    /// A name `dns-sd` takes as it is. By scalars: with an accent after it, "=" is another `Character`.
    private static func canAnnounce(_ name: String) -> Bool {
        shows(name) && !name.unicodeScalars.contains {
            $0 == "=" || $0 == "\\"
        }
    }

    private static func packed<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = (try? encoder.encode(value)) ?? Data()
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(
                of: "/",
                with: "_"
            )
            .replacingOccurrences(of: "=", with: "")
    }

    // ponytail: 4 KB is many times either line; nothing longer is read at all.
    private static func unpacked<T: Decodable>(_ text: Substring) -> T? {
        guard text.utf8.count <= 4096 else { return nil }
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

extension Introduction {
    /// What a Mac announces while it waits to be paired with.
    static let hostService = "_remotepairing-pairable-host._tcp"
    static let deviceService = "_remotepairing._tcp"
    /// What a device announces while it waits for a Mac to pick it.
    static let pairableService = "_remotepairing-manual-pairing._tcp"

    /// A kind of device that waits for a Mac to pick it: devicectl's deviceType, how the model it
    /// announces starts, its name in Device Hub's Pair Nearby Device, and where on it it waits.
    struct Waiting: Equatable, Sendable {
        let deviceType: String
        let model: String
        let name: String
        let settings: String
    }

    static let waitingKinds = [
        Waiting(deviceType: "realityDevice", model: "RealityDevice", name: "Apple Vision Pro",
                settings: "Settings › General › Remote Devices"),
        Waiting(deviceType: "appleTV", model: "AppleTV", name: "Apple TV",
                settings: "Settings › Remotes and Devices › Remote App and Devices")
    ]

    static func waiting(model: String) -> Waiting? {
        waitingKinds.first {
            model.hasPrefix($0.model)
        }
    }

    static func waiting(deviceType: String?) -> Waiting? {
        waitingKinds.first {
            $0.deviceType == deviceType
        }
    }

    /// The kind of device a pairable line was read from.
    static func waiting(line: String) -> Waiting? {
        guard case .success(let read) = pairable(from: line) else { return nil }
        return waiting(model: read.txt["model"] ?? "")
    }

    /// Where each kind waits, for a device whose kind isn't known.
    static var waitingSettings: String {
        waitingKinds.map {
            "\($0.settings) on an \($0.name)"
        }
        .joined(separator: "; ")
    }

    /// A stand-in's host name: under `.roamrun.local`, which is how a leftover helper is known for ours.
    static func standInHost(_ identifier: String) -> String {
        "rr-intro-\(identifier.prefix(8).lowercased()).roamrun.local"
    }

    /// The offer as a stand-in announces it: under the name Tailscale has for that Mac, which
    /// is what the device then shows. The name the Mac gave itself in its offer is its own to
    /// choose, and could be anyone's; this one is the name the person just used for it.
    static func announced(_ offer: Offer, as tailscaleName: String) -> Offer {
        var out = offer
        let name = String(tailscaleName.prefix(63))
        if !name.isEmpty, canAnnounce(name) {
            out.txt["name"] = name
        }
        return out
    }
}
