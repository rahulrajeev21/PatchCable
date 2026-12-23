package core_tests

import "core:testing"
import core "../../src/core"
import plat "../../src/platform"

Mock_Stream :: struct {
	active:      bool,
	handle:      plat.Stream_Handle,
	is_render:   bool,
	is_loopback: bool,
	device_id:   string,
	pid:         u32,
	format:      plat.Audio_Format,
	capture_cb:  plat.Audio_Capture_Proc,
	render_cb:   plat.Audio_Render_Proc,
	user_data:   rawptr,
}

Mock_OS_Redirect :: struct {
	pid:       u32,
	device_id: string,
}

Mock_Backend_State :: struct {
	endpoints:      [8]plat.Audio_Endpoint_Info,
	ep_count:       int,
	sessions:       [8]plat.App_Session_Info,
	sess_count:     int,

	streams:        [16]Mock_Stream,
	next_handle:    u64,

	redirects:      [8]Mock_OS_Redirect,
	redirect_count: int,
	resets:         [8]u32,
	reset_count:    int,
}

@(private="file")
mock_make_backend :: proc(st: ^Mock_Backend_State) -> plat.Audio_Backend {
	st.next_handle = 1
	return plat.Audio_Backend{
		ctx = st,
		enumerate_endpoints = proc(ctx: rawptr, out_buf: []plat.Audio_Endpoint_Info) -> int {
			m := cast(^Mock_Backend_State)ctx
			n := min(m.ep_count, len(out_buf))
			for i in 0 ..< n {
				out_buf[i] = m.endpoints[i]
			}
			return n
		},
		enumerate_app_sessions = proc(ctx: rawptr, out_buf: []plat.App_Session_Info) -> int {
			m := cast(^Mock_Backend_State)ctx
			n := min(m.sess_count, len(out_buf))
			for i in 0 ..< n {
				out_buf[i] = m.sessions[i]
			}
			return n
		},
		open_capture_device = proc(ctx: rawptr, device_id: string, cb: plat.Audio_Capture_Proc, user_data: rawptr) -> plat.Stream_Handle {
			m := cast(^Mock_Backend_State)ctx
			for i in 0 ..< len(m.streams) {
				if !m.streams[i].active {
					h := plat.Stream_Handle(m.next_handle)
					m.next_handle += 1
					m.streams[i] = Mock_Stream{
						active     = true,
						handle     = h,
						is_render  = false,
						device_id  = device_id,
						format     = {sample_rate = 44100, channels = 1},
						capture_cb = cb,
						user_data  = user_data,
					}
					return h
				}
			}
			return plat.INVALID_STREAM
		},
		open_process_loopback = proc(ctx: rawptr, pid: u32, cb: plat.Audio_Capture_Proc, user_data: rawptr) -> plat.Stream_Handle {
			m := cast(^Mock_Backend_State)ctx
			for i in 0 ..< len(m.streams) {
				if !m.streams[i].active {
					h := plat.Stream_Handle(m.next_handle)
					m.next_handle += 1
					m.streams[i] = Mock_Stream{
						active      = true,
						handle      = h,
						is_render   = false,
						is_loopback = true,
						pid         = pid,
						format      = {sample_rate = 48000, channels = 2},
						capture_cb  = cb,
						user_data   = user_data,
					}
					return h
				}
			}
			return plat.INVALID_STREAM
		},
		open_render_device = proc(ctx: rawptr, device_id: string, cb: plat.Audio_Render_Proc, user_data: rawptr) -> plat.Stream_Handle {
			m := cast(^Mock_Backend_State)ctx
			for i in 0 ..< len(m.streams) {
				if !m.streams[i].active {
					h := plat.Stream_Handle(m.next_handle)
					m.next_handle += 1
					m.streams[i] = Mock_Stream{
						active    = true,
						handle    = h,
						is_render = true,
						device_id = device_id,
						format    = {sample_rate = 48000, channels = 2},
						render_cb = cb,
						user_data = user_data,
					}
					return h
				}
			}
			return plat.INVALID_STREAM
		},
		close_stream = proc(ctx: rawptr, handle: plat.Stream_Handle) {
			m := cast(^Mock_Backend_State)ctx
			for i in 0 ..< len(m.streams) {
				if m.streams[i].active && m.streams[i].handle == handle {
					m.streams[i].active = false
					return
				}
			}
		},
		get_stream_format = proc(ctx: rawptr, handle: plat.Stream_Handle) -> plat.Audio_Format {
			m := cast(^Mock_Backend_State)ctx
			for i in 0 ..< len(m.streams) {
				if m.streams[i].active && m.streams[i].handle == handle {
					return m.streams[i].format
				}
			}
			return {48000, 2}
		},
		set_app_default_output = proc(ctx: rawptr, pid: u32, device_id: string) -> bool {
			m := cast(^Mock_Backend_State)ctx
			if m.redirect_count < len(m.redirects) {
				m.redirects[m.redirect_count] = {pid = pid, device_id = device_id}
				m.redirect_count += 1
			}
			return true
		},
		reset_app_default_output = proc(ctx: rawptr, pid: u32) -> bool {
			m := cast(^Mock_Backend_State)ctx
			if m.reset_count < len(m.resets) {
				m.resets[m.reset_count] = pid
				m.reset_count += 1
			}
			return true
		},
	}
}

