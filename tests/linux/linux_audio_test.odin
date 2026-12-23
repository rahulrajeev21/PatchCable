package linux_tests

// Runs against a private copy of PipeWire. Start it with run.sh, not with odin test.

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import core "../../src/core"
import plat "../../src/platform"
import linux_plat "../../src/platform/linux"

LEVEL :: 0.25

start :: proc(command: ..string) -> os.Process {
	process, err := os.process_start({command = command})
	fmt.assertf(err == nil, "%v: %v", command, err)
	return process
}

stop :: proc(process: os.Process) {
	_ = os.process_kill(process)
	_, _ = os.process_wait(process)
}

output :: proc(command: ..string) -> string {
	_, stdout, stderr, err := os.process_exec({command = command}, context.temp_allocator)
	_ = stderr
	return err == nil ? string(stdout) : ""
}

wait_until :: proc(t: ^testing.T, what: string, done: proc(data: rawptr) -> bool, data: rawptr = nil, loc := #caller_location) -> bool {
	for _ in 0 ..< 160 {
		if done(data) {
			return true
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expectf(t, false, "waited for %s", what, loc = loc)
	return false
}

// PipeWire with two outputs, speakers and headphones, and an input, mic.
Server :: struct {
	programs: [3]os.Process,
}

server_start :: proc(t: ^testing.T, s: ^Server) {
	s.programs[0] = start("pipewire")
	wait_until(t, "PipeWire", proc(_: rawptr) -> bool { return output("pw-cli", "info", "0") != "" })
	s.programs[1] = start("wireplumber")
	s.programs[2] = start("pipewire-pulse")
	wait_until(t, "PulseAudio server", proc(_: rawptr) -> bool { return strings.contains(output("pactl", "info"), "PipeWire") })
	add_device("speakers", "Audio/Sink", "front-left,front-right")
	add_device("headphones", "Audio/Sink", "front-left,front-right")
	add_device("mic", "Audio/Source/Virtual", "mono")
	wait_until(t, "the default output", proc(_: rawptr) -> bool {
		output("pactl", "set-default-sink", "speakers")
		time.sleep(100 * time.Millisecond)
		return strings.has_prefix(output("pactl", "get-default-sink"), "speakers")
	})
}

server_stop :: proc(s: ^Server) {
	#reverse for p in s.programs {
		stop(p)
	}
}

add_device :: proc(name, class, channels: string) {
	output(
		"pactl", "load-module", "module-null-sink",
		fmt.tprintf("sink_name=%s", name),
		fmt.tprintf("sink_properties=node.description=%s", name),
		fmt.tprintf("media.class=%s", class),
		fmt.tprintf("channel_map=%s", channels),
	)
}

test_file :: proc(name: string) -> string {
	dir := os.get_env("PATCHCABLE_TEST_DIR", context.temp_allocator)
	assert(dir != "", "Run this with tests/linux/run.sh")
	return fmt.tprintf("%s/%s", dir, name)
}

// Writes a minute of a tone, as a sound file.
tone :: proc(frequency: int) -> string {
	Header :: struct #packed {
		riff:       [4]u8,
		size:       u32le,
		wave, fmt_: [4]u8,
		fmt_size:   u32le,
		format, channels:  u16le,
		rate, byte_rate:   u32le,
		block, bits:       u16le,
		data:       [4]u8,
		data_size:  u32le,
	}
	FRAMES :: 48000 * 60
	path := test_file(fmt.tprintf("%d.wav", frequency))
	file := make([]u8, size_of(Header) + FRAMES * 4)
	defer delete(file)
	(cast(^Header)raw_data(file))^ = {
		riff = "RIFF", size = u32le(len(file) - 8), wave = "WAVE", fmt_ = "fmt ", fmt_size = 16,
		format = 1, channels = 2, rate = 48000, byte_rate = 48000 * 4, block = 4, bits = 16,
		data = "data", data_size = FRAMES * 4,
	}
	samples := cast([^][2]i16le)raw_data(file[size_of(Header):])
	for i in 0 ..< FRAMES {
		turn := f64(i * frequency % 48000) / 48000
		samples[i] = i16le(math.sin(turn * math.TAU) * LEVEL * 32767)
	}
	_ = os.write_entire_file(path, file)
	return path
}

