package code_studio

// IronLane async document-intelligence & symbol-occurrence worker pool for Code Studio.

import "base:runtime"
import "core:strings"
import "core:sync"
import "haati:engine"
import intel "haati:editor/odin_intel"

@(private = "file")
_Occ_Req_Key :: struct {
	doc_hash: u64,
	cpos:     int,
}

@(private = "file")
_Async_Doc_Intel :: struct {
	doc_hash:    u64,
	cpos:        int,
	inlay_hints: map[int]string,
	fold_regions: []Code_Fold_Region,
	inspections:  []Dataflow_Inspection,
	codelens:       map[int]CodeLens_Badge,
	struct_layouts: []intel.Struct_Layout_Report,
	occs:           []Symbol_Occurrence,
}

@(private = "file")
_Async_Occ_Intel :: struct {
	doc_hash: u64,
	cpos:     int,
	occs:     []Symbol_Occurrence,
}

@(private = "file")
_Doc_Intel_Job_Args :: struct {
	surface_id: int,
	doc_hash:   u64,
	doc_ver:    u64,
	cpos:       int,
	src:        string,
	file_path:  string,
}

@(private = "file")
_Occ_Intel_Job_Args :: struct {
	surface_id: int,
	doc_hash:   u64,
	cpos:       int,
	src:        string,
}

@(private = "file")
_intel_async: struct {
	mu:            sync.Mutex,
	fence:         engine.Job_Fence,
	shutting_down: bool,
	req_doc_hash:  map[int]u64,
	req_occ_key:   map[int]_Occ_Req_Key,
	pub_doc:       map[int]_Async_Doc_Intel,
	pub_occ:       map[int]_Async_Occ_Intel,
}

@(private = "file")
_free_doc_intel_payload :: proc(d: ^_Async_Doc_Intel) {
	if d == nil do return
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	for k, v in d.inlay_hints { _ = k; delete(v) }
	delete(d.inlay_hints)
	for fr in d.fold_regions {
		delete(fr.kind)
		delete(fr.header_text)
	}
	delete(d.fold_regions)
	for insp in d.inspections {
		delete(insp.var_name)
		delete(insp.message)
	}
	delete(d.inspections)
	for ck, cl in d.codelens {
		_ = ck
		delete(cl.proc_name)
		delete(cl.badge_txt)
	}
	delete(d.codelens)
	intel.destroy_struct_layout_reports(d.struct_layouts, runtime.default_allocator())
	delete(d.occs)
	d^ = {}
}

@(private = "file")
_Doc_Subpass_Ctx :: struct {
	src:       string,
	file_path: string,
	doc_ver:   u64,
	hints:     map[int]string,
	folds:     []Code_Fold_Region,
	insps:     []Dataflow_Inspection,
	lens:      map[int]CodeLens_Badge,
	layouts:   []intel.Struct_Layout_Report,
}

@(private = "file")
_subpass_hints :: proc(ud: rawptr) {
	c := (^_Doc_Subpass_Ctx)(ud)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	c.hints = compute_eol_inlay_hints(c.src, nil, runtime.default_allocator(), c.file_path, c.doc_ver)
	context.allocator = prev_a
}

@(private = "file")
_subpass_folds :: proc(ud: rawptr) {
	c := (^_Doc_Subpass_Ctx)(ud)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	c.folds = compute_ast_fold_regions(c.src, runtime.default_allocator())
	context.allocator = prev_a
}

@(private = "file")
_subpass_insps :: proc(ud: rawptr) {
	c := (^_Doc_Subpass_Ctx)(ud)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	c.insps = run_odin_dataflow_inspections(c.src, runtime.default_allocator())
	context.allocator = prev_a
}

@(private = "file")
_subpass_lens :: proc(ud: rawptr) {
	c := (^_Doc_Subpass_Ctx)(ud)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	c.lens = compute_eol_codelens_badges(c.src, runtime.default_allocator(), c.file_path)
	context.allocator = prev_a
}

@(private = "file")
_subpass_layouts :: proc(ud: rawptr) {
	c := (^_Doc_Subpass_Ctx)(ud)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	c.layouts = intel.compute_struct_layouts_from_source(c.src, get_studio_intel_index(), runtime.default_allocator(), c.file_path)
	context.allocator = prev_a
}

