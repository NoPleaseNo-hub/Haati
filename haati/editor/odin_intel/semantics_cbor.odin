package odin_intel

// =============================================================================
// ZERO-JSON COMPILER SEMANTICS STORE (`-export-semantics:cbor`) (`semantics_cbor.odin`)
// =============================================================================
// Directly consumes Odin's native binary CBOR semantic export via bundled
// `core:odin/tool-format` (`tf.unmarshal_semantics`, `tf.find_idents`).
// Provides 100% compiler-ground-truth entity resolution, types, struct byte
// layouts (`size`, `align`, field offsets), unused imports, inactive `when`
// branches, and exact cross-file references — ZERO JSON!

import "base:runtime"
import "core:mem/virtual"
import tf "core:odin/tool-format"
import "core:strings"
import "core:sync"

Resolved_Field_Layout :: struct {
	name:   string,
	offset: int,
}

Resolved_Attribute :: struct {
	name:  string,
	value: string,
}

Resolved_Entity :: struct {
	name:        string,
	kind:        tf.Entity_Kind,
	pkg:         string,
	def_file:    string, // Empty for compiler builtins
	def_offset:  int,
	type_str:    string,
	const_value: string,
	size:        int,
	align:       int,
	fields:      []Resolved_Field_Layout,
	attributes:  []Resolved_Attribute,
}

Semantic_Ref_Site :: struct {
	file:        string,
	offset:      int,
	is_def:      bool,
	doc_version: u64,
}

@(private = "file")
_Semantics_Export :: struct {
	arena:      virtual.Arena,
	semantics:  tf.Semantics,
	ref_count:  int,
	generation: u64,
}

@(private = "file")
_Semantics_File_Entry :: struct {
	export:      ^_Semantics_Export,
	exported:    ^tf.Exported_File,
	doc_version: u64,
}

Semantics_Store :: struct {
	mu:        sync.RW_Mutex,
	allocator: runtime.Allocator,
	files:     map[string]_Semantics_File_Entry, // keyed by `canonical_path_key`
	generation: u64,
}

@(private = "file")
_destroy_export :: proc(exp: ^_Semantics_Export, alloc: runtime.Allocator) {
	if exp == nil do return
	virtual.arena_destroy(&exp.arena)
	free(exp, alloc)
}

semantics_store_init :: proc(store: ^Semantics_Store, allocator := context.allocator) {
	if store == nil do return
	store.allocator = allocator
	store.files = make(map[string]_Semantics_File_Entry, 128, allocator)
	store.generation = 0
}

semantics_store_destroy :: proc(store: ^Semantics_Store) {
	if store == nil do return
	sync.rw_mutex_lock(&store.mu)
	defer sync.rw_mutex_unlock(&store.mu)
	for k, entry in store.files {
		if entry.export != nil {
			entry.export.ref_count -= 1
			if entry.export.ref_count <= 0 {
				_destroy_export(entry.export, store.allocator)
			}
		}
		delete(k, store.allocator)
	}
	delete(store.files)
	store.files = nil
}

