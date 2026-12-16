package save

// =============================================================================
// BINARY SAVE-GAME SLOT API (`import "haati:engine/save"`)
// =============================================================================
// Slim L0 gameplay facade wrapping Haati's zero-JSON `HSVG0001` FNV-1a64
// atomic binary Save_Game archive (`haati/engine/savegame.odin`).

import hot "haati:engine/hot_api"

begin_slot_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, slot_name: cstring) -> bool {
	if api == nil || api.save_begin_slot == nil do return false
	return api.save_begin_slot(slot_name)
}
begin_slot_ctx :: proc(slot_name: string) -> bool {
	api := hot.current_api()
	buf: [128]byte
	return begin_slot_api(api, hot.to_cstr_temp(slot_name, buf[:], api))
}
// Opens or initializes a named binary save slot (`"slot1"`, `"autosave"`) into active RAM state.
begin_slot :: proc{begin_slot_api, begin_slot_ctx}

commit_slot_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, slot_name: cstring) -> bool {
	if api == nil || api.save_commit_slot == nil do return false
	return api.save_commit_slot(slot_name)
}
commit_slot_ctx :: proc(slot_name: string) -> bool {
	api := hot.current_api()
	buf: [128]byte
	return commit_slot_api(api, hot.to_cstr_temp(slot_name, buf[:], api))
}
// Atomically writes the active binary save slot (`HSVG0001`, FNV-1a64 verified) to disk.
commit_slot :: proc{commit_slot_api, commit_slot_ctx}

has_slot_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, slot_name: cstring) -> bool {
	if api == nil || api.save_has_slot == nil do return false
	return api.save_has_slot(slot_name)
}
has_slot_ctx :: proc(slot_name: string) -> bool {
	api := hot.current_api()
	buf: [128]byte
	return has_slot_api(api, hot.to_cstr_temp(slot_name, buf[:], api))
}
// Returns `true` if a saved binary file exists on disk for `slot_name`.
has_slot :: proc{has_slot_api, has_slot_ctx}

delete_slot_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, slot_name: cstring) -> bool {
	if api == nil || api.save_delete_slot == nil do return false
	return api.save_delete_slot(slot_name)
}
delete_slot_ctx :: proc(slot_name: string) -> bool {
	api := hot.current_api()
	buf: [128]byte
	return delete_slot_api(api, hot.to_cstr_temp(slot_name, buf[:], api))
}
// Deletes the saved file for `slot_name` from disk.
delete_slot :: proc{delete_slot_api, delete_slot_ctx}

has_key_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, key: cstring) -> bool {
	if api == nil || api.save_has_key == nil do return false
	return api.save_has_key(key)
}
has_key_ctx :: proc(key: string) -> bool {
	api := hot.current_api()
	buf: [128]byte
	return has_key_api(api, hot.to_cstr_temp(key, buf[:], api))
}
// Returns `true` if `key` is present in the currently open save slot.
has_key :: proc{has_key_api, has_key_ctx}

set_int_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, key: cstring, val: i64) {
	if api != nil && api.save_set_int != nil do api.save_set_int(key, val)
}
set_int_ctx :: proc(key: string, val: i64) {
	api := hot.current_api()
	buf: [128]byte
	set_int_api(api, hot.to_cstr_temp(key, buf[:], api), val)
}
// Stores a 64-bit integer value under `key` in the active save slot.
set_int :: proc{set_int_api, set_int_ctx}

get_int_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, key: cstring, fallback: i64 = 0) -> i64 {
	if api == nil || api.save_get_int == nil do return fallback
	return api.save_get_int(key, fallback)
}
get_int_ctx :: proc(key: string, fallback: i64 = 0) -> i64 {
	api := hot.current_api()
	buf: [128]byte
	return get_int_api(api, hot.to_cstr_temp(key, buf[:], api), fallback)
}
// Reads a 64-bit integer under `key` from the active save slot (or `fallback` if missing).
get_int :: proc{get_int_api, get_int_ctx}

set_f32_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, key: cstring, val: f32) {
	if api != nil && api.save_set_f32 != nil do api.save_set_f32(key, val)
}
set_f32_ctx :: proc(key: string, val: f32) {
	api := hot.current_api()
	buf: [128]byte
	set_f32_api(api, hot.to_cstr_temp(key, buf[:], api), val)
}
// Stores a 32-bit float value under `key` in the active save slot.
set_f32 :: proc{set_f32_api, set_f32_ctx}

