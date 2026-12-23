package core_tests

import "core:math"
import "core:testing"
import core "../../src/core"
import plat "../../src/platform"

FREQUENCY :: 440.0
LEVEL     :: 0.5

// Plays a tone through a link, with a source that runs at its own speed. Returns the largest step between two output
// samples after the first second. A clean tone has small steps, and a gap or a dropped frame makes a large one.
@(private="file")
largest_step :: proc(src_rate, src_block, dst_rate, dst_block: u32, source_speed: f64, seconds: int) -> (step, peak: f32) {
	link := new(core.Route_Link)
	defer free(link)
	core.link_init(link, 1.0, false)

	src_fmt := plat.Audio_Format{sample_rate = src_rate, channels = 2}
	dst_fmt := plat.Audio_Format{sample_rate = dst_rate, channels = 2}
	input  := make([]f32, src_block * 2)
	output := make([]f32, dst_block * 2)
	defer delete(input)
	defer delete(output)

	sent, played: u64
	last: f32
	for played < u64(seconds) * u64(dst_rate) {
		time := f64(played) / f64(dst_rate)
		for f64(sent + u64(src_block)) / (f64(src_rate) * source_speed) <= time {
			for i in 0 ..< src_block {
				turn := math.mod(f64(sent) * FREQUENCY / f64(src_rate), 1.0)
				input[i * 2]     = f32(math.sin(turn * math.TAU)) * LEVEL
				input[i * 2 + 1] = input[i * 2]
				sent += 1
			}
			core.link_write(link, raw_data(input), src_block, src_fmt)
		}
		for &s in output {
			s = 0
		}
		core.link_mix(link, raw_data(output), dst_block, dst_fmt)
		for i in 0 ..< dst_block {
			if played > u64(dst_rate) {
				step = max(step, abs(output[i * 2] - last))
				peak = max(peak, abs(output[i * 2]))
			}
			last = output[i * 2]
			played += 1
		}
	}
	return
}

@(test)
test_link_plays_without_gaps :: proc(t: ^testing.T) {
	Case :: struct {
		src_rate, src_block, dst_rate, dst_block: u32,
		source_speed: f64,
	}
	cases := [?]Case{
		{48000, 480, 48000, 480, 1.0},
		{44100, 441, 48000, 480, 1.0},
		{48000, 480, 44100, 512, 1.0},
		{96000, 1024, 48000, 512, 1.0},
		{192000, 1920, 48000, 960, 1.0},
		{48000, 2048, 48000, 256, 1.0},
		{48000, 256, 48000, 2048, 1.0},
		// Clocks that differ.
		{48000, 480, 48000, 512, 1.0005},
		{48000, 480, 48000, 512, 0.9995},
		{44100, 512, 48000, 480, 0.9995},
	}
	for c in cases {
		step, peak := largest_step(c.src_rate, c.src_block, c.dst_rate, c.dst_block, c.source_speed, 30)
		clean := f32(LEVEL * math.TAU * FREQUENCY / f64(c.dst_rate))
		testing.expectf(t, step < clean * 1.05, "%v: step %.4f, a clean tone has %.4f", c, step, clean)
		testing.expectf(t, peak > LEVEL * 0.98 && peak < LEVEL * 1.02, "%v: peak %.3f", c, peak)
	}
}

@(test)
test_link_fades_when_muted :: proc(t: ^testing.T) {
	link := new(core.Route_Link)
	defer free(link)
	core.link_init(link, 1.0, false)
	format := plat.Audio_Format{sample_rate = 48000, channels = 1}
	input:  [480]f32
	output: [480]f32
	for &s in input {
		s = 1
	}
	play :: proc(link: ^core.Route_Link, input, output: []f32, format: plat.Audio_Format) {
		for &s in output {
			s = 0
		}
		core.link_write(link, raw_data(input), u32(len(input)), format)
		core.link_mix(link, raw_data(output), u32(len(output)), format)
	}
	for _ in 0 ..< 4 {
		play(link, input[:], output[:], format)
	}
	testing.expect_value(t, output[479], f32(1))

	core.link_set_gain(link, 1.0, true)
	play(link, input[:], output[:], format)
	testing.expect(t, output[0] > 0.99 && output[479] < 0.01, "A mute should fade out over one block")
	play(link, input[:], output[:], format)
	testing.expect_value(t, output[0], f32(0))
	testing.expect_value(t, output[479], f32(0))
}