@(private = "file")
_intel_doc_worker :: proc(ud: rawptr) {
	args := (^_Doc_Intel_Job_Args)(ud)
	if args == nil do return
	def_alloc := runtime.default_allocator()
	defer {
		delete(args.src, def_alloc)
		if args.file_path != "" do delete(args.file_path, def_alloc)
		free(args, def_alloc)
	}

	sync.mutex_lock(&_intel_async.mu)
	skip_early := _intel_async.shutting_down || _intel_async.req_doc_hash[args.surface_id] != args.doc_hash
	sync.mutex_unlock(&_intel_async.mu)
	if skip_early do return

	// Fan out the 5 independent AST analysis passes across the IronLane worker pool in parallel
	// while this worker computes symbol occurrences concurrently!
	sub := _Doc_Subpass_Ctx{
		src       = args.src,
		file_path = args.file_path,
		doc_ver   = args.doc_ver,
	}
	sub_fence: engine.Job_Fence
	engine.job_dispatch(_subpass_hints,   &sub, &sub_fence, .Background)
	engine.job_dispatch(_subpass_folds,   &sub, &sub_fence, .Background)
	engine.job_dispatch(_subpass_insps,   &sub, &sub_fence, .Background)
	engine.job_dispatch(_subpass_lens,    &sub, &sub_fence, .Background)
	engine.job_dispatch(_subpass_layouts, &sub, &sub_fence, .Background)

	prev_a := context.allocator
	context.allocator = def_alloc
	occs, occ_ident := collect_symbol_occurrences(args.src, args.cpos, def_alloc)
	delete(occ_ident, def_alloc)
	context.allocator = prev_a

	engine.job_wait(&sub_fence)

	res := _Async_Doc_Intel{
		doc_hash       = args.doc_hash,
		cpos           = args.cpos,
		inlay_hints    = sub.hints,
		fold_regions   = sub.folds,
		inspections    = sub.insps,
		codelens       = sub.lens,
		struct_layouts = sub.layouts,
		occs           = occs,
	}

	sync.mutex_lock(&_intel_async.mu)
	still_valid := !_intel_async.shutting_down && _intel_async.req_doc_hash[args.surface_id] == args.doc_hash
	if still_valid {
		if old_pub, has_old := &_intel_async.pub_doc[args.surface_id]; has_old {
			_free_doc_intel_payload(old_pub)
		}
		_intel_async.pub_doc[args.surface_id] = res
	}
	sync.mutex_unlock(&_intel_async.mu)

	if !still_valid {
		_free_doc_intel_payload(&res)
	}
}

@(private = "file")
_intel_occ_worker :: proc(ud: rawptr) {
	args := (^_Occ_Intel_Job_Args)(ud)
	if args == nil do return
	def_alloc := runtime.default_allocator()
	defer {
		delete(args.src, def_alloc)
		free(args, def_alloc)
	}

	want_key := _Occ_Req_Key{doc_hash = args.doc_hash, cpos = args.cpos}
	sync.mutex_lock(&_intel_async.mu)
	skip_early := _intel_async.shutting_down || _intel_async.req_occ_key[args.surface_id] != want_key
	sync.mutex_unlock(&_intel_async.mu)
	if skip_early do return

	prev_a := context.allocator
	context.allocator = def_alloc
	occs, occ_ident := collect_symbol_occurrences(args.src, args.cpos, def_alloc)
	delete(occ_ident, def_alloc)
	context.allocator = prev_a

	sync.mutex_lock(&_intel_async.mu)
	still_valid := !_intel_async.shutting_down && _intel_async.req_occ_key[args.surface_id] == want_key
	if still_valid {
		if old_occ, has_old := &_intel_async.pub_occ[args.surface_id]; has_old {
			delete(old_occ.occs, def_alloc)
		}
		_intel_async.pub_occ[args.surface_id] = _Async_Occ_Intel{
			doc_hash = args.doc_hash,
			cpos     = args.cpos,
			occs     = occs,
		}
	}
	sync.mutex_unlock(&_intel_async.mu)

	if !still_valid {
		delete(occs, def_alloc)
	}
}

@(private = "file")
_ensure_intel_job_pool :: #force_inline proc() {
	if engine.job_system_worker_count() == 0 {
		engine.job_system_init()
	}
}

