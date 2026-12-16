package tests

import "core:path/filepath"
import "core:strings"
import "core:testing"
import "haati:engine"
import intel "haati:editor/odin_intel"

@(private = "file")
_init_test_index :: proc(idx: ^intel.Package_Index) {
	intel.index_init(idx, context.allocator)
	eng_root := engine.engine_root(context.temp_allocator)
	if eng_root == "" {
		eng_root = engine.resolve_repo_root(context.temp_allocator)
	}
	if eng_root != "" {
		haati_dir, _ := filepath.join({eng_root, "haati"}, context.temp_allocator)
		intel.index_set_collection(idx, "haati", haati_dir)
		for c in ([?]string{"core", "base", "vendor"}) {
			cdir, _ := filepath.join({eng_root, "tools", "odin", c}, context.temp_allocator)
			intel.index_set_collection(idx, c, cdir)
		}
	}
}

@(private = "file")
_has_completion_label :: proc(items: []intel.Completion_Item_Intel, label: string) -> bool {
	for it in items {
		if it.label == label do return true
	}
	return false
}

@(test)
test_m2_chained_selectors_auto_deref_using_and_cycle_guard :: proc(t: ^testing.T) {
	idx: intel.Package_Index
	_init_test_index(&idx)
	defer intel.index_destroy(&idx)

	doc: intel.Document
	intel.document_init(&doc, "C:/virtual/m2_chains.odin", context.allocator)
	defer intel.document_destroy(&doc)

	src := `package m2_demo

Base_Item :: struct {
	weight: f32,
	rarity: int,
}

Weapon :: struct {
	using base: Base_Item,
	damage:     f32,
	ammo:       int,
}

Leader :: struct {
	weapon: ^Weapon,
}

get_weapon :: proc(l: ^Leader) -> ^Weapon {
	return l.weapon
}

Squad :: struct {
	leader: ^Leader,
}

World :: struct {
	squads: [dynamic]Squad,
}

// Deliberate cyclic using to verify cycle guard never infinite-loops!
Cycle_A :: struct { using b: ^Cycle_B, a_val: int }
Cycle_B :: struct { using a: ^Cycle_A, b_val: int }

test_proc :: proc(world: ^World, cyc: ^Cycle_A) {
	w := get_weapon(world.squads[0].leader)
	_ = w.
	_ = world.squads[0].leader.weapon.
	_ = cyc.
}
`
	intel.document_update(&doc, src, 1)

	// 1. `w.` -> auto-derefs `^Weapon`, sees direct fields + `using base: Base_Item` fields!
	off1 := strings.index(src, "_ = w.") + len("_ = w.")
	res1 := intel.get_completions(&doc, &idx, nil, off1, 40, context.temp_allocator)
	testing.expect(t, _has_completion_label(res1.items, "damage"), "w. must suggest direct field damage")
	testing.expect(t, _has_completion_label(res1.items, "ammo"), "w. must suggest direct field ammo")
	testing.expect(t, _has_completion_label(res1.items, "weight"), "w. must flatten using Base_Item.weight")
	testing.expect(t, _has_completion_label(res1.items, "rarity"), "w. must flatten using Base_Item.rarity")

	// 2. Multi-hop chain `world.squads[0].leader.weapon.` -> dynamic array index + auto-deref chain!
	off2 := strings.index(src, "leader.weapon.") + len("leader.weapon.")
	res2 := intel.get_completions(&doc, &idx, nil, off2, 40, context.temp_allocator)
	testing.expect(t, _has_completion_label(res2.items, "damage"), "Chained world.squads[0].leader.weapon. must suggest damage")
	testing.expect(t, _has_completion_label(res2.items, "weight"), "Chained selector must flatten using Base_Item.weight")

	// 3. Cyclic `using` must terminate cleanly and expose both `a_val` and `b_val`
	off3 := strings.index(src, "_ = cyc.") + len("_ = cyc.")
	res3 := intel.get_completions(&doc, &idx, nil, off3, 40, context.temp_allocator)
	testing.expect(t, _has_completion_label(res3.items, "a_val"), "Cycle_A must suggest a_val")
	testing.expect(t, _has_completion_label(res3.items, "b_val"), "Cycle_A must flatten Cycle_B.b_val without infinite recursion")
}

