package macos_platform

import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import plat "../"

MAX_MACOS_STREAMS :: 64
SCRATCH_FRAMES    :: 1024

// How long the main thread waits for the worker thread.
PATIENCE :: 1 * time.Second
// An open that took this long was held up by the permission prompt, and its stream may not work.
HELD_UP  :: 5 * time.Second

Macos_Stream_Kind :: enum u8 {
	Capture_Device,
	Process_Loopback,
	Render_Device,
}

Macos_Stream_State :: enum u8 {
	Free,
	Opening,
	Open,
	Failed,
	Closing,
}

Macos_Stream :: struct {
	// Protected by the mutex.
	state:         Macos_Stream_State,
	handle:        plat.Stream_Handle,

	// Set before the worker or the audio thread sees the stream.
	kind:          Macos_Stream_Kind,
	device_id:     [plat.MAX_ID_LEN]u8,
	device_id_len: int,
	pid:           u32,
	capture_cb:    plat.Audio_Capture_Proc,
	render_cb:     plat.Audio_Render_Proc,
	user_data:     rawptr,

	// Lets the main thread turn off the callback at once, even while Core Audio is slow to stop the stream.
	is_on:         bool,
	in_callback:   bool,

	// Used by the worker thread.
	device:        AudioObjectID,
	proc_id:       rawptr,
	tap:           Tap,

	// Set by the worker thread, and read by the others.
	sample_rate:   u32,

	// Used by the audio thread.
	scratch:       [SCRATCH_FRAMES * 2]f32,
}

// Core Audio calls can block for as long as the permission prompt is open, or while a Bluetooth device wakes up. They all
// run on a worker thread. The main thread waits a moment for each answer, then carries on without it, so that the window
// does not freeze.
Macos_Audio_State :: struct {
	worker:         ^thread.Thread,

	mutex:          sync.Mutex,
	work_changed:   sync.Cond,
	answer_changed: sync.Cond,
	streams:        [MAX_MACOS_STREAMS]Macos_Stream,
	next_handle:    u64,
	refresh_wanted: bool,
	refreshed:      bool,
	quit:           bool,
	done:           bool,
	// Set when an answer was late, and cleared when the worker finishes something.
	held_up:        bool,

	// The last answer.
	endpoints:      [plat.MAX_ENDPOINTS]plat.Audio_Endpoint_Info,
	endpoint_count: int,
	apps:           [plat.MAX_APP_SESSIONS]plat.App_Session_Info,
	app_count:      int,
}

make_macos_audio_backend :: proc(state: ^Macos_Audio_State) -> plat.Audio_Backend {
	return plat.Audio_Backend{
		ctx                    = state,
		init                   = macos_audio_init,
		shutdown               = macos_audio_shutdown,
		enumerate_endpoints    = macos_enumerate_endpoints,
		enumerate_app_sessions = macos_enumerate_app_sessions,
		open_capture_device    = macos_open_capture_device,
		open_process_loopback  = macos_open_process_loopback,
		open_render_device     = macos_open_render_device,
		close_stream           = macos_close_stream,
		get_stream_format      = macos_get_stream_format,
		// macOS has no public way to move an app to another output. Capturing an app silences it instead, and the
		// engine plays its sound on the chosen outputs.
		set_app_default_output   = nil,
		reset_app_default_output = nil,
	}
}

macos_audio_init :: proc(ctx: rawptr) -> bool {
	st := cast(^Macos_Audio_State)ctx
	st^ = {}
	st.next_handle = 1
	st.worker = thread.create_and_start_with_poly_data(st, worker_proc)
	return st.worker != nil
}

macos_audio_shutdown :: proc(ctx: rawptr) {
	st := cast(^Macos_Audio_State)ctx
	if st.worker == nil {
		return
	}
	sync.mutex_lock(&st.mutex)
	for &s in st.streams {
		if s.state != .Free {
			close_stream(&s)
		}
	}
	st.quit = true
	sync.cond_signal(&st.work_changed)
	st.held_up = false
	is_done := wait_for_worker(st, proc(st: ^Macos_Audio_State, _: ^Macos_Stream) -> bool { return st.done }, nil)
	sync.mutex_unlock(&st.mutex)

	if !is_done {
		// Core Audio is still blocked, and the worker needs this memory. macOS cleans up once the process has ended.
		plat.log_warn("Core Audio does not answer")
		plat.log_shutdown()
		os.exit(0)
	}
	thread.join(st.worker)
	thread.destroy(st.worker)
	st.worker = nil
}

