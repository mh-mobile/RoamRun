import Foundation
import os
import Testing
@testable import RoamRun

@Test func socksRoutesArePerDeviceAndKeepLoginsOutOfTheProfile() throws {
    let saved = profile("Phone")
    let settings = SOCKSSettings(host: "proxy.example", port: 1080, credentialID: UUID())
    var draft = SOCKSDraft(settings)
    #expect(!SOCKSDraft(nil).enabled && draft.unchanged(from: settings))
    draft.username = "test-user"
    draft.password = "test-value"
    let edit = try draft.connection(previous: settings)
    var updated = try #require(edit.settings)
    #expect(updated.credentialID == nil && !draft.unchanged(from: settings))
    #expect(edit.login?.username == draft.username && edit.login?.password == draft.password)
    updated.credentialID = UUID()
    var changed = saved
    changed.socks = updated
    let encoded = try JSONEncoder().encode([saved, changed])
    let json = String(decoding: encoded, as: UTF8.self)
    #expect(!json.contains(draft.username) && !json.contains(draft.password))
    let loaded = try JSONDecoder().decode([DeviceProfile].self, from: encoded)
    #expect(loaded.map(\.socks) == [nil, updated])
    #expect(ProfileStore.merge(base: [saved], wanted: [saved], disk: [changed]) == [changed])
    #expect(SharedPairing(device: changed, pairing: "test").device.socks == nil)
    #expect(updated.account(for: saved.id) != updated.account(for: UUID()))
}

@Test func socksKeepsCredentialsOnlyForTheSameProxy() throws {
    let settings = SOCKSSettings(host: "proxy.example", port: 1080, credentialID: UUID())
    var draft = SOCKSDraft(settings)
    draft.enabled = false
    let off = try #require(draft.connection(previous: settings).settings)
    #expect(!off.enabled && off.credentialID == settings.credentialID)
    draft.host = "other.example"
    #expect(draft.unchanged(from: off))
    draft.enabled = true
    #expect(throws: SOCKSError.self) { try draft.connection(previous: off) }
    draft.host = settings.host
    draft.port = "1081"
    #expect(throws: SOCKSError.self) { try draft.connection(previous: off) }
    draft.authenticate = false
    #expect(try draft.connection(previous: settings).settings?.credentialID == nil)
    draft.username = "ignored"
    #expect(draft.unchanged(from: SOCKSSettings(host: settings.host, port: 1081)))
}

@Test(arguments: ["127.0.0.1", "127.2.3.4", "::1", "::ffff:127.0.0.1", "localhost"])
func socksRejectsLoopbackDevicesButAllowsALocalProxy(_ host: String) async throws {
    guard #available(macOS 14, *) else { return }
    var saved = profile("Phone")
    saved.providerIP = host
    var proxy = SOCKSSettings(host: "127.0.0.1", port: 1080)
    await #expect(throws: SOCKSError.self) { try await proxy.proxy(for: saved) }
    proxy.enabled = false
    #expect(try await proxy.proxy(for: saved) == nil)
    proxy.enabled = true
    saved.providerIP = "192.0.2.1"
    #expect(try await proxy.proxy(for: saved)?.context.proxyConfigurations.first?.allowFailover == false)
}

@Test func socksDraftRequiresAServerPortAndSelectedCredentials() async throws {
    var draft = SOCKSDraft(SOCKSSettings(host: "  ", port: 1080))
    #expect(throws: SOCKSError.self) { try draft.connection(previous: nil) }
    for host in ["proxy_dev.invalid", "代理.invalid", "localhost", "[2001:db8::1]"] {
        draft.host = " \(host) "
        let settings = try #require(draft.connection(previous: nil).settings)
        let saved = try JSONDecoder().decode(SOCKSSettings.self, from: JSONEncoder().encode(settings))
        #expect(saved.endpoint == "\(host):1080")
        if #available(macOS 14, *) {
            #expect(try await saved.proxy(for: profile("Phone"))?.context.proxyConfigurations.count == 1)
        }
    }
    for port in ["", "+1", "0", "65536", "bad"] {
        draft.port = port
        #expect(throws: SOCKSError.self) { try draft.connection(previous: nil) }
    }
    draft.port = "65535"
    draft.authenticate = true
    draft.username = "user"
    for bad in ["", "a\0b", String(repeating: "ü", count: 128)] {
        draft.password = bad
        #expect(throws: SOCKSError.self) { try draft.connection(previous: nil) }
    }
}

