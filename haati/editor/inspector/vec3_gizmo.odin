package inspector

// Toggleable 3D Vector Diamond Gizmo registry:
// Any `[3]f32` vector field (on a `@(component)` struct OR exposed in a Blueprint
// `.bodin` script) can be pinned to show a clickable 3D diamond handle in the Scene
// 3D Viewport. Clicking the diamond attaches the 3D translate gizmo so the user can
// position the vector directly in 3D space and toggle it back off once done.

import "base:runtime"
import "core:hash"
import "core:strings"
import engine "../../engine"
import "haati:editor/widgets"

Vec3_Gizmo_Target_Kind :: enum {
	Component_Field,
	Blueprint_Var,
	Blueprint_Struct_Field,
}

Vec3_Gizmo_Pin :: struct {
	id:            u64,
	kind:          Vec3_Gizmo_Target_Kind,
	semantic:      widgets.Field_Semantic,
	owner_tH:      engine.Transform_Handle,
	comp_handle:   engine.Handle,
	property_path: string, // owned
	bp_var_name:   string, // owned
	bp_field_name: string, // owned
	bp_var_idx:    int,
	label:         string, // owned
	local_space:   bool,   // true = entity-local offset; false = world coordinates
}

@(private = "file")
_vec3_pins: [dynamic]Vec3_Gizmo_Pin

@(private = "file")
_vec3_selected_id: u64

vec3_gizmo_make_id :: proc(owner_tH: engine.Transform_Handle, comp_handle: engine.Handle, key: string) -> u64 {
	o := owner_tH
	c := comp_handle
	h := hash.fnv64a(transmute([]u8)runtime.Raw_Slice{data = &o, len = size_of(engine.Transform_Handle)})
	h = hash.fnv64a(transmute([]u8)runtime.Raw_Slice{data = &c, len = size_of(engine.Handle)}, h)
	if len(key) > 0 {
		h = hash.fnv64a(transmute([]u8)key, h)
	}
	return h != 0 ? h : 1
}

vec3_gizmo_default_local_space :: proc(field_name: string) -> bool {
	if field_name == "" do return true
	lo := strings.to_lower(field_name, context.temp_allocator)
	return !strings.contains(lo, "world")
}

vec3_gizmo_find :: proc(id: u64) -> ^Vec3_Gizmo_Pin {
	if id == 0 do return nil
	for i := 0; i < len(_vec3_pins); i += 1 {
		if _vec3_pins[i].id == id do return &_vec3_pins[i]
	}
	return nil
}

vec3_gizmo_is_pinned :: proc(id: u64) -> bool {
	return vec3_gizmo_find(id) != nil
}

@(private = "file")
_free_pin_strings :: proc(pin: ^Vec3_Gizmo_Pin) {
	a := runtime.default_allocator()
	if pin.property_path != "" do delete(pin.property_path, a)
	if pin.bp_var_name != "" do delete(pin.bp_var_name, a)
	if pin.bp_field_name != "" do delete(pin.bp_field_name, a)
	if pin.label != "" do delete(pin.label, a)
	pin.property_path = ""
	pin.bp_var_name = ""
	pin.bp_field_name = ""
	pin.label = ""
}

@(private = "file")
_remove_pin_at :: proc(idx: int) {
	if idx < 0 || idx >= len(_vec3_pins) do return
	if _vec3_pins[idx].id == _vec3_selected_id {
		_vec3_selected_id = 0
	}
	_free_pin_strings(&_vec3_pins[idx])
	ordered_remove(&_vec3_pins, idx)
}

@(private = "file")
_ensure_pins_array :: proc() {
	if _vec3_pins == nil {
		_vec3_pins = make([dynamic]Vec3_Gizmo_Pin, 0, 8, runtime.default_allocator())
	}
}

vec3_gizmo_toggle_component :: proc(
	owner_tH:      engine.Transform_Handle,
	comp_handle:   engine.Handle,
	property_path: string,
	label:         string,
	local_space:   bool = true,
	semantic:      widgets.Field_Semantic = .Position,
) -> bool {
	id := vec3_gizmo_make_id(owner_tH, comp_handle, property_path)
	for i := 0; i < len(_vec3_pins); i += 1 {
		if _vec3_pins[i].id == id {
			_remove_pin_at(i)
			return false
		}
	}
	_ensure_pins_array()
	a := runtime.default_allocator()
	eff_sem := widgets.field_semantic_is_gizmoable(semantic) ? semantic : widgets.Field_Semantic.Position
	append(&_vec3_pins, Vec3_Gizmo_Pin{
		id            = id,
		kind          = .Component_Field,
		semantic      = eff_sem,
		owner_tH      = owner_tH,
		comp_handle   = comp_handle,
		property_path = strings.clone(property_path, a),
		label         = strings.clone(label != "" ? label : property_path, a),
		local_space   = local_space,
	})
	_vec3_selected_id = id
	return true
}

