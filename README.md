# PatchCable

A lightweight wired audio patchbay built in Odin. Plug cables between hardware inputs, running applications, hardware outputs, and virtual audio buses.

![PatchCable](assets/screenshot.png)

## Features

- Route any audio input device to any output device.
- Route individual applications to different output devices.

## Supported Platforms

- Windows 10 and Windows 11.
- macOS 14.4 and later.
- Linux with PipeWire 0.3.65 or later and a session manager such as WirePlumber, which most desktops have.

## Controls

| Action | Control |
| :--- | :--- |
| Plug a cable | Left-drag from a Source jack to a Destination jack (or vice versa) |
| Unplug a cable | Right-click a cable |
| Unplug all cables on a device/app | Right-click the device/app card |
| Mute / unmute cable | Left-click a cable |
| Adjust cable gain (0% - 200%) | Hover a cable and scroll the mouse wheel |
| Scroll device lists | Scroll over the Left or Right rack |
| Refresh devices & apps | `F5`, `R`, or **REFRESH** |
| Save / Load preset | `Ctrl+S` / `Ctrl+L` or **SAVE** / **LOAD** |
| Controls help overlay | `F1`, `H`, or **HELP** (`Esc` to close) |
| Minimize to system tray | **TRAY** (click tray icon to restore, right-click for menu) |

## Building

### Windows

Requires [Odin](https://odin-lang.org/) and Visual Studio Build Tools (Windows SDK + MSVC).

```bat
build.bat              # Debug build   -> build\debug\PatchCable.exe
build.bat release      # Release build -> build\release\PatchCable.exe
build.bat run          # Build and run debug
build.bat run-release  # Build and run release
build.bat test         # Run all tests (tests\platform, tests\core, tests\win32)
```

### macOS

Requires [Odin](https://odin-lang.org/), Xcode's command line tools, and [SDL 3](https://libsdl.org/) (`brew install odin sdl3`).

```sh
./build.sh              # Debug build   -> build/debug/PatchCable.app
./build.sh release      # Release build -> build/release/PatchCable.app
./build.sh run          # Build and run debug
./build.sh run-release  # Build and run release
./build.sh test         # Run the platform and core tests
./build.sh test-macos   # Run Core Audio smoke tests
```

macOS asks for permission the first time you plug in an app or a microphone. If you refuse, the cable stays silent. You can change this later in System Settings, under Privacy & Security.

### Linux

Requires [Odin](https://odin-lang.org/), and the development packages of PipeWire and [SDL 3](https://libsdl.org/). They are `libpipewire-0.3-dev` and `libsdl3-dev` on Debian and Ubuntu, `pipewire-devel` and `SDL3-devel` on Fedora, and `pipewire` and `sdl3` on Arch.

```sh
./build.sh              # Debug build   -> build/debug/patchcable
./build.sh release      # Release build -> build/release/patchcable
./build.sh run          # Build and run debug
./build.sh run-release  # Build and run release
./build.sh test         # Run the platform and core tests
./build.sh test-linux   # Test real audio against a private copy of PipeWire
```

The system tray icon needs `libayatana-appindicator3`. Without it, **TRAY** minimizes the window instead.
