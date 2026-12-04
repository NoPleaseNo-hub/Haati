package code_studio

// =============================================================================
// PERSISTENT CUSTOM USER SNIPPETS (`user_snippets.odin`)
// =============================================================================
// Replaces the hardcoded 5-item Snippets list with a full persistent user
// snippet library (`<UserSettings>/odin_snippets.json`) that integrates into:
//   - The `Snippets v` dropdown in Scoped Popup Micro-IDE, Split Drawer & Full IDE
//   - "+ Save Custom Snippet..." inline creator (pre-filled from selection/line)
//   - Live autocomplete triggers (typing a snippet trigger offers the snippet!)

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:engine"
import im "haati:external/odin-imgui"

User_Odin_Snippet :: struct {
	name:       string,
	trigger:    string,
	body:       string,
	is_builtin: bool,
}

@(private = "file")
_User_Snippets_File :: struct {
	version:  int,
	snippets: []User_Odin_Snippet,
}

@(private = "file")
_User_Snippets_State :: struct {
	mu:              sync.Mutex,
	loaded:          bool,
	items:           [dynamic]User_Odin_Snippet,
	// Inline creator dialog state
	creator_open:    bool,
	name_buf:        [96]byte,
	trigger_buf:     [48]byte,
	body_buf:        [2048]byte,
}

@(private = "file")
_usnip: _User_Snippets_State

@(private = "file")
_user_snippets_file_path :: proc(allocator := context.temp_allocator) -> string {
	dir := engine.engine_settings_dir(context.temp_allocator)
	if dir == "" do return ""
	p, err := filepath.join({dir, "odin_snippets.json"}, allocator)
	if err != nil do return ""
	return p
}

@(private = "file")
_seed_default_user_snippets_locked :: proc() {
	defaults := [?]User_Odin_Snippet{
		{name = "pos_ref^ (Mutate Entity Position)", trigger = "posref",  body = "if p := hot.pos_ref(api, self); p != nil { p.y += dt }\n", is_builtin = true},
		{name = "bind_action (Input Delegate)",      trigger = "bindact", body = "hot.bind_action(api, self, \"Jump\", \"On_Jump\", .Pressed, 10, false)\n", is_builtin = true},
		{name = "damp_vec3 (Exponential Smooth)",    trigger = "damp3",   body = "hot.damp_vec3(cur, target, 10.0, dt)", is_builtin = true},
		{name = "sin wave (Oscillator)",             trigger = "sinw",    body = "math.sin(phase) * amp", is_builtin = true},
		{name = "set_timescale (Slow-Mo)",           trigger = "slowmo",  body = "hot.set_object_timescale(api, self, 0.25)\n", is_builtin = true},
		{name = "Pure Blueprint Node Proc",          trigger = "bp_pure", body = "@(pure)\nmy_math :: proc(x, y: f32) -> f32 {\n\treturn x + y\n}\n", is_builtin = true},
		{name = "State Struct Field Block",          trigger = "bp_state", body = "State :: struct {\n\thp: f32 `default:\"100\"`,\n\tspeed: f32 `default:\"6.0\"`,\n}\n", is_builtin = true},
	}
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	for d in defaults {
		append(&_usnip.items, User_Odin_Snippet{
			name       = strings.clone(d.name),
			trigger    = strings.clone(d.trigger),
			body       = strings.clone(d.body),
			is_builtin = d.is_builtin,
		})
	}
}

user_snippets_ensure_loaded :: proc() {
	sync.mutex_lock(&_usnip.mu)
	defer sync.mutex_unlock(&_usnip.mu)
	if _usnip.loaded do return
	_usnip.loaded = true
	_seed_default_user_snippets_locked()

	path := _user_snippets_file_path(context.temp_allocator)
	if path == "" || !os.exists(path) do return
	raw, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(raw) == 0 do return
	parsed: _User_Snippets_File
	if json.unmarshal(raw, &parsed, allocator = context.temp_allocator) != nil do return

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	for s in parsed.snippets {
		if strings.trim_space(s.name) == "" || strings.trim_space(s.body) == "" do continue
		updated := false
		for &ex in _usnip.items {
			if ex.name == s.name {
				delete(ex.trigger); delete(ex.body)
				ex.trigger    = strings.clone(s.trigger)
				ex.body       = strings.clone(s.body)
				ex.is_builtin = false
				updated = true
				break
			}
		}
		if !updated {
			append(&_usnip.items, User_Odin_Snippet{
				name       = strings.clone(s.name),
				trigger    = strings.clone(s.trigger),
				body       = strings.clone(s.body),
				is_builtin = false,
			})
		}
	}
}