@Test func socksLoginReplacementKeepsOnlyTheCommittedAccount() async throws {
    let items = OSAllocatedUnfairLock(initialState: [String: Data]())
    let store = SOCKSKeychain(read: { account in
        (errSecSuccess, items.withLock {
            $0[account]
        })
    }, add: { account, data in
        items.withLock {
            $0[account] = data
        }
        return errSecSuccess
    }, delete: { account in
        _ = items.withLock {
            $0.removeValue(forKey: account)
        }
        return errSecSuccess
    })
    var p = profile("Phone")
    var draft = SOCKSDraft(SOCKSSettings(host: "localhost", port: 1080))
    draft.authenticate = true
    draft.username = "test"
    draft.password = "original"
    p.socks = try await draft.prepare(for: p, keychain: store)
    let first = try #require(p.socks?.account(for: p.id))
    draft.password = "replacement"
    for saved in [false, true] {
        let edit = try await draft.prepare(for: p, keychain: store)
        let unused = try #require(SOCKSKeychain.unusedLogin(for: p, replacingWith: edit, saved: saved))
        #expect(await store.remove(unused))
        if saved {
            p.socks = edit
        }
        let account = try #require(p.socks?.account(for: p.id))
        #expect(try store.load(account).password == (saved ? draft.password : "original"))
        #expect((account == first) == !saved && items.withLock {
            $0.count
        } == 1)
    }
    draft.authenticate = false
    let cleared = try await draft.prepare(for: p, keychain: store)
    let unused = try #require(SOCKSKeychain.unusedLogin(for: p, replacingWith: cleared, saved: true))
    #expect(await store.remove(unused))
    #expect(items.withLock {
        $0.isEmpty
    })
}

// MARK: - Device names

@Test func addDeviceRefusesADeviceTheCLISavedSinceTheListWasRead() throws {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let app = ProfileStore(directory: dir)
    let mine = app.load()
    var cli = profile("CLI Phone")
    cli.providerIP = "100.64.0.10"
    cli.instanceName = "6BF40D22-D414-41D0-BE80-7567AE75B2BC"
    try #require(ProfileStore(directory: dir).save(base: [], wanted: [cli]) != nil)
    let refusal = { (ip: String, instance: String, udid: String?) in
        AppCoordinator.addRefusal(name: "App Phone", ip: ip, instanceName: instance, udid: udid,
                                  mine: mine, store: app)
    }
    #expect(refusal(cli.providerIP, "other", nil) == "This device is already saved as “CLI Phone”.")
    #expect(refusal("100.64.0.11", cli.instanceName, nil) == "This device is already saved as “CLI Phone”.")
    #expect(refusal("100.64.0.11", "other", nil) == nil)
    #expect(AppCoordinator.addRefusal(name: "cli phone", ip: "100.64.0.11", instanceName: "other", udid: nil,
                                      mine: mine, store: app) != nil)
    // One this app has, moved by `roamrun up` since to an address it hasn't seen.
    var moved = cli
    moved.providerIP = "100.64.0.12"
    try #require(ProfileStore(directory: dir).save(base: [cli], wanted: [moved]) != nil)
    #expect(AppCoordinator.addRefusal(name: "App Phone", ip: moved.providerIP, instanceName: "other", udid: nil,
                                      mine: [cli], store: app) == "This device is already saved as “CLI Phone”.")
}

