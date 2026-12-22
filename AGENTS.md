# Working on RoamRun

Guidance for agents changing this repository. (To *use* RoamRun from an agent,
see `skills/roamrun/SKILL.md` — installed with `roamrun init`.)

## Build & run

- `make app` builds `RoamRun.app` (menu bar app and `roamrun` CLI in one binary);
  `make run` also launches it. Don't call `swift build` directly — `make` pins
  Xcode's toolchain and stamps the real SDK version (needed for Liquid Glass).
  It builds device control's Rust library first (`Rust/RoamRunDevice`), with the
  Rust its `rust-toolchain.toml` names (rustup fetches it); `CARGO=` picks another.
  After changing `Cargo.lock`: `make licenses`, and commit the file it writes; and `make audit`
  (CI runs it too, and every Monday on `main`): an advisory against a crate it pins is either a reason
  to change the crate or, looked into, a line in `scripts/audit-crates.py` saying why not.
- `make format` runs SwiftFormat over the Swift sources: line breaks, indentation and spaces (the
  Makefile pins its version, `.swiftformat` lists its rules). Run it before a commit; CI doesn't check it.
- Device control keeps a key and a list (which devices are switched on) in the
  Keychain, which asks about a build signed ad hoc after every rebuild. `make app` signs with an Apple Development certificate
  when the keychain holds one (else ad hoc); `SIGN_ID=` picks another.
- `make install-cli` links `/usr/local/bin/roamrun` to the build in the repo
  folder (for development; the app's first screen / Settings link the copy that
  is running, e.g. `/Applications`). `make dmg` packages.
- `iOS/` is RoamRun Introducer, the app with which a device introduces a far Mac itself. It isn't
  part of `make app`: `cd iOS && xcodegen generate`, then Xcode (set a team). Its engine runs on a
  Mac under a test service type — the command is at the top of `iOS/Checks/relay-check.swift` — and
  it compiles the Mac's `Sources/RoamRun/Pairing/IntroductionLines.swift` (the line formats; keep it
  Foundation only). The code's short names are written on both sides: `codeURL` on the Mac,
  `Session.open` in the app — change both.
- `Rust/roamrunctl/` is `pair introduce` for a machine that has no RoamRun (its own crate and
  `Cargo.lock`; not part of `make app`): `cargo build --locked && cargo test` there (CI also runs
  `cargo clippy --locked --all-targets -- -D warnings`, in both crates), and
  `scripts/local-check.py` for the mechanics on this Mac. Its version is RoamRun's (its `build.rs`
  reads `Info.plist`). `make audit` covers its lock too, and `make licenses` writes its
  `THIRD-PARTY-LICENSES.txt`, which its archives carry: both after changing its `Cargo.lock`.
- `make page-check` runs `view`'s page (`Rust/roamrunctl/src/view.html`) in a headless Chromium against a made-up
  server and decoder (`scripts/page-check.cjs`; Node 20 or later, Playwright pinned in `scripts/page-check.sh`).
  CI runs it too. A change to the page's behaviour takes a check there.
- CI doesn't run for a change of Markdown files or `docs/` alone, except the READMEs,
  the docs that `DocumentTests` lists and the skills: `make test` checks their `roamrun …` commands, and
  the skills ship. A new document that gives `roamrun` commands to run goes in that list and in `ci.yml`'s `paths`.
- `make test` runs the unit tests (log parsing, port attribution, status-file
  ownership, names). They never touch the real status/profile files or start a
  real bridge — keep it that way (no `AppCoordinator` in tests). A bridge on a
  fully faked `BridgeEnv` is fine: it only opens relays on 127.0.0.1.
- Only one RoamRun app runs at a time (matched by bundle id): a dev build won't
  start while an installed copy is running — quit that one first.
- UI screenshots without screen-recording rights: build with `make app SNAPSHOT=1`
  (dev only — rebuild with plain `make app` afterwards), then
  `MB_SNAPSHOT=/tmp/x.png [MB_SNAPSHOT_SHEET=add|settings] [MB_APPEARANCE=dark] RoamRun.app/Contents/MacOS/RoamRun`
  (Liquid Glass surfaces and the main window's sidebar don't render in these; ask the
  user for a real screenshot.) Add `MB_FAKE_PROFILES=60` / `MB_FAKE_DEVICES=40` for many
  saved devices / devices on the network, some with long names — never saved to disk,
  and their bridges don't start. Also without `MB_SNAPSHOT`, to look at the live window
  (quit the installed RoamRun first: only one runs, so its bridges pause meanwhile).

## Verify on a real iPhone before calling a change done

The bridge only proves itself end to end. After touching the relay, bridge,
watcher or CLI, check with the iPhone unlocked and its screen on:

