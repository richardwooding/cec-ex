# Prints the remote-control keys the TV forwards, until the TV goes to
# standby or you press Ctrl-C.
#
#   mix run examples/remote.exs [--path /dev/cec0] [--name "Living room"] [--wake]
{opts, _, _} =
  OptionParser.parse(System.argv(), strict: [path: :string, name: :string, wake: :boolean])

{:ok, cec} =
  CecPlayback.start_link(
    path: Keyword.get(opts, :path, "/dev/cec0"),
    osd_name: Keyword.get(opts, :name, "Elixir"),
    wake_tv: Keyword.get(opts, :wake, false),
    subscriber: self()
  )

IO.puts("listening as #{inspect(CecPlayback.osd_name(cec))}; press keys on the TV remote")

loop = fn loop ->
  receive do
    {:cec_playback, ^cec, {:key_press, key}} ->
      IO.puts("pressed #{inspect(key)}")
      loop.(loop)

    {:cec_playback, ^cec, :standby} ->
      IO.puts("the TV went to standby")
      CecPlayback.close(cec)

    {:cec_playback, ^cec, :closed} ->
      :ok

    {:cec_playback, ^cec, event} ->
      IO.puts("event: #{inspect(event)}")
      loop.(loop)
  end
end

loop.(loop)
