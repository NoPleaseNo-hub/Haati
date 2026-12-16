package main

import "base:runtime"
import "core:encoding/endian"
import "core:encoding/uuid"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "haati:engine/catalog"

_Artifact_Ref :: struct {
	artifact: string,
}

_ARTIFACT_IDX_MAGIC :: "HTIDX001"
_ARTIFACT_IDX_VER   :: u32(1)
_SETTINGS_BIN_MAGIC :: catalog.SETTINGS_BIN_MAGIC

_pkg_is_editor_only :: proc(pkg_dir: string) -> bool {
	manifest := strings.concatenate({pkg_dir, "/haati.plugin"}, context.temp_allocator)
	if !os.is_file(manifest) do return false
	raw, err := os.read_entire_file(manifest, runtime.default_allocator())
	if err != nil do return false
	defer delete(raw, runtime.default_allocator())
	kv, ok := catalog.kv_parse_flat(string(raw), context.temp_allocator)
	if !ok do return false
	return catalog.kv_parse_bool(kv["editor_only"] or_else "")
}

_sort_dir_entries :: proc(entries: []os.File_Info) {
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})
}

_is_scene_tree_asset :: proc(name: string) -> bool {
	lo := strings.to_lower(name, context.temp_allocator)
	if lo == "" || strings.has_prefix(lo, ".") || strings.has_suffix(lo, ".meta") do return false
	for bad in ([?]string{
		".odin", ".bodin", ".c", ".h", ".cpp", ".hpp",
		".md", ".bat", ".sh", ".ps1", ".cmd",
		".exe", ".dll", ".pdb", ".lib", ".a", ".tmp", ".bak", ".lock",
	}) {
		if strings.has_suffix(lo, bad) do return false
	}
	return true
}

_scan_meta_root :: proc(disk_dir, cat_prefix: string, artifacts: map[string]_Artifact_Ref, assets: ^map[string]catalog.Entry, scene_only: bool = false) -> bool {
	if !os.is_dir(disk_dir) do return true
	handle, err := os.open(disk_dir)
	if err != nil do return false
	entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
	os.close(handle)
	if rerr != nil do return false
	_sort_dir_entries(entries)

	for e in entries {
		if e.type == .Symlink do continue
		disk_path := strings.concatenate({disk_dir, "/", e.name}, context.temp_allocator)
		if e.type == .Directory {
			sub_cat := strings.concatenate({cat_prefix, "/", e.name}, context.temp_allocator)
			if !_scan_meta_root(disk_path, sub_cat, artifacts, assets, scene_only) do return false
			continue
		}
		if !strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".meta") || !os.is_file(disk_path) do continue
		asset_name := e.name[:len(e.name) - 5]
		if scene_only && !_is_scene_tree_asset(asset_name) do continue
		asset_disk := strings.concatenate({disk_dir, "/", asset_name}, context.temp_allocator)
		if !os.exists(asset_disk) do continue

		raw, ferr := os.read_entire_file(disk_path, runtime.default_allocator())
		if ferr != nil do continue
		defer delete(raw, runtime.default_allocator())
		root_tlv, kv_ok := catalog.kv_to_tlv(raw, context.temp_allocator)
		if !kv_ok do continue
		guid_raw, has_guid := catalog.tlv_obj_get_field_raw(root_tlv, "guid")
		if !has_guid do continue
		guid_str, gs_ok := catalog.tlv_decode_string_raw(guid_raw)
		if !gs_ok || guid_str == "" do continue

		entry := catalog.Entry{
			path = strings.concatenate({cat_prefix, "/", asset_name}, context.temp_allocator),
		}
		if aref, has_art := artifacts[guid_str]; has_art && aref.artifact != "" {
			entry.artifact = aref.artifact
		}
		if s_tlv, has_s := catalog.tlv_obj_get_field_raw(root_tlv, "settings"); has_s && len(s_tlv) > 0 && catalog.TLV_Tag(s_tlv[0]) != .Null {
			buf := make([dynamic]u8, 0, len(_SETTINGS_BIN_MAGIC) + len(s_tlv), context.temp_allocator)
			append(&buf, ..transmute([]u8)string(_SETTINGS_BIN_MAGIC))
			append(&buf, ..s_tlv)
			entry.settings = string(buf[:])
		}
		assets[guid_str] = entry

		// Also register embedded glTF sub-asset clip GUIDs (`[[settings.clips]]`) so headless
		// `.pak` exports preserve GUID-referenced animation clips and their dependency closures.
		_scan_meta_clip_subs(string(raw), entry.path, assets)
	}
	return true
}