@(private = "file")
_user_snippets_save_locked :: proc(custom_path: string = "") -> bool {
	path := custom_path != "" ? custom_path : _user_snippets_file_path(context.temp_allocator)
	if path == "" do return false
	{
		context.allocator = context.temp_allocator
		dir := filepath.dir(path)
		if dir != "" && dir != "." {
			_ = os.make_directory_all(dir)
		}
	}
	customs := make([dynamic]User_Odin_Snippet, 0, len(_usnip.items), context.temp_allocator)
	for it in _usnip.items {
		if !it.is_builtin {
			append(&customs, it)
		}
	}
	payload := _User_Snippets_File{version = 1, snippets = customs[:]}
	data, merr := json.marshal(payload, {pretty = true, use_spaces = true, spaces = 2}, context.temp_allocator)
	if merr != nil do return false
	return os.write_entire_file(path, data) == nil
}

// Adds or updates a custom user snippet and persists it to disk (`odin_snippets.json` or `override_path`).
user_snippets_upsert :: proc(name, trigger, body: string, persist := true, override_path := "") -> bool {
	nm := strings.trim_space(name)
	bd := body
	if nm == "" || strings.trim_space(bd) == "" do return false
	tr := strings.trim_space(trigger)
	if tr == "" do tr = sanitize_odin_ident(nm, context.temp_allocator)

	user_snippets_ensure_loaded()
	sync.mutex_lock(&_usnip.mu)
	defer sync.mutex_unlock(&_usnip.mu)

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	updated := false
	for &ex in _usnip.items {
		if ex.name == nm {
			delete(ex.trigger); delete(ex.body)
			ex.trigger    = strings.clone(tr)
			ex.body       = strings.clone(bd)
			ex.is_builtin = false
			updated = true
			break
		}
	}
	if !updated {
		append(&_usnip.items, User_Odin_Snippet{
			name       = strings.clone(nm),
			trigger    = strings.clone(tr),
			body       = strings.clone(bd),
			is_builtin = false,
		})
	}
	if persist {
		return _user_snippets_save_locked(override_path)
	}
	return true
}

user_snippets_delete :: proc(name: string, persist := true, override_path := "") -> bool {
	user_snippets_ensure_loaded()
	sync.mutex_lock(&_usnip.mu)
	defer sync.mutex_unlock(&_usnip.mu)

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	for i := len(_usnip.items) - 1; i >= 0; i -= 1 {
		if _usnip.items[i].name == name && !_usnip.items[i].is_builtin {
			delete(_usnip.items[i].name)
			delete(_usnip.items[i].trigger)
			delete(_usnip.items[i].body)
			ordered_remove(&_usnip.items, i)
			if persist do _ = _user_snippets_save_locked(override_path)
			return true
		}
	}
	return false
}

// Loads custom snippets from a specific JSON path (for tests / custom profiles).
user_snippets_load_from_path :: proc(path: string) -> bool {
	if path == "" || !os.exists(path) do return false
	raw, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(raw) == 0 do return false
	parsed: _User_Snippets_File
	if json.unmarshal(raw, &parsed, allocator = context.temp_allocator) != nil do return false
	for s in parsed.snippets {
		_ = user_snippets_upsert(s.name, s.trigger, s.body, persist = false)
	}
	return true
}

