package engine

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:sync"
import hot "hot_api"

// Lightweight 32-bit interned hierarchical gameplay tag (`"Status.Debuff.Burn"`).
// Shares the exact C-ABI type `hot.Hot_Gameplay_Tag` so `.bodin` scripts, `@(bp_node)` procs,
// components, and GPU/network structs pass tags with zero marshaling overhead.
Gameplay_Tag :: hot.Hot_Gameplay_Tag
#assert(size_of(Gameplay_Tag) == 4)

GAMEPLAY_TAG_NONE :: Gameplay_Tag(0)

@(private = "file")
_Gameplay_Tag_Registry :: struct {
	mu:          sync.RW_Mutex,
	initialized: bool,
	names:       [dynamic]string,
	parents:     [dynamic]Gameplay_Tag,
	by_name:     map[string]Gameplay_Tag,
}

@(private = "file")
_tag_reg: _Gameplay_Tag_Registry

@(private = "file")
_ensure_tag_reg_locked :: proc() {
	if _tag_reg.initialized do return
	_tag_reg.initialized = true
	_tag_reg.names = make([dynamic]string, runtime.default_allocator())
	_tag_reg.parents = make([dynamic]Gameplay_Tag, runtime.default_allocator())
	_tag_reg.by_name = make(map[string]Gameplay_Tag, 64, runtime.default_allocator())
	// Slot 0 is reserved for `GAMEPLAY_TAG_NONE` ("").
	append(&_tag_reg.names, "")
	append(&_tag_reg.parents, GAMEPLAY_TAG_NONE)
}

@(private = "file")
_intern_tag_segment_locked :: proc(full_name: string, parent: Gameplay_Tag) -> Gameplay_Tag {
	if id, ok := _tag_reg.by_name[full_name]; ok {
		return id
	}
	id := Gameplay_Tag(len(_tag_reg.names))
	owned := strings.clone(full_name, runtime.default_allocator())
	append(&_tag_reg.names, owned)
	append(&_tag_reg.parents, parent)
	_tag_reg.by_name[owned] = id
	return id
}

// Interns a dot-delimited tag string (e.g. `"Weapon.Sword.Fire"`), ensuring every
// ancestor prefix (`"Weapon"`, `"Weapon.Sword"`) is also interned and linked.
gameplay_tag_make :: proc(raw_name: string) -> Gameplay_Tag {
	trimmed := strings.trim(raw_name, " \t\r\n.")
	if len(trimmed) == 0 do return GAMEPLAY_TAG_NONE

	// Fast shared read path if already interned.
	sync.rw_mutex_shared_lock(&_tag_reg.mu)
	if _tag_reg.initialized {
		if existing, ok := _tag_reg.by_name[trimmed]; ok {
			sync.rw_mutex_shared_unlock(&_tag_reg.mu)
			return existing
		}
	}
	sync.rw_mutex_shared_unlock(&_tag_reg.mu)

	sync.rw_mutex_lock(&_tag_reg.mu)
	defer sync.rw_mutex_unlock(&_tag_reg.mu)
	_ensure_tag_reg_locked()

	if existing, ok := _tag_reg.by_name[trimmed]; ok {
		return existing
	}

	// Build canonical normalized hierarchical chain one non-empty segment at a time (collapsing `"A..B"` -> `"A.B"`).
	parent := GAMEPLAY_TAG_NONE
	start := 0
	canon := strings.builder_make(0, len(trimmed), context.temp_allocator)
	for i := 0; i <= len(trimmed); i += 1 {
		if i == len(trimmed) || trimmed[i] == '.' {
			seg := strings.trim_space(trimmed[start:i])
			if len(seg) > 0 {
				if strings.builder_len(canon) > 0 do strings.write_byte(&canon, '.')
				strings.write_string(&canon, seg)
				parent = _intern_tag_segment_locked(strings.to_string(canon), parent)
			}
			start = i + 1
		}
	}
	return parent
}

