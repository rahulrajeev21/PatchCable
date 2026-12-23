package linux_platform

import "core:c"

// The parts of PipeWire's C API that PatchCable uses. Many of PipeWire's functions exist only as C macros that call
// through a table of function pointers, so those tables are declared here too.

foreign import pipewire "system:pipewire-0.3"

PW_ID_CORE :: u32(0)
PW_ID_ANY  :: ~u32(0)

PW_TYPE_CORE     :: "PipeWire:Interface:Core"
PW_TYPE_NODE     :: "PipeWire:Interface:Node"
PW_TYPE_PORT     :: "PipeWire:Interface:Port"
PW_TYPE_LINK     :: "PipeWire:Interface:Link"
PW_TYPE_CLIENT   :: "PipeWire:Interface:Client"
PW_TYPE_METADATA :: "PipeWire:Interface:Metadata"

PW_VERSION_REGISTRY :: 3
PW_VERSION_NODE     :: 3
PW_VERSION_LINK     :: 3
PW_VERSION_CLIENT   :: 3
PW_VERSION_METADATA :: 3

PW_NODE_CHANGE_MASK_PROPS :: u64(1 << 3)
PW_NODE_STATE_RUNNING     :: c.int(3)

PW_DIRECTION_INPUT  :: c.int(0)
PW_DIRECTION_OUTPUT :: c.int(1)

PW_STREAM_FLAG_MAP_BUFFERS :: c.int(1 << 2)
PW_STREAM_FLAG_RT_PROCESS  :: c.int(1 << 4)

pw_thread_loop :: struct {}
pw_loop        :: struct {}
pw_context     :: struct {}
pw_properties  :: struct {}
pw_stream      :: struct {}
pw_core        :: struct { using iface: spa_interface }
pw_registry    :: struct { using iface: spa_interface }
pw_proxy       :: struct { using iface: spa_interface }

spa_list :: struct {
	next, prev: ^spa_list,
}

spa_hook :: struct {
	link:    spa_list,
	funcs:   rawptr,
	data:    rawptr,
	removed: proc "c" (hook: ^spa_hook),
	priv:    rawptr,
}

spa_interface :: struct {
	type:    cstring,
	version: u32,
	funcs:   rawptr,
	data:    rawptr,
}

spa_dict_item :: struct {
	key, value: cstring,
}

spa_dict :: struct {
	flags:   u32,
	n_items: u32,
	items:   [^]spa_dict_item,
}

spa_chunk :: struct {
	offset: u32,
	size:   u32,
	stride: i32,
	flags:  i32,
}

spa_data :: struct {
	type:      u32,
	flags:     u32,
	fd:        i64,
	mapoffset: u32,
	maxsize:   u32,
	data:      rawptr,
	chunk:     ^spa_chunk,
}

spa_buffer :: struct {
	n_metas: u32,
	n_datas: u32,
	metas:   rawptr,
	datas:   [^]spa_data,
}

pw_buffer :: struct {
	buffer:    ^spa_buffer,
	user_data: rawptr,
	size:      u64,
	requested: u64,
}

pw_core_methods :: struct {
	version:       u32,
	add_listener:  proc "c" (object: rawptr, listener: ^spa_hook, events: ^pw_core_events, data: rawptr) -> c.int,
	hello:         rawptr,
	sync:          proc "c" (object: rawptr, id: u32, seq: c.int) -> c.int,
	pong:          rawptr,
	error:         rawptr,
	get_registry:  proc "c" (object: rawptr, version: u32, user_data_size: c.size_t) -> ^pw_registry,
	create_object: proc "c" (object: rawptr, factory, type: cstring, version: u32, props: ^spa_dict, user_data_size: c.size_t) -> ^pw_proxy,
	destroy:       rawptr,
}

pw_core_events :: struct {
	version:     u32,
	info:        rawptr,
	done:        proc "c" (data: rawptr, id: u32, seq: c.int),
	ping:        rawptr,
	error:       proc "c" (data: rawptr, id: u32, seq, res: c.int, message: cstring),
	remove_id:   rawptr,
	bound_id:    rawptr,
	add_mem:     rawptr,
	remove_mem:  rawptr,
	bound_props: rawptr,
}

pw_registry_methods :: struct {
	version:      u32,
	add_listener: proc "c" (object: rawptr, listener: ^spa_hook, events: ^pw_registry_events, data: rawptr) -> c.int,
	bind:         proc "c" (object: rawptr, id: u32, type: cstring, version: u32, user_data_size: c.size_t) -> ^pw_proxy,
	destroy:      rawptr,
}

pw_registry_events :: struct {
	version:       u32,
	global:        proc "c" (data: rawptr, id, permissions: u32, type: cstring, version: u32, props: ^spa_dict),
	global_remove: proc "c" (data: rawptr, id: u32),
}