// Waits until is_ready, or returns false if that takes too long. While the worker is known to be held up, this does not
// wait at all. The mutex must be locked.
@(private="file")
wait_for_worker :: proc(st: ^Macos_Audio_State, is_ready: proc(st: ^Macos_Audio_State, s: ^Macos_Stream) -> bool, s: ^Macos_Stream) -> bool {
	started := time.tick_now()
	for !is_ready(st, s) {
		left := PATIENCE - time.tick_since(started)
		if st.held_up || left <= 0 {
			st.held_up = true
			return false
		}
		sync.cond_wait_with_timeout(&st.answer_changed, &st.mutex, left)
	}
	return true
}

@(private="file")
worker_proc :: proc(st: ^Macos_Audio_State) {
	// Apps that have played something. They stay listed while paused, so that their cables stay in place.
	known_apps: [dynamic]u32
	defer delete(known_apps)

	sync.mutex_lock(&st.mutex)
	defer sync.mutex_unlock(&st.mutex)
	for {
		free_all(context.temp_allocator)
		if s := next_stream(st, .Closing); s != nil {
			sync.mutex_unlock(&st.mutex)
			device_stop(s)
			sync.mutex_lock(&st.mutex)
			s.state = .Free
		} else if s := next_stream(st, .Opening); s != nil {
			sync.mutex_unlock(&st.mutex)
			ok := device_start_patiently(s)
			sync.mutex_lock(&st.mutex)
			// It may have been closed in the meantime.
			if s.state == .Opening {
				s.state = ok ? .Open : .Failed
			}
		} else if st.quit {
			st.done = true
			sync.cond_signal(&st.answer_changed)
			return
		} else if st.refresh_wanted {
			sync.mutex_unlock(&st.mutex)
			endpoints := make([]plat.Audio_Endpoint_Info, plat.MAX_ENDPOINTS, context.temp_allocator)
			apps := make([]plat.App_Session_Info, plat.MAX_APP_SESSIONS, context.temp_allocator)
			endpoint_count := list_endpoints(endpoints)
			processes := list_processes()
			app_count := list_apps(processes, &known_apps, apps)
			update_open_streams(st, processes)
			sync.mutex_lock(&st.mutex)
			st.endpoint_count = copy(st.endpoints[:], endpoints[:endpoint_count])
			st.app_count = copy(st.apps[:], apps[:app_count])
			st.refresh_wanted = false
			st.refreshed = true
		} else {
			sync.cond_wait(&st.work_changed, &st.mutex)
			continue
		}
		st.held_up = false
		sync.cond_signal(&st.answer_changed)
	}
}

// The one that was opened first.
@(private="file")
next_stream :: proc(st: ^Macos_Audio_State, state: Macos_Stream_State) -> ^Macos_Stream {
	next: ^Macos_Stream
	for &s in st.streams {
		if s.state == state && (next == nil || s.handle < next.handle) {
			next = &s
		}
	}
	return next
}

@(private="file")
list_endpoints :: proc(out_buf: []plat.Audio_Endpoint_Info) -> int {
	default_input, _ := get_property(AudioObjectID, AUDIO_SYSTEM_OBJECT, HARDWARE_DEFAULT_INPUT)
	default_output, _ := get_property(AudioObjectID, AUDIO_SYSTEM_OBJECT, HARDWARE_DEFAULT_OUTPUT)
	count := 0
	for device in get_ids(AUDIO_SYSTEM_OBJECT, HARDWARE_DEVICES) {
		hidden, _ := get_property(u32, device, DEVICE_IS_HIDDEN)
		uid, uid_ok := get_string(device, DEVICE_UID)
		if hidden == 1 || !uid_ok || strings.has_prefix(uid, AGGREGATE_PREFIX) {
			continue
		}
		name, name_ok := get_string(device, OBJECT_NAME)
		transport, _ := get_property(u32, device, DEVICE_TRANSPORT_TYPE)
		is_virtual := transport == TRANSPORT_TYPE_VIRTUAL
		for scope in ([2]u32{SCOPE_INPUT, SCOPE_OUTPUT}) {
			channels := get_channel_count(device, scope)
			if channels == 0 || count >= len(out_buf) {
				continue
			}
			info := &out_buf[count]
			info^ = {is_active = true}
			info.id_len = plat.copy_str_to_buf(info.id[:], uid)
			info.name_len = plat.copy_str_to_buf(info.name[:], name_ok ? name : "Audio Device")
			info.format = {sample_rate = get_sample_rate(device), channels = channels}
			if scope == SCOPE_INPUT {
				info.kind = is_virtual ? .Virtual_Input : .Hardware_Input
				info.is_default = device == default_input
			} else {
				info.kind = is_virtual ? .Virtual_Output : .Hardware_Output
				info.is_default = device == default_output
			}
			count += 1
		}
	}
	return count
}

