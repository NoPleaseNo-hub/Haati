package adversarial_tests

// =============================================================================
// Boot Performance, Stripped Font & Binary Cache Adversarial Tests
// =============================================================================
// Verifies:
//   1. `MaterialSymbolsOutlined.ttf` stripped of unused OpenType variable tables
//      stays < 2 MB while preserving valid SFNT parsing and every `ICON_MD_*`
//      glyph defined in `haati/editor/icons/material_icons.odin` (plus `\ue90f`).
//   2. Binary `AssetDB` (`HTADB001`) + `Artifact_Index` (`HTIDX001`) save/load
//      roundtrip parity across GUIDs, file stamps, sub-assets, `root_info`, and
//      TypeGUID-keyed `assets_by_type`.
//   3. Binary `Proc_Catalog` (`HTPCAT01`) save/load roundtrip parity, 0ms
//      deferred static bank readiness, and fingerprint mismatch rejection.

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import stbtt "vendor:stb/truetype"

import engine "haati:engine"
import common "haati:tests/common"

@(test)
test_stripped_material_symbols_font_has_all_icons :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	eng_r := engine.engine_root(context.temp_allocator)
	ttf_path, _ := filepath.join({eng_r, "haati", "external", "fonts", "material", "MaterialSymbolsOutlined.ttf"}, context.temp_allocator)
	ttf_bytes, ttf_err := os.read_entire_file(ttf_path, context.temp_allocator)
	testing.expect(t, ttf_err == nil && len(ttf_bytes) > 0, "MaterialSymbolsOutlined.ttf must be readable")
	testing.expectf(t, len(ttf_bytes) < 2 * 1024 * 1024, "stripped MaterialSymbolsOutlined.ttf must be < 2 MB (got %d bytes)", len(ttf_bytes))
	if ttf_err != nil || len(ttf_bytes) == 0 do return

	fi: stbtt.fontinfo
	testing.expect(t, bool(stbtt.InitFont(&fi, raw_data(ttf_bytes), 0)), "stbtt.InitFont must succeed on stripped MaterialSymbolsOutlined.ttf")

	icons_path, _ := filepath.join({eng_r, "haati", "editor", "icons", "material_icons.odin"}, context.temp_allocator)
	icons_src, icons_err := os.read_entire_file(icons_path, context.temp_allocator)
	testing.expect(t, icons_err == nil && len(icons_src) > 0, "material_icons.odin must be readable")

	src_str := string(icons_src)
	checked := 0
	for i := 0; i + 6 <= len(src_str); i += 1 {
		if src_str[i] == '\\' && src_str[i + 1] == 'u' {
			hex := src_str[i + 2 : i + 6]
			if val, ok := strconv.parse_u64_of_base(hex, 16); ok && val > 0 {
				glyph := stbtt.FindGlyphIndex(&fi, rune(val))
				testing.expectf(t, glyph != 0, "stripped Material font missing icon codepoint U+%04X", val)
				checked += 1
			}
		}
	}
	testing.expectf(t, checked >= 200, "must validate >= 200 ICON_MD_* codepoints (checked %d)", checked)
	testing.expect(t, stbtt.FindGlyphIndex(&fi, '\ue90f') != 0, "lightbulb gizmo icon U+E90F must resolve in stripped font")
}

@(test)
test_binary_asset_db_and_artifact_index_caches_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	defer {
		engine.asset_db_shutdown()
		common.teardown(tc)
	}

	base_tmp, _ := os.temp_directory(context.temp_allocator)
	tmp_dir, _ := filepath.join({base_tmp, fmt.tprintf("_haati_adv_cache_rt_%d", os.get_pid())}, context.temp_allocator)
	_ = os.make_directory_all(tmp_dir)
	defer common.remove_tree(tmp_dir)

	adb_bin, _ := filepath.join({tmp_dir, "asset_db_test.bin"}, context.temp_allocator)
	idx_bin, _ := filepath.join({tmp_dir, "artifact_db_test.bin"}, context.temp_allocator)

	// Populate AssetDB with file stamps, GUIDs, a sub-asset, scene root info, and root component index.
	engine.asset_db_init("assets_rt_virtual")
	hero_guid := engine.Asset_GUID{0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x47, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x01}
	sub_guid  := engine.Asset_GUID{0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x47, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x02}
	base_guid := engine.Asset_GUID{0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x47, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x03}

	hero_path := "assets/meshes/test_hero.glb"
	db_alloc := runtime.default_allocator()
	engine.asset_db.guid_to_path[uuid.Identifier(hero_guid)] = strings.clone(hero_path, db_alloc)
	engine.asset_db.path_to_guid[engine.asset_db.guid_to_path[uuid.Identifier(hero_guid)]] = uuid.Identifier(hero_guid)
	engine.asset_db.file_state[strings.clone(hero_path, db_alloc)] = engine.Asset_File_Stamp{
		mtime      = time.Time{_nsec = 123456789},
		size       = 4096,
		meta_mtime = time.Time{_nsec = 987654321},
		meta_size  = 512,
	}
	if engine.asset_db.subs == nil {
		engine.asset_db.subs = make(map[uuid.Identifier]engine.Sub_Asset_Ref, db_alloc)
	}
	engine.asset_db.guid_to_path[uuid.Identifier(sub_guid)] = strings.clone(hero_path, db_alloc)
	engine.asset_db.subs[uuid.Identifier(sub_guid)] = engine.Sub_Asset_Ref{
		owner = hero_guid,
		id    = 77,
		kind  = "motion",
	}
	engine.asset_db.root_info[hero_guid] = engine.Asset_Root_Info{
		root_local_id = 1001,
		root_name     = strings.clone("TestHeroRoot", db_alloc),
		is_variant    = true,
		base_prefab   = base_guid,
	}
	arr := make([dynamic]engine.PPtr, db_alloc)
	append(&arr, engine.PPtr{local_id = 1001, guid = hero_guid})
	engine.asset_db.assets_by_type[.Transform] = arr

	testing.expect(t, engine.asset_db_save_binary_cache(adb_bin), "asset_db_save_binary_cache must succeed")

	engine.asset_db_shutdown()
	testing.expect(t, engine.asset_db_init_cached("assets_rt_virtual", adb_bin), "asset_db_init_cached must hit warm binary cache")

	got_path, ok_path := engine.asset_db_get_path(uuid.Identifier(hero_guid))
	testing.expect(t, ok_path && got_path == hero_path, "HTADB001 must restore guid -> path")
	got_stamp, ok_stamp := engine.asset_db_get_stamp(hero_path)
	testing.expect(t, ok_stamp && got_stamp.size == 4096 && got_stamp.meta_size == 512, "HTADB001 must restore file stamps")
	got_sub, ok_sub := engine.asset_db_get_sub(sub_guid)
	testing.expect(t, ok_sub && got_sub.owner == hero_guid && got_sub.id == 77 && got_sub.kind == "motion", "HTADB001 must restore sub-assets")
	got_ri, ok_ri := engine.asset_db_get_root_info(hero_guid)
	testing.expect(t, ok_ri && got_ri.root_name == "TestHeroRoot" && got_ri.is_variant && got_ri.base_prefab == base_guid, "HTADB001 must restore root_info")
	pptrs := engine.asset_db_assets_with_root_type(.Transform)
	testing.expect(t, len(pptrs) == 1 && pptrs[0].guid == hero_guid && pptrs[0].local_id == 1001, "HTADB001 must restore TypeGUID-keyed assets_by_type")

	// Verify HTIDX001 binary save/load roundtrip.
	art_key := "0123456789abcdef0123456789abcdef"
	engine._artifact_index_seed(uuid.Identifier(hero_guid), art_key)
	testing.expect(t, engine.artifact_index_save_binary(idx_bin), "artifact_index_save_binary must succeed")
	testing.expect(t, engine.artifact_index_load_binary(idx_bin), "artifact_index_load_binary must succeed")
}

