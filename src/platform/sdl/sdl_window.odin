package sdl_platform

import "core:image/png"
import "core:strings"
import sdl "vendor:sdl3"
import plat "../"

@(private="file")
ICON_FILE := #load("../../../assets/patchcable.ico")

// The window and tray icon for macOS and Linux. The app draws its own pixels, and SDL shows them.
Sdl_Window :: struct {
	window:   ^sdl.Window,
	renderer: ^sdl.Renderer,
	texture:  ^sdl.Texture,
	icon:     ^sdl.Surface,
	tray:     ^sdl.Tray,
	running:  bool,
	in_tray:  bool,
	// Wants to hide in the tray, once the mouse button is up.
	hiding:   bool,

	width:    i32,
	height:   i32,
	pixels:   []u32,
	// The screen does not show the pixels yet.
	is_stale: bool,

	input:    plat.Input_State,
}

// Reads one of the images in a Windows icon file. They are all PNG files.
@(private="file")
load_icon :: proc(size: u8) -> ^sdl.Surface {
	Header :: struct #packed {
		reserved, type, count: u16le,
	}
	Entry :: struct #packed {
		width, height, colors, reserved: u8,
		planes, bits_per_pixel:          u16le,
		length, offset:                  u32le,
	}
	header := cast(^Header)raw_data(ICON_FILE)
	entries := (cast([^]Entry)raw_data(ICON_FILE[size_of(Header):]))[:header.count]
	for e in entries {
		if e.width != size {
			continue
		}
		img, err := png.load_from_bytes(ICON_FILE[e.offset:][:e.length], {.alpha_add_if_missing}, context.temp_allocator)
		if err != nil || img.depth != 8 {
			return nil
		}
		surface := sdl.CreateSurface(i32(img.width), i32(img.height), .RGBA32)
		if surface == nil {
			return nil
		}
		row := img.width * 4
		for y in 0 ..< img.height {
			copy((cast([^]u8)surface.pixels)[y * int(surface.pitch):][:row], img.pixels[y * row:][:row])
		}
		return surface
	}
	return nil
}

sdl_window_create :: proc(w: ^Sdl_Window, title: string, width, height: i32) -> bool {
	w^ = {}
	if !sdl.SetAppMetadata("PatchCable", nil, "PatchCable") || !sdl.Init({.VIDEO}) {
		plat.log_error("SDL: %s", sdl.GetError())
		return false
	}
	ctitle := strings.clone_to_cstring(title, context.temp_allocator)
	w.window = sdl.CreateWindow(ctitle, width, height, {.RESIZABLE, .HIGH_PIXEL_DENSITY})
	if w.window != nil {
		w.renderer = sdl.CreateRenderer(w.window, nil)
	}
	if w.renderer == nil {
		plat.log_error("SDL: %s", sdl.GetError())
		sdl_window_destroy(w)
		return false
	}
	sdl.SetWindowMinimumSize(w.window, 320, 240)

	w.icon = load_icon(32)
	when ODIN_OS != .Darwin {
		// On macOS this would replace the app's own icon in the Dock.
		if w.icon != nil {
			sdl.SetWindowIcon(w.window, w.icon)
		}
	}
	resize(w)
	w.running = true
	return true
}

sdl_window_destroy :: proc(w: ^Sdl_Window) {
	remove_tray(w)
	sdl.DestroySurface(w.icon)
	sdl.DestroyTexture(w.texture)
	sdl.DestroyRenderer(w.renderer)
	sdl.DestroyWindow(w.window)
	sdl.Quit()
	delete(w.pixels)
	w^ = {}
}

@(private="file")
resize :: proc(w: ^Sdl_Window) {
	width, height: i32
	if !sdl.GetWindowSize(w.window, &width, &height) || (width == w.width && height == w.height) {
		return
	}
	delete(w.pixels)
	w.width = width
	w.height = height
	w.pixels = make([]u32, int(width) * int(height))
	sdl.DestroyTexture(w.texture)
	w.texture = sdl.CreateTexture(w.renderer, .ARGB8888, .STREAMING, width, height)
	// Graphics chips take this format as it is, but it has transparency, which the app does not use.
	sdl.SetTextureBlendMode(w.texture, sdl.BLENDMODE_NONE)
}

sdl_window_minimize_to_tray :: proc(w: ^Sdl_Window) {
	// A hidden window does not hear that the button went up, and would then ignore the next click.
	w.hiding = true
}

@(private="file")
hide_in_tray :: proc(w: ^Sdl_Window) {
	w.hiding = false
	if w.tray == nil && !add_tray(w) {
		// Without a tray icon there would be no way to bring the window back.
		plat.log_warn("No system tray: %s", sdl.GetError())
		sdl.MinimizeWindow(w.window)
		return
	}
	sdl.HideWindow(w.window)
	w.in_tray = true
	plat.log_info("Minimized PatchCable to System Tray")
}

