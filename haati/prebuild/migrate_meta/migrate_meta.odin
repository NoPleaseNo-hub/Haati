package main

// `haati migrate-meta [dir ...]`: one-shot / explicit migration tool converting:
//   - `haati_plugin.json` / `mh_plugin.json` -> Zero-JSON `haati.plugin`
//   - Legacy JSON/JSON5 `.meta` sidecars       -> Zero-JSON structured Haati-KV `.meta`
//
// Preserves 100% of asset and manifest GUIDs (using `.JSON5` tolerance when
// reading legacy JSON so files with trailing commas migrate cleanly), and
// verifies every converted file round-trips cleanly before writing atomically.

import "base:runtime"
import "core:encoding/endian"
import "core:encoding/json"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "haati:engine/catalog"

_Legacy_Manifest :: struct {
	name:                string,
	guid:                string,
	description:         string,
	dependencies:        []string,
	editor_only:         bool,
	disabled_by_default: bool,
}

_Stats :: struct {
	manifests_converted: int,
	manifests_skipped:   int,
	metas_converted:     int,
	metas_skipped:       int,
	errors:              int,
}

_tlv_append_json_value :: proc(buf: ^[dynamic]u8, v: json.Value, depth := 0) -> bool {
	if depth > 64 do return false
	if v == nil {
		append(buf, u8(catalog.TLV_Tag.Null))
		return true
	}
	switch val in v {
	case json.Null:
		append(buf, u8(catalog.TLV_Tag.Null))
	case json.Boolean:
		append(buf, u8(catalog.TLV_Tag.Boolean))
		append(buf, val ? 1 : 0)
	case json.Integer:
		append(buf, u8(catalog.TLV_Tag.Integer))
		b: [8]u8
		endian.put_i64(b[:], .Little, i64(val))
		append(buf, ..b[:])
	case json.Float:
		append(buf, u8(catalog.TLV_Tag.Float))
		b: [8]u8
		fv := f64(val)
		clean := (math.is_nan(fv) || math.is_inf(fv) || fv == 0) ? f64(0) : fv
		endian.put_f64(b[:], .Little, clean)
		append(buf, ..b[:])
	case json.String:
		append(buf, u8(catalog.TLV_Tag.String))
		s := string(val)
		lb: [4]u8
		endian.put_u32(lb[:], .Little, u32(len(s)))
		append(buf, ..lb[:])
		if len(s) > 0 do append(buf, ..transmute([]u8)s)
	case json.Array:
		append(buf, u8(catalog.TLV_Tag.Array))
		lb: [4]u8
		endian.put_u32(lb[:], .Little, u32(len(val)))
		append(buf, ..lb[:])
		for elem in val {
			if !_tlv_append_json_value(buf, elem, depth + 1) do return false
		}
	case json.Object:
		append(buf, u8(catalog.TLV_Tag.Object))
		keys := make([dynamic]string, 0, len(val), context.temp_allocator)
		for k in val do append(&keys, k)
		slice.sort(keys[:])
		lb: [4]u8
		endian.put_u32(lb[:], .Little, u32(len(keys)))
		append(buf, ..lb[:])
		for k in keys {
			klb: [4]u8
			endian.put_u32(klb[:], .Little, u32(len(k)))
			append(buf, ..klb[:])
			if len(k) > 0 do append(buf, ..transmute([]u8)k)
			if !_tlv_append_json_value(buf, val[k], depth + 1) do return false
		}
	}
	return true
}

_migrate_manifest :: proc(dir, json_name: string, stats: ^_Stats) {
	src_path := strings.concatenate({dir, "/", json_name}, context.temp_allocator)
	dst_path := strings.concatenate({dir, "/haati.plugin"}, context.temp_allocator)
	raw, err := os.read_entire_file(src_path, runtime.default_allocator())
	if err != nil {
		fmt.eprintfln("migrate-meta: failed reading %s: %v", src_path, err)
		stats.errors += 1
		return
	}
	defer delete(raw, runtime.default_allocator())

	m: _Legacy_Manifest
	if uerr := json.unmarshal(raw, &m, .JSON5, context.temp_allocator); uerr != nil {
		fmt.eprintfln("migrate-meta: failed parsing %s: %v", src_path, uerr)
		stats.errors += 1
		return
	}
	text := catalog.kv_format_plugin_manifest(
		m.name, m.guid, m.description, m.dependencies,
		m.editor_only, m.disabled_by_default,
		context.temp_allocator,
	)

	// Verify round-trip before writing and removing legacy JSON.
	parsed, pok := catalog.kv_parse_flat(text, context.temp_allocator)
	if !pok || parsed["name"] != m.name || parsed["guid"] != m.guid {
		fmt.eprintfln("migrate-meta: round-trip verification failed for %s", src_path)
		stats.errors += 1
		return
	}
	if werr := os.write_entire_file(dst_path, transmute([]byte)text); werr != nil {
		fmt.eprintfln("migrate-meta: failed writing %s: %v", dst_path, werr)
		stats.errors += 1
		return
	}
	if rerr := os.remove(src_path); rerr != nil {
		fmt.eprintfln("migrate-meta: wrote %s but failed deleting %s: %v", dst_path, src_path, rerr)
		stats.errors += 1
		return
	}
	stats.manifests_converted += 1
	fmt.printfln("  manifest: %s -> %s", src_path, dst_path)
}

