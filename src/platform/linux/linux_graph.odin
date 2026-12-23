package linux_platform

import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import plat "../"

// What PipeWire has said about its devices, apps and settings. No PipeWire calls are made here.

Props :: map[string]string

// Our silent outputs have names that start with this.
SILENCE_PREFIX :: "patchcable-silence-"

// Numbers for sandboxed apps whose process id is already taken start here. Linux process ids are never this large.
FIRST_MADE_UP_PID :: u32(1 << 22)

Graph :: struct {
	nodes:          map[u32]Graph_Node,
	ports:          map[u32]Graph_Port,
	// The properties of each program's connection to PipeWire.
	clients:        map[u32]Props,
	// Apps that have played something, by the number that the engine knows them by.
	apps:           map[u32]Graph_App,
	default_input:  string,
	default_output: string,
}

Graph_Node :: struct {
	props:      Props,
	has_played: bool,
	// The app that this node plays for, or 0.
	app:        u32,
	target:     Target,
	// Where the node should go back to when its app is no longer silenced.
	original:   Target,
}

// The device that a node was told to play on. Older session managers read the id, and newer ones the serial number.
Target :: struct {
	id:     string,
	serial: string,
}

Graph_Port :: struct {
	id:         u32,
	node:       u32,
	index:      int,
	is_output:  bool,
	is_monitor: bool,
	side:       Side,
}

Graph_App :: struct {
	pid:     u32,
	// Each sandbox numbers its processes from 1, so the process id alone is not enough.
	sandbox: string,
	name:    string,
}

Side :: enum u8 {
	Both,
	Left,
	Right,
	Neither,
}

graph_destroy :: proc(g: ^Graph) {
	for id in g.nodes {
		node_destroy(&g.nodes[id])
	}
	for id in g.clients {
		props_destroy(&g.clients[id])
	}
	for _, app in g.apps {
		app_destroy(app)
	}
	delete(g.nodes)
	delete(g.ports)
	delete(g.clients)
	delete(g.apps)
	delete(g.default_input)
	delete(g.default_output)
	g^ = {}
}

@(private="file")
node_destroy :: proc(n: ^Graph_Node) {
	props_destroy(&n.props)
	target_destroy(n.target)
	target_destroy(n.original)
}

@(private="file")
app_destroy :: proc(app: Graph_App) {
	delete(app.sandbox)
	delete(app.name)
}

target_destroy :: proc(t: Target) {
	delete(t.id)
	delete(t.serial)
}

target_clone :: proc(t: Target) -> Target {
	return {strings.clone(t.id), strings.clone(t.serial)}
}

@(private="file")
props_destroy :: proc(props: ^Props) {
	for key, value in props {
		delete(key)
		delete(value)
	}
	delete(props^)
}

@(private="file")
props_merge :: proc(props: ^Props, dict: ^spa_dict) {
	if dict == nil {
		return
	}
	for item in dict.items[:dict.n_items] {
		key := string(item.key)
		if key in props {
			delete(props[key])
			props[key] = strings.clone(string(item.value))
		} else {
			props[strings.clone(key)] = strings.clone(string(item.value))
		}
	}
}

dict_get :: proc(dict: ^spa_dict, key: string) -> string {
	if dict != nil {
		for item in dict.items[:dict.n_items] {
			if string(item.key) == key {
				return string(item.value)
			}
		}
	}
	return ""
}

@(private="file")
parse_u32 :: proc(text: string) -> (u32, bool) {
	n, ok := strconv.parse_uint(text, 10)
	return u32(n), ok && n <= uint(max(u32))
}

graph_add_node_props :: proc(g: ^Graph, id: u32, dict: ^spa_dict) {
	if id not_in g.nodes {
		g.nodes[id] = {}
	}
	props_merge(&(&g.nodes[id]).props, dict)
}

graph_add_client_props :: proc(g: ^Graph, id: u32, dict: ^spa_dict) {
	if id not_in g.clients {
		g.clients[id] = {}
	}
	props_merge(&g.clients[id], dict)
}

graph_add_port :: proc(g: ^Graph, id: u32, dict: ^spa_dict) {
	node, node_ok := parse_u32(dict_get(dict, "node.id"))
	index, index_ok := parse_u32(dict_get(dict, "port.id"))
	if !node_ok || !index_ok {
		return
	}
	g.ports[id] = Graph_Port{
		id         = id,
		node       = node,
		index      = int(index),
		is_output  = dict_get(dict, "port.direction") == "out",
		is_monitor = dict_get(dict, "port.monitor") == "true",
		side       = channel_side(dict_get(dict, "audio.channel")),
	}
}

