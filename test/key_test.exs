defmodule CecPlayback.KeyTest do
  use ExUnit.Case, async: true

  alias CecPlayback.{Key, KeyGen, Native}

  doctest Key

  test "key table" do
    assert Key.code(:select) == 0x00
    assert Key.code(:root_menu) == 0x09
    assert Key.code(:digit_0) == 0x20
    assert Key.code(:back) == 0x91
    assert Key.from_code(0x44) == :play
    assert Key.from_code(0xEE) == nil
    assert Key.name(:select_av_input_function) == "SelectAVInputFunction"
    assert length(Key.all()) == length(Enum.uniq(Key.all()))
    assert Enum.map(Key.all(), &Key.code/1) == Enum.sort(Enum.map(Key.all(), &Key.code/1))
  end

  test "CecPlayback.Key is the NIF's key table (lib/cec_playback/key.ex is generated from it)" do
    names = Native.key_names()
    assert Enum.map(Key.all(), &{Key.name(&1), Key.code(&1)}) == names
    assert Enum.map(names, fn {name, _} -> KeyGen.atom(name) end) == Key.all()

    generated = KeyGen.render() |> Code.format_string!() |> IO.iodata_to_binary()

    assert File.read!(KeyGen.path()) == generated <> "\n",
           "lib/cec_playback/key.ex is out of date: run MIX_ENV=test mix run scripts/gen_keys.exs"
  end
end
