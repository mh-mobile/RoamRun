# USB through another Mac

Xcode on one Mac can use a device plugged into another Mac by USB. The Mac with the cable shares
the device over Tailscale with `roamrun share <device-udid> --allow <xcode-mac>`; the Xcode Mac
bridges through it with `roamrun up <name> --via <usb-mac>`. Traffic follows
`Xcode Mac → Tailscale → USB Mac → USB → device`, and the bridge doesn't use the device's own VPN.

## What you need

- Both Macs on the same tailnet, each running the same RoamRun build.
- The Xcode Mac already paired with the device, and the device saved in RoamRun there. The share
  pairs nothing: it carries the Xcode Mac's own pairing. If the two aren't paired yet,
  [pair them once](../README.md#2-pair-the-device-with-this-mac-once) with the device plugged into the
  Xcode Mac, or see [far-mac.md](far-mac.md). A device saved without its UDID gets it
  from the share; RoamRun keeps it once the Xcode Mac's pairing names the same device.
- On the Mac with the cable, RoamRun allowed in System Settings › Privacy & Security › Local Network;
  for `roamrun share`, your terminal app too.
- On a tailnet with restrictive access rules (ACLs or grants), TCP port 42177 allowed from the
  Xcode Mac to the Mac with the cable.

## Start

On the Mac with the cable, open **USB Sharing** from RoamRun's toolbar or menu bar, choose the
device and the Xcode Mac, then **Start Sharing**. Closing the window keeps sharing; **Stop Sharing**
or quitting the app ends it. Or leave this running in Terminal (Ctrl-C stops it):

```sh
roamrun share <device-udid> --allow <xcode-mac>
```

On the Xcode Mac, in the app: [save the route](#saving-the-route). Or in Terminal, where `iPhone` is
the device's name in RoamRun:

```sh
roamrun down iPhone                     # if a bridge already runs
roamrun up iPhone --via <usb-mac> -d
roamrun status iPhone --wait 60
```

`<device-udid>` is in the UDID column of `roamrun devices` on the Xcode Mac. If that shows `-`, run
`roamrun share` alone on the Mac with the cable: it lists the devices plugged in, with their UDIDs
(and exits 2).
`<xcode-mac>` and `<usb-mac>` are each Mac's Tailscale name or Tailscale IPv4 address. Keep the
device connected and unlocked. `status` reports `USB`, and `status --json` names the USB Mac in
`usbVia`; `doctor` checks the USB route. Stop the bridge with `roamrun down iPhone`.

### Saving the route

In the app on the Xcode Mac, select the device, then **Connection → Change… → USB on another Mac**,
choose the Mac with the cable, then **Save Connection**. If the bridge is off, press **Start Bridge**.
The app's bridge and plain `roamrun up` then use that route.
`--via` overrides it for one CLI bridge and saves nothing: the Connection card keeps naming the saved
route, with a line such as `This run: USB on <usb-mac> (Terminal)` below it. The device's own address
stays saved: **Direct to device** goes back to it. Saving moves a running bridge to the new route; one
run by `roamrun up` is stopped, and the app takes over.

**Manage in RoamRun**, on the device's page while a Terminal bridge runs, stops that bridge and starts
the app's. When the Terminal bridge runs through the saved route, it does so at once. When it runs
through another, it asks which connection to keep: **Keep …** saves the Terminal bridge's route and
starts the app's bridge on it, **Use …** starts it on the saved one, and **Cancel** changes nothing.
If the Terminal bridge has ended before you answer, the app's starts all the same. If a bridge on a
route other than the one asked about has taken its place, nothing is changed, and the page says so.

**Find RemotePairing Port** scans the device's own address, so it is off while a USB route is saved.

[Device control](device-control.md) (`look`, `tap`, `type` and the others) doesn't go through the
share: it still reaches the device over the device's own VPN.

### On the Mac with the cable

While a device is shared, the app there says so and with which Mac: in the USB Sharing window, the
menu bar, the sidebar (also for a device not saved there) and the device's page. That goes for a
share started in Terminal too, and **Stop Sharing** stops either. It also says when the cable is out, this Mac isn't
listening on its Tailscale address, the device's RemotePairing port isn't found, or macOS blocks the
local network (in the sidebar, in place of the Mac's name); the window and the device's page add what
to do. `roamrun share` leaves a record for this, `usb-share.json` in
`~/Library/Application Support/RoamRun`, and removes it as it ends. One left behind by a share that was
killed isn't shown.

## What the share lets through

- It listens on TCP port 42177 of the Mac's Tailscale IPv4 address, and nowhere else. One Mac shares
  one device at a time: a second `share` there exits 1.
- Each connection must come from the allowed Mac's address, and Tailscale (`tailscale whois`) must
  say that address belongs to that Mac. When Tailscale can't say, the connection is refused.
- That Mac reaches the device on two kinds of port alone:
  - the RemotePairing port the device advertises over USB, which the share looks up with Bonjour
    on the USB interface;
  - other ports of 49152 and above (the device's tunnels), while a pairing session through the
    share is open or closed less than 30 seconds ago.
- Lockdown (62078), RemoteServiceDiscovery (58783) and ports below 49152 are always refused.
- Asked, the share tells the allowed Mac which device it shares (its UDID) and its RemotePairing
  port.
- `share` prints each connection it refuses for where it comes from, or for a port of 49152 or above;
  one that asks for a lower port or another device, or comes while the device isn't there, is only
  closed. It also says when it doesn't find the device's RemotePairing port, and when it has: nothing
  reaches the device before it is first found. The share logs these too, with each change of that port,
  under the category `usb`:
  `log stream --level debug --predicate 'subsystem == "io.github.mh-mobile.roamrun" AND category == "usb"'`.
- Bytes go through unchanged: pairing and the tunnel's encryption are between the Xcode Mac and
  the device. [SECURITY.md](../SECURITY.md) has the rest.

## When something changes

- **The cable comes out.** A check every 5 seconds looks for the device. While it isn't found,
  nothing new is let through. The sessions it carries end when the device is back at another
  address, or wasn't found three times in a row. A debug session ends with the cable.
- **Tailscale restarts.** The share binds its port again every 5 seconds until it can.
  If the Tailscale address of the Mac with the cable changed, stop the share and start it again. Then,
  on the Xcode Mac, choose that Mac again under **Connection → Change…** and save, or run
  `roamrun down iPhone` and `up --via` again.
- **The device restarts.** The device may advertise RemotePairing on another port. The share
  looks for it every 30 seconds, and every 5 while it isn't found; the bridge takes it from the share when it next looks for
  the device.
- **The share stops or the cable stays out.** The bridge keeps waiting, and comes back when the
  device answers through the share again.
- **Another device is shared.** A device saved with its UDID is only ever asked for by that UDID,
  and the share refuses it. A bridge still learning its UDID that is shown another device twice,
  20 seconds to 5 minutes apart, stops with an error and saves no UDID: share the right device,
  then start the bridge again.

A bridge through the share doesn't stand aside while the device is on the Xcode Mac's Wi-Fi, as a
direct bridge does.

## What was run

On December 13, 2026, with the Xcode Mac and the Mac with the cable on macOS 27.2.1, the iPhone on
iOS 27.2.1, the iPad on iPadOS 27.0.1, and the device's Wi-Fi off:

| | iPhone Air | iPad Air (M4) |
|---|---|---|
| `roamrun up --via <Mac's name> -d` to Ready | 5 s | 17 s |
| An app launched with `devicectl` | yes | yes |
| lldb attached, a breakpoint hit | yes | yes |
| Asked for ports 62078 and 58783 | refused | refused |
| Asked for another device's UDID | — | refused |
| Unplugged, restarted, plugged in again | Ready by itself | — |

- lldb itself crashed in some of the runs, on both devices, as the app stopped. The bridge was still
  ready each time, and the other runs hit the breakpoint.
- The iPhone advertised the same RemotePairing port after its restart: one that came back on another
  port wasn't seen.

On the iPhone Air, with an earlier build that let tunnels through for two minutes after the pairing
session closed, not 30 seconds:

- Left alone for 10 minutes, the bridge stayed ready, and a breakpoint hit afterwards. The pairing
  session came back about every 39 seconds, and each tunnel began while one was open.
- Unplugged and plugged in again, and with the share stopped and started again, the bridge was ready
  again by itself.
- A tunnel port asked for with no pairing session open, and connections from a Mac that wasn't the
  allowed one, were refused.
- With the iPhone on the Xcode Mac's Wi-Fi, macOS used it there directly. `devicectl` listed it
  once, the bridge stayed at "Waiting for device", and `up -d` ended with exit status 1.
- When its Wi-Fi was then turned off, the bridge stayed at "Connecting…" for at least 35 seconds, until
  it was started again. In another run it stayed there for 43 seconds and then went to Ready by itself.

On the iPad Air, with the route saved as USB: plain `roamrun up` and the app's bridge were each Ready,
and through the app's a breakpoint hit. **Direct to device** was saved from the Connection sheet; a
connection on it wasn't tried, as the iPad's Wi-Fi was off.

On the Mac with the cable, with no device saved there, a `roamrun share` of the iPad was stopped from
the app, and the iPad shared again from the USB Sharing window. The bridge on the Xcode Mac was Ready
again by itself after 19 seconds, and a breakpoint hit through the app's share. With the app sharing:

- Tailscale was off for 20 seconds on the Mac with the cable. The share went on by itself, the bridge
  stayed ready, and a breakpoint hit afterwards.
- The Mac with the cable moved to a phone's cellular hotspot, the Xcode Mac staying on its own network.
  The bridge was ready, a new one was Ready in 5 seconds, and a breakpoint hit. lldb took about 17
  seconds to attach.
- The Mac moved back, and the iPad was unplugged, restarted and plugged in again: the bridge was Ready by
  itself, and a breakpoint hit. The iPad kept its RemotePairing port too.

**Manage in RoamRun**, with the iPad's bridge running in Terminal: through the saved route it moved at
once. With **Direct to device** saved and `--via` running it asked, and each answer did what it says;
after **Keep**, the app's bridge was Ready. A Terminal bridge that ends, or is replaced by one on another
route, before the answer: not run.

Not run: Tailscale restarted on the Xcode Mac, and a device that came back on another port. Nor, with a
device on USB, what the app and `share` say when a second share is started or something keeps the share
from working: the runs above are of builds before that.
