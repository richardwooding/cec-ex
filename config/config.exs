import Config

# These settings apply only when working on cec_playback itself: a project
# that depends on the package doesn't load this file.
if config_env() in [:dev, :test] do
  # Build the NIF from source rather than download a precompiled one (there
  # is none for an unreleased version).
  config :rustler_precompiled, :force_build, cec_playback: true
end

if config_env() == :test do
  # Build the NIF with the cargo feature `test-helpers` (mock bus, vivid TV,
  # key table) and declare its extra functions in CecPlayback.Native.
  config :cec_playback, :test_helpers, true
end
