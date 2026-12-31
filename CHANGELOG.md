# Changelog

All notable changes to this package. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the package
follows [Semantic Versioning](https://semver.org/) (0.x: minor versions may
break the API).

## [Unreleased]

## [0.1.0]

### Added

- `CecPlayback`: a GenServer that opens a Linux CEC adapter and runs an
  HDMI-CEC playback device on it, through a Rustler NIF over the Rust crate
  [`cec-playback`](https://crates.io/crates/cec-playback) 0.1.2. Remote
  keys, One Touch Play (`one_touch_play/1`, or `wake_tv: true`), TV standby
  (`standby_tv/1`), active source tracking and connection events, sent to
  subscribers as `{:cec_playback, pid, event}` messages. `state/1`,
  `active?/1`, `osd_name/1`, `close/1`; `child_spec/1` for supervision
  trees.
- `CecPlayback.Key`: the remote-control keys as atoms, generated from the
  crate's key table.
- `CecPlayback.Error`: errors as `{:error, %CecPlayback.Error{code: ...}}`.
- Precompiled NIFs (via `rustler_precompiled`) for Linux x86_64, aarch64
  (glibc and musl) and 32-bit ARM (`arm-unknown-linux-gnueabihf`), and for
  macOS, where `start_link/1` returns `code: :unsupported`.

[Unreleased]: https://github.com/richardwooding/cec-ex/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/richardwooding/cec-ex/releases/tag/v0.1.0
