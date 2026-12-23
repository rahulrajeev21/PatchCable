package core

import "core:math"
import plat "../platform"

Resampler :: struct {
	frac_pos:    f64,
	last_frame:  [2]f32,
	has_history: bool,
}

resampler_reset :: proc "contextless" (rs: ^Resampler) {
	rs.frac_pos = 0
	rs.last_frame = {0, 0}
	rs.has_history = false
}

compute_peak :: proc "contextless" (samples: []f32) -> f32 {
	peak: f32 = 0
	for s in samples {
		a := abs(s)
		if a > peak {
			peak = a
		}
	}
	return peak
}

@(private="file")
sample_as_stereo :: proc "contextless" (buf: [^]f32, frame_idx: u32, channels: u32) -> (f32, f32) {
	if channels == 1 {
		v := buf[frame_idx]
		return v, v
	}
	base := frame_idx * channels
	return buf[base], buf[base + 1]
}

@(private="file")
accum_stereo_to_dst :: proc "contextless" (dst: [^]f32, frame_idx: u32, dst_channels: u32, l, r: f32) {
	if dst_channels == 1 {
		dst[frame_idx] += 0.5 * (l + r)
	} else {
		base := frame_idx * dst_channels
		dst[base]     += l
		dst[base + 1] += r
	}
}

// The gain moves from start_gain to its final value across dst_frames, so that changes do not click.
// speed uses up the source slightly faster or slower than normal, to follow a device whose clock differs.
mix_add_resampled :: proc "contextless" (
	rs:         ^Resampler,
	src:        [^]f32,
	src_frames: u32,
	src_fmt:    plat.Audio_Format,
	dst:        [^]f32,
	dst_frames: u32,
	dst_fmt:    plat.Audio_Format,
	gain:       f32,
	muted:      bool,
	start_gain: Maybe(f32) = nil,
	speed:      f64 = 1.0,
) -> (written: u32, consumed: u32, peak: f32) {
	if src_frames == 0 || dst_frames == 0 || src_fmt.sample_rate == 0 || dst_fmt.sample_rate == 0 || src_fmt.channels == 0 || dst_fmt.channels == 0 {
		return 0, 0, 0
	}

	end_gain := muted ? f32(0) : gain
	effective_gain := start_gain.? or_else end_gain
	gain_step := (end_gain - effective_gain) / f32(dst_frames)

	// Once it has stopped between two source frames, it has to continue from there.
	if src_fmt.sample_rate == dst_fmt.sample_rate && speed == 1.0 && rs.frac_pos == 0 {
		n := min(src_frames, dst_frames)
		p: f32 = 0
		for i in 0 ..< n {
			l, r := sample_as_stereo(src, i, src_fmt.channels)
			l *= effective_gain
			r *= effective_gain
			p = max(p, max(abs(l), abs(r)))
			if effective_gain != 0 {
				accum_stereo_to_dst(dst, i, dst_fmt.channels, l, r)
			}
			effective_gain += gain_step
		}
		if n > 0 {
			l, r := sample_as_stereo(src, n - 1, src_fmt.channels)
			rs.last_frame = {l, r}
			rs.has_history = true
		}
		return n, n, p
	}

	step := f64(src_fmt.sample_rate) / f64(dst_fmt.sample_rate) * speed
	pos := rs.frac_pos
	p: f32 = 0
	out_i: u32 = 0

	for out_i < dst_frames {
		idx := i64(math.floor(pos))
		if idx >= i64(src_frames) - 1 {
			break
		}

		frac := f32(pos - f64(idx))
		l0, r0: f32
		if idx < 0 {
			if rs.has_history {
				l0, r0 = rs.last_frame[0], rs.last_frame[1]
			} else {
				l0, r0 = sample_as_stereo(src, 0, src_fmt.channels)
			}
		} else {
			l0, r0 = sample_as_stereo(src, u32(idx), src_fmt.channels)
		}
		l1, r1 := sample_as_stereo(src, u32(idx + 1), src_fmt.channels)

		l := (l0 + (l1 - l0) * frac) * effective_gain
		r := (r0 + (r1 - r0) * frac) * effective_gain
		p = max(p, max(abs(l), abs(r)))
		if effective_gain != 0 {
			accum_stereo_to_dst(dst, out_i, dst_fmt.channels, l, r)
		}
		effective_gain += gain_step

		pos += step
		out_i += 1
	}

	consumed_frames := u32(clamp(i64(math.floor(pos)), 0, i64(src_frames)))
	if consumed_frames > 0 {
		l, r := sample_as_stereo(src, consumed_frames - 1, src_fmt.channels)
		rs.last_frame = {l, r}
		rs.has_history = true
	}
	rs.frac_pos = pos - f64(consumed_frames)
	return out_i, consumed_frames, p
}

clamp_audio_buffer :: proc "contextless" (samples: []f32) {
	for i in 0 ..< len(samples) {
		s := samples[i]
		if s > 1.0 {
			samples[i] = 1.0
		} else if s < -1.0 {
			samples[i] = -1.0
		}
	}
}