@(private = "package")
_request_doc_intel_if_needed :: proc(surface_id: int, doc_hash: u64, cpos: int, src: string, file_path: string = "") {
	if surface_id == 0 do return
	_ensure_intel_job_pool()
	def_alloc := runtime.default_allocator()
	prev_a := context.allocator
	context.allocator = def_alloc
	defer context.allocator = prev_a

	sync.mutex_lock(&_intel_async.mu)
	if _intel_async.shutting_down || _intel_async.req_doc_hash[surface_id] == doc_hash {
		sync.mutex_unlock(&_intel_async.mu)
		return
	}
	_intel_async.req_doc_hash[surface_id] = doc_hash
	_intel_async.req_occ_key[surface_id] = _Occ_Req_Key{doc_hash = doc_hash, cpos = cpos}
	sync.mutex_unlock(&_intel_async.mu)

	doc_ver := u64(0)
	if file_path != "" {
		if d_live, ok_d := intel.document_store_get(get_studio_doc_store(), file_path); ok_d && d_live != nil {
			doc_ver = d_live.version
		}
	}
	args := new(_Doc_Intel_Job_Args, def_alloc)
	args^ = _Doc_Intel_Job_Args{
		surface_id = surface_id,
		doc_hash   = doc_hash,
		doc_ver    = doc_ver,
		cpos       = cpos,
		src        = strings.clone(src, def_alloc),
		file_path  = file_path != "" ? strings.clone(file_path, def_alloc) : "",
	}
	engine.job_dispatch(_intel_doc_worker, args, &_intel_async.fence, .Background)
}

@(private = "package")
_request_occ_intel_if_needed :: proc(surface_id: int, doc_hash: u64, cpos: int, src: string) {
	if surface_id == 0 do return
	_ensure_intel_job_pool()
	def_alloc := runtime.default_allocator()
	want_key := _Occ_Req_Key{doc_hash = doc_hash, cpos = cpos}

	sync.mutex_lock(&_intel_async.mu)
	if _intel_async.shutting_down || _intel_async.req_occ_key[surface_id] == want_key {
		sync.mutex_unlock(&_intel_async.mu)
		return
	}
	_intel_async.req_occ_key[surface_id] = want_key
	sync.mutex_unlock(&_intel_async.mu)

	args := new(_Occ_Intel_Job_Args, def_alloc)
	args^ = _Occ_Intel_Job_Args{
		surface_id = surface_id,
		doc_hash   = doc_hash,
		cpos       = cpos,
		src        = strings.clone(src, def_alloc),
	}
	engine.job_dispatch(_intel_occ_worker, args, &_intel_async.fence, .Background)
}

