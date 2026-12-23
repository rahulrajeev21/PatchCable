package main

import win32_plat "platform/win32"

OS_Audio_State :: win32_plat.Win32_Audio_State
OS_Window      :: win32_plat.Win32_Window

make_audio_backend      :: win32_plat.make_win32_audio_backend
install_crash_handler   :: win32_plat.win32_install_crash_handler
window_create           :: win32_plat.win32_window_create
window_destroy          :: win32_plat.win32_window_destroy
window_poll_input       :: win32_plat.win32_window_poll_input
window_framebuffer      :: win32_plat.win32_window_framebuffer
window_present          :: win32_plat.win32_window_present
window_minimize_to_tray :: win32_plat.win32_window_minimize_to_tray

// The window only shows what is drawn on it again each frame.
SKIPS_UNCHANGED_FRAMES :: false
