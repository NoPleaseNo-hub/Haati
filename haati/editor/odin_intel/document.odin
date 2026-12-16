package odin_intel

// =============================================================================
// ARENA-BACKED ODIN AST DOCUMENT & WORKSPACE DOCUMENT STORE (`document.odin`)
// =============================================================================
// Modeled on OLS `documents.odin`: each open buffer owns a growing `virtual.Arena`
// for its `core:odin/parser` AST (reclaimed cleanly via `arena_free_all` on edit)
// plus a separate `symbol_arena` so cached symbol tables invalidate without reparsing.

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:strings"
import "core:sync"
import "haati:engine/core"

Document :: struct {
	path:          string,
	path_key:      string,
	package_name:  string,
	src:           string, // Owned by `ast_arena`
	version:       u64,
	ast_file:      ast.File,
	parse_ok:      bool,
	imports:       []Import_Decl_Info, // Owned by `ast_arena`
	syntax_errors: []Diagnostic,       // Owned by `ast_arena`
	ast_arena:     virtual.Arena,
	symbol_arena:  virtual.Arena,
}

@(private = "file")
_Doc_Parse_Collector :: struct {
	file:   string,
	errors: ^[dynamic]Diagnostic,
	alloc:  runtime.Allocator,
}

@(private = "file")
@(thread_local)
_tl_doc_err_ctx: ^_Doc_Parse_Collector

@(private = "file")
_doc_parse_err_cb :: proc(pos: tokenizer.Pos, msg_fmt: string, args: ..any) {
	ctx := _tl_doc_err_ctx
	if ctx == nil || ctx.errors == nil do return
	if len(ctx.errors^) >= 64 do return
	msg := fmt.aprintf(msg_fmt, ..args, allocator = ctx.alloc)
	append(ctx.errors, Diagnostic{
		file     = ctx.file,
		line     = max(pos.line, 1),
		col      = max(pos.column, 1),
		end_col  = max(pos.column + 1, 2),
		offset   = pos.offset,
		severity = .Error,
		message  = msg,
	})
}

@(private = "file")
_doc_parse_warn_cb :: proc(_pos: tokenizer.Pos, _msg_fmt: string, _args: ..any) {}

document_init :: proc(doc: ^Document, path: string, allocator := context.allocator) -> bool {
	if doc == nil do return false
	doc^ = {}
	if virtual.arena_init_growing(&doc.ast_arena) != nil do return false
	if virtual.arena_init_growing(&doc.symbol_arena) != nil {
		virtual.arena_destroy(&doc.ast_arena)
		return false
	}
	doc.path     = strings.clone(path, allocator)
	doc.path_key = canonical_path_key(path, allocator)
	return true
}

document_destroy :: proc(doc: ^Document, allocator := context.allocator) {
	if doc == nil do return
	if doc.path != ""     do delete(doc.path, allocator)
	if doc.path_key != "" do delete(doc.path_key, allocator)
	virtual.arena_destroy(&doc.symbol_arena)
	virtual.arena_destroy(&doc.ast_arena)
	doc^ = {}
}

document_invalidate_symbol_cache :: proc(doc: ^Document) {
	if doc == nil do return
	virtual.arena_free_all(&doc.symbol_arena)
}

MAX_PARSE_NESTING_DEPTH :: core.MAX_ODIN_PARSE_NESTING_DEPTH

// Guards recursive-descent `core:odin/parser` against stack exhaustion on maliciously nested brackets/parens.
exceeds_parse_nesting_depth :: proc(src: string, max_depth := MAX_PARSE_NESTING_DEPTH) -> bool {
	exceeded, _, _ := core.odin_exceeds_parse_nesting_depth(src, max_depth)
	return exceeded
}

