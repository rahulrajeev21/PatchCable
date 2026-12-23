package macos_platform

import "core:c"
import "core:fmt"
import "core:strings"

Audio_Process :: struct {
	// Core Audio's object for the process.
	object: AudioObjectID,
	pid:    u32,
	// The process id of the app that the process belongs to. An app belongs to itself.
	app:    u32,
}

list_processes :: proc() -> []Audio_Process {
	objects := get_ids(AUDIO_SYSTEM_OBJECT, HARDWARE_PROCESSES)
	processes := make([dynamic]Audio_Process, 0, len(objects), context.temp_allocator)
	for object in objects {
		pid, ok := get_property(i32, object, PROCESS_PID)
		if ok && pid > 0 {
			append(&processes, Audio_Process{object, u32(pid), responsible_app(u32(pid))})
		}
	}
	return processes[:]
}

processes_of_app :: proc(processes: []Audio_Process, app: u32) -> []AudioObjectID {
	objects := make([dynamic]AudioObjectID, context.temp_allocator)
	for p in processes {
		if p.app == app || p.pid == app {
			append(&objects, p.object)
		}
	}
	return objects[:]
}

is_playing :: proc(p: Audio_Process) -> bool {
	running, _ := get_property(u32, p.object, PROCESS_IS_RUNNING_OUTPUT)
	return running == 1
}

// Browsers and many other apps play sound from helper processes. macOS records which app is responsible for each
// process, and System Settings uses that for permissions, but the function to read it is not documented. If a later macOS
// removes it, helpers show up as separate apps.
@(private="file")
responsible_app :: proc(pid: u32) -> u32 {
	Lookup :: #type proc "c" (pid: c.int) -> c.int
	RTLD_DEFAULT := rawptr(~uintptr(1))
	@(static) lookup: Lookup
	@(static) looked_up: bool
	if !looked_up {
		lookup = cast(Lookup)dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid")
		looked_up = true
	}
	if lookup != nil {
		if app := lookup(c.int(pid)); app > 1 {
			return u32(app)
		}
	}
	return pid
}

// An app's name from the path of its executable: the outermost .app bundle, or else the file name.
app_name_from_path :: proc(path: string) -> string {
	rest := path
	name := path
	for part in strings.split_iterator(&rest, "/") {
		if strings.has_suffix(part, ".app") {
			return strings.trim_suffix(part, ".app")
		}
		name = part
	}
	return name == "systemsoundserverd" ? "System Sounds" : name
}

app_name :: proc(pid: u32) -> string {
	PATH_SIZE :: 4096
	path := make([]u8, PATH_SIZE, context.temp_allocator)
	length := proc_pidpath(c.int(pid), raw_data(path), PATH_SIZE)
	if length <= 0 {
		return fmt.tprintf("PID %d", pid)
	}
	return app_name_from_path(string(path[:length]))
}
