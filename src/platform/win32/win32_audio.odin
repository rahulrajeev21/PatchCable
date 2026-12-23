package win32_platform

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import win32 "core:sys/windows"
import plat "../"

MAX_WIN32_STREAMS :: 64

Win32_Stream_Kind :: enum u8 {
	Capture_Device,
	Process_Loopback,
	Render_Device,
}

Win32_Stream :: struct {
	active:       bool,
	handle:       plat.Stream_Handle,
	kind:         Win32_Stream_Kind,
	device_id:    [plat.MAX_ID_LEN]u8,
	device_id_len: int,
	pid:          u32,
	format:       plat.Audio_Format,

	capture_cb:   plat.Audio_Capture_Proc,
	render_cb:    plat.Audio_Render_Proc,
	user_data:    rawptr,

	stop_flag:    u32,
	ready_event:  win32.HANDLE,
	init_ok:      bool,
	failed:       bool,
	worker:       ^thread.Thread,
}

Win32_Audio_State :: struct {
	initialized:   bool,
	com_init_here: bool,
	enumerator:    ^IMMDeviceEnumerator,
	policy_factory: ^IAudioPolicyConfigFactory,

	streams:       [MAX_WIN32_STREAMS]Win32_Stream,
	next_handle:   u64,
}

make_win32_audio_backend :: proc(state: ^Win32_Audio_State) -> plat.Audio_Backend {
	return plat.Audio_Backend{
		ctx                    = state,
		init                   = win32_audio_init,
		shutdown               = win32_audio_shutdown,
		enumerate_endpoints    = win32_enumerate_endpoints,
		enumerate_app_sessions = win32_enumerate_app_sessions,
		open_capture_device    = win32_open_capture_device,
		open_process_loopback  = win32_open_process_loopback,
		open_render_device     = win32_open_render_device,
		close_stream           = win32_close_stream,
		get_stream_format      = win32_get_stream_format,
		set_app_default_output = win32_set_app_default_output,
		reset_app_default_output = win32_reset_app_default_output,
	}
}

@(private="file")
utf16_to_utf8_buf :: proc(wstr: rawptr, out_buf: []u8) -> int {
	if wstr == nil || len(out_buf) == 0 {
		return 0
	}
	wlen := 0
	p := cast([^]u16)wstr
	for p[wlen] != 0 && wlen < 1024 {
		wlen += 1
	}
	if wlen == 0 {
		return 0
	}
	n := win32.WideCharToMultiByte(
		win32.CP_UTF8, 0, cast(win32.LPCWSTR)wstr, i32(wlen),
		raw_data(out_buf), i32(len(out_buf)),
		nil, nil,
	)
	if n < 0 {
		return 0
	}
	return int(n)
}

@(private="file")
is_virtual_device_name :: proc(name: string) -> bool {
	lower := strings.to_lower(name, context.temp_allocator)
	virtual_keywords := [?]string{
		"vb-audio",
		"cable input",
		"cable output",
		"voicemeeter",
		"virtual audio",
		"hi-fi cable",
		"vac ",
		"blackhole",
		"virtual cable",
	}
	for kw in virtual_keywords {
		if strings.contains(lower, kw) {
			return true
		}
	}
	return false
}

@(private="file")
query_process_exe_name :: proc(pid: u32, out_buf: []u8) -> int {
	if pid == 0 {
		return plat.copy_str_to_buf(out_buf, "System Sounds")
	}
	PROCESS_QUERY_LIMITED_INFORMATION :: win32.DWORD(0x1000)
	h := win32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if h == nil {
		return plat.copy_str_to_buf(out_buf, fmt.tprintf("PID %d", pid))
	}
	defer win32.CloseHandle(h)

	wpath: [512]u16
	size := win32.DWORD(len(wpath))
	if !QueryFullProcessImageNameW(h, 0, raw_data(wpath[:]), &size) {
		return plat.copy_str_to_buf(out_buf, fmt.tprintf("PID %d", pid))
	}

	full_buf: [512]u8
	full_len := utf16_to_utf8_buf(raw_data(wpath[:]), full_buf[:])
	full := string(full_buf[:full_len])

	base := full
	if idx := strings.last_index_any(full, "\\/"); idx >= 0 && idx + 1 < len(full) {
		base = full[idx + 1:]
	}
	return plat.copy_str_to_buf(out_buf, base)
}