// Reparses `src` into `doc.ast_arena`, refreshing `ast_file`, `imports`, and `syntax_errors`.
// Zero heap allocations escape `doc.ast_arena`.
document_update :: proc(doc: ^Document, src: string, version: u64 = 0) -> bool {
	if doc == nil do return false
	virtual.arena_free_all(&doc.symbol_arena)
	virtual.arena_free_all(&doc.ast_arena)

	aa := virtual.arena_allocator(&doc.ast_arena)
	doc.src     = strings.clone(src, aa)
	doc.version = version > 0 ? version : (doc.version + 1)

	errs := make([dynamic]Diagnostic, 0, 8, aa)
	err_ctx := _Doc_Parse_Collector{
		file   = doc.path,
		errors = &errs,
		alloc  = aa,
	}

	prev_ctx := _tl_doc_err_ctx
	_tl_doc_err_ctx = &err_ctx
	defer _tl_doc_err_ctx = prev_ctx

	prev_a := context.allocator
	context.allocator = aa
	defer context.allocator = prev_a

	doc.ast_file = ast.File{
		src      = doc.src,
		fullpath = doc.path,
	}
	if exceeds_parse_nesting_depth(doc.src) {
		doc.parse_ok = false
		doc.package_name = ""
		append(&errs, Diagnostic{
			file     = strings.clone(doc.path, aa),
			line     = 1,
			col      = 1,
			severity = .Error,
			message  = strings.clone("Nesting depth exceeded safe parse limit", aa),
		})
		doc.syntax_errors = errs[:]
		doc.imports = nil
		return false
	}
	p := parser.Parser{
		err   = _doc_parse_err_cb,
		warn  = _doc_parse_warn_cb,
		flags = {.Optional_Semicolons},
	}
	doc.parse_ok = parser.parse_file(&p, &doc.ast_file)
	doc.package_name = doc.ast_file.pkg_name
	doc.syntax_errors = errs[:]

	// Extract structured imports from `ast_file.imports`
	imps := make([dynamic]Import_Decl_Info, 0, len(doc.ast_file.imports), aa)
	for imp in doc.ast_file.imports {
		if imp == nil do continue
		raw_p := strings.trim(imp.fullpath, "\"` \t")
		if raw_p == "" do continue
		exp_name := imp.name.text
		alias := derive_import_alias(exp_name, raw_p)
		coll, rel := split_import_collection(raw_p)
		append(&imps, Import_Decl_Info{
			alias      = alias,
			full_path  = raw_p,
			collection = coll,
			rel_path   = rel,
			line       = max(imp.pos.line, 1),
			offset     = imp.pos.offset,
			end_offset = imp.end.offset,
			is_using   = imp.is_using,
			node       = imp,
		})
	}
	doc.imports = imps[:]
	return doc.parse_ok
}

// Thread-safe store of active open editor documents.
Document_Store :: struct {
	mu:        sync.RW_Mutex,
	allocator: runtime.Allocator,
	docs:      map[string]^Document, // keyed by `canonical_path_key`
}

document_store_init :: proc(store: ^Document_Store, allocator := context.allocator) {
	if store == nil do return
	store.allocator = allocator
	store.docs = make(map[string]^Document, 16, allocator)
}

document_store_destroy :: proc(store: ^Document_Store) {
	if store == nil do return
	sync.rw_mutex_lock(&store.mu)
	defer sync.rw_mutex_unlock(&store.mu)
	for k, doc in store.docs {
		document_destroy(doc, store.allocator)
		free(doc, store.allocator)
		delete(k, store.allocator)
	}
	delete(store.docs)
	store.docs = nil
}

// Opens or updates a document in `store` and returns its new `version`.
// Skips arena teardown and AST re-parse when the exact buffer contents are unchanged.
document_store_upsert :: proc(store: ^Document_Store, path, src: string, version: u64 = 0) -> (out_version: u64, ok: bool) {
	if store == nil || path == "" do return 0, false
	key := canonical_path_key(path, context.temp_allocator)
	sync.rw_mutex_lock(&store.mu)
	defer sync.rw_mutex_unlock(&store.mu)
	doc, exists := store.docs[key]
	if exists && doc != nil && doc.src == src && (version == 0 || doc.version == version) {
		return doc.version, true
	}
	if !exists {
		doc = new(Document, store.allocator)
		if !document_init(doc, path, store.allocator) {
			free(doc, store.allocator)
			return 0, false
		}
		store.docs[strings.clone(key, store.allocator)] = doc
	}
	document_update(doc, src, version)
	return doc.version, true
}

document_store_snapshot_versions :: proc(store: ^Document_Store, allocator := context.temp_allocator) -> map[string]u64 {
	out := make(map[string]u64, 16, allocator)
	if store == nil do return out
	sync.rw_mutex_shared_lock(&store.mu)
	defer sync.rw_mutex_shared_unlock(&store.mu)
	for k, doc in store.docs {
		if doc != nil {
			out[strings.clone(k, allocator)] = doc.version
		}
	}
	return out
}

document_store_get :: proc(store: ^Document_Store, path: string) -> (^Document, bool) {
	if store == nil || path == "" do return nil, false
	key := canonical_path_key(path, context.temp_allocator)
	sync.rw_mutex_shared_lock(&store.mu)
	defer sync.rw_mutex_shared_unlock(&store.mu)
	doc, ok := store.docs[key]
	return doc, ok && doc != nil
}

document_store_close :: proc(store: ^Document_Store, path: string) {
	if store == nil || path == "" do return
	key := canonical_path_key(path, context.temp_allocator)
	sync.rw_mutex_lock(&store.mu)
	defer sync.rw_mutex_unlock(&store.mu)
	if old_k, doc := delete_key(&store.docs, key); doc != nil {
		document_destroy(doc, store.allocator)
		free(doc, store.allocator)
		delete(old_k, store.allocator)
	}
}
