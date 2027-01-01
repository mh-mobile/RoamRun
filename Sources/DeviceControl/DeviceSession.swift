import CoreGraphics
import Foundation
import ImageIO
import RoamRunDevice

/// What to do when a call on a kept connection fails. Pure, so it can be checked without a device.
public enum Recovery {
    /// Runs `attempt`. A failed read is tried once more on the same connection after `pause`
    /// (a change of network stalls it for a few seconds), then on a new connection if `reopen`
    /// gets one. `reopen` returning false leaves the old connection in place: away from Wi‑Fi no
    /// new one can be made, and the old one may still come back.
    /// An input is never repeated: it may have reached the device before the failure showed.
    public static func run<T>(repeatable: Bool, attempt: () throws -> T, pause: () -> Void,
                              reopen: () -> Bool) throws -> T
    {
        do { return try attempt() } catch {
            // What failed for being told to stop, or for what it asked, fails again the same way.
            guard repeatable, DeviceSession.leavesConnectionInDoubt(error) else { throw error }
            pause()
            do { return try attempt() } catch {
                guard DeviceSession.leavesConnectionInDoubt(error), reopen() else { throw error }
                return try attempt()
            }
        }
    }

    /// For a connection taken for gone: a new one, or nil to go on with the old one, which still `answers`. On cellular
    /// no new one can be made, while the one that stands goes on working. Not where the pairing is of no use (`refused`).
    public static func renewed<Connection>(open: () throws -> Connection, refused: () -> Bool,
                                           answers: () -> Bool) throws -> Connection?
    {
        do { return try open() } catch {
            guard !refused(), answers() else { throw error }
            return nil
        }
    }
}

/// One device over one connection that is kept open; calls run one at a time, from any thread.
public final class DeviceSession: @unchecked Sendable {
    public enum Failure: Error, CustomStringConvertible {
        case message(String)
        /// Refused for what was asked, before anything went to the device.
        case invalid(String)
        /// Not begun: no connection could be had, or the call was stopped before it began. Nothing went to the device.
        case notBegun(String)
        public var description: String {
            switch self {
            case .message(let m), .invalid(let m), .notBegun(let m): m
            }
        }
    }

    /// Whether a call's failure leaves its connection in doubt. A read is tried again and on a
    /// new connection first, so its failure does. An input is never sent twice, but one that
    /// failed for anything other than what it asked says the same about the connection: it is
    /// taken for gone (a new one is made in the background) instead of standing as connected.
    public static func leavesConnectionInDoubt(_ error: Error) -> Bool {
        if case Failure.invalid = error {
            return false
        }
        if case Failure.message(let m) = error, m.hasPrefix(stopped) {
            return false
        } // told to stop, by us
        if case Failure.notBegun(let m) = error, m.hasPrefix(stopped) {
            return false
        }
        return true
    }

    public typealias SOCKS5 = (host: String, port: UInt16, login: (username: String, password: String)?)
    private let proxy: @Sendable () throws -> SOCKS5?
    private let ip: String, port: UInt16
    /// The pairing itself, read each time a connection is made (never on the caller's thread:
    /// it may have to be unsealed first).
    private let pairing: @Sendable () throws -> Data
    private let lock = NSLock()
    private var device: OpaquePointer?
    /// A read failed even after trying again and reopening: the connection is taken for gone
    /// until a call works, a new one is made, or none can be made and it answers after all.
    private var broken = false
    private var refused = false
    /// What answered when a connection was last tried wasn't the device the pairing was made with.
    private var another = false
    private var closed = false
    /// What `isOpen` and `isRefused` answer with, under a lock of its own: `lock` is held for
    /// as long as a call to the device takes, and asking how things stand mustn't wait for that.
    private let standingLock = NSLock()
    private var standing = (open: false, refused: false, another: false)
    /// Under `standingLock`: let go of, and to be closed.
    private var leaving = false
    /// Said as things happen (opened, tried again, reopened), for whoever shows or logs it.
    public var onEvent: (@Sendable (String) -> Void)?
    public var onProxyRejection: (@Sendable () -> Void)?