// Read-only lookup: resolves a dot-delimited tag string ONLY if it has already been
// interned. Never mutates `_tag_reg` or leaks unknown query strings.
gameplay_tag_find :: proc(raw_name: string) -> (Gameplay_Tag, bool) {
	trimmed := strings.trim(raw_name, " \t\r\n.")
	if len(trimmed) == 0 do return GAMEPLAY_TAG_NONE, false

	sync.rw_mutex_shared_lock(&_tag_reg.mu)
	defer sync.rw_mutex_shared_unlock(&_tag_reg.mu)
	if !_tag_reg.initialized do return GAMEPLAY_TAG_NONE, false
	if existing, ok := _tag_reg.by_name[trimmed]; ok {
		return existing, true
	}

	// Normalize `"A..B"` / whitespace around dots on temp allocator without interning.
	canon := strings.builder_make(0, len(trimmed), context.temp_allocator)
	start := 0
	for i := 0; i <= len(trimmed); i += 1 {
		if i == len(trimmed) || trimmed[i] == '.' {
			seg := strings.trim_space(trimmed[start:i])
			if len(seg) > 0 {
				if strings.builder_len(canon) > 0 do strings.write_byte(&canon, '.')
				strings.write_string(&canon, seg)
			}
			start = i + 1
		}
	}
	norm := strings.to_string(canon)
	if norm == "" || norm == trimmed do return GAMEPLAY_TAG_NONE, false
	if existing, ok := _tag_reg.by_name[norm]; ok {
		return existing, true
	}
	return GAMEPLAY_TAG_NONE, false
}

gameplay_tag_valid :: proc(tag: Gameplay_Tag) -> bool {
	if tag == GAMEPLAY_TAG_NONE do return false
	sync.rw_mutex_shared_lock(&_tag_reg.mu)
	defer sync.rw_mutex_shared_unlock(&_tag_reg.mu)
	return _tag_reg.initialized && int(tag) > 0 && int(tag) < len(_tag_reg.names)
}

gameplay_tag_name :: proc(tag: Gameplay_Tag) -> string {
	if tag == GAMEPLAY_TAG_NONE do return ""
	sync.rw_mutex_shared_lock(&_tag_reg.mu)
	defer sync.rw_mutex_shared_unlock(&_tag_reg.mu)
	if !_tag_reg.initialized || int(tag) <= 0 || int(tag) >= len(_tag_reg.names) do return ""
	return _tag_reg.names[int(tag)]
}

gameplay_tag_parent :: proc(tag: Gameplay_Tag) -> Gameplay_Tag {
	if tag == GAMEPLAY_TAG_NONE do return GAMEPLAY_TAG_NONE
	sync.rw_mutex_shared_lock(&_tag_reg.mu)
	defer sync.rw_mutex_shared_unlock(&_tag_reg.mu)
	if !_tag_reg.initialized || int(tag) <= 0 || int(tag) >= len(_tag_reg.parents) do return GAMEPLAY_TAG_NONE
	return _tag_reg.parents[int(tag)]
}

// Hierarchical integer parent-chain match: `"Status.Debuff.Burn"` matches `"Status.Debuff"` and `"Status"`.
gameplay_tag_matches :: proc(tag, query_parent: Gameplay_Tag) -> bool {
	if tag == GAMEPLAY_TAG_NONE || query_parent == GAMEPLAY_TAG_NONE do return false
	if tag == query_parent do return true
	sync.rw_mutex_shared_lock(&_tag_reg.mu)
	defer sync.rw_mutex_shared_unlock(&_tag_reg.mu)
	if !_tag_reg.initialized do return false
	cur := tag
	for depth := 0; depth < 32 && cur != GAMEPLAY_TAG_NONE; depth += 1 {
		idx := int(cur)
		if idx <= 0 || idx >= len(_tag_reg.parents) do break
		if cur == query_parent do return true
		cur = _tag_reg.parents[idx]
	}
	return false
}

