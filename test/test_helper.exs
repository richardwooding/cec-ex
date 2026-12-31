# The vivid integration tests (test/vivid_test.exs, tag :vivid) run only when
# CEC_TEST_TV and CEC_TEST_PLAYBACK name the vivid CEC nodes; see "Testing
# against vivid" in the README and scripts/test-vivid.sh.
vivid? =
  System.get_env("CEC_TEST_TV") not in [nil, ""] and
    System.get_env("CEC_TEST_PLAYBACK") not in [nil, ""]

if System.get_env("CEC_TEST_REQUIRE") in ["1", "true"] and not vivid? do
  raise "CEC_TEST_REQUIRE is set but CEC_TEST_TV/CEC_TEST_PLAYBACK are not"
end

unless CecPlayback.Native.test_helpers() do
  raise "the NIF was built without the test helpers: run the tests with MIX_ENV=test (config/config.exs enables them)"
end

set? = &(System.get_env(&1) not in [nil, ""])
hotplug? = set?.("CEC_TEST_VIDEO") and set?.("CEC_TEST_CONNECT")

exclude = if(vivid?, do: [], else: [:vivid]) ++ if(hotplug?, do: [], else: [:hotplug])
ExUnit.start(exclude: exclude)