@(private="file")
init_policy_factory :: proc(st: ^Win32_Audio_State) {
	class_name := win32.L("Windows.Media.Internal.AudioPolicyConfig")
	hstr: HSTRING
	hr := WindowsCreateString(class_name, u32(len("Windows.Media.Internal.AudioPolicyConfig")), &hstr)
	if hr < 0 {
		return
	}
	defer WindowsDeleteString(hstr)

	factory: rawptr
	iid := IID_IAudioPolicyConfigFactory_Win11
	hr = RoGetActivationFactory(hstr, &iid, &factory)
	if hr < 0 || factory == nil {
		iid = IID_IAudioPolicyConfigFactory_Win10
		hr = RoGetActivationFactory(hstr, &iid, &factory)
	}
	if hr >= 0 && factory != nil {
		st.policy_factory = cast(^IAudioPolicyConfigFactory)factory
	}
}

win32_audio_init :: proc(ctx: rawptr) -> bool {
	st := cast(^Win32_Audio_State)ctx
	st^ = {}
	st.next_handle = 1

	hr := CoInitializeEx(nil, COINIT_MULTITHREADED)
	if hr == 0 || hr == 1 {
		st.com_init_here = true
	}

	clsid := CLSID_MMDeviceEnumerator
	iid := IID_IMMDeviceEnumerator
	enum_ptr: rawptr
	hr = CoCreateInstance(&clsid, nil, CLSCTX_ALL, &iid, &enum_ptr)
	if hr < 0 || enum_ptr == nil {
		if st.com_init_here {
			CoUninitialize()
			st.com_init_here = false
		}
		return false
	}

	st.enumerator = cast(^IMMDeviceEnumerator)enum_ptr
	init_policy_factory(st)
	st.initialized = true
	plat.log_info("Win32 WASAPI initialized (AudioPolicyConfig=%v)", st.policy_factory != nil)
	return true
}

win32_audio_shutdown :: proc(ctx: rawptr) {
	st := cast(^Win32_Audio_State)ctx
	if !st.initialized {
		return
	}

	for i in 0 ..< MAX_WIN32_STREAMS {
		if st.streams[i].active {
			win32_close_stream(ctx, st.streams[i].handle)
		}
	}

	if st.policy_factory != nil {
		com_release(st.policy_factory)
		st.policy_factory = nil
	}
	if st.enumerator != nil {
		com_release(st.enumerator)
		st.enumerator = nil
	}
	if st.com_init_here {
		CoUninitialize()
		st.com_init_here = false
	}
	st.initialized = false
}

@(private="file")
enum_flow_endpoints :: proc(
	st: ^Win32_Audio_State,
	flow: EDataFlow,
	out_buf: []plat.Audio_Endpoint_Info,
	cursor: ^int,
) {
	if st.enumerator == nil || cursor^ >= len(out_buf) {
		return
	}

	default_id_buf: [plat.MAX_ID_LEN]u8
	default_id_len := 0
	def_dev: ^IMMDevice
	if st.enumerator.vtbl.GetDefaultAudioEndpoint(st.enumerator, flow, .eMultimedia, &def_dev) >= 0 && def_dev != nil {
		w_id: win32.LPWSTR
		if def_dev.vtbl.GetId(def_dev, &w_id) >= 0 && w_id != nil {
			default_id_len = utf16_to_utf8_buf(w_id, default_id_buf[:])
			CoTaskMemFree(w_id)
		}
		com_release(def_dev)
	}
	default_id := string(default_id_buf[:default_id_len])

	coll: ^IMMDeviceCollection
	if st.enumerator.vtbl.EnumAudioEndpoints(st.enumerator, flow, DEVICE_STATE_ACTIVE, &coll) < 0 || coll == nil {
		return
	}
	defer com_release(coll)

	count: u32
	if coll.vtbl.GetCount(coll, &count) < 0 {
		return
	}

	for i in 0 ..< count {
		if cursor^ >= len(out_buf) {
			break
		}
		dev: ^IMMDevice
		if coll.vtbl.Item(coll, i, &dev) < 0 || dev == nil {
			continue
		}

		info: plat.Audio_Endpoint_Info
		info.is_active = true
		info.format = {sample_rate = 48000, channels = 2}

		w_id: win32.LPWSTR
		if dev.vtbl.GetId(dev, &w_id) >= 0 && w_id != nil {
			info.id_len = utf16_to_utf8_buf(w_id, info.id[:])
			CoTaskMemFree(w_id)
		}

		props: ^IPropertyStore
		if dev.vtbl.OpenPropertyStore(dev, STGM_READ, &props) >= 0 && props != nil {
			pv: PROPVARIANT
			pkey := PKEY_Device_FriendlyName
			if props.vtbl.GetValue(props, &pkey, &pv) >= 0 {
				if pv.vt == VT_LPWSTR && pv.data.pwszVal != nil {
					info.name_len = utf16_to_utf8_buf(pv.data.pwszVal, info.name[:])
				}
				PropVariantClear(&pv)
			}
			com_release(props)
		}

		client_ptr: rawptr
		iid_ac := IID_IAudioClient
		if dev.vtbl.Activate(dev, &iid_ac, CLSCTX_ALL, nil, &client_ptr) >= 0 && client_ptr != nil {
			client := cast(^IAudioClient)client_ptr
			wfx: ^WAVEFORMATEX
			if client.vtbl.GetMixFormat(client, &wfx) >= 0 && wfx != nil {
				info.format.sample_rate = wfx.nSamplesPerSec
				info.format.channels = u32(wfx.nChannels)
				CoTaskMemFree(wfx)
			}
			com_release(client)
		}

		com_release(dev)

		if info.id_len == 0 {
			continue
		}
		if info.name_len == 0 {
			info.name_len = plat.copy_str_to_buf(info.name[:], "Audio Device")
		}

		name_str := plat.buf_to_str(info.name[:], info.name_len)
		id_str := plat.buf_to_str(info.id[:], info.id_len)
		info.is_default = (id_str == default_id)

		is_virt := is_virtual_device_name(name_str)
		if flow == .eCapture {
			info.kind = is_virt ? .Virtual_Input : .Hardware_Input
		} else {
			info.kind = is_virt ? .Virtual_Output : .Hardware_Output
		}

		out_buf[cursor^] = info
		cursor^ += 1
	}
}