// Returns all currently interned tags sorted alphabetically by name.
gameplay_tag_list_all :: proc(allocator := context.temp_allocator) -> []Gameplay_Tag {
	sync.rw_mutex_shared_lock(&_tag_reg.mu)
	defer sync.rw_mutex_shared_unlock(&_tag_reg.mu)
	if !_tag_reg.initialized || len(_tag_reg.names) <= 1 do return nil

	Item :: struct {
		tag:  Gameplay_Tag,
		name: string,
	}
	items := make([dynamic]Item, 0, len(_tag_reg.names) - 1, context.temp_allocator)
	for i := 1; i < len(_tag_reg.names); i += 1 {
		append(&items, Item{tag = Gameplay_Tag(i), name = _tag_reg.names[i]})
	}
	slice.sort_by(items[:], proc(a, b: Item) -> bool {
		return a.name < b.name
	})

	out := make([]Gameplay_Tag, len(items), allocator)
	for it, i in items {
		out[i] = it.tag
	}
	return out
}

// Multi-tag container for buffs, abilities, or entity capabilities.
Gameplay_Tag_Container :: struct {
	tags: [dynamic]Gameplay_Tag,
}

gameplay_tags_add :: proc(c: ^Gameplay_Tag_Container, tag: Gameplay_Tag) {
	if c == nil || tag == GAMEPLAY_TAG_NONE do return
	for t in c.tags {
		if t == tag do return
	}
	append(&c.tags, tag)
}

gameplay_tags_add_name :: proc(c: ^Gameplay_Tag_Container, tag_name: string) -> Gameplay_Tag {
	t := gameplay_tag_make(tag_name)
	gameplay_tags_add(c, t)
	return t
}

gameplay_tags_remove :: proc(c: ^Gameplay_Tag_Container, tag: Gameplay_Tag) -> bool {
	if c == nil || tag == GAMEPLAY_TAG_NONE do return false
	for t, i in c.tags {
		if t == tag {
			ordered_remove(&c.tags, i)
			return true
		}
	}
	return false
}

gameplay_tags_has_exact :: proc(c: ^Gameplay_Tag_Container, tag: Gameplay_Tag) -> bool {
	if c == nil || tag == GAMEPLAY_TAG_NONE do return false
	for t in c.tags {
		if t == tag do return true
	}
	return false
}

gameplay_tags_has_any_matching :: proc(c: ^Gameplay_Tag_Container, query_parent: Gameplay_Tag) -> bool {
	if c == nil || query_parent == GAMEPLAY_TAG_NONE do return false
	for t in c.tags {
		if gameplay_tag_matches(t, query_parent) do return true
	}
	return false
}

gameplay_tags_clear :: proc(c: ^Gameplay_Tag_Container) {
	if c == nil do return
	clear(&c.tags)
}

gameplay_tags_destroy :: proc(c: ^Gameplay_Tag_Container) {
	if c == nil do return
	delete(c.tags)
	c.tags = nil
}

// =============================================================================
// Zero-Alloc Inline Entity Gameplay Tag Set (Stored directly on `Transform`)
// =============================================================================

TRANSFORM_MAX_TAGS :: 8

Gameplay_Tag_Set :: struct {
	tags:  [TRANSFORM_MAX_TAGS]Gameplay_Tag,
	count: u8,
}

tag_set_add :: proc(s: ^Gameplay_Tag_Set, tag: Gameplay_Tag) -> bool {
	if s == nil || tag == GAMEPLAY_TAG_NONE do return false
	n := int(min(s.count, TRANSFORM_MAX_TAGS))
	for i in 0 ..< n {
		if s.tags[i] == tag do return true
	}
	if n >= TRANSFORM_MAX_TAGS do return false
	s.tags[n] = tag
	s.count = u8(n + 1)
	return true
}