@Test func nameClashIgnoresCaseAndSurroundingSpaces() {
    let saved = [profile("iPhone")]
    #expect(saved.isNameTaken("iphone"))
    #expect(saved.isNameTaken(" iPhone "))
    #expect(!saved.isNameTaken("iPhone 2"))
}

@Test func renamingToYourOwnNameIsFine() {
    let p = profile("iPhone")
    #expect(![p].isNameTaken("iPhone", except: p.id))
}

@Test func uniqueNameCountsUp() {
    #expect([profile("iPad")].uniqueName("iPhone") == "iPhone")
    #expect([profile("iPhone"), profile("iPhone 2")].uniqueName("iPhone") == "iPhone 3")
}

// MARK: - Device icons

@Test func iconFollowsDeviceType() {
    var p = profile("x")
    #expect(p.symbol == "iphone")
    p.deviceType = "iPad"
    #expect(p.symbol == "ipad")
    p.deviceType = "appleTV"
    #expect(p.symbol == "appletv")
    p.deviceType = "appleWatch" // unknown kinds fall back
    #expect(p.symbol == "iphone")
}

@Test func namesWithControlCharactersAreRejected() {
    #expect([DeviceProfile]().nameProblem("iPhone\u{1B}[31m") != nil)
    #expect([DeviceProfile]().nameProblem("👩\u{200D}💻 iPhone") == nil) // ZWJ emoji is fine
}

/// What isn't a device at all, among the saved ones, costs neither the others nor the process.
@Test func aListWithSomethingElseInItKeepsItsDevices() throws {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let one = String(decoding: try JSONEncoder().encode(profile("iPhone")), as: UTF8.self)
    try Data(#"[null, "x", 3, [], \#(one)]"#.utf8).write(to: dir.appendingPathComponent("profiles.json"))
    #expect(ProfileStore(directory: dir).load().map(\.displayName) == ["iPhone"])

    let entry = String(
        decoding: try JSONEncoder().encode(StatusFile.Entry(
            pid: 1,
            status: "Ready",
            detail: "",
            ready: true,
            tunnelPorts: [],
            updated: Date(timeIntervalSince1970: 0)
        )),
        as: UTF8.self
    )
    let (bad, good) = (UUID(), UUID())
    let status = StatusFile.decode(Data(#"["\#(bad)", null, "\#(UUID())", "x", "\#(good)", \#(entry)]"#.utf8))
    #expect(Array(status.keys) == [good])
}

/// The app lists what the CLI saved while it runs: a device it never saw — not one it has,
/// not one it removed, and not one it added again itself meanwhile.
@Test func aDeviceSavedByAnotherProcessIsTheOnlyOneTakenIn() throws {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let app = ProfileStore(directory: dir), cli = ProfileStore(directory: dir)
    #expect(app.written == nil)
    var kept = profile("iPad"), removed = profile("Old")
    kept.providerIP = "100.64.0.1"
    removed.providerIP = "100.64.0.2"
    let read = try #require(app.save(base: [], wanted: [kept, removed]))
    let first = try #require(app.written)
    #expect(app.savedElsewhere(base: read, mine: [kept]).isEmpty) // removed here, still on disk: not taken back
    var new = profile("iPhone")
    new.providerIP = "100.64.0.3"
    var moved = kept
    moved.remotePairingPort = 50001
    #expect(cli.update {
        $0 = [moved, removed, new]
    })
    #expect(try #require(app.written) >= first)
    #expect(app.savedElsewhere(base: read, mine: [kept]) == [new]) // …and what it has keeps what it has
    var again = profile("iPhone")
    again.providerIP = "100.64.0.3"
    #expect(app.savedElsewhere(base: read, mine: [kept, again]).isEmpty) // added here too meanwhile: that one stands
    try Data("{".utf8).write(to: dir.appendingPathComponent("profiles.json"))
    #expect(app.savedElsewhere(base: [], mine: []).isEmpty)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o000],
        ofItemAtPath: dir.appendingPathComponent("profiles.json").path
    )
    #expect(app.savedElsewhere(base: [], mine: []).isEmpty) // unreadable: nothing is taken for the list
}

