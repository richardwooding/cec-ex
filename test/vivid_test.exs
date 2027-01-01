defmodule CecPlayback.VividTest do
  # Integration tests against real kernel CEC adapters: the vivid test
  # driver's virtual HDMI input (acting as the TV, 0.0.0.0) wired to its HDMI
  # output (the device under test, 1.0.0.0). See "Testing against vivid" in
  # the README. The TV is the test NIF's vivid TV (raw ioctls, ported from
  # cec-rs's src/vivid_tests.rs).
  #
  # Tagged :vivid, and excluded unless CEC_TEST_TV and CEC_TEST_PLAYBACK name
  # the two CEC nodes (test/test_helper.exs; CEC_TEST_REQUIRE=1 makes that a
  # failure, for CI). The :hotplug tests also need CEC_TEST_VIDEO (the
  # input's capture node) and CEC_TEST_CONNECT (the value of its
  # is_connected_to control that connects the output); CEC_TEST_CTRL
  # overrides the control id (default 0x00f0f071).
  use ExUnit.Case, async: false

  import CecPlayback.TestHelpers

  alias CecPlayback.{Key, Native, State, Vendor}

  @moduletag :vivid
  @moduletag :capture_log

  @tv 0
  @playback 4
  @audio_system 5
  @broadcast 15
  # The bus is slow (~100 ms a frame): how long to wait for anything that
  # should happen "now".
  @timeout 5000
  @adapter_osd_name "vivid adapter"
  @disconnect 1

  defp env(name), do: System.get_env(name)

  defp hotplug do
    with video when video not in [nil, ""] <- env("CEC_TEST_VIDEO"),
         connect when connect not in [nil, ""] <- env("CEC_TEST_CONNECT") do
      ctrl = (env("CEC_TEST_CTRL") || "0x00f0f071") |> String.replace_prefix("0x", "")
      %{video: video, ctrl: String.to_integer(ctrl, 16), connect: String.to_integer(connect)}
    else
      _ -> nil
    end
  end

  defp set_connected(value) do
    case hotplug() do
      nil -> :ok
      %{video: video, ctrl: ctrl} -> :ok = Native.vivid_set_control(video, ctrl, value)
    end
  end

  defp connect, do: if(h = hotplug(), do: set_connected(h.connect), else: :ok)

  setup do
    # A failed hotplug test could have left the output unplugged.
    connect()
    on_exit(&connect/0)
    :ok
  end

  ## The TV side, with helpers modelled on cec-rs's vivid tests.

  # With audio_system, the TV adapter also claims logical address 5 as an
  # audio system. With a vendor ID, the TV claims its address with it (so
  # its kernel answers <Give Device Vendor ID>), and claims it again
  # without one when the test is done, so later tests find a plain TV.
  defp tv_open(audio_system \\ false, vendor \\ nil) do
    path = env("CEC_TEST_TV")

    case Native.vivid_open(path, audio_system, vendor) do
      {:error, reason} ->
        flunk("vivid TV: #{reason}")

      tv ->
        on_exit(fn -> tv_close(tv, path, vendor) end)
        tv
    end
  end

  defp tv_close(tv, _path, nil), do: Native.vivid_close(tv)

  defp tv_close(tv, path, _vendor) do
    Native.vivid_close(tv)
    path |> Native.vivid_open(false, nil) |> Native.vivid_close()
  end

  defp tv_open_vendor(vendor), do: tv_open(false, vendor)

  defp tv_send(tv, op, to, operands \\ <<>>), do: tv_send_from(tv, @tv, op, to, operands)

  defp tv_send_from(tv, from, op, to, operands) do
    f = frame(from, to, op, operands)
    assert Native.vivid_transmit(tv, f) == true, "TV: #{hex(f)} was not acked"
  end

  # Waits for a message with opcode `op` from `from` to `to`, skipping
  # anything else; returns its operands.
  defp tv_expect(tv, from, to, op) do
    deadline = System.monotonic_time(:millisecond) + @timeout
    tv_expect(tv, <<from::4, to::4>>, op(op), deadline, [])
  end

  defp tv_expect(tv, header, op, deadline, skipped) do
    left = deadline - System.monotonic_time(:millisecond)
    m = if left > 0, do: Native.vivid_recv(tv, left)

    case m do
      nil ->
        flunk(
          "TV: no opcode #{op} #{inspect(header)} within #{@timeout} ms; saw #{inspect(Enum.reverse(skipped))}"
        )

      <<^header::binary-1, ^op, operands::binary>> ->
        operands

      other ->
        tv_expect(tv, header, op, deadline, [hex(other) | skipped])
    end
  end

  # Discards whatever has arrived so far.
  defp tv_drain(tv) do
    if Native.vivid_recv(tv, 0), do: tv_drain(tv), else: :ok
  end

  # Waits for a frame for which `pred` is true, skipping anything else;
  # returns it.
  defp tv_expect_where(tv, what, pred) do
    deadline = System.monotonic_time(:millisecond) + @timeout
    tv_expect_where(tv, what, pred, deadline, [])
  end

  defp tv_expect_where(tv, what, pred, deadline, skipped) do
    left = deadline - System.monotonic_time(:millisecond)
    m = if left > 0, do: Native.vivid_recv(tv, left)

    cond do
      m == nil ->
        flunk("TV: no #{what} within #{@timeout} ms; saw #{inspect(Enum.reverse(skipped))}")

      pred.(m) ->
        m

      true ->
        tv_expect_where(tv, what, pred, deadline, [hex(m) | skipped])
    end
  end

  # Waits until the device (at logical address `at`) has handled everything
  # sent before now.
  defp tv_sync(tv, at \\ @playback) do
    tv_drain(tv)
    tv_send(tv, :give_device_power_status, at)
    tv_expect(tv, at, @tv, :report_power_status)
  end

  defp hex(f),
    do:
      f
      |> :binary.bin_to_list()
      |> Enum.map_join(":", &String.pad_leading(Integer.to_string(&1, 16), 2, "0"))

  defp start_device(opts \\ []) do
    spec =
      {CecPlayback,
       [path: env("CEC_TEST_PLAYBACK"), osd_name: @adapter_osd_name, subscriber: self()] ++ opts}

    start_supervised!(Supervisor.child_spec(spec, id: make_ref()))
  end

  defp start(opts \\ []) do
    tv = tv_open()
    cec = start_device(opts)
    assert_receive {:cec_playback, ^cec, :connected}, @timeout
    tv_drain(tv)
    {tv, cec}
  end

  ## Tests

  test "claims a playback address and reports connected" do
    {_tv, cec} = start()

    assert CecPlayback.state(cec) == %State{
             connected: true,
             physical_address: {1, 0, 0, 0},
             logical_address: @playback
           }

    assert CecPlayback.osd_name(cec) == @adapter_osd_name
  end

  test "answers the TV: OSD name (from the adapter), power, menu, physical address" do
    {tv, _cec} = start()
    # The kernel answers <Give OSD Name> itself with the adapter's name, and
    # doesn't pass the query on: exactly one reply.
    tv_send(tv, :give_osd_name, @playback)
    tv_send(tv, :give_device_power_status, @playback)
    assert collect_names(tv, []) == [@adapter_osd_name]

    tv_send(tv, :menu_request, @playback, <<0x02>>)
    assert tv_expect(tv, @playback, @tv, :menu_status) == <<0x00>>, "menu: activated"

    tv_send(tv, :give_physical_addr, @playback)
    assert tv_expect(tv, @playback, @broadcast, :report_physical_addr) == <<0x10, 0x00, 0x04>>
  end

  # The <Set OSD Name> replies until <Report Power Status> (which must say on).
  defp collect_names(tv, names) do
    case Native.vivid_recv(tv, @timeout) do
      nil ->
        flunk("no <Report Power Status>")

      <<@playback::4, _::4, 0x47, name::binary>> ->
        collect_names(tv, [name | names])

      <<@playback::4, _::4, 0x90, status::binary>> ->
        assert status == <<0x00>>, "power status: on"
        Enum.reverse(names)

      _ ->
        collect_names(tv, names)
    end
  end

  test "remote keys" do
    {tv, cec} = start()
    tv_send(tv, :user_control_pressed, @playback, <<Key.code(:up)>>)
    tv_send(tv, :user_control_released, @playback)
    # A different key without a release releases the first.
    tv_send(tv, :user_control_pressed, @playback, <<Key.code(:select)>>)
    tv_send(tv, :user_control_pressed, @playback, <<Key.code(:root_menu)>>)
    tv_send(tv, :user_control_released, @playback)

    assert next_events(cec, 6, @timeout) == [
             {:key_press, :up},
             {:key_release, :up},
             {:key_press, :select},
             {:key_release, :select},
             {:key_press, :root_menu},
             {:key_release, :root_menu}
           ]
  end

  test "one_touch_play, then standby_tv without a standby event of our own" do
    {tv, cec} = start()
    :ok = CecPlayback.one_touch_play(cec)
    tv_expect(tv, @playback, @tv, :image_view_on)
    assert tv_expect(tv, @playback, @broadcast, :active_source) == <<0x10, 0x00>>
    assert next_events(cec, 1, @timeout) == [:active_source]
    assert CecPlayback.active?(cec)

    :ok = CecPlayback.standby_tv(cec)
    tv_expect(tv, @playback, @tv, :standby)
    # The kernel reports the result of our own <Standby> on the receive
    # queue; it must not come back as a standby event.
    tv_sync(tv)
    assert flush_events(cec) == [], "standby_tv produced events"
    assert CecPlayback.active?(cec)
  end

  test "wake_tv: One Touch Play on connect" do
    tv = tv_open()
    cec = start_device(wake_tv: true)
    tv_expect(tv, @playback, @tv, :image_view_on)
    assert tv_expect(tv, @playback, @broadcast, :active_source) == <<0x10, 0x00>>
    assert next_events(cec, 2, @timeout) == [:connected, :active_source]
  end

  # Expects the pressed/released pair a volume function sends.
  defp expect_volume_key(tv, to, key) do
    assert tv_expect(tv, @playback, to, :user_control_pressed) == <<Key.code(key)>>
    assert tv_expect(tv, @playback, to, :user_control_released) == <<>>
  end

  test "volume keys reach the TV when there is no audio system" do
    {tv, cec} = start()
    refute CecPlayback.audio_system_present?(cec)
    :ok = CecPlayback.volume_up(cec)
    expect_volume_key(tv, @tv, :volume_up)
    :ok = CecPlayback.volume_down(cec)
    expect_volume_key(tv, @tv, :volume_down)
    :ok = CecPlayback.mute(cec)
    expect_volume_key(tv, @tv, :mute)
    # The kernel echoes our own frames; they must not become key events.
    tv_sync(tv)
    assert flush_events(cec) == [], "volume keys produced events"
  end

  test "volume keys reach an audio system that answers on connect" do
    tv = tv_open(true)
    cec = start_device()
    assert_receive {:cec_playback, ^cec, :connected}, @timeout
    tv_expect(tv, @playback, @audio_system, :give_system_audio_mode_status)
    tv_send_from(tv, @audio_system, :system_audio_mode_status, @playback, <<0x01>>)
    tv_sync(tv)
    assert CecPlayback.audio_system_present?(cec)
    :ok = CecPlayback.volume_up(cec)
    expect_volume_key(tv, @audio_system, :volume_up)
    :ok = CecPlayback.mute(cec)
    expect_volume_key(tv, @audio_system, :mute)
  end

  test "standby from the TV, directed and broadcast" do
    {tv, cec} = start()
    tv_send(tv, :standby, @playback)
    tv_send(tv, :standby, @broadcast)
    assert next_events(cec, 2, @timeout) == [:standby, :standby]
  end

  test "active source tracking" do
    {tv, cec} = start()
    tv_send(tv, :set_stream_path, @broadcast, <<0x10, 0x00>>)
    assert next_events(cec, 1, @timeout) == [:active_source]
    assert tv_expect(tv, @playback, @broadcast, :active_source) == <<0x10, 0x00>>
    assert CecPlayback.active?(cec)

    tv_send(tv, :active_source, @broadcast, <<0x20, 0x00>>)
    tv_send(tv, :routing_change, @broadcast, <<0x20, 0x00, 0x10, 0x00>>)
    tv_send(tv, :routing_change, @broadcast, <<0x10, 0x00, 0x30, 0x00>>)
    assert next_events(cec, 3, @timeout) == [:inactive_source, :active_source, :inactive_source]
    refute CecPlayback.active?(cec)

    # <Request Active Source> is only answered while active.
    tv_drain(tv)
    tv_send(tv, :set_stream_path, @broadcast, <<0x10, 0x00>>)
    tv_expect(tv, @playback, @broadcast, :active_source)
    tv_send(tv, :request_active_source, @broadcast)
    assert tv_expect(tv, @playback, @broadcast, :active_source) == <<0x10, 0x00>>
  end

  test "close stops within ~250 ms, sends :closed, and releases the adapter" do
    {_tv, cec} = start()
    {us, :ok} = :timer.tc(fn -> CecPlayback.close(cec) end)
    assert us < 600_000, "close took #{div(us, 1000)} ms"
    assert flush_events(cec) == [:closed]
    refute Process.alive?(cec)
    assert :ok = CecPlayback.close(cec)

    # The fd is closed: the adapter can be opened and claimed again.
    again = start_device()
    assert_receive {:cec_playback, ^again, :connected}, @timeout
    assert CecPlayback.logical_address(again) == @playback
  end

  test "a killed device process still releases the adapter (NIF resource cleanup)" do
    {_tv, cec} = start()
    ref = Process.monitor(cec)
    Process.exit(cec, :kill)
    assert_receive {:DOWN, ^ref, :process, ^cec, :killed}

    {:ok, again} =
      eventually(
        fn ->
          case CecPlayback.start(
                 path: env("CEC_TEST_PLAYBACK"),
                 osd_name: @adapter_osd_name,
                 subscriber: self()
               ) do
            {:ok, pid} -> {:ok, pid}
            {:error, %CecPlayback.Error{errno: :ebusy}} -> nil
          end
        end,
        @timeout,
        "the adapter to be released"
      )

    assert_receive {:cec_playback, ^again, :connected}, @timeout
    :ok = CecPlayback.close(again)
  end

  @tag :hotplug
  test "hotplug: disconnected and connected" do
    {_tv, cec} = start()
    set_connected(@disconnect)
    assert next_events(cec, 1, @timeout) == [:disconnected]
    refute CecPlayback.connected?(cec)
    assert CecPlayback.physical_address(cec) == nil
    assert CecPlayback.read_phys_addr(env("CEC_TEST_PLAYBACK")) == {:ok, nil}
    connect()
    assert next_events(cec, 1, @timeout) == [:connected]
    assert CecPlayback.physical_address(cec) == {1, 0, 0, 0}
    assert CecPlayback.logical_address(cec) == @playback
    assert CecPlayback.read_phys_addr(env("CEC_TEST_PLAYBACK")) == {:ok, {1, 0, 0, 0}}
  end

  # The unplugged case is in the hotplug test, which waits for the link to
  # settle after replugging.
  test "read_phys_addr reads both sides without claiming anything" do
    _tv = tv_open()
    playback = env("CEC_TEST_PLAYBACK")
    # Earlier tests leave the playback adapter with an address claimed.
    :ok = Native.vivid_clear_log_addrs(playback)
    assert Native.vivid_log_addr_mask(playback) == 0
    assert CecPlayback.read_phys_addr(env("CEC_TEST_TV")) == {:ok, {0, 0, 0, 0}}
    assert CecPlayback.read_phys_addr(playback) == {:ok, {1, 0, 0, 0}}
    assert Native.vivid_log_addr_mask(playback) == 0, "read_phys_addr claimed a logical address"
  end

  @tag :hotplug
  test "open while unplugged, connected once plugged in" do
    set_connected(@disconnect)
    cec = start_device()
    assert CecPlayback.physical_address(cec) == nil
    connect()
    assert_receive {:cec_playback, ^cec, :connected}, @timeout
    assert CecPlayback.physical_address(cec) == {1, 0, 0, 0}
  end

  ## TV brands: the Go library's vivid_vendor_linux_test.go. The TV
  ## emulator claims its address with a vendor ID, so the kernel on the TV's
  ## adapter answers the device's <Give Device Vendor ID> with it.

  @restore_timeout 10_000
  @caps <<0x10, 0x02, 0xFF, 0xFF, 0x00, 0x05, 0x05, 0x45, 0x55, 0x5C, 0x58, 0x32>>

  defp start_vendor(vendor, opts \\ []) do
    tv = tv_open_vendor(vendor)
    cec = start_device(opts)
    assert_receive {:cec_playback, ^cec, :connected}, @timeout
    {tv, cec}
  end

  # Waits until the device has learned the TV's vendor ID.
  defp wait_tv_vendor(cec, want) do
    got =
      eventually(
        fn ->
          {:ok, vendor} = CecPlayback.tv_vendor_id(cec)
          vendor
        end,
        @timeout,
        "the TV's vendor ID"
      )

    assert got == want,
           "tv_vendor_id: #{Integer.to_string(got, 16)}, want #{Integer.to_string(want, 16)}"
  end

  test "TV vendor: learned on connect" do
    {tv, cec} = start_vendor(Vendor.lg())
    wait_tv_vendor(cec, Vendor.lg())
    tv_sync(tv)
  end

  # With no vendor ID the TV's kernel feature-aborts the query, and the
  # vendor stays unknown.
  test "TV vendor: unknown with a TV that has none" do
    {tv, cec} = start()
    # The query and the TV kernel's Feature Abort are both done by the
    # time a second round trip completes.
    tv_sync(tv)
    tv_sync(tv)
    assert CecPlayback.tv_vendor_id(cec) == {:ok, nil}
  end

  test "Toshiba: Top Menu and DVD Menu" do
    {tv, cec} = start_vendor(Vendor.toshiba())

    for {code, key} <- [{0x10, :media_top_menu}, {0x11, :media_context_menu}] do
      tv_send(tv, :vendor_command_with_id, @playback, <<0x00, 0x00, 0x39, 0x44, code>>)
      assert next_events(cec, 1, @timeout) == [{:key_press, key}]
      tv_send(tv, :vendor_command_with_id, @playback, <<0x00, 0x00, 0x39, 0x45>>)
      assert next_events(cec, 1, @timeout) == [{:key_release, key}]
    end
  end

  test "LG SimpLink: init, connect, power on" do
    {tv, cec} = start_vendor(Vendor.lg())
    wait_tv_vendor(cec, Vendor.lg())
    tv_drain(tv)

    tv_send(tv, :vendor_command, @playback, <<0x01>>)
    assert tv_expect(tv, @playback, @tv, :vendor_command) == <<0x02, 0x05>>, "SimpLink init ack"

    tv_send(tv, :vendor_command, @playback, <<0x04, 0x01>>)

    assert tv_expect(tv, @playback, @tv, :vendor_command) == <<0x05, 0x01>>,
           "SimpLink device mode"

    tv_send(tv, :vendor_command, @playback, <<0x03, 0x00>>)

    assert tv_expect(tv, @playback, @broadcast, :active_source) == <<0x10, 0x00>>,
           "Active Source after power on"

    assert next_events(cec, 1, @timeout) == [:active_source]
  end

  test "Panasonic: capabilities on request and on power-up" do
    {tv, cec} = start_vendor(Vendor.panasonic())
    wait_tv_vendor(cec, Vendor.panasonic())
    tv_drain(tv)

    tv_send(tv, :vendor_command, @playback, <<0x10, 0x01, 0x05>>)
    assert tv_expect(tv, @playback, @tv, :vendor_command) == @caps, "Panasonic capabilities"

    tv_send(tv, :vendor_command_with_id, @broadcast, <<0x00, 0x80, 0x45, 0x20, 0x00>>)

    assert tv_expect(tv, @playback, @tv, :vendor_command) == @caps,
           "Panasonic capabilities after power-up"
  end

  # With a TV of another brand the same vendor commands get no answer.
  test "vendor commands are ignored for a Samsung TV" do
    {tv, cec} = start_vendor(Vendor.samsung())
    wait_tv_vendor(cec, Vendor.samsung())
    tv_drain(tv)

    tv_send(tv, :vendor_command, @playback, <<0x01>>)
    tv_send(tv, :vendor_command, @playback, <<0x10, 0x01, 0x05>>)
    tv_send(tv, :give_device_power_status, @playback)

    tv_expect_where(tv, "Report Power Status (sync)", fn
      <<@playback::4, @tv::4, op, _::binary>> = m when op in [0x89, 0x00] ->
        flunk("answered a vendor command for a Samsung TV: #{hex(m)}")

      <<@playback::4, @tv::4, 0x90, _::binary>> ->
        true

      _ ->
        false
    end)
  end

  # match_tv_vendor: the playback adapter re-claims its address with the
  # TV's vendor ID, which the kernel then broadcasts, without the device
  # reporting a disconnect.
  test "match_tv_vendor re-claims with the TV's vendor ID" do
    playback = env("CEC_TEST_PLAYBACK")
    {tv, cec} = start_vendor(Vendor.lg(), match_tv_vendor: true)

    # Afterwards, put the playback adapter back at logical address 4 with no
    # vendor ID (Go's restorePlayback). It retries EBUSY, so it also copes
    # with the device still shutting down. on_exit callbacks run in reverse
    # order, so registering this after start_vendor runs it before the TV
    # claims its address again without a vendor ID; the other way round,
    # the TV's next claim of 0 falls back to 14 (cec-rs found the same).
    on_exit(fn ->
      :ok = Native.vivid_restore_playback(playback, @adapter_osd_name, @restore_timeout)
    end)

    # The kernel broadcasts <Device Vendor ID> once it has claimed the
    # address again. vivid may hand out the next playback address (8) on a
    # claim made right after 4 was dropped.
    m =
      tv_expect_where(tv, "Device Vendor ID from the playback device", fn
        <<from::4, @broadcast::4, 0x87, 0x00, 0xE0, 0x91>> -> from != @tv
        _ -> false
      end)

    <<at::4, _::4, _::binary>> = m
    assert Native.vivid_log_addrs(playback) == {Vendor.lg(), [at]}

    # The device carries on at its (possibly new) address.
    eventually(
      fn -> CecPlayback.logical_address(cec) == at end,
      @timeout,
      "logical address #{at}"
    )

    tv_sync(tv, at)
    events = flush_events(cec)
    refute :disconnected in events, "the re-claim reported :disconnected: #{inspect(events)}"
    refute :connected in events, "the re-claim reported :connected: #{inspect(events)}"
    assert CecPlayback.tv_vendor_id(cec) == {:ok, Vendor.lg()}

    # And the LG handshake now reaches it.
    tv_send(tv, :vendor_command, at, <<0x01>>)
    assert tv_expect(tv, at, @tv, :vendor_command) == <<0x02, 0x05>>, "SimpLink init ack"
  end
end
