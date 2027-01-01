defmodule CecPlaybackTest do
  # Unit tests: the whole stack (GenServer, NIF, device thread and
  # cec-playback's Device) against a scripted mock bus from the test build
  # of the NIF.
  use ExUnit.Case, async: true

  # Failure tests log adapter errors and crashed processes.
  @moduletag :capture_log

  import CecPlayback.TestHelpers

  alias CecPlayback.{Error, Key, Native, State}

  @tv 0
  @playback 4
  @audio_system 5
  @broadcast 15

  # A mock bus and a device on it, with the test process subscribed. Once
  # connected, the device asks the audio system for its status and the TV
  # for its vendor ID; this waits for those and (without :wake_tv, whose
  # frames come first) clears them.
  defp setup_device(opts \\ []) do
    {connect, opts} = Keyword.pop(opts, :connect, true)
    {bus, path} = Native.mock_new()
    spec = {CecPlayback, [path: path, subscriber: self()] ++ opts}
    cec = start_supervised!(Supervisor.child_spec(spec, id: make_ref()))

    if connect do
      :ok = Native.mock_set_state(bus, 0x1000, @playback)
      assert_receive {:cec_playback, ^cec, :connected}, 2000

      eventually(
        fn -> Enum.member?(Native.mock_transmitted(bus), give_vendor_id()) end,
        2000,
        "vendor ID query"
      )

      unless opts[:wake_tv], do: Native.mock_clear_transmitted(bus)
    end

    {bus, cec}
  end

  defp give_audio_status, do: frame(@playback, @audio_system, :give_system_audio_mode_status)
  defp give_vendor_id, do: frame(@playback, @tv, :give_device_vendor_id)

  defp transmitted(bus, n) do
    eventually(
      fn ->
        sent = Native.mock_transmitted(bus)
        length(sent) >= n && sent
      end,
      2000,
      "#{n} transmitted frames"
    )
  end

  # Waits until the device has processed everything delivered so far: it
  # handles messages in order, so once it answers a fresh power status
  # query it has seen all earlier ones.
  defp sync(bus) do
    Native.mock_clear_transmitted(bus)
    Native.mock_deliver(bus, frame(@tv, @playback, :give_device_power_status))

    eventually(
      fn -> Enum.any?(Native.mock_transmitted(bus), &match?(<<_, 0x90, _::binary>>, &1)) end,
      2000,
      "power status reply"
    )

    Native.mock_clear_transmitted(bus)
  end

  describe "open" do
    test "a missing node is an :io error with errno :enoent" do
      assert {:error, %Error{} = error} = CecPlayback.start(path: "mock:999999")
      assert error.code == :io
      assert error.errno == :enoent
      assert error.syscall == "open"
      assert error.message =~ ~r/^cec: open: /
      assert Exception.message(error) == error.message
    end

    test "start_link returns the error to a caller that traps exits" do
      # As with any GenServer, a caller that doesn't trap exits gets the
      # exit signal too.
      Process.flag(:trap_exit, true)
      assert {:error, %Error{errno: :enoent}} = CecPlayback.start_link(path: "mock:999999")
    end

    test "a second open of the same adapter fails with :ebusy until the first closes" do
      {_bus, path} = Native.mock_new()
      {:ok, cec} = CecPlayback.start(path: path)
      assert {:error, %Error{code: :io, errno: :ebusy}} = CecPlayback.start(path: path)
      :ok = CecPlayback.close(cec)
      assert {:ok, again} = CecPlayback.start(path: path)
      :ok = CecPlayback.close(again)
    end

    test "a real path on #{:os.type() |> elem(1)}" do
      assert {:error, %Error{} = error} = CecPlayback.start(path: "/dev/cec-does-not-exist")

      case :os.type() do
        {:unix, :linux} ->
          assert error.code == :io
          assert error.errno == :enoent

        _ ->
          assert error.code == :unsupported
          assert error.message == "cec: only supported on Linux"
      end
    end

    test "invalid options are rejected" do
      Process.flag(:trap_exit, true)
      assert {:error, {%ArgumentError{}, _}} = CecPlayback.start(path: :nope)
      assert {:error, {%ArgumentError{}, _}} = CecPlayback.start(path: "mock:1", subscriber: "x")

      assert {:error, {%ArgumentError{message: message}, _}} =
               CecPlayback.start(path: "mock:1", volume_target: :soundbar)

      assert message =~ ":volume_target"

      assert {:error, {%ArgumentError{message: message}, _}} =
               CecPlayback.start(path: "mock:1", match_tv_vendor: "yes")

      assert message =~ ":match_tv_vendor"
      # The NIF checks it too.
      assert_raise ArgumentError, fn ->
        Native.open("mock:1", "", false, :soundbar, false, self())
      end
    end

    test "connected, addresses and OSD name" do
      {_bus, cec} = setup_device(osd_name: "Living room")

      assert CecPlayback.state(cec) == %State{
               connected: true,
               physical_address: {1, 0, 0, 0},
               logical_address: 4
             }

      assert CecPlayback.connected?(cec)
      assert CecPlayback.physical_address(cec) == {1, 0, 0, 0}
      assert CecPlayback.logical_address(cec) == 4
      assert CecPlayback.osd_name(cec) == "Living room"
      refute CecPlayback.active?(cec)
      assert flush_events(cec) == []
    end

    test "not connected until the adapter has addresses" do
      {_bus, cec} = setup_device(connect: false)
      Process.sleep(50)
      assert flush_events(cec) == []
      assert CecPlayback.state(cec) == %State{connected: false}
      assert CecPlayback.physical_address(cec) == nil
      assert CecPlayback.logical_address(cec) == nil
    end

    test "a device already connected at open reports :connected to a :subscriber" do
      {bus, path} = Native.mock_new()
      :ok = Native.mock_set_state(bus, 0x2100, 8)
      cec = start_supervised!({CecPlayback, path: path, subscriber: self()})
      assert_receive {:cec_playback, ^cec, :connected}, 2000
      assert CecPlayback.physical_address(cec) == {2, 1, 0, 0}
      assert CecPlayback.logical_address(cec) == 8
    end

    test "OSD name: default and truncation" do
      {_bus, a} = setup_device(connect: false)
      assert CecPlayback.osd_name(a) == "Linux"
      {bus, b} = setup_device(osd_name: "Living room TV box", connect: false)
      assert CecPlayback.osd_name(b) == "Living room TV"
      assert Native.mock_osd_name(bus) == "Living room TV"
    end

    test "answers <Give OSD Name>, power status and menu request" do
      {bus, _cec} = setup_device(osd_name: "Kiosk")
      Native.mock_deliver(bus, frame(@tv, @playback, :give_osd_name))
      Native.mock_deliver(bus, frame(@tv, @playback, :give_device_power_status))
      Native.mock_deliver(bus, frame(@tv, @playback, :menu_request, [0x02]))

      assert transmitted(bus, 3) == [
               frame(@playback, @tv, :set_osd_name, "Kiosk"),
               frame(@playback, @tv, :report_power_status, [0x00]),
               frame(@playback, @tv, :menu_status, [0x00])
             ]
    end

    test "feature-aborts unknown directed opcodes" do
      {bus, _cec} = setup_device()
      Native.mock_deliver(bus, frame(@tv, @playback, 0x05))
      assert transmitted(bus, 1) == [frame(@playback, @tv, :feature_abort, [0x05, 0x00])]
    end
  end

  describe "read_phys_addr" do
    test "a missing node on #{:os.type() |> elem(1)}" do
      assert {:error, %Error{} = error} = CecPlayback.read_phys_addr("/dev/cec-does-not-exist")

      case :os.type() do
        {:unix, :linux} ->
          assert error.code == :io
          assert error.errno == :enoent
          assert error.syscall == "open"
          assert error.message =~ ~r/^cec: open: /

        _ ->
          assert error.code == :unsupported
          assert error.message == "cec: only supported on Linux"
      end
    end

    if match?({:unix, :linux}, :os.type()) do
      test "a node that is not a CEC device" do
        assert {:error, %Error{code: :io, errno: :enotty, syscall: "read physical address"} = e} =
                 CecPlayback.read_phys_addr("/dev/null")

        assert e.message =~ ~r/^cec: read physical address: /
      end
    end

    test "the native address as a tuple, nil for none" do
      assert State.physical_address_from_native(0x1000) == {1, 0, 0, 0}
      assert State.physical_address_from_native(0x0000) == {0, 0, 0, 0}
      assert State.physical_address_from_native(0x1234) == {1, 2, 3, 4}
      assert State.physical_address_from_native(nil) == nil
    end
  end

  describe "keys" do
    test "press and release" do
      {bus, cec} = setup_device()
      Native.mock_deliver(bus, frame(@tv, @playback, :user_control_pressed, [Key.code(:up)]))
      Native.mock_deliver(bus, frame(@tv, @playback, :user_control_released))
      assert next_events(cec, 2) == [{:key_press, :up}, {:key_release, :up}]
    end

    test "a different key without a release releases the first" do
      {bus, cec} = setup_device()
      Native.mock_deliver(bus, frame(@tv, @playback, :user_control_pressed, [Key.code(:select)]))
      Native.mock_deliver(bus, frame(@tv, @playback, :user_control_pressed, [Key.code(:down)]))
      Native.mock_deliver(bus, frame(@tv, @playback, :user_control_released))

      assert next_events(cec, 4) == [
               {:key_press, :select},
               {:key_release, :select},
               {:key_press, :down},
               {:key_release, :down}
             ]
    end

    test "a code without a name arrives as the integer" do
      {bus, cec} = setup_device()
      Native.mock_deliver(bus, frame(@tv, @playback, :user_control_pressed, [0xEE]))
      assert next_events(cec, 1) == [{:key_press, 0xEE}]
    end

    test "digits and keys whose names start with a digit" do
      {bus, cec} = setup_device()
      Native.mock_deliver(bus, frame(@tv, @playback, :user_control_pressed, [0x20]))
      Native.mock_deliver(bus, frame(@tv, @playback, :user_control_pressed, [0x5A]))
      Native.mock_deliver(bus, frame(@tv, @playback, :user_control_released))

      assert next_events(cec, 4) == [
               {:key_press, :digit_0},
               {:key_release, :digit_0},
               {:key_press, :three_d_mode},
               {:key_release, :three_d_mode}
             ]
    end
  end

  describe "commands" do
    test "one_touch_play wakes the TV, announces the active source and sends :active_source" do
      {bus, cec} = setup_device()
      assert :ok = CecPlayback.one_touch_play(cec)

      assert transmitted(bus, 2) == [
               frame(@playback, @tv, :image_view_on),
               frame(@playback, @broadcast, :active_source, [0x10, 0x00])
             ]

      assert_receive {:cec_playback, ^cec, :active_source}
      assert CecPlayback.active?(cec)
    end

    test "standby_tv sends <Standby> and no event" do
      {bus, cec} = setup_device()
      :ok = CecPlayback.one_touch_play(cec)
      assert_receive {:cec_playback, ^cec, :active_source}
      Native.mock_clear_transmitted(bus)
      assert :ok = CecPlayback.standby_tv(cec)
      assert transmitted(bus, 1) == [frame(@playback, @tv, :standby)]
      sync(bus)
      assert flush_events(cec) == []
      assert CecPlayback.active?(cec)
    end

    test "wake_tv: One Touch Play on connect" do
      {bus, cec} = setup_device(wake_tv: true)

      assert transmitted(bus, 4) == [
               frame(@playback, @tv, :image_view_on),
               frame(@playback, @broadcast, :active_source, [0x10, 0x00]),
               give_audio_status(),
               give_vendor_id()
             ]

      assert next_events(cec, 1) == [:active_source]
      assert CecPlayback.active?(cec)
    end
  end

  describe "volume" do
    # The pressed/released pair a volume function sends.
    defp key_frames(to, key) do
      [
        frame(@playback, to, :user_control_pressed, [Key.code(key)]),
        frame(@playback, to, :user_control_released)
      ]
    end

    test "exact frames for each function, to the TV with no audio system" do
      {bus, cec} = setup_device()
      refute CecPlayback.audio_system_present?(cec)
      assert :ok = CecPlayback.volume_up(cec)
      assert :ok = CecPlayback.volume_down(cec)
      assert :ok = CecPlayback.mute(cec)

      assert transmitted(bus, 6) ==
               key_frames(@tv, :volume_up) ++
                 key_frames(@tv, :volume_down) ++ key_frames(@tv, :mute)

      assert [<<0x40, 0x44, 0x41>>, <<0x40, 0x45>> | _] = Native.mock_transmitted(bus)
      sync(bus)
      assert flush_events(cec) == [], "volume keys produced events"
    end

    test "auto: to the audio system once a message from address 5 arrives" do
      for msg <- [
            frame(@audio_system, @playback, :system_audio_mode_status, [0x01]),
            frame(@audio_system, @broadcast, :report_physical_addr, [0x20, 0x00, 0x05]),
            frame(@audio_system, @broadcast, :set_system_audio_mode, [0x01]),
            frame(@audio_system, @broadcast, :active_source, [0x20, 0x00])
          ] do
        {bus, cec} = setup_device()
        Native.mock_deliver(bus, msg)
        sync(bus)
        assert CecPlayback.audio_system_present?(cec), "after #{inspect(msg)}"
        :ok = CecPlayback.mute(cec)
        assert transmitted(bus, 2) == key_frames(@audio_system, :mute), "after #{inspect(msg)}"
      end
    end

    test "asks the audio system for its status on each connect" do
      {bus, cec} = setup_device(connect: false)
      :ok = Native.mock_set_state(bus, 0x1000, @playback)
      assert next_events(cec, 1) == [:connected]
      assert transmitted(bus, 2) == [give_audio_status(), give_vendor_id()]
      Native.mock_clear_transmitted(bus)
      :ok = Native.mock_set_state(bus, 0xFFFF, 15)
      :ok = Native.mock_set_state(bus, 0x1000, @playback)
      assert next_events(cec, 2) == [:disconnected, :connected]
      assert transmitted(bus, 2) == [give_audio_status(), give_vendor_id()]
    end

    test "disconnect forgets the audio system" do
      {bus, cec} = setup_device()
      Native.mock_deliver(bus, frame(@audio_system, @playback, :system_audio_mode_status, [0x01]))
      sync(bus)
      assert CecPlayback.audio_system_present?(cec)
      :ok = Native.mock_set_state(bus, 0xFFFF, 15)
      assert next_events(cec, 1) == [:disconnected]
      refute CecPlayback.audio_system_present?(cec)
      :ok = Native.mock_set_state(bus, 0x1000, @playback)
      assert next_events(cec, 1) == [:connected]
      sync(bus)
      :ok = CecPlayback.volume_up(cec)
      assert transmitted(bus, 2) == key_frames(@tv, :volume_up)
    end

    test "volume_target: :tv ignores an audio system" do
      {bus, cec} = setup_device(volume_target: :tv)
      Native.mock_deliver(bus, frame(@audio_system, @playback, :system_audio_mode_status, [0x01]))
      sync(bus)
      assert CecPlayback.audio_system_present?(cec)
      :ok = CecPlayback.volume_up(cec)
      assert transmitted(bus, 2) == key_frames(@tv, :volume_up)
    end

    test "volume_target: :audio_system sends to address 5 without having seen one" do
      {bus, cec} = setup_device(volume_target: :audio_system)
      refute CecPlayback.audio_system_present?(cec)
      :ok = CecPlayback.volume_down(cec)
      assert transmitted(bus, 2) == key_frames(@audio_system, :volume_down)
    end

    test "after close: {:error, :closed}" do
      {_bus, cec} = setup_device()
      :ok = CecPlayback.close(cec)
      assert {:error, %Error{code: :closed}} = CecPlayback.volume_up(cec)
      assert {:error, %Error{code: :closed}} = CecPlayback.volume_down(cec)
      assert {:error, %Error{code: :closed}} = CecPlayback.mute(cec)
    end
  end

  describe "state events" do
    test "standby from the TV, directed and broadcast" do
      {bus, cec} = setup_device()
      :ok = CecPlayback.one_touch_play(cec)
      assert_receive {:cec_playback, ^cec, :active_source}
      Native.mock_deliver(bus, frame(@tv, @playback, :standby))
      Native.mock_deliver(bus, frame(@tv, @broadcast, :standby))
      assert next_events(cec, 3) == [:inactive_source, :standby, :standby]
      refute CecPlayback.active?(cec)
    end

    test "active source tracking" do
      {bus, cec} = setup_device()
      Native.mock_deliver(bus, frame(@tv, @broadcast, :set_stream_path, [0x10, 0x00]))
      assert next_events(cec, 1) == [:active_source]
      assert CecPlayback.active?(cec)
      assert transmitted(bus, 1) == [frame(@playback, @broadcast, :active_source, [0x10, 0x00])]

      Native.mock_deliver(bus, frame(@tv, @broadcast, :active_source, [0x20, 0x00]))
      Native.mock_deliver(bus, frame(@tv, @broadcast, :routing_change, [0x20, 0x00, 0x10, 0x00]))
      Native.mock_deliver(bus, frame(@tv, @broadcast, :routing_change, [0x10, 0x00, 0x30, 0x00]))
      assert next_events(cec, 3) == [:inactive_source, :active_source, :inactive_source]
      refute CecPlayback.active?(cec)
    end

    test "disconnect and reconnect" do
      {bus, cec} = setup_device()
      :ok = Native.mock_set_state(bus, 0xFFFF, 15)
      assert next_events(cec, 1) == [:disconnected]
      refute CecPlayback.connected?(cec)
      assert CecPlayback.physical_address(cec) == nil
      :ok = Native.mock_set_state(bus, 0x1000, @playback)
      assert next_events(cec, 1) == [:connected]
    end
  end

  describe "subscribers" do
    test "subscribe and unsubscribe" do
      {bus, cec} = setup_device()
      parent = self()

      other =
        spawn_link(fn ->
          :ok = CecPlayback.subscribe(cec)
          :ok = CecPlayback.subscribe(cec)
          send(parent, :subscribed)
          relay(parent)
        end)

      assert_receive :subscribed
      Native.mock_deliver(bus, frame(@tv, @playback, :standby))
      assert_receive {:cec_playback, ^cec, :standby}
      assert_receive {:relayed, ^other, {:cec_playback, ^cec, :standby}}
      # Subscribing twice delivers once.
      refute_receive {:relayed, ^other, _}, 50

      :ok = CecPlayback.unsubscribe(cec)
      Native.mock_deliver(bus, frame(@tv, @playback, :standby))
      assert_receive {:relayed, ^other, {:cec_playback, ^cec, :standby}}
      refute_received {:cec_playback, ^cec, _}
    end

    test "a subscriber that exits is dropped" do
      {_bus, cec} = setup_device()
      pid = spawn(fn -> Process.sleep(:infinity) end)
      :ok = CecPlayback.subscribe(cec, pid)
      assert Map.has_key?(:sys.get_state(cec).pids, pid)
      Process.exit(pid, :kill)
      eventually(fn -> not Map.has_key?(:sys.get_state(cec).pids, pid) end)
    end

    test "a registered name as :subscriber" do
      name = :"cec_subscriber_#{System.unique_integer([:positive])}"
      Process.register(self(), name)
      {bus, path} = Native.mock_new()
      cec = start_supervised!({CecPlayback, path: path, subscriber: [name]})
      :ok = Native.mock_set_state(bus, 0x1000, @playback)
      assert_receive {:cec_playback, ^cec, :connected}, 2000
    end
  end

  defp relay(parent) do
    receive do
      msg ->
        send(parent, {:relayed, self(), msg})
        relay(parent)
    end
  end

  describe "close and errors" do
    test "close stops the device, sends :closed once, and is idempotent" do
      {_bus, cec} = setup_device()
      ref = Process.monitor(cec)
      {us, :ok} = :timer.tc(fn -> CecPlayback.close(cec) end)
      assert us < 1_000_000, "close took #{div(us, 1000)} ms"
      assert flush_events(cec) == [:closed]
      assert_receive {:DOWN, ^ref, :process, ^cec, :normal}
      assert :ok = CecPlayback.close(cec)
      assert flush_events(cec) == []
      assert {:error, %Error{code: :closed}} = CecPlayback.one_touch_play(cec)
      assert {:error, %Error{code: :closed}} = CecPlayback.standby_tv(cec)
    end

    test "an adapter failure sends {:error, error} then :closed, and exits with the error" do
      {bus, path} = Native.mock_new()
      {:ok, cec} = CecPlayback.start(path: path, subscriber: self())
      ref = Process.monitor(cec)
      Native.mock_fail(bus)
      assert [{:error, %Error{code: :device} = error}, :closed] = next_events(cec, 2)
      assert error.message == "cec: device error"
      assert_receive {:DOWN, ^ref, :process, ^cec, ^error}
      assert :ok = CecPlayback.close(cec)
    end

    test "a supervisor restarts a failed device, which opens the adapter again" do
      {bus, path} = Native.mock_new()
      name = :"cec_#{System.unique_integer([:positive])}"
      start_supervised!({CecPlayback, name: name, path: path})
      first = Process.whereis(name)
      Native.mock_fail(bus)
      second = eventually(fn -> (pid = Process.whereis(name)) && pid != first && pid end)
      assert is_pid(second)
      :ok = Native.mock_set_state(bus, 0x1000, @playback)
      eventually(fn -> CecPlayback.connected?(name) end)
    end

    test "child_spec uses the name as the id" do
      assert %{id: MyCEC, start: {CecPlayback, :start_link, [[name: MyCEC]]}} =
               CecPlayback.child_spec(name: MyCEC)

      assert %{id: :x} = CecPlayback.child_spec(id: :x, name: MyCEC)
      assert %{id: CecPlayback, restart: :transient} = CecPlayback.child_spec([])
    end

    test "when the linked parent exits, the device closes the adapter before exiting" do
      {_bus, path} = Native.mock_new()
      parent = self()

      owner =
        spawn(fn ->
          {:ok, cec} = CecPlayback.start_link(path: path)
          send(parent, {:started, cec})
          Process.sleep(:infinity)
        end)

      assert_receive {:started, cec}
      ref = Process.monitor(cec)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^cec, :killed}, 2000
      # terminate/2 closed it synchronously: it can be opened at once.
      assert {:ok, again} = CecPlayback.start(path: path)
      :ok = CecPlayback.close(again)
    end

    test "a killed device (no terminate) still releases the adapter: the NIF resource cleans up" do
      {_bus, path} = Native.mock_new()
      {:ok, cec} = CecPlayback.start(path: path)
      ref = Process.monitor(cec)
      Process.exit(cec, :kill)
      assert_receive {:DOWN, ^ref, :process, ^cec, :killed}
      # The resource's owner monitor (and its destructor) stop the device
      # thread, which drops the adapter within about 250 ms.
      again =
        eventually(
          fn ->
            case CecPlayback.start(path: path) do
              {:ok, pid} -> pid
              {:error, %Error{errno: :ebusy}} -> nil
            end
          end,
          2000,
          "the adapter to be released"
        )

      :ok = CecPlayback.close(again)
    end

    test "the NIF device thread stops when the resource's owner exits" do
      {_bus, path} = Native.mock_new()
      parent = self()

      pid =
        spawn(fn ->
          {:ok, res} = Native.open(path, "", false, :auto, false, self())
          send(parent, {:opened, res})
          Process.sleep(:infinity)
        end)

      # The test process holds the resource, so it is not garbage-collected:
      # the owner monitor alone must stop the thread.
      assert_receive {:opened, res}
      Process.exit(pid, :kill)
      eventually(fn -> match?({:ok, _}, try_open(path)) end, 2000, "the adapter to be released")
      Native.close(res)
    end
  end

  defp try_open(path) do
    case Native.open(path, "", false, :auto, false, self()) do
      {:ok, res} ->
        Native.close(res)
        {:ok, res}

      error ->
        error
    end
  end
end