/// A name is taken by a device the CLI saved since the app read its list, too.
@Test func aNameSavedByAnotherProcessMeanwhileIsTaken() {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let app = ProfileStore(directory: dir), cli = ProfileStore(directory: dir)
    let mine = profile("iPad")
    #expect(app.save(base: [], wanted: [mine]) != nil)
    #expect(cli.update {
        $0.append(profile("iPhone"))
    })
    let known = app.known(with: [mine]) // the app's list, as it read it before
    #expect(known.count == 2 && known.nameProblem("iphone") != nil)
    #expect([mine].nameProblem("iphone") == nil)
    #expect(known.nameProblem("iPad", except: mine.id) == nil && known.uniqueName("iPhone") == "iPhone 2")
}

// MARK: - Saved file compatibility

@Test func profilesFromOlderAndNewerVersionsDecode() throws {
    // As 0.1.x writes it.
    let v01 = #"[{"id":"940F4303-91B8-4C9C-9861-763E5429DDC6","displayName":"iPad","instanceName":"6E44","serviceType":"_remotepairing._tcp","domain":"local","remotePairingPort":49152,"bonjourHost":"my-ipad.local","txt":{"identifier":"AB"},"providerID":"tailscale","providerHostName":"my-ipad","providerIP":"100.64.0.10","udid":"00008101-000A00000000A001"}]"#
    let old = try JSONDecoder().decode([DeviceProfile].self, from: Data(v01.utf8))
    #expect(old.first?.displayName == "iPad" && old.first?.remotePairingPort == 49152 && old.first?.deviceType == nil)
    // Fields missing, or added by a later version: still readable.
    let sparse = #"[{"id":"940F4303-91B8-4C9C-9861-763E5429DDC6","instanceName":"6E44","providerIP":"100.64.0.10","futureField":true}]"#
    let p = try JSONDecoder().decode([DeviceProfile].self, from: Data(sparse.utf8))
    #expect(p.first?.serviceType == "_remotepairing._tcp" && p.first?.providerID == "tailscale")
    // Not a device at all: refused, so the file is kept aside rather than turned into a ghost entry.
    #expect((try? JSONDecoder().decode([DeviceProfile].self, from: Data("[{}]".utf8))) == nil)
    // And what we write reads back the same.
    #expect(try JSONDecoder().decode([DeviceProfile].self, from: JSONEncoder().encode(old)) == old)
}

// MARK: - Profiles saved from two processes

@Test func theAppDoesntUndoAnEndpointRoamrunUpSaved() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("roamrun-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let app = ProfileStore(directory: dir), cli = ProfileStore(directory: dir)
    var phone = profile("iPhone"), pad = profile("iPad")
    phone.providerIP = "100.64.0.10"
    pad.providerIP = "100.64.0.11"
    #expect(app.save(base: [], wanted: [phone, pad]) != nil)

    // The app keeps its list in memory from here on; `roamrun up` moves the phone.
    let held = [phone, pad]
    var moved = cli.load()
    moved[0].providerIP = "100.64.0.99"
    moved[0].remotePairingPort = 50000
    #expect(cli.save(base: cli.load(), wanted: moved) != nil)

    // Now the app saves for an unrelated reason: a rename of the *other* device.
    var stale = held
    stale[1].displayName = "iPad Pro"
    let saved = app.save(base: held, wanted: stale)
    #expect(saved?.first(where: {
        $0.id == phone.id
    })?.providerIP == "100.64.0.99")
    #expect(saved?.first(where: {
        $0.id == phone.id
    })?.remotePairingPort == 50000)
    #expect(saved?.first(where: {
        $0.id == pad.id
    })?.displayName == "iPad Pro")
    #expect(app.load() == saved)
}

