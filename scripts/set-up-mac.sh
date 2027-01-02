#!/bin/sh
# Sets a Mac up to see and operate a device through RoamRun: Tailscale, RoamRun, the agent
# skill, and a pairing made on another Mac. docs/another-mac.md is this, step by step.
#
#   TS_AUTHKEY=tskey-auth-… sh set-up-mac.sh [pairing.json]
#
# Each step is skipped where it is already done, so it can be run again. It asks for an
# administrator's password once, to start Homebrew's Tailscale (the Tailscale app's needs none).
# TS_AUTHKEY is needed only while this Mac
# isn't on the tailnet; `file:/path` is taken too, which keeps the key out of the process list.
set -eu

say() { printf '\n== %s\n' "$*"; }
die() { printf 'set-up-mac: %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die "RoamRun runs on macOS"
[ "$(uname -m)" = arm64 ] || die "RoamRun needs a Mac with Apple silicon"
command -v brew >/dev/null || die "Homebrew isn't installed: see https://brew.sh, then run this again"
pairing=${1-}
[ -z "$pairing" ] || [ -f "$pairing" ] || die "no such file: $pairing"

say "Tailscale"
# The App Store's or the standalone app's own CLI first, as RoamRun looks for it: Homebrew's
# beside that app would be a second Tailscale.
app=/Applications/Tailscale.app/Contents/MacOS/Tailscale
# The app's binary is its CLI only when told so (Tailscale's own advice for scripts).
export TAILSCALE_BE_CLI=1
if [ -x "$app" ]; then ts=$app; else ts=$(command -v tailscale || true); fi
[ -n "$ts" ] || { brew install tailscale; ts=$(command -v tailscale); }
if ! "$ts" status >/dev/null 2>&1; then
    [ -n "${TS_AUTHKEY-}" ] || die "this Mac isn't on your tailnet: set TS_AUTHKEY (an auth key from the Tailscale admin console › Settings › Keys) and run this again"
    # The App Store's and the standalone Tailscale run their own service; Homebrew's needs starting.
    # The app's CLI joins as the user running it: run by root it didn't reach the app (tailscale#3063).
    # Else it is taken as the app's (its launcher, for an app outside /Applications).
    if [ "$ts" != "$app" ] && brew list --formula tailscale >/dev/null 2>&1; then
        sudo brew services start tailscale
        sudo "$ts" up --auth-key="$TS_AUTHKEY"
    else "$ts" up --auth-key="$TS_AUTHKEY"
    fi
fi
"$ts" status | head -3

say "RoamRun"
# One that came from the dmg is used as it is: Homebrew wouldn't install over it.
[ -d /Applications/RoamRun.app ] || brew list --cask roamrun >/dev/null 2>&1 || brew install --cask mh-mobile/tap/roamrun
# The app's binary is the command too, where the command isn't linked.
command -v roamrun >/dev/null || {
    echo "(the roamrun command isn't linked here: RoamRun's Settings link it; until then it is /Applications/RoamRun.app/Contents/MacOS/RoamRun)"
    roamrun() { /Applications/RoamRun.app/Contents/MacOS/RoamRun "$@"; }
}
roamrun --version
# The app holds the connection to the device: it has to run, in a session at this Mac's screen.
open -g -a RoamRun || die "RoamRun didn't open: is somebody logged in at this Mac's screen?"

say "The agent skill"
roamrun init || echo "(no agent's folder found in ~: roamrun init --client <name> installs it for one)"

if [ -n "$pairing" ]; then
    say "The pairing"
    # Once the app is there to take it. Not tried twice: an import that failed part-way says
    # what it left, and a second one isn't the answer to it.
    n=0
    until pgrep -f "RoamRun.app/Contents/MacOS/RoamRun$" >/dev/null; do
        n=$((n + 1))
        [ "$n" -lt 15 ] || die "RoamRun isn't running"
        sleep 1
    done
    sleep 3
    roamrun key import "$pairing"
fi

say "As it stands"
roamrun status || true