_scan_meta_clip_subs :: proc(meta_text, owner_path: string, assets: ^map[string]catalog.Entry) {
	if !strings.contains(meta_text, "[[settings.clips]]") do return
	in_clip := false
	clip_guid: string
	clip_id: i64
	clip_orphan := false
	_flush_clip :: proc(in_clip: ^bool, guid: ^string, id: ^i64, orphan: ^bool, owner_path: string, assets: ^map[string]catalog.Entry) {
		if in_clip^ && !orphan^ && guid^ != "" && id^ != 0 {
			assets[strings.clone(guid^, context.temp_allocator)] = catalog.Entry{
				path = owner_path,
				sub  = id^,
			}
		}
		in_clip^ = false
		guid^ = ""
		id^ = 0
		orphan^ = false
	}
	for raw_ln in strings.split_lines(meta_text, context.temp_allocator) {
		ln := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
		if ln == "" || strings.has_prefix(ln, "#") do continue
		if strings.has_prefix(ln, "[") {
			_flush_clip(&in_clip, &clip_guid, &clip_id, &clip_orphan, owner_path, assets)
			in_clip = (ln == "[[settings.clips]]")
			continue
		}
		if !in_clip do continue
		eq := strings.index_byte(ln, '=')
		if eq <= 0 do continue
		k := strings.trim_space(ln[:eq])
		v := strings.trim_space(ln[eq + 1:])
		if len(v) >= 2 && v[0] == '"' && v[len(v) - 1] == '"' do v = v[1:len(v) - 1]
		switch k {
		case "guid":
			clip_guid = v
		case "id":
			if parsed, ok := strconv.parse_i64(v); ok do clip_id = parsed
		case "orphan":
			clip_orphan = catalog.kv_parse_bool(v)
		}
	}
	_flush_clip(&in_clip, &clip_guid, &clip_id, &clip_orphan, owner_path, assets)
}

// Decodes binary `library/artifact_db.bin` (`HTIDX001`, matching `haati/engine/asset_pipeline.odin`).
_load_artifacts_bin_bytes :: proc(data: []u8, artifacts: ^map[string]_Artifact_Ref) -> bool {
	if len(data) < 16 || string(data[:8]) != _ARTIFACT_IDX_MAGIC do return false
	ver, ok_v := endian.get_u32(data[8:12], .Little)
	cnt, ok_c := endian.get_u32(data[12:16], .Little)
	pos := 16
	// Minimum per-entry bytes: 16B guid + 4*8B stamps + 2*4B string lens = 56B.
	max_possible := u64(len(data) - pos) / 56
	if !ok_v || !ok_c || ver != _ARTIFACT_IDX_VER || u64(cnt) > max_possible do return false

	for _ in 0 ..< cnt {
		// 16B guid + 32B timestamps + 4B art_len = 52B
		if u64(len(data) - pos) < 52 do return false
		guid: uuid.Identifier
		copy(guid[:], data[pos : pos + 16])
		pos += 16 + 32 // skip mtime, size, meta_mtime, meta_size

		art_len, ok_al := endian.get_u32(data[pos : pos + 4], .Little)
		if !ok_al do return false
		pos += 4
		if u64(len(data) - pos) < u64(art_len) + 4 do return false
		art_str := string(data[pos : pos + int(art_len)])
		pos += int(art_len)

		set_len, ok_sl := endian.get_u32(data[pos : pos + 4], .Little)
		if !ok_sl do return false
		pos += 4
		if u64(len(data) - pos) < u64(set_len) do return false
		pos += int(set_len)

		if len(art_str) >= 2 {
			gid_str := uuid.to_string(guid, context.temp_allocator)
			artifacts[gid_str] = _Artifact_Ref{artifact = strings.clone(art_str, context.temp_allocator)}
		}
	}
	return true
}

_load_artifacts_into :: proc(path: string, artifacts: ^map[string]_Artifact_Ref) {
	if !os.is_file(path) do return
	abytes, err := os.read_entire_file(path, runtime.default_allocator())
	if err != nil do return
	defer delete(abytes, runtime.default_allocator())
	if !_load_artifacts_bin_bytes(abytes, artifacts) {
		fmt.eprintfln("[Pak] warning: failed to parse binary artifact index %s", path)
	}
}