// Loads a raw binary CBOR blob produced by `odin check -export-semantics:cbor -export-semantics-file:<path>`.
// `doc_versions` maps `canonical_path_key(path) -> version` of the checked unsaved buffers (optional).
// `path_remap` maps `canonical_path_key(staged_path) -> real_workspace_path` so mirrored/sandboxed
// checks still resolve directly under real workspace file paths (optional).
semantics_store_load_cbor :: proc(
	store:        ^Semantics_Store,
	cbor_bytes:   []u8,
	doc_versions: map[string]u64 = nil,
	path_remap:   map[string]string = nil,
) -> (loaded_files: int, ok: bool) {
	if store == nil || len(cbor_bytes) == 0 do return 0, false

	exp := new(_Semantics_Export, store.allocator)
	if virtual.arena_init_growing(&exp.arena) != nil {
		free(exp, store.allocator)
		return 0, false
	}

	arena_alloc := virtual.arena_allocator(&exp.arena)
	if uerr := tf.unmarshal_semantics(cbor_bytes, &exp.semantics, arena_alloc); uerr != nil {
		_destroy_export(exp, store.allocator)
		return 0, false
	}

	if path_remap != nil && len(path_remap) > 0 {
		for &f in exp.semantics.files {
			fk := canonical_path_key(f, context.temp_allocator)
			if mapped, has := path_remap[fk]; has && mapped != "" {
				f = strings.clone(mapped, arena_alloc)
			}
		}
	}

	sync.rw_mutex_lock(&store.mu)
	defer sync.rw_mutex_unlock(&store.mu)

	if store.files == nil {
		store.files = make(map[string]_Semantics_File_Entry, 128, store.allocator)
	}

	for &ef in exp.semantics.exported {
		if ef.file < 0 || ef.file >= len(exp.semantics.files) do continue
		fpath := exp.semantics.files[ef.file]
		key := canonical_path_key(fpath, context.temp_allocator)
		if key == "" do continue

		ver: u64 = 0
		if doc_versions != nil {
			ver = doc_versions[key]
		}

		// Increment `exp.ref_count` BEFORE releasing `existing.export` so duplicate
		// file entries within the same CBOR export (`existing.export == exp`) can
		// never decrement `exp.ref_count` to 0 and free `exp` mid-loop (UAF).
		exp.ref_count += 1
		if existing, has := &store.files[key]; has {
			old_exp := existing.export
			existing^ = _Semantics_File_Entry{
				export      = exp,
				exported    = &ef,
				doc_version = ver,
			}
			if old_exp != nil {
				old_exp.ref_count -= 1
				if old_exp.ref_count <= 0 {
					_destroy_export(old_exp, store.allocator)
				}
			}
		} else {
			store.files[strings.clone(key, store.allocator)] = _Semantics_File_Entry{
				export      = exp,
				exported    = &ef,
				doc_version = ver,
			}
		}
		loaded_files += 1
	}

	if exp.ref_count == 0 {
		_destroy_export(exp, store.allocator)
		return 0, false
	}
	store.generation += 1
	exp.generation = store.generation

	// Bound retained CBOR export arenas: evict file entries pinned to exports older
	// than the last 3 Stage-B generations so switching packages never leaks 5-20 MB arenas.
	MAX_RETAINED_GENS :: u64(3)
	if store.generation > MAX_RETAINED_GENS {
		cutoff := store.generation - MAX_RETAINED_GENS
		stale_keys := make([dynamic]string, 0, 16, context.temp_allocator)
		for k, e in store.files {
			if e.export != nil && e.export.generation < cutoff {
				append(&stale_keys, k)
			}
		}
		for sk in stale_keys {
			if old_entry, found := store.files[sk]; found {
				old_exp := old_entry.export
				delete_key(&store.files, sk)
				delete(sk, store.allocator)
				if old_exp != nil {
					old_exp.ref_count -= 1
					if old_exp.ref_count <= 0 {
						_destroy_export(old_exp, store.allocator)
					}
				}
			}
		}
	}
	return loaded_files, true
}

@(private = "file")
_clone_tf_entity :: proc(s: ^tf.Semantics, ent_idx: int, allocator: runtime.Allocator) -> (out: Resolved_Entity, ok: bool) {
	if s == nil || ent_idx < 0 || ent_idx >= len(s.entities) do return {}, false
	e := &s.entities[ent_idx]
	def_file := ""
	if e.file >= 0 && e.file < len(s.files) {
		def_file = strings.clone(s.files[e.file], allocator)
	}
	type_str := ""
	if e.type >= 0 && e.type < len(s.types) {
		type_str = strings.clone(s.types[e.type], allocator)
	}
	fields: []Resolved_Field_Layout = nil
	if len(e.fields) > 0 {
		fields = make([]Resolved_Field_Layout, len(e.fields), allocator)
		for fld, i in e.fields {
			fields[i] = Resolved_Field_Layout{
				name   = strings.clone(fld.name, allocator),
				offset = fld.offset,
			}
		}
	}
	attrs: []Resolved_Attribute = nil
	if len(e.attributes) > 0 {
		attrs = make([]Resolved_Attribute, len(e.attributes), allocator)
		for at, i in e.attributes {
			attrs[i] = Resolved_Attribute{
				name  = strings.clone(at.name, allocator),
				value = strings.clone(at.value, allocator),
			}
		}
	}
	return Resolved_Entity{
		name        = strings.clone(e.name, allocator),
		kind        = e.kind,
		pkg         = strings.clone(e.pkg, allocator),
		def_file    = def_file,
		def_offset  = e.offset,
		type_str    = type_str,
		const_value = strings.clone(e.value, allocator),
		size        = e.size,
		align       = e.align,
		fields      = fields,
		attributes  = attrs,
	}, true
}