get_f32_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, key: cstring, fallback: f32 = 0) -> f32 {
	if api == nil || api.save_get_f32 == nil do return fallback
	return api.save_get_f32(key, fallback)
}
get_f32_ctx :: proc(key: string, fallback: f32 = 0) -> f32 {
	api := hot.current_api()
	buf: [128]byte
	return get_f32_api(api, hot.to_cstr_temp(key, buf[:], api), fallback)
}
// Reads a 32-bit float under `key` from the active save slot (or `fallback` if missing).
get_f32 :: proc{get_f32_api, get_f32_ctx}

set_bool_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, key: cstring, val: bool) {
	if api != nil && api.save_set_bool != nil do api.save_set_bool(key, val)
}
set_bool_ctx :: proc(key: string, val: bool) {
	api := hot.current_api()
	buf: [128]byte
	set_bool_api(api, hot.to_cstr_temp(key, buf[:], api), val)
}
// Stores a boolean flag under `key` in the active save slot.
set_bool :: proc{set_bool_api, set_bool_ctx}

get_bool_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, key: cstring, fallback: bool = false) -> bool {
	if api == nil || api.save_get_bool == nil do return fallback
	return api.save_get_bool(key, fallback)
}
get_bool_ctx :: proc(key: string, fallback: bool = false) -> bool {
	api := hot.current_api()
	buf: [128]byte
	return get_bool_api(api, hot.to_cstr_temp(key, buf[:], api), fallback)
}
// Reads a boolean flag under `key` from the active save slot (or `fallback` if missing).
get_bool :: proc{get_bool_api, get_bool_ctx}

set_vec3_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, key: cstring, val: [3]f32) {
	if api != nil && api.save_set_vec3 != nil do api.save_set_vec3(key, val)
}
set_vec3_ctx :: proc(key: string, val: [3]f32) {
	api := hot.current_api()
	buf: [128]byte
	set_vec3_api(api, hot.to_cstr_temp(key, buf[:], api), val)
}
// Stores a `[3]f32` vector (e.g. checkpoint position) under `key` in the active save slot.
set_vec3 :: proc{set_vec3_api, set_vec3_ctx}

get_vec3_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, key: cstring, fallback: [3]f32 = {}) -> [3]f32 {
	if api == nil || api.save_get_vec3 == nil do return fallback
	return api.save_get_vec3(key, fallback)
}
get_vec3_ctx :: proc(key: string, fallback: [3]f32 = {}) -> [3]f32 {
	api := hot.current_api()
	buf: [128]byte
	return get_vec3_api(api, hot.to_cstr_temp(key, buf[:], api), fallback)
}
// Reads a `[3]f32` vector under `key` from the active save slot (or `fallback` if missing).
get_vec3 :: proc{get_vec3_api, get_vec3_ctx}

set_string_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, key: cstring, val: cstring) {
	if api != nil && api.save_set_string != nil do api.save_set_string(key, val)
}
set_string_ctx :: proc(key: string, val: string) {
	api := hot.current_api()
	kbuf: [128]byte
	vbuf: [256]byte
	set_string_api(api, hot.to_cstr_temp(key, kbuf[:], api), hot.to_cstr_temp(val, vbuf[:], api))
}
// Stores a string value under `key` in the active save slot.
set_string :: proc{set_string_api, set_string_ctx}

get_string_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, key: cstring, buf: []u8, fallback: cstring = "") -> string {
	if api == nil || api.save_get_string == nil || len(buf) == 0 do return ""
	n := int(api.save_get_string(key, raw_data(buf), i32(len(buf)), fallback))
	if n <= 0 do return ""
	return string(buf[:min(n, len(buf))])
}
get_string_ctx :: proc(key: string, buf: []u8, fallback: string = "") -> string {
	api := hot.current_api()
	kbuf: [128]byte
	fbuf: [128]byte
	return get_string_api(api, hot.to_cstr_temp(key, kbuf[:], api), buf, hot.to_cstr_temp(fallback, fbuf[:], api))
}
// Reads a string under `key` into caller-owned `buf` from the active save slot.
get_string :: proc{get_string_api, get_string_ctx}
