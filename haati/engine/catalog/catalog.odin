package catalog

// The asset catalog FILE: one dictionary mapping every asset guid to its
// source path, artifact key, and baked import settings (Unity's Addressables
// catalog idea, reduced to what the app under the catalog pipeline needs).
//
// This is a leaf package on purpose: run configs stage build data with
// export_from, and a config binary must not pull the whole engine (SDL, GPU)
// just to copy files. The engine's live halves — writing the catalog from
// the AssetDB, running the catalog pipeline from it — live in engine/asset_catalog.odin.

import "base:intrinsics"
import "base:runtime"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

VERSION :: 1
CATALOG_BIN_MAGIC :: "HTCAT001"
CATALOG_FILENAME :: "catalog.bin"

Entry :: struct {
	path:     string,
	artifact: string, // content-address key; "" = source-read asset (no artifact)
	settings: string, // import settings baked as JSON text; "" = defaults / none
	// Non-zero: a sub-asset with its own guid (a clip inside a model). `path`
	// is then the OWNER's path and this is the sub-asset id. It ships nothing
	// of its own, the owner's entry carries the files.
	sub: i64,
}

File :: struct {
	version: int,
	// Exported catalogs are relocatable: entry paths and the artifacts dir
	// resolve relative to the catalog file's own directory, so the data dir
	// moves as one unit. An in-place catalog (false) resolves against the cwd
	// and reads the working tree's assets/ and library/ directly.
	relocatable: bool,
	// The scene a catalog pipeline loads when no scene argument is given (guid
	// string). Stamped by export_from from the config's pinned scene.
	boot_scene: string,
	assets:     map[string]Entry, // guid string -> entry
}