semantics_store_generation :: proc(store: ^Semantics_Store) -> u64 {
	if store == nil do return 0
	sync.rw_mutex_shared_lock(&store.mu)
	defer sync.rw_mutex_shared_unlock(&store.mu)
	return store.generation
}

// Resolves the exact compiler entity referenced or defined at byte `offset` in `file_path`.
// When `doc_version > 0`, rejects stale CBOR entries whose captured `doc_version` does not match,
// and verifies the source identifier text still matches `ent.name` to prevent shifted-offset mismatches.
semantics_entity_at :: proc(
	store:       ^Semantics_Store,
	file_path:   string,
	src:         string,
	offset:      int,
	allocator   := context.temp_allocator,
	doc_version: u64 = 0,
) -> (entity: Resolved_Entity, ident_start: int, ok: bool) {
	if store == nil || file_path == "" do return {}, 0, false
	id_start, id_end, has_id := ident_bounds_at(src, offset)
	if !has_id do return {}, 0, false
	src_ident := src[id_start:id_end]

	key := canonical_path_key(file_path, context.temp_allocator)
	sync.rw_mutex_shared_lock(&store.mu)
	defer sync.rw_mutex_shared_unlock(&store.mu)

	entry, has_f := store.files[key]
	if !has_f || entry.export == nil || entry.exported == nil do return {}, 0, false
	if doc_version != 0 && entry.doc_version != doc_version {
		return {}, 0, false
	}

	s := &entry.export.semantics
	ef := entry.exported
	if uses := tf.find_idents(ef.uses, id_start); len(uses) > 0 {
		eidx := int(uses[0].entity)
		if eidx >= 0 && eidx < len(s.entities) && (s.entities[eidx].name == "" || s.entities[eidx].name == src_ident) {
			if ent, eok := _clone_tf_entity(s, eidx, allocator); eok {
				return ent, id_start, true
			}
		}
	}
	if defs := tf.find_idents(ef.definitions, id_start); len(defs) > 0 {
		eidx := int(defs[0].entity)
		if eidx >= 0 && eidx < len(s.entities) && (s.entities[eidx].name == "" || s.entities[eidx].name == src_ident) {
			if ent, eok := _clone_tf_entity(s, eidx, allocator); eok {
				return ent, id_start, true
			}
		}
	}
	return {}, 0, false
}

// Returns untaken `when` branch byte ranges for `file_path` (for semantic editor dimming).
semantics_inactive_ranges :: proc(
	store:     ^Semantics_Store,
	file_path: string,
	allocator := context.temp_allocator,
) -> []Byte_Span {
	if store == nil || file_path == "" do return nil
	key := canonical_path_key(file_path, context.temp_allocator)
	sync.rw_mutex_shared_lock(&store.mu)
	defer sync.rw_mutex_shared_unlock(&store.mu)

	entry, has_f := store.files[key]
	if !has_f || entry.exported == nil || len(entry.exported.inactive) < 2 do return nil
	cnt := len(entry.exported.inactive) / 2
	out := make([]Byte_Span, cnt, allocator)
	for i in 0 ..< cnt {
		out[i] = Byte_Span{
			start = int(entry.exported.inactive[i * 2]),
			end   = int(entry.exported.inactive[i * 2 + 1]),
		}
	}
	return out
}

