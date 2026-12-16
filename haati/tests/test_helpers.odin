package tests

import "../engine"

import "core:strings"

// Shared helpers used by multiple test files. Keep procs small and parameterised
// so each test file can stay focused on assertions rather than pool walking.

find_nested_named_under_host :: proc(
	w: ^engine.World,
	s: ^engine.Scene,
	host: engine.Transform_Handle,
	name: string,
) -> engine.Transform_Handle {
	it := engine.pool_iterator(&w.transforms)
	for tr, h in engine.pool_next(&it) {
		if tr.scene != s || !tr.nested_owned do continue
		if strings.compare(tr.name, name) != 0 do continue
		th := h
		th.type_key = .Transform
		tH := engine.Transform_Handle(th)
		if engine.transform_find_nested_host(tH) == host {
			return tH
		}
	}
	return {}
}
