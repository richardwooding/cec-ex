defmodule CecPlayback.VendorTest do
  # TV brands (the Go library's vendor_test.go, and v0.1.5's Samsung test),
  # through the whole stack against the mock bus. The quirks themselves are
  # cec-playback's; these check that the bindings pass them through: the
  # option, the accessor, the key atoms and the frames.
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import CecPlayback.TestHelpers

  alias CecPlayback.{Error, Key, Native, Vendor}

  doctest Vendor

  @tv 0
  @playback 4
  @audio_system 5
  @broadcast 15
  @us [0x10, 0x00]
  @caps [0x10, 0x02, 0xFF, 0xFF, 0x00, 0x05, 0x05, 0x45, 0x55, 0x5C, 0x58, 0x32]
  @sony 0x080046

  # A connected device on a mock bus whose TV has reported `vendor` (none
  # if nil), with the connect traffic and events cleared.
  defp setup_device(vendor, opts \\ []) do
    {bus, path} = Native.mock_new()
    spec = {CecPlayback, [path: path, subscriber: self()] ++ opts}
    cec = start_supervised!(Supervisor.child_spec(spec, id: make_ref()))
    :ok = Native.mock_set_state(bus, 0x1000, @playback)
    assert_receive {:cec_playback, ^cec, :connected}, 2000

    eventually(
      fn -> Enum.member?(Native.mock_transmitted(bus), give_vendor_id()) end,
      2000,
      "vendor ID query"
    )

    if vendor, do: Native.mock_deliver(bus, vendor_frame(vendor))
    sync(bus)
    flush_events(cec)
    {bus, cec}
  end

  defp give_vendor_id, do: frame(@playback, @tv, :give_device_vendor_id)

  # The TV's <Device Vendor ID> broadcast.
  defp vendor_frame(v), do: frame(@tv, @broadcast, :device_vendor_id, <<v::24>>)

  defp deliver(bus, frames), do: Enum.each(frames, &Native.mock_deliver(bus, &1))

  # Waits until the device has handled everything delivered so far (it
  # answers a fresh menu status query after them), and returns what it
  # transmitted before that answer, clearing it. (Not a power status
  # query: LG's SimpLink answers with power status too.)
  defp sync(bus) do
    Native.mock_deliver(bus, frame(@tv, @playback, :menu_request, [0x02]))
    reply = frame(@playback, @tv, :menu_status, [0x00])

    sent =
      eventually(
        fn ->
          sent = Native.mock_transmitted(bus)
          Enum.member?(sent, reply) && sent
        end,
        2000,
        "menu status reply"
      )

    Native.mock_clear_transmitted(bus)
    Enum.take_while(sent, &(&1 != reply))
  end

  defp press(bus, key), do: Native.mock_deliver(bus, pressed(key))
  defp pressed(key), do: frame(@tv, @playback, :user_control_pressed, [Key.code(key)])
  defp release(bus), do: Native.mock_deliver(bus, frame(@tv, @playback, :user_control_released))

  defp toshiba(ops), do: frame(@tv, @playback, :vendor_command_with_id, [0x00, 0x00, 0x39 | ops])

  defp vendor_calls(bus), do: Native.mock_vendor_calls(bus)

  test "the vendor constants are cec-playback's" do
    assert Enum.map(Native.vendor_ids(), fn {name, id} -> {String.to_atom(name), id} end) ==
             Vendor.all()

    assert Vendor.samsung() == 0x0000F0
    assert Vendor.toshiba() == 0x000039
    assert Vendor.philips() == 0x00903E
    assert Vendor.lg() == 0x00E091
    assert Vendor.panasonic() == 0x008045
    assert Vendor.name(Vendor.panasonic()) == :panasonic
    assert Vendor.name(nil) == nil
  end

  test "asks the TV for its vendor ID on connect, after the audio system" do
    {bus, path} = Native.mock_new()
    cec = start_supervised!({CecPlayback, path: path, subscriber: self()})
    :ok = Native.mock_set_state(bus, 0x1000, @playback)
    assert_receive {:cec_playback, ^cec, :connected}, 2000

    assert sync(bus) == [
             frame(@playback, @audio_system, :give_system_audio_mode_status),
             give_vendor_id()
           ]
  end

  test "tv_vendor_id: from the TV only, forgotten on disconnect" do
    {bus, cec} = setup_device(nil)
    assert CecPlayback.tv_vendor_id(cec) == {:ok, nil}
    # From another device: not the TV's.
    Native.mock_deliver(
      bus,
      frame(@audio_system, @broadcast, :device_vendor_id, [0x00, 0xE0, 0x91])
    )

    # Too short.
    Native.mock_deliver(bus, frame(@tv, @broadcast, :device_vendor_id, [0x00, 0xE0]))
    assert sync(bus) == []
    assert CecPlayback.tv_vendor_id(cec) == {:ok, nil}

    # The reply to our query.
    Native.mock_deliver(bus, frame(@tv, @playback, :device_vendor_id, [0x00, 0xE0, 0x91]))
    assert sync(bus) == []
    assert CecPlayback.tv_vendor_id(cec) == {:ok, Vendor.lg()}

    :ok = Native.mock_set_state(bus, 0xFFFF, 15)
    assert next_events(cec, 1) == [:disconnected]
    assert CecPlayback.tv_vendor_id(cec) == {:ok, nil}

    :ok = CecPlayback.close(cec)
    assert {:error, %Error{code: :closed}} = CecPlayback.tv_vendor_id(cec)
  end

  # A Samsung TV sends Return as <Vendor Remote Button Down> 0x91, and
  # sometimes no Up at all.
  test "Samsung: vendor remote buttons are keys" do
    {bus, cec} = setup_device(nil)

    deliver(bus, [
      frame(@tv, @playback, :vendor_remote_button_down, [0x91]),
      frame(@tv, @playback, :vendor_remote_button_up),
      frame(@tv, @playback, :vendor_remote_button_down, [0x91]),
      pressed(:left)
    ])

    assert next_events(cec, 5) == [
             {:key_press, :back},
             {:key_release, :back},
             {:key_press, :back},
             {:key_release, :back},
             {:key_press, :left}
           ]

    assert sync(bus) == [], "vendor remote buttons were answered"
  end

  test "Toshiba: Top Menu and DVD Menu, whatever the TV's vendor" do
    {bus, cec} = setup_device(nil)
    deliver(bus, [toshiba([0x44, 0x10]), toshiba([0x45]), toshiba([0x44, 0x11]), toshiba([0x45])])

    assert next_events(cec, 4) == [
             {:key_press, :media_top_menu},
             {:key_release, :media_top_menu},
             {:key_press, :media_context_menu},
             {:key_release, :media_context_menu}
           ]

    # Other keys, wrong lengths and other vendors' IDs are ignored, and
    # vendor commands are never feature-aborted.
    deliver(bus, [
      toshiba([0x44, 0x01]),
      toshiba([0x44, 0x10, 0x00]),
      toshiba([0x44]),
      toshiba([]),
      frame(@tv, @playback, :vendor_command_with_id, [0x00, 0x00, 0xF0, 0x44, 0x10]),
      frame(@tv, @playback, :vendor_command_with_id, [0x00, 0x80, 0x45, 0x44, 0x10])
    ])

    assert sync(bus) == []
    assert flush_events(cec) == []
  end

  describe "Philips" do
    test "a repeat of a navigation, digit, colour or Exit key is a release and a press" do
      {bus, cec} = setup_device(Vendor.philips())

      for key <- [:up, :left_down, :digit_5, :blue, :f5, :exit] do
        press(bus, key)
        press(bus, key)
        release(bus)

        assert next_events(cec, 4) == [
                 {:key_press, key},
                 {:key_release, key},
                 {:key_press, key},
                 {:key_release, key}
               ],
               "#{key}"
      end

      sync(bus)
      assert flush_events(cec) == []
    end

    test "repeats of other keys are dropped" do
      {bus, cec} = setup_device(Vendor.philips())

      for key <- [:display_info, :play, :root_menu, :back] do
        press(bus, key)
        press(bus, key)
        press(bus, key)
        release(bus)
        sync(bus)
        assert flush_events(cec) == [{:key_press, key}, {:key_release, key}], "#{key}"
      end

      # After a release the same key is a new press.
      press(bus, :play)
      release(bus)
      press(bus, :play)
      release(bus)
      sync(bus)
      assert length(flush_events(cec)) == 4
    end

    test "other TVs keep the plain behaviour: a repeat is another press" do
      for vendor <- [nil, Vendor.samsung(), Vendor.lg()] do
        {bus, cec} = setup_device(vendor)
        Enum.each([:display_info, :display_info, :up, :up], &press(bus, &1))
        sync(bus)

        assert flush_events(cec) == [
                 {:key_press, :display_info},
                 {:key_press, :display_info},
                 {:key_release, :display_info},
                 {:key_press, :up},
                 {:key_press, :up}
               ],
               "vendor #{inspect(vendor)}"
      end
    end
  end

  test "LG SimpLink" do
    {bus, cec} = setup_device(Vendor.lg())

    Native.mock_deliver(bus, frame(@tv, @playback, :vendor_command, [0x01]))
    assert sync(bus) == [frame(@playback, @tv, :vendor_command, [0x02, 0x05])]

    Native.mock_deliver(bus, frame(@tv, @playback, :vendor_command, [0x04, 0x01]))
    assert sync(bus) == [frame(@playback, @tv, :vendor_command, [0x05, 0x01])]

    deliver(bus, [
      frame(@tv, @playback, :vendor_command, [0x0B]),
      frame(@tv, @playback, :vendor_command, [0xA0])
    ])

    assert sync(bus) == [
             frame(@playback, @tv, :report_power_status, [0x00]),
             frame(@playback, @tv, :report_power_status, [0x00])
           ]

    refute CecPlayback.active?(cec)
    Native.mock_deliver(bus, frame(@tv, @playback, :vendor_command, [0x03, 0x00]))
    assert sync(bus) == [frame(@playback, @broadcast, :active_source, @us)]
    assert CecPlayback.active?(cec)
    assert flush_events(cec) == [:active_source]

    # Broadcast init, connect and power-status requests have no one to
    # answer for; unknown commands, wrong lengths and other initiators are
    # ignored.
    deliver(bus, [
      frame(@tv, @broadcast, :vendor_command, [0x01]),
      frame(@tv, @broadcast, :vendor_command, [0x04, 0x01]),
      frame(@tv, @broadcast, :vendor_command, [0xA0]),
      frame(@tv, @playback, :vendor_command, [0x01, 0x00]),
      frame(@tv, @playback, :vendor_command, [0x04]),
      frame(@tv, @playback, :vendor_command, [0x42]),
      frame(@audio_system, @playback, :vendor_command, [0x01])
    ])

    assert sync(bus) == []
  end

  test "Panasonic capabilities" do
    caps = frame(@playback, @tv, :vendor_command, @caps)
    active = frame(@playback, @broadcast, :active_source, @us)
    power_up = frame(@tv, @broadcast, :vendor_command_with_id, [0x00, 0x80, 0x45, 0x20, 0x00])
    {bus, cec} = setup_device(Vendor.panasonic())

    Native.mock_deliver(bus, frame(@tv, @playback, :vendor_command, [0x10, 0x01, 0x05]))
    assert sync(bus) == [caps]

    # Power-up broadcast: capabilities, and Active Source only while active.
    Native.mock_deliver(bus, power_up)
    assert sync(bus) == [caps]

    :ok = CecPlayback.one_touch_play(cec)
    sync(bus)
    Native.mock_deliver(bus, power_up)
    assert sync(bus) == [caps, active]
    Native.mock_deliver(bus, frame(@tv, @playback, :vendor_command, [0x10, 0x01, 0x03]))
    assert sync(bus) == [caps, active]

    with_id = fn from, to, ops -> frame(from, to, :vendor_command_with_id, ops) end

    deliver(bus, [
      # broadcast
      frame(@tv, @broadcast, :vendor_command, [0x10, 0x01, 0x05]),
      # short
      frame(@tv, @playback, :vendor_command, [0x10, 0x01]),
      # not a request
      frame(@tv, @playback, :vendor_command, [0x10, 0x02, 0x05]),
      # powered down
      with_id.(@tv, @broadcast, [0x00, 0x80, 0x45, 0x20, 0x01]),
      # not broadcast
      with_id.(@tv, @playback, [0x00, 0x80, 0x45, 0x20, 0x00]),
      # not the TV
      with_id.(@audio_system, @broadcast, [0x00, 0x80, 0x45, 0x20, 0x00]),
      # LG's ID
      with_id.(@tv, @broadcast, [0x00, 0xE0, 0x91, 0x20, 0x00]),
      # not the TV
      frame(@audio_system, @playback, :vendor_command, [0x10, 0x01, 0x05]),
      # nothing after the ID
      with_id.(@tv, @playback, [0x00, 0x80, 0x45]),
      # short ID
      with_id.(@tv, @playback, [0x00, 0x80]),
      # VL_UNKNOWN1: ignored
      with_id.(@tv, @broadcast, [0x00, 0x80, 0x45, 0x06, 0x05]),
      # long
      frame(@tv, @playback, :vendor_command, [0x10, 0x01, 0x05, 0x00]),
      # LG init
      frame(@tv, @playback, :vendor_command, [0x01]),
      # LG power on
      frame(@tv, @playback, :vendor_command, [0x03, 0x00]),
      # Toshiba keys, Panasonic ID
      with_id.(@tv, @playback, [0x00, 0x80, 0x45, 0x44, 0x10]),
      # short power change
      with_id.(@tv, @broadcast, [0x00, 0x80, 0x45, 0x20]),
      # directed
      with_id.(@tv, @playback, [0x00, 0x80, 0x45, 0x20, 0x00, 0x00]),
      # wrong ID
      with_id.(@tv, @broadcast, [0x00, 0x80, 0x44, 0x20, 0x00]),
      # not a power change
      with_id.(@tv, @broadcast, [0x00, 0x80, 0x45, 0x21, 0x00]),
      # not a request
      frame(@tv, @playback, :vendor_command, [0x11, 0x01, 0x05]),
      # empty
      with_id.(@tv, @playback, []),
      # long power change: answered
      with_id.(@tv, @broadcast, [0x00, 0x80, 0x45, 0x20, 0x00, 0x00])
    ])

    # Only the last one (a power-up with a trailing byte) is answered.
    assert sync(bus) == [caps, active]
  end

  test "the LG and Panasonic replies need the TV to have reported that vendor" do
    lg = [
      frame(@tv, @playback, :vendor_command, [0x01]),
      frame(@tv, @playback, :vendor_command, [0x04, 0x01]),
      frame(@tv, @playback, :vendor_command, [0x03, 0x00]),
      frame(@tv, @playback, :vendor_command, [0x0B]),
      frame(@tv, @playback, :vendor_command, [0xA0])
    ]

    panasonic = [
      frame(@tv, @playback, :vendor_command, [0x10, 0x01, 0x05]),
      frame(@tv, @broadcast, :vendor_command_with_id, [0x00, 0x80, 0x45, 0x20, 0x00])
    ]

    for {tv, frames} <- [
          {nil, lg},
          {Vendor.samsung(), lg},
          {Vendor.panasonic(), lg},
          {Vendor.philips(), lg},
          {nil, panasonic},
          {Vendor.samsung(), panasonic},
          {Vendor.lg(), panasonic},
          {Vendor.toshiba(), panasonic}
        ] do
      {bus, cec} = setup_device(tv)
      deliver(bus, frames)
      assert sync(bus) == [], "TV vendor #{inspect(tv)}"
      assert flush_events(cec) == [], "TV vendor #{inspect(tv)}"
      refute CecPlayback.active?(cec), "TV vendor #{inspect(tv)}"
    end
  end

  describe "match_tv_vendor" do
    test "re-claims with the TV's vendor ID, without reporting it" do
      {bus, cec} = setup_device(nil, match_tv_vendor: true, wake_tv: true)
      Native.mock_deliver(bus, vendor_frame(Vendor.lg()))
      sync(bus)
      assert vendor_calls(bus) == [Vendor.lg()]

      # The re-claim drops the address and claims it again: no disconnect,
      # no connect, no second One Touch Play, and the vendor is kept.
      :ok = Native.mock_set_state(bus, 0x1000, 15)
      :ok = Native.mock_set_state(bus, 0x1000, @playback)
      assert sync(bus) == []
      assert flush_events(cec) == []
      assert CecPlayback.tv_vendor_id(cec) == {:ok, Vendor.lg()}

      # The kernel answers the same vendor again: no second re-claim.
      Native.mock_deliver(bus, vendor_frame(Vendor.lg()))
      sync(bus)
      assert vendor_calls(bus) == [Vendor.lg()]

      # A real unplug during a later re-claim is still reported.
      Native.mock_deliver(bus, vendor_frame(Vendor.panasonic()))
      :ok = Native.mock_set_state(bus, 0xFFFF, 15)
      assert next_events(cec, 1) == [:disconnected]

      # After reconnecting to the LG TV again, it is claimed again.
      :ok = Native.mock_set_state(bus, 0x1000, @playback)
      Native.mock_deliver(bus, vendor_frame(Vendor.lg()))
      sync(bus)
      assert vendor_calls(bus) == [Vendor.lg(), Vendor.panasonic(), Vendor.lg()]
    end

    test "only for the brands libcec imitates" do
      for v <- [Vendor.lg(), Vendor.panasonic(), Vendor.toshiba(), Vendor.philips()] do
        {bus, _cec} = setup_device(v, match_tv_vendor: true)
        assert vendor_calls(bus) == [v], "vendor #{Integer.to_string(v, 16)}"
      end

      for v <- [Vendor.samsung(), @sony, 0x123456] do
        {bus, _cec} = setup_device(v, match_tv_vendor: true)
        assert vendor_calls(bus) == [], "vendor #{Integer.to_string(v, 16)}"
      end
    end

    test "off by default" do
      {bus, _cec} = setup_device(Vendor.lg())
      assert vendor_calls(bus) == []
      assert sync(bus) == []
    end

    test "a failed re-claim: a lost address is a disconnect, and it tries again" do
      {bus, cec} = setup_device(nil, match_tv_vendor: true)
      :ok = Native.mock_vendor_mode(bus, :error)
      Native.mock_deliver(bus, vendor_frame(Vendor.lg()))
      sync(bus)
      :ok = Native.mock_set_state(bus, 0x1000, 15)
      assert next_events(cec, 1) == [:disconnected]

      :ok = Native.mock_vendor_mode(bus, :ok)
      :ok = Native.mock_set_state(bus, 0x1000, @playback)
      assert next_events(cec, 1) == [:connected]
      Native.mock_deliver(bus, vendor_frame(Vendor.lg()))
      sync(bus)
      assert vendor_calls(bus) == [Vendor.lg(), Vendor.lg()]
    end

    test "a transport that can't set the vendor ID: nothing happens" do
      {bus, cec} = setup_device(nil, match_tv_vendor: true)
      :ok = Native.mock_vendor_mode(bus, :unsupported)
      Native.mock_deliver(bus, vendor_frame(Vendor.lg()))
      assert sync(bus) == []
      :ok = Native.mock_set_state(bus, 0x1000, 15)
      assert next_events(cec, 1) == [:disconnected]
      assert vendor_calls(bus) == []
      assert_raise ArgumentError, fn -> Native.mock_vendor_mode(bus, :nope) end
    end
  end
end