tag_set_remove :: proc(s: ^Gameplay_Tag_Set, tag: Gameplay_Tag) -> bool {
	if s == nil || tag == GAMEPLAY_TAG_NONE do return false
	n := int(min(s.count, TRANSFORM_MAX_TAGS))
	for i in 0 ..< n {
		if s.tags[i] == tag {
			s.tags[i] = s.tags[n - 1]
			s.tags[n - 1] = GAMEPLAY_TAG_NONE
			s.count = u8(n - 1)
			return true
		}
	}
	return false
}

tag_set_has :: proc(s: ^Gameplay_Tag_Set, query_tag: Gameplay_Tag) -> bool {
	if s == nil || query_tag == GAMEPLAY_TAG_NONE do return false
	n := int(min(s.count, TRANSFORM_MAX_TAGS))
	for i in 0 ..< n {
		if gameplay_tag_matches(s.tags[i], query_tag) do return true
	}
	return false
}

tag_set_has_exact :: proc(s: ^Gameplay_Tag_Set, tag: Gameplay_Tag) -> bool {
	if s == nil || tag == GAMEPLAY_TAG_NONE do return false
	n := int(min(s.count, TRANSFORM_MAX_TAGS))
	for i in 0 ..< n {
		if s.tags[i] == tag do return true
	}
	return false
}

transform_add_tag :: proc(tH: Transform_Handle, tag: Gameplay_Tag) -> bool {
	w := ctx_world()
	if w == nil || tag == GAMEPLAY_TAG_NONE do return false
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return false
	if tag_set_add(&t.tags, tag) {
		wg_mark_transform_dirty(Handle(tH))
		return true
	}
	return false
}

transform_add_tag_name :: proc(tH: Transform_Handle, tag_name: string) -> Gameplay_Tag {
	tag := gameplay_tag_make(tag_name)
	if tag == GAMEPLAY_TAG_NONE do return GAMEPLAY_TAG_NONE
	_ = transform_add_tag(tH, tag)
	return tag
}

transform_remove_tag :: proc(tH: Transform_Handle, tag: Gameplay_Tag) -> bool {
	w := ctx_world()
	if w == nil || tag == GAMEPLAY_TAG_NONE do return false
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return false
	if tag_set_remove(&t.tags, tag) {
		wg_mark_transform_dirty(Handle(tH))
		return true
	}
	return false
}

transform_remove_tag_name :: proc(tH: Transform_Handle, tag_name: string) -> bool {
	tag, ok := gameplay_tag_find(tag_name)
	if !ok do return false
	return transform_remove_tag(tH, tag)
}

transform_has_tag :: proc(tH: Transform_Handle, query_tag: Gameplay_Tag) -> bool {
	w := ctx_world()
	if w == nil || query_tag == GAMEPLAY_TAG_NONE do return false
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return false
	return tag_set_has(&t.tags, query_tag)
}

transform_has_tag_name :: proc(tH: Transform_Handle, tag_name: string) -> bool {
	if tag_name == "" do return false
	tag, ok := gameplay_tag_find(tag_name)
	if !ok do return false
	return transform_has_tag(tH, tag)
}

// Zero-allocation query returning up to `len(out)` active entities matching `query_tag` (including hierarchical children).
world_find_entities_by_tag :: proc(query_tag: Gameplay_Tag, out: []Transform_Handle) -> int {
	w := ctx_world()
	if w == nil || query_tag == GAMEPLAY_TAG_NONE || len(out) == 0 do return 0
	n := 0
	it := pool_iterator(&w.transforms)
	for t, h in pool_next(&it) {
		if !t.is_active || t.destroy do continue
		if tag_set_has(&t.tags, query_tag) {
			tH := Transform_Handle(h)
			tH.type_key = .Transform
			out[n] = tH
			n += 1
			if n >= len(out) do break
		}
	}
	return n
}

world_find_entities_by_tag_name :: proc(tag_name: string, out: []Transform_Handle) -> int {
	if tag_name == "" || len(out) == 0 do return 0
	tag, ok := gameplay_tag_find(tag_name)
	if !ok do return 0
	return world_find_entities_by_tag(tag, out)
}