// Returns 100% compiler-verified unused imports for `doc` (respecting untaken `when` branches!).
semantics_unused_imports :: proc(
	store:     ^Semantics_Store,
	doc:       ^Document,
	allocator := context.temp_allocator,
) -> (unused: []Import_Decl_Info, available: bool) {
	if store == nil || doc == nil || doc.path_key == "" do return nil, false
	sync.rw_mutex_shared_lock(&store.mu)
	defer sync.rw_mutex_shared_unlock(&store.mu)

	entry, has_f := store.files[doc.path_key]
	if !has_f || entry.export == nil || entry.exported == nil do return nil, false
	if doc.version != 0 && entry.doc_version != doc.version do return nil, false

	s := &entry.export.semantics
	ef := entry.exported
	used := make(map[string]bool, 16, context.temp_allocator)
	for i := 0; i + 1 < len(ef.uses); i += 2 {
		ei := int(ef.uses[i + 1])
		if ei >= 0 && ei < len(s.entities) && s.entities[ei].kind == .Import {
			used[s.entities[ei].name] = true
		}
	}

	res := make([dynamic]Import_Decl_Info, 0, len(doc.imports), allocator)
	imp_loop: for imp in doc.imports {
		if imp.alias == "_" || imp.is_using || used[imp.alias] do continue
		// Preserve imports referenced inside inactive `when` branches (other OS/arch targets)
		for i := 0; i + 1 < len(ef.inactive); i += 2 {
			a := clamp(int(ef.inactive[i]), 0, len(doc.src))
			b := clamp(int(ef.inactive[i + 1]), a, len(doc.src))
			if strings.contains(doc.src[a:b], imp.alias) {
				continue imp_loop
			}
		}
		append(&res, imp)
	}
	return res[:], true
}

// Finds compiler-exact cross-file uses and definitions matching `(def_file, def_offset)`.
semantics_find_references :: proc(
	store:      ^Semantics_Store,
	def_file:   string,
	def_offset: int,
	allocator  := context.temp_allocator,
) -> []Semantic_Ref_Site {
	if store == nil || def_file == "" do return nil
	target_key := canonical_path_key(def_file, context.temp_allocator)

	sync.rw_mutex_shared_lock(&store.mu)
	defer sync.rw_mutex_shared_unlock(&store.mu)

	out := make([dynamic]Semantic_Ref_Site, 0, 16, allocator)
	for _, entry in store.files {
		if entry.export == nil || entry.exported == nil do continue
		s := &entry.export.semantics
		ef := entry.exported
		if ef.file < 0 || ef.file >= len(s.files) do continue
		cur_file := s.files[ef.file]

		for i := 0; i + 1 < len(ef.definitions); i += 2 {
			ei := int(ef.definitions[i + 1])
			if ei < 0 || ei >= len(s.entities) do continue
			e := &s.entities[ei]
			if e.offset == def_offset && e.file >= 0 && e.file < len(s.files) {
				if canonical_path_key(s.files[e.file], context.temp_allocator) == target_key {
					append(&out, Semantic_Ref_Site{
						file        = strings.clone(cur_file, allocator),
						offset      = int(ef.definitions[i]),
						is_def      = true,
						doc_version = entry.doc_version,
					})
				}
			}
		}
		for i := 0; i + 1 < len(ef.uses); i += 2 {
			ei := int(ef.uses[i + 1])
			if ei < 0 || ei >= len(s.entities) do continue
			e := &s.entities[ei]
			if e.offset == def_offset && e.file >= 0 && e.file < len(s.files) {
				if canonical_path_key(s.files[e.file], context.temp_allocator) == target_key {
					append(&out, Semantic_Ref_Site{
						file        = strings.clone(cur_file, allocator),
						offset      = int(ef.uses[i]),
						is_def      = false,
						doc_version = entry.doc_version,
					})
				}
			}
		}
	}
	return out[:]
}
