package macos_platform

import "base:intrinsics"
import CF "core:sys/darwin/CoreFoundation"
import "core:c"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"
import plat "../"

foreign import objc "system:objc"

@(default_calling_convention="c")
foreign objc {
	objc_autoreleasePoolPush :: proc() -> rawptr ---
	objc_autoreleasePoolPop  :: proc(pool: rawptr) ---
}

@(objc_class="CATapDescription")
CATapDescription :: struct { using _: intrinsics.objc_object }

@(objc_class="NSUUID")
NSUUID :: struct { using _: intrinsics.objc_object }

@(objc_class="NSString")
NSString :: struct { using _: intrinsics.objc_object }

// Every aggregate device made here has a unique id that starts with this, so that they can be left out of lists.
AGGREGATE_PREFIX :: "PatchCable.tap."

MAX_TAPPED_PROCESSES :: 64

// Captures some processes, and silences them for as long as something reads the capture. A tap is read through a private
// aggregate device. macOS removes both if PatchCable exits without cleaning up, so a crash does not leave apps silent.
Tap :: struct {
	description:   ^CATapDescription,
	tap:           AudioObjectID,
	aggregate:     AudioObjectID,
	processes:     [MAX_TAPPED_PROCESSES]AudioObjectID,
	process_count: int,
}

@(private="file")
make_string :: proc(text: string) -> CF.StringRef {
	return CF.StringCreateWithBytes(nil, raw_data(text), CF.Index(len(text)), CF.StringEncoding(CF.StringBuiltInEncodings.UTF8), false)
}

// NSArray and CFArray are the same type to the system, and so are NSNumber and CFNumber.
@(private="file")
make_id_array :: proc(ids: []AudioObjectID) -> CF.ArrayRef {
	numbers := make([]rawptr, len(ids), context.temp_allocator)
	for &id, i in ids {
		numbers[i] = CF.NumberCreate(nil, .SInt32Type, &id)
	}
	array := CF.ArrayCreate(nil, raw_data(numbers), CF.Index(len(numbers)), &CF.kTypeArrayCallBacks)
	for number in numbers {
		CF.Release(number)
	}
	return array
}

@(private="file")
make_dictionary :: proc(keys, values: []rawptr) -> CF.DictionaryRef {
	return CF.DictionaryCreate(
		nil, raw_data(keys), raw_data(values), CF.Index(len(keys)),
		&CF.kTypeDictionaryKeyCallBacks, &CF.kTypeDictionaryValueCallBacks,
	)
}

// Returns false on failure. Call tap_destroy in either case.
tap_create :: proc(t: ^Tap, processes: []AudioObjectID) -> bool {
	MUTED_WHEN_TAPPED :: 2
	pool := objc_autoreleasePoolPush()
	defer objc_autoreleasePoolPop(pool)

	t.process_count = copy(t.processes[:], processes)
	ids := make_id_array(t.processes[:t.process_count])
	defer CF.Release(ids)
	name := make_string("PatchCable")
	defer CF.Release(name)

	description := intrinsics.objc_send(^CATapDescription, CATapDescription, "alloc")
	if description == nil {
		plat.log_error("Capturing apps needs macOS 14.4 or later")
		return false
	}
	t.description = intrinsics.objc_send(^CATapDescription, description, "initStereoMixdownOfProcesses:", rawptr(ids))
	if t.description == nil {
		return false
	}
	intrinsics.objc_send(nil, t.description, "setName:", rawptr(name))
	intrinsics.objc_send(nil, t.description, "setPrivate:", bool(true))
	intrinsics.objc_send(nil, t.description, "setMuteBehavior:", c.long(MUTED_WHEN_TAPPED))
	if status := AudioHardwareCreateProcessTap(t.description, &t.tap); status != 0 {
		plat.log_error("Capturing the app failed: %s", status_text(status))
		return false
	}

	uuid_object := intrinsics.objc_send(^NSUUID, t.description, "UUID")
	uuid := cast(CF.StringRef)rawptr(intrinsics.objc_send(^NSString, uuid_object, "UUIDString"))
	uuid_text, _ := CF.StringCopyToOdinString(uuid, context.temp_allocator)
	uid := make_string(strings.concatenate({AGGREGATE_PREFIX, uuid_text}, context.temp_allocator))
	defer CF.Release(uid)
	yes := rawptr(CF.kBooleanTrue)

	sub_tap := make_dictionary({CF.STR("uid"), CF.STR("drift")}, {uuid, yes})
	defer CF.Release(sub_tap)
	sub_tap_value := rawptr(sub_tap)
	sub_taps := CF.ArrayCreate(nil, &sub_tap_value, 1, &CF.kTypeArrayCallBacks)
	defer CF.Release(sub_taps)
	settings := make_dictionary(
		{CF.STR("name"), CF.STR("uid"), CF.STR("private"), CF.STR("tapautostart"), CF.STR("taps")},
		{name, uid, yes, yes, sub_taps},
	)
	defer CF.Release(settings)
	if status := AudioHardwareCreateAggregateDevice(settings, &t.aggregate); status != 0 {
		plat.log_error("Creating the capture device failed: %s", status_text(status))
		return false
	}

	// It can take a moment before a new device has its streams.
	for _ in 0 ..< 100 {
		if get_channel_count(t.aggregate, SCOPE_INPUT) > 0 && get_sample_rate(t.aggregate) > 0 {
			return true
		}
		time.sleep(10 * time.Millisecond)
	}
	plat.log_error("The capture device did not start")
	return false
}

tap_destroy :: proc(t: ^Tap) {
	if t.aggregate != AUDIO_OBJECT_UNKNOWN {
		AudioHardwareDestroyAggregateDevice(t.aggregate)
	}
	if t.tap != AUDIO_OBJECT_UNKNOWN {
		AudioHardwareDestroyProcessTap(t.tap)
	}
	if t.description != nil {
		CF.Release(rawptr(t.description))
	}
	t^ = {}
}

// Changes which processes are captured, for when an app starts or stops a helper.
tap_set_processes :: proc(t: ^Tap, processes: []AudioObjectID) {
	processes := processes[:min(len(processes), MAX_TAPPED_PROCESSES)]
	if len(processes) == 0 || slice.equal(processes, t.processes[:t.process_count]) {
		return
	}
	pool := objc_autoreleasePoolPush()
	defer objc_autoreleasePoolPop(pool)
	ids := make_id_array(processes)
	defer CF.Release(ids)
	intrinsics.objc_send(nil, t.description, "setProcesses:", rawptr(ids))
	// If this fails, the next refresh tries again.
	if set_property(t.tap, TAP_DESCRIPTION, SCOPE_GLOBAL, &t.description, size_of(t.description)) {
		t.process_count = copy(t.processes[:], processes)
	}
}

// Core Audio status codes are often four letters, such as !obj.
status_text :: proc(status: OSStatus) -> string {
	letters := transmute([4]u8)i32be(status)
	for l in letters {
		if l < ' ' || l > '~' {
			return fmt.tprintf("%d", status)
		}
	}
	return fmt.tprintf("'%s'", string(letters[:]))
}
