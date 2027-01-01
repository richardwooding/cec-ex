defmodule CecPlayback.Native do
  @moduledoc false
  # The Rust NIF (native/cec_playback_nif), a Rustler wrapper over the
  # cec-playback crate. Not public API: use CecPlayback.
  #
  # The precompiled NIF for the running platform is downloaded at compile
  # time from the GitHub release and checked against the checksum file in
  # the Hex package. Set CEC_PLAYBACK_BUILD=1 to build it from source
  # instead (needs Rust and the optional :rustler dependency).

  version = Mix.Project.config()[:version]
  @test_helpers Application.compile_env(:cec_playback, :test_helpers, false)
  # config/config.exs sets this when working on cec_playback itself.
  @force_build Application.compile_env(:rustler_precompiled, [:force_build, :cec_playback], false)

  use RustlerPrecompiled,
    otp_app: :cec_playback,
    crate: "cec_playback_nif",
    base_url: "https://github.com/richardwooding/cec-ex/releases/download/v#{version}",
    version: version,
    force_build: @force_build or System.get_env("CEC_PLAYBACK_BUILD") in ["1", "true"],
    targets: ~w(
      aarch64-apple-darwin
      x86_64-apple-darwin
      aarch64-unknown-linux-gnu
      x86_64-unknown-linux-gnu
      aarch64-unknown-linux-musl
      x86_64-unknown-linux-musl
      arm-unknown-linux-gnueabihf
    ),
    # NIF 2.15 loads on OTP 22 and later, so one build covers every OTP
    # that Elixir 1.16+ runs on.
    nif_versions: ["2.15"],
    features: if(@test_helpers, do: ["test-helpers"], else: [])

  if @force_build do
    # Working on cec_playback itself, every Mix environment copies its build
    # of the NIF (with or without the test helpers) to the same
    # priv/native. Recompile this module, rebuilding the NIF, when another
    # environment has replaced it.
    @external_resource Path.expand("../../priv/native/cec_playback_nif.so", __DIR__)
  end

  defp err, do: :erlang.nif_error(:nif_not_loaded)

  # The device. Blocking calls (open, close, transmissions) run on dirty IO
  # schedulers.
  def open(_path, _osd_name, _wake_tv, _volume_target, _match_tv_vendor, _owner), do: err()
  def close(_device), do: err()
  def one_touch_play(_device), do: err()
  def standby_tv(_device), do: err()
  def volume_up(_device), do: err()
  def volume_down(_device), do: err()
  def mute(_device), do: err()
  def audio_system_present(_device), do: err()
  def active(_device), do: err()
  def osd_name(_device), do: err()
  def state(_device), do: err()
  def tv_vendor_id(_device), do: err()
  # Not a device function: reads a node's physical address (dirty IO).
  def read_phys_addr(_path), do: err()
  def test_helpers, do: err()

  if @test_helpers do
    # Test builds only (cargo feature test-helpers).
    def key_names, do: err()
    def vendor_ids, do: err()

    def mock_new, do: err()
    def mock_osd_name(_bus), do: err()
    def mock_deliver(_bus, _frame), do: err()
    def mock_set_state(_bus, _phys, _logical), do: err()
    def mock_fail(_bus), do: err()
    def mock_transmitted(_bus), do: err()
    def mock_clear_transmitted(_bus), do: err()
    def mock_vendor_calls(_bus), do: err()
    def mock_vendor_mode(_bus, _mode), do: err()

    # Linux only: on other platforms the NIF doesn't define these and the
    # stubs stay.
    def vivid_open(_path, _audio_system, _vendor_id), do: err()
    def vivid_transmit(_tv, _frame), do: err()
    def vivid_recv(_tv, _timeout_ms), do: err()
    def vivid_close(_tv), do: err()
    def vivid_set_control(_video, _id, _value), do: err()
    def vivid_clear_log_addrs(_path), do: err()
    def vivid_log_addr_mask(_path), do: err()
    def vivid_log_addrs(_path), do: err()
    def vivid_restore_playback(_path, _osd_name, _timeout_ms), do: err()
  end
end
