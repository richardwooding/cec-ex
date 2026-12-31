#!/usr/bin/env bash
# Runs the vivid integration tests in a Linux container with the CEC (and,
# for hotplug, video) device nodes passed through. Works with podman or
# docker; on macOS the podman machine VM must have vivid loaded (see
# scripts/vivid-setup.sh and the README).
#
#   CEC_TEST_TV=/dev/cec0 CEC_TEST_PLAYBACK=/dev/cec1 \
#   CEC_TEST_VIDEO=/dev/video0 CEC_TEST_CONNECT=2 scripts/test-vivid.sh [mix test args...]
#
# In the container (the official elixir image), rustup installs a Rust
# toolchain once into a named volume; mix then builds the test NIF (cargo
# feature test-helpers, as MIX_ENV=test always does) and runs
# `mix test --only vivid`.
#
# Optional: CONTAINER_ENGINE (podman), IMAGE (docker.io/library/elixir:latest),
# PLATFORM (linux/arm64 on arm64 hosts, linux/amd64 otherwise), CEC_TEST_CTRL
# (the is_connected_to control id, if not vivid's first HDMI input),
# CONTAINER_ARGS (extra options for the engine, word-split). Named volumes
# cec-ex-rust (rustup and cargo), cec-ex-mix (Hex and its package cache) and
# cec-ex-cache (deps, _build and the cargo target dir) keep downloads and
# builds between runs.
set -euo pipefail

: "${CEC_TEST_TV:?set CEC_TEST_TV to the vivid HDMI input CEC node (the TV), e.g. /dev/cec0}"
: "${CEC_TEST_PLAYBACK:?set CEC_TEST_PLAYBACK to the vivid HDMI output CEC node, e.g. /dev/cec1}"

engine="${CONTAINER_ENGINE:-podman}"
image="${IMAGE:-docker.io/library/elixir:latest}"
case "$(uname -m)" in
  arm64 | aarch64) platform="${PLATFORM:-linux/arm64}" ;;
  *) platform="${PLATFORM:-linux/amd64}" ;;
esac
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

args=(--rm --platform "$platform" --security-opt label=disable
  --device "$CEC_TEST_TV" --device "$CEC_TEST_PLAYBACK"
  -e CEC_TEST_TV -e CEC_TEST_PLAYBACK -e CEC_TEST_REQUIRE
  -v "$root:/src" -w /src
  -v cec-ex-rust:/opt/rust -e RUSTUP_HOME=/opt/rust/rustup -e CARGO_HOME=/opt/rust/cargo
  -v cec-ex-mix:/opt/mix -e MIX_HOME=/opt/mix/mix -e HEX_HOME=/opt/mix/hex
  -v cec-ex-cache:/cache -e MIX_DEPS_PATH=/cache/deps -e MIX_BUILD_ROOT=/cache/_build
  -e CARGO_TARGET_DIR=/cache/target -e MIX_ENV=test)
if [[ -n "${CEC_TEST_VIDEO:-}" ]]; then
  : "${CEC_TEST_CONNECT:?set CEC_TEST_CONNECT with CEC_TEST_VIDEO}"
  args+=(--device "$CEC_TEST_VIDEO" -e CEC_TEST_VIDEO -e CEC_TEST_CONNECT)
fi
if [[ -n "${CEC_TEST_CTRL:-}" ]]; then
  args+=(-e CEC_TEST_CTRL)
fi
if [[ -n "${CONTAINER_ARGS:-}" ]]; then
  # shellcheck disable=SC2206
  args+=(${CONTAINER_ARGS})
fi

# shellcheck disable=SC2016
exec "$engine" run "${args[@]}" "$image" bash -euo pipefail -c '
  export PATH="$CARGO_HOME/bin:$PATH"
  if ! command -v cargo >/dev/null; then
    curl -fsSL https://sh.rustup.rs | sh -s -- -y --no-modify-path --profile minimal --default-toolchain stable
  fi
  rustup update --no-self-update stable >/dev/null 2>&1 || true
  mix local.hex --force --if-missing >/dev/null
  mix local.rebar --force --if-missing >/dev/null
  mix deps.get >/dev/null
  echo "$(elixir --version | tail -1), $(rustc --version)"
  exec mix test --only vivid "$@"
' bash "$@"