    public init(ip: String, port: UInt16, proxy: @escaping @Sendable () throws -> SOCKS5? = {
        nil
    }, pairing: @escaping @Sendable () throws -> Data) {
        self.proxy = proxy
        self.ip = ip
        self.port = port
        self.pairing = pairing
    }

    /// Raised when this is closed, and for the call under way by `interrupt`: a long text stops between two keys, instead of
    /// being typed out on a device that was let go of.
    private let stopping: UnsafeMutablePointer<UInt8> = {
        let flag = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        flag.initialize(to: 0)
        return flag
    }()

    deinit {
        rr_device_close(device)
        stopping.deallocate()
    }

    /// For good: a session closed is one replaced, and nothing opens it again (a call that
    /// still holds it fails, instead of making a connection beside its successor's).
    public func close() {
        letGo()
        lock.withLock {
            closed = true
            rr_device_close(device)
            device = nil
            noteStanding()
        }
    }

    /// At once, whatever runs: a long text stops between two keys, and a call that waits here
    /// (for the connection to open, or its turn) doesn't begin on the device. `close` follows.
    public func letGo() {
        // Under the lock a call lowers the flag under: let go of, it stays raised.
        standingLock.withLock {
            leaving = true
            rr_flag_raise(stopping)
        }
    }

    /// The call under way is to stop where it can (a text, between two keys; a walk, at its next
    /// step); the device is kept. For a switch turned off, or an asker who left.
    public func interrupt() {
        rr_flag_raise(stopping)
    }

    /// Asked when a call has its turn (the lock had, the connection open), before it begins.
    private var mayBegin: (@Sendable () -> Bool)?
    public func gate(_ mayBegin: @escaping @Sendable () -> Bool) {
        standingLock.withLock {
            self.mayBegin = mayBegin
        }
    }

    /// In the words of a call stopped: not a failure of the connection, and not tried again.
    private static let replaced = Failure
        .notBegun("\(stopped) this connection was closed (the device has a new one): look again")

    /// As of the last call that finished; never waits for one that runs.
    public var isOpen: Bool {
        standingLock.withLock {
            standing.open
        }
    }

    /// The pairing was of no use when a connection was last tried — the device refused it (it
    /// was removed there), or it couldn't be read here: only pairing again helps.
    public var isRefused: Bool {
        standingLock.withLock {
            standing.refused
        }
    }

    /// Something answers at the device's address that isn't the device this pairing was made
    /// with: it is told nothing of this Mac's and sent no input. The device erased or replaced — or something else there.
    public var isAnother: Bool {
        standingLock.withLock {
            standing.another
        }
    }

    /// Under `lock`, whenever what it guards may have changed.
    private func noteStanding() {
        let now = (device != nil && !broken, refused, another)
        standingLock.withLock {
            standing = now
        }
    }

    /// Opens a connection if none stands. One taken for gone stays in place when no new one can be made: it is asked
    /// whether it answers after all, and a later call may find it back.
    public func connect() throws {
        try lock.withLock {
            defer { noteStanding() }
            guard !closed else { throw Self.replaced }
            try stand()
        }
    }

    /// Under `lock`: a connection to go on with, or why there is none.
    private func stand() throws {
        guard let old = device else {
            device = try open()
            onEvent?("opened")
            return
        }
        guard broken else { return }
        if let fresh = try Recovery.renewed(open: open, refused: {
            refused || another
        }, answers: {
            Self.gone(old) == nil
        }) {
            rr_device_close(old)
            device = fresh
            onEvent?("opened")
        } else {
            onEvent?("no new connection can be made; the old one answers")
        }
        broken = false
    }

    /// What a connection asked whether it still stands said (up to some 5 s), where it doesn't.
    private static func gone(_ device: OpaquePointer) -> String? {
        guard let answer = rr_device_alive(device) else { return "no answer" }
        defer { rr_string_free(answer) }
        let said = String(cString: answer)
        return said.contains("\"ok\":true") ? nil : said
    }