@(private="file")
list_apps :: proc(processes: []Audio_Process, known_apps: ^[dynamic]u32, out_buf: []plat.App_Session_Info) -> int {
	contains :: proc(apps: []u32, app: u32) -> bool {
		for a in apps {
			if a == app {
				return true
			}
		}
		return false
	}
	own_pid := u32(os.get_pid())
	for p in processes {
		if p.app != own_pid && !contains(known_apps[:], p.app) && is_playing(p) {
			append(known_apps, p.app)
		}
	}
	#reverse for app, i in known_apps {
		if len(processes_of_app(processes, app)) == 0 {
			ordered_remove(known_apps, i)
		}
	}

	count := min(len(known_apps), len(out_buf))
	for app, i in known_apps[:count] {
		info := &out_buf[i]
		info^ = {pid = app, is_active = true}
		info.name_len = plat.copy_str_to_buf(info.name[:], app_name(app))
	}
	return count
}

// Follows devices that change their sample rate, and apps that start or stop helper processes.
@(private="file")
update_open_streams :: proc(st: ^Macos_Audio_State, processes: []Audio_Process) {
	for &s in st.streams {
		// Only this thread sets and clears the device.
		if s.device == AUDIO_OBJECT_UNKNOWN {
			continue
		}
		if rate := get_sample_rate(s.device); rate > 0 {
			sync.atomic_store_explicit(&s.sample_rate, rate, .Relaxed)
		}
		if s.kind == .Process_Loopback {
			tap_set_processes(&s.tap, processes_of_app(processes, s.pid))
		}
	}
}

// Starts a stream, and starts it again if the permission prompt held it up.
@(private="file")
device_start_patiently :: proc(s: ^Macos_Stream) -> bool {
	for {
		started := time.tick_now()
		ok := device_start(s)
		if time.tick_since(started) < HELD_UP || !sync.atomic_load(&s.is_on) {
			return ok
		}
		device_stop(s)
	}
}

// Cleans up after itself if it fails.
@(private="file")
device_start :: proc(s: ^Macos_Stream) -> (ok: bool) {
	defer if !ok {
		device_stop(s)
	}

	device: AudioObjectID
	if s.kind == .Process_Loopback {
		objects := processes_of_app(list_processes(), s.pid)
		if len(objects) == 0 {
			plat.log_error("PID %d is not using audio", s.pid)
			return false
		}
		if !tap_create(&s.tap, objects) {
			return false
		}
		device = s.tap.aggregate
	} else {
		id := plat.buf_to_str(s.device_id[:], s.device_id_len)
		for d in get_ids(AUDIO_SYSTEM_OBJECT, HARDWARE_DEVICES) {
			if uid, uid_ok := get_string(d, DEVICE_UID); uid_ok && uid == id {
				device = d
				break
			}
		}
	}
	rate := get_sample_rate(device)
	if rate == 0 {
		plat.log_error("The device is not connected (dev=%s)", plat.buf_to_str(s.device_id[:], s.device_id_len))
		return false
	}
	sync.atomic_store_explicit(&s.sample_rate, rate, .Relaxed)

	s.device = device
	if status := AudioDeviceCreateIOProcID(device, io_proc, s, &s.proc_id); status != 0 {
		plat.log_error("Opening the device failed: %s", status_text(status))
		return false
	}
	turn_off_streams(s, s.kind == .Render_Device ? SCOPE_INPUT : SCOPE_OUTPUT)
	if status := AudioDeviceStart(device, s.proc_id); status != 0 {
		plat.log_error("Starting the device failed: %s", status_text(status))
		return false
	}
	return true
}

// Stopping waits for a running callback. Errors mean that the device has already gone.
@(private="file")
device_stop :: proc(s: ^Macos_Stream) {
	if s.proc_id != nil {
		AudioDeviceStop(s.device, s.proc_id)
		AudioDeviceDestroyIOProcID(s.device, s.proc_id)
		s.proc_id = nil
	}
	s.device = AUDIO_OBJECT_UNKNOWN
	tap_destroy(&s.tap)
}