// Records what an output plays now, with PipeWire's own recorder, and returns how loud a tone is in it.
listen :: proc(device: string, frequency: int) -> f32 {
	path := test_file("heard.wav")
	_ = os.remove(path)
	recorder := start(
		"pw-record", "-P", "{ stream.capture.sink=true }", "--target", device,
		"--rate=48000", "--channels=1", "--format=f32", path,
	)
	time.sleep(1200 * time.Millisecond)
	output("kill", "-INT", fmt.tprintf("%d", recorder.pid))
	time.sleep(100 * time.Millisecond)
	stop(recorder)

	file, err := os.read_entire_file(path, context.temp_allocator)
	start := strings.index(string(file), "data") + 8
	if err != nil || start < 8 {
		return -1
	}
	samples := (cast([^]f32)raw_data(file[start:]))[:(len(file) - start) / 4]
	if len(samples) < 24000 {
		return -1
	}
	samples = samples[len(samples) - 24000:]

	// 50 ms at a time, because a cable may play slightly faster or slower for a while.
	PIECE :: 2400
	loudness: f64
	for p in 0 ..< len(samples) / PIECE {
		x, y: f64
		for i in 0 ..< PIECE {
			angle := f64(i * frequency % 48000) / 48000 * math.TAU
			x += f64(samples[p * PIECE + i]) * math.cos(angle)
			y += f64(samples[p * PIECE + i]) * math.sin(angle)
		}
		loudness += math.sqrt(x * x + y * y) * 2 / PIECE
	}
	return f32(loudness / f64(len(samples) / PIECE))
}

// Listens again if needed, because an app that has just been moved can need a moment.
expect_heard :: proc(t: ^testing.T, device: string, frequency: int, expected: f32, loc := #caller_location) {
	heard: f32
	for _ in 0 ..< 3 {
		heard = listen(device, frequency)
		if abs(heard - expected) < 0.02 {
			return
		}
	}
	testing.expectf(t, false, "%d Hz on %s: %.3f, not %.3f", frequency, device, heard, expected, loc = loc)
}

Patchbay :: struct {
	audio:   linux_plat.Linux_Audio_State,
	backend: plat.Audio_Backend,
	sb:      core.Switchboard,
	engine:  core.Audio_Engine,
}

patchbay_start :: proc() -> ^Patchbay {
	p := new(Patchbay)
	p.backend = linux_plat.make_linux_audio_backend(&p.audio)
	assert(p.backend.init(p.backend.ctx))
	core.switchboard_init(&p.sb)
	core.engine_init(&p.engine, &p.sb, &p.backend)
	return p
}

patchbay_stop :: proc(p: ^Patchbay) {
	core.engine_shutdown(&p.engine)
	p.backend.shutdown(p.backend.ctx)
	free(p)
}

