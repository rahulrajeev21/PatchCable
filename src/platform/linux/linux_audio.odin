package linux_platform

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import plat "../"

MAX_LINUX_STREAMS :: 64

// PipeWire converts to and from each device's own rate.
SAMPLE_RATE :: 48000

Linux_Stream_Kind :: enum u8 {
	Capture_Device,
	Process_Loopback,
	Render_Device,
}

Linux_Stream :: struct {
	active:        bool,
	handle:        plat.Stream_Handle,
	kind:          Linux_Stream_Kind,
	device_id:     [plat.MAX_ID_LEN]u8,
	device_id_len: int,
	pid:           u32,
	format:        plat.Audio_Format,

	capture_cb:    plat.Audio_Capture_Proc,
	render_cb:     plat.Audio_Render_Proc,
	user_data:     rawptr,

	stream:        ^pw_stream,
	listener:      spa_hook,
	links:         map[Port_Pair]^pw_proxy,
}

// PipeWire tells us about changes on its own thread, which holds the loop's lock while it runs our callbacks. The main
// thread takes the same lock, so everything here is used by one thread at a time.
Linux_Audio_State :: struct {
	initialized:       bool,
	loop:              ^pw_thread_loop,
	pw_ctx:            ^pw_context,
	streams:           [MAX_LINUX_STREAMS]Linux_Stream,
	next_handle:       u64,

	// One connection to PipeWire. It is made again if PipeWire restarts.
	core:              ^pw_core,
	core_listener:     spa_hook,
	registry:          ^pw_registry,
	registry_listener: spa_hook,
	bound:             map[u32]^Bound,
	metadata:          ^Bound,
	silence:           ^pw_proxy,
	graph:             Graph,
	lost:              bool,
	sync_pending:      bool,
	answers:           int,
}

// Something in PipeWire that we follow.
Bound :: struct {
	st:       ^Linux_Audio_State,
	id:       u32,
	proxy:    ^pw_proxy,
	listener: spa_hook,
}

make_linux_audio_backend :: proc(state: ^Linux_Audio_State) -> plat.Audio_Backend {
	return plat.Audio_Backend{
		ctx                    = state,
		init                   = linux_audio_init,
		shutdown               = linux_audio_shutdown,
		enumerate_endpoints    = linux_enumerate_endpoints,
		enumerate_app_sessions = linux_enumerate_app_sessions,
		open_capture_device    = linux_open_capture_device,
		open_process_loopback  = linux_open_process_loopback,
		open_render_device     = linux_open_render_device,
		close_stream           = linux_close_stream,
		get_stream_format      = linux_get_stream_format,
		// PipeWire could move an app to another output. We capture it and play a copy instead, so that the gain and
		// mute of its cables work.
		set_app_default_output   = nil,
		reset_app_default_output = nil,
	}
}

linux_audio_init :: proc(ctx: rawptr) -> bool {
	context.allocator = runtime.heap_allocator()
	st := cast(^Linux_Audio_State)ctx
	st^ = {}
	st.next_handle = 1

	pw_init(nil, nil)
	st.loop = pw_thread_loop_new("patchcable", nil)
	if st.loop == nil {
		return false
	}
	st.pw_ctx = pw_context_new(pw_thread_loop_get_loop(st.loop), nil, 0)
	if st.pw_ctx == nil || pw_thread_loop_start(st.loop) < 0 {
		linux_destroy_loop(st)
		return false
	}
	st.initialized = true

	pw_thread_loop_lock(st.loop)
	defer pw_thread_loop_unlock(st.loop)
	if connect(st) {
		plat.log_info("PipeWire connected")
	} else {
		plat.log_warn("PipeWire is not running. Trying again every time the devices are refreshed")
	}
	return true
}

linux_audio_shutdown :: proc(ctx: rawptr) {
	context.allocator = runtime.heap_allocator()
	st := cast(^Linux_Audio_State)ctx
	if !st.initialized {
		return
	}
	pw_thread_loop_lock(st.loop)
	for &s in st.streams {
		if s.active {
			close_stream(st, &s)
		}
	}
	if st.core != nil {
		// Apps must have their sound back before the connection ends.
		update(st)
		wait_for_answer(st)
		disconnect(st)
	}
	pw_thread_loop_unlock(st.loop)

	linux_destroy_loop(st)
	st.initialized = false
}