// Tells the device that a callback does not use one direction. Without this, playing to a headset would also turn on its
// microphone.
@(private="file")
turn_off_streams :: proc(s: ^Macos_Stream, scope: u32) {
	count := len(get_ids(s.device, DEVICE_STREAMS, scope))
	if count == 0 {
		return
	}
	size := int(offset_of(AudioHardwareIOProcStreamUsage, is_on)) + count * size_of(u32)
	memory := make([]u64, (size + 7) / 8, context.temp_allocator)
	usage := cast(^AudioHardwareIOProcStreamUsage)raw_data(memory)
	usage.io_proc = s.proc_id
	usage.stream_count = u32(count)
	// If this fails, the stream still works.
	_ = set_property(s.device, DEVICE_STREAM_USAGE, scope, usage, size)
}

// Where the left and right samples of a block are. Each one is stride samples after the one before.
@(private="file")
Block :: struct {
	left, right: [^]f32,
	stride:      u32,
	frames:      u32,
}

// Uses the first stream that is on, or the first two if they have one channel each.
@(private="file")
find_block :: proc "contextless" (list: ^AudioBufferList) -> (block: Block, ok: bool) {
	for b in (cast([^]AudioBuffer)&list.first)[:list.count] {
		if b.data == nil || b.channels == 0 {
			continue
		}
		data := cast([^]f32)b.data
		if !ok {
			frames := b.byte_size / size_of(f32) / b.channels
			block = {data, b.channels > 1 ? data[1:] : data, b.channels, frames}
			ok = true
			if b.channels > 1 {
				return
			}
		} else {
			if b.channels == 1 {
				block.right = data
			}
			return
		}
	}
	return
}

// Runs on a real-time audio thread, so it must not allocate, lock or wait.
@(private="file")
io_proc :: proc "c" (
	device: AudioObjectID,
	now: rawptr,
	input: ^AudioBufferList,
	input_time: rawptr,
	output: ^AudioBufferList,
	output_time: rawptr,
	client_data: rawptr,
) -> OSStatus {
	s := cast(^Macos_Stream)client_data
	sync.atomic_store(&s.in_callback, true)
	defer sync.atomic_store(&s.in_callback, false)
	if !sync.atomic_load(&s.is_on) {
		return 0
	}

	// The engine gets stereo or mono, whatever the device has. Output buffers start out silent.
	is_render := s.kind == .Render_Device
	block, ok := find_block(is_render ? output : input)
	if !ok {
		return 0
	}
	is_mono := block.left == block.right
	format := plat.Audio_Format{
		sample_rate = sync.atomic_load_explicit(&s.sample_rate, .Relaxed),
		channels    = is_mono ? 1 : 2,
	}
	samples := raw_data(s.scratch[:])
	for done: u32 = 0; done < block.frames; {
		frames := min(block.frames - done, SCRATCH_FRAMES)
		if is_render {
			s.render_cb(s.user_data, samples, frames, format)
		}
		for i in 0 ..< frames {
			at := (done + i) * block.stride
			switch {
			case is_render && is_mono:
				block.left[at] = samples[i]
			case is_render:
				block.left[at] = samples[i * 2]
				block.right[at] = samples[i * 2 + 1]
			case is_mono:
				samples[i] = block.left[at]
			case:
				samples[i * 2] = block.left[at]
				samples[i * 2 + 1] = block.right[at]
			}
		}
		if !is_render {
			s.capture_cb(s.user_data, samples, frames, format)
		}
		done += frames
	}
	return 0
}

// Returns the devices as they were around the previous call, because reading them can take long enough to make the window
// stutter. Only the first call waits.
macos_enumerate_endpoints :: proc(ctx: rawptr, out_buf: []plat.Audio_Endpoint_Info) -> int {
	st := cast(^Macos_Audio_State)ctx
	sync.mutex_lock(&st.mutex)
	defer sync.mutex_unlock(&st.mutex)
	st.refresh_wanted = true
	sync.cond_signal(&st.work_changed)
	if !st.refreshed {
		wait_for_worker(st, proc(st: ^Macos_Audio_State, _: ^Macos_Stream) -> bool { return st.refreshed }, nil)
	}
	return copy(out_buf, st.endpoints[:st.endpoint_count])
}