@(test)
test_engine_mic_to_headphones_audio_flow :: proc(t: ^testing.T) {
	mock_state: Mock_Backend_State
	mock_state.endpoints[0] = {kind = .Hardware_Input, format = {44100, 1}, is_active = true}
	mock_state.endpoints[0].id_len = plat.copy_str_to_buf(mock_state.endpoints[0].id[:], "mic-1")
	mock_state.endpoints[0].name_len = plat.copy_str_to_buf(mock_state.endpoints[0].name[:], "USB Mic")

	mock_state.endpoints[1] = {kind = .Hardware_Output, format = {48000, 2}, is_active = true}
	mock_state.endpoints[1].id_len = plat.copy_str_to_buf(mock_state.endpoints[1].id[:], "hp-1")
	mock_state.endpoints[1].name_len = plat.copy_str_to_buf(mock_state.endpoints[1].name[:], "Headphones")
	mock_state.ep_count = 2

	backend := mock_make_backend(&mock_state)

	sb := new(core.Switchboard)
	defer free(sb)
	core.switchboard_init(sb)
	core.sync_from_platform(sb, &backend)

	eng := new(core.Audio_Engine)
	defer free(eng)
	core.engine_init(eng, sb, &backend)
	defer core.engine_shutdown(eng)

	mic := core.find_node_by_name_and_side(sb, "USB Mic", .Source)
	hp  := core.find_node_by_name_and_side(sb, "Headphones", .Destination)
	testing.expect(t, mic != nil && hp != nil, "Both nodes should be discovered")

	_, ok := core.connect_cable(sb, mic.id, hp.id)
	testing.expect(t, ok, "Cable should connect")
	core.engine_sync(eng)

	cap_s, ren_s: ^Mock_Stream
	for i in 0 ..< len(mock_state.streams) {
		s := &mock_state.streams[i]
		if !s.active { continue }
		if s.is_render { ren_s = s } else { cap_s = s }
	}
	testing.expect(t, cap_s != nil && ren_s != nil, "Both capture and render streams should be open")

	in_samples: [441]f32
	for i in 0 ..< len(in_samples) {
		in_samples[i] = 0.6
	}
	// Playback starts once there is enough audio to keep going.
	for _ in 0 ..< 3 {
		cap_s.capture_cb(cap_s.user_data, raw_data(in_samples[:]), 441, cap_s.format)
	}

	out_samples: [480 * 2]f32
	ren_s.render_cb(ren_s.user_data, raw_data(out_samples[:]), 480, ren_s.format)

	testing.expect(t, abs(out_samples[10] - 0.6) < 0.01, "Expected ~0.6 on L channel")
	testing.expect(t, abs(out_samples[11] - 0.6) < 0.01, "Expected ~0.6 on R channel")
}

