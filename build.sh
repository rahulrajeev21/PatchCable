#!/bin/sh
# Builds PatchCable on macOS and Linux. On Windows, use build.bat.
set -eu
cd "$(dirname "$0")"

LINK="${LDFLAGS:-}"
if [ "$(uname)" = Darwin ]; then
    MIN_OS=-minimum-os-version:14.4
    # Homebrew's libraries are not in the linker's default folders.
    LINK="-L$(brew --prefix)/lib $LINK"
fi

build() {
    mkdir -p "build/$1"
    echo "[Build] Compiling PatchCable ($1)..."
    odin build src -out:"build/$1/patchcable" "$2" ${MIN_OS:-} -extra-linker-flags:"$LINK"
    PROGRAM="build/$1/patchcable"
    if [ "$(uname)" = Darwin ]; then
        make_app "build/$1/PatchCable.app"
    fi
    echo "[Build] Done: $PROGRAM"
}

# macOS only lets a real app ask for permission to capture sound. It asks again after each build, because the app is not
# signed by a known developer. To avoid that, set PATCHCABLE_SIGN_AS to the name of a code signing certificate.
make_app() {
    mkdir -p "$1/Contents/MacOS" "$1/Contents/Resources"
    mv "$PROGRAM" "$1/Contents/MacOS/"
    cp assets/Info.plist "$1/Contents/"
    cp assets/patchcable.icns "$1/Contents/Resources/"
    codesign --force --sign "${PATCHCABLE_SIGN_AS:--}" "$1"
    PROGRAM=$1
}

run() {
    if [ "$(uname)" = Darwin ]; then
        exec open "$PROGRAM"
    fi
    exec "$PROGRAM"
}

run_tests() {
    mkdir -p build/tests
    echo "[Test] Running $1 tests..."
    odin test "tests/$1" -out:"build/tests/test_$1" ${MIN_OS:-}
}

case "${1:-debug}" in
debug) build debug -debug ;;
release) build release -o:speed ;;
run) build debug -debug; run ;;
run-release) build release -o:speed; run ;;
test) run_tests platform; run_tests core ;;
test-linux) exec tests/linux/run.sh ;;
test-macos) run_tests macos ;;
*)
    echo "usage: $0 [debug|release|run|run-release|test|test-linux|test-macos]" >&2
    exit 2
    ;;
esac
