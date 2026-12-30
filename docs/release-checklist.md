# Release checklist

Unit tests and CI cover parsing, rules, relays on localhost and the status file.
The bridge itself only proves itself with a real device on another network, so
run this before a release. Use a build of the release branch (`make app` in a fresh
clone), before it goes into `main`. Quit any installed RoamRun first, and keep the
device unlocked with its screen on. Items 12-14 and the ends of 22 and 30 come after,
with the released dmg, the tap and the archives.

## What to run

Not everything every time. Always: items 1-4, 10, 12-14 (about 15 minutes).
On top, by what the release changed:

| Changed | Run |
|---|---|
| Bridge start/stop, helpers, status file, `up`/`down` | 5, 6, 8 |
| `run`, `logs`, launch options | 7 |
| How `<name>` finds a device (RoamRun name, Tailscale name, id) | 1 and 3 with the device's Tailscale name; 27 with `--to` its Tailscale name |
| Relays, tunnel ports, more than one device | 9, 18 |
| Home detection, Local Network | 11 |
| `roamrun ota`, the OTA server or `tailscale serve` | 15 |
| Pausing on cellular, sleep and wake | 16, 17, 18 |
| Device control, its library (`Rust/RoamRunDevice`), `idevice`'s version, the Keychain | 19-26 |
| `share`, `up --via` | 32 |
| Windows, menus, accessibility | UI at scale and for everyone |

`scripts/release-check.sh <name> <bundle id>` runs items 1-3, 5, the CLI half of 6, and 8
unattended (device away, app quit) and prints ok/FAIL per step. It kills helpers and removes
the status file, so it refuses to start while any bridge runs: `roamrun down` each first (an
`up -d` outlives its terminal).

Known, not regressions: Xcode's session doesn't survive the Mac sleeping for minutes: iOS drops
the tunnel and Xcode has to run again.

## One device, away (e.g. on a phone's hotspot)

1. `roamrun up <name> -d`, then `roamrun status <name> --wait 60` → Ready (exit 0).
2. `xcrun devicectl device process launch --device <udid> <bundle id>` → the app starts.
3. `roamrun screenshot <name>` → a PNG of the device's screen.
4. Xcode: Run with a breakpoint → it stops there.
5. Kill the bridge's `log stream`, then its `dns-sd -P` (`ps -ax | grep roamrun.local`):
   each time the bridge shows the error and is Ready again within ~30 s; launch again.