@(private="file")
linux_destroy_loop :: proc(st: ^Linux_Audio_State) {
	pw_thread_loop_stop(st.loop)
	if st.pw_ctx != nil {
		pw_context_destroy(st.pw_ctx)
		st.pw_ctx = nil
	}
	pw_thread_loop_destroy(st.loop)
	st.loop = nil
}

@(private="file")
connect :: proc(st: ^Linux_Audio_State) -> bool {
	st.lost = false
	st.core = pw_context_connect(st.pw_ctx, nil, 0)
	if st.core == nil {
		return false
	}
	pw_core_add_listener(st.core, &st.core_listener, &core_events, st)
	st.registry = pw_core_get_registry(st.core)
	pw_registry_add_listener(st.registry, &st.registry_listener, &registry_events, st)

	// The first answer lists everything, and the second has the details that we then asked for.
	if !wait_for_answer(st) || !wait_for_answer(st) {
		plat.log_error("PipeWire does not answer")
		disconnect(st)
		return false
	}
	update(st)
	return true
}

@(private="file")
disconnect :: proc(st: ^Linux_Audio_State) {
	for &s in st.streams {
		destroy_pw_stream(&s)
	}
	for _, b in st.bound {
		unbind(b)
	}
	delete(st.bound)
	st.bound = nil
	st.metadata = nil
	if st.silence != nil {
		pw_proxy_destroy(st.silence)
		st.silence = nil
	}
	spa_hook_remove(&st.registry_listener)
	pw_proxy_destroy(cast(^pw_proxy)st.registry)
	st.registry = nil
	spa_hook_remove(&st.core_listener)
	pw_core_disconnect(st.core)
	st.core = nil
	st.sync_pending = false
	graph_destroy(&st.graph)
}

// Waits until PipeWire has handled everything we sent.
@(private="file")
wait_for_answer :: proc(st: ^Linux_Audio_State) -> bool {
	before := st.answers
	pw_core_sync(st.core)
	if st.sync_pending {
		// An earlier question gets its answer first.
		before += 1
	}
	for st.answers <= before && !st.lost {
		if pw_thread_loop_timed_wait(st.loop, 1) != 0 {
			return false
		}
	}
	return !st.lost
}

// Asks for a call to update once PipeWire has sent everything that belongs to the current change.
@(private="file")
request_update :: proc(st: ^Linux_Audio_State) {
	if !st.sync_pending {
		st.sync_pending = true
		pw_core_sync(st.core)
	}
}

@(private="file")
core_events := pw_core_events{
	done = proc "c" (data: rawptr, id: u32, seq: c.int) {
		context = runtime.default_context()
		st := cast(^Linux_Audio_State)data
		if id != PW_ID_CORE {
			return
		}
		st.answers += 1
		if st.sync_pending {
			st.sync_pending = false
			update(st)
		}
		pw_thread_loop_signal(st.loop, false)
		free_all(context.temp_allocator)
	},
	error = proc "c" (data: rawptr, id: u32, seq, res: c.int, message: cstring) {
		EPIPE :: 32
		st := cast(^Linux_Audio_State)data
		// Other errors are about one object, such as a link to a device that has just gone.
		if id == PW_ID_CORE && res == -EPIPE {
			st.lost = true
			pw_thread_loop_signal(st.loop, false)
		}
	},
}

