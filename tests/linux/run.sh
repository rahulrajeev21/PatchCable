#!/bin/sh
# Tests the Linux audio code against a private copy of PipeWire, so your own sound is not touched.
# On Ubuntu or Debian, install pipewire-bin, pipewire-pulse, wireplumber, pulseaudio-utils and dbus first.
set -eu
cd "$(dirname "$0")/../.."
folder=$(mktemp -d)
trap 'rm -rf "$folder"' EXIT
export XDG_RUNTIME_DIR="$folder" XDG_STATE_HOME="$folder/state" XDG_CONFIG_HOME="$folder/config"
export PATCHCABLE_TEST_DIR="$folder"
unset PIPEWIRE_REMOTE PULSE_SERVER
mkdir -p build/tests
dbus-run-session -- odin test tests/linux -out:build/tests/test_linux -define:ODIN_TEST_THREADS=1 \
    -extra-linker-flags:"${LDFLAGS:-}"