6. Delete `~/Library/Application Support/RoamRun/status.json` while it's Ready:
   `roamrun status <name>` shows it again within ~10 s.
   Then, with the app bridging it: delete `status.json` again and at once run
   `roamrun up <name> -d`. The CLI takes the device, and within ~10 s the app
   steps back — only one `dns-sd -P … roamrun.local` for that device is left
   (`ps -ax`). `roamrun down <name>` stops both (the app doesn't take it back).
   And with a `roamrun up <name> -d` running and the app quit: a second `roamrun up <name>`
   exits at once saying the first handles it (exit 0 when Ready or on this Wi‑Fi, 1 while it
   is coming up or retrying), and `<name>-<the start of its id>.log` in `~/Library/Logs/RoamRun/` is not rotated.
7. Launch options, with an app that prints `ProcessInfo.processInfo.arguments`,
   its environment and the URL it opens (or check them in the debugger):
   `roamrun run <name> --logs --arg -RRTest --arg yes --env RR_VALUE=123 --url <a URL it handles>`
   → the log shows `-RRTest yes` and `RR_VALUE=123`, the app opens that URL's screen, and
   `roamrun screenshot <name>` shows it.
8. `roamrun down <name>` → no `dns-sd -P … roamrun.local` or `log stream` left (`ps -ax`).

## Two devices, both away (the multi-device path)

9. Bridge both from the app. Launch an app on each, a few times in turn: every
   launch works and each device only gets its own tunnel ports (Technical details).
   Then both at once, 15 rounds: every launch works and both stay Ready.
   `for i in $(seq 15); do for u in <udid1> <udid2>; do xcrun devicectl device process launch --device $u --terminate-existing <bundle id> & done; wait; done`
   Cold, 3 times: quit the app, wait ~20 s (no `dns-sd … roamrun.local` left), reopen it —
   both bridges start and set up their tunnels together — then launch on both at once
   as soon as both are Ready. A CoreDevice error 10004 ("process identifier … could not
   be determined") has so far been the launch racing the app, not the bridge (the device
   answered); retry it, and look closer if it repeats.

## Home

10. Put the device on this Mac's Wi‑Fi: the bridge shows "On this Wi‑Fi" within
   ~10 s, and Xcode still runs on it. Back on the hotspot: Ready again within ~40 s.

11. With the bridge run **from the app** (the checks below read the app's own
   state), turn RoamRun off in System Settings › Privacy & Security › Local Network
   and put the device on this Mac's Wi‑Fi: within ~10 s the window, the activity log,
   `roamrun status` and `roamrun doctor` (a `!` line) all say the local network is
   blocked, and the bridge keeps running. Turn it back on: the notice is gone within
   ~2 minutes and "On this Wi‑Fi" comes back.

## Over the air

15. On a real device — required whenever `roamrun ota` changed, which includes
    the release that introduced it. Store a build, open the printed address on it
    and install. Then check `tailscale serve status` shows one entry on the OTA
    port and nothing else moved, that quitting RoamRun gives it back, that
    force-quitting leaves it behind, and that opening RoamRun again reclaims it.

## Pausing and sleep

16. **Keep debugging on cellular** off, the device bridged away, then on cellular only:
    it shows Waiting for device · Cellular and stays that way for 30+ minutes: no error,
    no port scan in the log. Sleep the Mac for a minute meanwhile: on wake nothing is
    re-registered (no "re-announcing" while paused). Back on a Wi‑Fi: Ready again.
17. With an Xcode debug session running, sleep the Mac for a few seconds: the session
    carries on.
18. **Keep debugging on cellular** on, Ready on another Wi‑Fi, then on cellular only for ten
    minutes, then back on that Wi‑Fi → Ready again within a minute. Afterwards
    `/usr/bin/log show --last 30m --predicate 'subsystem == "io.github.mh-mobile.roamrun" AND (category == "relay" OR category == "status")'`
    shows one `Connection refused … dialing it at most every 3s` line for the spell (not
    one per dial), one `answers again` line at its end, and a `status` line for each
    change, the one on leaving Wi‑Fi with the tunnel relays still open. The `answers again`
    line's count of connections closed without dialing, over the spell's seconds, stays
    around 30 a second (31 measured: 7942 in 254 s, beside 79 refused dials): far more
    means it now spins on the closed connections. (Without the hold it was ~12 a second —
    each redial took a round trip to the device as well; held, only remotepairingd's own
    wait before it redials is left.) This needs a debug session held over the spell (an app
    launched and lldb left attached): without one the bridge gives up after three minutes
    and starts anew, and no `answers again` line is written.

## Device control (a device on iOS 27 or later)

19. No pairing of RoamRun's own yet (remove it on the device's page, and RoamRun's entry on
    the device under Settings › Privacy & Security › Developer Mode), and no key from a build
    signed otherwise (a developer's: the Keychain asks about it for this one —
    `security delete-generic-password -s io.github.mh-mobile.roamrun.device-control -a pairings`, and
    the same with `-a allowed`), device on this Mac's
    Wi‑Fi: **Device control › Set Up…**, pick RoamRun on the device, enter the code → the page
    says connected; the Keychain asked nothing; `~/Library/Application Support/RoamRun/`
    holds `device-pairing-<UDID>.sealed` (0600) with no `private_key` in it
    (`grep -c -a private_key` → 0).
    The switch beside **Device control** is on. Switched off: `roamrun look <name>` fails with
    "switched off" and `roamrun status <name>` says so; quit and reopen RoamRun: still off. On
    again: `look` works. On a spare Mac or VM only (it costs the pairing): with RoamRun quit,
    delete the Keychain item for account `pairings` and add one of your own
    (`security add-generic-password -s io.github.mh-mobile.roamrun.device-control -a pairings -w
    $(printf 'x%.0s' {1..32})`), open this release and **Pair Again…** → macOS asks about the
    item (a key another program put there isn't read unasked); deny it. The same for the list of what
    is switched on, with a device that was switched off: with RoamRun quit, delete the item for
    account `allowed` and add one with `-A` (and once with `-T <the app's binary>`) holding
    `["<its mark>"]` — `{ printf '%s\0' "$(echo <UDID> | tr A-Z a-z)"; cat device-pairing-<UDID>.sealed; } | shasum -a 256` —; open RoamRun → macOS asks about the
    item (deny it), and the device's switch reads off. If it reads on without a question, the list
    can be forged: not released so. (`security add-generic-password -s
    io.github.mh-mobile.roamrun.device-control -a allowed -A -w '["<that mark>"]'`; afterwards
    delete that item with `security delete-generic-password -s … -a allowed` and switch on in the app.)
    The switch as it is kept: (a) with RoamRun running, move `device-pairing-<UDID>.sealed` away,
    wait a minute, put it back, wait a minute — the page reads switched off; (b) switch a device
    off and quit at once (⌘Q), reopen — off; (c) `chmod 000 profiles.json`, open RoamRun, wait a
    minute, quit, restore the mode, reopen — every switch as it was; (d) **Pair Again…** on a
    device that was switched off — it reads on, and the sheet says so.
20. `roamrun look <name> /tmp/a.png`, then `tap`, `swipe`, `pinch` (2 on a map: it zooms in), `type`,
    `paste`, `press home` and `elements`, a `look` after each: each did what it says. The same through `roamrun mcp`
    from an agent. There too (when the hub's install or launch changed): `install` of an .app or
    .ipa signed for the device → answered at once; a `look` meanwhile → "installing";
    `install_status` until installed; `launch` → the app in front; no `install-*` left in
    `~/Library/Application Support/RoamRun/control/`.
21. Connected on a Wi‑Fi, then that Wi‑Fi off (cellular only): `look` still answers, and a
    minute later too.
22. Quit and reopen RoamRun: connected again without a prompt. Install this release over
    the previous one: the same.
23. Remove RoamRun's entry on the device: `roamrun status <name>` and the page say the
    pairing can no longer be used and offer **Pair Again…**, which works. (If they say instead
    that something else answers at the device's address, this iOS refuses before it proves
    itself: note it — the build then takes a removed pairing for a stranger, and isn't released so.
    Nor if it stays "not connected" and Pair Again is never offered.)
    Also with the pairing in place: lock the device, then restart it, and each time before it
    is unlocked look at `roamrun status <name>` — never that something else answers at the
    device's address; note it if it does. Locked, it stays connected (a `look` shows the
    lock screen, and a swipe is taken: SECURITY.md says so); restarted and not yet unlocked,
    it says not connected (the app keeps trying) within two minutes, with nothing asked of it
    meanwhile — as it does, within two minutes, after its entry is removed on the device.
24. Into a note, the device's keyboard an English one: `roamrun type <name> "<600 numbered
    characters>"` and a `look` right after — the last of them is there (none still on their
    way); once more in another app's field (a search field, a message draft not sent): the pace
    was measured in a note. Then, each time while `roamrun type <name> "<2000 characters>"` runs:
    switch the device off on its page; interrupt the command (Ctrl-C); **Remove…** the pairing —
    the typing stops within a moment, where it had got to and no further, and the command (where
    it still runs) says it was told to stop. Set it up again, then **Remove Device**: its
    `.sealed` file is gone. (After **Remove…** in the middle of a text the device was seen, twice on
    iOS 27.0, to show no keys for the pairing code: open a text field elsewhere on it first —
    the Home Screen's search — and they are back. Why isn't known.)
