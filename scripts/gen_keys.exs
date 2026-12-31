# Generates lib/cec_playback/key.ex from the NIF's key table (cec-playback's
# Key::ALL), so the Elixir key atoms and codes are the crate's. Needs the
# test build of the NIF (MIX_ENV=test builds it with the test helpers):
#
#   MIX_ENV=test mix run scripts/gen_keys.exs           rewrite key.ex
#   MIX_ENV=test mix run scripts/gen_keys.exs --check   fail if it is out of date
#
# test/key_test.exs runs the same check.
alias CecPlayback.KeyGen

text = KeyGen.render() |> Code.format_string!() |> IO.iodata_to_binary() |> Kernel.<>("\n")
count = length(KeyGen.keys())

if "--check" in System.argv() do
  if File.read!(KeyGen.path()) == text do
    IO.puts("lib/cec_playback/key.ex matches the NIF's key table (#{count} keys)")
  else
    IO.puts(
      :stderr,
      "lib/cec_playback/key.ex is out of date: run MIX_ENV=test mix run scripts/gen_keys.exs"
    )

    System.halt(1)
  end
else
  File.write!(KeyGen.path(), text)
  IO.puts("wrote lib/cec_playback/key.ex (#{count} keys)")
end
