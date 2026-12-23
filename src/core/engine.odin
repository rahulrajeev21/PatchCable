package core

import "core:sync"
import "core:thread"
import plat "../platform"

MAX_ACTIVE_SOURCES :: 32
MAX_ACTIVE_DESTS   :: 32
MAX_ACTIVE_LINKS   :: 64
MIX_TEMP_SAMPLES   :: 4096

Source_Stream :: struct {
	active:      bool,
	node_id:     Node_ID,
	kind:        Node_Kind,
	pid:         u32,
	handle:      plat.Stream_Handle,
	format:      plat.Audio_Format,
	peak_level:  f32,
	engine:      ^Audio_Engine,
	self_idx:    int,
	in_callback: bool,
}

Dest_Stream :: struct {
	active:      bool,
	node_id:     Node_ID,
	handle:      plat.Stream_Handle,
	format:      plat.Audio_Format,
	peak_level:  f32,
	engine:      ^Audio_Engine,
	self_idx:    int,
	in_callback: bool,
}

// An app that the OS plays on one of its cables' destinations by itself.
App_Redirect :: struct {
	active:  bool,
	pid:     u32,
	dest_id: Node_ID,
}

Audio_Engine :: struct {
	backend:       ^plat.Audio_Backend,
	sb:            ^Switchboard,
	last_version:  u64,

	sources:       [MAX_ACTIVE_SOURCES]Source_Stream,
	dests:         [MAX_ACTIVE_DESTS]Dest_Stream,
	links:         [MAX_ACTIVE_LINKS]Route_Link,

	redirects:     [MAX_ACTIVE_SOURCES]App_Redirect,
}

engine_init :: proc(eng: ^Audio_Engine, sb: ^Switchboard, backend: ^plat.Audio_Backend) {
	eng^ = {}
	eng.sb = sb
	eng.backend = backend
	eng.last_version = max(u64)
}

engine_shutdown :: proc(eng: ^Audio_Engine) {
	for i in 0 ..< MAX_ACTIVE_LINKS {
		if eng.links[i].active {
			link_remove(eng, &eng.links[i])
		}
	}
	close_unused_streams(eng)
	for i in 0 ..< MAX_ACTIVE_SOURCES {
		if eng.redirects[i].active {
			redirect_release(eng, &eng.redirects[i])
		}
	}
}

// Stops both audio threads from using a link. Once this returns, its slot can be used again.
@(private="file")
link_remove :: proc(eng: ^Audio_Engine, link: ^Route_Link) {
	sync.atomic_store(&link.active, false)
	for sync.atomic_load(&eng.sources[link.source_idx].in_callback) ||
	    sync.atomic_load(&eng.dests[link.dest_idx].in_callback) {
		thread.yield()
	}
}

@(private="file")
close_stream :: proc(eng: ^Audio_Engine, handle: ^plat.Stream_Handle) {
	if handle^ != plat.INVALID_STREAM && eng.backend != nil && eng.backend.close_stream != nil {
		eng.backend.close_stream(eng.backend.ctx, handle^)
	}
	handle^ = plat.INVALID_STREAM
}

@(private="file")
close_unused_streams :: proc(eng: ^Audio_Engine) {
	source_used: [MAX_ACTIVE_SOURCES]bool
	dest_used:   [MAX_ACTIVE_DESTS]bool
	for i in 0 ..< MAX_ACTIVE_LINKS {
		if eng.links[i].active {
			source_used[eng.links[i].source_idx] = true
			dest_used[eng.links[i].dest_idx] = true
		}
	}
	for i in 0 ..< MAX_ACTIVE_SOURCES {
		s := &eng.sources[i]
		if s.active && !source_used[i] {
			close_stream(eng, &s.handle)
			s.active = false
			clear_meter(eng, s.node_id)
		}
	}
	for i in 0 ..< MAX_ACTIVE_DESTS {
		d := &eng.dests[i]
		if d.active && !dest_used[i] {
			close_stream(eng, &d.handle)
			d.active = false
			clear_meter(eng, d.node_id)
		}
	}
}

@(private="file")
clear_meter :: proc(eng: ^Audio_Engine, id: Node_ID) {
	if n := find_node(eng.sb, id); n != nil {
		n.peak_level = 0
	}
}

@(private="file")
redirect_release :: proc(eng: ^Audio_Engine, r: ^App_Redirect) {
	if eng.backend != nil && eng.backend.reset_app_default_output != nil {
		eng.backend.reset_app_default_output(eng.backend.ctx, r.pid)
	}
	r^ = {}
}

@(private="file")
on_source_capture :: proc "c" (user_data: rawptr, samples: [^]f32, frame_count: u32, format: plat.Audio_Format) {
	src := cast(^Source_Stream)user_data
	if src == nil || src.engine == nil || frame_count == 0 || format.channels == 0 {
		return
	}
	eng := src.engine
	sync.atomic_store(&src.in_callback, true)
	defer sync.atomic_store(&src.in_callback, false)

	src.format = format
	sample_count := frame_count * format.channels
	peak := compute_peak(samples[:sample_count])
	src.peak_level = peak

	for i in 0 ..< MAX_ACTIVE_LINKS {
		link := &eng.links[i]
		if sync.atomic_load(&link.active) && link.source_idx == src.self_idx {
			link_write(link, samples, frame_count, format)
		}
	}
}