@(private = "file")
_write_u32le :: proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	endian.put_u32(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private = "file")
_write_i64le :: proc(buf: ^[dynamic]u8, v: i64) {
	b: [8]u8
	endian.put_i64(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private = "file")
_write_str :: proc(buf: ^[dynamic]u8, s: string) {
	_write_u32le(buf, u32(len(s)))
	if len(s) > 0 do append(buf, ..transmute([]u8)s)
}

@(private = "file")
_read_u32le :: proc(data: []u8, off: ^int) -> (u32, bool) {
	if off^ + 4 > len(data) do return 0, false
	v, ok := endian.get_u32(data[off^:off^ + 4], .Little)
	if !ok do return 0, false
	off^ += 4
	return v, true
}

@(private = "file")
_read_i64le :: proc(data: []u8, off: ^int) -> (i64, bool) {
	if off^ + 8 > len(data) do return 0, false
	v, ok := endian.get_i64(data[off^:off^ + 8], .Little)
	if !ok do return 0, false
	off^ += 8
	return v, true
}

@(private = "file")
_read_str :: proc(data: []u8, off: ^int, alloc: runtime.Allocator) -> (string, bool) {
	n, ok := _read_u32le(data, off)
	if !ok do return "", false
	ni := int(n)
	if ni < 0 || off^ + ni > len(data) do return "", false
	if ni == 0 do return "", true
	s := strings.clone(string(data[off^:off^ + ni]), alloc)
	off^ += ni
	return s, true
}

// Encodes `cf` into deterministic zero-JSON `HTCAT001` binary format.
encode_binary :: proc(cf: ^File, allocator := context.temp_allocator) -> []byte {
	buf := make([dynamic]u8, 0, 256 + len(cf.assets) * 96, allocator)
	append(&buf, ..transmute([]u8)string(CATALOG_BIN_MAGIC))
	_write_u32le(&buf, u32(cf.version))
	append(&buf, u8(1 if cf.relocatable else 0))
	_write_str(&buf, cf.boot_scene)

	keys := make([dynamic]string, 0, len(cf.assets), context.temp_allocator)
	for k in cf.assets do append(&keys, k)
	slice.sort(keys[:])

	_write_u32le(&buf, u32(len(keys)))
	for k in keys {
		e := cf.assets[k]
		_write_str(&buf, k)
		_write_str(&buf, e.path)
		_write_str(&buf, e.artifact)
		_write_str(&buf, e.settings)
		_write_i64le(&buf, e.sub)
	}
	return buf[:]
}

@(private = "file")
_is_safe_artifact_key :: proc(k: string) -> bool {
	if len(k) < 2 || len(k) > 128 do return false
	for i in 0 ..< len(k) {
		b := k[i]
		ok := (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f') || (b >= 'A' && b <= 'F') ||
		      (b >= 'g' && b <= 'z') || (b >= 'G' && b <= 'Z') || b == '_' || b == '-'
		if !ok do return false
	}
	return true
}

@(private = "file")
_destroy_file_entries :: proc(cf: ^File, allocator: runtime.Allocator) {
	if cf == nil do return
	if cf.boot_scene != "" {
		delete(cf.boot_scene, allocator)
		cf.boot_scene = ""
	}
	if cf.assets != nil {
		for k, e in cf.assets {
			if k != "" do delete(k, allocator)
			if e.path != "" do delete(e.path, allocator)
			if e.artifact != "" do delete(e.artifact, allocator)
			if e.settings != "" do delete(e.settings, allocator)
		}
		delete(cf.assets)
		cf.assets = nil
	}
}

// Decodes a binary `HTCAT001` catalog into `allocator` (callers usually pass temp).
parse :: proc(data: []byte, allocator := context.temp_allocator) -> (cf: File, ok: bool) {
	if len(data) < 13 || string(data[0:8]) != CATALOG_BIN_MAGIC do return {}, false
	off := 8
	ver, vok := _read_u32le(data, &off)
	if !vok || ver == 0 || ver > 1000 do return {}, false
	if off >= len(data) do return {}, false
	flags := data[off]
	off += 1
	// Return version metadata early on version mismatch so callers can emit a
	// clear version-mismatch diagnostic without decoding unknown version layouts.
	if int(ver) != VERSION {
		return File{
			version     = int(ver),
			relocatable = (flags & 1) != 0,
		}, true
	}

	boot, bok := _read_str(data, &off, allocator)
	if !bok do return {}, false
	count, cok := _read_u32le(data, &off)
	// Minimum encoded entry size: 4 x u32 string lengths (16B) + i64 sub (8B) = 24B.
	max_possible := u64(len(data) - off) / 24
	if !cok || u64(count) > max_possible || int(count) > 10_000_000 {
		if boot != "" do delete(boot, allocator)
		return {}, false
	}

	out := File{
		version     = int(ver),
		relocatable = (flags & 1) != 0,
		boot_scene  = boot,
		assets      = make(map[string]Entry, int(count), allocator),
	}
	parse_ok := false
	defer if !parse_ok {
		_destroy_file_entries(&out, allocator)
	}

	for _ in 0 ..< count {
		k, kok := _read_str(data, &off, allocator)
		if !kok do return {}, false
		p, pok := _read_str(data, &off, allocator)
		if !pok {
			if k != "" do delete(k, allocator)
			return {}, false
		}
		art, aok := _read_str(data, &off, allocator)
		if !aok {
			if k != "" do delete(k, allocator)
			if p != "" do delete(p, allocator)
			return {}, false
		}
		set, sok := _read_str(data, &off, allocator)
		if !sok {
			if k != "" do delete(k, allocator)
			if p != "" do delete(p, allocator)
			if art != "" do delete(art, allocator)
			return {}, false
		}
		sub, sub_ok := _read_i64le(data, &off)
		if !sub_ok {
			if k != "" do delete(k, allocator)
			if p != "" do delete(p, allocator)
			if art != "" do delete(art, allocator)
			if set != "" do delete(set, allocator)
			return {}, false
		}
		if k in out.assets {
			if k != "" do delete(k, allocator)
			if p != "" do delete(p, allocator)
			if art != "" do delete(art, allocator)
			if set != "" do delete(set, allocator)
			return {}, false
		}
		out.assets[k] = Entry{
			path     = p,
			artifact = art,
			settings = set,
			sub      = sub,
		}
	}
	parse_ok = true
	return out, true
}

@(private = "file")
_atomic_tmp_seq: u64

// Shared atomic file writer: writes to a PID+seq-scoped sibling `.tmp`, syncs to disk,
// and atomically renames into `path` (with brief retries for transient Windows sharing locks).
write_file_atomic :: proc(path: string, data: []u8, allocator := context.temp_allocator) -> bool {
	if path == "" do return false

	norm, was_alloc := strings.replace_all(path, "\\", "/", allocator)
	defer if was_alloc do delete(norm, allocator)
	ensure_parent_dirs(norm)

	seq := intrinsics.atomic_add_explicit(&_atomic_tmp_seq, 1, .Relaxed) + 1
	tmp_path := fmt.aprintf("%s.%d.%d.tmp", path, os.get_pid(), seq, allocator = allocator)
	defer delete(tmp_path, allocator)

	f, cerr := os.create(tmp_path)
	if cerr != nil do return false

	written := 0
	write_ok := true
	for written < len(data) {
		n, werr := os.write(f, data[written:])
		if werr != nil || n <= 0 {
			write_ok = false
			break
		}
		written += n
	}
	if write_ok {
		_ = os.sync(f)
	}
	if cl_err := os.close(f); cl_err != nil {
		write_ok = false
	}
	if !write_ok {
		_ = os.remove(tmp_path)
		return false
	}
	for attempt in 0 ..< 5 {
		if rerr := os.rename(tmp_path, path); rerr == nil {
			return true
		}
		if attempt < 4 {
			time.sleep(5 * time.Millisecond)
		}
	}
	_ = os.remove(tmp_path)
	return false
}

save :: proc(cf: ^File, path: string) -> bool {
	data := encode_binary(cf, context.temp_allocator)
	if !write_file_atomic(path, data, context.temp_allocator) {
		fmt.eprintfln("[Catalog] failed to write %s", path)
		return false
	}
	return true
}

// The export step, driven entirely by an existing catalog file: copy the
// assets the boot scene needs into `data_dir` and write a RELOCATABLE
// catalog beside them, boot scene stamped.
//
// ONE REPRESENTATION PER ASSET. An asset with an artifact ships the artifact
// and not its source: every runtime loader reads the artifact and falls back
// to the source only by requesting an import, which the catalog pipeline
// refuses. An asset without an artifact (scene, material, prefab) ships its
// source. The entry keeps its path either way, since the path is the key
// settings and type lookups use. No importer declares which it is, the
// artifact's existence is the declaration.
//
// WHAT SHIPS is the dependency closure of the roots (see _closure): the boot
// scene, plus every asset under a folder named `resources`, plus everything
// they reference, transitively. An asset the game loads by path at runtime
// is invisible to the walk, so it lives under a `resources` folder or it does
// not ship. With no boot scene there is no root to walk from, and the whole
// catalog ships.
//
// - `root` prefixes reads of entry sources: "" when entry paths are valid
//   from the cwd (the editor), "haati" when invoked from the repo root the
//   way run configs are.
// - artifacts read from the artifacts/ dir beside the source catalog. That
//   rule covers both layouts: library/catalog.bin sits beside
//   library/artifacts, an exported catalog sits beside its artifacts/.
// - `boot_scene` is an entry path resolved to its guid; "" skips the stamp
//   and a path not in the catalog fails the export.
export_from :: proc(
	src_catalog:                string,
	data_dir:                   string,
	boot_scene                  := "",
	root                        := "",
	fallback_root               := "",
	fallback_artifact_dir       := "",
	include_all_project_scenes  := false,
) -> bool {
	data, read_err := os.read_entire_file(src_catalog, context.temp_allocator)
	if read_err != nil {
		fmt.eprintfln("[Catalog] export: cannot read %s", src_catalog)
		return false
	}
	src, pok := parse(data)
	if !pok {
		fmt.eprintfln("[Catalog] export: cannot parse %s", src_catalog)
		return false
	}
	if src.version != VERSION {
		fmt.eprintfln("[Catalog] export: %s is version %d, expected %d", src_catalog, src.version, VERSION)
		return false
	}
	if src.relocatable {
		fmt.eprintfln("[Catalog] export: %s is already an export", src_catalog)
		return false
	}

	src_dir := filepath.dir(src_catalog)

	boot_guid: string
	if boot_scene != "" {
		norm_boot, _ := strings.replace_all(boot_scene, "\\", "/", context.temp_allocator)
		for strings.has_prefix(norm_boot, "./") do norm_boot = norm_boot[2:]
		norm_boot = strings.trim_left(norm_boot, "/")
		for guid_str, entry in src.assets {
			_, rel_p := _resolve_entry_src(root, fallback_root, entry.path)
			if strings.equal_fold(entry.path, boot_scene) || strings.equal_fold(rel_p, norm_boot) {
				boot_guid = guid_str
				break
			}
		}
		if boot_guid == "" {
			fmt.eprintfln("[Catalog] export: boot scene %s is not in the catalog", boot_scene)
			return false
		}
	}

	// Preserve `src.boot_scene` on the exported catalog when no explicit override was passed,
	// while still walking the full catalog closure (`closure_boot = ""`) so `runconfig.play`
	// and `haati app` stage every asset AND boot the project's configured `main_scene`.
	out_boot_guid := boot_guid
	if out_boot_guid == "" && src.boot_scene != "" {
		if _, has_b := src.assets[src.boot_scene]; has_b {
			out_boot_guid = src.boot_scene
		}
	}

	// Filter `editor_only = true` packages unconditionally (both with and without `--project=`/`boot_scene`).
	ed_only_cache := make(map[string]bool, 16, context.temp_allocator)
	if out_boot_guid != "" {
		if be, has_be := src.assets[out_boot_guid]; has_be {
			_, boot_rel := _resolve_entry_src(root, fallback_root, be.path)
			if _rel_path_is_editor_only_pkg(boot_rel, root, fallback_root, &ed_only_cache) {
				fmt.eprintfln("[Catalog] export: boot scene %s belongs to an editor_only package — refusing to ship", be.path)
				return false
			}
		}
	}
	ship, extra_bodins, cok := _closure(&src, boot_guid, root, fallback_root, &ed_only_cache, include_all_project_scenes)
	if !cok do return false

	// Stage into an EMPTY dir, so the export is exactly the closure and not
	// the closure on top of whatever the last export left behind. Only a dir
	// that is itself an export (holds a catalog.bin) is cleared: anything
	// else at that path is someone's data, and the export refuses rather than
	// guess.
	if os.exists(data_dir) {
		if !os.exists(strings.concatenate({data_dir, "/", CATALOG_FILENAME}, context.temp_allocator)) {
			fmt.eprintfln("[Catalog] export: %s exists and is not an export (no %s) — refusing to clear it", data_dir, CATALOG_FILENAME)
			return false
		}
		if !_remove_tree(data_dir) {
			fmt.eprintfln("[Catalog] export: cannot clear %s", data_dir)
			return false
		}
	}

	out := File{version = VERSION, relocatable = true, boot_scene = out_boot_guid}
	out.assets = make(map[string]Entry, len(ship), context.temp_allocator)

	// External projects may omit compiled artifacts for engine package assets that weren't
	// re-imported locally; lazily consult `<fallback_root>/library/catalog.bin` so export
	// resolves those engine artifacts cleanly instead of failing with a false missing-artifact error.
	fb_cat: File
	fb_cat_loaded := false
	fb_cat_ok := false
	eff_fb_art := fallback_artifact_dir
	if eff_fb_art == "" && fallback_root != "" {
		eff_fb_art = strings.concatenate({fallback_root, "/library/artifacts"}, context.temp_allocator)
	}

	copied := 0
	for guid_str in ship {
		entry := src.assets[guid_str]
		src_path, rel_path := _resolve_entry_src(root, fallback_root, entry.path)
		if !_is_safe_rel_path(rel_path) {
			fmt.eprintfln("[Catalog] export: unsafe entry path %q", entry.path)
			return false
		}
		// Unconditionally exclude `editor_only = true` packages (e.g. `haati_demos`) BEFORE
		// hydrating fallback artifacts or copying files/folders.
		if _rel_path_is_editor_only_pkg(rel_path, root, fallback_root, &ed_only_cache) {
			continue
		}
		if entry.sub != 0 {
			// Identity only. _closure put the owner in `ship` as well.
			out_entry := entry
			out_entry.path = rel_path
			out.assets[guid_str] = out_entry
			continue
		}
		dst := strings.concatenate({data_dir, "/", rel_path}, context.temp_allocator)
		if !os.is_dir(src_path) && entry.artifact == "" && fallback_root != "" && _requires_compiled_artifact(rel_path) {
			if !fb_cat_loaded {
				fb_cat_loaded = true
				fb_path := strings.concatenate({fallback_root, "/library/", CATALOG_FILENAME}, context.temp_allocator)
				if fb_data, fberr := os.read_entire_file(fb_path, context.temp_allocator); fberr == nil {
					if parsed, pok2 := parse(fb_data); pok2 && parsed.version == VERSION {
						fb_cat = parsed
						fb_cat_ok = true
					}
				}
			}
			if fb_cat_ok {
				if fb_e, has_fb := fb_cat.assets[guid_str]; has_fb && fb_e.artifact != "" {
					entry.artifact = fb_e.artifact
					if entry.settings == "" && fb_e.settings != "" {
						entry.settings = fb_e.settings
					}
				} else {
					for _, fb_cand in fb_cat.assets {
						if fb_cand.sub == 0 && fb_cand.artifact != "" && fb_cand.path == rel_path {
							entry.artifact = fb_cand.artifact
							if entry.settings == "" && fb_cand.settings != "" {
								entry.settings = fb_cand.settings
							}
							break
						}
					}
				}
			}
		}
		if os.is_dir(src_path) {
			// Folders are guid-addressable assets too (they carry metas) —
			// mirror the directory, nothing to copy.
			ensure_parent_dirs(strings.concatenate({dst, "/x"}, context.temp_allocator))
		} else if entry.artifact == "" {
			if _requires_compiled_artifact(rel_path) {
				fmt.eprintfln("[Catalog] export: %s has no compiled artifact — run an import pass first", entry.path)
				return false
			}
			if !_copy_file(src_path, dst) {
				fmt.eprintfln("[Catalog] export: cannot copy %s", src_path)
				return false
			}
			copied += 1
		}

		// The whole-key artifact plus any mesh part files (<key>_m<i>.bin, the
		// naming asset_importer_mesh.odin owns). A missing artifact fails the
		// export instead of shipping a hole.
		if entry.artifact != "" {
			if !_is_safe_artifact_key(entry.artifact) {
				fmt.eprintfln("[Catalog] export: corrupt artifact key %q for %s", entry.artifact, entry.path)
				return false
			}
			rel := strings.concatenate({"artifacts/", entry.artifact[:2], "/", entry.artifact, ".bin"}, context.temp_allocator)
			asrc := strings.concatenate({src_dir, "/", rel}, context.temp_allocator)
			if !os.exists(asrc) && eff_fb_art != "" {
				fb_asrc := strings.concatenate({eff_fb_art, "/", entry.artifact[:2], "/", entry.artifact, ".bin"}, context.temp_allocator)
				if os.exists(fb_asrc) {
					asrc = fb_asrc
				}
			}
			adst := strings.concatenate({data_dir, "/", rel}, context.temp_allocator)
			if !_copy_file(asrc, adst) {
				fmt.eprintfln("[Catalog] export: missing artifact for %s — run an import pass first", entry.path)
				return false
			}
			copied += 1
			// Mesh parts and baked clips, the two fan-outs asset_importer_mesh
			// names (_m<i>, _a<i>). Enumerate actual directory entries so sparse
			// part/clip indices (e.g. _m0, _m2) never stop early on a gap.
			src_dir := filepath.dir(asrc)
			dst_dir := filepath.dir(adst)
			src_stem := strings.trim_suffix(filepath.base(asrc), ".bin")
			dst_stem := strings.trim_suffix(filepath.base(adst), ".bin")
			if fdh, ferr := os.open(src_dir); ferr == nil {
				if fentries, frerr := os.read_dir(fdh, -1, context.temp_allocator); frerr == nil {
					slice.sort_by(fentries, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
					for fe in fentries {
						if fe.type == .Directory do continue
						if !strings.has_prefix(fe.name, src_stem) || !strings.has_suffix(fe.name, ".bin") do continue
						mid := fe.name[len(src_stem) : len(fe.name) - 4]
						if len(mid) < 3 || (!strings.has_prefix(mid, "_m") && !strings.has_prefix(mid, "_a")) do continue
						all_digits := true
						for bi in 2 ..< len(mid) {
							if mid[bi] < '0' || mid[bi] > '9' {
								all_digits = false
								break
							}
						}
						if !all_digits do continue
						part_src := strings.concatenate({src_dir, "/", fe.name}, context.temp_allocator)
						part_dst := strings.concatenate({dst_dir, "/", dst_stem, mid, ".bin"}, context.temp_allocator)
						if !_copy_file(part_src, part_dst) {
							os.close(fdh)
							return false
						}
						copied += 1
					}
				}
				os.close(fdh)
			}
		}

		out_entry := entry
		out_entry.path = rel_path
		out.assets[guid_str] = out_entry
	}

	// Prune any sub-asset entries whose owner asset was skipped (e.g. un-imported non-implicit
	// engine package model on an external-project full-catalog export).
	owner_paths := make(map[string]bool, len(out.assets), context.temp_allocator)
	for _, e in out.assets {
		if e.sub == 0 do owner_paths[e.path] = true
	}
	orphan_subs := make([dynamic]string, 0, 8, context.temp_allocator)
	for g, e in out.assets {
		if e.sub != 0 && !(e.path in owner_paths) {
			append(&orphan_subs, g)
		}
	}
	for g in orphan_subs do delete_key(&out.assets, g)

	// Copy any reachable non-catalog `.bodin` graphs (e.g. `scripts/` or non-`editor_only`
	// package graphs referenced by `VisualScriptRunner.graph_path`) into `data_dir`.
	for eb in extra_bodins {
		b_src := eb[0]
		b_rel := eb[1]
		if !_is_safe_rel_path(b_rel) do continue
		b_dst := strings.concatenate({data_dir, "/", b_rel}, context.temp_allocator)
		if !os.exists(b_dst) {
			if !_copy_file(b_src, b_dst) {
				fmt.eprintfln("[Catalog] export: cannot copy referenced bodin %s", b_src)
				return false
			}
			copied += 1
		}
	}

	catalog_path := strings.concatenate({data_dir, "/", CATALOG_FILENAME}, context.temp_allocator)
	if !save(&out, catalog_path) do return false
	fmt.printfln("[Catalog] exported %s (%d of %d assets, %d files)", data_dir, len(out.assets), len(src.assets), copied)
	return true
}

// The folder name whose contents always ship, for assets the game loads by
// path at runtime. Any depth: "assets/resources/x.png" and
// "assets/ui/resources/x.png" both qualify.
RESOURCES_DIR :: "resources"

// The set of guids to ship: the roots and everything reachable from them.
//
// An edge is found by HARVESTING guids from the asset's bytes: every serialized
// reference in this engine is the same hyphenated 36-character guid string, in
// scenes, prefabs, materials, animations and baked import settings alike, so
// one scan covers every asset type and a type that adds a reference field is
// covered without anyone touching this. The scan is deliberately dumb: it can
// only ship too much, never too little. A binary source (png, glb) matches
// nothing and is a leaf.
//
// A harvested string that is not a catalog key is skipped, not reported:
// scenes also carry component TYPE guids, which are not assets.
//
// Folders are catalog entries too, so each shipped asset's ancestor folders
// ship with it and the exported tree keeps the same shape.
//
// `boot_guid == ""` means no root, and the whole catalog ships.
@(private = "file")
_manifest_is_editor_only :: proc(manifest_path: string) -> bool {
	data, err := os.read_entire_file(manifest_path, context.temp_allocator)
	if err != nil do return false
	for raw_line in strings.split_lines(string(data), context.temp_allocator) {
		line := strings.trim_space(raw_line)
		if len(line) == 0 || line[0] == '#' do continue
		eq := strings.index_byte(line, '=')
		if eq <= 0 do continue
		k := strings.trim_space(line[:eq])
		v := strings.trim_space(line[eq + 1:])
		if strings.equal_fold(k, "editor_only") {
			return strings.equal_fold(v, "true") || v == "1"
		}
	}
	return false
}

@(private = "file")
_rel_path_is_editor_only_pkg :: proc(rel_path, root, fallback_root: string, cache: ^map[string]bool) -> bool {
	low := strings.to_lower(rel_path, context.temp_allocator)
	if !strings.has_prefix(low, "packages/") do return false
	rest := rel_path[len("packages/"):]
	slash := strings.index_byte(rest, '/')
	pkg_name := rest[:slash] if slash >= 0 else rest
	if pkg_name == "" do return false
	cache_key := strings.to_lower(pkg_name, context.temp_allocator)
	if cached, has := cache^[cache_key]; has do return cached
	is_ed := false
	if root != "" {
		if _manifest_is_editor_only(strings.concatenate({root, "/packages/", pkg_name, "/haati.plugin"}, context.temp_allocator)) {
			is_ed = true
		}
	}
	if !is_ed && fallback_root != "" {
		if _manifest_is_editor_only(strings.concatenate({fallback_root, "/packages/", pkg_name, "/haati.plugin"}, context.temp_allocator)) {
			is_ed = true
		}
	}
	if !is_ed && root == "" && fallback_root == "" {
		for base in ([?]string{"packages", "haati/packages"}) {
			if _manifest_is_editor_only(strings.concatenate({base, "/", pkg_name, "/haati.plugin"}, context.temp_allocator)) {
				is_ed = true
				break
			}
		}
	}
	cache^[cache_key] = is_ed
	return is_ed
}

@(private = "file")
_is_essentials_runtime_asset :: proc(rel_path: string) -> bool {
	low := strings.to_lower(rel_path, context.temp_allocator)
	return strings.has_prefix(low, "packages/essentials/") || strings.has_prefix(low, "haati/packages/essentials/")
}

@(private = "file")
_closure :: proc(
	src:                        ^File,
	boot_guid:                  string,
	root:                       string,
	fallback_root               := "",
	ed_only_cache:              ^map[string]bool = nil,
	include_all_project_scenes  := false,
) -> (ship: [dynamic]string, extra_bodins: [dynamic][2]string, ok: bool) {
	ship = make([dynamic]string, context.temp_allocator)
	extra_bodins = make([dynamic][2]string, context.temp_allocator)
	local_cache: map[string]bool
	cache_ptr := ed_only_cache
	if cache_ptr == nil {
		local_cache = make(map[string]bool, 16, context.temp_allocator)
		cache_ptr = &local_cache
	}

	// Repo-local full-catalog export (no boot_scene, no external project fallback):
	// ship everything except `editor_only = true` packages (e.g. `haati_demos`).
	if boot_guid == "" && fallback_root == "" {
		for guid_str, entry in src.assets {
			_, rel_p := _resolve_entry_src(root, fallback_root, entry.path)
			if _rel_path_is_editor_only_pkg(rel_p, root, fallback_root, cache_ptr) do continue
			if _is_shader_include_lib_path(rel_p) do continue
			append(&ship, guid_str)
		}
		return ship, extra_bodins, true
	}

	seen := make(map[string]bool, len(src.assets), context.temp_allocator)
	seen_bodins := make(map[string]bool, 16, context.temp_allocator)
	push :: proc(ship: ^[dynamic]string, seen: ^map[string]bool, guid_str: string) {
		if guid_str in seen do return
		seen[guid_str] = true
		append(ship, guid_str)
	}

	path_to_guid := make(map[string]string, len(src.assets), context.temp_allocator)
	for guid_str, entry in src.assets do if entry.sub == 0 do path_to_guid[entry.path] = guid_str

	if boot_guid != "" {
		push(&ship, &seen, boot_guid)
		for guid_str, entry in src.assets {
			_, rel_p := _resolve_entry_src(root, fallback_root, entry.path)
			if _rel_path_is_editor_only_pkg(rel_p, root, fallback_root, cache_ptr) do continue
			if _is_shader_include_lib_path(rel_p) do continue
			is_proj_scene := include_all_project_scenes &&
				!strings.has_prefix(strings.to_lower(rel_p, context.temp_allocator), "packages/") &&
				strings.has_suffix(strings.to_lower(rel_p, context.temp_allocator), ".scene")
			if _under_resources(rel_p) || _is_essentials_runtime_asset(rel_p) || is_implicit_runtime_asset(rel_p) || is_proj_scene {
				push(&ship, &seen, guid_str)
			}
		}
	} else {
		// External-project full-catalog export (`boot_guid == "" && fallback_root != ""`):
		// seed all project-owned assets + `packages/essentials/*` + implicit runtime defaults,
		// then BFS-harvest any additional non-`editor_only` package assets referenced by the project.
		for guid_str, entry in src.assets {
			_, rel_p := _resolve_entry_src(root, fallback_root, entry.path)
			if _rel_path_is_editor_only_pkg(rel_p, root, fallback_root, cache_ptr) do continue
			if _is_shader_include_lib_path(rel_p) do continue
			if !strings.has_prefix(rel_p, "packages/") || _is_essentials_runtime_asset(rel_p) || is_implicit_runtime_asset(rel_p) {
				push(&ship, &seen, guid_str)
			}
		}
	}

	// Breadth-first over `ship` itself: it grows while it is walked.
	for i := 0; i < len(ship); i += 1 {
		entry := src.assets[ship[i]]
		if entry.sub != 0 {
			// A referenced clip ships its owner, whose files hold the data.
			if g, has := path_to_guid[entry.path]; has do push(&ship, &seen, g)
			continue
		}
		src_path, rel_p := _resolve_entry_src(root, fallback_root, entry.path)
		if _rel_path_is_editor_only_pkg(rel_p, root, fallback_root, cache_ptr) do continue
		if !os.is_dir(src_path) {
			data, read_err := os.read_entire_file(src_path, context.temp_allocator)
			if read_err != nil {
				fmt.eprintfln("[Catalog] export: cannot read %s", src_path)
				return ship, extra_bodins, false
			}
			_harvest_guids(string(data), src, &ship, &seen)
			_harvest_bodin_refs(string(data), root, fallback_root, cache_ptr, &path_to_guid, src, &ship, &seen, &seen_bodins, &extra_bodins, 0)
		}
		_harvest_guids(entry.settings, src, &ship, &seen)
	}

	// Ancestor folders of everything shipped (excluding `editor_only` packages).
	for i := 0; i < len(ship); i += 1 {
		dir := src.assets[ship[i]].path
		for {
			slash := strings.last_index_byte(dir, '/')
			if slash < 0 do break
			dir = dir[:slash]
			if g, has := path_to_guid[dir]; has do push(&ship, &seen, g)
		}
	}
	return ship, extra_bodins, true
}

@(private = "file")
_under_resources :: proc(path: string) -> bool {
	for seg in strings.split(path, "/", context.temp_allocator) {
		if seg == RESOURCES_DIR do return true
	}
	return false
}

// Shader include libraries (`shaders/lib/*.glsl`, `mat_lib/*.glsl`) are inlined by `glslc`
// into parent shaders at import time and never compile into standalone SPIR-V artifacts.
@(private = "file")
_is_shader_include_lib_path :: proc(path: string) -> bool {
	norm, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	low := strings.to_lower(norm, context.temp_allocator)
	if !strings.has_suffix(low, ".glsl") do return false
	return strings.contains(low, "/shaders/lib/") || strings.has_prefix(low, "shaders/lib/") ||
	       strings.contains(low, "/mat_lib/") || strings.has_prefix(low, "mat_lib/")
}

// Extensions whose standalone runtime loaders read compiled artifacts exclusively.
// Exporting them without `entry.artifact` would ship raw unusable sources in `.pak`.
@(private = "file")
_requires_compiled_artifact :: proc(path: string) -> bool {
	if _is_shader_include_lib_path(path) do return false
	low := strings.to_lower(path, context.temp_allocator)
	for ext in ([?]string{
		".png", ".jpg", ".jpeg", ".bmp", ".dds",
		".glb", ".gltf",
		".glsl",
		".wav", ".ogg", ".mp3", ".flac",
		".ttf", ".otf",
	}) {
		if strings.has_suffix(low, ext) do return true
	}
	return false
}

// Implicit engine runtime defaults (solid UI panel white texture, default SDF font/shader,
// and `.mhpose` hand poses) that scenes may reference only implicitly at runtime.
is_implicit_runtime_asset :: proc(path: string) -> bool {
	norm, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	low := strings.to_lower(norm, context.temp_allocator)
	if strings.has_suffix(low, ".mhpose") do return true
	if strings.has_suffix(low, "packages/haati_ui/assets/white.png") do return true
	if strings.has_suffix(low, "packages/text/assets/roboto-medium.ttf") do return true
	if strings.has_suffix(low, "packages/text/assets/materials/textsdf.mat") do return true
	if strings.has_suffix(low, "packages/text/assets/shaders/text_sdf.glsl") do return true
	return false
}

GUID_LEN :: 36

@(private = "file")
_harvest_binary_guid16 :: proc(raw: []u8, src: ^File, ship: ^[dynamic]string, seen: ^map[string]bool) {
	if len(raw) < 16 do return
	all_zero := true
	for b in raw[:16] {
		if b != 0 { all_zero = false; break }
	}
	if all_zero do return
	hex := "0123456789abcdef"
	buf: [GUID_LEN]u8
	out_i := 0
	for b, bi in raw[:16] {
		if bi == 4 || bi == 6 || bi == 8 || bi == 10 {
			buf[out_i] = '-'
			out_i += 1
		}
		buf[out_i] = hex[b >> 4]
		buf[out_i + 1] = hex[b & 0x0F]
		out_i += 2
	}
	gs := string(buf[:])
	if _, has := src.assets[gs]; has {
		if gs not_in seen {
			owned := strings.clone(gs, ship.allocator)
			seen[owned] = true
			append(ship, owned)
		}
	}
}

// Appends every catalog guid that appears in `text` as a 8-4-4-4-12 hex
// string, plus binary `[16]u8` GUIDs from `.fmesh` (`FKMH`) binary headers.
// Guids are written lowercase everywhere (core:encoding/uuid), so the
// match is exact.
@(private = "file")
_harvest_guids :: proc(text: string, src: ^File, ship: ^[dynamic]string, seen: ^map[string]bool) {
	raw := transmute([]u8)text
	// Binary `.fmesh` header (`CSG_Faker_Binary_Archetype` #packed):
	// [0..4]="FKMH", [4..8]=version, [8..24]=mesh_guid, [24..40]=material_guid, [104..120]=cut_material_guid (v5+).
	if len(raw) >= 96 && raw[0] == 'F' && raw[1] == 'K' && raw[2] == 'M' && raw[3] == 'H' {
		ver, ok_v := endian.get_u32(raw[4:8], .Little)
		if ok_v && ver >= 4 {
			_harvest_binary_guid16(raw[8:24], src, ship, seen)
			_harvest_binary_guid16(raw[24:40], src, ship, seen)
			if ver >= 5 && len(raw) >= 120 {
				_harvest_binary_guid16(raw[104:120], src, ship, seen)
			}
		}
	}
	if len(text) < GUID_LEN do return
	for i := 0; i + GUID_LEN <= len(text); i += 1 {
		if !_is_guid(text[i:i + GUID_LEN]) do continue
		if _, has := src.assets[text[i:i + GUID_LEN]]; has {
			if text[i:i + GUID_LEN] not_in seen {
				seen[text[i:i + GUID_LEN]] = true
				append(ship, text[i:i + GUID_LEN])
			}
		}
		i += GUID_LEN - 1
	}
}

// Harvests `.bodin` path strings embedded in scenes/assets (e.g. `VisualScriptRunner.graph_path`),
// adds catalog-tracked `.bodin` entries to `ship`, and recursively scans referenced `.bodin` files
// (whose v3 string pool is uncompressed UTF-8) so assets referenced only inside Blueprints ship too.
@(private = "file")
_harvest_bodin_refs :: proc(
	text:          string,
	root:          string,
	fallback_root: string,
	cache_ptr:     ^map[string]bool,
	path_to_guid:  ^map[string]string,
	src:           ^File,
	ship:          ^[dynamic]string,
	seen:          ^map[string]bool,
	seen_bodins:   ^map[string]bool,
	extra_bodins:  ^[dynamic][2]string,
	depth:         int,
) {
	if depth >= 8 || len(text) < 7 do return
	_is_path_ch :: #force_inline proc(c: u8) -> bool {
		return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
		       c == '/' || c == '\\' || c == '_' || c == '-' || c == '.' || c == ' '
	}
	_try_bodin_rel :: proc(
		rel_in:        string,
		root:          string,
		fallback_root: string,
		cache_ptr:     ^map[string]bool,
		path_to_guid:  ^map[string]string,
		src:           ^File,
		ship:          ^[dynamic]string,
		seen:          ^map[string]bool,
		seen_bodins:   ^map[string]bool,
		extra_bodins:  ^[dynamic][2]string,
		depth:         int,
	) -> bool {
		norm := strings.trim_left(rel_in, "/")
		for strings.has_prefix(norm, "./") do norm = norm[2:]
		if len(norm) <= 6 || !_is_safe_rel_path(norm) do return false
		if _rel_path_is_editor_only_pkg(norm, root, fallback_root, cache_ptr) do return false
		if g, has := path_to_guid^[norm]; has {
			if g not_in seen {
				seen^[g] = true
				append(ship, g)
			}
			return true
		}
		if norm in seen_bodins do return true
		b_src, b_rel := _resolve_entry_src(root, fallback_root, norm)
		if !_is_safe_rel_path(b_rel) || _rel_path_is_editor_only_pkg(b_rel, root, fallback_root, cache_ptr) do return false
		if !os.is_file(b_src) do return false
		seen_bodins^[norm] = true
		seen_bodins^[b_rel] = true
		append(extra_bodins, [2]string{b_src, b_rel})
		if bdata, berr := os.read_entire_file(b_src, context.temp_allocator); berr == nil {
			_harvest_guids(string(bdata), src, ship, seen)
			_harvest_bodin_refs(string(bdata), root, fallback_root, cache_ptr, path_to_guid, src, ship, seen, seen_bodins, extra_bodins, depth + 1)
		}
		return true
	}

	raw := transmute([]u8)text
	for i := 0; i + 6 <= len(raw); i += 1 {
		if raw[i] != '.' do continue
		if !((raw[i+1] == 'b' || raw[i+1] == 'B') &&
		     (raw[i+2] == 'o' || raw[i+2] == 'O') &&
		     (raw[i+3] == 'd' || raw[i+3] == 'D') &&
		     (raw[i+4] == 'i' || raw[i+4] == 'I') &&
		     (raw[i+5] == 'n' || raw[i+5] == 'N')) {
			continue
		}
		end := i + 6
		if end < len(raw) && ((raw[end] >= 'a' && raw[end] <= 'z') || (raw[end] >= 'A' && raw[end] <= 'Z') || (raw[end] >= '0' && raw[end] <= '9') || raw[end] == '_') {
			continue
		}
		start := i
		for start > 0 && _is_path_ch(raw[start - 1]) {
			start -= 1
		}
		cand := strings.trim_space(text[start:end])
		if len(cand) <= 6 do continue
		norm, _ := strings.replace_all(cand, "\\", "/", context.temp_allocator)
		if _try_bodin_rel(norm, root, fallback_root, cache_ptr, path_to_guid, src, ship, seen, seen_bodins, extra_bodins, depth) {
			continue
		}
		// Binary TLV strings may be preceded by an ASCII-range u32 length byte; strip to known roots.
		for pfx in ([?]string{"assets/", "packages/", "scripts/", "haati/"}) {
			if idx := strings.index(norm, pfx); idx > 0 {
				if _try_bodin_rel(norm[idx:], root, fallback_root, cache_ptr, path_to_guid, src, ship, seen, seen_bodins, extra_bodins, depth) {
					break
				}
			}
		}
	}
}

@(private = "file")
_is_guid :: proc(s: string) -> bool {
	for c, i in transmute([]byte)s {
		switch i {
		case 8, 13, 18, 23:
			if c != '-' do return false
		case:
			if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') do return false
		}
	}
	return true
}

// Create every missing parent segment of a FILE path — os.make_directory is
// non-recursive. Uses temp normalization so Windows `\` paths work and never leak.
ensure_parent_dirs :: proc(path: string) {
	norm, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	last_sep := strings.last_index_byte(norm, '/')
	if last_sep <= 0 do return
	dir := norm[:last_sep]
	for i := 0; i <= len(dir); i += 1 {
		if i == len(dir) || dir[i] == '/' {
			if i == 2 && dir[1] == ':' do continue // skip Windows drive letter `C:`
			if i > 0 do os.make_directory(dir[:i])
		}
	}
}

@(private = "file")
_rooted :: proc(root, path: string) -> string {
	if root == "" do return path
	return strings.concatenate({root, "/", path}, context.temp_allocator)
}

@(private = "file")
_resolve_entry_src :: proc(root, fallback_root, entry_path: string) -> (disk_path, rel_path: string) {
	norm, _ := strings.replace_all(entry_path, "\\", "/", context.temp_allocator)
	for strings.has_prefix(norm, "./") do norm = norm[2:]
	norm = strings.trim_left(norm, "/")

	if idx := strings.index(norm, "/haati/packages/"); idx >= 0 {
		rel_path = norm[idx + len("/haati/"):]
		if os.exists(entry_path) || os.is_dir(entry_path) {
			disk_path = entry_path
		} else if fb := _rooted(fallback_root, rel_path); fallback_root != "" && (os.exists(fb) || os.is_dir(fb)) {
			disk_path = fb
		} else {
			disk_path = _rooted(root, rel_path)
		}
		return
	}

	rel_path = norm
	primary := _rooted(root, rel_path)
	if fallback_root != "" && !os.exists(primary) && !os.is_dir(primary) {
		fb := _rooted(fallback_root, rel_path)
		if os.exists(fb) || os.is_dir(fb) {
			return fb, rel_path
		}
	}
	return primary, rel_path
}

// os.remove takes an empty dir, so the tree is walked bottom-up.
// Never recurses into symlinks or Windows NTFS junctions (lstat .Symlink).
@(private = "file")
_remove_tree :: proc(path: string) -> bool {
	p := path
	for len(p) > 1 && (p[len(p) - 1] == '/' || p[len(p) - 1] == '\\') {
		when ODIN_OS == .Windows {
			if len(p) == 3 && p[1] == ':' do break
		}
		p = p[:len(p) - 1]
	}
	if p == "" do return false
	if linfo, lerr := os.lstat(p, context.temp_allocator); lerr == nil && linfo.type == .Symlink {
		return os.remove(p) == nil
	}
	if !os.is_dir(p) do return os.remove(p) == nil
	handle, oerr := os.open(p)
	if oerr != nil do return false
	entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
	os.close(handle)
	if rerr != nil do return false
	for e in entries {
		if !_remove_tree(strings.concatenate({p, "/", e.name}, context.temp_allocator)) do return false
	}
	return os.remove(p) == nil
}

@(private = "file")
_copy_file :: proc(src, dst: string) -> bool {
	data, read_err := os.read_entire_file(src, context.temp_allocator)
	if read_err != nil do return false
	ensure_parent_dirs(dst)
	return os.write_entire_file(dst, data) == nil
}

@(private = "file")
_sort_dir_entries :: proc(entries: []os.File_Info) {
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})
}