@(test)
test_engine_silent_chrome_to_obs_and_vlc_to_speakers :: proc(t: ^testing.T) {
	mock_state: Mock_Backend_State
	mock_state.endpoints[0] = {kind = .Hardware_Output, format = {48000, 2}, is_active = true}
	mock_state.endpoints[0].id_len = plat.copy_str_to_buf(mock_state.endpoints[0].id[:], "spk-1")
	mock_state.endpoints[0].name_len = plat.copy_str_to_buf(mock_state.endpoints[0].name[:], "Speakers")

	mock_state.endpoints[1] = {kind = .Hardware_Output, format = {48000, 2}, is_active = true}
	mock_state.endpoints[1].id_len = plat.copy_str_to_buf(mock_state.endpoints[1].id[:], "hp-1")
	mock_state.endpoints[1].name_len = plat.copy_str_to_buf(mock_state.endpoints[1].name[:], "Headphones")

	mock_state.endpoints[2] = {kind = .Virtual_Output, format = {48000, 2}, is_active = true}
	mock_state.endpoints[2].id_len = plat.copy_str_to_buf(mock_state.endpoints[2].id[:], "vbcable-in")
	mock_state.endpoints[2].name_len = plat.copy_str_to_buf(mock_state.endpoints[2].name[:], "VB-Cable (to OBS)")
	mock_state.ep_count = 3

	mock_state.sessions[0] = {pid = 4000, is_active = true}
	mock_state.sessions[0].name_len = plat.copy_str_to_buf(mock_state.sessions[0].name[:], "chrome.exe")

	mock_state.sessions[1] = {pid = 5000, is_active = true}
	mock_state.sessions[1].name_len = plat.copy_str_to_buf(mock_state.sessions[1].name[:], "vlc.exe")
	mock_state.sess_count = 2

	backend := mock_make_backend(&mock_state)

	sb := new(core.Switchboard)
	defer free(sb)
	core.switchboard_init(sb)
	core.sync_from_platform(sb, &backend)

	eng := new(core.Audio_Engine)
	defer free(eng)
	core.engine_init(eng, sb, &backend)
	defer core.engine_shutdown(eng)

	chrome := core.find_node_by_name_and_side(sb, "chrome.exe", .Source)
	vlc    := core.find_node_by_name_and_side(sb, "vlc.exe", .Source)
	spk    := core.find_node_by_name_and_side(sb, "Speakers", .Destination)
	hp     := core.find_node_by_name_and_side(sb, "Headphones", .Destination)
	vb     := core.find_node_by_name_and_side(sb, "VB-Cable (to OBS)", .Destination)

	core.connect_cable(sb, vlc.id, spk.id)
	core.connect_cable(sb, chrome.id, vb.id)
	core.connect_cable(sb, chrome.id, hp.id)
	core.engine_sync(eng)

	vlc_redirected := false
	chrome_redirected_to_vb := false
	for i in 0 ..< mock_state.redirect_count {
		r := mock_state.redirects[i]
		if r.pid == 5000 && r.device_id == "spk-1" {
			vlc_redirected = true
		}
		if r.pid == 4000 && r.device_id == "vbcable-in" {
			chrome_redirected_to_vb = true
		}
	}
	testing.expect(t, vlc_redirected, "VLC should be OS-redirected to Speakers")
	testing.expect(t, chrome_redirected_to_vb, "Chrome should be OS-redirected to silent VB-Cable sink")

	chrome_loopback_open := false
	hp_render_open := false
	for i in 0 ..< len(mock_state.streams) {
		s := &mock_state.streams[i]
		if !s.active { continue }
		if s.is_loopback && s.pid == 4000 { chrome_loopback_open = true }
		if s.is_render && s.device_id == "hp-1" { hp_render_open = true }
	}
	testing.expect(t, chrome_loopback_open, "Process Loopback should open for Chrome fan-out")
	testing.expect(t, hp_render_open, "Render stream should open for Headphones fan-out")
}

@(private="file")
add_endpoint :: proc(m: ^Mock_Backend_State, kind: plat.Endpoint_Kind, id: string) {
	e := &m.endpoints[m.ep_count]
	m.ep_count += 1
	e^ = {kind = kind, format = {48000, 2}, is_active = true}
	e.id_len = plat.copy_str_to_buf(e.id[:], id)
	e.name_len = plat.copy_str_to_buf(e.name[:], id)
}