win32_enumerate_endpoints :: proc(ctx: rawptr, out_buf: []plat.Audio_Endpoint_Info) -> int {
	st := cast(^Win32_Audio_State)ctx
	if !st.initialized || st.enumerator == nil {
		return 0
	}
	cursor := 0
	enum_flow_endpoints(st, .eCapture, out_buf, &cursor)
	enum_flow_endpoints(st, .eRender, out_buf, &cursor)
	return cursor
}

win32_enumerate_app_sessions :: proc(ctx: rawptr, out_buf: []plat.App_Session_Info) -> int {
	st := cast(^Win32_Audio_State)ctx
	if !st.initialized || st.enumerator == nil || len(out_buf) == 0 {
		return 0
	}

	coll: ^IMMDeviceCollection
	if st.enumerator.vtbl.EnumAudioEndpoints(st.enumerator, .eRender, DEVICE_STATE_ACTIVE, &coll) < 0 || coll == nil {
		return 0
	}
	defer com_release(coll)

	dev_count: u32
	if coll.vtbl.GetCount(coll, &dev_count) < 0 {
		return 0
	}

	my_pid := win32.GetCurrentProcessId()
	cursor := 0

	for d_idx in 0 ..< dev_count {
		if cursor >= len(out_buf) {
			break
		}
		dev: ^IMMDevice
		if coll.vtbl.Item(coll, d_idx, &dev) < 0 || dev == nil {
			continue
		}

		ep_id_buf: [plat.MAX_ID_LEN]u8
		ep_id_len := 0
		w_id: win32.LPWSTR
		if dev.vtbl.GetId(dev, &w_id) >= 0 && w_id != nil {
			ep_id_len = utf16_to_utf8_buf(w_id, ep_id_buf[:])
			CoTaskMemFree(w_id)
		}

		mgr_ptr: rawptr
		iid_mgr := IID_IAudioSessionManager2
		if dev.vtbl.Activate(dev, &iid_mgr, CLSCTX_ALL, nil, &mgr_ptr) >= 0 && mgr_ptr != nil {
			mgr := cast(^IAudioSessionManager2)mgr_ptr
			sess_enum: ^IAudioSessionEnumerator
			if mgr.vtbl.GetSessionEnumerator(mgr, &sess_enum) >= 0 && sess_enum != nil {
				sess_count: i32
				if sess_enum.vtbl.GetCount(sess_enum, &sess_count) >= 0 {
					for s_idx in 0 ..< sess_count {
						if cursor >= len(out_buf) {
							break
						}
						ctrl: ^IAudioSessionControl
						if sess_enum.vtbl.GetSession(sess_enum, s_idx, &ctrl) < 0 || ctrl == nil {
							continue
						}

						state_val: u32
						ctrl.vtbl.GetState(ctrl, &state_val)
						if state_val == 2 {
							com_release(ctrl)
							continue
						}

						ctrl2_ptr: rawptr
						iid_c2 := IID_IAudioSessionControl2
						if ctrl.vtbl.QueryInterface(ctrl, &iid_c2, &ctrl2_ptr) >= 0 && ctrl2_ptr != nil {
							ctrl2 := cast(^IAudioSessionControl2)ctrl2_ptr
							pid: win32.DWORD
							ctrl2.vtbl.GetProcessId(ctrl2, &pid)

							if pid != 0 && pid != my_pid {
								existing_idx := -1
								for k in 0 ..< cursor {
									if out_buf[k].pid == pid {
										existing_idx = k
										break
									}
								}

								peak: f32 = 0
								meter_ptr: rawptr
								iid_meter := IID_IAudioMeterInformation
								if ctrl.vtbl.QueryInterface(ctrl, &iid_meter, &meter_ptr) >= 0 && meter_ptr != nil {
									meter := cast(^IAudioMeterInformation)meter_ptr
									meter.vtbl.GetPeakValue(meter, &peak)
									com_release(meter)
								}

								if existing_idx >= 0 {
									if peak > out_buf[existing_idx].peak_level {
										out_buf[existing_idx].peak_level = peak
									}
								} else {
									app: plat.App_Session_Info
									app.pid = pid
									app.name_len = query_process_exe_name(pid, app.name[:])
									app.endpoint_id_len = plat.copy_str_to_buf(app.endpoint_id[:], string(ep_id_buf[:ep_id_len]))
									app.peak_level = peak
									app.is_active = true
									out_buf[cursor] = app
									cursor += 1
								}
							}
							com_release(ctrl2)
						}
						com_release(ctrl)
					}
				}
				com_release(sess_enum)
			}
			com_release(mgr)
		}
		com_release(dev)
	}

	return cursor
}