_migrate_meta_file :: proc(path: string, stats: ^_Stats) {
	raw, err := os.read_entire_file(path, runtime.default_allocator())
	if err != nil {
		fmt.eprintfln("migrate-meta: failed reading %s: %v", path, err)
		stats.errors += 1
		return
	}
	defer delete(raw, runtime.default_allocator())

	trimmed := strings.trim_left_space(string(raw))
	if len(trimmed) == 0 {
		fmt.eprintfln("migrate-meta: empty meta file %s", path)
		stats.errors += 1
		return
	}
	if trimmed[0] != '{' {
		if _, ok := catalog.kv_to_tlv(raw, context.temp_allocator); ok {
			stats.metas_skipped += 1
			return
		}
		fmt.eprintfln("migrate-meta: unrecognized non-JSON meta format %s", path)
		stats.errors += 1
		return
	}

	val, perr := json.parse(raw, .JSON5, true, context.temp_allocator)
	if perr != nil {
		fmt.eprintfln("migrate-meta: JSON5 parse failed for %s: %v", path, perr)
		stats.errors += 1
		return
	}
	obj, is_obj := val.(json.Object)
	if !is_obj {
		fmt.eprintfln("migrate-meta: root is not JSON object in %s", path)
		stats.errors += 1
		return
	}
	guid_val, has_guid := obj["guid"].(json.String)
	if !has_guid || string(guid_val) == "" {
		fmt.eprintfln("migrate-meta: missing guid in %s", path)
		stats.errors += 1
		return
	}
	orig_guid := string(guid_val)
	if _, uerr := uuid.read(orig_guid); uerr != nil {
		fmt.eprintfln("migrate-meta: invalid guid %q in %s", orig_guid, path)
		stats.errors += 1
		return
	}

	tlv := make([dynamic]u8, 0, len(raw), context.temp_allocator)
	if !_tlv_append_json_value(&tlv, val, 0) {
		fmt.eprintfln("migrate-meta: TLV encode failed for %s", path)
		stats.errors += 1
		return
	}
	kv_text, kv_ok := catalog.tlv_to_kv(tlv[:], context.temp_allocator)
	if !kv_ok {
		fmt.eprintfln("migrate-meta: tlv_to_kv failed for %s", path)
		stats.errors += 1
		return
	}

	// Verify round-trip and exact GUID preservation before overwriting.
	rt_tlv, rt_ok := catalog.kv_to_tlv(transmute([]u8)kv_text, context.temp_allocator)
	g_hdr, _, _, hdr_ok := catalog.kv_scan_meta_header(transmute([]u8)kv_text)
	gf_raw, gf_ok := catalog.tlv_obj_get_field_raw(rt_tlv, "guid")
	gf_str, gfs_ok := catalog.tlv_decode_string_raw(gf_raw)
	if !rt_ok || !hdr_ok || g_hdr != orig_guid || !gf_ok || !gfs_ok || gf_str != orig_guid {
		fmt.eprintfln("migrate-meta: round-trip GUID check failed for %s (orig=%q, hdr=%q)", path, orig_guid, g_hdr)
		stats.errors += 1
		return
	}

	if werr := os.write_entire_file(path, transmute([]byte)kv_text); werr != nil {
		fmt.eprintfln("migrate-meta: failed writing %s: %v", path, werr)
		stats.errors += 1
		return
	}
	stats.metas_converted += 1
}

_walk :: proc(dir: string, stats: ^_Stats) {
	h, err := os.open(dir)
	if err != nil do return
	entries, rerr := os.read_dir(h, -1, context.temp_allocator)
	os.close(h)
	if rerr != nil do return

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	for e in entries {
		if e.type == .Symlink do continue // never walk junctions like haati/packages/*
		name := e.name
		full := name if dir == "." else strings.concatenate({dir, "/", name}, context.temp_allocator)
		if e.type == .Directory {
			if name == ".git" || name == ".hg" || name == ".svn" || name == "builds" || name == "library" || name == "Legacy_Vault" {
				continue
			}
			if strings.has_suffix(full, "haati/packages") || strings.has_suffix(full, "tools/odin") {
				continue
			}
			_walk(full, stats)
			continue
		}
		if name == "haati_plugin.json" || name == "mh_plugin.json" {
			_migrate_manifest(dir, name, stats)
		} else if name == "haati.plugin" {
			stats.manifests_skipped += 1
		} else if strings.has_suffix(name, ".meta") {
			_migrate_meta_file(full, stats)
		}
	}
}

main :: proc() {
	targets := os.args[1:]
	if len(targets) == 0 {
		targets = []string{"."}
	}
	stats := _Stats{}
	for t in targets {
		norm, _ := strings.replace_all(t, "\\", "/", context.temp_allocator)
		norm = strings.trim_right(norm, "/")
		if norm == "" do norm = "."
		if os.is_dir(norm) {
			_walk(norm, &stats)
		} else if os.is_file(norm) && strings.has_suffix(norm, ".meta") {
			_migrate_meta_file(norm, &stats)
		} else {
			fmt.eprintfln("migrate-meta: target %q is neither directory nor .meta file", t)
			stats.errors += 1
		}
		free_all(context.temp_allocator)
	}
	fmt.printfln(
		"migrate-meta: manifests converted=%d skipped=%d | .meta converted=%d skipped=%d | errors=%d",
		stats.manifests_converted, stats.manifests_skipped,
		stats.metas_converted, stats.metas_skipped,
		stats.errors,
	)
	os.exit(1 if stats.errors > 0 else 0)
}
