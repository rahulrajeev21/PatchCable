package main

import macos_plat "platform/macos"
import sdl_plat "platform/sdl"

OS_Audio_State :: macos_plat.Macos_Audio_State
OS_Window      :: sdl_plat.Sdl_Window

make_audio_backend      :: macos_plat.make_macos_audio_backend
window_create           :: sdl_plat.sdl_window_create
window_destroy          :: sdl_plat.sdl_window_destroy
window_poll_input       :: sdl_plat.sdl_window_poll_input
window_framebuffer      :: sdl_plat.sdl_window_framebuffer
window_present          :: sdl_plat.sdl_window_present
window_minimize_to_tray :: sdl_plat.sdl_window_minimize_to_tray

// The system keeps crash dumps itself.
install_crash_handler :: proc(logs_dir: string) {}

// SDL keeps showing the last frame.
SKIPS_UNCHANGED_FRAMES :: true
