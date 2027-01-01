# Changelog

All notable changes to this package. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the package
follows [Semantic Versioning](https://semver.org/) (0.x: minor versions may
break the API).

## [Unreleased]

## [0.1.2]

### Added

- `read_phys_addr/1`: a CEC device node's physical address, as
  `{:ok, {1, 0, 0, 0}}`, or `{:ok, nil}` when no TV is connected to that
  HDMI port, read without starting a device, so nothing is claimed or
  sent. It tells which port of a board with several (a Raspberry Pi 4 has
  two) the TV is on. Errors are `CecPlayback.Error`s (`:io` with `:errno`
  and `:syscall`, or `:unsupported`). A new dirty IO NIF over
  cec-playback's `read_phys_addr`; a port of the Go library's
  `ReadPhysAddr`.

### Changed

- Built on cec-playback 0.2.1, which provides `read_phys_addr`.

## [0.1.1]

### Added

- Volume: `volume_up/1`, `volume_down/1` and `mute/1` press and release the
  volume keys (`<User Control Pressed>` then `<User Control Released>`).
  They go to the audio system (logical address 5) if one has been seen on
  the bus, otherwise to the TV. The `:volume_target` option (`:auto`, the
  default, `:tv` or `:audio_system`) overrides that. Follows the CEC
  specification; not yet tried against a real TV or soundbar.
- `audio_system_present?/1`: whether a message from logical address 5 has
  been received since the HDMI link came up. On connect the device now
  sends `<Give System Audio Mode Status>` to address 5 to find out.

### Changed

- Built on cec-playback 0.2.0, which provides the volume support.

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

[Unreleased]: https://github.com/richardwooding/cec-ex/compare/v0.1.2...HEAD
[0.1.2]: https://github.com/richardwooding/cec-ex/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/richardwooding/cec-ex/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/richardwooding/cec-ex/releases/tag/v0.1.0