1. `roamrun status <name> --wait 60` → ready
2. `xcrun devicectl device process launch --device <udid> <bundle id>`
3. lldb attach + a breakpoint hit (`device select`, `device process attach`)
4. `roamrun up <name> -d` / `down` leave no `dns-sd -P` or `log stream` behind

If `doctor` says the iPhone is asleep, ask the user to unlock it — that's not a
code bug.

Home/away decisions (bridge vs. "On this Wi-Fi") are logged at debug level,
one line each with the signal that decided: `log stream --level debug
--predicate 'subsystem == "io.github.mh-mobile.roamrun" AND category == "home"'`. The rules
live in `HomeRule` (ProxyBridge.swift) and are unit-tested — change them there.

What a bridge did earlier — each change of status or network, with what the relays
showed — is kept in the system log, without UDIDs or addresses: `log show --last 6h
--predicate 'subsystem == "io.github.mh-mobile.roamrun" AND category == "status"'`.

Tunnel ports are the most Apple-dependent part: relays open for newest…newest+16
and are reaped outside newest−32…newest+16. Each discovered port is logged at
debug level with whether a lookahead relay was already there (hit/miss) and the
jump from the previous one: `log stream --level debug --predicate
'subsystem == "io.github.mh-mobile.roamrun" AND category == "tunnel"'`. Misses or large
jumps after an iOS update mean the window needs retuning.

What `type` sent (keys, spaces among them, how long it took — never the text) is logged at
debug level: `log stream --level debug --predicate 'subsystem == "io.github.mh-mobile.roamrun"
AND category == "input"'`. Text that arrives short with a line here was dropped by the device.

## Branches

`main` holds what is released, `dev` the next version. What ships reaches `main` by a release only. Both
take changes by pull request only, whoever pushes (rulesets on GitHub: no direct push, no force push, no deletion).

| What | Cut from | Pull request into | `gh pr merge <number>` |
|---|---|---|---|
| a feature, a fix, their documents | `dev` | `dev` | `--squash` |
| a release, `release/<version>` | `dev` | `main` | `--merge` |
| a patch release, without what `dev` holds (a fix `dev` already has: `git cherry-pick -x`) | `main` | `main` | `--merge` |
| a fix or a document an open release needs | that release | that release | `--squash` |
| a document about what is released | `main` | `main` | `--merge` |
| what can't wait and ships nothing: an advisory looked into, these rules, CI, the release's `make` targets | `main` | `main` | `--merge` |
| `main` coming back | | `dev`, and any open release | `--merge` |

- The default branch is `main`: say `gh pr create --base …`. A pull request from outside that belongs on `dev` gets its base
  changed, then closed and reopened (CI ran against `main`).
- Wait for CI, then merge: GitHub doesn't hold a merge back. Documents alone get no CI.
- Whatever goes into `main` comes back right after (`gh pr create --base dev --head main`), with a merge commit. Squashed, the
  branch doesn't hold `main`'s commits, and a later release can conflict; GitHub won't stop a squash there.
- If it conflicts, cut a branch from `dev` (or the release), merge `origin/main` into it, resolve, and make that branch the pull
  request, `--merge` too. After a patch release an open release always conflicts in `Info.plist`: keep its version, and set its
  `CFBundleVersion` one above `main`'s (both may hold the same number, and git says nothing of that).
- Two open releases go into `main` in the order of their versions. Between a release's merge and its tag, no other is made.
- A feature not ready to ship doesn't go into `dev`. If it is reverted on a release, `main` coming back removes it from `dev`:
  revert that revert there. If `dev` has built on it, look closely: that merge may conflict, or go through and break it.
- A release given up: what was fixed on it goes into `dev` first.
- No "Closes #…", in a description or a commit message: into `dev` a description's does nothing (GitHub heeds the default
  branch's only), and the others close the issue when `main` has them, before the release is out. Close it by hand once it is.
- A build of `dev` says the last release's version: go by the commit.
- An advisory fails every pull request CI runs on. One that needs a crate's newer version goes into `dev`, or into a patch
  release if it reaches users.

No release has been made this way yet.

## Releasing

