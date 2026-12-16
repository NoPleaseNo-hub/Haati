package cad_csg_editor

// Editor-only JSON DataTable import/export for physical material presets.
// Kept out of runtime `plugins/cad_csg` so standalone game binaries incur zero JSON/reflection tax.

import "core:encoding/json"
import "core:os"
import "core:path/filepath"
import engine "haati:engine"
import cad_csg "haati:packages/cad_csg"

@(private = "file")
_csg_material_name_bufs: [cad_csg.CSG_Material_Preset][64]u8

// Saves the entire Material Properties DataTable to disk as human-readable JSON (`assets/materials/physical_materials_datatable.json`).
csg_save_material_datatable_json :: proc(rel_path: string = "assets/materials/physical_materials_datatable.json") -> bool {
	if rel_path == "" || !engine.path_is_writable_in_active_project(rel_path) do return false
	cad_csg.csg_init_material_datatable()
	if dir := filepath.dir(rel_path); dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}

	rows := make([]cad_csg.CSG_Material_Property_Row, len(cad_csg.CSG_Material_Preset), context.temp_allocator)
	for p in cad_csg.CSG_Material_Preset {
		rows[int(p)] = cad_csg.csg_material_datatable[p]
	}
	bytes, err := json.marshal(rows, {pretty = true}, context.temp_allocator)
	if err != nil do return false
	return engine.os_write_file_atomic(rel_path, bytes)
}

// Loads the Material Properties DataTable from JSON on disk if present.
csg_load_material_datatable_json :: proc(rel_path: string = "assets/materials/physical_materials_datatable.json") -> bool {
	cad_csg.csg_init_material_datatable()
	data, err := engine.vfs_read_entire_file(rel_path, context.temp_allocator)
	if err != nil || len(data) == 0 do return false

	rows: []cad_csg.CSG_Material_Property_Row
	if json.unmarshal(data, &rows, allocator = context.temp_allocator) != nil do return false
	for r in rows {
		p := clamp(r.preset, min(cad_csg.CSG_Material_Preset), max(cad_csg.CSG_Material_Preset))
		row_copy := r
		n := copy(_csg_material_name_bufs[p][:], r.name)
		row_copy.name = string(_csg_material_name_bufs[p][:n])
		cad_csg.csg_material_datatable[p] = row_copy
	}
	return len(rows) > 0
}