@(private = "package")
_poll_and_apply_intel_async :: proc(ide: ^_Surface_IDE_State) {
	if ide == nil || ide.surface_id_seq == 0 do return
	sid := ide.surface_id_seq
	def_alloc := runtime.default_allocator()
	prev_a := context.allocator
	context.allocator = def_alloc
	defer context.allocator = prev_a

	has_doc := false
	doc_res: _Async_Doc_Intel
	has_occ := false
	occ_res: _Async_Occ_Intel

	sync.mutex_lock(&_intel_async.mu)
	if d, ok := _intel_async.pub_doc[sid]; ok {
		doc_res = d
		has_doc = true
		delete_key(&_intel_async.pub_doc, sid)
	}
	if o, ok := _intel_async.pub_occ[sid]; ok {
		occ_res = o
		has_occ = true
		delete_key(&_intel_async.pub_occ, sid)
	}
	sync.mutex_unlock(&_intel_async.mu)

	if has_doc {
		for k, v in ide.intel_inlay_hints { _ = k; delete(v) }
		delete(ide.intel_inlay_hints)
		ide.intel_inlay_hints = doc_res.inlay_hints

		// Preserve collapsed / pinned / temp-expanded state across line shifts (match by start_line, fallback by header_text)
		// and never wipe folds when a transient mid-edit syntax error produces 0 regions.
		if len(doc_res.fold_regions) == 0 && len(ide.fold_regions) > 0 {
			delete(doc_res.fold_regions)
		} else {
			_Prev_Fold_Flags :: struct {
				collapsed:     bool,
				pinned_open:   bool,
				temp_expanded: bool,
			}
			old_by_line := make(map[int]_Prev_Fold_Flags, len(ide.fold_regions) + 4, context.temp_allocator)
			old_by_hdr  := make(map[string]_Prev_Fold_Flags, len(ide.fold_regions) + 4, context.temp_allocator)
			for fr in ide.fold_regions {
				pf := _Prev_Fold_Flags{fr.collapsed, fr.pinned_open, fr.temp_expanded}
				old_by_line[fr.start_line] = pf
				if fr.header_text != "" {
					old_by_hdr[strings.clone(fr.header_text, context.temp_allocator)] = pf
				}
				delete(fr.kind)
				delete(fr.header_text)
			}
			if ide.canvas_init {
				for cr in ide.canvas.folds.regions {
					pf := _Prev_Fold_Flags{cr.collapsed, cr.pinned_open, cr.temp_expanded}
					old_by_line[cr.start_line] = pf
					if cr.header_key != "" {
						old_by_hdr[strings.clone(cr.header_key, context.temp_allocator)] = pf
					}
				}
			}
			clear(&ide.fold_regions)
			for fr in doc_res.fold_regions {
				fmut := fr
				prev_fl, ok_fl := old_by_line[fr.start_line]
				if !ok_fl && fr.header_text != "" {
					prev_fl, ok_fl = old_by_hdr[fr.header_text]
				}
				if ok_fl {
					fmut.collapsed     = prev_fl.collapsed
					fmut.pinned_open   = prev_fl.pinned_open
					fmut.temp_expanded = prev_fl.temp_expanded
				}
				append(&ide.fold_regions, fmut)
			}
			delete(doc_res.fold_regions)
		}

		for insp in ide.inspections {
			delete(insp.var_name)
			delete(insp.message)
		}
		clear(&ide.inspections)
		for insp in doc_res.inspections {
			append(&ide.inspections, insp)
		}
		delete(doc_res.inspections)

		for ck, cl in ide.codelens {
			_ = ck
			delete(cl.proc_name)
			delete(cl.badge_txt)
		}
		delete(ide.codelens)
		ide.codelens = doc_res.codelens

		intel.destroy_struct_layout_reports(ide.struct_layouts, def_alloc)
		ide.struct_layouts = doc_res.struct_layouts

		clear(&ide.intel_occs)
		for o in doc_res.occs do append(&ide.intel_occs, o)
		delete(doc_res.occs)

		ide.intel_cache_hash = doc_res.doc_hash
		ide.intel_occ_hash   = doc_res.doc_hash
		ide.intel_occ_cpos   = doc_res.cpos
	}

	if has_occ {
		if occ_res.doc_hash == ide.cache_hash {
			clear(&ide.intel_occs)
			for o in occ_res.occs do append(&ide.intel_occs, o)
			ide.intel_occ_hash = occ_res.doc_hash
			ide.intel_occ_cpos = occ_res.cpos
		}
		delete(occ_res.occs)
	}
}

@(private = "package")
_clear_surface_intel_async :: proc(sid: int) {
	if sid == 0 do return
	def_alloc := runtime.default_allocator()
	sync.mutex_lock(&_intel_async.mu)
	delete_key(&_intel_async.req_doc_hash, sid)
	delete_key(&_intel_async.req_occ_key, sid)
	if d, ok := &_intel_async.pub_doc[sid]; ok {
		_free_doc_intel_payload(d)
		delete_key(&_intel_async.pub_doc, sid)
	}
	if o, ok := &_intel_async.pub_occ[sid]; ok {
		delete(o.occs, def_alloc)
		delete_key(&_intel_async.pub_occ, sid)
	}
	sync.mutex_unlock(&_intel_async.mu)
}

@(private = "package")
_shutdown_intel_async :: proc() {
	sync.mutex_lock(&_intel_async.mu)
	_intel_async.shutting_down = true
	sync.mutex_unlock(&_intel_async.mu)

	engine.job_wait(&_intel_async.fence)

	def_alloc := runtime.default_allocator()
	prev_a := context.allocator
	context.allocator = def_alloc
	defer context.allocator = prev_a
	sync.mutex_lock(&_intel_async.mu)
	for _, &d in _intel_async.pub_doc {
		_free_doc_intel_payload(&d)
	}
	delete(_intel_async.pub_doc)
	for _, &o in _intel_async.pub_occ {
		delete(o.occs, def_alloc)
	}
	delete(_intel_async.pub_occ)
	delete(_intel_async.req_doc_hash)
	delete(_intel_async.req_occ_key)
	_intel_async.pub_doc      = nil
	_intel_async.pub_occ      = nil
	_intel_async.req_doc_hash = nil
	_intel_async.req_occ_key  = nil
	_intel_async.shutting_down = false
	sync.mutex_unlock(&_intel_async.mu)
}
