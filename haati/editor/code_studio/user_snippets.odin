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
import "core:slice"
import "core:strconv"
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
		{name = "struct (Type Template)",             trigger = "struct",   body = "struct {\n    ${1:field}: ${2:f32},\n}$0", is_builtin = true},
		{name = "enum (Enum Template)",               trigger = "enum",     body = "enum {\n    ${1:None},\n}$0", is_builtin = true},
		{name = "union (Union Template)",             trigger = "union",    body = "union {\n    ${1:int},\n}$0", is_builtin = true},
		{name = "proc (Procedure Template)",          trigger = "proc",     body = "proc(${1:st: ^State}) {\n    $0\n}", is_builtin = true},
		{name = "switch (Switch Block Template)",     trigger = "switch",   body = "switch ${1:expr} {\ncase ${2:val}:\n    $0\n}", is_builtin = true},
		{name = "for (Loop Template)",                trigger = "for",      body = "for ${1:i} in ${2:0 ..< len(items)} {\n    $0\n}", is_builtin = true},
		{name = "defer (Scope Cleanup)",              trigger = "defer",    body = "defer ${1:delete(items)}$0", is_builtin = true},
		{name = "pos_ref^ (Mutate Entity Position)", trigger = "posref",  body = "if p := hot.pos_ref(api, self); p != nil { p.y += dt }\n", is_builtin = true},
		{name = "bind_action (Input Delegate)",      trigger = "bindact", body = "hot.bind_action(api, self, \"Jump\", \"On_Jump\", .Pressed, 10, false)\n", is_builtin = true},
		{name = "damp_vec3 (Exponential Smooth)",    trigger = "damp3",   body = "hot.damp_vec3(cur, target, 10.0, dt)", is_builtin = true},
		{name = "sin wave (Oscillator)",             trigger = "sinw",    body = "math.sin(phase) * amp", is_builtin = true},
		{name = "set_timescale (Slow-Mo)",           trigger = "slowmo",  body = "hot.set_object_timescale(api, self, 0.25)\n", is_builtin = true},
		{name = "Pure Blueprint Node Proc",          trigger = "bp_pure", body = "@(pure)\n${1:my_math} :: proc(${2:x, y: f32}) -> ${3:f32} {\n    return ${0:x + y}\n}\n", is_builtin = true},
		{name = "State Struct Field Block",          trigger = "bp_state", body = "State :: struct {\n    ${1:hp}: ${2:f32} `default:\"100\"`,\n}\n$0", is_builtin = true},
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

// Expands Odin template tabstops (`${1:placeholder}`, `$1`, `$0`) while preserving indentation on newlines,
// returning the expanded text, up to 8 `[2]int` byte spans ordered `1..N` then `0`, and tabstop count.
expand_snippet_tabstops :: proc(
	raw:       string,
	lead_ws:   string,
	base_off:  int,
	allocator := context.temp_allocator,
) -> (
	expanded: string,
	spans:    [8][2]int,
	count:    int,
) {
	if !strings.contains_rune(raw, '$') && (lead_ws == "" || !strings.contains_rune(raw, '\n')) {
		return strings.clone(raw, allocator), {}, 0
	}
	_Raw_TS :: struct {
		num:   int,
		start: int,
		end:   int,
	}
	raw_ts := make([dynamic]_Raw_TS, 0, 8, context.temp_allocator)
	sb := strings.builder_make(0, len(raw) + 32, allocator)
	i := 0
	for i < len(raw) {
		ch := raw[i]
		if ch == '\n' {
			strings.write_byte(&sb, '\n')
			if lead_ws != "" && i + 1 < len(raw) && raw[i + 1] != '\n' {
				strings.write_string(&sb, lead_ws)
			}
			i += 1
			continue
		}
		if ch == '$' && i + 1 < len(raw) {
			nxt := raw[i + 1]
			if nxt == '{' {
				if close_b := strings.index_byte(raw[i + 2:], '}'); close_b >= 0 {
					inner := raw[i + 2 : i + 2 + close_b]
					colon := strings.index_byte(inner, ':')
					num_str := colon >= 0 ? inner[:colon] : inner
					def_txt := colon >= 0 ? inner[colon + 1:] : ""
					if tnum, ok_n := strconv.parse_int(num_str); ok_n {
						s_off := base_off + strings.builder_len(sb)
						for di in 0 ..< len(def_txt) {
							dch := def_txt[di]
							strings.write_byte(&sb, dch)
							if dch == '\n' && lead_ws != "" {
								strings.write_string(&sb, lead_ws)
							}
						}
						e_off := base_off + strings.builder_len(sb)
						if len(raw_ts) < 8 {
							append(&raw_ts, _Raw_TS{num = tnum == 0 ? 9999 : tnum, start = s_off, end = e_off})
						}
						i = i + 2 + close_b + 1
						continue
					}
				}
			} else if nxt >= '0' && nxt <= '9' {
				tnum := int(nxt - '0')
				s_off := base_off + strings.builder_len(sb)
				if len(raw_ts) < 8 {
					append(&raw_ts, _Raw_TS{num = tnum == 0 ? 9999 : tnum, start = s_off, end = s_off})
				}
				i += 2
				continue
			}
		}
		strings.write_byte(&sb, ch)
		i += 1
	}

	slice.sort_by(raw_ts[:], proc(a, b: _Raw_TS) -> bool {
		if a.num != b.num do return a.num < b.num
		return a.start < b.start
	})
	count = min(len(raw_ts), 8)
	for ti in 0 ..< count {
		spans[ti] = {raw_ts[ti].start, raw_ts[ti].end}
	}
	return strings.to_string(sb), spans, count
}