pw_node_info :: struct {
	id:                 u32,
	max_input_ports:    u32,
	max_output_ports:   u32,
	change_mask:        u64,
	n_input_ports:      u32,
	n_output_ports:     u32,
	state:              c.int,
	error:              cstring,
	props:              ^spa_dict,
	params:             rawptr,
	n_params:           u32,
}

pw_node_events :: struct {
	version: u32,
	info:    proc "c" (data: rawptr, info: ^pw_node_info),
	param:   rawptr,
}

pw_client_info :: struct {
	id:          u32,
	change_mask: u64,
	props:       ^spa_dict,
}

pw_client_events :: struct {
	version:     u32,
	info:        proc "c" (data: rawptr, info: ^pw_client_info),
	permissions: rawptr,
}

pw_metadata_events :: struct {
	version:  u32,
	property: proc "c" (data: rawptr, subject: u32, key, type, value: cstring) -> c.int,
}

pw_metadata_methods :: struct {
	version:      u32,
	add_listener: rawptr,
	set_property: proc "c" (object: rawptr, subject: u32, key, type, value: cstring) -> c.int,
	clear:        rawptr,
}

pw_stream_events :: struct {
	version:       u32,
	destroy:       rawptr,
	state_changed: rawptr,
	control_info:  rawptr,
	io_changed:    rawptr,
	param_changed: rawptr,
	add_buffer:    rawptr,
	remove_buffer: rawptr,
	process:       proc "c" (data: rawptr),
	drained:       rawptr,
	command:       rawptr,
	trigger_done:  rawptr,
}

@(default_calling_convention="c")
foreign pipewire {
	pw_init                    :: proc(argc: ^c.int, argv: ^[^]cstring) ---

	pw_thread_loop_new         :: proc(name: cstring, props: ^spa_dict) -> ^pw_thread_loop ---
	pw_thread_loop_destroy     :: proc(loop: ^pw_thread_loop) ---
	pw_thread_loop_get_loop    :: proc(loop: ^pw_thread_loop) -> ^pw_loop ---
	pw_thread_loop_start       :: proc(loop: ^pw_thread_loop) -> c.int ---
	pw_thread_loop_stop        :: proc(loop: ^pw_thread_loop) ---
	pw_thread_loop_lock        :: proc(loop: ^pw_thread_loop) ---
	pw_thread_loop_unlock      :: proc(loop: ^pw_thread_loop) ---
	pw_thread_loop_timed_wait  :: proc(loop: ^pw_thread_loop, wait_max_sec: c.int) -> c.int ---
	pw_thread_loop_signal      :: proc(loop: ^pw_thread_loop, wait_for_accept: bool) ---

	pw_context_new             :: proc(loop: ^pw_loop, props: ^pw_properties, user_data_size: c.size_t) -> ^pw_context ---
	pw_context_destroy         :: proc(ctx: ^pw_context) ---
	pw_context_connect         :: proc(ctx: ^pw_context, props: ^pw_properties, user_data_size: c.size_t) -> ^pw_core ---
	pw_core_disconnect         :: proc(core: ^pw_core) -> c.int ---

	pw_proxy_add_object_listener :: proc(proxy: ^pw_proxy, listener: ^spa_hook, funcs, data: rawptr) ---
	pw_proxy_destroy           :: proc(proxy: ^pw_proxy) ---

	pw_properties_new_dict     :: proc(dict: ^spa_dict) -> ^pw_properties ---

	pw_stream_new              :: proc(core: ^pw_core, name: cstring, props: ^pw_properties) -> ^pw_stream ---
	pw_stream_destroy          :: proc(stream: ^pw_stream) ---
	pw_stream_add_listener     :: proc(stream: ^pw_stream, listener: ^spa_hook, events: ^pw_stream_events, data: rawptr) ---
	pw_stream_connect          :: proc(stream: ^pw_stream, direction: c.int, target_id: u32, flags: c.int, params: [^]rawptr, n_params: u32) -> c.int ---
	pw_stream_get_node_id      :: proc(stream: ^pw_stream) -> u32 ---
	pw_stream_dequeue_buffer   :: proc(stream: ^pw_stream) -> ^pw_buffer ---
	pw_stream_queue_buffer     :: proc(stream: ^pw_stream, buffer: ^pw_buffer) -> c.int ---
}

pw_core_add_listener :: proc "c" (core: ^pw_core, listener: ^spa_hook, events: ^pw_core_events, data: rawptr) {
	(cast(^pw_core_methods)core.funcs).add_listener(core.data, listener, events, data)
}

pw_core_sync :: proc "c" (core: ^pw_core) {
	(cast(^pw_core_methods)core.funcs).sync(core.data, PW_ID_CORE, 0)
}

pw_core_get_registry :: proc "c" (core: ^pw_core) -> ^pw_registry {
	return (cast(^pw_core_methods)core.funcs).get_registry(core.data, PW_VERSION_REGISTRY, 0)
}