@(private = "file")
_copy_dir_files :: proc(src_dir, dst_dir: string) -> bool {
	if !os.is_dir(src_dir) do return true
	handle, err := os.open(src_dir)
	if err != nil do return false
	entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
	os.close(handle)
	if rerr != nil do return false
	_sort_dir_entries(entries)

	_ = os.make_directory_all(dst_dir)
	for e in entries {
		if e.type == .Symlink do continue
		src_path := strings.concatenate({src_dir, "/", e.name}, context.temp_allocator)
		dst_path := strings.concatenate({dst_dir, "/", e.name}, context.temp_allocator)
		if e.type == .Directory {
			if !_copy_dir_files(src_path, dst_path) do return false
		} else if os.is_file(src_path) {
			if !_copy_file(src_path, dst_path) do return false
		}
	}
	return true
}

@(private = "file")
_stage_runtime_scripts :: proc(cur_dir, rel_prefix, data_dir: string) -> bool {
	handle, err := os.open(cur_dir)
	if err != nil {
		fmt.eprintfln("[Catalog] failed to open %s: %v", cur_dir, err)
		return false
	}
	entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
	os.close(handle)
	if rerr != nil {
		fmt.eprintfln("[Catalog] failed to read %s: %v", cur_dir, rerr)
		return false
	}
	_sort_dir_entries(entries)

	for e in entries {
		if strings.has_prefix(e.name, ".") || e.type == .Symlink do continue
		rel := rel_prefix == "" ? e.name : strings.concatenate({rel_prefix, "/", e.name}, context.temp_allocator)
		src_path := strings.concatenate({cur_dir, "/", e.name}, context.temp_allocator)
		if e.type == .Directory {
			if rel_prefix == "" {
				switch e.name {
				case "library", "builds", "UserSettings", "logs",
				     "engine", "editor", "engine_editor", "prebuild", "tests", "packages", "external", "hot_scripts":
					continue
				}
			}
			if !_stage_runtime_scripts(src_path, rel, data_dir) do return false
		} else if os.is_file(src_path) && (strings.has_suffix(e.name, ".bodin") || strings.has_suffix(e.name, ".mhpose") || rel == "input_actions/input_actions.odin") {
			dst_path := strings.concatenate({data_dir, "/", rel}, context.temp_allocator)
			if !os.exists(dst_path) && !_copy_file(src_path, dst_path) {
				fmt.eprintfln("[Catalog] failed to stage runtime file %s", src_path)
				return false
			}
		}
	}
	return true
}