0. For a release from `dev`: `git fetch && git merge-base --is-ancestor origin/main origin/dev && echo ok` (no "ok": `main` hasn't
   come back into `dev`; do that first), then `git switch --no-track -C release/<version> origin/dev`. For a patch release,
   `origin/main`. Bump `CFBundleShortVersionString` (shown by `roamrun --version`) and `CFBundleVersion` (one above `main`'s) in
   `Info.plist` there, push it (`git push -u origin HEAD`), and open its pull request into `main` as a draft: CI runs on it.
   Run docs/release-checklist.md on real devices with a build of it, all but what the checklist says comes after. After a
   change on the branch, run again the items it touches.
1. `make release-ready`, on the branch: it says what is missing, or prints the merge. The release is that merge's commit on
   `main`: wait for CI on it too. Then `main` comes back into `dev` and any open release.
   A fault found from here until the tag (Apple's notary being down isn't one: run step 2 again later): step 0 again, `release/<version>`
   cut from `main`, with the fix, `CFBundleVersion` one higher and the items the fix touches. After the tag: a patch release.
2. In a fresh clone of that commit on `main` (a working copy can hold uncommitted changes), first
   `make roamrunctl-archives` → `roamrunctl-dist/`: roamrunctl's archives as CI built them from
   that same commit (it stops if no CI run of a push to `main` has passed for it), and their checksums.
   Then the dmg: `make release-dmg` → `RoamRun-<version>.dmg`, Developer ID
   signed, notarized and stapled — it fails otherwise (it checks `stapler validate`
   and `spctl`). It needs the Developer ID Application identity in the keychain,
   the notary profile from `xcrun notarytool store-credentials roamrun-notary`, and rustup:
   it builds with the Rust `rust-toolchain.toml` names, whichever cargo is first in PATH, and stops if another was used.
   It fetches idevice from the fork at the commit `Cargo.toml` pins: that commit carries a tag
   there (`roamrun-<version>`) — tag a new pin before releasing, or the build stops when its branch goes.
   Plain `make dmg` is the ad-hoc developer build, never a release.
3. `gh release create v<version> RoamRun-<version>.dmg roamrunctl-dist/* --target <that commit's full sha> --title "RoamRun <version>" --notes …`
   — the tag must point at the commit the dmg was built from. Keep the notes'
   claims in line with the README.
4. Homebrew tap (`mh-mobile/homebrew-tap`, `Casks/roamrun.rb`): set `version`
   and `sha256` (`shasum -a 256` of the dmg), `brew style` + `brew audit --cask --online`, push.
   And `Formula/roamrunctl.rb` there (roamrunctl built from source; the tap alone holds it, as it
   holds the cask): the tag in `url`, the `sha256` of that tarball (`curl -L <url> | shasum -a 256`), `brew audit --formula`, and built
   once before the push — edited in the tap as Homebrew has it checked out (`cd "$(brew --repository mh-mobile/tap)"`),
   which is what this builds: `brew install --build-from-source mh-mobile/tap/roamrunctl && brew test roamrunctl`.
   Then what docs/release-checklist.md says comes after.
5. roamrunctl's install commands (its README) take the newest release's archives by name: once
   it is out, run each on its system — Linux, Windows, macOS (on Apple silicon and, if one is at
   hand, Intel), `brew install`, and
   `cargo install --locked --git … --tag v<version> roamrunctl` — and see `roamrunctl --version`
   say this version. The Introducer app (`iOS/`) isn't in a release: the notes say it is built from source.
6. The CI integrations download a roamrunctl release they pin; once this one is out, raise it, so
   that their users don't keep an older one:
   - `mh-mobile/roamrun-action`: `roamrunctl-version`'s default in `action.yml`, and its README's
     table. Its CI; then `mh-mobile/roamrun-ci-trial`'s `action.yml` with its `uses:` set to the new
     commit (it installs on the device through a relay: ask before running it), and with a relay of
     the previous release too, or raise the README's relay minimum. A tag `v1.<n>.0` and a Release,
     and `v1` moved to it. Workflows on `@v1` take it; on `@v1.0.0` or a commit, they don't.
   - `mh-mobile/bitrise-step-roamrun`: `roamrunctl_version`'s default in `step.yml` and its fallback
     in `step.sh`, its README's table and its `git::…@<tag>` examples; its CI; a tag `1.<n>.0` and a
     Release. It has no moving tag: users name the tag.
   - Then RoamRun's own docs, in one pull request to `main` (which then comes back): `docs/bitrise.md` and `.ja.md` name the
     Step's new tag, and `docs/ci.md` and `.ja.md` the action's new default roamrunctl.

## Rules

- Keep the skill (`skills/roamrun/SKILL.md`) in sync with CLI behaviour; it
  ships inside the app for `roamrun init`. Likewise `skills/roamrunctl/SKILL.md` with
  roamrunctl, whose archives carry it.
- Never mention inspecting or reverse-engineering other products in anything
  committed (README, comments, commit messages). Credit public sources only.
- Keep comments short; no multi-line narration of what the code already says.
- A closure's body goes on its own line, not after the `{` on the call's line: a breakpoint can then
  stop in it alone. `make format` keeps it so.
- A document says what the code does or what was run, and says so of what wasn't run. A Japanese
  document is written as Japanese from those facts, not translated sentence by sentence, and goes
  through `make lint-ja` (textlint, Node 20 or later): that sees the shape of sentences, not whether
  they read as a person's.