win32_set_app_default_output :: proc(ctx: rawptr, pid: u32, device_id: string) -> bool {
	st := cast(^Win32_Audio_State)ctx
	if !st.initialized || st.policy_factory == nil || pid == 0 || len(device_id) == 0 {
		return false
	}

	full_path := fmt.tprintf("\\\\?\\SWD#MMDEVAPI#%s#{{e6327cad-dcec-4949-ae8a-991e976a79d2}}", device_id)
	wpath := win32.utf8_to_wstring(full_path, context.temp_allocator)

	wlen: u32 = 0
	p := cast([^]u16)wpath
	for p[wlen] != 0 {
		wlen += 1
	}

	hstr: HSTRING
	if WindowsCreateString(cast([^]u16)wpath, wlen, &hstr) < 0 {
		return false
	}
	defer WindowsDeleteString(hstr)

	hr1 := st.policy_factory.vtbl.SetPersistedDefaultAudioEndpoint(st.policy_factory, pid, .eRender, .eMultimedia, hstr)
	hr2 := st.policy_factory.vtbl.SetPersistedDefaultAudioEndpoint(st.policy_factory, pid, .eRender, .eConsole, hstr)
	ok := hr1 >= 0 || hr2 >= 0
	if ok {
		plat.log_info("OS redirected PID %d -> %s", pid, device_id)
	} else {
		plat.log_warn("OS redirect failed for PID %d -> %s (hr1=0x%08X, hr2=0x%08X)", pid, device_id, transmute(u32)hr1, transmute(u32)hr2)
	}
	return ok
}

win32_reset_app_default_output :: proc(ctx: rawptr, pid: u32) -> bool {
	st := cast(^Win32_Audio_State)ctx
	if !st.initialized || st.policy_factory == nil || pid == 0 {
		return false
	}
	// Without a device id, the app follows the system default again.
	hr1 := st.policy_factory.vtbl.SetPersistedDefaultAudioEndpoint(st.policy_factory, pid, .eRender, .eMultimedia, nil)
	hr2 := st.policy_factory.vtbl.SetPersistedDefaultAudioEndpoint(st.policy_factory, pid, .eRender, .eConsole, nil)
	ok := hr1 >= 0 && hr2 >= 0
	if ok {
		plat.log_info("OS redirect undone for PID %d", pid)
	} else {
		// This also happens if the app has exited.
		plat.log_warn("Could not undo OS redirect for PID %d (hr1=0x%08X, hr2=0x%08X)", pid, transmute(u32)hr1, transmute(u32)hr2)
	}
	return ok
}