graph_remove :: proc(g: ^Graph, id: u32) {
	if id in g.nodes {
		node_destroy(&g.nodes[id])
		delete_key(&g.nodes, id)
	}
	if id in g.clients {
		props_destroy(&g.clients[id])
		delete_key(&g.clients, id)
	}
	delete_key(&g.ports, id)
}

// Notes a changed setting. No key means that all of a node's settings are gone.
graph_set :: proc(g: ^Graph, subject: u32, key, value: string) {
	replace :: proc(dst: ^string, value: string) {
		old := dst^
		dst^ = strings.clone(value)
		delete(old)
	}
	if subject == 0 {
		// The value looks like {"name":"alsa_output.usb"}.
		name := value
		for _ in 0 ..< 3 {
			quote := strings.index_byte(name, '"')
			name = quote < 0 ? "" : name[quote + 1:]
		}
		if quote := strings.index_byte(name, '"'); quote >= 0 {
			name = name[:quote]
		}
		switch key {
		case "default.audio.source": replace(&g.default_input, name)
		case "default.audio.sink":   replace(&g.default_output, name)
		}
		return
	}
	node, ok := &g.nodes[subject]
	if !ok {
		return
	}
	switch key {
	case "target.node":   replace(&node.target.id, value)
	case "target.object": replace(&node.target.serial, value)
	case "":
		target_destroy(node.target)
		node.target = {}
	}
}

@(private="file")
is_app_stream :: proc(n: ^Graph_Node) -> bool {
	// Streams in a link group belong to effects and loopbacks, not to an app.
	return n.props["media.class"] == "Stream/Output/Audio" && "node.link-group" not_in n.props
}

// Finds the process id of a program, and the sandbox that it runs in.
@(private="file")
app_key :: proc(stream, client: Props) -> (pid: u32, sandbox: string, ok: bool) {
	// For apps that use PulseAudio, pipewire.sec.pid is the process id of PipeWire's PulseAudio server.
	text := stream["application.process.id"]
	if text == "" {
		text = client["application.process.id"]
	}
	if text == "" {
		text = client["pipewire.sec.pid"]
	}
	pid, ok = parse_u32(text)
	sandbox = client["pipewire.access.portal.app_id"]
	return
}

// Lists the apps that have played, for as long as they are connected to PipeWire.
graph_update_apps :: proc(g: ^Graph) {
	for id in g.nodes {
		n := &g.nodes[id]
		if n.app != 0 || !n.has_played || !is_app_stream(n) {
			continue
		}
		// Wait until the client is known too, because it says which sandbox the app is in.
		client_id := parse_u32(n.props["client.id"]) or_continue
		client := g.clients[client_id] or_continue
		pid, sandbox := app_key(n.props, client) or_continue
		if pid == u32(os.get_pid()) {
			continue
		}
		names := [?]string{
			n.props["application.name"],
			client["application.name"],
			n.props["application.process.binary"],
			n.props["node.name"],
			"App",
		}
		for name in names {
			if name != "" {
				n.app = app_number(g, pid, sandbox, name)
				break
			}
		}
	}

	gone := make([dynamic]u32, context.temp_allocator)
	apps: for number, app in g.apps {
		for _, n in g.nodes {
			if n.app == number {
				continue apps
			}
		}
		for _, client in g.clients {
			pid, sandbox := app_key(nil, client) or_continue
			if pid == app.pid && sandbox == app.sandbox {
				continue apps
			}
		}
		append(&gone, number)
	}
	for number in gone {
		app_destroy(g.apps[number])
		delete_key(&g.apps, number)
	}
}

@(private="file")
app_number :: proc(g: ^Graph, pid: u32, sandbox, name: string) -> u32 {
	for number, app in g.apps {
		if app.pid == pid && app.sandbox == sandbox {
			return number
		}
	}
	number := pid
	if number in g.apps {
		number = FIRST_MADE_UP_PID
		for (number in g.apps) {
			number += 1
		}
	}
	g.apps[number] = {pid, strings.clone(sandbox), strings.clone(name)}
	return number
}

is_input_device :: proc(n: Graph_Node) -> bool {
	class := n.props["media.class"]
	return class == "Audio/Duplex" || strings.has_prefix(class, "Audio/Source")
}

is_output_device :: proc(n: Graph_Node) -> bool {
	class := n.props["media.class"]
	return class == "Audio/Duplex" || strings.has_prefix(class, "Audio/Sink")
}

