# USB through another Mac

Xcode on one Mac can use a device plugged into another Mac by USB. The Mac with the cable shares
the device over Tailscale with `roamrun share <device-udid> --allow <xcode-mac>`; the Xcode Mac
bridges through it with `roamrun up <name> --via <usb-mac>`. Traffic follows
`Xcode Mac → Tailscale → USB Mac → USB → device`, and the bridge doesn't use the device's own VPN.

## What you need

- Both Macs on the same tailnet, each running the same RoamRun build.
- The Xcode Mac already paired with the device, and the device saved in RoamRun there. The share
  pairs nothing: it carries the Xcode Mac's own pairing. A device saved without its UDID gets it
  from the share; RoamRun keeps it once the Xcode Mac's pairing names the same device.
- On a tailnet with restrictive access rules (ACLs or grants), TCP port 42177 allowed from the
  Xcode Mac to the Mac with the cable.

## Start

On the Mac with the cable, leave this running (Ctrl-C stops it):

```sh
roamrun share <device-udid> --allow <xcode-mac>
```

On the Xcode Mac:

```sh
roamrun down iPhone                     # if a bridge already runs
roamrun up iPhone --via <usb-mac> -d
roamrun status iPhone --wait 60
```

`<xcode-mac>` and `<usb-mac>` are each Mac's Tailscale name or Tailscale IPv4 address. Keep the
device connected and unlocked. `status` reports `USB`, and `status --json` names the USB Mac in
`usbVia`; `doctor` checks the USB route. Stop the bridge with `roamrun down iPhone`.

[Device control](device-control.md) (`look`, `tap`, `type` and the others) doesn't go through the
share: it still reaches the device over the device's own VPN.

## What the share lets through

- It listens on TCP port 42177 of the Mac's Tailscale IPv4 address, and nowhere else.
- Each connection must come from the allowed Mac's address, and Tailscale (`tailscale whois`) must
  say that address belongs to that Mac. When Tailscale can't say, the connection is refused.
- That Mac reaches the device on two kinds of port alone:
  - the RemotePairing port the device advertises over USB, which the share looks up with Bonjour
    on the USB interface;
  - other ports of 49152 and above (the device's tunnels), while a pairing session through the
    share is open or closed less than two minutes ago.
- Lockdown (62078), RemoteServiceDiscovery (58783) and ports below 49152 are always refused.
- Asked, the share tells the allowed Mac which device it shares (its UDID) and its RemotePairing
  port.
- `share` prints each refusal. The share logs it too, with each change of the device's RemotePairing
  port, under the category `usb`:
  `log stream --level debug --predicate 'subsystem == "io.github.mh-mobile.roamrun" AND category == "usb"'`.
- Bytes go through unchanged: pairing and the tunnel's encryption are between the Xcode Mac and
  the device. [SECURITY.md](../SECURITY.md) has the rest.

## When something changes

- **The cable comes out.** A check every 5 seconds looks for the device. While it isn't found,
  nothing new is let through. The sessions it carries end when the device is back at another
  address, or wasn't found three times in a row. A debug session ends with the cable.
- **Tailscale restarts.** The share binds its port again every 5 seconds until it can.
- **The device restarts.** The device may advertise RemotePairing on another port. The share
  looks for it every 30 seconds, and the bridge takes it from the share when it next looks for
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

Not yet on this build: the checks on real devices are still to be run.