@Test func thisProcessStillOwnsWhatItChangedAndWhoIsInTheList() {
    var phone = profile("iPhone"), pad = profile("iPad")
    phone.providerIP = "old"
    let base = [phone, pad]
    var onDisk = base
    onDisk[0].providerIP = "theirs"
    // Changed here too: ours wins, it is the newer intent.
    var mine = base
    mine[0].providerIP = "mine"
    #expect(ProfileStore.merge(base: base, wanted: mine, disk: onDisk)[0].providerIP == "mine")
    // Deleted here: the disk's copy doesn't come back.
    let without = ProfileStore.merge(base: base, wanted: [pad], disk: onDisk)
    #expect(without.map(\.id) == [pad.id])
    // Added here: kept, even though the disk has never seen it.
    let vision = profile("Vision")
    let added = ProfileStore.merge(base: base, wanted: base + [vision], disk: onDisk)
    #expect(added.map(\.id) == [phone.id, pad.id, vision.id])
}

@Test func updateRoundTripsTheListAndIgnoresAnUnknownID() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("roamrun-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = ProfileStore(directory: dir)
    var phone = profile("iPhone")
    phone.providerIP = "100.64.0.10"
    #expect(store.save(base: [], wanted: [phone]) != nil)
    // What `roamrun up` does. Reading the file first and merging afterwards would
    // drop a device the app added in between, since membership follows the caller.
    #expect(store.update { all in
        guard let i = all.firstIndex(where: {
            $0.id == phone.id
        }) else { return }
        all[i].providerIP = "100.64.0.99"
    })
    #expect(store.load().first?.providerIP == "100.64.0.99")
    // An id it doesn't know: nothing is changed, and nothing is lost either.
    #expect(store.update { all in
        guard let i = all.firstIndex(where: {
            $0.id == UUID()
        }) else { return }
        all[i].displayName = "never"
    })
    #expect(store.load().map(\.displayName) == ["iPhone"])
}

@Test func anUnreadableDeviceListIsNeverWrittenOver() throws {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = ProfileStore(directory: dir)
    let saved = [profile("iPhone"), profile("iPad")]
    #expect(store.save(base: [], wanted: saved) == saved)
    let file = dir.appendingPathComponent("profiles.json").path
    chmod(file, 0)
    defer { chmod(file, 0o600) }
    // `roamrun up` learning a UDID, and the app saving a list it had to start empty.
    #expect(!store.update {
        if !$0.isEmpty {
            $0[0].udid = "U"
        }
    })
    #expect(store.save(base: [], wanted: [profile("New")]) == nil)
    #expect(store.unreadable)
    chmod(file, 0o600)
    #expect(store.load() == saved)
    #expect(!store.unreadable)
}

@Test func anUpdateThatChangesNothingWritesNothing() throws {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = ProfileStore(directory: dir)
    #expect(store.update { _ in }) // no file and nothing to add
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("profiles.json").path))
}

@Test func devicesThisProcessNeverSawStayOnDisk() {
    let a = profile("A"), b = profile("B"), new = profile("New")
    // Started from an unreadable list (nothing seen), then added one: the others stay.
    #expect(Set(ProfileStore.merge(base: [], wanted: [new], disk: [a, b]).map(\.id)) == Set([a.id, b.id, new.id]))
    // Deleted here — it was seen — so it doesn't come back.
    #expect(ProfileStore.merge(base: [a, b], wanted: [b], disk: [a, b]).map(\.id) == [b.id])
}

@Test func aListThatBecomesReadableAgainIsntWrittenOverByTheEmptyOneWeStartedWith() throws {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = ProfileStore(directory: dir)
    let saved = [profile("iPhone"), profile("iPad")]
    #expect(store.save(base: [], wanted: saved) == saved)
    let file = dir.appendingPathComponent("profiles.json").path
    chmod(file, 0)
    let seen = store.load() // the app at launch: nothing it can read
    #expect(seen.isEmpty && store.unreadable)
    chmod(file, 0o600) // the permission comes back while it runs
    let added = profile("New")
    let after = try #require(store.save(base: seen, wanted: [added]))
    #expect(Set(after.map(\.id)) == Set(saved.map(\.id) + [added.id]))
    #expect(Set(store.load().map(\.id)) == Set(after.map(\.id)))
}

