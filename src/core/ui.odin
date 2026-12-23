package core

import "core:fmt"
import "core:math"
import plat "../platform"

UI_Action :: enum u8 {
	None,
	Refresh_Devices,
	Save_Preset,
	Load_Preset,
	Clear_Cables,
	Minimize_To_Tray,
}

Node_Layout :: struct {
	node_id:  Node_ID,
	side:     Node_Side,
	x, y:     i32,
	w, h:     i32,
	jack_x:   f32,
	jack_y:   f32,
}

UI_State :: struct {
	dragging:       bool,
	drag_from_id:   Node_ID,
	drag_from_side: Node_Side,
	drag_start_x:   f32,
	drag_start_y:   f32,

	hovered_node:   Node_ID,
	hovered_cable:  Cable_ID,

	left_scroll:    i32,
	right_scroll:   i32,

	status_msg:     [128]u8,
	status_len:     int,

	show_help:      bool,

	layouts:        [MAX_NODES]Node_Layout,
	layout_count:   int,
}

ui_set_status :: proc(ui: ^UI_State, msg: string) {
	ui.status_len = plat.copy_str_to_buf(ui.status_msg[:], msg)
}

@(private="file")
CABLE_PALETTE := [6]u32{
	0xFF22D3EE,
	0xFFF59E0B,
	0xFF34D399,
	0xFFF472B6,
	0xFFA78BFA,
	0xFFFB7185,
}

@(private="file")
node_badge_info :: proc(kind: Node_Kind) -> (label: string, color: u32) {
	switch kind {
	case .App_Output:      return "APP",    rgba(34, 211, 238)
	case .Hardware_Input:  return "MIC",    rgba(245, 158, 11)
	case .Virtual_Input:   return "V-IN",   rgba(167, 139, 250)
	case .Hardware_Output: return "OUT",    rgba(52, 211, 153)
	case .Virtual_Output:  return "V-BUS",  rgba(244, 114, 182)
	}
	return "DEV", rgba(150, 160, 175)
}

@(private="file")
point_in_rect :: proc(px, py, rx, ry, rw, rh: i32) -> bool {
	return px >= rx && px < rx + rw && py >= ry && py < ry + rh
}

find_layout :: proc(ui: ^UI_State, id: Node_ID) -> ^Node_Layout {
	for i in 0 ..< ui.layout_count {
		if ui.layouts[i].node_id == id {
			return &ui.layouts[i]
		}
	}
	return nil
}

ui_compute_layout :: proc(ui: ^UI_State, sb: ^Switchboard, width, height: i32) {
	ui.layout_count = 0

	HEADER_H    :: i32(52)
	SUBHEADER_H :: i32(34)
	CONTENT_TOP :: HEADER_H + SUBHEADER_H
	FOOTER_H    :: i32(30)
	MARGIN_X    :: i32(20)
	PAD_TOP     :: i32(8)
	PAD_BOTTOM  :: i32(12)
	CARD_H      :: i32(54)
	CARD_GAP    :: i32(8)

	rack_w := clamp(i32(f32(width) * 0.34), i32(240), i32(410))
	left_x  := MARGIN_X
	right_x := width - MARGIN_X - rack_w

	left_kinds  := [3]Node_Kind{.App_Output, .Hardware_Input, .Virtual_Input}
	right_kinds := [2]Node_Kind{.Hardware_Output, .Virtual_Output}

	left_count := 0
	right_count := 0
	for i in 0 ..< MAX_NODES {
		n := &sb.nodes[i]
		if !n.present || !n.alive {
			continue
		}
		if n.side == .Source {
			left_count += 1
		} else {
			right_count += 1
		}
	}

	viewport_h := max(i32(0), (height - FOOTER_H) - CONTENT_TOP)
	left_content_h  := left_count > 0 ? (PAD_TOP + i32(left_count) * CARD_H + i32(left_count - 1) * CARD_GAP + PAD_BOTTOM) : 0
	right_content_h := right_count > 0 ? (PAD_TOP + i32(right_count) * CARD_H + i32(right_count - 1) * CARD_GAP + PAD_BOTTOM) : 0

	max_left_scroll  := max(i32(0), left_content_h - viewport_h)
	max_right_scroll := max(i32(0), right_content_h - viewport_h)

	ui.left_scroll  = clamp(ui.left_scroll, 0, max_left_scroll)
	ui.right_scroll = clamp(ui.right_scroll, 0, max_right_scroll)

	ly := CONTENT_TOP + PAD_TOP - ui.left_scroll
	for k in left_kinds {
		for i in 0 ..< MAX_NODES {
			n := &sb.nodes[i]
			if !n.present || !n.alive || n.kind != k {
				continue
			}
			if ui.layout_count < MAX_NODES {
				ui.layouts[ui.layout_count] = Node_Layout{
					node_id = n.id,
					side    = .Source,
					x       = left_x,
					y       = ly,
					w       = rack_w,
					h       = CARD_H,
					jack_x  = f32(left_x + rack_w - 16),
					jack_y  = f32(ly + CARD_H / 2),
				}
				ui.layout_count += 1
			}
			ly += CARD_H + CARD_GAP
		}
	}

	ry := CONTENT_TOP + PAD_TOP - ui.right_scroll
	for k in right_kinds {
		for i in 0 ..< MAX_NODES {
			n := &sb.nodes[i]
			if !n.present || !n.alive || n.kind != k {
				continue
			}
			if ui.layout_count < MAX_NODES {
				ui.layouts[ui.layout_count] = Node_Layout{
					node_id = n.id,
					side    = .Destination,
					x       = right_x,
					y       = ry,
					w       = rack_w,
					h       = CARD_H,
					jack_x  = f32(right_x + 16),
					jack_y  = f32(ry + CARD_H / 2),
				}
				ui.layout_count += 1
			}
			ry += CARD_H + CARD_GAP
		}
	}
}

