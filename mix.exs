defmodule CecPlayback.MixProject do
  use Mix.Project

  @version "0.1.2"
  @source_url "https://github.com/richardwooding/cec-ex"

  def project do
    [
      app: :cec_playback,
      version: @version,
      elixir: "~> 1.16",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      description:
        "A small HDMI-CEC playback device for Linux on the kernel CEC framework (/dev/cecN): " <>
          "remote keys, One Touch Play, standby, volume keys. No libcec. Precompiled Rust NIF.",
      package: package(),
      docs: docs(),
      name: "CecPlayback",
      source_url: @source_url
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:rustler_precompiled, "~> 0.10"},
      # Only needed to build the NIF from source (CEC_PLAYBACK_BUILD=1).
      {:rustler, ">= 0.37.0", optional: true},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end

  defp package do
    [
      maintainers: ["Richard Wooding"],
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md",
        "Rust crate" => "https://crates.io/crates/cec-playback"
      },
      files: [
        "lib",
        "native/cec_playback_nif/.cargo",
        "native/cec_playback_nif/src",
        "native/cec_playback_nif/Cargo.toml",
        "native/cec_playback_nif/Cargo.lock",
        "checksum-*.exs",
        "mix.exs",
        "README.md",
        "CHANGELOG.md",
        "LICENSE"
      ]
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md", "CHANGELOG.md", "RELEASING.md", "LICENSE"],
      groups_for_modules: [
        Device: [
          CecPlayback,
          CecPlayback.State,
          CecPlayback.Key,
          CecPlayback.Vendor,
          CecPlayback.Error
        ]
      ]
    ]
  end
end