// Read together with the devices.
macos_enumerate_app_sessions :: proc(ctx: rawptr, out_buf: []plat.App_Session_Info) -> int {
	st := cast(^Macos_Audio_State)ctx
	sync.mutex_lock(&st.mutex)
	defer sync.mutex_unlock(&st.mutex)
	return copy(out_buf, st.apps[:st.app_count])
}

// If this takes too long, it returns a stream that is still opening. If that fails later, the engine sees a sample rate
// of 0 and opens it again.
@(private="file")
open_stream :: proc(
	st: ^Macos_Audio_State,
	kind: Macos_Stream_Kind,
	device_id: string,
	pid: u32,
	cap_cb: plat.Audio_Capture_Proc,
	ren_cb: plat.Audio_Render_Proc,
	user_data: rawptr,
) -> plat.Stream_Handle {
	sync.mutex_lock(&st.mutex)
	defer sync.mutex_unlock(&st.mutex)
	for &s in st.streams {
		if s.state != .Free {
			continue
		}
		s = {}
		s.handle = plat.Stream_Handle(st.next_handle)
		st.next_handle += 1
		s.kind = kind
		s.device_id_len = plat.copy_str_to_buf(s.device_id[:], device_id)
		s.pid = pid
		s.capture_cb = cap_cb
		s.render_cb = ren_cb
		s.user_data = user_data
		s.is_on = true
		s.state = .Opening
		sync.cond_signal(&st.work_changed)

		answered := wait_for_worker(st, proc(_: ^Macos_Audio_State, s: ^Macos_Stream) -> bool { return s.state != .Opening }, &s)
		if s.state == .Failed {
			plat.log_error("Failed to open Core Audio stream (kind=%v, pid=%d, dev=%s)", kind, pid, device_id)
			s.state = .Free
			return plat.INVALID_STREAM
		}
		plat.log_info("%s Core Audio stream #%d (kind=%v, pid=%d, dev=%s)", answered ? "Opened" : "Still opening", u64(s.handle), kind, pid, device_id)
		return s.handle
	}
	return plat.INVALID_STREAM
}

// Once this returns, the callback no longer runs. The mutex must be locked.
@(private="file")
close_stream :: proc(s: ^Macos_Stream) {
	sync.atomic_store(&s.is_on, false)
	for sync.atomic_load(&s.in_callback) {
		thread.yield()
	}
	s.state = .Closing
}

macos_open_capture_device :: proc(ctx: rawptr, device_id: string, cb: plat.Audio_Capture_Proc, user_data: rawptr) -> plat.Stream_Handle {
	return open_stream(cast(^Macos_Audio_State)ctx, .Capture_Device, device_id, 0, cb, nil, user_data)
}

// Also silences the app's own output, until the stream is closed.
macos_open_process_loopback :: proc(ctx: rawptr, pid: u32, cb: plat.Audio_Capture_Proc, user_data: rawptr) -> plat.Stream_Handle {
	return open_stream(cast(^Macos_Audio_State)ctx, .Process_Loopback, "", pid, cb, nil, user_data)
}

macos_open_render_device :: proc(ctx: rawptr, device_id: string, cb: plat.Audio_Render_Proc, user_data: rawptr) -> plat.Stream_Handle {
	return open_stream(cast(^Macos_Audio_State)ctx, .Render_Device, device_id, 0, nil, cb, user_data)
}

macos_close_stream :: proc(ctx: rawptr, handle: plat.Stream_Handle) {
	st := cast(^Macos_Audio_State)ctx
	sync.mutex_lock(&st.mutex)
	defer sync.mutex_unlock(&st.mutex)
	for &s in st.streams {
		if s.handle == handle && s.state != .Free && s.state != .Closing {
			close_stream(&s)
			sync.cond_signal(&st.work_changed)
			return
		}
	}
}

macos_get_stream_format :: proc(ctx: rawptr, handle: plat.Stream_Handle) -> plat.Audio_Format {
	st := cast(^Macos_Audio_State)ctx
	sync.mutex_lock(&st.mutex)
	defer sync.mutex_unlock(&st.mutex)
	for &s in st.streams {
		if s.handle != handle {
			continue
		}
		#partial switch s.state {
		case .Opening:
			return {48000, 2}
		case .Open:
			return {sync.atomic_load_explicit(&s.sample_rate, .Relaxed), 2}
		}
	}
	return {}
}
