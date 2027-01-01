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
- TV brands, from cec-playback 0.3.0 (a port of the Go library's v0.1.5
  and v0.1.6, following libcec's vendor handlers). Only Samsung has been
  tried on a real TV, with the Go library; this package is tested with
  them against vivid only.
  - Samsung: `<Vendor Remote Button Down/Up>`, which a Samsung (Anynet+)
    sends for some buttons, Return among them, now arrive as
    `{:key_press, key}` and `{:key_release, key}`.
  - `tv_vendor_id/1`: the TV's vendor ID, `{:ok, id}`, or `{:ok, nil}`
    until the TV has answered the `<Give Device Vendor ID>` the device now
    sends on each connect; forgotten on disconnect. The new
    `CecPlayback.Vendor` module has the vendor IDs (`samsung/0`,
    `toshiba/0`, `philips/0`, `lg/0`, `panasonic/0`, `all/0`) and
    `name/1`.
  - Toshiba: the Top Menu and DVD Menu buttons, sent as `<Vendor Command
    With ID>`, arrive as `:media_top_menu` and `:media_context_menu`.
  - Philips: while a key is held the TV repeats its press without a
    release. For navigation, number, colour and Exit keys a repeat is now
    a release and a new press; repeats of other keys are dropped. Only
    when the TV reports Philips.
  - LG: the device answers the SimpLink handshake (init, connect, power
    status) and becomes the active source when the TV powers it on. Only
    when the TV reports LG.
  - Panasonic: the device answers the TV's request, and its power-up
    broadcast, with the capabilities that enable more remote buttons.
    Only when the TV reports Panasonic.
  - The `match_tv_vendor: true` option (default `false`) claims the TV's
    vendor ID for an LG, Panasonic, Toshiba or Philips TV, which some need
    before they start their handshakes. The adapter re-claims its logical
    address (which may change) without a `:disconnected` or `:connected`
    event.

### Changed

- Built on cec-playback 0.3.0, which provides `read_phys_addr` and the TV
  brands.
- On connect the device sends `<Give Device Vendor ID>` to the TV, after
  `<Give System Audio Mode Status>`.
- The NIF's `open` takes the `match_tv_vendor` flag (one more argument),
  and there is a new `tv_vendor_id` NIF; the release smoke test's stub
  list follows.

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
