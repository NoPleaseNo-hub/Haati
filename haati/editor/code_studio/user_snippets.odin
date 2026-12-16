package code_studio

// =============================================================================
// PERSISTENT CUSTOM USER SNIPPETS (`user_snippets.odin`)
// =============================================================================
// Replaces the hardcoded 5-item Snippets list with a full persistent user
// snippet library (`<UserSettings>/odin_snippets.htsnp`, binary `HTSNP001` — zero JSON!) that integrates into:
//   - The `Snippets v` dropdown in Scoped Popup Micro-IDE, Split Drawer & Full IDE
//   - "+ Save Custom Snippet..." inline creator (pre-filled from selection/line)
//   - Live autocomplete triggers (typing a snippet trigger offers the snippet!)

import "base:runtime"
import "core:encoding/endian"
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

_HTSNP_MAGIC :: "HTSNP001"
_HTSNP_VER   :: u32(1)

@(private = "file")
_htsnp_write_u32 :: proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	endian.put_u32(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private = "file")
_htsnp_write_str :: proc(buf: ^[dynamic]u8, s: string) {
	_htsnp_write_u32(buf, u32(len(s)))
	if len(s) > 0 do append(buf, ..transmute([]u8)s)
}

@(private = "file")
_htsnp_read_u32 :: proc(data: []u8, off: ^int) -> (u32, bool) {
	if off^ + 4 > len(data) do return 0, false
	v, ok := endian.get_u32(data[off^ : off^ + 4], .Little)
	if !ok do return 0, false
	off^ += 4
	return v, true
}

@(private = "file")
_htsnp_read_str :: proc(data: []u8, off: ^int) -> (string, bool) {
	n, ok := _htsnp_read_u32(data, off)
	if !ok || off^ + int(n) > len(data) do return "", false
	s := string(data[off^ : off^ + int(n)])
	off^ += int(n)
	return s, true
}

@(private = "file")
_htsnp_decode :: proc(raw: []u8, allocator := context.temp_allocator) -> ([]User_Odin_Snippet, bool) {
	if len(raw) < len(_HTSNP_MAGIC) + 8 do return nil, false
	if string(raw[:len(_HTSNP_MAGIC)]) != _HTSNP_MAGIC do return nil, false
	off := len(_HTSNP_MAGIC)
	ver, ok_v := _htsnp_read_u32(raw, &off)
	cnt, ok_c := _htsnp_read_u32(raw, &off)
	if !ok_v || !ok_c || ver != _HTSNP_VER || cnt > 4096 do return nil, false
	out := make([dynamic]User_Odin_Snippet, 0, int(cnt), allocator)
	for _ in 0 ..< cnt {
		nm, ok1 := _htsnp_read_str(raw, &off)
		tr, ok2 := _htsnp_read_str(raw, &off)
		bd, ok3 := _htsnp_read_str(raw, &off)
		if !ok1 || !ok2 || !ok3 do return nil, false
		append(&out, User_Odin_Snippet{name = nm, trigger = tr, body = bd, is_builtin = false})
	}
	return out[:], true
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
	p, err := filepath.join({dir, "odin_snippets.htsnp"}, allocator)
	if err != nil do return ""
	return p
}