// Extracts a top-level string field (e.g. `"icon"` or `"main_scene"`) from a `haati.project`
// manifest (supports both JSON `"key": "val"` and Haati-KV `key = "val"` without `core:encoding/json`).
extract_manifest_string_field :: proc(manifest_text: string, key: string) -> string {
	quoted_k := strings.concatenate({"\"", key, "\""}, context.temp_allocator)
	if idx := strings.index(manifest_text, quoted_k); idx >= 0 {
		rest := manifest_text[idx + len(quoted_k):]
		if colon := strings.index_byte(rest, ':'); colon >= 0 {
			rest = strings.trim_space(rest[colon + 1:])
			if len(rest) >= 2 && rest[0] == '"' {
				if end := strings.index_byte(rest[1:], '"'); end >= 0 {
					return strings.trim_space(rest[1:1 + end])
				}
			}
		}
	}
	if kv, ok := kv_parse_flat(manifest_text, context.temp_allocator); ok {
		return strings.trim_space(kv[key] or_else "")
	}
	return ""
}

@(private = "file")
_extract_manifest_icon_rel :: proc(manifest_text: string) -> string {
	return extract_manifest_string_field(manifest_text, "icon")
}

@(private = "file")
_is_editor_only_settings_file :: proc(name: string) -> bool {
	switch name {
	case "editor_&_appearance.json", "code_&_script_ide.json", "file_explorer.json", "editor_visuals.json", "mcp.json", "project_overrides.json":
		return true
	}
	return false
}