_collect_scene_level_child_dirs :: proc(parent_dir: string) -> []string {
	res := make([dynamic]string, 0, 2, context.temp_allocator)
	if parent_dir == "" || !os.is_dir(parent_dir) do return res[:]
	h, oerr := os.open(parent_dir)
	if oerr != nil do return res[:]
	entries, rerr := os.read_dir(h, -1, context.temp_allocator)
	os.close(h)
	if rerr != nil do return res[:]
	_sort_dir_entries(entries)
	for entry in entries {
		if entry.type != .Directory && entry.type != .Symlink do continue
		if strings.equal_fold(entry.name, "scenes") || strings.equal_fold(entry.name, "levels") {
			append(&res, entry.name)
		}
	}
	return res[:]
}

_bootstrap_catalog :: proc(out_catalog_path: string, proj_dir: string) -> bool {
	artifacts := make(map[string]_Artifact_Ref, 0, context.temp_allocator)
	_load_artifacts_into("haati/library/artifact_db.bin", &artifacts)
	if proj_dir != "" {
		proj_adb := strings.concatenate({proj_dir, "/library/artifact_db.bin"}, context.temp_allocator)
		_load_artifacts_into(proj_adb, &artifacts)
	}

	cf := catalog.File{
		version = catalog.VERSION,
		assets  = make(map[string]catalog.Entry, 64, context.temp_allocator),
	}
	// External projects own their own `assets/` (plus optional top-level `Scenes/` / `Levels/`) tree.
	if proj_dir != "" {
		proj_assets := strings.concatenate({proj_dir, "/assets"}, context.temp_allocator)
		if !_scan_meta_root(proj_assets, "assets", artifacts, &cf.assets) do return false
		for extra_sub in _collect_scene_level_child_dirs(proj_dir) {
			extra_dir := strings.concatenate({proj_dir, "/", extra_sub}, context.temp_allocator)
			if os.is_dir(extra_dir) {
				if !_scan_meta_root(extra_dir, extra_sub, artifacts, &cf.assets, scene_only = true) do return false
			}
		}
	} else {
		if !_scan_meta_root("haati/assets", "assets", artifacts, &cf.assets) do return false
	}

	if os.is_dir("haati/packages") {
		if ph, perr := os.open("haati/packages"); perr == nil {
			pkgs, rerr := os.read_dir(ph, -1, context.temp_allocator)
			os.close(ph)
			if rerr == nil {
				_sort_dir_entries(pkgs)
				for pkg in pkgs {
					if pkg.type != .Directory && pkg.type != .Symlink do continue
					pkg_dir := strings.concatenate({"haati/packages/", pkg.name}, context.temp_allocator)
					// Never double-scan the active external project if a junction points back to `proj_dir`.
					if proj_dir != "" {
						if target, rerr := os.read_link(pkg_dir, context.temp_allocator); rerr == nil && target != "" {
							resolved := target
							if !filepath.is_abs(target) {
								if j, jerr := filepath.join({"haati/packages", target}, context.temp_allocator); jerr == nil && j != "" {
									resolved = j
								}
							}
							if abs_t, aerr := filepath.abs(resolved, context.temp_allocator); aerr == nil && abs_t != "" {
								resolved = abs_t
							}
							if clean_t, cerr := filepath.clean(resolved, context.temp_allocator); cerr == nil && clean_t != "" {
								resolved = clean_t
							}
							norm_t, _ := strings.replace_all(resolved, "\\", "/", context.temp_allocator)
							norm_t = strings.trim_right(norm_t, "/")
							if strings.equal_fold(norm_t, proj_dir) do continue
						}
					}
					if _pkg_is_editor_only(pkg_dir) do continue
					pkg_assets := strings.concatenate({pkg_dir, "/assets"}, context.temp_allocator)
					if os.is_dir(pkg_assets) {
						pkg_prefix := strings.concatenate({"packages/", pkg.name, "/assets"}, context.temp_allocator)
						if !_scan_meta_root(pkg_assets, pkg_prefix, artifacts, &cf.assets) do return false
					}
					for extra_sub in _collect_scene_level_child_dirs(pkg_dir) {
						pkg_extra := strings.concatenate({pkg_dir, "/", extra_sub}, context.temp_allocator)
						if os.is_dir(pkg_extra) {
							extra_prefix := strings.concatenate({"packages/", pkg.name, "/", extra_sub}, context.temp_allocator)
							if !_scan_meta_root(pkg_extra, extra_prefix, artifacts, &cf.assets, scene_only = true) do return false
						}
					}
				}
			}
		}
	}

	// Stamp `boot_scene` from `<proj_dir>/haati.project` (`main_scene`) when bootstrapping external projects.
	if proj_dir != "" {
		mpath := strings.concatenate({proj_dir, "/haati.project"}, context.temp_allocator)
		if mdata, merr := os.read_entire_file(mpath, context.temp_allocator); merr == nil && len(mdata) > 0 {
			ms := catalog.extract_manifest_string_field(string(mdata), "main_scene")
			if ms != "" {
				norm_ms, _ := strings.replace_all(ms, "\\", "/", context.temp_allocator)
				for strings.has_prefix(norm_ms, "./") do norm_ms = norm_ms[2:]
				norm_ms = strings.trim_left(norm_ms, "/")
				for g, e in cf.assets {
					if e.sub == 0 && strings.equal_fold(e.path, norm_ms) {
						cf.boot_scene = g
						break
					}
				}
			}
		}
	}

	catalog.ensure_parent_dirs(out_catalog_path)
	if !catalog.save(&cf, out_catalog_path) do return false
	fmt.printfln("[Pak] bootstrapped %s (%d entries)", out_catalog_path, len(cf.assets))
	return true
}