pw_core_create_object :: proc "c" (core: ^pw_core, factory, type: cstring, version: u32, props: ^spa_dict) -> ^pw_proxy {
	return (cast(^pw_core_methods)core.funcs).create_object(core.data, factory, type, version, props, 0)
}

pw_registry_add_listener :: proc "c" (registry: ^pw_registry, listener: ^spa_hook, events: ^pw_registry_events, data: rawptr) {
	(cast(^pw_registry_methods)registry.funcs).add_listener(registry.data, listener, events, data)
}

pw_registry_bind :: proc "c" (registry: ^pw_registry, id: u32, type: cstring, version: u32) -> ^pw_proxy {
	return (cast(^pw_registry_methods)registry.funcs).bind(registry.data, id, type, version, 0)
}

pw_metadata_set_property :: proc "c" (metadata: ^pw_proxy, subject: u32, key, type, value: cstring) {
	(cast(^pw_metadata_methods)metadata.funcs).set_property(metadata.data, subject, key, type, value)
}

spa_hook_remove :: proc "c" (hook: ^spa_hook) {
	if hook.link.prev != nil {
		hook.link.prev.next = hook.link.next
		hook.link.next.prev = hook.link.prev
		hook.link = {}
	}
	if hook.removed != nil {
		hook.removed(hook)
	}
}

// The audio format that a stream asks for, laid out as PipeWire's own macros would build it.
Format_Param :: struct {
	size, type:         u32,
	object_type, id:    u32,
	media_type:         Id_Prop,
	media_subtype:      Id_Prop,
	format:             Id_Prop,
	rate:               Id_Prop,
	channels:           Id_Prop,
	position_key:       u32,
	position_flags:     u32,
	position_size:      u32,
	position_type:      u32,
	position_item_size: u32,
	position_item_type: u32,
	position:           [2]u32,
}

Id_Prop :: struct {
	key, flags:  u32,
	size, type:  u32,
	value, _pad: u32,
}

make_format_param :: proc(rate, channels: u32) -> Format_Param {
	SPA_TYPE_Id             :: 3
	SPA_TYPE_Int            :: 4
	SPA_TYPE_Array          :: 13
	SPA_TYPE_Object         :: 15
	SPA_TYPE_OBJECT_Format  :: 0x40003
	SPA_PARAM_EnumFormat    :: 3
	SPA_FORMAT_mediaType    :: 1
	SPA_FORMAT_mediaSubtype :: 2
	SPA_FORMAT_AUDIO_format   :: 0x10001
	SPA_FORMAT_AUDIO_rate     :: 0x10003
	SPA_FORMAT_AUDIO_channels :: 0x10004
	SPA_FORMAT_AUDIO_position :: 0x10005
	SPA_MEDIA_TYPE_audio    :: 1
	SPA_MEDIA_SUBTYPE_raw   :: 1
	SPA_AUDIO_FORMAT_F32_LE :: 283
	SPA_AUDIO_CHANNEL_MONO  :: 2
	SPA_AUDIO_CHANNEL_FL    :: 3
	SPA_AUDIO_CHANNEL_FR    :: 4

	prop :: proc(key, type, value: u32) -> Id_Prop {
		return {key = key, size = 4, type = type, value = value}
	}
	return Format_Param{
		size               = size_of(Format_Param) - 8,
		type               = SPA_TYPE_Object,
		object_type        = SPA_TYPE_OBJECT_Format,
		id                 = SPA_PARAM_EnumFormat,
		media_type         = prop(SPA_FORMAT_mediaType, SPA_TYPE_Id, SPA_MEDIA_TYPE_audio),
		media_subtype      = prop(SPA_FORMAT_mediaSubtype, SPA_TYPE_Id, SPA_MEDIA_SUBTYPE_raw),
		format             = prop(SPA_FORMAT_AUDIO_format, SPA_TYPE_Id, SPA_AUDIO_FORMAT_F32_LE),
		rate               = prop(SPA_FORMAT_AUDIO_rate, SPA_TYPE_Int, rate),
		channels           = prop(SPA_FORMAT_AUDIO_channels, SPA_TYPE_Int, channels),
		position_key       = SPA_FORMAT_AUDIO_position,
		position_size      = 8 + 4 * channels,
		position_type      = SPA_TYPE_Array,
		position_item_size = 4,
		position_item_type = SPA_TYPE_Id,
		position           = channels == 1 ? {SPA_AUDIO_CHANNEL_MONO, 0} : {SPA_AUDIO_CHANNEL_FL, SPA_AUDIO_CHANNEL_FR},
	}
}

#assert(size_of(spa_hook) == 48)
#assert(size_of(spa_interface) == 32)
#assert(size_of(spa_data) == 40)
#assert(size_of(pw_node_info) == 72)
#assert(size_of(pw_client_info) == 24)
#assert(size_of(Format_Param) == 168)
