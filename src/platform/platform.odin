package platform

import "core:os"
import "core:path/filepath"

MAX_NAME_LEN      :: 128
MAX_ID_LEN        :: 256
MAX_ENDPOINTS     :: 64
MAX_APP_SESSIONS  :: 64

Endpoint_Kind :: enum u8 {
	Hardware_Input,
	Hardware_Output,
	Virtual_Input,
	Virtual_Output,
}

Audio_Format :: struct {
	sample_rate: u32,
	channels:    u32,
}

Audio_Endpoint_Info :: struct {
	id:          [MAX_ID_LEN]u8,
	id_len:      int,
	name:        [MAX_NAME_LEN]u8,
	name_len:    int,
	kind:        Endpoint_Kind,
	format:      Audio_Format,
	is_default:  bool,
	is_active:   bool,
}

App_Session_Info :: struct {
	pid:            u32,
	name:           [MAX_NAME_LEN]u8,
	name_len:       int,
	endpoint_id:    [MAX_ID_LEN]u8,
	endpoint_id_len: int,
	peak_level:     f32,
	is_active:      bool,
}

Stream_Handle :: distinct u64
INVALID_STREAM :: Stream_Handle(0)

Audio_Capture_Proc :: #type proc "c" (user_data: rawptr, samples: [^]f32, frame_count: u32, format: Audio_Format)
Audio_Render_Proc  :: #type proc "c" (user_data: rawptr, samples: [^]f32, frame_count: u32, format: Audio_Format)

Audio_Backend :: struct {
	ctx: rawptr,

	init:     proc(ctx: rawptr) -> bool,
	shutdown: proc(ctx: rawptr),

	enumerate_endpoints:    proc(ctx: rawptr, out_buf: []Audio_Endpoint_Info) -> int,
	enumerate_app_sessions: proc(ctx: rawptr, out_buf: []App_Session_Info) -> int,

	open_capture_device:   proc(ctx: rawptr, device_id: string, cb: Audio_Capture_Proc, user_data: rawptr) -> Stream_Handle,
	open_process_loopback: proc(ctx: rawptr, pid: u32, cb: Audio_Capture_Proc, user_data: rawptr) -> Stream_Handle,
	open_render_device:    proc(ctx: rawptr, device_id: string, cb: Audio_Render_Proc, user_data: rawptr) -> Stream_Handle,
	close_stream:          proc(ctx: rawptr, handle: Stream_Handle),
	// The sample rate is 0 if the stream has stopped working and has to be opened again.
	get_stream_format:     proc(ctx: rawptr, handle: Stream_Handle) -> Audio_Format,

	set_app_default_output: proc(ctx: rawptr, pid: u32, device_id: string) -> bool,
	// Undoes set_app_default_output.
	reset_app_default_output: proc(ctx: rawptr, pid: u32) -> bool,
}

Frame_Buffer :: struct {
	pixels: []u32,
	width:  i32,
	height: i32,
}

Input_State :: struct {
	mouse_x:        i32,
	mouse_y:        i32,
	left_down:      bool,
	left_pressed:   bool,
	left_released:  bool,
	right_down:     bool,
	right_pressed:  bool,
	right_released: bool,
	scroll_delta:   f32,

	key_refresh:    bool,
	key_save:       bool,
	key_load:       bool,
	key_help:       bool,
	key_escape:     bool,
}

copy_str_to_buf :: proc(dst: []u8, src: string) -> int {
	n := min(len(dst), len(src))
	for i in 0 ..< n {
		dst[i] = src[i]
	}
	return n
}

buf_to_str :: proc(buf: []u8, length: int) -> string {
	n := clamp(length, 0, len(buf))
	return string(buf[:n])
}

get_app_data_dir :: proc(app_name: string = "PatchCable", allocator := context.allocator) -> string {
	when ODIN_OS == .Windows {
		if base, ok := os.lookup_env("LOCALAPPDATA", context.temp_allocator); ok && len(base) > 0 {
			dir, _ := filepath.join({base, app_name}, allocator)
			return dir
		}
	} else when ODIN_OS == .Darwin {
		if home, ok := os.lookup_env("HOME", context.temp_allocator); ok && len(home) > 0 {
			dir, _ := filepath.join({home, "Library", "Application Support", app_name}, allocator)
			return dir
		}
	} else {
		if xdg, ok := os.lookup_env("XDG_DATA_HOME", context.temp_allocator); ok && len(xdg) > 0 {
			dir, _ := filepath.join({xdg, app_name}, allocator)
			return dir
		}
		if home, ok := os.lookup_env("HOME", context.temp_allocator); ok && len(home) > 0 {
			dir, _ := filepath.join({home, ".local", "share", app_name}, allocator)
			return dir
		}
	}
	return "."
}