vec3_gizmo_toggle_blueprint :: proc(
	owner_tH:      engine.Transform_Handle,
	runner_handle: engine.Handle,
	var_name:      string,
	field_name:    string,
	var_idx:       int,
	label:         string,
	local_space:   bool = true,
	semantic:      widgets.Field_Semantic = .Position,
) -> bool {
	key := field_name != "" ? strings.concatenate({var_name, ".", field_name}, context.temp_allocator) : var_name
	id := vec3_gizmo_make_id(owner_tH, runner_handle, key)
	for i := 0; i < len(_vec3_pins); i += 1 {
		if _vec3_pins[i].id == id {
			_remove_pin_at(i)
			return false
		}
	}
	_ensure_pins_array()
	a := runtime.default_allocator()
	eff_sem := widgets.field_semantic_is_gizmoable(semantic) ? semantic : widgets.Field_Semantic.Position
	append(&_vec3_pins, Vec3_Gizmo_Pin{
		id            = id,
		kind          = field_name != "" ? .Blueprint_Struct_Field : .Blueprint_Var,
		semantic      = eff_sem,
		owner_tH      = owner_tH,
		comp_handle   = runner_handle,
		bp_var_name   = strings.clone(var_name, a),
		bp_field_name = field_name != "" ? strings.clone(field_name, a) : "",
		bp_var_idx    = var_idx,
		label         = strings.clone(label != "" ? label : key, a),
		local_space   = local_space,
	})
	_vec3_selected_id = id
	return true
}

vec3_gizmo_set_semantic :: proc(id: u64, sem: widgets.Field_Semantic) {
	if !widgets.field_semantic_is_gizmoable(sem) {
		for i := 0; i < len(_vec3_pins); i += 1 {
			if _vec3_pins[i].id == id {
				_remove_pin_at(i)
				return
			}
		}
		return
	}
	if pin := vec3_gizmo_find(id); pin != nil {
		pin.semantic = sem
	}
}

vec3_gizmo_toggle_space :: proc(id: u64) -> bool {
	pin := vec3_gizmo_find(id)
	if pin == nil do return true
	pin.local_space = !pin.local_space
	return pin.local_space
}

vec3_gizmo_select :: proc(id: u64) {
	if vec3_gizmo_find(id) != nil {
		_vec3_selected_id = id
	}
}

vec3_gizmo_selected :: proc() -> u64 {
	return _vec3_selected_id
}

vec3_gizmo_clear_selection :: proc() -> bool {
	if _vec3_selected_id == 0 do return false
	_vec3_selected_id = 0
	return true
}

vec3_gizmo_pins :: proc() -> []Vec3_Gizmo_Pin {
	return _vec3_pins[:]
}

vec3_gizmo_count_for_entity :: proc(owner_tH: engine.Transform_Handle) -> int {
	if owner_tH == {} do return 0
	n := 0
	for &pin in _vec3_pins {
		if pin.owner_tH == owner_tH do n += 1
	}
	return n
}

vec3_gizmo_clear_for_entity :: proc(owner_tH: engine.Transform_Handle) {
	if owner_tH == {} do return
	for i := len(_vec3_pins) - 1; i >= 0; i -= 1 {
		if _vec3_pins[i].owner_tH == owner_tH {
			_remove_pin_at(i)
		}
	}
}

vec3_gizmo_clear_all :: proc() {
	for i := len(_vec3_pins) - 1; i >= 0; i -= 1 {
		_remove_pin_at(i)
	}
	_vec3_selected_id = 0
}

vec3_gizmo_resolve_component_ptr :: proc(pin: ^Vec3_Gizmo_Pin) -> (prop: Property, val_ptr: ^[3]f32, ok: bool) {
	if pin == nil || pin.kind != .Component_Field do return {}, nil, false
	base_p, base_ok := inspect_comp(pin.comp_handle)
	if !base_ok do return {}, nil, false
	resolved, err := property(base_p, pin.property_path)
	if err != .None || resolved.ptr == nil || resolved.tid != typeid_of([3]f32) {
		return {}, nil, false
	}
	return resolved, cast(^[3]f32)resolved.ptr, true
}

vec3_gizmo_prune_dead :: proc() {
	w := engine.ctx_world()
	if w == nil {
		vec3_gizmo_clear_all()
		return
	}
	for i := len(_vec3_pins) - 1; i >= 0; i -= 1 {
		pin := &_vec3_pins[i]
		alive := pin.owner_tH != {} && engine.pool_valid(&w.transforms, engine.Handle(pin.owner_tH))
		if alive && pin.comp_handle.type_key != engine.INVALID_TYPE_KEY {
			alive = engine.world_pool_get(w, pin.comp_handle) != nil
		} else {
			alive = false
		}
		if alive && pin.kind == .Component_Field {
			_, _, ok := vec3_gizmo_resolve_component_ptr(pin)
			alive = ok
		}
		if !alive {
			_remove_pin_at(i)
		}
	}
	if _vec3_selected_id != 0 && vec3_gizmo_find(_vec3_selected_id) == nil {
		_vec3_selected_id = 0
	}
}

vec3_gizmo_shutdown :: proc() {
	vec3_gizmo_clear_all()
	delete(_vec3_pins)
	_vec3_pins = nil
}