25. `roamrun key create <name> ~/k.json --as "RoamRun (check)"`, the code entered on the
    device: the file is written (0600) and the device lists "RoamRun (check)" beside this
    Mac's own entry. On another Mac that reaches the device (or a macOS VM on the tailnet):
    `roamrun key import k.json` → the device is in `roamrun devices`, `look` works, the
    file is gone. Remove "RoamRun (check)" on the device: that Mac's `status` says the pairing
    can no longer be used, and this Mac's still connects.
26. On a Mac whose pairing was made by a build before 0.3.0's release (developers' only: no
    release had device control): **Pair Again…** → the device lists a second "RoamRun (…)"
    entry; remove the older one there (it is every idevice-built tool's) → this Mac still
    connects.

## Install paths

12. Download the release dmg in a browser, install, open: it opens with no
    Gatekeeper block (notarized; `spctl -a -vv /Applications/RoamRun.app` says
    "Notarized Developer ID"); the first screen offers the CLI.
13. `brew upgrade --cask roamrun` from the previous version: the app quits,
    is replaced and reopens without another Gatekeeper prompt.
14. Tap: `brew style --cask mh-mobile/tap/roamrun` and
    `brew audit --cask --online mh-mobile/tap/roamrun`. The audit sometimes
    hangs on the download; if so, compare `shasum -a 256` of the published dmg
    with the cask by hand.

## UI at scale and for everyone

- `make app SNAPSHOT=1` (rebuild with plain `make app` afterwards), then
  `MB_FAKE_PROFILES=60 MB_FAKE_DEVICES=40` (see AGENTS.md):
  the sidebar, the Add Device list and the menu scroll instead of running off screen,
  long names truncate instead of pushing buttons away; also at the smallest window size.
- VoiceOver (⌘F5) or Accessibility Inspector on the main window, the Add Device sheet,
  the menu and the menu bar icon: every button says what it does, the chosen device in
  Add Device reads as selected, the connection line reads "Connected" / "Not connected",
  and the menu bar icon reads "RoamRun: <status>". With Reduce Motion on, the status
  icon doesn't spin.

27. Introducing a far Mac (when `pair`, `devices add`, the relay, Xcode or iOS changed). On a Mac
    that reaches the device only over the tailnet (a macOS VM will do; if it was cloned from an
    image another clone of which is paired, remove that one's entry on the device first), with no
    entry of its own on the device: Device Hub › Pair Nearby Device, `roamrun pair xcode` → one
    line on stdout. Here, device on this Wi‑Fi: `roamrun pair introduce <line> --host <its
    Tailscale name> --to <name>` → it says whose Mac that is, that it takes connections "from
    <the device's address> only", and the device lists "Pair with <its Tailscale name>". A wrong
    code first: the command stays, the device lets the code be typed again. The right one: it
    ends by itself, says nothing is announced or listening (`ps -ax | grep "dns-sd.*roamrun.local"`
    and `lsof -nP -iTCP -sTCP:LISTEN | grep RoamRun` agree), and prints a line. There:
    `roamrun devices add <line>`, `roamrun up <name>` → Ready, `devicectl … process launch`,
    and — with the OS symbols copied over — lldb at a breakpoint. The device lists that Mac under
    its own computer name, as `pair introduce` said. Then once more with the sheet on the far Mac
    closed: `pair introduce` says that Mac isn't waiting and announces nothing, exit 1, no line.
    And with the device on cellular: it says Tailscale doesn't reach the device directly
    on this Wi‑Fi, and announces nothing.
    Then by name, the far Mac's entry removed on the device first: there
    `roamrun pair xcode --with <this Mac's Tailscale name>`, here `roamrun pair introduce --host
    <its Tailscale name> --to <name>` with no line, and the button pressed after both wait → the
    far Mac says the device is saved, this Mac says that Mac saved it, `roamrun up <name>` there
    → Ready. Once more with the far Mac's command stopped (Ctrl-C) while this Mac stands in: this
    Mac stops, says that Mac went away, and nothing is announced or listening on either
    (`lsof -nP -iTCP:41830`). From a third machine of the tailnet, `nc <far Mac> 41830` while it
    waits: "Turned away a connection from …".

28. Device control on a far Mac (when `pair control`, the app's pairing, or the pairing
    library changed). On the far Mac (item 27's will do), the RoamRun app open and no pairing
    for the device held: `roamrun pair control --with <this Mac's Tailscale name>`; here, in a
    terminal of your own, `roamrun pair introduce --host <its Tailscale name> --to <name>` → it
    says "for device control", the device lists "Pair with <its Tailscale name>", and the code
    shows here and not there. Typed: here "is paired … switched on there", there exit 0, and
    `roamrun look <name>` there gives the screen. `lsof -nP -iTCP -sTCP:LISTEN | grep RoamRun`
    there shows nothing on its Tailscale address. Again without removing the pairing there:
    both say that Mac already holds one, and nothing is announced here. And once with the far
    command killed (`kill -9`) while it waits: within half a minute the app listens no more.

29. Introducing from the device itself (when `iOS/`, `pair … --with`, `--qr` or the wire changed).
    The Introducer app built from `iOS/` and installed; `xcrun swiftc … iOS/Checks/relay-check.swift`
    as its header says → "all checks passed". On the far Mac (item 27's), Pair Nearby Device, then
    `roamrun pair xcode --with <the device's Tailscale name> --qr` → a code is drawn last; in a
    window too small it says so instead. In the app: Scan → that Mac's name, Introduce → "Pair
    with <its name>" on the device, the code from Device Hub → the far Mac says the device is
    saved (or "saved already; it now holds that line's announcement"), the app says that
    Mac knows it, `roamrun up <name>` there → Ready. With nothing waiting there: the app says that
    Mac isn't waiting. Stopped in the app before the button was pressed there, then Introduce
    again: the far Mac answers the second time. `roamrun pair control --with <device>` with the
    RoamRun app open there: the code shows on the device (a notification, and where iOS shows the
    app's task), typed → both say paired, `roamrun look <name>` there. `roamrun pair xcode --qr`
    alone: the app reads name and offer, and afterwards shows a line that `roamrun devices add`
    takes there. A link `roamrun-introducer://example.com` opened on the device: refused.

30. Introducing from a machine without RoamRun (when `Rust/roamrunctl`, `pair … --with` or the
    wire changed). `Rust/roamrunctl/scripts/local-check.py` as its header says → every line ok. On
    a Linux machine on the device's Wi‑Fi, signed in to the tailnet, with the roamrunctl the pull
    request's CI built (its artifacts): the far Mac's `roamrun pair xcode --with <that machine>`, there `roamrunctl
    pair introduce --host <far Mac> --to <the device's Tailscale name>` → the device lists the far
    Mac, the code from Device Hub → both say saved, `roamrun up <name>` on the far Mac → Ready,
    and nothing is left announced or listening on either (`pgrep roamrunctl`, `lsof -nP
    -iTCP:41830`; on Windows `Get-Process roamrunctl`, `netstat -an | findstr 41830`). The same with `--offer "$(ssh <far Mac> /Applications/RoamRun.app/Contents/MacOS/RoamRun pair xcode)"` and no `--with`:
    a line on stdout that `roamrun devices add` takes. `roamrun pair control --with <that
    machine>` with the app open on the far Mac, roamrunctl run by yourself: the code shows there,
    typed → both say paired and switched on. On Windows, the same three. On a Mac without RoamRun
    running it, Xcode's pairing once. `--as <name>` once: the far Mac saves it under that. Stopped
    with Ctrl-C while announced: nothing left announced (`dns-sd -B
    _remotepairing-pairable-host._tcp` on a Mac there). On a machine with wired and Wi‑Fi both on
    the device's network, if one is at hand: it says its other address, and `--on <that>` takes
    it. After the release: each install command of roamrunctl's README — Linux, Windows, macOS,
    `brew install mh-mobile/tap/roamrunctl`, `cargo install` — then `roamrunctl --version`.

30a. roamrunctl holding a device (when `Rust/roamrunctl` or `Rust/RoamRunDevice` changed). Pairing
    commands run by yourself, in a terminal of your own. On a Linux machine on the device's Wi‑Fi:
    `roamrunctl pair control --to <device> --as phone` → the device lists the machine, the code →
    "Paired … and it connects"; `roamrunctl look phone` → a picture of the screen; Ctrl-C while it
    waits, and the window closed while it waits → nothing left announced. On a Linux machine
    elsewhere on the tailnet, under another name each time (`--as`): `pair control --with <near
    machine>`, introduced once by roamrunctl and once by a Mac's `roamrun pair introduce --host`
    (the device saved in RoamRun there); `pair control --with <the device>` with the Introducer
    app → paired each time (each pairing takes the place of the one before on the device: the
    name of the last is the one used below); a wrong code → nothing kept. Then there: `install` and `launch`
    of an app built for the device; `roamrunctl mcp` under an agent: look, tap, swipe, pinch, type, paste,
    press, elements, with music playing on the device → it goes on sounding, and no screen-sharing
    session is listed. `--passphrase` once: `look` asks for it; `mcp` takes it from
    `ROAMRUNCTL_PASSPHRASE_FILE`. The key elsewhere: two devices paired on one machine, `roamrunctl
    sign <both> --for <using machine>` → on the using machine, `roamrunctl devices` lists both as
    not used yet; a look of the first says it is held to from now on. `devices remove <the
    second>` on the key's machine → the using machine lists it no more. `devices remove <the
    first>` there → the using machine still lists it, and its look says the key's machine signs
    for it no more; paired again under the same name, `sign` still running → the same, and
    `sign` says to run it again; `sign <the first>` run again → the look works. Ctrl-C in `sign` → the next
    look is refused, an `mcp` that had the device open still looks. With a tagged
    machine as `--for`: `sign` says to set `ROAMRUNCTL_SIGNER` there, and nothing is listed
    there until it is; a mistyped name there is said. On Windows: `pair control --with`, introduced by a Mac; `look`;
    `sign` for a Linux machine. `roamrunctl pair introduce --mac x --to y` → says `--host`.

30b. roamrunctl's MCP over HTTP (when `Rust/roamrunctl`'s `mcp.rs`, `http.rs`, `device.rs`,
    `secret.rs` or `tailscale.rs` changed). On Linux and on a Mac — and on Windows, if one is at
    hand — with a device paired there (30a's will do), the roamrunctl the pull request's CI built,
    and a token (`openssl rand -hex 32 > t && chmod 600 t`). Calls by hand go through the skill's
    `rr` and `said` (skills/roamrunctl/SKILL.md, Over HTTP).
    As it starts, each of these ends it with a sentence before anything listens: `--allow` left
    out, or naming a machine (`--allow laptop`); no device; a device not saved here; a token file
    others can read (`chmod 644 t`; not checked on Windows) or a token shorter than 32
    characters; a port already taken (by another `mcp --http` on it). Started, it prints
    `http://<its Tailscale IPv4>:<port>/mcp` and listens on that address only (`ss -ltn` on
    Linux, `lsof -nP -iTCP:<port> -sTCP:LISTEN` on a Mac, `netstat -an | findstr <port>` on
    Windows).
    `scripts/mcp-http-check.py http://<address>:<port> --token-file t --look <device>` → "all
    checks passed", its `devices` line listing only the devices named: from this machine itself,
    from a tagged machine let in by `--allow tag:<its tag>`, and from an untagged one let in by
    `--allow <its user's login>`. Refused, each with nothing done: an `Origin` header → 403; a
    `Host` other than its address or Tailscale names → 400; no token or a wrong one → 401; a machine not
    in `--allow`, and a tagged machine with only its owner's login in `--allow` → 403 (sent with
    no `Origin`, the right `Host` and the token: those are refused first). Started without
    `--token-file`: from this machine → 403, the log saying `this machine itself, without the
    token`.
    On a Mac, a look → the device lists screen sharing, gone about 5 s later; with
    `ROAMRUNCTL_LOOK=screenshot` → a look is the PNG, and no screen sharing is listed; the device
    held sideways, a tap by a look's pixels → lands where it was aimed.
    Looks, through `rr`: look → a tap on a text field by that look → a type by it: typed. A tap by
    an older look, and a type more than a minute after its look → refused with "look again"; a
    tap after that type → "look first"; nothing done. Two callers: A looks, B looks, A taps by its
    look → refused.
    Calls taken back, each a look queued behind a `type` that runs 5–15 s (time one first): its
    `rr` stopped (Ctrl-C) before its turn → not made, and the log says `not begun`. With the
    `Mcp-Session-Id` an `initialize` answered with (`curl -i`; added to `rr` as `-H`) sent with
    the look and with `notifications/cancelled` for its id — the cancel sent after the look, and
    once before it → not made, no answer (`said` says HTTP 000), `not begun`; the cancel sent with
    another session id → made. Queued behind more than 20 s → answered "not begun: another call
    held the device for more than 20 s", not made.
    The log (standard error): one line a request — the time, the caller's address and who
    Tailscale says it is, the method and tool, the outcome, the seconds; one refused by `--allow`
    says why (`…, not allowed`), one refused before it (`Origin`, `Host`, the token) shows `-`.
    `grep` (`findstr` on Windows) of it for the token and for the text typed → nothing. Ctrl-C →
    it ends, the port is free (as above) and no roamrunctl is left (`pgrep roamrunctl`;
    `Get-Process roamrunctl` on Windows).
    Install (also when the device library's install or its `.ipa` check changed): started again
    with `--allow-install` added, `curl -T <an .ipa signed for the device> -H "Authorization:
    Bearer $(cat t)" http://<address>:<port>/upload` → its `sha256` is the file's (`sha256sum`;
    `shasum -a 256` on a Mac, `Get-FileHash` on Windows); `install` with that `upload` and
    `sha256` → answered at once; `install_status` until it says installed. Ctrl-C → no
    `roamrunctl-uploads-*` left in the temporary folder (`ls "${TMPDIR:-/tmp}"`; `dir %TEMP%` on
    Windows).
    An app in front: with the device on its wireless charger and the app just launched in front,
    `roamrunctl install` of it again → installed in seconds, not waiting.
    Last, as it takes the place of that pairing on the device: the device paired once more, under
    another name and with `--passphrase` (as in 30a). Both names given → refused as one device
    (after its passphrase). The new name alone: its passphrase asked for once as it starts
    (or taken from the environment), before anything listens; a wrong one ends it there. Started:
    a look; the device's Wi‑Fi off until a look fails; back on, a look → the screen, with nothing
    asked.

30c. RoamRun's MCP over HTTP (when `Control/MCPHTTP.swift`, `Control/MCPUploads.swift` or
    `Control/DeviceMCP.swift` changed). On
    the Mac, with the app running and a device switched on in it, and a token as in 30b:
    `roamrun mcp --http <port> --allow tag:<a tagged machine's tag> --token-file t`. As it starts,
    `--allow` left out or naming a machine, a token file others can read, and a port already taken
    each end it with a sentence before anything listens; started, it listens on the Mac's
    Tailscale IPv4 address only (`lsof -nP -iTCP:<port> -sTCP:LISTEN`).
    `scripts/mcp-http-check.py http://<address>:<port> --token-file t --look <device>` → "all
    checks passed": from the tagged machine, and from the Mac itself. From a machine not in
    `--allow`, sending the token → 403. Through `rr`: look → tap by it → look shows what the tap did. A look queued
    behind a `type` that runs 5–15 s, its `rr` stopped before its turn → not made, the log saying
    `not begun`. Switched off in the app meanwhile → the next call is refused. Ctrl-C → the port
    is free. Started again with `--allow-install`: `curl -T <an .ipa signed for the device> -H
    "Authorization: Bearer $(cat t)" http://<address>:<port>/upload` → its `sha256` is the file's;
    `install` by it → answered at once; `install_status` until installed; `launch` → the app in
    front. The device then made unreachable (airplane mode) within a minute of the last call, and
    another upload's `install` → refused, not "installing", and an `install` of that upload again,
    the device back, works. Ctrl-C → no `upload-*` or `install-*` left in `~/Library/Application Support/RoamRun/control/`.

31. An Apple Vision Pro and a far Mac (when `pair xcode --with`, `pair introduce`, the stand-in,
    the wire, Xcode or visionOS changed). The far Mac's entry removed on the device first
    (Settings › General › Remote Devices), that screen left open, the device saved in RoamRun
    on a Mac on its Wi‑Fi. On the far Mac: `roamrun pair xcode --with <that Mac>`. On that Mac:
    `roamrun pair introduce --host <the far Mac> --to <device>` → it says the device waits to be
    picked; the far Mac says whose device it is, and only then that it is announced. In Device
    Hub on the far Mac: + › Pair Nearby Device › Apple Vision Pro lists it; picked, the device
    shows a code; typed in Device Hub → paired, and the far Mac's command ends by itself: it says
    nothing is announced or listening (`lsof -nP -iTCP -sTCP:LISTEN | grep RoamRun`,
    `pgrep -fl "dns-sd -i"`, `pgrep -fl "log stream"`) and saves the device; the other Mac says so too. `roamrun up
    <device>` on the far Mac → Ready, `devicectl … process launch`. Once with Remote Devices
    closed: for a device RoamRun's app shows as an Apple Vision Pro, `pair introduce` says it
    isn't waiting, exit 1; for one saved without its kind (no `deviceType` for it in
    `~/Library/Application Support/RoamRun/profiles.json`: `devices --json` doesn't show it) it
    waits as for an iPhone and says what to do if it is one. Once with Ctrl-C
    on the far Mac before it connected: it says nothing was saved. Once with the far Mac running
    `pair control --with`: the other Mac says that Mac doesn't stand in as it runs.

## USB through another Mac

32. This build on two Macs; the device, its own Wi‑Fi off, plugged into the second. There:
    `roamrun share <udid> --allow <the Xcode Mac>`. On the Xcode Mac: `roamrun down <name>`, then
    `roamrun up <name> --via <the second Mac> -d` → Ready, and `roamrun status <name>` says USB; item 4.
    The cable out and in → Ready by itself. Tailscale off and on again on the second Mac → the same.
    **Stop Sharing** in the second Mac's app stops that share; then share from its USB Sharing window → Ready
    by itself, and with Tailscale off there the window says **Not reachable over Tailscale**, not a green **Sharing**.

## Debug logs worth a look after an iOS or Xcode update

- What a bridge did and when (kept by the system, no `--level debug`): `log show` with
  `category == "status"`, as in item 18.
- Home/away decisions: `log stream --level debug --predicate 'subsystem == "io.github.mh-mobile.roamrun" AND category == "home"'`
- Tunnel lookahead hits and port jumps: same with `category == "tunnel"` — misses
  or large jumps mean the relay window (+16 / −32) needs retuning.
