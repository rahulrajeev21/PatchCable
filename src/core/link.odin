package core

import "core:sync"
import plat "../platform"

// The most that the playback speed may change to follow the source. This is too little to hear.
MAX_SPEED_CORRECTION :: 0.003
// Seconds over which the backlog is averaged, and over which a wrong backlog is put right.
BACKLOG_SETTLE_TIME  :: 2.0

// Carries one cable's audio from a capture thread to a render thread.
Route_Link :: struct {
	active:          bool,
	cable_id:        Cable_ID,
	source_idx:      int,
	dest_idx:        int,

	// Set by the main thread while audio is running.
	gain:            f32,
	muted:           bool,

	// Set by the capture thread.
	source_rate:     u32,
	source_channels: u32,
	source_block:    u32,
	ring:            Ring_Buffer,

	// Used only by the render thread.
	resampler:       Resampler,
	last_gain:       f32,
	waiting:         bool,
	playing:         bool,
	backlog:         f64,
	speed:           f64,
}

link_init :: proc(link: ^Route_Link, gain: f32, muted: bool) {
	link^ = {}
	link.gain = gain
	link.muted = muted
	link.last_gain = muted ? 0 : gain
	link.speed = 1.0
}

link_set_gain :: proc(link: ^Route_Link, gain: f32, muted: bool) {
	sync.atomic_store_explicit(&link.gain, gain, .Relaxed)
	sync.atomic_store_explicit(&link.muted, muted, .Relaxed)
}

link_write :: proc "contextless" (link: ^Route_Link, samples: [^]f32, frame_count: u32, format: plat.Audio_Format) {
	sync.atomic_store_explicit(&link.source_channels, format.channels, .Relaxed)
	sync.atomic_store_explicit(&link.source_block, frame_count, .Relaxed)
	sync.atomic_store_explicit(&link.source_rate, format.sample_rate, .Release)

	// Whole frames only, or the channels would swap places.
	free_frames := ring_available_write(&link.ring) / format.channels
	ring_write(&link.ring, samples, min(frame_count, free_frames) * format.channels)
}

// Adds the link's audio to out.
//
// Two devices never run at exactly the same speed, and blocks do not arrive evenly. To avoid gaps, this keeps a small
// backlog, and plays very slightly faster or slower to hold it steady. If audio runs out, as when an app pauses, it
// fades out and waits for the backlog to build up again.
link_mix :: proc "contextless" (link: ^Route_Link, out: [^]f32, frame_count: u32, format: plat.Audio_Format) {
	src_fmt := plat.Audio_Format{
		sample_rate = sync.atomic_load_explicit(&link.source_rate, .Acquire),
		channels    = sync.atomic_load_explicit(&link.source_channels, .Relaxed),
	}
	if src_fmt.sample_rate == 0 || src_fmt.channels == 0 {
		return
	}
	rate := f64(src_fmt.sample_rate)
	step := rate / f64(format.sample_rate)
	needed := f64(frame_count) * step
	block := f64(sync.atomic_load_explicit(&link.source_block, .Relaxed))

	// Enough for this block when the next source block is about to arrive, and 2 ms for late threads.
	low := needed + block / 2 + rate / 500
	high := low + block / 2

	// Nothing is heard yet while starting, so extra delay can be cut. Later, only a long delay is worth a click.
	limit := high
	if link.playing {
		room := f64(RING_BUFFER_CAPACITY / src_fmt.channels) - block
		limit = max(high, min(max(high + block, rate / 12), room))
	}
	backlog := f64(ring_available_read(&link.ring) / src_fmt.channels)
	if backlog > limit {
		ring_trim_backlog(&link.ring, u32(high) * src_fmt.channels)
		backlog = f64(u32(high))
	}

	if link.waiting {
		if backlog < low {
			return
		}
		link.waiting = false
		link.last_gain = 0
	}

	// The resampler reads a little ahead.
	LOOKAHEAD :: 4.0
	playable := frame_count
	gain := sync.atomic_load_explicit(&link.gain, .Relaxed)
	if sync.atomic_load_explicit(&link.muted, .Relaxed) {
		gain = 0
	}
	if backlog < needed + LOOKAHEAD {
		link.waiting = true
		if !link.playing {
			return
		}
		link.playing = false
		playable = min(frame_count, u32(max(backlog - LOOKAHEAD, 0) / step))
		gain = 0
	} else {
		if !link.playing {
			link.playing = true
			link.backlog = (low + high) / 2
		}
		seconds := f64(frame_count) / f64(format.sample_rate)
		link.backlog += (backlog - link.backlog) * min(seconds / BACKLOG_SETTLE_TIME, 1)
		error := link.backlog - clamp(link.backlog, low, high)
		correction := error / (rate * BACKLOG_SETTLE_TIME)
		link.speed = 1 + clamp(correction, -MAX_SPEED_CORRECTION, MAX_SPEED_CORRECTION)
	}
	if playable == 0 {
		return
	}

	// Mixed in pieces that fit the temporary buffer.
	temp: [MIX_TEMP_SAMPLES]f32
	temp_frames := u32(MIX_TEMP_SAMPLES) / src_fmt.channels
	piece := max(u32(f64(temp_frames - 4) / (step * (1 + MAX_SPEED_CORRECTION))), 1)
	gain_step := (gain - link.last_gain) / f32(playable)
	done: u32 = 0
	for done < playable {
		n := min(playable - done, piece)
		wanted := min(u32(link.resampler.frac_pos + f64(n) * step * link.speed) + 2, temp_frames)
		frames := ring_peek(&link.ring, raw_data(temp[:]), wanted * src_fmt.channels) / src_fmt.channels
		written, consumed, _ := mix_add_resampled(
			&link.resampler,
			raw_data(temp[:]),
			frames,
			src_fmt,
			out[done * format.channels:],
			n,
			format,
			link.last_gain + gain_step * f32(n),
			false,
			link.last_gain,
			link.speed,
		)
		ring_skip(&link.ring, consumed * src_fmt.channels)
		link.last_gain += gain_step * f32(n)
		done += written
		if written < n {
			break
		}
	}
	link.last_gain = gain
}