@(private="file")
on_dest_render :: proc "c" (user_data: rawptr, samples: [^]f32, frame_count: u32, format: plat.Audio_Format) {
	dst := cast(^Dest_Stream)user_data
	if dst == nil || dst.engine == nil || frame_count == 0 || format.channels == 0 {
		return
	}
	sample_count := frame_count * format.channels
	for i in 0 ..< sample_count {
		samples[i] = 0
	}

	eng := dst.engine
	sync.atomic_store(&dst.in_callback, true)
	defer sync.atomic_store(&dst.in_callback, false)

	dst.format = format
	for i in 0 ..< MAX_ACTIVE_LINKS {
		link := &eng.links[i]
		if sync.atomic_load(&link.active) && link.dest_idx == dst.self_idx {
			link_mix(link, samples, frame_count, format)
		}
	}

	clamp_audio_buffer(samples[:sample_count])
	dst.peak_level = compute_peak(samples[:sample_count])
}

@(private="file")
ensure_source_slot :: proc(eng: ^Audio_Engine, node: ^Node) -> int {
	for i in 0 ..< MAX_ACTIVE_SOURCES {
		if eng.sources[i].active && eng.sources[i].node_id == node.id {
			return i
		}
	}
	for i in 0 ..< MAX_ACTIVE_SOURCES {
		if !eng.sources[i].active {
			s := &eng.sources[i]
			s^ = {}
			s.active = true
			s.node_id = node.id
			s.kind = node.kind
			s.pid = node.pid
			s.format = node.format
			s.engine = eng
			s.self_idx = i
			return i
		}
	}
	return -1
}

@(private="file")
ensure_dest_slot :: proc(eng: ^Audio_Engine, node: ^Node) -> int {
	for i in 0 ..< MAX_ACTIVE_DESTS {
		if eng.dests[i].active && eng.dests[i].node_id == node.id {
			return i
		}
	}
	for i in 0 ..< MAX_ACTIVE_DESTS {
		if !eng.dests[i].active {
			d := &eng.dests[i]
			d^ = {}
			d.active = true
			d.node_id = node.id
			d.format = node.format
			d.engine = eng
			d.self_idx = i
			return i
		}
	}
	return -1
}

engine_sync :: proc(eng: ^Audio_Engine) {
	if eng.sb == nil || eng.backend == nil {
		return
	}

	for i in 0 ..< MAX_ACTIVE_SOURCES {
		if eng.sources[i].active {
			if n := find_node(eng.sb, eng.sources[i].node_id); n != nil {
				n.peak_level = max(n.peak_level * 0.80, eng.sources[i].peak_level)
			}
		}
	}
	for i in 0 ..< MAX_ACTIVE_DESTS {
		if eng.dests[i].active {
			if n := find_node(eng.sb, eng.dests[i].node_id); n != nil {
				n.peak_level = max(n.peak_level * 0.80, eng.dests[i].peak_level)
			}
		}
	}

	if eng.sb.graph_version == eng.last_version {
		return
	}
	eng.last_version = eng.sb.graph_version

	engine_rebuild_routes(eng)
}

// Changes only what differs from the cables, so that the other cables keep playing.
engine_rebuild_routes :: proc(eng: ^Audio_Engine) {
	sb := eng.sb
	update_redirects(eng)

	for i in 0 ..< MAX_ACTIVE_LINKS {
		link := &eng.links[i]
		if !link.active {
			continue
		}
		c := find_cable(sb, link.cable_id)
		if c == nil || is_played_by_os(eng, c) {
			link_remove(eng, link)
		} else {
			link_set_gain(link, c.gain, c.muted)
		}
	}
	close_unused_streams(eng)

	for i in 0 ..< MAX_CABLES {
		c := &sb.cables[i]
		if !c.active || find_link(eng, c.id) != nil || is_played_by_os(eng, c) {
			continue
		}
		src := find_node(sb, c.source_id)
		dst := find_node(sb, c.dest_id)
		if src == nil || dst == nil {
			continue
		}
		link := find_free_link(eng)
		if link == nil {
			break
		}
		s_idx := ensure_source_slot(eng, src)
		d_idx := ensure_dest_slot(eng, dst)
		if s_idx < 0 || d_idx < 0 {
			continue
		}
		link_init(link, c.gain, c.muted)
		link.cable_id = c.id
		link.source_idx = s_idx
		link.dest_idx = d_idx
		sync.atomic_store(&link.active, true)
	}
	// A slot is left over if only one end of a cable got one.
	close_unused_streams(eng)

	open_streams(eng)
}