@(private="file")
add_app :: proc(m: ^Mock_Backend_State, pid: u32, name: string) {
	a := &m.sessions[m.sess_count]
	m.sess_count += 1
	a^ = {pid = pid, is_active = true}
	a.name_len = plat.copy_str_to_buf(a.name[:], name)
}

@(private="file")
open_stream_count :: proc(m: ^Mock_Backend_State) -> int {
	count := 0
	for s in m.streams {
		if s.active {
			count += 1
		}
	}
	return count
}

@(test)
test_engine_changes_do_not_reopen_other_streams :: proc(t: ^testing.T) {
	mock_state: Mock_Backend_State
	add_endpoint(&mock_state, .Hardware_Input, "mic")
	add_endpoint(&mock_state, .Hardware_Input, "line")
	add_endpoint(&mock_state, .Hardware_Output, "speakers")
	backend := mock_make_backend(&mock_state)

	sb := new(core.Switchboard)
	defer free(sb)
	core.switchboard_init(sb)
	core.sync_from_platform(sb, &backend)
	eng := new(core.Audio_Engine)
	defer free(eng)
	core.engine_init(eng, sb, &backend)

	mic  := core.find_node_by_name_and_side(sb, "mic", .Source)
	line := core.find_node_by_name_and_side(sb, "line", .Source)
	spk  := core.find_node_by_name_and_side(sb, "speakers", .Destination)
	first, _ := core.connect_cable(sb, mic.id, spk.id)
	core.engine_sync(eng)
	testing.expect_value(t, open_stream_count(&mock_state), 2)
	opened := mock_state.next_handle

	core.set_cable_gain(sb, first, 0.5)
	core.engine_sync(eng)
	core.toggle_cable_mute(sb, first)
	core.engine_sync(eng)
	add_app(&mock_state, 7, "player")
	core.sync_from_platform(sb, &backend)
	core.engine_sync(eng)
	testing.expect_value(t, mock_state.next_handle, opened)

	second, _ := core.connect_cable(sb, line.id, spk.id)
	core.engine_sync(eng)
	testing.expect_value(t, mock_state.next_handle, opened + 1)
	core.disconnect_cable(sb, first)
	core.engine_sync(eng)
	testing.expect_value(t, mock_state.next_handle, opened + 1)
	testing.expect_value(t, open_stream_count(&mock_state), 2)

	core.disconnect_cable(sb, second)
	core.engine_sync(eng)
	testing.expect_value(t, open_stream_count(&mock_state), 0)
	core.engine_shutdown(eng)
}

@(test)
test_engine_gives_apps_their_output_back :: proc(t: ^testing.T) {
	mock_state: Mock_Backend_State
	add_endpoint(&mock_state, .Hardware_Output, "speakers")
	add_app(&mock_state, 7, "player")
	add_app(&mock_state, 8, "browser")
	backend := mock_make_backend(&mock_state)

	sb := new(core.Switchboard)
	defer free(sb)
	core.switchboard_init(sb)
	core.sync_from_platform(sb, &backend)
	eng := new(core.Audio_Engine)
	defer free(eng)
	core.engine_init(eng, sb, &backend)

	player  := core.find_node_by_pid(sb, 7)
	browser := core.find_node_by_pid(sb, 8)
	spk     := core.find_node_by_name_and_side(sb, "speakers", .Destination)
	cable, _ := core.connect_cable(sb, player.id, spk.id)
	core.connect_cable(sb, browser.id, spk.id)
	core.engine_sync(eng)
	testing.expect_value(t, mock_state.redirect_count, 2)
	testing.expect_value(t, mock_state.reset_count, 0)

	core.disconnect_cable(sb, cable)
	core.engine_sync(eng)
	testing.expect_value(t, mock_state.redirect_count, 2)
	testing.expect_value(t, mock_state.reset_count, 1)
	testing.expect_value(t, mock_state.resets[0], u32(7))

	core.engine_shutdown(eng)
	testing.expect_value(t, mock_state.reset_count, 2)
	testing.expect_value(t, mock_state.resets[1], u32(8))
}