@(private="file")
registry_events := pw_registry_events{
	global = proc "c" (data: rawptr, id, permissions: u32, type: cstring, version: u32, props: ^spa_dict) {
		context = runtime.default_context()
		st := cast(^Linux_Audio_State)data
		switch string(type) {
		case PW_TYPE_PORT:
			graph_add_port(&st.graph, id, props)
		case PW_TYPE_NODE:
			graph_add_node_props(&st.graph, id, props)
			bind(st, id, type, PW_VERSION_NODE, &node_events)
		case PW_TYPE_CLIENT:
			bind(st, id, type, PW_VERSION_CLIENT, &client_events)
		case PW_TYPE_METADATA:
			if dict_get(props, "metadata.name") != "default" {
				return
			}
			st.metadata = bind(st, id, type, PW_VERSION_METADATA, &metadata_events)
		case:
			return
		}
		request_update(st)
	},
	global_remove = proc "c" (data: rawptr, id: u32) {
		context = runtime.default_context()
		st := cast(^Linux_Audio_State)data
		if b, ok := st.bound[id]; ok {
			if b == st.metadata {
				st.metadata = nil
			}
			unbind(b)
			delete_key(&st.bound, id)
		}
		graph_remove(&st.graph, id)
		request_update(st)
	},
}

@(private="file")
node_events := pw_node_events{
	info = proc "c" (data: rawptr, info: ^pw_node_info) {
		context = runtime.default_context()
		b := cast(^Bound)data
		if info.change_mask & PW_NODE_CHANGE_MASK_PROPS != 0 {
			graph_add_node_props(&b.st.graph, b.id, info.props)
		}
		if n, ok := &b.st.graph.nodes[b.id]; ok && info.state == PW_NODE_STATE_RUNNING {
			n.has_played = true
		}
		request_update(b.st)
	},
}

@(private="file")
client_events := pw_client_events{
	info = proc "c" (data: rawptr, info: ^pw_client_info) {
		context = runtime.default_context()
		b := cast(^Bound)data
		graph_add_client_props(&b.st.graph, b.id, info.props)
		request_update(b.st)
	},
}

@(private="file")
metadata_events := pw_metadata_events{
	property = proc "c" (data: rawptr, subject: u32, key, type, value: cstring) -> c.int {
		context = runtime.default_context()
		b := cast(^Bound)data
		graph_set(&b.st.graph, subject, string(key), string(value))
		request_update(b.st)
		return 0
	},
}

@(private="file")
bind :: proc(st: ^Linux_Audio_State, id: u32, type: cstring, version: u32, events: rawptr) -> ^Bound {
	proxy := pw_registry_bind(st.registry, id, type, version)
	if proxy == nil {
		return nil
	}
	b := new(Bound)
	b.st = st
	b.id = id
	b.proxy = proxy
	pw_proxy_add_object_listener(proxy, &b.listener, events, b)
	st.bound[id] = b
	return b
}

@(private="file")
unbind :: proc(b: ^Bound) {
	spa_hook_remove(&b.listener)
	pw_proxy_destroy(b.proxy)
	free(b)
}

// Makes PipeWire match the open streams.
@(private="file")
update :: proc(st: ^Linux_Audio_State) {
	graph_update_apps(&st.graph)
	silence_apps(st)
	for &s in st.streams {
		if s.active && s.stream != nil {
			update_links(st, &s)
		}
	}
}

@(private="file")
is_captured :: proc(st: ^Linux_Audio_State, app: u32) -> bool {
	for &s in st.streams {
		if s.active && s.kind == .Process_Loopback && s.pid == app {
			return true
		}
	}
	return false
}