Loopback_Handler :: struct {
	vtbl:      ^IActivateAudioInterfaceCompletionHandler_VTable,
	ref_count: u32,
	event:     win32.HANDLE,
	result_hr: win32.HRESULT,
	client:    ^IAudioClient,
}

@(private="file")
loopback_handler_qi :: proc "system" (this: rawptr, riid: ^win32.GUID, ppv: ^rawptr) -> win32.HRESULT {
	if ppv == nil {
		return transmute(win32.HRESULT)u32(win32.E_POINTER)
	}
	if riid^ == IID_IUnknown || riid^ == IID_IAgileObject || riid^ == IID_IActivateAudioInterfaceCompletionHandler {
		ppv^ = this
		h := cast(^Loopback_Handler)this
		sync.atomic_add(&h.ref_count, 1)
		return 0
	}
	ppv^ = nil
	return transmute(win32.HRESULT)u32(win32.E_NOINTERFACE)
}

@(private="file")
loopback_handler_addref :: proc "system" (this: rawptr) -> u32 {
	h := cast(^Loopback_Handler)this
	return sync.atomic_add(&h.ref_count, 1) + 1
}

@(private="file")
loopback_handler_release :: proc "system" (this: rawptr) -> u32 {
	h := cast(^Loopback_Handler)this
	return sync.atomic_sub(&h.ref_count, 1) - 1
}

@(private="file")
loopback_handler_completed :: proc "system" (this: ^IActivateAudioInterfaceCompletionHandler, op: ^IActivateAudioInterfaceAsyncOperation) -> win32.HRESULT {
	h := cast(^Loopback_Handler)this
	hr_act: win32.HRESULT
	unk: ^IUnknown
	hr := op.vtbl.GetActivateResult(op, &hr_act, &unk)
	if hr >= 0 && hr_act >= 0 && unk != nil {
		h.client = cast(^IAudioClient)unk
		h.result_hr = 0
	} else {
		h.result_hr = hr < 0 ? hr : hr_act
	}
	win32.SetEvent(h.event)
	return 0
}

@(private="file")
loopback_handler_vtbl := IActivateAudioInterfaceCompletionHandler_VTable{
	QueryInterface    = loopback_handler_qi,
	AddRef            = loopback_handler_addref,
	Release           = loopback_handler_release,
	ActivateCompleted = loopback_handler_completed,
}

@(private="file")
make_float_wfx :: proc(sample_rate: u32, channels: u16) -> WAVEFORMATEX {
	block_align := channels * 4
	return WAVEFORMATEX{
		wFormatTag      = WAVE_FORMAT_IEEE_FLOAT,
		nChannels       = channels,
		nSamplesPerSec  = sample_rate,
		nAvgBytesPerSec = sample_rate * u32(block_align),
		nBlockAlign     = block_align,
		wBitsPerSample  = 32,
		cbSize          = 0,
	}
}