@(private="file")
find_link :: proc(eng: ^Audio_Engine, id: Cable_ID) -> ^Route_Link {
	for i in 0 ..< MAX_ACTIVE_LINKS {
		if eng.links[i].active && eng.links[i].cable_id == id {
			return &eng.links[i]
		}
	}
	return nil
}

@(private="file")
find_free_link :: proc(eng: ^Audio_Engine) -> ^Route_Link {
	for i in 0 ..< MAX_ACTIVE_LINKS {
		if !eng.links[i].active {
			return &eng.links[i]
		}
	}
	return nil
}

@(private="file")
find_redirect :: proc(eng: ^Audio_Engine, pid: u32) -> ^App_Redirect {
	for i in 0 ..< MAX_ACTIVE_SOURCES {
		if eng.redirects[i].active && eng.redirects[i].pid == pid {
			return &eng.redirects[i]
		}
	}
	return nil
}

// Whether the OS plays this cable, so that no audio has to pass through PatchCable.
@(private="file")
is_played_by_os :: proc(eng: ^Audio_Engine, c: ^Cable) -> bool {
	src := find_node(eng.sb, c.source_id)
	if src == nil || src.kind != .App_Output || c.muted || abs(c.gain - 1.0) >= 0.01 {
		return false
	}
	r := find_redirect(eng, src.pid)
	return r != nil && r.dest_id == c.dest_id
}

// The destination that the OS should play an app on: a virtual one if there is a cable to one, or else the first.
@(private="file")
choose_redirect_dest :: proc(sb: ^Switchboard, app: ^Node) -> ^Node {
	chosen: ^Node
	for i in 0 ..< MAX_CABLES {
		c := &sb.cables[i]
		if !c.active || c.source_id != app.id {
			continue
		}
		dst := find_node(sb, c.dest_id)
		if dst == nil {
			continue
		}
		if dst.kind == .Virtual_Output {
			return dst
		}
		if chosen == nil {
			chosen = dst
		}
	}
	return chosen
}

@(private="file")
update_redirects :: proc(eng: ^Audio_Engine) {
	sb := eng.sb
	backend := eng.backend
	if backend.set_app_default_output == nil {
		return
	}

	// Give apps without cables their own output back.
	for i in 0 ..< MAX_ACTIVE_SOURCES {
		r := &eng.redirects[i]
		if !r.active {
			continue
		}
		app := find_node_by_pid(sb, r.pid)
		if app == nil || choose_redirect_dest(sb, app) == nil {
			redirect_release(eng, r)
		}
	}

	for i in 0 ..< MAX_NODES {
		app := &sb.nodes[i]
		if !app.present || app.kind != .App_Output {
			continue
		}
		dst := choose_redirect_dest(sb, app)
		if dst == nil {
			continue
		}
		r := find_redirect(eng, app.pid)
		if r != nil && r.dest_id == dst.id {
			continue
		}
		if r == nil {
			for j in 0 ..< MAX_ACTIVE_SOURCES {
				if !eng.redirects[j].active {
					r = &eng.redirects[j]
					break
				}
			}
		}
		if r == nil {
			continue
		}
		if backend.set_app_default_output(backend.ctx, app.pid, node_device_id(dst)) {
			r^ = {active = true, pid = app.pid, dest_id = dst.id}
		} else if r.active {
			redirect_release(eng, r)
		}
	}
}

// Opens the streams that are not open yet, and those that have stopped working.
@(private="file")
open_streams :: proc(eng: ^Audio_Engine) {
	sb := eng.sb
	backend := eng.backend

	is_open :: proc(eng: ^Audio_Engine, handle: ^plat.Stream_Handle) -> bool {
		if handle^ == plat.INVALID_STREAM {
			return false
		}
		get_format := eng.backend.get_stream_format
		if get_format != nil && get_format(eng.backend.ctx, handle^).sample_rate == 0 {
			close_stream(eng, handle)
			return false
		}
		return true
	}

	for i in 0 ..< MAX_ACTIVE_DESTS {
		d := &eng.dests[i]
		if !d.active || is_open(eng, &d.handle) {
			continue
		}
		node := find_node(sb, d.node_id)
		if node != nil && backend.open_render_device != nil {
			d.handle = backend.open_render_device(backend.ctx, node_device_id(node), on_dest_render, d)
		}
	}

	for i in 0 ..< MAX_ACTIVE_SOURCES {
		s := &eng.sources[i]
		if !s.active || is_open(eng, &s.handle) {
			continue
		}
		node := find_node(sb, s.node_id)
		if node == nil {
			continue
		}
		if s.kind == .App_Output {
			if backend.open_process_loopback != nil {
				s.handle = backend.open_process_loopback(backend.ctx, s.pid, on_source_capture, s)
			}
		} else {
			if backend.open_capture_device != nil {
				s.handle = backend.open_capture_device(backend.ctx, node_device_id(node), on_source_capture, s)
			}
		}
	}
}