// Moves captured apps to an output that nobody hears, and moves the others back. An app keeps playing there, so that it
// can be captured.
@(private="file")
silence_apps :: proc(st: ^Linux_Audio_State) {
	any_captured := false
	for &s in st.streams {
		any_captured |= s.active && s.kind == .Process_Loopback
	}
	// PipeWire's session manager remembers where apps played. With our process id in the name, it cannot send an app
	// back to a silent output from an earlier run.
	name := fmt.ctprintf("%s%d", SILENCE_PREFIX, os.get_pid())
	if any_captured && st.silence == nil {
		items := [?]spa_dict_item{
			{"factory.name", "support.null-audio-sink"},
			{"media.class", "Audio/Sink"},
			{"node.name", name},
			{"node.description", "PatchCable (silent)"},
			{"audio.position", "FL,FR"},
			{"priority.session", "-1"},
		}
		st.silence = pw_core_create_object(st.core, "adapter", PW_TYPE_NODE, PW_VERSION_NODE, &{0, len(items), raw_data(items[:])})
	}

	// PipeWire makes the output a moment later, and then this runs again.
	if silence := graph_find_device(&st.graph, string(name), true); silence != 0 && st.metadata != nil {
		target := Target{
			id     = fmt.tprintf("%d", silence),
			serial = st.graph.nodes[silence].props["object.serial"],
		}
		for id in st.graph.nodes {
			n := &st.graph.nodes[id]
			if n.app == 0 {
				continue
			}
			is_silent := n.target.id == target.id || (target.serial != "" && n.target.serial == target.serial)
			if is_captured(st, n.app) {
				if !is_silent {
					target_destroy(n.original)
					n.original = target_clone(n.target)
				}
				set_target(st, id, n, target)
			} else if is_silent {
				// The session manager may also have sent it here, because the app was here before.
				set_target(st, id, n, n.original)
				target_destroy(n.original)
				n.original = {}
			}
		}
	}

	if !any_captured && st.silence != nil {
		pw_proxy_destroy(st.silence)
		st.silence = nil
	}
}

@(private="file")
set_target :: proc(st: ^Linux_Audio_State, id: u32, n: ^Graph_Node, to: Target) {
	set :: proc(st: ^Linux_Audio_State, id: u32, key: cstring, now, to: string) {
		if now == to {
			return
		}
		value := to == "" ? nil : strings.clone_to_cstring(to, context.temp_allocator)
		pw_metadata_set_property(st.metadata.proxy, id, key, value == nil ? nil : "Spa:Id", value)
		// PipeWire repeats this to us later. Until then, do not send it again.
		graph_set(&st.graph, id, string(key), to)
	}
	set(st, id, "target.node", n.target.id, to.id)
	set(st, id, "target.object", n.target.serial, to.serial)
}

// Links a stream to its device or app. Apps open and close their own streams at any time.
@(private="file")
update_links :: proc(st: ^Linux_Audio_State, s: ^Linux_Stream) {
	node := pw_stream_get_node_id(s.stream)
	if node == PW_ID_ANY {
		return
	}
	g := &st.graph
	device_id := plat.buf_to_str(s.device_id[:], s.device_id_len)
	wanted := make([dynamic]Port_Pair, context.temp_allocator)
	switch s.kind {
	case .Capture_Device:
		device := graph_find_device(g, device_id, false)
		capture_links(graph_ports(g, device, true), graph_ports(g, node, false), &wanted)
	case .Process_Loopback:
		for id, n in g.nodes {
			if n.app == s.pid {
				capture_links(graph_ports(g, id, true), graph_ports(g, node, false), &wanted)
			}
		}
	case .Render_Device:
		device := graph_find_device(g, device_id, true)
		render_links(graph_ports(g, node, true), graph_ports(g, device, false), &wanted)
	}

	is_wanted :: proc(wanted: []Port_Pair, pair: Port_Pair) -> bool {
		for w in wanted {
			if w == pair {
				return true
			}
		}
		return false
	}
	old := make([dynamic]Port_Pair, context.temp_allocator)
	for pair in s.links {
		if !is_wanted(wanted[:], pair) {
			append(&old, pair)
		}
	}
	for pair in old {
		pw_proxy_destroy(s.links[pair])
		delete_key(&s.links, pair)
	}
	for pair in wanted {
		if pair in s.links {
			continue
		}
		items := [?]spa_dict_item{
			{"link.output.port", fmt.ctprintf("%d", pair[0])},
			{"link.input.port", fmt.ctprintf("%d", pair[1])},
		}
		link := pw_core_create_object(st.core, "link-factory", PW_TYPE_LINK, PW_VERSION_LINK, &{0, len(items), raw_data(items[:])})
		if link != nil {
			s.links[pair] = link
		}
	}
}