@(test)
test_m2_generics_poly_structs_multi_return_and_containers :: proc(t: ^testing.T) {
	idx: intel.Package_Index
	_init_test_index(&idx)
	defer intel.index_destroy(&idx)

	doc: intel.Document
	intel.document_init(&doc, "C:/virtual/m2_generics.odin", context.allocator)
	defer intel.document_destroy(&doc)

	common_hdr := `package m2_gen

Enemy :: struct {
	health: f32,
	armor:  f32,
}

Pool :: struct($T: typeid) {
	active_item: ^T,
	capacity:    int,
}

pick_first :: proc(xs: []$T) -> T {
	return xs[0]
}

lookup_enemy :: proc() -> (^Enemy, bool) {
	return nil, false
}
`
	check_case :: proc(t: ^testing.T, doc: ^intel.Document, idx: ^intel.Package_Index, hdr, body, marker, desc: string, ver: u64) {
		full := strings.concatenate({hdr, body}, context.temp_allocator)
		intel.document_update(doc, full, ver)
		off := strings.index(full, marker) + len(marker)
		res := intel.get_completions(doc, idx, nil, off, 40, context.temp_allocator)
		testing.expect(t, _has_completion_label(res.items, "health"), desc)
		testing.expect(t, _has_completion_label(res.items, "armor"), desc)
	}

	check_case(t, &doc, &idx, common_hdr, "\nf :: proc() {\n\tarr := make([]Enemy, 4)\n\t_ = arr[0].\n}\n", "_ = arr[0].", "make([]Enemy, 4) indexing must resolve Enemy", 1)
	check_case(t, &doc, &idx, common_hdr, "\nf :: proc() {\n\tptr := new(Enemy)\n\t_ = ptr.\n}\n", "_ = ptr.", "new(Enemy) must auto-deref ^Enemy", 2)
	check_case(t, &doc, &idx, common_hdr, "\nf :: proc() {\n\tarr := make([]Enemy, 4)\n\tfirst := pick_first(arr)\n\t_ = first.\n}\n", "_ = first.", "parapoly pick_first([]$T) -> T must resolve Enemy", 3)
	check_case(t, &doc, &idx, common_hdr, "\nf :: proc(p: Pool(Enemy)) {\n\t_ = p.active_item.\n}\n", "_ = p.active_item.", "poly struct Pool(Enemy).active_item must substitute $T -> Enemy", 4)
	check_case(t, &doc, &idx, common_hdr, "\nf :: proc() {\n\tfound, ok := lookup_enemy()\n\t_ = ok\n\t_ = found.\n}\n", "_ = found.", "multi-return found, ok := lookup_enemy() must unpack ^Enemy", 5)
	check_case(t, &doc, &idx, common_hdr, "\nf :: proc(m: map[string]Enemy) {\n\tfor key, val in m {\n\t\t_ = key\n\t\t_ = val.\n\t}\n}\n", "_ = val.", "for key, val in map[string]Enemy must resolve Enemy", 6)
}