    /// `connect`, after asking one that stands whether it still answers (up to some 5 s): a device gone since the last
    /// check isn't taken for reached. For what can't be taken back once it is said to have begun (an install).
    public func reach() throws {
        lock.withLock {
            guard !closed, !broken, let device, let said = Self.gone(device) else { return }
            broken = true
            noteStanding()
            onEvent?("found gone: \(said)")
        }
        try connect()
    }

    /// Finds out whether the connection still stands (the device restarted, or dropped the
    /// pairing, says nothing until it is asked): what it finds is in `isOpen`. A connection is
    /// opened in the tunnel and closed — nothing shows on the device, and its sound stays.
    /// A call under way knows for itself: not waited for.
    public func check() {
        guard lock.try() else { return }
        defer { lock.unlock() }
        guard !closed, !broken, let device, let said = Self.gone(device) else { return }
        broken = true
        noteStanding()
        onEvent?("found gone: \(said)")
    }

    /// The services the device has, as the library reports them (JSON).
    public func info() throws -> String {
        try perform(repeatable: true) { d in
            guard let json = rr_device_info(d) else { throw Failure.message("no answer") }
            defer { rr_string_free(json) }
            return String(cString: json)
        }
    }

    /// The screen's size by the device's own word, kept by the frame's size it was asked for.
    private let sizes = ScreenSizes()

    /// A look, and where it came from.
    public struct Look {
        public var image: CGImage
        /// Which way up the device's interface was (see `way`) where the image is the device's PNG, which comes turned
        /// as the interface is; nil for the screen stream's, the display's own way up, whose points go as they are.
        public var way: UInt8?
        /// Why it is the PNG, where the stream was asked first.
        public var fellBack: String?

        public init(image: CGImage, way: UInt8? = nil, fellBack: String? = nil) {
            self.image = image
            self.way = way
            self.fellBack = fellBack
        }
    }

