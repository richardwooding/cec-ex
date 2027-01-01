defmodule CecPlayback.TestHelpers do
  @moduledoc false
  # Shared by the unit (mock bus) and vivid tests.

  @tv 0
  @playback 4
  @audio_system 5
  @broadcast 15

  def tv, do: @tv
  def playback, do: @playback
  def audio_system, do: @audio_system
  def broadcast, do: @broadcast

  @opcodes %{
    feature_abort: 0x00,
    image_view_on: 0x04,
    standby: 0x36,
    user_control_pressed: 0x44,
    user_control_released: 0x45,
    give_osd_name: 0x46,
    set_osd_name: 0x47,
    set_system_audio_mode: 0x72,
    give_system_audio_mode_status: 0x7D,
    system_audio_mode_status: 0x7E,
    routing_change: 0x80,
    active_source: 0x82,
    give_physical_addr: 0x83,
    report_physical_addr: 0x84,
    request_active_source: 0x85,
    set_stream_path: 0x86,
    device_vendor_id: 0x87,
    vendor_command: 0x89,
    vendor_remote_button_down: 0x8A,
    vendor_remote_button_up: 0x8B,
    give_device_vendor_id: 0x8C,
    menu_request: 0x8D,
    menu_status: 0x8E,
    give_device_power_status: 0x8F,
    report_power_status: 0x90,
    vendor_command_with_id: 0xA0
  }

  @doc "The code of an opcode name, or an integer opcode as it is."
  def op(name) when is_atom(name), do: Map.fetch!(@opcodes, name)
  def op(code) when is_integer(code), do: code

  @doc "A CEC frame: header, opcode, operands."
  def frame(from, to, op, operands \\ <<>>) do
    operands = if is_list(operands), do: :binary.list_to_bin(operands), else: operands
    <<from::4, to::4, op(op), operands::binary>>
  end

  @doc "Polls `fun` until it returns a truthy value, or fails after `timeout` ms."
  def eventually(fun, timeout \\ 2000, what \\ "condition") do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_eventually(fun, deadline, what)
  end

  defp do_eventually(fun, deadline, what) do
    case fun.() do
      result when result not in [nil, false] ->
        result

      _ ->
        if System.monotonic_time(:millisecond) > deadline do
          raise ExUnit.AssertionError, message: "timed out waiting for #{what}"
        end

        Process.sleep(10)
        do_eventually(fun, deadline, what)
    end
  end

  @doc "The events received so far from `cec`, without waiting."
  def flush_events(cec) do
    receive do
      {:cec_playback, ^cec, event} -> [event | flush_events(cec)]
    after
      0 -> []
    end
  end

  @doc "Receives the next `n` events from `cec`, waiting up to `timeout` ms for each."
  def next_events(cec, n, timeout \\ 2000) do
    for _ <- 1..n//1 do
      receive do
        {:cec_playback, ^cec, event} -> event
      after
        timeout ->
          raise ExUnit.AssertionError,
            message: "timed out waiting for an event from #{inspect(cec)}"
      end
    end
  end
end