@(private="file")
capture_worker_proc :: proc(s: ^Win32_Stream) {
	hr_com := CoInitializeEx(nil, COINIT_MULTITHREADED)
	com_here := (hr_com == 0 || hr_com == 1)
	defer if com_here { CoUninitialize() }

	task_idx: win32.DWORD = 0
	mmcss := AvSetMmThreadCharacteristicsW(win32.L("Pro Audio"), &task_idx)
	defer if mmcss != nil { AvRevertMmThreadCharacteristics(mmcss) }

	client: ^IAudioClient
	wfx: WAVEFORMATEX

	if s.kind == .Process_Loopback {
		act_params := AUDIOCLIENT_ACTIVATION_PARAMS{
			ActivationType = AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK,
			ProcessLoopbackParams = {
				TargetProcessId     = s.pid,
				ProcessLoopbackMode = PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE,
			},
		}
		pv: PROPVARIANT
		pv.vt = VT_BLOB
		pv.data.blob = {
			cbSize    = size_of(AUDIOCLIENT_ACTIVATION_PARAMS),
			pBlobData = cast([^]u8)&act_params,
		}

		ev := win32.CreateEventW(nil, false, false, nil)
		defer win32.CloseHandle(ev)

		handler := Loopback_Handler{
			vtbl      = &loopback_handler_vtbl,
			ref_count = 1,
			event     = ev,
			result_hr = -1,
		}

		op: ^IActivateAudioInterfaceAsyncOperation
		iid_ac := IID_IAudioClient
		hr := ActivateAudioInterfaceAsync(
			win32.L("VAD\\Process_Loopback"),
			&iid_ac,
			&pv,
			cast(^IActivateAudioInterfaceCompletionHandler)&handler,
			&op,
		)
		if hr >= 0 {
			win32.WaitForSingleObject(ev, 2000)
			if op != nil {
				com_release(op)
			}
			if handler.result_hr >= 0 {
				client = handler.client
			}
		}
		wfx = make_float_wfx(48000, 2)
	} else {
		clsid := CLSID_MMDeviceEnumerator
		iid_e := IID_IMMDeviceEnumerator
		enum_ptr: rawptr
		if CoCreateInstance(&clsid, nil, CLSCTX_ALL, &iid_e, &enum_ptr) >= 0 && enum_ptr != nil {
			enumerator := cast(^IMMDeviceEnumerator)enum_ptr
			dev_id_str := plat.buf_to_str(s.device_id[:], s.device_id_len)
			w_id := win32.utf8_to_wstring(dev_id_str, context.temp_allocator)
			dev: ^IMMDevice
			if enumerator.vtbl.GetDevice(enumerator, w_id, &dev) >= 0 && dev != nil {
				c_ptr: rawptr
				iid_ac := IID_IAudioClient
				if dev.vtbl.Activate(dev, &iid_ac, CLSCTX_ALL, nil, &c_ptr) >= 0 && c_ptr != nil {
					client = cast(^IAudioClient)c_ptr
					mix_wfx: ^WAVEFORMATEX
					if client.vtbl.GetMixFormat(client, &mix_wfx) >= 0 && mix_wfx != nil {
						ch := mix_wfx.nChannels
						if ch > 2 { ch = 2 }
						if ch == 0 { ch = 1 }
						wfx = make_float_wfx(mix_wfx.nSamplesPerSec, ch)
						CoTaskMemFree(mix_wfx)
					} else {
						wfx = make_float_wfx(48000, 2)
					}
				}
				com_release(dev)
			}
			com_release(enumerator)
		}
	}

	if client == nil {
		s.init_ok = false
		win32.SetEvent(s.ready_event)
		return
	}
	defer com_release(client)

	flags := AUDCLNT_STREAMFLAGS_EVENTCALLBACK
	if s.kind == .Process_Loopback {
		flags |= AUDCLNT_STREAMFLAGS_LOOPBACK
	} else {
		flags |= AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY
	}

	hr := client.vtbl.Initialize(client, .SHARED, flags, 200_000, 0, &wfx, nil)
	if hr < 0 {
		s.init_ok = false
		win32.SetEvent(s.ready_event)
		return
	}

	audio_ev := win32.CreateEventW(nil, false, false, nil)
	defer win32.CloseHandle(audio_ev)
	client.vtbl.SetEventHandle(client, audio_ev)

	cap_ptr: rawptr
	iid_cap := IID_IAudioCaptureClient
	if client.vtbl.GetService(client, &iid_cap, &cap_ptr) < 0 || cap_ptr == nil {
		s.init_ok = false
		win32.SetEvent(s.ready_event)
		return
	}
	cap_client := cast(^IAudioCaptureClient)cap_ptr
	defer com_release(cap_client)

	s.format = {sample_rate = wfx.nSamplesPerSec, channels = u32(wfx.nChannels)}
	if client.vtbl.Start(client) < 0 {
		s.init_ok = false
		win32.SetEvent(s.ready_event)
		return
	}
	defer client.vtbl.Stop(client)

	s.init_ok = true
	win32.SetEvent(s.ready_event)

	silence_buf: [2048]f32

	for sync.atomic_load_explicit(&s.stop_flag, .Acquire) == 0 {
		win32.WaitForSingleObject(audio_ev, 50)
		if sync.atomic_load_explicit(&s.stop_flag, .Acquire) != 0 {
			break
		}

		for {
			packet_len: u32 = 0
			if cap_client.vtbl.GetNextPacketSize(cap_client, &packet_len) < 0 {
				// The device has gone, or its format has changed.
				sync.atomic_store(&s.failed, true)
				break
			}
			if packet_len == 0 {
				break
			}
			data_ptr: [^]u8
			num_frames: u32
			buf_flags: win32.DWORD
			if cap_client.vtbl.GetBuffer(cap_client, &data_ptr, &num_frames, &buf_flags, nil, nil) < 0 {
				break
			}
			if num_frames > 0 && s.capture_cb != nil {
				if (buf_flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || data_ptr == nil {
					max_sil := u32(len(silence_buf)) / max(u32(1), s.format.channels)
					s.capture_cb(s.user_data, raw_data(silence_buf[:]), min(num_frames, max_sil), s.format)
				} else {
					s.capture_cb(s.user_data, cast([^]f32)data_ptr, num_frames, s.format)
				}
			}
			cap_client.vtbl.ReleaseBuffer(cap_client, num_frames)
		}
	}
}

@(private="file")
render_worker_proc :: proc(s: ^Win32_Stream) {
	hr_com := CoInitializeEx(nil, COINIT_MULTITHREADED)
	com_here := (hr_com == 0 || hr_com == 1)
	defer if com_here { CoUninitialize() }

	task_idx: win32.DWORD = 0
	mmcss := AvSetMmThreadCharacteristicsW(win32.L("Pro Audio"), &task_idx)
	defer if mmcss != nil { AvRevertMmThreadCharacteristics(mmcss) }

	client: ^IAudioClient
	wfx: WAVEFORMATEX

	clsid := CLSID_MMDeviceEnumerator
	iid_e := IID_IMMDeviceEnumerator
	enum_ptr: rawptr
	if CoCreateInstance(&clsid, nil, CLSCTX_ALL, &iid_e, &enum_ptr) >= 0 && enum_ptr != nil {
		enumerator := cast(^IMMDeviceEnumerator)enum_ptr
		dev_id_str := plat.buf_to_str(s.device_id[:], s.device_id_len)
		w_id := win32.utf8_to_wstring(dev_id_str, context.temp_allocator)
		dev: ^IMMDevice
		if enumerator.vtbl.GetDevice(enumerator, w_id, &dev) >= 0 && dev != nil {
			c_ptr: rawptr
			iid_ac := IID_IAudioClient
			if dev.vtbl.Activate(dev, &iid_ac, CLSCTX_ALL, nil, &c_ptr) >= 0 && c_ptr != nil {
				client = cast(^IAudioClient)c_ptr
				mix_wfx: ^WAVEFORMATEX
				if client.vtbl.GetMixFormat(client, &mix_wfx) >= 0 && mix_wfx != nil {
					ch := mix_wfx.nChannels
					if ch > 2 { ch = 2 }
					if ch == 0 { ch = 2 }
					wfx = make_float_wfx(mix_wfx.nSamplesPerSec, ch)
					CoTaskMemFree(mix_wfx)
				} else {
					wfx = make_float_wfx(48000, 2)
				}
			}
			com_release(dev)
		}
		com_release(enumerator)
	}

	if client == nil {
		s.init_ok = false
		win32.SetEvent(s.ready_event)
		return
	}
	defer com_release(client)

	flags := AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY
	if client.vtbl.Initialize(client, .SHARED, flags, 200_000, 0, &wfx, nil) < 0 {
		s.init_ok = false
		win32.SetEvent(s.ready_event)
		return
	}

	buf_frames: u32
	if client.vtbl.GetBufferSize(client, &buf_frames) < 0 || buf_frames == 0 {
		s.init_ok = false
		win32.SetEvent(s.ready_event)
		return
	}

	audio_ev := win32.CreateEventW(nil, false, false, nil)
	defer win32.CloseHandle(audio_ev)
	client.vtbl.SetEventHandle(client, audio_ev)

	ren_ptr: rawptr
	iid_ren := IID_IAudioRenderClient
	if client.vtbl.GetService(client, &iid_ren, &ren_ptr) < 0 || ren_ptr == nil {
		s.init_ok = false
		win32.SetEvent(s.ready_event)
		return
	}
	ren_client := cast(^IAudioRenderClient)ren_ptr
	defer com_release(ren_client)

	s.format = {sample_rate = wfx.nSamplesPerSec, channels = u32(wfx.nChannels)}

	init_data: [^]u8
	if ren_client.vtbl.GetBuffer(ren_client, buf_frames, &init_data) >= 0 {
		ren_client.vtbl.ReleaseBuffer(ren_client, buf_frames, AUDCLNT_BUFFERFLAGS_SILENT)
	}

	if client.vtbl.Start(client) < 0 {
		s.init_ok = false
		win32.SetEvent(s.ready_event)
		return
	}
	defer client.vtbl.Stop(client)

	s.init_ok = true
	win32.SetEvent(s.ready_event)

	for sync.atomic_load_explicit(&s.stop_flag, .Acquire) == 0 {
		win32.WaitForSingleObject(audio_ev, 50)
		if sync.atomic_load_explicit(&s.stop_flag, .Acquire) != 0 {
			break
		}

		padding: u32 = 0
		if client.vtbl.GetCurrentPadding(client, &padding) < 0 {
			// The device has gone, or its format has changed.
			sync.atomic_store(&s.failed, true)
			continue
		}
		avail := buf_frames - padding
		if avail == 0 {
			continue
		}

		out_ptr: [^]u8
		if ren_client.vtbl.GetBuffer(ren_client, avail, &out_ptr) >= 0 && out_ptr != nil {
			if s.render_cb != nil {
				s.render_cb(s.user_data, cast([^]f32)out_ptr, avail, s.format)
			}
			ren_client.vtbl.ReleaseBuffer(ren_client, avail, 0)
		}
	}
}

@(private="file")
spawn_stream :: proc(
	st: ^Win32_Audio_State,
	kind: Win32_Stream_Kind,
	device_id: string,
	pid: u32,
	cap_cb: plat.Audio_Capture_Proc,
	ren_cb: plat.Audio_Render_Proc,
	user_data: rawptr,
) -> plat.Stream_Handle {
	for i in 0 ..< MAX_WIN32_STREAMS {
		if !st.streams[i].active {
			s := &st.streams[i]
			s^ = {}
			s.active = true
			s.handle = plat.Stream_Handle(st.next_handle)
			st.next_handle += 1
			s.kind = kind
			s.device_id_len = plat.copy_str_to_buf(s.device_id[:], device_id)
			s.pid = pid
			s.capture_cb = cap_cb
			s.render_cb = ren_cb
			s.user_data = user_data
			s.ready_event = win32.CreateEventW(nil, false, false, nil)

			if kind == .Render_Device {
				s.worker = thread.create_and_start_with_poly_data(s, render_worker_proc)
			} else {
				s.worker = thread.create_and_start_with_poly_data(s, capture_worker_proc)
			}

			win32.WaitForSingleObject(s.ready_event, 3000)
			if !s.init_ok {
				plat.log_error("Failed to open WASAPI stream (kind=%v, pid=%d, dev=%s)", kind, pid, device_id)
				win32_close_stream(st, s.handle)
				return plat.INVALID_STREAM
			}
			plat.log_info("Opened WASAPI stream #%d (kind=%v, pid=%d, %dHz %dch)", u64(s.handle), kind, pid, s.format.sample_rate, s.format.channels)
			return s.handle
		}
	}
	return plat.INVALID_STREAM
}

win32_open_capture_device :: proc(ctx: rawptr, device_id: string, cb: plat.Audio_Capture_Proc, user_data: rawptr) -> plat.Stream_Handle {
	st := cast(^Win32_Audio_State)ctx
	return spawn_stream(st, .Capture_Device, device_id, 0, cb, nil, user_data)
}

win32_open_process_loopback :: proc(ctx: rawptr, pid: u32, cb: plat.Audio_Capture_Proc, user_data: rawptr) -> plat.Stream_Handle {
	st := cast(^Win32_Audio_State)ctx
	return spawn_stream(st, .Process_Loopback, "", pid, cb, nil, user_data)
}

win32_open_render_device :: proc(ctx: rawptr, device_id: string, cb: plat.Audio_Render_Proc, user_data: rawptr) -> plat.Stream_Handle {
	st := cast(^Win32_Audio_State)ctx
	return spawn_stream(st, .Render_Device, device_id, 0, nil, cb, user_data)
}

win32_close_stream :: proc(ctx: rawptr, handle: plat.Stream_Handle) {
	st := cast(^Win32_Audio_State)ctx
	for i in 0 ..< MAX_WIN32_STREAMS {
		s := &st.streams[i]
		if s.active && s.handle == handle {
			sync.atomic_store_explicit(&s.stop_flag, 1, .Release)
			if s.worker != nil {
				thread.join(s.worker)
				thread.destroy(s.worker)
				s.worker = nil
			}
			if s.ready_event != nil {
				win32.CloseHandle(s.ready_event)
				s.ready_event = nil
			}
			s.active = false
			return
		}
	}
}

win32_get_stream_format :: proc(ctx: rawptr, handle: plat.Stream_Handle) -> plat.Audio_Format {
	st := cast(^Win32_Audio_State)ctx
	for i in 0 ..< MAX_WIN32_STREAMS {
		s := &st.streams[i]
		if s.active && s.handle == handle {
			if sync.atomic_load(&s.failed) {
				return {}
			}
			return s.format
		}
	}
	return {48000, 2}
}