@(test)
test_binary_proc_catalog_cache_roundtrip_and_fingerprint :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	engine.proc_catalog_init_deferred()
	defer engine.proc_catalog_shutdown()

	// Static `hot_api` catalog must be ready at 0ms even when AST indexing is deferred.
	snap := engine.proc_catalog_search_sync("", {}, 64, context.temp_allocator)
	testing.expectf(t, snap.total_entries >= 40, "deferred proc_catalog must still expose static hot_api bank immediately (got %d)", snap.total_entries)

	eng_r := engine.engine_root(context.temp_allocator)
	tmp_dir, _ := filepath.join({eng_r, "builds", fmt.tprintf("_adv_pcat_rt_%d", os.get_pid())}, context.temp_allocator)
	_ = os.make_directory_all(tmp_dir)
	defer _ = os.remove_all(tmp_dir)
	pcat_bin, _ := filepath.join({tmp_dir, "proc_catalog_test.bin"}, context.temp_allocator)

	sample_params := [1]engine.Proc_Catalog_Param{{
		name          = "offset",
		pin_type      = .Vec3,
		odin_type     = "[3]f32",
		default_vec3  = {1.5, 2.5, -3.0},
		default_bool  = true,
		default_f32   = 0.75,
	}}
	sample_results := [1]engine.Proc_Catalog_Param{{
		name      = "out",
		pin_type  = .Float,
		odin_type = "f32",
	}}
	entries := [1]engine.Proc_Catalog_Entry{{
		name         = "sample_fast_proc",
		import_alias = "hot",
		import_path  = "haati:engine/hot_api",
		package_name = "hot_api",
		category     = "Hot API / Test",
		source       = .Hot_API,
		rel_file     = "haati/engine/hot_api/hot_api.odin",
		line         = 42,
		doc          = "Test doc",
		sig          = "sample_fast_proc(offset: [3]f32) -> f32",
		is_pure      = true,
		params       = sample_params[:],
		results      = sample_results[:],
	}}

	fp := u64(0xCAFEBABE12345678)
	testing.expect(t, engine.proc_catalog_save_binary_cache(pcat_bin, fp, entries[:]), "proc_catalog_save_binary_cache must succeed")

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	ba := mem.dynamic_arena_allocator(&arena)

	loaded, loaded_pkgs, ok_hit := engine.proc_catalog_load_binary_cache(pcat_bin, fp, ba)
	_ = loaded_pkgs
	testing.expect(t, ok_hit && len(loaded) == 1, "HTPCAT01 must load back cleanly on matching fingerprint")
	if ok_hit && len(loaded) == 1 {
		testing.expect(t, loaded[0].name == "sample_fast_proc" && loaded[0].line == 42 && loaded[0].is_pure, "HTPCAT01 entry metadata must roundtrip")
		testing.expect(t, len(loaded[0].params) == 1 && loaded[0].params[0].default_vec3 == [3]f32{1.5, 2.5, -3.0}, "HTPCAT01 param defaults must roundtrip")
		testing.expect(t, len(loaded[0].results) == 1 && loaded[0].results[0].name == "out", "HTPCAT01 results must roundtrip")
	}

	_, _, ok_miss := engine.proc_catalog_load_binary_cache(pcat_bin, 0xDEAD0000BEEF, ba)
	testing.expect(t, !ok_miss, "HTPCAT01 must reject stale/mismatched fingerprint")
}