// Returns 0 if there is no such device.
graph_find_device :: proc(g: ^Graph, name: string, is_output: bool) -> u32 {
	for id, n in g.nodes {
		if n.props["node.name"] == name && (is_output ? is_output_device(n) : is_input_device(n)) {
			return id
		}
	}
	return 0
}

// A node's ports in one direction, in order.
graph_ports :: proc(g: ^Graph, node: u32, is_output: bool) -> []Graph_Port {
	// Monitor ports repeat what a device plays. A virtual microphone has nothing else.
	use_monitors := strings.has_prefix(g.nodes[node].props["media.class"], "Audio/Source")
	ports := make([dynamic]Graph_Port, context.temp_allocator)
	for _, p in g.ports {
		if p.node == node && p.is_output == is_output && (use_monitors || !p.is_monitor) {
			append(&ports, p)
		}
	}
	slice.sort_by(ports[:], proc(a, b: Graph_Port) -> bool { return a.index < b.index })
	return ports[:]
}

graph_endpoints :: proc(g: ^Graph, out_buf: []plat.Audio_Endpoint_Info) -> int {
	count := 0
	// In a fixed order, so that devices do not swap places on the screen.
	ids, _ := slice.map_keys(g.nodes, context.temp_allocator)
	slice.sort(ids)
	for id in ids {
		n := g.nodes[id]
		name := n.props["node.name"]
		if name == "" || strings.has_prefix(name, SILENCE_PREFIX) {
			continue
		}
		for is_output in ([2]bool{false, true}) {
			if !(is_output ? is_output_device(n) : is_input_device(n)) || count >= len(out_buf) {
				continue
			}
			// A device that is still starting up has no channels yet.
			channels := len(graph_ports(g, id, !is_output))
			if channels == 0 {
				continue
			}
			info: plat.Audio_Endpoint_Info
			info.id_len = plat.copy_str_to_buf(info.id[:], name)
			for key in ([?]string{"node.description", "node.nick", "node.name"}) {
				if text := n.props[key]; text != "" {
					info.name_len = plat.copy_str_to_buf(info.name[:], text)
					break
				}
			}
			// Only a device from a sound card or Bluetooth belongs to a device object.
			is_virtual := "device.id" not_in n.props
			if is_output {
				info.kind = is_virtual ? .Virtual_Output : .Hardware_Output
				info.is_default = name == g.default_output
			} else {
				info.kind = is_virtual ? .Virtual_Input : .Hardware_Input
				info.is_default = name == g.default_input
			}
			info.format = {sample_rate = SAMPLE_RATE, channels = u32(channels)}
			if rate, ok := parse_u32(n.props["audio.rate"]); ok && rate > 0 {
				info.format.sample_rate = rate
			}
			info.is_active = true
			out_buf[count] = info
			count += 1
		}
	}
	return count
}

graph_app_sessions :: proc(g: ^Graph, out_buf: []plat.App_Session_Info) -> int {
	count := 0
	numbers, _ := slice.map_keys(g.apps, context.temp_allocator)
	slice.sort(numbers)
	for number in numbers {
		if count >= len(out_buf) {
			break
		}
		info := plat.App_Session_Info{pid = number, is_active = true}
		info.name_len = plat.copy_str_to_buf(info.name[:], g.apps[number].name)
		out_buf[count] = info
		count += 1
	}
	return count
}

// An output port and an input port.
Port_Pair :: [2]u32

@(private="file")
channel_side :: proc(channel: string) -> Side {
	switch {
	case channel == "AUX0", channel == "FLC": return .Left
	case channel == "AUX1", channel == "FRC": return .Right
	case strings.has_prefix(channel, "AUX"), strings.contains(channel, "LFE"): return .Neither
	case strings.has_suffix(channel, "L"): return .Left
	case strings.has_suffix(channel, "R"): return .Right
	}
	return .Both
}

// Mixes every channel of a source down to our stereo stream.
capture_links :: proc(source, ours: []Graph_Port, out: ^[dynamic]Port_Pair) {
	for from in source {
		side := len(source) == 1 ? Side.Both : from.side
		for to in ours {
			if side == .Both || (side != .Neither && side == to.side) {
				append(out, Port_Pair{from.id, to.id})
			}
		}
	}
}

// Connects our stream to the front channels of an output, or to its only one.
render_links :: proc(ours, output: []Graph_Port, out: ^[dynamic]Port_Pair) {
	if len(output) == 0 {
		return
	}
	for from in ours {
		// The front channels come first, whichever way the device orders the rest.
		index := from.side == .Right ? 1 : 0
		if index < len(output) {
			append(out, Port_Pair{from.id, output[index].id})
		}
	}
}
