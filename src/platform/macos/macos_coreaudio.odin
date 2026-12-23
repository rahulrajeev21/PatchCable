package macos_platform

import CF "core:sys/darwin/CoreFoundation"
import "core:c"

// The parts of Core Audio that PatchCable uses, and helpers that read and write its properties.

foreign import coreaudio "system:CoreAudio.framework"
foreign import libsystem "system:System"

OSStatus      :: i32
AudioObjectID :: u32

AUDIO_OBJECT_UNKNOWN :: AudioObjectID(0)
AUDIO_SYSTEM_OBJECT  :: AudioObjectID(1)

AudioObjectPropertyAddress :: struct {
	selector: u32,
	scope:    u32,
	element:  u32,
}

AudioBuffer :: struct {
	channels:  u32,
	byte_size: u32,
	data:      rawptr,
}

// Followed by the rest of the buffers.
AudioBufferList :: struct {
	count: u32,
	first: AudioBuffer,
}

// Followed by one more number for each stream after the first.
AudioHardwareIOProcStreamUsage :: struct {
	io_proc:      rawptr,
	stream_count: u32,
	is_on:        [1]u32,
}

AudioDeviceIOProc :: #type proc "c" (
	device: AudioObjectID,
	now: rawptr,
	input: ^AudioBufferList,
	input_time: rawptr,
	output: ^AudioBufferList,
	output_time: rawptr,
	client_data: rawptr,
) -> OSStatus

#assert(size_of(AudioBuffer) == 16)
#assert(offset_of(AudioBufferList, first) == 8)
#assert(offset_of(AudioHardwareIOProcStreamUsage, is_on) == 12)

SCOPE_GLOBAL :: u32('g' << 24 | 'l' << 16 | 'o' << 8 | 'b')
SCOPE_INPUT  :: u32('i' << 24 | 'n' << 16 | 'p' << 8 | 't')
SCOPE_OUTPUT :: u32('o' << 24 | 'u' << 16 | 't' << 8 | 'p')

HARDWARE_DEVICES             :: u32('d' << 24 | 'e' << 16 | 'v' << 8 | '#')
HARDWARE_DEFAULT_INPUT       :: u32('d' << 24 | 'I' << 16 | 'n' << 8 | ' ')
HARDWARE_DEFAULT_OUTPUT      :: u32('d' << 24 | 'O' << 16 | 'u' << 8 | 't')
HARDWARE_PROCESSES           :: u32('p' << 24 | 'r' << 16 | 's' << 8 | '#')
OBJECT_NAME                  :: u32('l' << 24 | 'n' << 16 | 'a' << 8 | 'm')
DEVICE_UID                   :: u32('u' << 24 | 'i' << 16 | 'd' << 8 | ' ')
DEVICE_IS_HIDDEN             :: u32('h' << 24 | 'i' << 16 | 'd' << 8 | 'n')
DEVICE_TRANSPORT_TYPE        :: u32('t' << 24 | 'r' << 16 | 'a' << 8 | 'n')
DEVICE_STREAMS               :: u32('s' << 24 | 't' << 16 | 'm' << 8 | '#')
DEVICE_STREAM_USAGE          :: u32('s' << 24 | 'u' << 16 | 's' << 8 | 'e')
DEVICE_STREAM_CONFIGURATION  :: u32('s' << 24 | 'l' << 16 | 'a' << 8 | 'y')
DEVICE_SAMPLE_RATE           :: u32('n' << 24 | 's' << 16 | 'r' << 8 | 't')
PROCESS_PID                  :: u32('p' << 24 | 'p' << 16 | 'i' << 8 | 'd')
PROCESS_IS_RUNNING_OUTPUT    :: u32('p' << 24 | 'i' << 16 | 'r' << 8 | 'o')
PROCESS_DEVICES              :: u32('p' << 24 | 'd' << 16 | 'v' << 8 | '#')
TAP_DESCRIPTION              :: u32('t' << 24 | 'd' << 16 | 's' << 8 | 'c')

TRANSPORT_TYPE_VIRTUAL       :: u32('v' << 24 | 'i' << 16 | 'r' << 8 | 't')

