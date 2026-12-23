package macos_tests

// Smoke tests for a real Mac. They do not need permission to capture sound, and they play only silence.

import "core:sync"
import "core:testing"
import "core:time"
import plat "../../src/platform"
import macos_plat "../../src/platform/macos"

@(test)
test_app_names :: proc(t: ^testing.T) {
	testing.expect_value(t, macos_plat.app_name_from_path("/Applications/Music.app/Contents/MacOS/Music"), "Music")
	testing.expect_value(t, macos_plat.app_name_from_path("/Applications/A.app/Contents/Helpers/B.app/Contents/MacOS/B"), "A")
	testing.expect_value(t, macos_plat.app_name_from_path("/usr/bin/afplay"), "afplay")
	testing.expect_value(t, macos_plat.app_name_from_path("/usr/sbin/systemsoundserverd"), "System Sounds")
}

@(test)
test_plays_on_the_default_output :: proc(t: ^testing.T) {
	st := new(macos_plat.Macos_Audio_State)
	defer free(st)
	backend := macos_plat.make_macos_audio_backend(st)
	testing.expect(t, backend.init(backend.ctx))
	defer backend.shutdown(backend.ctx)

	endpoints: [plat.MAX_ENDPOINTS]plat.Audio_Endpoint_Info
	count := backend.enumerate_endpoints(backend.ctx, endpoints[:])
	output: ^plat.Audio_Endpoint_Info
	for &e in endpoints[:count] {
		testing.expect(t, e.format.sample_rate > 0 && e.format.channels > 0)
		if e.is_default && (e.kind == .Hardware_Output || e.kind == .Virtual_Output) {
			output = &e
		}
	}
	if !testing.expect(t, output != nil, "There should be a default output") {
		return
	}

	played: u32
	handle := backend.open_render_device(
		backend.ctx,
		plat.buf_to_str(output.id[:], output.id_len),
		proc "c" (user_data: rawptr, samples: [^]f32, frame_count: u32, format: plat.Audio_Format) {
			for i in 0 ..< frame_count * format.channels {
				samples[i] = 0
			}
			sync.atomic_add(cast(^u32)user_data, frame_count)
		},
		&played,
	)
	testing.expect(t, handle != plat.INVALID_STREAM)
	time.sleep(500 * time.Millisecond)
	testing.expect(t, backend.get_stream_format(backend.ctx, handle).sample_rate > 0)
	backend.close_stream(backend.ctx, handle)

	frames := sync.atomic_load(&played)
	testing.expect(t, frames > 0, "The output should have asked for audio")
	time.sleep(100 * time.Millisecond)
	testing.expect_value(t, sync.atomic_load(&played), frames)
}
