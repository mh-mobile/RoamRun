import Foundation

/// What `roamrun share` leaves for the app while it runs, in usb-share.json: that a device is
/// shared, with which Mac, and which process to stop. One share runs at a time (one port).
struct ShareRecord: Codable, Equatable {
    var pid: Int32
    /// When that process started: a record without it, or of a PID used again, is no share.
    var started: Double?
    var udid: String
    var device: String?
    var mac: String
    /// The device is seen on USB.
    var connected: Bool
    var trouble: ShareTrouble?

    typealias Liveness = (ShareRecord) -> Bool

    /// nil without a share, or when the process that wrote it is gone.
    static func read(in dir: URL = ProfileStore.directory, live: Liveness = isLive) -> ShareRecord? {
        guard let data = try? Data(contentsOf: file(in: dir)),
              let record = try? JSONDecoder().decode(ShareRecord.self, from: data), live(record) else { return nil }
        return record
    }

    func write(in dir: URL = ProfileStore.directory) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = Self.file(in: dir)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        // Every atomic write makes a new file: umask would decide its mode otherwise.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Removes the record `pid` wrote, not one another share has written since.
    static func remove(by pid: Int32, in dir: URL = ProfileStore.directory) {
        let url = file(in: dir)
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(ShareRecord.self, from: data), record.pid == pid else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func isLive(_ record: ShareRecord) -> Bool {
        record.started != nil && StatusFile.isRoamRun(pid: record.pid, started: record.started)
    }

    private static func file(in dir: URL) -> URL {
        dir.appendingPathComponent("usb-share.json")
    }
}