ui_update_and_render :: proc(ui: ^UI_State, sb: ^Switchboard, fb: ^plat.Frame_Buffer, input: ^plat.Input_State) -> UI_Action {
	action := UI_Action.None
	w := fb.width
	h := fb.height

	HEADER_H    :: i32(52)
	SUBHEADER_H :: i32(34)
	CONTENT_TOP :: HEADER_H + SUBHEADER_H
	FOOTER_H    :: i32(30)

	if !ui.show_help && input.scroll_delta != 0 && ui.hovered_cable == INVALID_CABLE {
		delta := i32(-input.scroll_delta * 32)
		if input.mouse_x < w / 3 {
			ui.left_scroll = max(i32(0), ui.left_scroll + delta)
		} else if input.mouse_x > (w * 2) / 3 {
			ui.right_scroll = max(i32(0), ui.right_scroll + delta)
		}
	}

	ui_compute_layout(ui, sb, w, h)

	btn_y := i32(12)
	btn_h := i32(28)
	btn_help_x    := w - 504
	btn_tray_x    := w - 432
	btn_refresh_x := w - 356
	btn_save_x    := w - 262
	btn_load_x    := w - 180
	btn_clear_x   := w - 98

	if input.key_help {
		ui.show_help = !ui.show_help
	}
	if input.key_escape && ui.show_help {
		ui.show_help = false
	}

	if input.left_pressed {
		if point_in_rect(input.mouse_x, input.mouse_y, btn_help_x, btn_y, 64, btn_h) {
			ui.show_help = !ui.show_help
		} else if point_in_rect(input.mouse_x, input.mouse_y, btn_tray_x, btn_y, 68, btn_h) {
			action = .Minimize_To_Tray
		} else if point_in_rect(input.mouse_x, input.mouse_y, btn_refresh_x, btn_y, 86, btn_h) {
			action = .Refresh_Devices
		} else if point_in_rect(input.mouse_x, input.mouse_y, btn_save_x, btn_y, 74, btn_h) {
			action = .Save_Preset
		} else if point_in_rect(input.mouse_x, input.mouse_y, btn_load_x, btn_y, 74, btn_h) {
			action = .Load_Preset
		} else if point_in_rect(input.mouse_x, input.mouse_y, btn_clear_x, btn_y, 78, btn_h) {
			action = .Clear_Cables
		} else if ui.show_help {
			mw := min(i32(620), w - 60)
			mh := min(i32(410), h - 100)
			mx0 := (w - mw) / 2
			my0 := (h - mh) / 2
			if !point_in_rect(input.mouse_x, input.mouse_y, mx0, my0, mw, mh) ||
			   point_in_rect(input.mouse_x, input.mouse_y, mx0 + mw - 36, my0 + 10, 26, 22) {
				ui.show_help = false
			}
		}
	}
	if input.key_refresh { action = .Refresh_Devices }
	if input.key_save    { action = .Save_Preset }
	if input.key_load    { action = .Load_Preset }

	ui.hovered_node = INVALID_NODE
	mx := f32(input.mouse_x)
	my := f32(input.mouse_y)

	if !ui.show_help && input.mouse_y >= CONTENT_TOP && input.mouse_y < h - FOOTER_H {
		for i in 0 ..< ui.layout_count {
			l := &ui.layouts[i]
			if point_in_rect(input.mouse_x, input.mouse_y, l.x, l.y, l.w, l.h) {
				ui.hovered_node = l.node_id
				break
			}
		}
	}

	ui.hovered_cable = INVALID_CABLE
	if !ui.show_help && !ui.dragging && ui.hovered_node == INVALID_NODE {
		best_dist := f32(12.0)
		for i in 0 ..< MAX_CABLES {
			c := &sb.cables[i]
			if !c.active {
				continue
			}
			sl := find_layout(ui, c.source_id)
			dl := find_layout(ui, c.dest_id)
			if sl == nil || dl == nil {
				continue
			}
			d := cable_distance_to_point(sl.jack_x, sl.jack_y, dl.jack_x, dl.jack_y, mx, my)
			if d < best_dist {
				best_dist = d
				ui.hovered_cable = c.id
			}
		}
	}

	if input.left_pressed && ui.hovered_node != INVALID_NODE {
		if l := find_layout(ui, ui.hovered_node); l != nil {
			ui.dragging = true
			ui.drag_from_id = l.node_id
			ui.drag_from_side = l.side
			ui.drag_start_x = l.jack_x
			ui.drag_start_y = l.jack_y
		}
	}

	if input.left_released && ui.dragging {
		if ui.hovered_node != INVALID_NODE && ui.hovered_node != ui.drag_from_id {
			src_id, dst_id: Node_ID
			if ui.drag_from_side == .Source {
				src_id = ui.drag_from_id
				dst_id = ui.hovered_node
			} else {
				src_id = ui.hovered_node
				dst_id = ui.drag_from_id
			}
			if _, ok := connect_cable(sb, src_id, dst_id); ok {
				s_node := find_node(sb, src_id)
				d_node := find_node(sb, dst_id)
				if s_node != nil && d_node != nil {
					ui_set_status(ui, fmt.tprintf("Patched: %s -> %s", node_name(s_node), node_name(d_node)))
				}
			}
		}
		ui.dragging = false
	}

	if input.right_pressed && ui.hovered_cable != INVALID_CABLE {
		disconnect_cable(sb, ui.hovered_cable)
		ui_set_status(ui, "Cable unplugged")
		ui.hovered_cable = INVALID_CABLE
	} else if input.right_pressed && ui.hovered_node != INVALID_NODE {
		removed := 0
		for i in 0 ..< MAX_CABLES {
			c := &sb.cables[i]
			if c.active && (c.source_id == ui.hovered_node || c.dest_id == ui.hovered_node) {
				disconnect_cable(sb, c.id)
				removed += 1
			}
		}
		if removed > 0 {
			ui_set_status(ui, fmt.tprintf("Unplugged %d cable(s)", removed))
		}
	}

	if input.left_pressed && ui.hovered_cable != INVALID_CABLE {
		toggle_cable_mute(sb, ui.hovered_cable)
		if c := find_cable(sb, ui.hovered_cable); c != nil {
			ui_set_status(ui, c.muted ? "Cable muted" : "Cable unmuted")
		}
	}

	if input.scroll_delta != 0 && ui.hovered_cable != INVALID_CABLE {
		if c := find_cable(sb, ui.hovered_cable); c != nil {
			new_gain := clamp(c.gain + input.scroll_delta * 0.1, 0.0, 2.0)
			set_cable_gain(sb, c.id, new_gain)
			ui_set_status(ui, fmt.tprintf("Cable gain: %d%%", int(math.round(new_gain * 100))))
		}
	}

	fb_clear(fb, rgba(20, 23, 29))

	for gy := CONTENT_TOP + 12; gy < h - FOOTER_H; gy += 24 {
		for gx := i32(20); gx < w - 20; gx += 24 {
			fb_put_pixel(fb, gx, gy, rgba(44, 50, 62))
		}
	}

	for i in 0 ..< ui.layout_count {
		l := &ui.layouts[i]
		if l.y + l.h < CONTENT_TOP || l.y > h - FOOTER_H {
			continue
		}
		n := find_node(sb, l.node_id)
		if n == nil {
			continue
		}

		is_hov := (ui.hovered_node == n.id)
		is_drag_target := ui.dragging && ui.drag_from_id != n.id && ui.drag_from_side != n.side && is_hov

		card_bg := is_drag_target ? rgba(45, 62, 82) : (is_hov ? rgba(36, 42, 54) : rgba(28, 33, 42))
		border  := is_drag_target ? rgba(56, 189, 248) : (is_hov ? rgba(82, 96, 122) : rgba(48, 56, 70))

		fb_fill_rect(fb, l.x, l.y, l.w, l.h, card_bg)
		fb_stroke_rect(fb, l.x, l.y, l.w, l.h, border)

		badge_text, badge_col := node_badge_info(n.kind)
		text_x := l.side == .Source ? (l.x + 10) : (l.x + 36)
		fb_fill_rect(fb, text_x, l.y + 8, 44, 15, badge_col, 0.22)
		fb_stroke_rect(fb, text_x, l.y + 8, 44, 15, badge_col)
		fb_draw_text(fb, text_x + 5, l.y + 12, badge_text, 1, badge_col)

		name_x := text_x + 52
		max_name_w := l.w - (name_x - l.x) - (l.side == .Source ? 36 : 12)
		fb_draw_text(fb, name_x, l.y + 11, node_name(n), 1, rgba(235, 240, 248), max_name_w)

		sub: string
		if n.kind == .App_Output {
			sub = fmt.tprintf("PID %d", n.pid)
		} else if n.kind == .Virtual_Output {
			sub = fmt.tprintf("%d Hz | SILENT BUS (OBS/APP)", n.format.sample_rate)
		} else {
			sub = fmt.tprintf("%d Hz %dch%s", n.format.sample_rate, n.format.channels, n.is_default ? " [DEF]" : "")
		}
		fb_draw_text(fb, text_x, l.y + 28, sub, 1, rgba(130, 144, 166), l.w - 50)

		vu_x := text_x
		vu_y := l.y + l.h - 11
		vu_w := l.w - 54
		fb_fill_rect(fb, vu_x, vu_y, vu_w, 5, rgba(14, 16, 22))
		vu_fill := i32(clamp(n.peak_level, 0.0, 1.0) * f32(vu_w))
		if vu_fill > 0 {
			vu_col := n.peak_level > 0.85 ? rgba(244, 63, 94) : (n.peak_level > 0.55 ? rgba(250, 204, 21) : rgba(52, 211, 153))
			fb_fill_rect(fb, vu_x, vu_y, vu_fill, 5, vu_col)
		}

		fb_fill_circle(fb, l.jack_x, l.jack_y, 10.5, rgba(90, 98, 114))
		fb_fill_circle(fb, l.jack_x, l.jack_y, 8.0, rgba(42, 47, 58))
		fb_fill_circle(fb, l.jack_x, l.jack_y, 4.5, is_drag_target ? rgba(56, 189, 248) : rgba(12, 14, 18))
	}

	for i in 0 ..< MAX_CABLES {
		c := &sb.cables[i]
		if !c.active {
			continue
		}
		sl := find_layout(ui, c.source_id)
		dl := find_layout(ui, c.dest_id)
		if sl == nil || dl == nil {
			continue
		}
		col := CABLE_PALETTE[int(c.color_index) % len(CABLE_PALETTE)]
		is_hov := (ui.hovered_cable == c.id)
		fb_draw_cable(fb, sl.jack_x, sl.jack_y, dl.jack_x, dl.jack_y, is_hov ? 4.2 : 3.2, col, is_hov, c.muted)

		fb_fill_circle(fb, sl.jack_x, sl.jack_y, 5.2, c.muted ? rgba(110, 115, 128) : col)
		fb_fill_circle(fb, dl.jack_x, dl.jack_y, 5.2, c.muted ? rgba(110, 115, 128) : col)

		if is_hov || c.muted || abs(c.gain - 1.0) > 0.02 {
			mid_x, mid_y := eval_cable_bezier(sl.jack_x, sl.jack_y, dl.jack_x, dl.jack_y, 0.5)
			pill := c.muted ? "MUTED" : fmt.tprintf("%d%%", int(math.round(c.gain * 100)))
			pw := i32(len(pill) * 6 + 10)
			px := i32(mid_x) - pw / 2
			py := i32(mid_y) - 8
			fb_fill_rect(fb, px, py, pw, 16, rgba(16, 19, 25))
			fb_stroke_rect(fb, px, py, pw, 16, c.muted ? rgba(244, 63, 94) : col)
			fb_draw_text(fb, px + 5, py + 4, pill, 1, rgba(240, 245, 255))
		}
	}

	if ui.dragging {
		x0, y0, x1, y1: f32
		if ui.drag_from_side == .Source {
			x0, y0, x1, y1 = ui.drag_start_x, ui.drag_start_y, mx, my
		} else {
			x0, y0, x1, y1 = mx, my, ui.drag_start_x, ui.drag_start_y
		}
		fb_draw_cable(fb, x0, y0, x1, y1, 3.6, rgba(56, 189, 248), true, false)
	}

	rack_w := clamp(i32(f32(w) * 0.34), i32(240), i32(410))
	fb_fill_rect(fb, 0, HEADER_H, w, SUBHEADER_H, rgba(20, 23, 29))
	fb_fill_rect(fb, 0, CONTENT_TOP - 1, w, 1, rgba(38, 45, 58))
	fb_draw_text(fb, 24, HEADER_H + 10, "SOURCES (APPS & INPUTS)", 2, rgba(148, 163, 184))
	fb_draw_text(fb, w - 20 - rack_w + 4, HEADER_H + 10, "DESTINATIONS (OUTPUTS & BUSES)", 2, rgba(148, 163, 184))

	fb_fill_rect(fb, 0, 0, w, HEADER_H, rgba(15, 18, 24))
	fb_fill_rect(fb, 0, HEADER_H - 1, w, 1, rgba(48, 56, 72))
	fb_draw_text(fb, 20, 16, "PATCHCABLE", 2, rgba(241, 245, 249))

	draw_btn :: proc(fb: ^plat.Frame_Buffer, x, y, bw, bh: i32, label: string, mx, my: i32, accent: u32) {
		hov := point_in_rect(mx, my, x, y, bw, bh)
		fb_fill_rect(fb, x, y, bw, bh, hov ? rgba(45, 55, 72) : rgba(28, 34, 45))
		fb_stroke_rect(fb, x, y, bw, bh, hov ? accent : rgba(62, 72, 92))
		tx := x + (bw - i32(len(label) * 6)) / 2
		fb_draw_text(fb, tx, y + (bh - 7) / 2, label, 1, rgba(235, 240, 248))
	}
	draw_btn(fb, btn_help_x,    btn_y, 64, btn_h, "HELP",    input.mouse_x, input.mouse_y, rgba(167, 139, 250))
	draw_btn(fb, btn_tray_x,    btn_y, 68, btn_h, "TRAY",    input.mouse_x, input.mouse_y, rgba(34, 211, 238))
	draw_btn(fb, btn_refresh_x, btn_y, 86, btn_h, "REFRESH", input.mouse_x, input.mouse_y, rgba(56, 189, 248))
	draw_btn(fb, btn_save_x,    btn_y, 74, btn_h, "SAVE",    input.mouse_x, input.mouse_y, rgba(52, 211, 153))
	draw_btn(fb, btn_load_x,    btn_y, 74, btn_h, "LOAD",    input.mouse_x, input.mouse_y, rgba(245, 158, 11))
	draw_btn(fb, btn_clear_x,   btn_y, 78, btn_h, "CLEAR",   input.mouse_x, input.mouse_y, rgba(244, 63, 94))

	fb_fill_rect(fb, 0, h - FOOTER_H, w, FOOTER_H, rgba(15, 18, 24))
	fb_fill_rect(fb, 0, h - FOOTER_H, w, 1, rgba(48, 56, 72))

	status_str := ui.status_len > 0 ? plat.buf_to_str(ui.status_msg[:], ui.status_len) : "Press F1 or click HELP for controls | Drag jack to jack to plug cable"
	fb_draw_text(fb, 16, h - FOOTER_H + 11, status_str, 1, rgba(160, 174, 192))

	right_info := fmt.tprintf("CABLES: %d  |  NODES: %d", sb.cable_count, sb.node_count)
	fb_draw_text(fb, w - i32(len(right_info) * 6) - 16, h - FOOTER_H + 11, right_info, 1, rgba(100, 116, 139))

	if ui.show_help {
		fb_fill_rect(fb, 0, 0, w, h, rgba(8, 10, 14), 0.72)

		mw := min(i32(620), w - 60)
		mh := min(i32(410), h - 100)
		mx0 := (w - mw) / 2
		my0 := (h - mh) / 2

		fb_fill_rect(fb, mx0, my0, mw, mh, rgba(22, 26, 34))
		fb_stroke_rect(fb, mx0, my0, mw, mh, rgba(56, 189, 248))
		fb_fill_rect(fb, mx0, my0, mw, 42, rgba(15, 18, 24))
		fb_fill_rect(fb, mx0, my0 + 42, mw, 1, rgba(48, 56, 72))

		fb_draw_text(fb, mx0 + 18, my0 + 14, "CONTROLS & ROUTING GUIDE", 2, rgba(241, 245, 249))
		draw_btn(fb, mx0 + mw - 36, my0 + 10, 26, 22, "X", input.mouse_x, input.mouse_y, rgba(244, 63, 94))

		Help_Row :: struct {
			key:  string,
			desc: string,
		}
		rows := [?]Help_Row{
			{"LEFT-DRAG JACK -> JACK", "Plug a patch cable between Source and Dest"},
			{"RIGHT-CLICK CABLE",      "Unplug that cable"},
			{"RIGHT-CLICK NODE",       "Unplug all cables on that device/app"},
			{"LEFT-CLICK CABLE",       "Toggle mute on that cable"},
			{"SCROLL ON CABLE",        "Adjust cable gain (0% to 200%)"},
			{"SCROLL ON RACK",         "Scroll Left or Right device list"},
			{"F5 or R",                "Refresh audio devices & running apps"},
			{"CTRL+S / CTRL+L",        "Save / Load patchcable.preset"},
			{"TRAY BUTTON",            "Minimize to System Tray (keeps routing!)"},
			{"F1 / H / ESC",           "Toggle or close this Help window"},
		}

		ry := my0 + 58
		for r in rows {
			fb_draw_text(fb, mx0 + 20, ry, r.key, 1, rgba(56, 189, 248))
			fb_draw_text(fb, mx0 + 210, ry, r.desc, 1, rgba(226, 232, 240))
			ry += 22
		}

		fb_fill_rect(fb, mx0 + 18, ry + 8, mw - 36, 1, rgba(48, 56, 72))
		when ODIN_OS == .Windows {
			TIP_TITLE :: "TIP (SILENT CHROME -> OBS):"
			TIP_TEXT  :: "Drag chrome.exe -> CABLE Input (V-BUS). Record CABLE Output in OBS."
			DATA_DIR  :: "%LOCALAPPDATA%\\PatchCable\\"
		} else when ODIN_OS == .Darwin {
			TIP_TITLE :: "TIP (SILENT CHROME -> OBS):"
			TIP_TEXT  :: "Drag Google Chrome -> BlackHole 2ch (V-BUS). Record BlackHole 2ch in OBS."
			DATA_DIR  :: "~/Library/Application Support/PatchCable/"
		} else {
			TIP_TITLE :: "TIP (SILENT CHROME -> OBS):"
			TIP_TEXT  :: "Drag Google Chrome -> a virtual sink (V-BUS). Record its monitor in OBS."
			DATA_DIR  :: "~/.local/share/PatchCable/"
		}
		fb_draw_text(fb, mx0 + 20, ry + 20, TIP_TITLE, 1, rgba(244, 114, 182))
		fb_draw_text(fb, mx0 + 20, ry + 36, TIP_TEXT, 1, rgba(203, 213, 225))
		fb_draw_text(fb, mx0 + 20, ry + 56, "DATA & LOGS:  " + DATA_DIR, 1, rgba(148, 163, 184))
	}

	return action
}