// Thread-safe snapshot of all built-in + user custom snippets (used by menus & autocomplete).
user_snippets_snapshot :: proc(allocator := context.temp_allocator) -> []User_Odin_Snippet {
	user_snippets_ensure_loaded()
	sync.mutex_lock(&_usnip.mu)
	defer sync.mutex_unlock(&_usnip.mu)
	out := make([dynamic]User_Odin_Snippet, 0, len(_usnip.items), allocator)
	for it in _usnip.items {
		append(&out, User_Odin_Snippet{
			name       = strings.clone(it.name, allocator),
			trigger    = strings.clone(it.trigger, allocator),
			body       = strings.clone(it.body, allocator),
			is_builtin = it.is_builtin,
		})
	}
	return out[:]
}

user_snippets_shutdown :: proc() {
	sync.mutex_lock(&_usnip.mu)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	for &it in _usnip.items {
		delete(it.name)
		delete(it.trigger)
		delete(it.body)
	}
	delete(_usnip.items)
	_usnip.items = nil
	_usnip.loaded = false
	_usnip.creator_open = false
	context.allocator = prev_a
	sync.mutex_unlock(&_usnip.mu)
}

// Opens the inline Custom Snippet Creator pre-filled with `seed_code`.
open_custom_snippet_creator :: proc(seed_name: string, seed_code: string) {
	_usnip.creator_open = true
	_usnip.name_buf[0] = 0
	_usnip.trigger_buf[0] = 0
	_usnip.body_buf[0] = 0
	if seed_name != "" {
		n := min(len(seed_name), len(_usnip.name_buf) - 1)
		copy(_usnip.name_buf[:n], seed_name[:n])
		_usnip.name_buf[n] = 0
		tr := sanitize_odin_ident(seed_name, context.temp_allocator)
		tn := min(len(tr), len(_usnip.trigger_buf) - 1)
		copy(_usnip.trigger_buf[:tn], tr[:tn])
		_usnip.trigger_buf[tn] = 0
	}
	if seed_code != "" {
		bn := min(len(seed_code), len(_usnip.body_buf) - 1)
		copy(_usnip.body_buf[:bn], seed_code[:bn])
		_usnip.body_buf[bn] = 0
	}
}

// Draws the reusable Custom Snippet Creator modal window when open.
draw_custom_snippet_creator_modal :: proc() {
	if !_usnip.creator_open do return
	p := thm.palette()
	im.SetNextWindowSize({520, 360}, .Appearing)
	open := _usnip.creator_open
	if im.Begin(fmt.ctprintf("%s Create / Save Custom Odin Snippet###mh_custom_snippet_creator", icons.ICON_MD_CODE), &open, {.NoCollapse}) {
		im.TextColored(p.accent, "Save Custom Odin Text / Template (available in Snippets menu & Autocomplete)")
		im.Separator()
		im.SetNextItemWidth(260)
		im.InputTextWithHint("Snippet Name##csnip_nm", "e.g. Raycast Down Check", cstring(&_usnip.name_buf[0]), len(_usnip.name_buf))
		im.SetNextItemWidth(180)
		im.InputTextWithHint("Autocomplete Trigger##csnip_tr", "e.g. raydown", cstring(&_usnip.trigger_buf[0]), len(_usnip.trigger_buf))
		im.TextDisabled("Odin Code Body:")
		im.InputTextMultiline("##csnip_body", cstring(&_usnip.body_buf[0]), len(_usnip.body_buf), {-1, max(im.GetContentRegionAvail().y - 36.0, 120.0)})

		nm := strings.trim_space(string(cstring(&_usnip.name_buf[0])))
		tr := strings.trim_space(string(cstring(&_usnip.trigger_buf[0])))
		bd := string(cstring(&_usnip.body_buf[0]))
		can_save := nm != "" && strings.trim_space(bd) != ""
		if !can_save do im.BeginDisabled()
		im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_success, 0.30))
		if im.Button(fmt.ctprintf("%s Save Snippet", icons.ICON_MD_SAVE)) {
			if user_snippets_upsert(nm, tr, bd, persist = true) {
				open = false
			}
		}
		im.PopStyleColor()
		if !can_save do im.EndDisabled()
		im.SameLine()
		if im.Button("Cancel##csnip_cancel") {
			open = false
		}
	}
	im.End()
	_usnip.creator_open = open
}