linux_enumerate_endpoints :: proc(ctx: rawptr, out_buf: []plat.Audio_Endpoint_Info) -> int {
	context.allocator = runtime.heap_allocator()
	st := cast(^Linux_Audio_State)ctx
	if !st.initialized {
		return 0
	}
	pw_thread_loop_lock(st.loop)
	defer pw_thread_loop_unlock(st.loop)
	if st.lost && st.core != nil {
		plat.log_warn("PipeWire stopped")
		disconnect(st)
	}
	if st.core == nil {
		if !connect(st) {
			return 0
		}
		plat.log_info("PipeWire connected")
	}
	return graph_endpoints(&st.graph, out_buf)
}

linux_enumerate_app_sessions :: proc(ctx: rawptr, out_buf: []plat.App_Session_Info) -> int {
	st := cast(^Linux_Audio_State)ctx
	if !st.initialized {
		return 0
	}
	pw_thread_loop_lock(st.loop)
	defer pw_thread_loop_unlock(st.loop)
	return graph_app_sessions(&st.graph, out_buf)
}

// Runs on PipeWire's real-time audio thread, so it must not allocate, lock or wait.
@(private="file")
on_process :: proc "c" (data: rawptr) {
	s := cast(^Linux_Stream)data
	b := pw_stream_dequeue_buffer(s.stream)
	if b == nil {
		return
	}
	defer pw_stream_queue_buffer(s.stream, b)
	if b.buffer.n_datas == 0 || b.buffer.datas[0].data == nil {
		return
	}
	d := &b.buffer.datas[0]
	frame_size := s.format.channels * size_of(f32)

	if s.kind == .Render_Device {
		frames := d.maxsize / frame_size
		if b.requested > 0 {
			frames = min(frames, u32(b.requested))
		}
		s.render_cb(s.user_data, cast([^]f32)d.data, frames, s.format)
		d.chunk.offset = 0
		d.chunk.stride = i32(frame_size)
		d.chunk.size = frames * frame_size
	} else {
		offset := min(d.chunk.offset, d.maxsize)
		size := min(d.chunk.size, d.maxsize - offset)
		samples := cast([^]f32)(uintptr(d.data) + uintptr(offset))
		s.capture_cb(s.user_data, samples, size / frame_size, s.format)
	}
}

@(private="file")
stream_events := pw_stream_events{
	process = on_process,
}

@(private="file")
open_stream :: proc(
	st: ^Linux_Audio_State,
	kind: Linux_Stream_Kind,
	device_id: string,
	pid: u32,
	cap_cb: plat.Audio_Capture_Proc,
	ren_cb: plat.Audio_Render_Proc,
	user_data: rawptr,
) -> plat.Stream_Handle {
	context.allocator = runtime.heap_allocator()
	if !st.initialized {
		return plat.INVALID_STREAM
	}
	pw_thread_loop_lock(st.loop)
	defer pw_thread_loop_unlock(st.loop)
	if st.core == nil || st.lost {
		return plat.INVALID_STREAM
	}

	for &s in st.streams {
		if s.active {
			continue
		}
		s = {}
		s.active = true
		s.handle = plat.Stream_Handle(st.next_handle)
		st.next_handle += 1
		s.kind = kind
		s.device_id_len = plat.copy_str_to_buf(s.device_id[:], device_id)
		s.pid = pid
		s.capture_cb = cap_cb
		s.render_cb = ren_cb
		s.user_data = user_data
		s.format = {sample_rate = SAMPLE_RATE, channels = 2}
		if kind == .Render_Device {
			device := graph_find_device(&st.graph, device_id, true)
			if len(graph_ports(&st.graph, device, false)) == 1 {
				s.format.channels = 1
			}
		}
		if !create_pw_stream(st, &s) {
			plat.log_error("Failed to open PipeWire stream (kind=%v, pid=%d, dev=%s)", kind, pid, device_id)
			close_stream(st, &s)
			return plat.INVALID_STREAM
		}
		if kind == .Process_Loopback && st.metadata == nil {
			plat.log_warn("PipeWire has no session manager, such as WirePlumber, so PID %d will also be heard on its own output", pid)
		}
		update(st)
		plat.log_info("Opened PipeWire stream #%d (kind=%v, pid=%d, dev=%s)", u64(s.handle), kind, pid, device_id)
		return s.handle
	}
	return plat.INVALID_STREAM
}