@(private="file")
restore_from_tray :: proc(w: ^Sdl_Window) {
	sdl.ShowWindow(w.window)
	sdl.RaiseWindow(w.window)
	remove_tray(w)
	w.in_tray = false
	plat.log_info("Restored PatchCable from System Tray")
}

@(private="file")
add_tray :: proc(w: ^Sdl_Window) -> bool {
	w.tray = sdl.CreateTray(w.icon, "PatchCable (Routing Active)")
	if w.tray == nil {
		return false
	}
	menu := sdl.CreateTrayMenu(w.tray)
	show := sdl.InsertTrayEntryAt(menu, -1, "Show PatchCable", sdl.TRAYENTRY_BUTTON)
	exit := sdl.InsertTrayEntryAt(menu, -1, "Exit", sdl.TRAYENTRY_BUTTON)
	if show == nil || exit == nil {
		remove_tray(w)
		return false
	}
	// The tray cannot be removed while its menu is in use, so these are handled later, as events.
	sdl.SetTrayEntryCallback(show, proc "c" (data: rawptr, entry: ^sdl.TrayEntry) {
		event := sdl.Event{type = .USER}
		_ = sdl.PushEvent(&event)
	}, nil)
	sdl.SetTrayEntryCallback(exit, proc "c" (data: rawptr, entry: ^sdl.TrayEntry) {
		event := sdl.Event{type = .QUIT}
		_ = sdl.PushEvent(&event)
	}, nil)
	return true
}

@(private="file")
remove_tray :: proc(w: ^Sdl_Window) {
	if w.tray != nil {
		sdl.DestroyTray(w.tray)
		w.tray = nil
	}
}

sdl_window_poll_input :: proc(w: ^Sdl_Window) -> plat.Input_State {
	w.input = {
		mouse_x    = w.input.mouse_x,
		mouse_y    = w.input.mouse_y,
		left_down  = w.input.left_down,
		right_down = w.input.right_down,
	}

	event: sdl.Event
	for sdl.PollEvent(&event) {
		#partial switch event.type {
		case .QUIT:
			w.running = false

		case .USER:
			restore_from_tray(w)

		case .WINDOW_RESIZED:
			resize(w)

		case .WINDOW_EXPOSED, .WINDOW_PIXEL_SIZE_CHANGED, .RENDER_TARGETS_RESET:
			w.is_stale = true

		case .MOUSE_MOTION:
			w.input.mouse_x = i32(event.motion.x)
			w.input.mouse_y = i32(event.motion.y)

		case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
			w.input.mouse_x = i32(event.button.x)
			w.input.mouse_y = i32(event.button.y)
			down := event.type == .MOUSE_BUTTON_DOWN
			switch event.button.button {
			case sdl.BUTTON_LEFT:
				w.input.left_down = down
				w.input.left_pressed  |= down
				w.input.left_released |= !down
			case sdl.BUTTON_RIGHT:
				w.input.right_down = down
				w.input.right_pressed  |= down
				w.input.right_released |= !down
			}

		case .MOUSE_WHEEL:
			w.input.scroll_delta += event.wheel.y

		case .KEY_DOWN:
			has_command := event.key.mod & (sdl.KMOD_CTRL | sdl.KMOD_GUI) != {}
			switch event.key.key {
			case sdl.K_F5:     w.input.key_refresh = true
			case sdl.K_R:      w.input.key_refresh |= !has_command
			case sdl.K_F1:     w.input.key_help = true
			case sdl.K_H:      w.input.key_help |= !has_command
			case sdl.K_S:      w.input.key_save |= has_command
			case sdl.K_L:      w.input.key_load |= has_command
			case sdl.K_ESCAPE: w.input.key_escape = true
			}
		}
	}
	if w.hiding && !w.input.left_down {
		hide_in_tray(w)
	}
	return w.input
}

// Only ask for this to draw a new frame.
sdl_window_framebuffer :: proc(w: ^Sdl_Window) -> plat.Frame_Buffer {
	w.is_stale = true
	return plat.Frame_Buffer{
		pixels = w.pixels,
		width  = w.width,
		height = w.height,
	}
}

sdl_window_present :: proc(w: ^Sdl_Window) {
	if !w.is_stale || w.in_tray || w.texture == nil || len(w.pixels) == 0 {
		return
	}
	if sdl.GetWindowFlags(w.window) & {.MINIMIZED, .OCCLUDED} != {} {
		return
	}
	w.is_stale = false
	// Sharp on screens that show each pixel as 2x2, and smooth at sizes in between.
	density := sdl.GetWindowPixelDensity(w.window)
	sdl.SetTextureScaleMode(w.texture, density == f32(int(density)) ? .NEAREST : .LINEAR)
	sdl.UpdateTexture(w.texture, nil, raw_data(w.pixels), w.width * size_of(u32))
	sdl.RenderTexture(w.renderer, w.texture, nil, nil)
	sdl.RenderPresent(w.renderer)
}