// Stages non-catalog runtime files needed by standalone / `haati app` / `.pak` runs:
// `ProjectSettings/` (merging authoritative Tier-2 `UserSettings/EngineSettings/*.json`
// with project-specific `ProjectSettings/project_overrides.json` + project-only files),
// `haati.project` (+ custom window icon when external project), `.bodin` graphs,
// `.mhpose` hand poses, and `input_actions/input_actions.odin`.
stage_runtime_extras :: proc(src_root, data_dir: string, is_external_project: bool, engine_settings_dir: string = "UserSettings/EngineSettings") -> bool {
	root := src_root != "" ? src_root : "haati"
	proj_ps := strings.concatenate({root, "/ProjectSettings"}, context.temp_allocator)
	dst_ps  := strings.concatenate({data_dir, "/ProjectSettings"}, context.temp_allocator)
	// 1. Copy project-local `ProjectSettings/` first (preserves `project_overrides.json` and any
	//    project-only settings files that do not have a Tier-2 engine file).
	if os.is_dir(proj_ps) {
		if !_copy_dir_files(proj_ps, dst_ps) {
			fmt.eprintln("[Catalog] failed to copy ProjectSettings")
			return false
		}
	}
	// 2. Overlay authoritative Tier-2 Engine Settings (`UserSettings/EngineSettings/*.json`, skipping
	//    subdirectories like `_defaults_backdrop` and editor-only UI tabs) so standalone builds of any
	//    project receive up-to-date Tier-2 values while `project_settings_load` applies Tier-3 `[P]`
	//    field overrides from `ProjectSettings/project_overrides.json` on top at runtime!
	if engine_settings_dir != "" && os.is_dir(engine_settings_dir) {
		if eh, eerr := os.open(engine_settings_dir); eerr == nil {
			entries, rerr := os.read_dir(eh, -1, context.temp_allocator)
			os.close(eh)
			if rerr == nil {
				_sort_dir_entries(entries)
				_ = os.make_directory_all(dst_ps)
				for e in entries {
					if e.type == .Directory || e.type == .Symlink do continue
					if !strings.has_suffix(e.name, ".json") || _is_editor_only_settings_file(e.name) do continue
					src_f := strings.concatenate({engine_settings_dir, "/", e.name}, context.temp_allocator)
					dst_f := strings.concatenate({dst_ps, "/", e.name}, context.temp_allocator)
					if os.is_file(src_f) && !_copy_file(src_f, dst_f) {
						fmt.eprintfln("[Catalog] failed to stage Tier-2 setting %s", src_f)
						return false
					}
				}
			}
		}
	}
	if is_external_project {
		manifest_src := strings.concatenate({root, "/haati.project"}, context.temp_allocator)
		if os.is_file(manifest_src) {
			mdata, merr := os.read_entire_file(manifest_src, context.temp_allocator)
			if merr != nil {
				fmt.eprintfln("[Catalog] failed to read %s: %v", manifest_src, merr)
				return false
			}
			manifest_dst := strings.concatenate({data_dir, "/haati.project"}, context.temp_allocator)
			ensure_parent_dirs(manifest_dst)
			if os.write_entire_file(manifest_dst, mdata) != nil {
				fmt.eprintfln("[Catalog] failed to write %s", manifest_dst)
				return false
			}
			icon_rel := _extract_manifest_icon_rel(string(mdata))
			if icon_rel != "" && !strings.contains(icon_rel, "..") {
				norm_rel, _ := strings.replace_all(icon_rel, "\\", "/", context.temp_allocator)
				norm_rel = strings.trim_left(norm_rel, "/")
				icon_src := strings.concatenate({root, "/", norm_rel}, context.temp_allocator)
				icon_dst := strings.concatenate({data_dir, "/", norm_rel}, context.temp_allocator)
				if os.is_file(icon_src) && !os.exists(icon_dst) {
					_ = _copy_file(icon_src, icon_dst)
				}
			}
		}
	}
	return _stage_runtime_scripts(root, "", data_dir)
}