@(default_calling_convention="c")
foreign coreaudio {
	AudioObjectGetPropertyDataSize     :: proc(object: AudioObjectID, address: ^AudioObjectPropertyAddress, qualifier_size: u32, qualifier: rawptr, size: ^u32) -> OSStatus ---
	AudioObjectGetPropertyData         :: proc(object: AudioObjectID, address: ^AudioObjectPropertyAddress, qualifier_size: u32, qualifier: rawptr, size: ^u32, data: rawptr) -> OSStatus ---
	AudioObjectSetPropertyData         :: proc(object: AudioObjectID, address: ^AudioObjectPropertyAddress, qualifier_size: u32, qualifier: rawptr, size: u32, data: rawptr) -> OSStatus ---
	AudioDeviceCreateIOProcID          :: proc(device: AudioObjectID, io_proc: AudioDeviceIOProc, client_data: rawptr, proc_id: ^rawptr) -> OSStatus ---
	AudioDeviceDestroyIOProcID         :: proc(device: AudioObjectID, proc_id: rawptr) -> OSStatus ---
	AudioDeviceStart                   :: proc(device: AudioObjectID, proc_id: rawptr) -> OSStatus ---
	AudioDeviceStop                    :: proc(device: AudioObjectID, proc_id: rawptr) -> OSStatus ---
	AudioHardwareCreateProcessTap      :: proc(description: rawptr, tap: ^AudioObjectID) -> OSStatus ---
	AudioHardwareDestroyProcessTap     :: proc(tap: AudioObjectID) -> OSStatus ---
	AudioHardwareCreateAggregateDevice  :: proc(description: CF.DictionaryRef, device: ^AudioObjectID) -> OSStatus ---
	AudioHardwareDestroyAggregateDevice :: proc(device: AudioObjectID) -> OSStatus ---
}

@(default_calling_convention="c")
foreign libsystem {
	dlsym        :: proc(handle: rawptr, symbol: cstring) -> rawptr ---
	proc_pidpath :: proc(pid: c.int, buffer: [^]u8, size: u32) -> c.int ---
}

get_property :: proc($T: typeid, object: AudioObjectID, selector: u32, scope := SCOPE_GLOBAL) -> (value: T, ok: bool) {
	address := AudioObjectPropertyAddress{selector, scope, 0}
	size := u32(size_of(T))
	status := AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
	return value, status == 0 && size == size_of(T)
}

// Reads a property of any size. The memory is aligned for every type that is used here.
get_property_bytes :: proc(object: AudioObjectID, selector: u32, scope: u32) -> (data: []u64, size: u32) {
	address := AudioObjectPropertyAddress{selector, scope, 0}
	if AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) != 0 || size == 0 {
		return nil, 0
	}
	data = make([]u64, (size + 7) / 8, context.temp_allocator)
	if AudioObjectGetPropertyData(object, &address, 0, nil, &size, raw_data(data)) != 0 {
		return nil, 0
	}
	return data, size
}

get_ids :: proc(object: AudioObjectID, selector: u32, scope := SCOPE_GLOBAL) -> []AudioObjectID {
	data, size := get_property_bytes(object, selector, scope)
	return (cast([^]AudioObjectID)raw_data(data))[:size / size_of(AudioObjectID)]
}

get_string :: proc(object: AudioObjectID, selector: u32) -> (string, bool) {
	text, ok := get_property(CF.StringRef, object, selector)
	if !ok || text == nil {
		return "", false
	}
	defer CF.Release(text)
	return CF.StringCopyToOdinString(text, context.temp_allocator)
}

set_property :: proc(object: AudioObjectID, selector, scope: u32, data: rawptr, size: int) -> bool {
	address := AudioObjectPropertyAddress{selector, scope, 0}
	return AudioObjectSetPropertyData(object, &address, 0, nil, u32(size), data) == 0
}

get_channel_count :: proc(device: AudioObjectID, scope: u32) -> u32 {
	data, size := get_property_bytes(device, DEVICE_STREAM_CONFIGURATION, scope)
	if size < size_of(AudioBufferList) {
		return 0
	}
	list := cast(^AudioBufferList)raw_data(data)
	room := (size - u32(offset_of(AudioBufferList, first))) / size_of(AudioBuffer)
	channels: u32
	for b in (cast([^]AudioBuffer)&list.first)[:min(list.count, room)] {
		channels += b.channels
	}
	return channels
}

// Returns 0 if the device has gone.
get_sample_rate :: proc(device: AudioObjectID) -> u32 {
	rate, ok := get_property(f64, device, DEVICE_SAMPLE_RATE)
	return ok && rate > 0 ? u32(rate + 0.5) : 0
}