@(private = "file")
_seed_default_user_snippets_locked :: proc() {
	defaults := [?]User_Odin_Snippet{
		{name = "struct (Type Template)",             trigger = "struct",   body = "struct {\n\t${1:field}: ${2:f32},\n}$0", is_builtin = true},
		{name = "enum (Enum Template)",               trigger = "enum",     body = "enum {\n\t${1:None},\n}$0", is_builtin = true},
		{name = "union (Union Template)",             trigger = "union",    body = "union {\n\t${1:int},\n}$0", is_builtin = true},
		{name = "proc (Procedure Template)",          trigger = "proc",     body = "proc(${1:st: ^State}) {\n\t$0\n}", is_builtin = true},
		{name = "switch (Switch Block Template)",     trigger = "switch",   body = "switch ${1:expr} {\ncase ${2:val}:\n\t$0\n}", is_builtin = true},
		{name = "for (Loop Template)",                trigger = "for",      body = "for ${1:i} in ${2:0 ..< len(items)} {\n\t$0\n}", is_builtin = true},
		{name = "defer (Scope Cleanup)",              trigger = "defer",    body = "defer ${1:delete(items)}$0", is_builtin = true},
		{name = "pos_ref^ (Mutate Entity Position)", trigger = "posref",  body = "if p := hot.pos_ref(self); p != nil { p.y += dt }\n", is_builtin = true},
		{name = "bind_input (Input Delegate)",       trigger = "bindinp", body = "hot.bind_input(self, \"${1:Jump}\", \"${2:on_jump}\", .Pressed)\n", is_builtin = true},
		{name = "damp_vec3 (Exponential Smooth)",    trigger = "damp3",   body = "hot.damp_vec3(cur, target, 10.0, dt)", is_builtin = true},
		{name = "sin wave (Oscillator)",             trigger = "sinw",    body = "math.sin(phase) * amp", is_builtin = true},
		{name = "set_timescale (Slow-Mo)",           trigger = "slowmo",  body = "hot.set_object_timescale(self, ${1:0.25})\n", is_builtin = true},
		{name = "Pure Blueprint Node Proc",          trigger = "bp_pure", body = "@(pure)\n${1:my_math} :: proc(${2:x, y: f32}) -> ${3:f32} {\n\treturn ${0:x + y}\n}\n", is_builtin = true},
		{name = "@(bp_node) Custom Blueprint Node",  trigger = "bp_node", body = "@(bp_node={title=\"${1:Custom_Node}\", namespace=\"${2:Custom}\"})\n${3:custom_bp_node} :: proc(${4:value: f32 = 1.0}) -> ${5:f32} {\n\treturn ${0:value}\n}\n", is_builtin = true},
		{name = "State Struct Field Block",          trigger = "bp_state", body = "State :: struct {\n\t${1:hp}: ${2:f32} `default:\"100\"`,\n}\n$0", is_builtin = true},
		{name = "async_for (IronLane Parallel Loop)", trigger = "async_for", body = "hot.async_for(i32(len(${1:items})), ${2:64}, raw_data(${1:items}), proc \"c\" (start_idx, end_idx: i32, ud: rawptr) {\n\tarr := cast([^]${3:f32})ud\n\tfor i in start_idx ..< end_idx {\n\t\tarr[i] = ${0:arr[i]}\n\t}\n})\n", is_builtin = true},
		{name = "async_dispatch (Background Job + Event)", trigger = "async_dispatch", body = "hot.async_dispatch(self, ${1:&st.job_ctx}, proc \"c\" (ud: rawptr) {\n\tctx := cast(^${2:Job_Ctx})ud\n\t$0\n}, \"${3:Async.Done}\")\n", is_builtin = true},
		{name = "async_read (Non-Blocking Raw File Read)", trigger = "async_read", body = "if st.${1:read_h} == 0 {\n\tst.${1:read_h} = hot.async_read_file(\"${2:assets/data.bin}\")\n} else if bytes, done, ok := hot.async_poll_read(st.${1:read_h}); done {\n\tdefer { hot.async_free_read(st.${1:read_h}); st.${1:read_h} = 0 }\n\tif ok && len(bytes) > 0 {\n\t\t$0\n\t}\n}\n", is_builtin = true},
		{name = "csg_impact (Material-Aware CSG/fmesh Impact)", trigger = "csg_impact", body = "_ = csg.mesh_stamp_impact(${1:hit.entity}, ${2:hit.position}, ${3:hit.normal}, ${4:14.0}, ${5:0.75}, ${6:160})\n$0", is_builtin = true},
		{name = "bit_field (Packed Integer Bit Field)", trigger = "bit_field", body = "${1:My_Bits} :: bit_field ${2:u8} {\n\t${3:flag_a}: bool | 1,\n\t${4:mode}:   u8   | 3,\n\t$0\n}\n", is_builtin = true},
		{name = "bit_set (Enum Bit-Set Flags)", trigger = "bit_set", body = "${1:My_Flag} :: enum u8 {\n\t${2:Active},\n\t${3:Dirty},\n}\n${1:My_Flag}s :: bit_set[${1:My_Flag}; u8]\n$0", is_builtin = true},
	}
	alloc := runtime.default_allocator()
	if _usnip.items == nil {
		_usnip.items = make([dynamic]User_Odin_Snippet, 0, len(defaults) + 8, alloc)
	}
	for d in defaults {
		append(&_usnip.items, User_Odin_Snippet{
			name       = strings.clone(d.name, alloc),
			trigger    = strings.clone(d.trigger, alloc),
			body       = strings.clone(d.body, alloc),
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
	decoded, ok_dec := _htsnp_decode(raw, context.temp_allocator)
	if !ok_dec do return

	alloc := runtime.default_allocator()
	for s in decoded {
		if strings.trim_space(s.name) == "" || strings.trim_space(s.body) == "" do continue
		updated := false
		for &ex in _usnip.items {
			if ex.name == s.name {
				delete(ex.trigger, alloc); delete(ex.body, alloc)
				ex.trigger    = strings.clone(s.trigger, alloc)
				ex.body       = strings.clone(s.body, alloc)
				ex.is_builtin = false
				updated = true
				break
			}
		}
		if !updated {
			append(&_usnip.items, User_Odin_Snippet{
				name       = strings.clone(s.name, alloc),
				trigger    = strings.clone(s.trigger, alloc),
				body       = strings.clone(s.body, alloc),
				is_builtin = false,
			})
		}
	}
}

@(private = "file")
_user_snippets_save_locked :: proc(custom_path: string = "") -> bool {
	path := custom_path != "" ? custom_path : _user_snippets_file_path(context.temp_allocator)
	if path == "" do return false
	if dir := filepath.dir(path); dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}
	customs := make([dynamic]User_Odin_Snippet, 0, len(_usnip.items), context.temp_allocator)
	for it in _usnip.items {
		if !it.is_builtin {
			append(&customs, it)
		}
	}
	buf := make([dynamic]u8, 0, 256 + len(customs) * 96, context.temp_allocator)
	append(&buf, ..transmute([]u8)string(_HTSNP_MAGIC))
	_htsnp_write_u32(&buf, _HTSNP_VER)
	_htsnp_write_u32(&buf, u32(len(customs)))
	for s in customs {
		_htsnp_write_str(&buf, s.name)
		_htsnp_write_str(&buf, s.trigger)
		_htsnp_write_str(&buf, s.body)
	}
	return engine.os_write_file_atomic(path, buf[:])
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

	alloc := runtime.default_allocator()
	updated := false
	for &ex in _usnip.items {
		if ex.name == nm {
			delete(ex.trigger, alloc); delete(ex.body, alloc)
			ex.trigger    = strings.clone(tr, alloc)
			ex.body       = strings.clone(bd, alloc)
			ex.is_builtin = false
			updated = true
			break
		}
	}
	if !updated {
		append(&_usnip.items, User_Odin_Snippet{
			name       = strings.clone(nm, alloc),
			trigger    = strings.clone(tr, alloc),
			body       = strings.clone(bd, alloc),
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

	alloc := runtime.default_allocator()
	for i := len(_usnip.items) - 1; i >= 0; i -= 1 {
		if _usnip.items[i].name == name && !_usnip.items[i].is_builtin {
			delete(_usnip.items[i].name, alloc)
			delete(_usnip.items[i].trigger, alloc)
			delete(_usnip.items[i].body, alloc)
			ordered_remove(&_usnip.items, i)
			if persist do _ = _user_snippets_save_locked(override_path)
			return true
		}
	}
	return false
}

// Loads custom snippets from a specific binary `HTSNP001` path (for tests / custom profiles).
user_snippets_load_from_path :: proc(path: string) -> bool {
	if path == "" || !os.exists(path) do return false
	raw, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(raw) == 0 do return false
	decoded, ok_dec := _htsnp_decode(raw, context.temp_allocator)
	if !ok_dec do return false
	for s in decoded {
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
	alloc := runtime.default_allocator()
	for &it in _usnip.items {
		delete(it.name, alloc)
		delete(it.trigger, alloc)
		delete(it.body, alloc)
	}
	delete(_usnip.items)
	_usnip.items = nil
	_usnip.loaded = false
	_usnip.creator_open = false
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
		pkg_inner := imp_line[q1 + 1 : q2]
		if _, already := resolve_existing_import_alias(src, pkg_inner, "", context.temp_allocator); already {
			return src, 0, false
		}
	}

	ins_at := 0
	after_pkg := -1
	last_imp_end := -1
	in_block_comment := 0
	in_raw_string    := false
	clean_buf: [512]u8
	pos := 0
	for pos < len(src) {
		nl := strings.index_byte(src[pos:], '\n')
		end := nl >= 0 ? pos + nl + 1 : len(src)
		raw := strings.trim_suffix(strings.trim_suffix(src[pos:end], "\n"), "\r")
		ln := strings.trim_space(_strip_odin_line_comments_and_raw_strings(raw, &in_block_comment, &in_raw_string, clean_buf[:]))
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
		} else if last_imp_end >= 0 && ln != "" {
			break
		}
		pos = end
	}

	eol := strings.contains(src, "\r\n") ? "\r\n" : "\n"
	ins_str := ""
	if last_imp_end >= 0 {
		ins_at = last_imp_end
		need_lead_nl := ins_at > 0 && src[ins_at - 1] != '\n'
		ins_str = need_lead_nl ? fmt.tprintf("%s%s%s", eol, imp_line, eol) : fmt.tprintf("%s%s", imp_line, eol)
	} else if after_pkg >= 0 {
		ins_at = after_pkg
		need_lead_nl := ins_at > 0 && src[ins_at - 1] != '\n'
		ins_str = need_lead_nl ? fmt.tprintf("%s%s%s%s", eol, eol, imp_line, eol) : fmt.tprintf("%s%s%s", eol, imp_line, eol)
	} else {
		ins_at = 0
		ins_str = fmt.tprintf("%s%s", imp_line, eol)
	}
	res := strings.concatenate({src[:ins_at], ins_str, src[ins_at:]}, allocator)
	return res, len(ins_str), true
}