find :: proc(t: ^testing.T, p: ^Patchbay, name: string, side: core.Node_Side, loc := #caller_location) -> core.Node_ID {
	for _ in 0 ..< 160 {
		core.sync_from_platform(&p.sb, &p.backend)
		if n := core.find_node_by_name_and_side(&p.sb, name, side); n != nil {
			return n.id
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expectf(t, false, "%s is not listed", name, loc = loc)
	return core.INVALID_NODE
}

silence_exists :: proc() -> bool {
	return strings.contains(output("pw-cli", "ls", "Node"), linux_plat.SILENCE_PREFIX)
}

@(test)
test_lists_devices_and_apps :: proc(t: ^testing.T) {
	server: Server
	server_start(t, &server)
	defer server_stop(&server)
	p := patchbay_start()
	defer patchbay_stop(p)

	speakers := core.find_node(&p.sb, find(t, p, "speakers", .Destination))
	testing.expect_value(t, speakers.kind, core.Node_Kind.Virtual_Output)
	testing.expect_value(t, speakers.format.channels, u32(2))
	testing.expect(t, speakers.is_default)
	headphones := core.find_node(&p.sb, find(t, p, "headphones", .Destination))
	testing.expect(t, !headphones.is_default)
	mic := core.find_node(&p.sb, find(t, p, "mic", .Source))
	testing.expect_value(t, mic.kind, core.Node_Kind.Virtual_Input)
	testing.expect_value(t, mic.format.channels, u32(1))
	testing.expect_value(t, p.sb.node_count, 3)

	player := start("pw-play", tone(440))
	app := core.find_node(&p.sb, find(t, p, "pw-play", .Source))
	testing.expect_value(t, app.pid, u32(player.pid))
	stop(player)
	wait_until(t, "the player to go", proc(data: rawptr) -> bool {
		p := cast(^Patchbay)data
		core.sync_from_platform(&p.sb, &p.backend)
		return p.sb.node_count == 3
	}, p)
}

@(test)
test_app_plays_only_where_it_is_plugged_in :: proc(t: ^testing.T) {
	server: Server
	server_start(t, &server)
	defer server_stop(&server)
	player := start("pw-play", tone(440))
	defer stop(player)
	expect_heard(t, "speakers", 440, LEVEL)
	microphone := strings.clone(output("pactl", "get-default-source"), context.temp_allocator)

	p := patchbay_start()
	app := find(t, p, "pw-play", .Source)
	headphones := find(t, p, "headphones", .Destination)
	cable, _ := core.connect_cable(&p.sb, app, headphones)
	core.engine_sync(&p.engine)
	expect_heard(t, "headphones", 440, LEVEL)
	expect_heard(t, "speakers", 440, 0)
	// The silent output must not take over from a microphone.
	testing.expect_value(t, output("pactl", "get-default-source"), microphone)

	core.set_cable_gain(&p.sb, cable, 0.5)
	core.engine_sync(&p.engine)
	expect_heard(t, "headphones", 440, LEVEL / 2)
	core.toggle_cable_mute(&p.sb, cable)
	core.engine_sync(&p.engine)
	expect_heard(t, "headphones", 440, 0)
	expect_heard(t, "speakers", 440, 0)

	core.disconnect_cable(&p.sb, cable)
	core.engine_sync(&p.engine)
	expect_heard(t, "speakers", 440, LEVEL)
	testing.expect(t, !silence_exists())

	core.connect_cable(&p.sb, app, headphones)
	core.engine_sync(&p.engine)
	expect_heard(t, "speakers", 440, 0)
	patchbay_stop(p)
	testing.expect(t, !silence_exists())
	expect_heard(t, "speakers", 440, LEVEL)
	expect_heard(t, "headphones", 440, 0)
}

// Browsers open a stream for each video.
@(test)
test_new_streams_of_an_app_are_plugged_in_too :: proc(t: ^testing.T) {
	server: Server
	server_start(t, &server)
	defer server_stop(&server)
	// Two players that say they are the same app.
	APP :: "{ application.process.id=4000001 application.name=Browser }"
	first := start("pw-play", "-P", APP, tone(440))

	p := patchbay_start()
	defer patchbay_stop(p)
	core.connect_cable(&p.sb, find(t, p, "Browser", .Source), find(t, p, "headphones", .Destination))
	core.engine_sync(&p.engine)
	expect_heard(t, "headphones", 440, LEVEL)

	second := start("pw-play", "-P", APP, tone(1000))
	defer stop(second)
	time.sleep(500 * time.Millisecond)
	expect_heard(t, "headphones", 1000, LEVEL)
	expect_heard(t, "headphones", 440, LEVEL)
	expect_heard(t, "speakers", 1000, 0)

	stop(first)
	expect_heard(t, "headphones", 1000, LEVEL)
	expect_heard(t, "headphones", 440, 0)
}

@(test)
test_app_goes_back_to_the_output_chosen_for_it :: proc(t: ^testing.T) {
	server: Server
	server_start(t, &server)
	defer server_stop(&server)
	player := start("paplay", "--client-name=player", tone(440))
	defer stop(player)
	expect_heard(t, "speakers", 440, LEVEL)
	// Chosen in a volume control. PipeWire's PulseAudio server sometimes ignores this and still reports success.
	wait_until(t, "the move", proc(_: rawptr) -> bool {
		inputs := output("pactl", "list", "short", "sink-inputs")
		output("pactl", "move-sink-input", inputs[:max(strings.index_byte(inputs, '\t'), 0)], "headphones")
		return strings.contains(output("pw-metadata"), "target.object")
	})
	expect_heard(t, "headphones", 440, LEVEL)

	p := patchbay_start()
	defer patchbay_stop(p)
	cable, _ := core.connect_cable(&p.sb, find(t, p, "player", .Source), find(t, p, "speakers", .Destination))
	core.engine_sync(&p.engine)
	expect_heard(t, "speakers", 440, LEVEL)
	expect_heard(t, "headphones", 440, 0)
	core.disconnect_cable(&p.sb, cable)
	core.engine_sync(&p.engine)
	expect_heard(t, "headphones", 440, LEVEL)
	expect_heard(t, "speakers", 440, 0)
}

@(test)
test_microphone_reaches_both_sides_of_an_output :: proc(t: ^testing.T) {
	server: Server
	server_start(t, &server)
	defer server_stop(&server)
	voice := start("pw-play", "-P", "{ node.name=voice }", "--target=0", tone(440))
	defer stop(voice)
	// The made-up microphone hears what is linked to it.
	wait_until(t, "the voice", proc(_: rawptr) -> bool {
		output("pw-link", "voice:output_FL", "mic:input_MONO")
		return strings.contains(output("pw-link", "--links"), "voice:output_FL")
	})
	p := patchbay_start()
	defer patchbay_stop(p)
	core.connect_cable(&p.sb, find(t, p, "mic", .Source), find(t, p, "speakers", .Destination))
	core.engine_sync(&p.engine)
	expect_heard(t, "speakers", 440, LEVEL)
}

@(test)
test_pipewire_can_restart :: proc(t: ^testing.T) {
	server: Server
	server_start(t, &server)
	p := patchbay_start()
	defer patchbay_stop(p)
	core.connect_cable(&p.sb, find(t, p, "mic", .Source), find(t, p, "speakers", .Destination))
	core.engine_sync(&p.engine)

	server_stop(&server)
	wait_until(t, "the devices to go", proc(data: rawptr) -> bool {
		p := cast(^Patchbay)data
		core.sync_from_platform(&p.sb, &p.backend)
		core.engine_sync(&p.engine)
		return p.sb.node_count == 0
	}, p)

	server_start(t, &server)
	defer server_stop(&server)
	player := start("pw-play", tone(440))
	defer stop(player)
	core.connect_cable(&p.sb, find(t, p, "pw-play", .Source), find(t, p, "headphones", .Destination))
	core.engine_sync(&p.engine)
	expect_heard(t, "headphones", 440, LEVEL)
}