// Inserts `import "..."` / `import alias "..."` directly after the last existing import (or `package` header)
// if that package path is not already present in `src`. Returns `(updated, byte_delta, inserted)`.
insert_odin_import_at_top :: proc(src, imp_spec_or_line: string, allocator := context.temp_allocator) -> (updated: string, delta: int, inserted: bool) {
	tr := strings.trim_space(imp_spec_or_line)
	if tr == "" do return src, 0, false
	imp_line := tr
	if !strings.has_prefix(tr, "import ") && !strings.has_prefix(tr, "import\t") && !strings.has_prefix(tr, "@(") {
		if strings.index_byte(tr, '"') < 0 && !strings.contains_any(tr, " \t") {
			imp_line = fmt.tprintf("import \"%s\"", tr)
		} else {
			imp_line = fmt.tprintf("import %s", tr)
		}
	}

	q1 := strings.index_byte(imp_line, '"')
	q2 := strings.last_index_byte(imp_line, '"')
	if q1 >= 0 && q2 > q1 {
		pkg_quoted := imp_line[q1 : q2 + 1]
		if strings.contains(src, pkg_quoted) {
			return src, 0, false
		}
	}

	ins_at := 0
	after_pkg := -1
	last_imp_end := -1
	pos := 0
	for pos < len(src) {
		nl := strings.index_byte(src[pos:], '\n')
		end := nl >= 0 ? pos + nl + 1 : len(src)
		ln := strings.trim_space(strings.trim_suffix(strings.trim_suffix(src[pos:end], "\n"), "\r"))
		work := ln
		for strings.has_prefix(work, "@(") {
			rp := strings.index_byte(work, ')')
			if rp < 0 do break
			work = strings.trim_left_space(work[rp + 1:])
		}
		if strings.has_prefix(work, "package ") && after_pkg < 0 {
			after_pkg = end
		} else if strings.has_prefix(work, "import ") || strings.has_prefix(work, "import\t") {
			last_imp_end = end
		} else if last_imp_end >= 0 && ln != "" && !strings.has_prefix(ln, "//") {
			break
		}
		pos = end
	}

	ins_str := ""
	if last_imp_end >= 0 {
		ins_at = last_imp_end
		ins_str = fmt.tprintf("%s\n", imp_line)
	} else if after_pkg >= 0 {
		ins_at = after_pkg
		ins_str = fmt.tprintf("\n%s\n", imp_line)
	} else {
		ins_at = 0
		ins_str = fmt.tprintf("%s\n", imp_line)
	}
	res := strings.concatenate({src[:ins_at], ins_str, src[ins_at:]}, allocator)
	return res, len(ins_str), true
}
