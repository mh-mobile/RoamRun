# The `roamrun` command

<p align="center">English | <a href="cli.ja.md">日本語</a></p>

What the `roamrun` commands for the bridge and Xcode do, in detail. Device control's commands are in
[device-control.md](device-control.md). The [README](../README.md#commands) has the ones used most.

The app's binary is also the `roamrun` command, for use over SSH or in scripts.

```sh
roamrun devices               # saved devices (name, UDID, id) and their status
roamrun up <name>             # start a bridge and show its progress; it runs until Ctrl-C
roamrun up <name> -d          # start it in the background; it survives closing the terminal
roamrun status <name>         # exits 0 when Xcode can use the device
roamrun down <name>           # stop a bridge, whether the app or another terminal started it
roamrun share <udid> --allow <Mac>         # on the Mac with the cable: share a USB device with one Mac
roamrun up <name> --via <Mac>              # bridge through that Mac's USB share
roamrun doctor                # check Mac → Tailscale → device step by step, and say how to fix
roamrun run <name> [--scheme S] [--logs]   # in a project folder: build, install, launch
roamrun install <name> <App.ipa|App.app>   # install a build signed for the device
roamrun logs <name> <bundle-id>            # relaunch the app and stream its print / os_log output
roamrun screenshot <name> [file.png]       # save the device's screen as PNG and print the path
roamrun ota [<name>] <App.ipa> [--replace] # publish a build for a device to install by itself
roamrun version --check                    # is a newer release out? (asks GitHub)
```

`<name>` is the name you gave the device in RoamRun. It is
case-insensitive and unique; `roamrun devices` lists the names, and the pencil on the device's page
renames it. The name in the device's Settings app is a separate one. When no saved device has that name, the device's Tailscale name (`iphone-15-pro`, as `roamrunctl` takes it, not the whole `iphone-15-pro.tail1234.ts.net`) works too, and so does its id or its first eight or more characters. A device is added in the app, or from the command line with
`roamrun devices add <line>` (a line that another Mac made), `roamrun key import <file>`,
`roamrun pair xcode --with <Tailscale name>` or `roamrun pair control --with <Tailscale name>`. They are described under
[Device control](device-control.md) and [Pairing a far Mac](far-mac.md).

What each command does, more exactly:

- `up -d` waits up to 60 seconds for Ready (or On this Wi‑Fi) and exits 1 if neither came. The
  bridge keeps trying in the background unless it met an error that retrying cannot fix. Its log
  is in `~/Library/Logs/RoamRun/`.
- `share <udid> --allow <Mac>` runs on the Mac the device is plugged into, until Ctrl-C.
  `<udid>` is the device's UDID, and `<Mac>` the Tailscale name or IPv4 address of the one Mac that
  may use it. It listens on TCP port 42177 of this Mac's Tailscale IPv4 address and takes
  connections from that Mac only (by its address and, through `tailscale whois`, by which machine
  has it), for that device only, and only to the device's RemotePairing port and its tunnels; it
  prints the connections it refuses for where they come from, or for a port of 49152 or above. Asked by that Mac, it also says which device it shares (its
  UDID) and its RemotePairing port. If Tailscale restarts, it binds its port again every 5
  seconds. It looks for the device every 5 seconds:
  while a look doesn't find it, nothing new is taken, and the connections it carries end when the
  device is back at another address or wasn't found three times in a row. It exits 1 when the
  device or the Mac isn't found, or this Mac already shares a device, from Terminal or the app. Run without
  arguments, it lists the devices on USB with their UDIDs, and exits 2. While it runs, the app on
  that Mac shows it and can stop it.
  [usb.md](usb.md) says what it lets through.
- `up <name> --via <Mac>` bridges through that share instead of the device's own VPN.
  `<Mac>` is the Tailscale name or IPv4 address of the Mac running `share`; a name is looked up on
  Tailscale, and `up` exits 1 when no Mac has it. Here and in `--allow`, a short name is one of this
  tailnet's. A saved device without a UDID
  takes the shared device's, kept once this Mac's pairing names the same device; no tunnel is
  relayed before that. When the pairing names another one twice, between 20 seconds and 5 minutes
  apart, the USB Mac shares another device than the saved one: `up` says so and exits 1, and no
  UDID is saved. With `-d` the 60-second wait can end first, with 1 as well; the background bridge
  then stops with that error in its log. A device saved with its UDID is only ever asked for by
  that UDID: a share of another device refuses it, and `up` keeps retrying. It also
  exits 1 when a bridge already runs through another route: `roamrun down <name>`
  first. Without `--via`, `up` uses the connection saved in the app. `status --json` then says
  `"network": "usb"` and names that Mac in `usbVia`; `vpnAddress` stays the device's own.
  Device control's commands (`look`, `tap`, `type` and the others) don't go through the share: they
  reach the device over its own VPN as before.
- `status` without a name lists every saved device and exits 0 if any one is ready, so name the
  device when a script needs the answer for that one. `--wait N` waits up to N seconds; it can
  return a few seconds late, because each round asks `devicectl` once.
- `doctor` takes a name too. Without one it checks the devices that have a bridge running, or all
  of them if none has. On a Mac without Xcode, a device paired for device control whose bridge is off is
  judged by device control alone: the bridge being off is no fault there, and device control that
  isn't connected is.
- `run` builds the Xcode project in the current folder with `-allowProvisioningUpdates`, so like
  Xcode it may create provisioning profiles. `--scheme` is needed only when there are several;
  `--workspace`, `--project` and `--configuration` (default `Debug`) are also taken. A scheme that
  builds more than one app runs the one whose target has the scheme's name; without one such target
  (none, or one in each of several projects), `run` stops after the build and says why (exit 1).
- `run` and `logs` take launch options: `--arg A` (repeatable), `--env NAME=value` (repeatable)
  and `--url myapp://settings`. `logs` relaunches the app, because `devicectl` cannot attach a
  console to one that is already running.
- `install` checks the signing first. It takes a build exported for Debugging or Release Testing
  (Ad Hoc), whose provisioning profile names the device, or for Enterprise (any device that trusts
  the certificate). It refuses a build made for App Store Connect. It reaches only devices paired with this Mac; for others, use
  `roamrun ota` or TestFlight.
- `screenshot` writes `./<name>-<date and time>.png` when no file is given. It was run with
  Xcode 26.3 and later; earlier versions were not tried.
- `version --check` asks GitHub for the newest release. When it is newer than this RoamRun, it
  prints that version, `brew upgrade --cask roamrun` and the release page. It exits 0 when GitHub
  named its newest release (newer or not), and 1 when the check failed: no answer, an answer other
  than a release (a rate limit's 403, a redirect, which isn't followed), or a tag that isn't a version. Plain `version` and `--version` send nothing.
  What the check sends is in [SECURITY.md](../SECURITY.md#what-it-touches-on-the-mac).
- `--json` is taken by `devices`, `status` and `doctor`; `-v` by `up`. In `devices --json`, `ready`
  says only that the bridge is Ready or the device is on this Wi‑Fi; `status` also asks CoreDevice. A command rejects an option
  it does not take, with exit code 2. `roamrun --help` lists everything.

The app and the CLI never bridge the same device at once. Whichever starts second refuses, with
one exception: a bridge that is standing aside or has an error can be taken over, by the app's
Start button or by `roamrun up` (not by the app's automatic retries). A second `roamrun up` beside
a first one does not start: it exits 0 when the first has the device ready or standing aside, and
1 while the first is still starting or has an error. One that would go over USB beside a first one on
another route exits 1 in each of these, and names both routes. **Manage in RoamRun** and **Save
Connection**, on the device's page in the app, are another matter: they stop a Terminal bridge first,
whatever its state, and then start the app's.

The CLI uses the app's settings. Where you cannot reach the app's Settings window, such as over
SSH, change them with `defaults`:

```bash
defaults write io.github.mh-mobile.roamrun keepDebuggingOnCellular -bool true    # false to turn it off again
```

## Other tools over the bridge

While the bridge is Ready, Xcode's command-line tools reach the device as if it were on this
Wi-Fi. These were run that way:

```sh
xcrun devicectl device capture screenshot --device <udid> --destination shot.png   # what `roamrun screenshot` runs
xcrun devicectl device process launch --device <udid> <bundle-id>
xcodebuild test -destination id=<udid> …                                           # UI tests (XCUITest) on the device
xcrun devicectl device info files --device <udid> --domain-type appDataContainer --domain-identifier <bundle-id>
xcrun devicectl device copy from --device <udid> --domain-type appDataContainer --domain-identifier <bundle-id> --source <path> --destination <local path>
xcrun devicectl device pasteboard copy --file image.png --type public.png --device <udid>
xcrun devicectl device info files --device <udid> --domain-type systemCrashLogs     # crash logs (.ips)
```

`roamrun status <name>` shows the UDID. Tools built on XCUITest work too, more slowly than on the
same Wi-Fi. Two were tried over tethering: WebDriverAgent took about 2 seconds a tap;
agent-device took 25–35 seconds an action and missed taps in a windowed iPad app.

## Using it from an AI agent

Claude Code, Codex, Cursor and other agents can build, install and debug through RoamRun. A skill
teaches them how:

```sh
roamrun init --print                          # read the skill first: prints it, adds nothing
roamrun init                                  # add the skill to every agent found in ~ (.claude, .codex, .cursor, .gemini, .copilot, .devin)
roamrun init --client claude                  # or only to the ones you name (repeat --client)
roamrun init --output-dir .claude/skills      # or in a folder you name: .claude/skills/roamrun/SKILL.md
```

The skill is one text file: how to use RoamRun, what to watch for, and the commands to run. Whether
your agent may run them is decided by the agent's own permission settings. `init` writes that file and runs nothing.
`roamrun init --uninstall` removes it from the agents' folders in `~`.

`--output-dir` is for a project's skills folder, or for an agent that isn't on the list. A relative
path is from the current directory, and it is given once. `roamrun init --output-dir <dir> --uninstall`
removes the skill from that folder.

`init` installs the skill that ships with your RoamRun, so the two match. After updating RoamRun,
run `roamrun init` again; `roamrun status` and `roamrun doctor` say so when a skill in
`~/.<client>/skills/roamrun` is from another version. They don't look in other folders: for a skill
put there with `--output-dir`, run the same command again. If another tool manages your skills, pin it to your RoamRun's release, for
example `gh skill install mh-mobile/RoamRun roamrun --pin "v$(roamrun --version | cut -d" " -f2)"`.

The skill covers connecting the device (`roamrun up <name> -d`, then `roamrun status <name> --wait 60 --json`
for the UDID), screenshots, and what only a person can do, such as unlocking the device. It also
covers seeing and operating the device, over-the-air installs and pairing a far Mac. Exit codes
are 0 for ready, 1 for not ready or failed, and 2 for a usage error.
