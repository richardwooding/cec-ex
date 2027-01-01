# CecPlayback

[![CI](https://github.com/richardwooding/cec-ex/actions/workflows/ci.yml/badge.svg)](https://github.com/richardwooding/cec-ex/actions/workflows/ci.yml)
[![vivid](https://github.com/richardwooding/cec-ex/actions/workflows/vivid.yml/badge.svg)](https://github.com/richardwooding/cec-ex/actions/workflows/vivid.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/cec_playback.svg)](https://hex.pm/packages/cec_playback)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/cec_playback)

A small HDMI-CEC playback device for Linux, for Elixir and Nerves: no
libcec and no `cec-client`. It drives the kernel's CEC framework
(`/dev/cecN`) with ioctls, so it works with any adapter that has a kernel
driver: the Raspberry Pi's HDMI ports, other single-board computers, and
Pulse-Eight USB adapters (`pulse8-cec`). Precompiled NIFs: nothing to
compile, no Rust needed.

```elixir
def deps do
  [{:cec_playback, "~> 0.1"}]
end
```

Elixir bindings, a [Rustler](https://github.com/rusterlium/rustler) NIF, for
the Rust crate [`cec-playback`](https://crates.io/crates/cec-playback), a
port of the Go package
[github.com/richardwooding/cec](https://github.com/richardwooding/cec), with
the same scope and behaviour (see [the other ports](#the-other-ports)).

## What it does

A `CecPlayback` process claims a playback logical address and handles what
a media player needs:

- **Remote keys:** the TV forwards its remote's buttons; you get a
  `{:key_press, key}` and a `{:key_release, key}` message for each, with the
  key as an atom (`:select`, `:up`, `:root_menu`, `:back`, `:play`...; see
  `CecPlayback.Key`). Codes without a name arrive as the integer.
- **One Touch Play:** wake the TV and switch it to your input, on demand
  (`CecPlayback.one_touch_play/1`) or automatically when the TV is
  connected (`wake_tv: true`).
- **Standby:** put the TV to sleep (`CecPlayback.standby_tv/1`), and get a
  `:standby` message when the TV goes to standby.
- **Active source:** `:active_source` / `:inactive_source` when the TV
  switches to or away from your input; `CecPlayback.active?/1` is the
  current state.
- **Volume:** `CecPlayback.volume_up/1`, `volume_down/1` and `mute/1`
  press and release the volume keys on the audio system, or on the TV when
  there is none (see [Volume](#volume)).
- **Connection:** `:connected` / `:disconnected` as the HDMI link comes and
  goes (the TV is turned off and on, the cable is replugged).
- **TV brands:** Samsung, Toshiba, Philips, LG and Panasonic TVs' own ways
  of sending remote keys and handshakes, following libcec (see
  [TV brands](#tv-brands)).
- Answers the TV's queries: OSD name (the name the TV shows for your
  device), power status and menu status, and feature-aborts the rest.

It isn't a full libcec replacement: no recording devices, tuners or bus
scanning, and audio-system support stops at the volume keys (no System
Audio Control, no volume level or mute status).

## Example

```elixir
{:ok, cec} =
  CecPlayback.start_link(path: "/dev/cec0", osd_name: "Living room", wake_tv: true, subscriber: self())

receive do
  {:cec_playback, ^cec, {:key_press, key}} -> IO.puts("pressed #{key}")
  {:cec_playback, ^cec, :standby} -> IO.puts("the TV went to standby")
end

:ok = CecPlayback.one_touch_play(cec)
:ok = CecPlayback.standby_tv(cec)
:ok = CecPlayback.close(cec)
```

The name you pass as `:osd_name` (at most 14 bytes, default `"Linux"`) is
the name the TV shows: the kernel answers the TV's `<Give OSD Name>` with
it, and `CecPlayback.osd_name/1` is the name actually claimed (after
truncation).

The CEC protocol runs on a native thread, never on a BEAM scheduler; events
reach the `CecPlayback` process as messages, without blocking anything.
Subscribers given with `:subscriber` at start see every event, including
the first `:connected`.

[`examples/remote.exs`](examples/remote.exs) prints the keys you press:

```sh
mix run examples/remote.exs --wake --name "Living room"
```

## Supervision

`CecPlayback` has a `child_spec/1`, so it goes straight into a supervision
tree. A GenServer that handles the remote, started before it:

```elixir
defmodule MyApp.Remote do
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_info({:cec_playback, _cec, {:key_press, :play}}, state) do
    MyApp.Player.toggle()
    {:noreply, state}
  end

  def handle_info({:cec_playback, _cec, _event}, state), do: {:noreply, state}
end

children = [
  MyApp.Remote,
  {CecPlayback, name: MyApp.CEC, osd_name: "Kiosk", wake_tv: true, subscriber: MyApp.Remote}
]

Supervisor.start_link(children, strategy: :rest_for_one)
```

Elsewhere, `CecPlayback.one_touch_play(MyApp.CEC)`. A subscriber given by
name is looked up for each event, so it keeps receiving them after it is
restarted.

The child is `:transient`. If the adapter fails (a USB adapter is
unplugged), subscribers get `{:error, %CecPlayback.Error{code: :device}}`
and then `:closed`, and the process exits with that error as its reason,
so the supervisor restarts it and it opens the adapter again.
`CecPlayback.close/1` stops it normally, so a closed device stays closed. The process traps exits, so when its
supervisor stops it the adapter is closed before it exits, and a restarted
child can open it at once. Even if it is killed outright, the NIF resource
monitors its owner and closes the adapter within about 250 ms.

## API

| Function | What it does |
| --- | --- |
| `start_link(opts)`, `start(opts)`, `child_spec(opts)` | Open the adapter and start the device. Options: `:path` (default `"/dev/cec0"`), `:osd_name`, `:wake_tv` (default `false`), `:volume_target` (`:auto`, the default, `:tv` or `:audio_system`), `:match_tv_vendor` (default `false`; see [TV brands](#tv-brands)), `:subscriber` (a pid or registered name, or a list), and GenServer options such as `:name`. Return `{:error, %CecPlayback.Error{}}` if the adapter can't be opened. |
| `subscribe(cec, pid \\ self())`, `unsubscribe(cec, pid \\ self())` | Add or remove a subscriber. Subscribers are monitored and dropped when they exit. |
| `one_touch_play(cec)` | Wake the TV (`<Image View On>`) and become the active source (`<Active Source>`); subscribers get `:active_source`. |
| `standby_tv(cec)` | Ask the TV to go to standby (`<Standby>`). |
| `volume_up(cec)`, `volume_down(cec)`, `mute(cec)` | Press and release a volume key on the audio system or the TV (see [Volume](#volume)). |
| `audio_system_present?(cec)` | Whether an audio system (logical address 5) has been seen on the bus. |
| `active?(cec)` | Whether this device is the active source. |
| `state(cec)` | `%CecPlayback.State{connected: true, physical_address: {1, 0, 0, 0}, logical_address: 4}`; also `connected?/1`, `physical_address/1`, `logical_address/1`. |
| `osd_name(cec)` | The name the TV shows. |
| `tv_vendor_id(cec)` | The TV's vendor ID, `{:ok, 0x00E091}`, or `{:ok, nil}` until the TV has answered; compare with `CecPlayback.Vendor.lg/0` and the rest (see [TV brands](#tv-brands)). |
| `read_phys_addr(path)` | A device node's physical address, `{:ok, {1, 0, 0, 0}}` or `{:ok, nil}` when no TV is on that port, read without starting a device or claiming anything (see [Which HDMI port?](#which-hdmi-port)). |
| `close(cec)` | Stop the device, close the adapter and stop the process. Returns within about 250 ms, after subscribers get `:closed`. Idempotent. |

`one_touch_play/1`, `standby_tv/1`, `volume_up/1`, `volume_down/1` and
`mute/1` return `:ok` (`tv_vendor_id/1` returns `{:ok, id}`), or
`{:error, %CecPlayback.Error{code: :closed}}` once the device has stopped.

Each subscriber receives `{:cec_playback, pid, event}`, where `pid` is the
`CecPlayback` process and `event` is one of:

| Event | When |
| --- | --- |
| `{:key_press, key}`, `{:key_release, key}` | A remote key went down or up. `key` is an atom from `CecPlayback.Key`, or the integer code for a code without a name. Every press is followed by a release. |
| `:active_source`, `:inactive_source` | This device, or another one, became the active source. |
| `:standby` | The TV (or a broadcast) asked this device to go to standby. |
| `:connected`, `:disconnected` | A TV is present and an address claimed, or not any more. |
| `{:error, %CecPlayback.Error{}}` | The adapter failed; `:closed` follows. |
| `:closed` | The device has stopped and released the adapter. Sent once, last. |

### Which HDMI port?

A board can have more than one HDMI port, each with its own CEC device (a
Raspberry Pi 4 has `/dev/cec0` and `/dev/cec1`). `read_phys_addr/1` reads
a device's physical address without claiming anything or sending on the
bus; it returns `{:ok, nil}` (the address is f.f.f.f) when no TV is
connected to that port, as `physical_address/1` does:

```elixir
for path <- Path.wildcard("/dev/cec*"),
    {:ok, {_, _, _, _} = address} <- [CecPlayback.read_phys_addr(path)] do
  IO.puts("the TV is on #{path} at #{Enum.join(Tuple.to_list(address), ".")}")
end
```

It returns the same errors as `start_link/1`: `code: :io` with
`syscall: "open"` and an `:errno` such as `:enoent` or `:eacces` if the
node can't be opened, and `code: :unsupported` on macOS. It runs on a
dirty IO scheduler. The Go library's `ReadPhysAddr`, which this mirrors,
was checked on a Raspberry Pi 4 with the TV on the second port; this
package's version is tested against vivid.

### Volume

`volume_up/1`, `volume_down/1` and `mute/1` each send `<User Control
Pressed>` with the key (Volume Up, Volume Down or Mute), then `<User
Control Released>`, as a remote would. Mute is a toggle. Like
`standby_tv/1`, they don't wait for an answer.

Where the keys go follows the CEC specification: to the audio system
(logical address 5, an AV receiver or soundbar) if one is on the bus,
otherwise to the TV (address 0), which usually passes them on to an ARC
soundbar itself. The device learns of an audio system from any message
the audio system sends, and asks once each time it connects (`<Give
System Audio Mode Status>` to address 5). `audio_system_present?/1` says
whether it has seen one; losing the HDMI link forgets it. The
`:volume_target` option overrides the choice: `:auto` (the default), `:tv`
or `:audio_system`.

```elixir
{:ok, cec} = CecPlayback.start_link(volume_target: :tv)
:ok = CecPlayback.volume_up(cec)
```

Caveat: this follows the CEC specification but hasn't been tried against
a real TV or soundbar yet, and TVs and soundbars differ in what they
accept. If the keys do nothing, try the other target.

### TV brands

Some TVs send remote keys, or expect a handshake, in their own
vendor-specific way. The device asks the TV for its vendor ID each time
it connects (`tv_vendor_id/1` reports it, as `{:ok, id}` to compare with
`CecPlayback.Vendor.lg/0`, `samsung/0` and so on, or `{:ok, nil}` until
the TV answers; `CecPlayback.Vendor.name/1` turns it into `:lg`,
`:samsung`...) and handles these, following
[libcec](https://github.com/Pulse-Eight/libcec)'s vendor handlers:

| TV | What the device does | Automatic? |
| --- | --- | --- |
| Samsung (Anynet+) | Reads `<Vendor Remote Button Down/Up>` as key presses and releases: Return arrives as `:back`. | Yes |
| Toshiba | Reads the Top Menu and DVD Menu buttons, which arrive as vendor commands, as `:media_top_menu` and `:media_context_menu`. | Yes |
| Philips | The TV repeats a held key's press without a release, and some keys (Info) keep repeating after one press. For navigation, number, colour and Exit keys a repeat becomes a release and a new press; repeats of other keys are dropped. | Yes, when the TV reports Philips |
| LG (SimpLink) | Answers the SimpLink handshake: init, connect and power-status requests. When the TV asks to power the device on, it becomes the active source. | When the TV reports LG; the TV may only start SimpLink with `match_tv_vendor: true` |
| Panasonic | Answers the TV's request, and its power-up broadcast, with the capabilities that enable more buttons on its remote. | When the TV reports Panasonic; may need `match_tv_vendor: true` |

The `match_tv_vendor: true` option (off by default) makes the device claim
the TV's vendor ID for an LG, Panasonic, Toshiba or Philips TV, as libcec
does: some of these only start their handshakes with a device of their
own brand. The adapter drops and re-claims its logical address to do so,
which subscribers don't see as `:disconnected` and `:connected`; the
logical address can change (vivid hands out 8 instead of 4 on that
claim).

```elixir
{:ok, cec} = CecPlayback.start_link(osd_name: "Kiosk", match_tv_vendor: true, subscriber: self())
```

Other TVs are unaffected: without the TV reporting that vendor, these
vendor commands are ignored as before.

Only Samsung has been tried with a real TV, and that was with the Go
library; the quirks come from the Rust crate, follow libcec's handlers
and the Go library, and this package has been tested with them only
against vivid, so reports are welcome. Compared with libcec this is
simpler: an LG power-on claims the active source at once instead of
after 3 s, the device always reports its power as on (libcec sometimes
says standby or "turning on" to an LG), and libcec's timers and
power-state tracking for these brands are left out. The Rust crate's
and the Go library's extra key names for Toshiba's buttons (`TOP_MENU`,
`DVD_MENU`) have no counterpart here: an atom can't be a second name for
the same key, so those buttons arrive as `:media_top_menu` and
`:media_context_menu`.

### Errors

Errors are `%CecPlayback.Error{}` exceptions, returned as
`{:error, error}`, with a `:code`:

| `:code` | Meaning |
| --- | --- |
| `:unsupported` | Not Linux: the kernel CEC framework is unavailable. |
| `:io` | A system call failed. `:errno` is the POSIX error as an atom (`:enoent`: no such node; `:eacces`: no permission, add the user to the `video` group; `:ebusy`: another program holds the adapter), and `:syscall` what was being done (`"open"`, `"set log addrs"`). |
| `:device` | The adapter reported an error or hang-up (for example it was unplugged). |
| `:closed` | The device is closed. |
| `:other` | Anything else from the native layer. |

As with any GenServer, a failed `start_link/1` also sends an exit signal
to the linked caller; use `start/1` or a supervisor to handle the error
without exiting.

## Requirements

- Elixir 1.16 or later, on Erlang/OTP 24 or later (whatever that Elixir
  supports).
- Linux with the CEC framework (`CONFIG_CEC_CORE`, present in Raspberry Pi
  OS, Nerves Raspberry Pi systems and most distribution kernels) and a CEC
  device node, usually `/dev/cec0`. On a Raspberry Pi 4 or 5 that's the
  HDMI port nearest the power socket.
- Read/write access to the device: on Raspberry Pi OS, membership of the
  `video` group (otherwise `start_link/1` returns `errno: :eacces`).
- Nothing else may hold the adapter: stop `cec-client`, Kodi or other CEC
  software first.

Elixir 1.16 is the minimum because `rustler_precompiled` 0.10, which
downloads the NIFs, requires it, and 1.16 is the oldest Elixir release the
Elixir team still supports with security fixes.

**Linux only at runtime.** On macOS the package compiles and loads
normally, so you can develop your application on a Mac, but `start_link/1`
returns `{:error, %CecPlayback.Error{code: :unsupported}}`.

### Precompiled NIFs

`mix compile` downloads the NIF for your platform from this repository's
GitHub release and checks it against the SHA-256 checksums in the Hex
package. Prebuilt for:

| Target | For |
| --- | --- |
| `aarch64-unknown-linux-gnu` | 64-bit Raspberry Pi OS, 64-bit Nerves systems (such as `rpi4` and `rpi5`) and other 64-bit ARM Linux |
| `arm-unknown-linux-gnueabihf` | 32-bit Raspberry Pi OS (ARMv6 and later, so any Pi), 32-bit Nerves systems (such as `rpi0` and `rpi3`) |
| `x86_64-unknown-linux-gnu` | x86_64 Linux |
| `aarch64-unknown-linux-musl`, `x86_64-unknown-linux-musl` | Alpine Linux |
| `aarch64-apple-darwin`, `x86_64-apple-darwin` | macOS (reports `:unsupported`) |

One NIF build (NIF API 2.15) serves every OTP version. To build the NIF
from source instead, for another target or to try a change, set
`CEC_PLAYBACK_BUILD=1` and add Rustler to your dependencies:

```elixir
{:rustler, ">= 0.37.0", optional: true}
```

### Nerves

Nerves sets `TARGET_ARCH`, `TARGET_OS` and `TARGET_ABI` when it compiles
your firmware, and `rustler_precompiled` uses them to download the NIF for
the device rather than the host, so `cec_playback` works in a Nerves
project with no Rust toolchain: `aarch64-unknown-linux-gnu` for the 64-bit
Raspberry Pi systems and `arm-unknown-linux-gnueabihf` for the 32-bit
ones. The device's kernel needs the CEC framework and its HDMI driver's
CEC support (the Raspberry Pi's `vc4` driver has it); check that the
system you use has a `/dev/cec0`, and start `CecPlayback` with that path.

## The other ports

The same playback device, with the same scope and behaviour, in five
languages:

| Package | Language | How |
| --- | --- | --- |
| [github.com/richardwooding/cec](https://github.com/richardwooding/cec) | Go | The original; pure Go ioctls. |
| [`cec-playback`](https://crates.io/crates/cec-playback) | Rust | A port of the Go package; the protocol logic the Node.js and Elixir bindings use. |
| [`cec-playback`](https://pypi.org/project/cec-playback/) (PyPI) | Python | A pure-Python port. |
| [`cec-playback`](https://www.npmjs.com/package/cec-playback) (npm) | Node.js | napi-rs bindings for the Rust crate; an `EventEmitter`. |
| `cec_playback` (this package) | Elixir | A Rustler NIF over the Rust crate; a supervised GenServer that sends messages. |

Against libcec-based options, all of them need no C library and no
`cec-client` process, and they drive any adapter with a kernel driver
rather than libcec's adapter list, but they only do what a playback device
needs.

## Development

You need Elixir 1.16+ and Rust (stable).

```sh
mix deps.get
mix test               # builds the test NIF (with the mock bus) and runs the unit tests
mix format --check-formatted && mix credo --strict
(cd native/cec_playback_nif && cargo clippy --all-targets --features test-helpers -- -D warnings)
mix docs
```

In this repository `config/config.exs` builds the NIF from source in the
`dev` and `test` environments (there is no precompiled NIF for an
unreleased version), and in `test` enables the cargo feature
`test-helpers`. That feature adds a mock CEC transport (a scripted bus the
unit tests drive), a vivid TV emulator and the crate's key table to the
NIF, and the matching functions to its Elixir module, CecPlayback.Native. The precompiled
release NIFs are built without it. The unit tests run the whole stack,
GenServer, NIF, device thread and the Rust crate's protocol logic, against
the mock bus; they run on macOS too.

`CecPlayback.Key` is generated from the Rust crate's key table
(`Key::ALL`), which the test NIF exports: after a `cec-playback` upgrade,
run `MIX_ENV=test mix run scripts/gen_keys.exs`. The test suite fails if
the committed module differs.

## Testing against vivid

The kernel's `vivid` test driver emulates HDMI inputs and outputs with
working CEC adapters, wired together like a TV and a player on one HDMI
cable. `test/vivid_test.exs` uses that: a small TV emulator in the test
NIF (raw ioctls with the kernel ABI from cec-playback's `abi` feature,
ported from the Rust crate's tests) claims the TV address on vivid's HDMI
input, and `CecPlayback` runs on the output, exactly as it would on a
Raspberry Pi. The tests cover the address claim and `:connected`, the TV's
queries (OSD name, power status, menu status, physical address), remote
keys, One Touch Play and `wake_tv`, `standby_tv/1` (without a `:standby`
event of its own), standby from the TV, Set Stream Path / Routing Change /
Active Source, the volume keys (to the TV, and to an audio system the
emulator claims as a second logical address), `close/1` releasing the
adapter, the NIF releasing it when
the process is killed, hotplug, and the TV brands (the emulator claims
its address with a vendor ID: the vendor is learned, Toshiba keys, the LG
and Panasonic handshakes, a Samsung TV getting no answer, and
`match_tv_vendor` re-claiming with LG's ID without a disconnect).

They are tagged `:vivid` and excluded unless these are set:

| Variable | What it is |
| --- | --- |
| `CEC_TEST_TV` | The CEC node of vivid's HDMI input (the TV), e.g. `/dev/cec0`. |
| `CEC_TEST_PLAYBACK` | The CEC node of vivid's HDMI output (the device under test), e.g. `/dev/cec1`. |
| `CEC_TEST_VIDEO` | Optional, for the `:hotplug` tests: the HDMI input's capture node, e.g. `/dev/video0`. |
| `CEC_TEST_CONNECT` | With `CEC_TEST_VIDEO`: the value of its `..._is_connected_to` control that connects the output (`1` is "None"). |
| `CEC_TEST_CTRL` | Optional: that control's id, if not `0x00f0f071` (vivid's first HDMI input). |
| `CEC_TEST_REQUIRE` | Fail instead of skipping when the first two are unset (for CI). |

On a Linux host (vivid comes with `linux-modules-extra` on Ubuntu up to
24.04 and in the base modules from 26.04; you also need `v4l-utils`):

```sh
eval "$(sudo VIVID_CHMOD=1 scripts/vivid-setup.sh)"   # load vivid, connect the pair, print the variables
MIX_ENV=test mix test --only vivid
```

From macOS, or to keep the tests in a container, load vivid in the
container host (for example the podman machine VM) and run
`scripts/test-vivid.sh`. In an `elixir` container with the device nodes
passed through, it installs Rust with rustup (once, into a named volume),
builds the test NIF and runs the vivid tests:

```sh
CEC_TEST_TV=/dev/cec0 CEC_TEST_PLAYBACK=/dev/cec1 \
CEC_TEST_VIDEO=/dev/video0 CEC_TEST_CONNECT=2 scripts/test-vivid.sh
```

With rootless podman the nodes must be readable and writable in the VM
(`sudo chmod 0666 /dev/cec0 /dev/cec1 /dev/video0` after loading vivid),
and the script passes `--security-opt label=disable` for SELinux. The
hotplug tests unplug and replug the pair and leave it connected. CI runs
the same tests on `ubuntu-latest` (the `vivid` workflow).

## Releasing

See [RELEASING.md](RELEASING.md): a tag builds the NIFs for every target
and attaches them to the GitHub release, then the checksum file is
generated from them and the package is published to Hex.

## Status

v0.x: the API may still change. The protocol logic is the Rust crate's
(ported from, and tested like, the Go package, which was tested on a
Raspberry Pi 4 with a Skyworth TV); these bindings are tested with a mock
transport and against the kernel CEC framework through vivid's virtual
adapters (above). They have **not yet been run against real CEC
hardware**, or on Nerves. Reports from TVs, adapters and Nerves devices are
welcome.

## Licence

MIT
