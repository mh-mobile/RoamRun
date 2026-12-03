# Contributing to RoamRun

Thanks for helping. Bug reports, doc fixes and pull requests are all welcome.

## Reporting a problem

Open an [issue](https://github.com/mh-mobile/RoamRun/issues/new/choose). Its form asks for what
[Getting help](README.md#getting-help) lists. Security issues go through
[SECURITY.md](SECURITY.md), not an issue.

## Pull requests

- **Base branch:** `dev` for code and its documents. `main` holds what is released and takes only
  documents about the released version, and CI changes. If unsure, use `dev`.
- **Building:** an Apple silicon Mac with Xcode and [rustup](https://rustup.rs). `make app` builds
  `RoamRun.app` (use `make`, not `swift build`: it pins the toolchain and builds the Rust library
  first). `make run` also launches it; quit an installed RoamRun first, as only one runs at a time.
- **Before you push:** `make test`, and `make format` for Swift. CI fails on any Swift warning;
  `xcrun swift build --build-tests -Xswiftc -warnings-as-errors` shows them here. In `Rust/roamrunctl`:
  `cargo test --locked` and `cargo clippy --locked --all-targets -- -D warnings`; in `Rust/RoamRunDevice`,
  the same clippy with `--target-dir ../../.build/device` (where `make` builds it).
  A change to `view`'s page takes a check in `make page-check`. Japanese documents go through
  `make lint-ja`. Both need Node 20 or later.
- **On a device:** a change to the bridge, relay, device control or CLI is only shown to work on a
  real device. Say in the pull request what you ran it on, or that you didn't.
- **Writing:** keep comments short. Documents say what the code does or what was run. Don't put
  "Closes #…" in a description or commit message; issues are closed by hand once a release has the fix.

[AGENTS.md](AGENTS.md) has the full rules (branches, releasing, logs worth reading while testing).
It is written for coding agents but holds for everyone.

## Licence

RoamRun is MIT licensed ([LICENSE](LICENSE)).