@(test)
test_m2_delegates_implicit_enums_adaptations_comp_lits_and_real_hot_api :: proc(t: ^testing.T) {
	idx: intel.Package_Index
	_init_test_index(&idx)
	defer intel.index_destroy(&idx)

	doc: intel.Document
	intel.document_init(&doc, "C:/virtual/m2_delegates.odin", context.allocator)
	defer intel.document_destroy(&doc)

	hdr := `package m2_del

import hapi "haati:engine/hot_api"
import "core:fmt"

AI_Mode :: enum {
	Idle,
	Patrol,
	Chase,
}

AI_Flags :: bit_set[AI_Mode]

Hit_Info :: struct {
	damage: f32,
	crit:   bool,
}

register_hit :: proc(cb: proc(damage: f32, crit: bool) -> int) {}
on_valid_hit :: proc(d: f32, c: bool) -> int { return 1 }
take_ptr :: proc(h: ^Hit_Info) {}
take_val :: proc(h: Hit_Info) {}
take_slice :: proc(hs: []Hit_Info) {}
`
	update_case :: proc(doc: ^intel.Document, hdr, body: string, ver: u64) -> string {
		full := strings.concatenate({hdr, body}, context.temp_allocator)
		intel.document_update(doc, full, ver)
		return full
	}

	// 1. First-class inline `proc(...)` delegate completion + matching proc boost (without `(`!)
	s1 := update_case(&doc, hdr, "\nf :: proc() {\n\tregister_hit(\n}\n", 1)
	del_off := strings.index(s1, "register_hit(") + len("register_hit(")
	del_res := intel.get_completions(&doc, &idx, nil, del_off, 40, context.temp_allocator)
	has_delegate_stub := false
	has_matching_proc := false
	for it in del_res.items {
		if it.kind == .Delegate_Stub && strings.contains(it.insert_text, "proc(damage: f32, crit: bool) -> int") {
			has_delegate_stub = true
		}
		if it.label == "on_valid_hit" && it.insert_text == "on_valid_hit" {
			has_matching_proc = true
		}
	}
	testing.expect(t, has_delegate_stub, "Expected proc(...) arg must emit inline delegate stub")
	testing.expect(t, has_matching_proc, "Matching proc in scope must be suggested as delegate value (no trailing `(`)")

	// 2. Implicit `.Enum` and `bit_set[Enum]` completion
	s2 := update_case(&doc, hdr, "\nf :: proc() {\n\tmode: AI_Mode = .\n}\n", 2)
	enum_off := strings.index(s2, "mode: AI_Mode = .") + len("mode: AI_Mode = .")
	enum_res := intel.get_completions(&doc, &idx, nil, enum_off, 40, context.temp_allocator)
	testing.expect(t, _has_completion_label(enum_res.items, "Idle") && _has_completion_label(enum_res.items, "Chase"), "Implicit .Enum must list AI_Mode variants")

	s3 := update_case(&doc, hdr, "\nf :: proc() {\n\tflags: AI_Flags = { . }\n}\n", 3)
	bs_off := strings.index(s3, "flags: AI_Flags = { .") + len("flags: AI_Flags = { .")
	bs_res := intel.get_completions(&doc, &idx, nil, bs_off, 40, context.temp_allocator)
	testing.expect(t, _has_completion_label(bs_res.items, "Patrol"), "Implicit bit_set[Enum] must list AI_Mode variants")

	// 3. Composite literal field completion (skips already-assigned `damage`, suggests `crit = ...`) + signature help!
	s4 := update_case(&doc, hdr, "\nf :: proc() {\n\tinfo := Hit_Info{ damage = 10, }\n}\n", 4)
	cl_off := strings.index(s4, "Hit_Info{ damage = 10, ") + len("Hit_Info{ damage = 10, ")
	cl_res := intel.get_completions(&doc, &idx, nil, cl_off, 40, context.temp_allocator)
	testing.expect(t, _has_completion_label(cl_res.items, "crit = ..."), "Comp literal must suggest unassigned field crit")
	testing.expect(t, !_has_completion_label(cl_res.items, "damage = ..."), "Comp literal must skip already-assigned field damage")
	cl_sig, cl_sig_ok := intel.get_signature_help(&doc, &idx, nil, cl_off, context.temp_allocator)
	testing.expect(t, cl_sig_ok && cl_sig.is_comp_lit && len(cl_sig.overloads) == 1, "Signature help must support composite literals")

	// 4. Type adaptations: `&info` for `^Hit_Info`, `info_ptr^` for `Hit_Info`, `dyn_list[:]` for `[]Hit_Info`
	s5 := update_case(&doc, hdr, "\nf :: proc() {\n\tinfo := Hit_Info{}\n\ttake_ptr(in)\n}\n", 5)
	ptr_off := strings.index(s5, "take_ptr(in") + len("take_ptr(in")
	ptr_res := intel.get_completions(&doc, &idx, nil, ptr_off, 40, context.temp_allocator)
	testing.expect(t, _has_completion_label(ptr_res.items, "&info"), "take_ptr must suggest &info address-of adaptation")

	s6 := update_case(&doc, hdr, "\nf :: proc() {\n\tinfo := Hit_Info{}\n\tinfo_ptr := &info\n\ttake_val(in)\n}\n", 6)
	val_off := strings.index(s6, "take_val(in") + len("take_val(in")
	val_res := intel.get_completions(&doc, &idx, nil, val_off, 40, context.temp_allocator)
	testing.expect(t, _has_completion_label(val_res.items, "info_ptr^"), "take_val must suggest info_ptr^ dereference adaptation")

	s7 := update_case(&doc, hdr, "\nf :: proc() {\n\tdyn_list: [dynamic]Hit_Info\n\ttake_slice(dy)\n}\n", 7)
	sl_off := strings.index(s7, "take_slice(dy") + len("take_slice(dy")
	sl_res := intel.get_completions(&doc, &idx, nil, sl_off, 40, context.temp_allocator)
	testing.expect(t, _has_completion_label(sl_res.items, "dyn_list[:]"), "take_slice must suggest dyn_list[:] slice adaptation")

	// 5. Real `haati:engine/hot_api` with custom alias `hapi`: `bind_input` proc_group must preserve ALL overloads!
	s8 := update_case(&doc, hdr, "\nf :: proc(self: hapi.Hot_Entity) {\n\thapi.bind_input(self, \"Jump\", \n}\n", 8)
	bi_off := strings.index(s8, `hapi.bind_input(self, "Jump", `) + len(`hapi.bind_input(self, "Jump", `)
	bi_sig, bi_ok := intel.get_signature_help(&doc, &idx, nil, bi_off, context.temp_allocator)
	testing.expect(t, bi_ok && len(bi_sig.overloads) >= 5, "Real hapi.bind_input must expand all proc_group overloads from haati:engine/hot_api")
	testing.expect_value(t, bi_sig.active_param, 2)

	// 6. Real `core:fmt`: `fmt.println(` must resolve signature help directly from bundled tools/odin/core/fmt!
	s9 := update_case(&doc, hdr, "\nf :: proc() {\n\tfmt.println(\n}\n", 9)
	fmt_off := strings.index(s9, "fmt.println(") + len("fmt.println(")
	fmt_sig, fmt_ok := intel.get_signature_help(&doc, &idx, nil, fmt_off, context.temp_allocator)
	testing.expect(t, fmt_ok && len(fmt_sig.overloads) >= 1, "Real core:fmt.println must resolve signature help")
}
