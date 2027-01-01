defmodule CecPlayback do
  @moduledoc """
  A small HDMI-CEC playback device for Linux, on the kernel CEC framework
  (`/dev/cecN`): remote keys, One Touch Play, standby, volume keys, active
  source and connection events. No libcec.

  A `CecPlayback` process opens a CEC adapter, claims a playback logical
  address, answers the TV's queries (OSD name, power status, menu status),
  and sends the TV's remote keys and state changes to its subscribers as
  messages. The protocol runs on a native thread (the Rust crate
  [`cec-playback`](https://crates.io/crates/cec-playback)), never on a BEAM
  scheduler.

  ## Example

      {:ok, cec} = CecPlayback.start_link(path: "/dev/cec0", osd_name: "Living room", subscriber: self())

      receive do
        {:cec_playback, ^cec, {:key_press, :select}} -> IO.puts("select pressed")
        {:cec_playback, ^cec, :standby} -> IO.puts("the TV went to standby")
      end

      :ok = CecPlayback.one_touch_play(cec)
      :ok = CecPlayback.close(cec)

  ## Volume

  `volume_up/1`, `volume_down/1` and `mute/1` press and release a volume key
  (`<User Control Pressed>`, then `<User Control Released>`), as a remote
  would; mute is a toggle. Following the CEC specification, the keys go to
  the audio system (logical address 5, an AV receiver or soundbar) if the
  device has seen one on the bus, otherwise to the TV (address 0), which
  usually passes them on to an ARC soundbar itself. The device learns of an
  audio system from any message the audio system sends, and asks once each
  time it connects (`<Give System Audio Mode Status>` to address 5);
  `audio_system_present?/1` says whether it has seen one, and losing the
  HDMI link forgets it. The `:volume_target` option (`:auto`, `:tv` or
  `:audio_system`) overrides the choice.

  This follows the CEC specification but hasn't been tried against a real
  TV or soundbar yet, and TVs and soundbars differ in what they accept. If
  the keys do nothing, try the other target.

  Audio-system support stops at the volume keys: there is no System Audio
  Control and no volume level or mute status.

  ## TV brands

  Some TVs send remote keys, or expect a handshake, in their own
  vendor-specific way. The device asks the TV for its vendor ID each time
  it connects (`<Give Device Vendor ID>`; `tv_vendor_id/1` reports it, to
  compare with `CecPlayback.Vendor`'s `lg/0`, `samsung/0` and so on, or
  `nil` until the TV answers) and handles these, following
  [libcec](https://github.com/Pulse-Eight/libcec)'s vendor handlers:

    * Samsung (Anynet+): `<Vendor Remote Button Down/Up>` arrive as key
      presses and releases; Return arrives as `:back`. Always.
    * Toshiba: the Top Menu and DVD Menu buttons, which arrive as vendor
      commands, arrive as `:media_top_menu` and `:media_context_menu`.
      Always.
    * Philips: the TV repeats a held key's press without a release, and
      some keys (Info) keep repeating after one press. For navigation,
      number, colour and Exit keys a repeat becomes a release and a new
      press; repeats of other keys are dropped. When the TV reports
      Philips.
    * LG (SimpLink): the device answers the SimpLink handshake (init,
      connect and power-status requests), and becomes the active source
      when the TV asks to power it on. When the TV reports LG; the TV may
      only start SimpLink with `match_tv_vendor: true`.
    * Panasonic: the device answers the TV's request, and its power-up
      broadcast, with the capabilities that enable more buttons on its
      remote. When the TV reports Panasonic; may need `match_tv_vendor:
      true`.

  The `match_tv_vendor: true` option (off by default) makes the device
  claim the TV's vendor ID for an LG, Panasonic, Toshiba or Philips TV, as
  libcec does: some of these only start their handshakes with a device of
  their own brand. The adapter drops and re-claims its logical address to
  do so, which is not reported as `:disconnected` or `:connected`; the
  logical address may change (vivid hands out 8 instead of 4). Other TVs
  are unaffected: without the TV reporting that vendor, these vendor
  commands are ignored as before.

  Only Samsung has been tried with a real TV, and that was with the Go
  library; the rest follow libcec's handlers and have been tested only
  against vivid.

  ## Supervision

  `CecPlayback` has a `child_spec/1`, so it can go straight into a
  supervision tree. Give it a `:name` and a subscriber that is itself
  supervised (or call `subscribe/2` from it):

      children = [
        {MyApp.Remote, []},
        {CecPlayback, name: MyApp.CEC, osd_name: "Kiosk", wake_tv: true, subscriber: MyApp.Remote}
      ]

      Supervisor.start_link(children, strategy: :rest_for_one)

  The child is `:transient`. If the adapter fails (a USB adapter is
  unplugged), subscribers get `{:error, error}` and then `:closed`, and the
  process exits with the `CecPlayback.Error` as its reason, so the
  supervisor restarts it and it opens the adapter again. `close/1` stops it
  with `:normal`, so a closed device stays closed. The process traps exits,
  so when its supervisor (or the process that started it with
  `start_link/1`) stops it, the adapter is closed before it exits and a
  restarted child can open it at once.

  ## Messages

  Each subscriber receives `{:cec_playback, pid, event}`, where `pid` is the
  `CecPlayback` process and `event` is one of (see `t:event/0`):

    * `{:key_press, key}` and `{:key_release, key}` - a remote-control key
      went down or up. `key` is an atom from `CecPlayback.Key` (`:select`,
      `:up`, `:root_menu`, `:digit_0`, `:back`, `:play`...), or the integer
      UI command code for a code without a name. Every press is followed by
      a release.
    * `:active_source` - this device became the active source (the TV
      switched to its input).
    * `:inactive_source` - another device became the active source.
    * `:standby` - the TV (or a broadcast) asked this device to go to
      standby.
    * `:connected` - a TV is present and a logical address is claimed.
      Sent once the claim completes after opening, if a TV is there.
    * `:disconnected` - the TV went away or the logical address was lost.
    * `{:error, %CecPlayback.Error{}}` - the adapter failed; `:closed`
      follows.
    * `:closed` - the device has stopped and released the adapter. Sent
      once, last.

  ## Platforms

  Linux only at runtime. On macOS the package compiles and loads normally,
  so applications can be developed there, but `start_link/1` returns
  `{:error, %CecPlayback.Error{code: :unsupported}}`.
  """

  use GenServer

  alias CecPlayback.{Error, Key, Native, State}

  @typedoc "A `CecPlayback` process: a pid, or a name given with `:name`."
  @type server :: GenServer.server()

  @typedoc """
  A remote-control key: an atom from `CecPlayback.Key`, or the UI command
  code (0-255) for a code without a name.
  """
  @type key :: Key.t() | 0..255

  @typedoc "An event sent to subscribers in a `t:message/0`."
  @type event ::
          {:key_press, key()}
          | {:key_release, key()}
          | :active_source
          | :inactive_source
          | :standby
          | :connected
          | :disconnected
          | {:error, Error.t()}
          | :closed

  @typedoc "The message a subscriber receives."
  @type message :: {:cec_playback, pid(), event()}

  @typedoc "A subscriber: a pid, or a registered name."
  @type subscriber :: pid() | atom()

  @typedoc """
  Where `volume_up/1`, `volume_down/1` and `mute/1` send their keys:

    * `:auto` - the audio system (logical address 5) if one has been seen
      on the bus (`audio_system_present?/1`), otherwise the TV.
    * `:tv` - always the TV (logical address 0).
    * `:audio_system` - always the audio system (logical address 5).
  """
  @type volume_target :: :auto | :tv | :audio_system

  @volume_targets [:auto, :tv, :audio_system]

  @typedoc """
  An option for `start_link/1`:

    * `:path` - the CEC device node. Default `"/dev/cec0"`.
    * `:osd_name` - the name the TV shows for this device: at most 14 bytes
      (longer names are cut on a character boundary); CEC expects ASCII.
      Default `"Linux"`. The kernel answers the TV's `<Give OSD Name>`
      with it.
    * `:wake_tv` - wake the TV and switch it to this input (One Touch Play)
      whenever the TV is connected, including right after opening. Default
      `false`.
    * `:volume_target` - where the volume keys go (see `t:volume_target/0`).
      Default `:auto`.
    * `:match_tv_vendor` - claim the TV's vendor ID when it reports LG,
      Panasonic, Toshiba or Philips, which some of those TVs need before
      they start their handshakes (see "TV brands" above). The adapter
      re-claims its logical address, without a `:disconnected` event.
      Default `false`.
    * `:subscriber` - a pid or registered name, or a list of them, to send
      events to from the start, so that none are missed (the first
      `:connected` comes soon after opening). More can `subscribe/2` later.
      Pids are monitored and dropped when they exit.
    * any `t:GenServer.option/0`, such as `:name`.
  """
  @type option ::
          {:path, Path.t()}
          | {:osd_name, String.t()}
          | {:wake_tv, boolean()}
          | {:volume_target, volume_target()}
          | {:match_tv_vendor, boolean()}
          | {:subscriber, subscriber() | [subscriber()]}
          | GenServer.option()

  @gen_server_opts [:name, :timeout, :debug, :spawn_opt, :hibernate_after]

  ## API

  @doc """
  Opens a CEC adapter and starts the playback device, linked to the caller.

  Returns `{:error, %CecPlayback.Error{}}` if the adapter can't be opened:
  `code: :unsupported` on platforms other than Linux, `code: :io` if the
  node can't be opened or configured (`errno: :enoent`, `:eacces`: add
  the user to the `video` group; `:ebusy`: another program holds the
  adapter). As with any `GenServer`, a failed start also sends an exit
  signal to the linked caller; use `start/1`, or a supervisor, to handle
  the error without exiting.

  The address claim happens in the background: subscribers get
  `:connected` once the TV is there. See `t:option/0` for the options.

  ## Examples

      {:ok, cec} = CecPlayback.start_link(osd_name: "Living room", subscriber: self())
  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {gen_opts, opts} = Keyword.split(opts, @gen_server_opts)
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  Like `start_link/1`, but not linked to the caller.

  ## Examples

      case CecPlayback.start(path: "/dev/cec1") do
        {:ok, cec} -> cec
        {:error, %CecPlayback.Error{code: :io, errno: :enoent}} -> nil
      end
  """
  @spec start([option()]) :: GenServer.on_start()
  def start(opts \\ []) do
    {gen_opts, opts} = Keyword.split(opts, @gen_server_opts)
    GenServer.start(__MODULE__, opts, gen_opts)
  end

  @doc """
  A child specification, for a supervisor. The child's id is its `:name`
  if it has one, else `CecPlayback`; pass `:id` to choose another.

  The child is `:transient`: restarted when the adapter fails (the process
  exits with the `CecPlayback.Error`), not after `close/1`. Override it
  with `Supervisor.child_spec/2`.

  ## Examples

      Supervisor.start_link([{CecPlayback, name: MyApp.CEC, subscriber: MyApp.Remote}],
        strategy: :one_for_one
      )
  """
  @spec child_spec([option() | {:id, term()}]) :: Supervisor.child_spec()
  def child_spec(opts) do
    {id, opts} = Keyword.pop(opts, :id, Keyword.get(opts, :name, __MODULE__))
    %{id: id, start: {__MODULE__, :start_link, [opts]}, restart: :transient}
  end

  @doc """
  Sends this device's events to `pid` (default: the caller), as
  `t:message/0`s. Subscribing twice has no extra effect. The subscriber
  is dropped when it exits.

  ## Examples

      :ok = CecPlayback.subscribe(cec)
  """
  @spec subscribe(server(), pid()) :: :ok
  def subscribe(server, pid \\ self()) when is_pid(pid) do
    GenServer.call(server, {:subscribe, pid})
  end

  @doc """
  Stops sending events to `pid` (default: the caller). Messages already
  sent stay in its mailbox.
  """
  @spec unsubscribe(server(), pid()) :: :ok
  def unsubscribe(server, pid \\ self()) when is_pid(pid) do
    GenServer.call(server, {:unsubscribe, pid})
  end

  @doc """
  One Touch Play: wakes the TV (`<Image View On>`) and makes this device the
  active source (`<Active Source>`), so the TV switches to its input.
  Subscribers get `:active_source`.

  Returns `{:error, %CecPlayback.Error{code: :closed}}` once the device is
  closed.

  ## Examples

      :ok = CecPlayback.one_touch_play(cec)
  """
  @spec one_touch_play(server()) :: :ok | {:error, Error.t()}
  def one_touch_play(server), do: command(server, :one_touch_play)

  @doc """
  Asks the TV to go to standby (`<Standby>`). It sends no `:standby` event
  of its own: that is for the TV telling this device to go to standby.

  Returns `{:error, %CecPlayback.Error{code: :closed}}` once the device is
  closed.
  """
  @spec standby_tv(server()) :: :ok | {:error, Error.t()}
  def standby_tv(server), do: command(server, :standby_tv)

  @doc """
  Presses and releases Volume Up (`<User Control Pressed>` with the Volume
  Up key, then `<User Control Released>`) on the audio system, or on the
  TV when there is none (see `t:volume_target/0` and "Volume" above). Like
  `standby_tv/1`, it doesn't wait for an answer.

  Returns `{:error, %CecPlayback.Error{code: :closed}}` once the device is
  closed.

  ## Examples

      :ok = CecPlayback.volume_up(cec)
  """
  @spec volume_up(server()) :: :ok | {:error, Error.t()}
  def volume_up(server), do: command(server, :volume_up)

  @doc """
  Presses and releases Volume Down; see `volume_up/1`.
  """
  @spec volume_down(server()) :: :ok | {:error, Error.t()}
  def volume_down(server), do: command(server, :volume_down)

  @doc """
  Presses and releases Mute, which toggles muting as on a remote; see
  `volume_up/1`.
  """
  @spec mute(server()) :: :ok | {:error, Error.t()}
  def mute(server), do: command(server, :mute)

  @doc """
  Whether an audio system (logical address 5) has been seen on the bus:
  any message from it, such as its answer to the `<Give System Audio Mode
  Status>` the device sends each time it connects. Reset when the HDMI
  link goes away. With `volume_target: :auto` this decides where the
  volume keys go.

  ## Examples

      CecPlayback.audio_system_present?(cec)
      #=> false
  """
  @spec audio_system_present?(server()) :: boolean()
  def audio_system_present?(server), do: GenServer.call(server, :audio_system_present)

  @doc """
  Whether this device is the active source.

  ## Examples

      CecPlayback.active?(cec)
      #=> false
  """
  @spec active?(server()) :: boolean()
  def active?(server), do: GenServer.call(server, :active)

  @doc """
  The adapter's addresses and whether a TV is connected.

  ## Examples

      CecPlayback.state(cec)
      #=> %CecPlayback.State{connected: true, physical_address: {1, 0, 0, 0}, logical_address: 4}
  """
  @spec state(server()) :: State.t()
  def state(server), do: GenServer.call(server, :state)

  @doc """
  Whether a TV is connected and a logical address is claimed.
  """
  @spec connected?(server()) :: boolean()
  def connected?(server), do: state(server).connected

  @doc """
  The physical address, such as `{1, 0, 0, 0}`, or `nil` while no TV is
  connected.
  """
  @spec physical_address(server()) :: State.physical_address() | nil
  def physical_address(server), do: state(server).physical_address

  @doc """
  The logical address (4, 8, 9 or 11 for a playback device), or `nil`
  while none is claimed.
  """
  @spec logical_address(server()) :: 0..14 | nil
  def logical_address(server), do: state(server).logical_address

  @doc ~S"""
  Reads the physical address of a CEC device node without opening a device:
  nothing is claimed, nothing is sent on the bus, and no process is
  started. It opens the node read-only, asks the kernel for the address
  (`CEC_ADAP_G_PHYS_ADDR`) and closes it, on a dirty IO scheduler.

  Returns `{:ok, address}` with the address as a tuple, like
  `physical_address/1`, or `{:ok, nil}` when no TV is connected to that HDMI
  port (the address is f.f.f.f). So on a board with several ports (a
  Raspberry Pi 4 has `/dev/cec0` and `/dev/cec1`) it tells which one the TV
  is on.

  Errors are `CecPlayback.Error`s: `code: :io` with `syscall: "open"` and an
  `:errno` such as `:enoent` or `:eacces` if the node can't be opened, or
  `syscall: "read physical address"` if the ioctl fails; `code:
  :unsupported` on platforms other than Linux.

  ## Examples

      CecPlayback.read_phys_addr("/dev/cec1")
      #=> {:ok, {1, 0, 0, 0}}

      for path <- Path.wildcard("/dev/cec*"),
          {:ok, {_, _, _, _} = address} <- [CecPlayback.read_phys_addr(path)] do
        IO.puts("the TV is on #{path} at #{Enum.join(Tuple.to_list(address), ".")}")
      end
  """
  @spec read_phys_addr(String.t()) :: {:ok, State.physical_address() | nil} | {:error, Error.t()}
  def read_phys_addr(path) when is_binary(path) do
    case Native.read_phys_addr(path) do
      {:ok, phys} -> {:ok, State.physical_address_from_native(phys)}
      {:error, error} -> {:error, Error.from_native(error)}
    end
  end

  @doc """
  The TV's vendor ID (a 24-bit IEEE OUI), from the `<Device Vendor ID>`
  the TV sends in answer to the `<Give Device Vendor ID>` the device sends
  each time it connects. `{:ok, nil}` until the TV has answered (or if it
  has no vendor ID); forgotten when the HDMI link goes away, but kept
  while `match_tv_vendor: true` re-claims the address. Compare it with
  the `CecPlayback.Vendor` constants, or name it with
  `CecPlayback.Vendor.name/1`.

  Returns `{:error, %CecPlayback.Error{code: :closed}}` once the device is
  closed.

  ## Examples

      CecPlayback.tv_vendor_id(cec)
      #=> {:ok, 0x00E091}

      {:ok, vendor} = CecPlayback.tv_vendor_id(cec)
      CecPlayback.Vendor.name(vendor)
      #=> :lg
  """
  @spec tv_vendor_id(server()) :: {:ok, CecPlayback.Vendor.id() | nil} | {:error, Error.t()}
  def tv_vendor_id(server), do: command(server, :tv_vendor_id)

  @doc """
  The name the TV shows for this device: the `:osd_name` after truncation,
  or `"Linux"` if none was given.

  ## Examples

      CecPlayback.osd_name(cec)
      #=> "Living room"
  """
  @spec osd_name(server()) :: String.t()
  def osd_name(server), do: GenServer.call(server, :osd_name)

  @doc """
  Stops the device, closes the adapter and stops the process. Returns once
  the native thread has stopped (within about 250 ms) and the adapter is
  closed, after subscribers have been sent `:closed`. Safe to call more
  than once, and on a device that has already stopped.

  ## Examples

      :ok = CecPlayback.close(cec)
      :ok = CecPlayback.close(cec)
  """
  @spec close(server()) :: :ok
  def close(server) do
    GenServer.call(server, :close)
  catch
    :exit, {reason, {GenServer, :call, _}} ->
      if stopped?(reason), do: :ok, else: exit({reason, {GenServer, :call, [server, :close]}})
  end

  defp command(server, request) do
    GenServer.call(server, request)
  catch
    :exit, {reason, {GenServer, :call, _}} = exit ->
      if stopped?(reason), do: {:error, Error.closed()}, else: exit(exit)
  end

  defp stopped?(:noproc), do: true
  defp stopped?(:normal), do: true
  defp stopped?(:shutdown), do: true
  defp stopped?({:shutdown, _}), do: true
  defp stopped?(_), do: false

  ## GenServer

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :path, "/dev/cec0")
    osd_name = Keyword.get(opts, :osd_name, "")
    wake_tv = Keyword.get(opts, :wake_tv, false)
    volume_target = Keyword.get(opts, :volume_target, :auto)
    match_tv_vendor = Keyword.get(opts, :match_tv_vendor, false)

    unless is_binary(path) and is_binary(osd_name) and is_boolean(wake_tv) and
             is_boolean(match_tv_vendor) do
      raise ArgumentError,
            "CecPlayback: :path and :osd_name must be strings and :wake_tv and " <>
              ":match_tv_vendor booleans, got: " <>
              inspect(Keyword.take(opts, [:path, :osd_name, :wake_tv, :match_tv_vendor]))
    end

    unless volume_target in @volume_targets do
      raise ArgumentError,
            "CecPlayback: :volume_target must be :auto, :tv or :audio_system, got: " <>
              inspect(volume_target)
    end

    # Close the adapter in terminate/2 when the parent stops us, so that a
    # restarted process can open it straight away.
    Process.flag(:trap_exit, true)

    state = %{native: nil, pids: %{}, names: []}

    state =
      opts
      |> Keyword.get_values(:subscriber)
      |> List.flatten()
      |> Enum.reduce(state, &add_subscriber(&2, &1))

    case Native.open(path, osd_name, wake_tv, volume_target, match_tv_vendor, self()) do
      {:ok, native} -> {:ok, %{state | native: native}}
      {:error, error} -> {:stop, Error.from_native(error)}
    end
  end

  @impl true
  def handle_call({:subscribe, pid}, _from, state), do: {:reply, :ok, add_subscriber(state, pid)}

  def handle_call({:unsubscribe, pid}, _from, state) do
    {ref, pids} = Map.pop(state.pids, pid)
    if ref, do: Process.demonitor(ref, [:flush])
    {:reply, :ok, %{state | pids: pids}}
  end

  def handle_call(:one_touch_play, _from, state) do
    {:reply, ok_or_closed(Native.one_touch_play(state.native)), state}
  end

  def handle_call(:standby_tv, _from, state) do
    {:reply, ok_or_closed(Native.standby_tv(state.native)), state}
  end

  def handle_call(:volume_up, _from, state) do
    {:reply, ok_or_closed(Native.volume_up(state.native)), state}
  end

  def handle_call(:volume_down, _from, state) do
    {:reply, ok_or_closed(Native.volume_down(state.native)), state}
  end

  def handle_call(:mute, _from, state) do
    {:reply, ok_or_closed(Native.mute(state.native)), state}
  end

  def handle_call(:audio_system_present, _from, state) do
    {:reply, Native.audio_system_present(state.native), state}
  end

  def handle_call(:tv_vendor_id, _from, state) do
    {:reply, {:ok, Native.tv_vendor_id(state.native)}, state}
  end

  def handle_call(:active, _from, state), do: {:reply, Native.active(state.native), state}
  def handle_call(:osd_name, _from, state), do: {:reply, Native.osd_name(state.native), state}

  def handle_call(:state, _from, state) do
    {:reply, State.from_native(Native.state(state.native)), state}
  end

  def handle_call(:close, _from, state) do
    {:stop, :normal, :ok, shut(state)}
  end

  @impl true
  def handle_info({:cec_playback_native, event}, state), do: native_event(event, state)

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case state.pids do
      %{^pid => ^ref} -> {:noreply, %{state | pids: Map.delete(state.pids, pid)}}
      _ -> {:noreply, state}
    end
  end

  # Exits of linked processes other than the parent (which gen_server
  # handles itself, calling terminate/2).
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    shut(state)
    :ok
  end

  defp native_event({:key, code, pressed}, state) do
    key = Key.from_code(code) || code
    notify(state, if(pressed, do: {:key_press, key}, else: {:key_release, key}))
    {:noreply, state}
  end

  defp native_event({:error, error}, state) do
    error = Error.from_native(error)
    notify(state, {:error, error})
    {:noreply, Map.put(state, :error, error)}
  end

  # The device thread has stopped by itself (after an error): release the
  # adapter and stop. The error is the exit reason, so that a supervisor
  # restarts a :transient child.
  defp native_event(:closed, %{native: native} = state) when native != nil do
    reason =
      case state do
        %{error: error} -> error
        _ -> :normal
      end

    {:stop, reason, shut(state)}
  end

  defp native_event(:closed, state), do: {:noreply, state}

  defp native_event(event, state) when is_atom(event) do
    notify(state, event)
    {:noreply, state}
  end

  # Closes the adapter (waiting for the device thread) and sends :closed,
  # once.
  defp shut(%{native: nil} = state), do: state

  defp shut(state) do
    Native.close(state.native)
    notify(state, :closed)
    %{state | native: nil}
  end

  defp ok_or_closed(true), do: :ok
  defp ok_or_closed(false), do: {:error, Error.closed()}

  defp add_subscriber(state, pid) when is_pid(pid) do
    if Map.has_key?(state.pids, pid) do
      state
    else
      %{state | pids: Map.put(state.pids, pid, Process.monitor(pid))}
    end
  end

  defp add_subscriber(state, name) when is_atom(name) and name != nil do
    if name in state.names, do: state, else: %{state | names: state.names ++ [name]}
  end

  defp add_subscriber(_state, other) do
    raise ArgumentError,
          "CecPlayback: a :subscriber is a pid or a registered name, got: #{inspect(other)}"
  end

  defp notify(state, event) do
    message = {:cec_playback, self(), event}
    Enum.each(state.pids, fn {pid, _ref} -> send(pid, message) end)

    Enum.each(state.names, fn name ->
      if pid = Process.whereis(name), do: send(pid, message)
    end)
  end
end