    /// The screen now: from the screen stream, cut to the screen's size; the device's PNG where the device refuses the
    /// stream (during a call, or while the microphone or camera is in use), doesn't say the screen's size, or sends a frame that doesn't fit it.
    public func look() throws -> Look {
        try perform(repeatable: true) { d in
            try Self.look(frame: {
                try decodeKeyFrame(Self.bytes(d, rr_device_keyframe, "no frame"))
            }, screen: { frame in
                sizes.size(of: "\(frame.width)x\(frame.height)") {
                    Self.screen(d)
                }
            }, misfit: { frame in
                sizes.forget("\(frame.width)x\(frame.height)")
            }, png: {
                let png = try Self.bytes(d, rr_device_screenshot, "no picture")
                guard let source = CGImageSourceCreateWithData(png as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
                else { throw Failure.message("the device's picture couldn't be read") }
                return image
            }, way: {
                rr_device_way(d)
            })
        }
    }

    /// Which way the stream's picture and the PNG are taken, apart from the device: see `look()`.
    public static func look(
        frame: () throws -> CGImage,
        screen: ((width: Int, height: Int)) -> (width: Int, height: Int)?,
        misfit: ((width: Int, height: Int)) -> Void = { _ in },
        png: () throws -> CGImage,
        way: () -> UInt8
    ) throws -> Look {
        let why: String
        do {
            let image = try frame()
            let size = screen((image.width, image.height))
            if let cut = cut(image, to: size) {
                return Look(image: cut)
            }
            if size != nil {
                misfit((image.width, image.height))
            }
            why = "the screen stream's frame couldn't be cut to the screen, or the device didn't say its size"
        } catch {
            guard fallsBack(error) else { throw error }
            // Without its full stop: the look's answer puts this in a sentence of its own.
            why = "the screen stream gave none: \("\(error)".trimmingCharacters(in: CharacterSet(charactersIn: ". ")))"
        }
        let image: CGImage
        do { image = try png() } catch {
            throw Failure.message("\(error) (and \(why))")
        }
        // Not said the first time, it is asked once more.
        let first = way()
        return Look(image: image, way: first == 0 ? way() : first, fellBack: why)
    }

    /// Whether the PNG is asked for after the stream failed so: where the device answered and refused the stream (during a
    /// call) or sent a frame that couldn't be read. Not where it didn't answer, or the call was stopped: the connection is
    /// in doubt, and the PNG on it would only add its own wait to each attempt.
    public static func fallsBack(_ error: Error) -> Bool {
        switch error {
        case is FrameError: true
        case Failure.message(let m):
            ["audio start: ", "video start: "].contains(where: m.hasPrefix) && !m.hasSuffix("no answer")
        default: false
        }
    }

    /// Which way up the device's interface is: 1 portrait, 2 upside down, 3 and 4 on its side (see rr_device_way); 0
    /// where it doesn't say, asked once more. Not tried again on another connection.
    public func way() -> UInt8 {
        (try? perform(repeatable: false) { d in
            let first = rr_device_way(d)
            return first == 0 ? rr_device_way(d) : first
        }) ?? 0
    }

    /// The screen's size, asked on the connection a look holds: once, with nothing tried again for it.
    private static func screen(_ d: OpaquePointer) -> (width: Int, height: Int)? {
        guard let json = rr_device_screen(d) else { return nil }
        defer { rr_string_free(json) }
        guard let object = try? JSONSerialization.jsonObject(with: Data(String(cString: json).utf8)) as? [String: Any],
              let width = object["width"] as? Int, let height = object["height"] as? Int else { return nil }
        return (width, height)
    }

    /// What a call that answers bytes gave, or its error.
    private static func bytes(
        _ d: OpaquePointer,
        _ call: (OpaquePointer, UnsafeMutablePointer<Int>, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>)
            -> UnsafeMutablePointer<UInt8>?,
        _ none: String
    ) throws -> Data {
        var length = 0
        var error: UnsafeMutablePointer<CChar>?
        guard let bytes = call(d, &length, &error) else {
            defer { rr_string_free(error) }
            throw Failure.message(error.map {
                String(cString: $0)
            } ?? none)
        }
        defer { rr_bytes_free(bytes, length) }
        return Data(bytes: bytes, count: length)
    }

    /// What accessibility says is on the screen; `complete` is false when the walk was cut short. Can scroll the screen.
    public func elements(limit: Int = 40) throws -> (elements: [ScreenElement], complete: Bool) {
        // Not repeated: each walk moves the screen.
        let object = try answer(repeatable: false) {
            rr_device_elements($0, UInt32(clamping: max(limit, 1)))
        }
        let found = ScreenElement.list(object["elements"])
        // How it ended (round, quiet, limit, deadline) and how long it took: what tells a screen read whole from one cut short.
        onEvent?(
            "elements: \(found.count), ended \(object["ended"] as? String ?? "?") in \(object["ms"] as? Int ?? 0) ms"
        )
        return (found, object["complete"] as? Bool ?? false)
    }

    // These operate the device. Points are fractions 0...1 of the screen.
    public func tap(x: Double, y: Double) throws {
        _ = try answer(repeatable: false) {
            rr_device_tap($0, x, y)
        }
    }

    public func swipe(from: (x: Double, y: Double), to: (x: Double, y: Double), milliseconds: Int) throws {
        _ = try answer(repeatable: false) {
            rr_device_swipe($0, from.x, from.y, to.x, to.y, UInt32(clamping: max(milliseconds, 0)))
        }
    }

    /// Two fingers about a point: see rr_device_pinch.
    public func pinch(at centre: (x: Double, y: Double), scale: Double, degrees: Double, milliseconds: Int) throws {
        _ = try answer(repeatable: false) {
            rr_device_pinch($0, centre.x, centre.y, scale, degrees, UInt32(clamping: max(milliseconds, 0)))
        }
    }

    public func type(_ text: String) throws {
        try whole(text)
        _ = try answer(repeatable: false) {
            rr_device_type($0, text)
        }
    }

    public func paste(_ text: String) throws {
        try whole(text)
        _ = try answer(repeatable: false) {
            rr_device_paste($0, text)
        }
    }

    /// The library takes text up to its first NUL: text with one would arrive cut short, and be reported sent.
    private func whole(_ text: String, _ what: String = "the text") throws {
        if text.utf8.contains(0) {
            throw Failure.invalid("\(what) holds a NUL character, which can't be sent")
        }
    }

    public func press(_ button: String) throws {
        try whole(button, "the button's name")
        _ = try answer(repeatable: false) {
            rr_device_button($0, button)
        }
    }

    /// Installs the app at `path` (an .ipa or an .app folder on this Mac), holding the device until it is in.
    public func install(_ path: String) throws {
        _ = try answer(repeatable: false) {
            rr_device_install($0, path)
        }
    }

    /// Launches the app, ending one already running; its process id.
    public func launch(_ bundle: String) throws -> Int {
        try whole(bundle, "the bundle identifier")
        let said = try answer(repeatable: false) {
            rr_device_launch($0, bundle)
        }
        return (said["pid"] as? NSNumber)?.intValue ?? 0
    }

    /// What installing `path` would be, of no device: its bundle identifier (nil for an .app folder whose
    /// Info.plist gives none), its size, and the seconds an install of it is given. An .ipa that isn't one app is `invalid`.
    public static func app(at path: String) throws -> (bundle: String?, megabytes: Int, seconds: Int) {
        guard let json = rr_app_checked(path) else { throw Failure.message("no answer") }
        defer { rr_string_free(json) }
        guard let said = try? JSONSerialization.jsonObject(with: Data(String(cString: json).utf8)) as? [String: Any]
        else { throw Failure.message("unreadable answer") }
        guard said["ok"] as? Bool == true else {
            let why = said["error"] as? String ?? "failed"
            throw said["invalid"] as? Bool == true ? Failure.invalid(why) : Failure.message(why)
        }
        return (said["bundle"] as? String, (said["megabytes"] as? NSNumber)?.intValue ?? 0,
                (said["seconds"] as? NSNumber)?.intValue ?? 0)
    }

    /// A call that answers {"ok":…} JSON; its "error" becomes the failure.
    private func answer(repeatable: Bool,
                        _ call: @escaping (OpaquePointer) -> UnsafeMutablePointer<CChar>?) throws -> [String: Any]
    {
        try perform(repeatable: repeatable) { d in
            guard let json = call(d) else { throw Failure.message("no answer") }
            defer { rr_string_free(json) }
            guard let object = try? JSONSerialization
                .jsonObject(with: Data(String(cString: json).utf8)) as? [String: Any]
            else {
                throw Failure.message("unreadable answer")
            }
            guard object["ok"] as? Bool == true else {
                let why = object["error"] as? String ?? "failed"
                throw object["invalid"] as? Bool == true ? Failure.invalid(why) : Failure.message(why)
            }
            if object["reconnected"] as? Bool ==
                true
            {
                onEvent?("the kept input connection was gone; sent on a new one")
            }
            return object
        }
    }

    private func open() throws -> OpaquePointer {
        // Let go of: no new connection is made for a session that is to be closed.
        guard !standingLock.withLock({
            leaving
        }) else { throw Self.replaced }
        var error: UnsafeMutablePointer<CChar>?
        let pairing: Data
        do { pairing = try self.pairing() } catch {
            // Trying again reads the same — unless it was only told to stop (its file is another's for now).
            refused = !"\(error)".hasPrefix(Self.stopped)
            throw Failure.notBegun("\(error)")
        }
        let route: SOCKS5?
        do { route = try proxy() } catch {
            throw Failure.notBegun(error.localizedDescription)
        }
        guard let opened = pairing.withUnsafeBytes({ bytes -> OpaquePointer? in
            let data = bytes.bindMemory(to: UInt8.self).baseAddress
            guard let route else { return rr_device_open(ip, port, data, bytes.count, &error) }
            return rr_device_open_socks5(ip, port, data, bytes.count, route.host, route.port,
                                         route.login?.username, route.login?.password, &error)
        }) else {
            defer { rr_string_free(error) }
            let why = error.map {
                String(cString: $0)
            } ?? "can't open"
            // By how the library's own words begin: nothing the other side wrote comes first.
            if route != nil, why.hasPrefix("RemotePairing port: ") || why.hasPrefix("tunnel port "),
               why.hasSuffix(": SOCKS5 authentication failed")
            {
                onProxyRejection?()
            }
            refused = why.hasPrefix(Self.refusal) || why.hasPrefix(Self.unchecked)
            another = why.hasPrefix(Self.notTheDevice)
            throw Failure.notBegun(why)
        }
        refused = false
        another = false
        rr_device_stop_at(opened, stopping)
        return opened
    }

    /// How the library's message begins for a pairing the device doesn't know (rr_device_open's error).
    public static let refusal = "the device doesn't accept this pairing"
    /// …for a pairing made before the device's key was kept with it, or one it can't read: only
    /// pairing again helps there too.
    public static let unchecked = "this pairing doesn't hold the device's key"
    /// How it words an answer that isn't the device's own: not a refusal — pairing again isn't
    /// what to do when something else has taken the device's address.
    public static let notTheDevice = "not the device this pairing was made with"
    /// …and for a call stopped at this side's bidding.
    public static let stopped = "stopped:"

    private func perform<T>(repeatable: Bool, _ body: (OpaquePointer) throws -> T) throws -> T {
        try lock.withLock {
            defer { noteStanding() }
            guard !closed else { throw Self.replaced }
            // A stop asked of the call before this one was for that call.
            standingLock.withLock {
                if !leaving {
                    rr_flag_lower(stopping)
                }
            }
            // A read finds out by itself (see `Recovery.run`). What is sent once isn't sent on one taken for gone.
            if device == nil || (broken && !repeatable) {
                try stand()
                noteStanding() // open while what follows holds it, an install for minutes
            }
            do {
                let result = try recovering(repeatable: repeatable, body)
                broken = false
                return result
            } catch {
                if Self.leavesConnectionInDoubt(error) {
                    broken = true
                }
                throw error
            }
        }
    }

    /// Under `lock`, when a call has its turn and before it begins on the device.
    private func mayStart() throws {
        // Let go of while this waited (for the connection, or to try again): not begun.
        let leaving: Bool = standingLock.withLock {
            self.leaving
        }
        guard !leaving else { throw Self.replaced }
        // Switched off while this waited its turn: a stop asked then was for this call too.
        let asked: (@Sendable () -> Bool)? = standingLock.withLock {
            self.mayBegin
        }
        guard asked?() ?? true
        else { throw Failure.notBegun("\(Self.stopped) its device was switched off before it began") }
    }

    private func recovering<T>(repeatable: Bool, _ body: (OpaquePointer) throws -> T) throws -> T {
        try Recovery.run(repeatable: repeatable, attempt: {
            do {
                try mayStart()
                return try body(device!)
            } catch {
                onEvent?("failed: \(error)")
                throw error
            }
        }, pause: {
            onEvent?("trying again on the same connection")
            Thread.sleep(forTimeInterval: 1)
        }, reopen: {
            // The old connection goes only once a new one stands.
            guard let fresh = try? open() else {
                onEvent?("no new connection can be made; keeping the old one")
                return false
            }
            rr_device_close(device)
            device = fresh
            onEvent?("reopened")
            return true
        })
    }
}

/// One element accessibility says is on the screen: its caption, and its identifier if the app set one.
public struct ScreenElement: Codable, Equatable, Sendable {
    public var caption: String
    public var identifier: String?

    public init(caption: String, identifier: String? = nil) {
        self.caption = caption
        self.identifier = identifier
    }

    /// As the library answers them: a field missing, or not text, isn't there.
    public static func list(_ answered: Any?) -> [ScreenElement] {
        (answered as? [[String: Any]] ?? []).map {
            ScreenElement(caption: $0["caption"] as? String ?? "", identifier: $0["identifier"] as? String)
        }
    }

    /// Its caption, then its identifier if it has one. The same in `roamrunctl mcp`.
    public var line: String {
        identifier.map {
            "\(caption) — id: \($0)"
        } ?? caption
    }
}