main :: proc() {
	proj_dir := ""
	strict_boot_only := false
	pos := make([dynamic]string, 0, len(os.args), context.temp_allocator)
	for arg in os.args[1:] {
		if strings.has_prefix(arg, "--project=") {
			raw := arg[len("--project="):]
			resolved := raw
			if abs_p, aerr := filepath.abs(resolved, context.temp_allocator); aerr == nil && abs_p != "" {
				resolved = abs_p
			}
			if clean_p, cerr := filepath.clean(resolved, context.temp_allocator); cerr == nil && clean_p != "" {
				resolved = clean_p
			}
			norm, _ := strings.replace_all(resolved, "\\", "/", context.temp_allocator)
			proj_dir = strings.trim_right(norm, "/")
		} else if arg == "--strict-boot-only" {
			strict_boot_only = true
		} else {
			append(&pos, arg)
		}
	}
	if len(pos) < 3 {
		fmt.eprintln("usage: pack_assets [--project=<dir>] <src_catalog> <stage_dir> <out_pak> [boot_scene]")
		os.exit(1)
	}
	src_catalog := pos[0]
	stage_dir   := pos[1]
	for len(stage_dir) > 1 && (stage_dir[len(stage_dir) - 1] == '/' || stage_dir[len(stage_dir) - 1] == '\\') {
		when ODIN_OS == .Windows {
			if len(stage_dir) == 3 && stage_dir[1] == ':' do break
		}
		stage_dir = stage_dir[:len(stage_dir) - 1]
	}
	out_pak     := pos[2]
	boot_scene  := len(pos) >= 4 ? pos[3] : ""

	if !os.exists(src_catalog) {
		if !_bootstrap_catalog(src_catalog, proj_dir) {
			fmt.eprintfln("[Pak] failed to bootstrap missing catalog %s", src_catalog)
			os.exit(1)
		}
	}

	exp_root := proj_dir != "" ? proj_dir : "haati"
	fb_root  := proj_dir != "" ? "haati" : ""
	fb_art   := proj_dir != "" ? "haati/library/artifacts" : ""
	if !catalog.export_from(
		src_catalog,
		stage_dir,
		boot_scene,
		root = exp_root,
		fallback_root = fb_root,
		fallback_artifact_dir = fb_art,
		include_all_project_scenes = (proj_dir != "" && !strict_boot_only),
	) {
		os.exit(1)
	}
	if !catalog.stage_runtime_extras(exp_root, stage_dir, proj_dir != "") {
		os.exit(1)
	}

	count, pok := catalog.pak_pack_directory(stage_dir, out_pak)
	if !pok {
		fmt.eprintfln("[Pak] failed to pack %s -> %s", stage_dir, out_pak)
		os.exit(1)
	}
	fmt.printfln("[Pak] wrote %s (%d files)", out_pak, count)
	os.exit(0)
}