// Makes a stream that is not connected to anything yet.
@(private="file")
create_pw_stream :: proc(st: ^Linux_Audio_State, s: ^Linux_Stream) -> bool {
	is_render := s.kind == .Render_Device
	items := [?]spa_dict_item{
		{"media.type", "Audio"},
		{"media.category", is_render ? "Playback" : "Capture"},
		{"media.name", "PatchCable"},
		{"node.description", "PatchCable"},
		// How much audio to handle at a time. PipeWire may use more if another program asks for it.
		{"node.latency", "512/48000"},
		// We make the links ourselves, so that a stream never moves to another device on its own.
		{"node.autoconnect", "false"},
		{"state.restore-props", "false"},
		{"state.restore-target", "false"},
	}
	s.stream = pw_stream_new(st.core, "patchcable", pw_properties_new_dict(&{0, len(items), raw_data(items[:])}))
	if s.stream == nil {
		return false
	}
	pw_stream_add_listener(s.stream, &s.listener, &stream_events, s)
	param := make_format_param(s.format.sample_rate, s.format.channels)
	params := [1]rawptr{&param}
	direction := is_render ? PW_DIRECTION_OUTPUT : PW_DIRECTION_INPUT
	flags := PW_STREAM_FLAG_MAP_BUFFERS | PW_STREAM_FLAG_RT_PROCESS
	return pw_stream_connect(s.stream, direction, PW_ID_ANY, flags, raw_data(params[:]), 1) >= 0
}

// Once this returns, the stream's callback no longer runs.
@(private="file")
destroy_pw_stream :: proc(s: ^Linux_Stream) {
	for _, link in s.links {
		pw_proxy_destroy(link)
	}
	delete(s.links)
	s.links = nil
	if s.stream != nil {
		pw_stream_destroy(s.stream)
		s.stream = nil
	}
}

@(private="file")
close_stream :: proc(st: ^Linux_Audio_State, s: ^Linux_Stream) {
	destroy_pw_stream(s)
	s.active = false
	if st.core != nil {
		update(st)
	}
}

linux_open_capture_device :: proc(ctx: rawptr, device_id: string, cb: plat.Audio_Capture_Proc, user_data: rawptr) -> plat.Stream_Handle {
	return open_stream(cast(^Linux_Audio_State)ctx, .Capture_Device, device_id, 0, cb, nil, user_data)
}

// Also silences the app's own output, until the stream is closed.
linux_open_process_loopback :: proc(ctx: rawptr, pid: u32, cb: plat.Audio_Capture_Proc, user_data: rawptr) -> plat.Stream_Handle {
	return open_stream(cast(^Linux_Audio_State)ctx, .Process_Loopback, "", pid, cb, nil, user_data)
}

linux_open_render_device :: proc(ctx: rawptr, device_id: string, cb: plat.Audio_Render_Proc, user_data: rawptr) -> plat.Stream_Handle {
	return open_stream(cast(^Linux_Audio_State)ctx, .Render_Device, device_id, 0, nil, cb, user_data)
}

linux_close_stream :: proc(ctx: rawptr, handle: plat.Stream_Handle) {
	context.allocator = runtime.heap_allocator()
	st := cast(^Linux_Audio_State)ctx
	if !st.initialized {
		return
	}
	pw_thread_loop_lock(st.loop)
	defer pw_thread_loop_unlock(st.loop)
	for &s in st.streams {
		if s.active && s.handle == handle {
			close_stream(st, &s)
			return
		}
	}
}

linux_get_stream_format :: proc(ctx: rawptr, handle: plat.Stream_Handle) -> plat.Audio_Format {
	st := cast(^Linux_Audio_State)ctx
	if !st.initialized {
		return {}
	}
	pw_thread_loop_lock(st.loop)
	defer pw_thread_loop_unlock(st.loop)
	for &s in st.streams {
		// The stream is gone if PipeWire has stopped.
		if s.active && s.handle == handle && s.stream != nil {
			return s.format
		}
	}
	return {}
}