@Test func aPortScanStillSelectsItsDeviceAfterSavingRestoresOtherDevices() throws {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = ProfileStore(directory: dir)
    let restored = profile("A"), scanned = profile("B")
    #expect(store.save(base: [], wanted: [restored]) == [restored])
    // The app only knows B; this save is the first one after A becomes readable.
    let updated = try #require(AppCoordinator.saveScannedPort(49160, for: scanned.id, in: [scanned]) { changed in
        store.save(base: [], wanted: changed) ?? changed
    })
    #expect(store.load().map(\.id) == [restored.id, scanned.id])
    #expect(store.load().first == restored)
    #expect(updated.id == scanned.id)
    #expect(updated.remotePairingPort == 49160)
}

@Test func onlyTestRunnersTripTheRealFolderGuard() {
    #expect(ProfileStore.isTestRunner("xctest"))
    #expect(ProfileStore.isTestRunner("swiftpm-testing-helper"))
    #expect(ProfileStore.isTestRunner(ProcessInfo.processInfo.processName)) // so it fires in this very run
    for name in ["RoamRun", "roamrun", "xctest-helper", ""] {
        #expect(!ProfileStore.isTestRunner(name), "\(name)")
    }
}

@Test func aDeviceAddedAgainWhileTheListWasUnreadableDoesntComeBackTwice() {
    var old = profile("iPhone"), again = profile("iPhone")
    old.udid = "00008130-000D00000000D004"
    again.udid = "00008130-000d00000000d004"
    let other = profile("iPad")
    let merged = ProfileStore.merge(base: [], wanted: [again], disk: [old, other])
    #expect(Set(merged.map(\.id)) == Set([again.id, other.id]))
}

@Test func malformedProfilesAreKeptAsideUnderANameNotTaken() throws {
    let dir = scratchDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("profiles.json")
    let damaged = Data(#"[{"displayName":"Recoverable iPhone","providerIP":"100.64.0.9","remotePairingPort":"invalid"}]"#
        .utf8)
    try damaged.write(to: file)
    let second = Int(Date.now.timeIntervalSince1970)
    for offset in 0 ... 5 {
        try Data("older damaged contents".utf8).write(
            to: dir.appendingPathComponent("profiles.json.unreadable-\(second + offset)")
        )
    }
    let store = ProfileStore(directory: dir)
    #expect(store.save(base: [], wanted: [profile("New")]) != nil)
    let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    #expect(files.contains {
        (try? Data(contentsOf: $0)) == damaged
    })
    // Written whole since: read whole (the app takes a list read so as what its next save starts from).
    #expect(store.load().map(\.displayName) == ["New"] && store.keptUnreadable == nil)
}

@Test func malformedProfilesThatCannotBeKeptAsideAreNotWrittenOver() throws {
    let dir = scratchDir()
    let fm = FileManager.default
    defer {
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try? fm.removeItem(at: dir)
    }
    let kept = try String(decoding: JSONEncoder().encode(profile("Kept")), as: UTF8.self)
    let damaged = Data("[\(kept),{\"displayName\":\"Broken\",\"remotePairingPort\":\"invalid\"}]".utf8)
    try damaged.write(to: dir.appendingPathComponent("profiles.json"))
    fm.createFile(atPath: dir.appendingPathComponent("profiles.lock").path, contents: nil)
    try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path) // no copy can be made
    let store = ProfileStore(directory: dir)
    #expect(store.load().map(\.displayName) == ["Kept"]) // what decodes is still read
    #expect(store.unreadable && store.keptUnreadable == nil)
    #expect(store.save(base: [], wanted: [profile("New")]) == nil)
    #expect(try Data(contentsOf: dir.appendingPathComponent("profiles.json")) == damaged)
}
