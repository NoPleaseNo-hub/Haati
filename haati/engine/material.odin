package engine

// Unity-style Material asset (docs/Materials.md): picks a shader (built-in
// enum or a custom .glsl / .shader.glsl asset) and supplies its property block —
// texture, color, blend mode, and named properties for custom shaders.
// Materials are Zero-JSON binary TLV files (`HTMAT001`) under assets/
// ("Assets/Create/Material" writes New Material.mat) and cached by guid like
// textures/meshes. MeshRenderer references one by guid; no material = plain
// white, lit on a mesh and unlit on a quad.

import gfx "gfx"
import "base:runtime"
import "core:encoding/endian"
import "core:encoding/uuid"
import "core:hash"
import "core:math"
import "core:strings"

MATERIAL_BINARY_MAGIC   :: "HTMAT001"
MATERIAL_BINARY_VERSION :: u32(1)
MATERIAL_BINARY_HDR_SZ  :: 24
MATERIAL_TYPE_GUID_STR  :: "4d201ba5-2097-48bb-abd3-1a79e4f6f6f4"

Material_Blend_Mode :: gfx.Blend_Mode

// Built-in shaders — a fixed enum keeps the common case dropdown-simple.
// Custom .glsl shaders come in through Material.custom_shader instead.
Material_Shader :: enum u8 {
	Unlit,
	Lit,
}

// A named value for the custom shader's material UBO (set=3 binding=1).
// Stored as vec4; floats use .x, vec2 .xy, vec3 .xyz — matched to the
// shader's reflected member by name, extra/unknown names are ignored.
Material_Property :: struct {
	name:  string,
	value: [4]f32,
}

// A named texture for the custom shader's extra samplers (set=2, binding 1+;
// binding 0 is Material.texture). Matched to the shader's reflected sampler
// by name; an empty guid binds white.
Material_Texture :: struct {
	name:    string,
	texture: Asset_GUID `ext:"png,jpg,jpeg,bmp,dds"`,
}

@(typ_guid={guid = "4d201ba5-2097-48bb-abd3-1a79e4f6f6f4", menu_assets_create = {menu_name = "Material", file_name = "New Material.mat", order = -6}})
Material :: struct {
	shader:             Material_Shader,
	blend_mode:         Material_Blend_Mode,
	custom_shader:      Asset_GUID `ext:"glsl"`, // user .glsl / .shader.glsl asset; overrides `shader` when set
	texture:            Asset_GUID `ext:"png,jpg,jpeg,bmp,dds"`,
	color:              [4]f32 `decor:color()`,
	double_sided:       bool,
	metallic:           f32 `decor:range(0, 1)`,
	roughness:          f32 `decor:range(0.04, 1)`,
	normal_map:         Asset_GUID `ext:"png,jpg,jpeg,bmp,dds"`,
	normal_scale:       f32 `decor:range(0, 4)`,
	orm_map:            Asset_GUID `ext:"png,jpg,jpeg,bmp,dds"`, // R=AO, G=Roughness, B=Metallic
	ao_strength:        f32 `decor:range(0, 1)`,
	emissive_map:       Asset_GUID `ext:"png,jpg,jpeg,bmp,dds"`,
	emission_color:     [3]f32 `decor:color()`,
	emission_intensity: f32 `decor:range(0, 64)`,
	alpha_cutoff:       f32 `decor:range(0, 1)`,
	surface_tag:        string `decor:tooltip(desc="Open-ended Gameplay Tag describing this physical surface (e.g. 'Surface.Wood', 'Surface.Metal').")`,
	properties:         [dynamic]Material_Property, // custom-shader property block values
	textures:           [dynamic]Material_Texture,  // custom-shader extra sampler assignments
	_surface_tag_owned: bool `json:"-" inspect:"-"`,
	_surface_tag_alloc: runtime.Allocator `json:"-" inspect:"-"`,
}

// 48-byte uniform block pushed at set=3, binding=1 for the built-in "lit" shader.
Lit_Material_UBO :: struct {
	emission: [4]f32, // rgb = pre-linearized emission color * intensity, w = intensity
	pbr:      [4]f32, // x = metallic, y = roughness, z = normal_scale, w = ao_strength
	flags:    [4]f32, // x = has_normal_map, y = has_orm_map, z = has_emissive_map, w = alpha_cutoff
}

// A new material is Lit, like Unity's. `shader` is stored as a number and
// every saved material carries it, so this changes nothing already written.
reset_Material :: proc(m: ^Material) {
	cleanup_Material(m)
	m.shader = .Lit
	m.blend_mode = .Opaque
	m.color = {1, 1, 1, 1}
	m.double_sided = false
	m.metallic = 0.0
	m.roughness = 0.65
	m.normal_map = {}
	m.normal_scale = 1.0
	m.orm_map = {}
	m.ao_strength = 1.0
	m.emissive_map = {}
	m.emission_color = {1, 1, 1}
	m.emission_intensity = 0
	m.alpha_cutoff = 0.0
}

on_validate_Material :: proc(m: ^Material) {
	if m.emission_intensity < 0 {
		m.emission_intensity = 0
	}
	m.metallic = clamp(m.metallic, f32(0.0), f32(1.0))
	m.roughness = clamp(m.roughness, f32(0.0), f32(1.0))
	m.normal_scale = clamp(m.normal_scale, f32(0.0), f32(4.0))
	m.ao_strength = clamp(m.ao_strength, f32(0.0), f32(1.0))
	m.alpha_cutoff = clamp(m.alpha_cutoff, f32(0.0), f32(1.0))
}

// Converts sRGB emission tint into pre-multiplied linear HDR vec4 for LitMaterialUBO (set=3 binding=1).
material_pack_lit_emission :: proc(emission_color: [3]f32, emission_intensity: f32) -> [4]f32 {
	i := max(emission_intensity, f32(0.0))
	lin := srgb_to_linear_rgb(emission_color) * i
	return {lin.x, lin.y, lin.z, i}
}

// Effective alpha cutoff threshold for fragment discard & cutout shadows.
material_effective_alpha_cutoff :: #force_inline proc(mat: Material) -> f32 {
	switch mat.blend_mode {
	case .Alpha_Cutout:
		return mat.alpha_cutoff > 0.001 ? clamp(mat.alpha_cutoff, f32(0.0), f32(1.0)) : f32(0.5)
	case .Opaque:
		return clamp(mat.alpha_cutoff, f32(0.0), f32(1.0))
	case .Alpha_Blend, .Additive:
		return 0.0
	}
	return 0.0
}

// Packs the full 48-byte PBR + HDR emission UBO for the built-in "lit" shader.
material_pack_lit_ubo :: proc(mat: Material, has_normal, has_orm, has_emissive: bool) -> Lit_Material_UBO {
	return Lit_Material_UBO{
		emission = material_pack_lit_emission(mat.emission_color, mat.emission_intensity),
		pbr = {
			clamp(mat.metallic, f32(0.0), f32(1.0)),
			clamp(mat.roughness, f32(0.04), f32(1.0)),
			clamp(mat.normal_scale, f32(0.0), f32(4.0)),
			clamp(mat.ao_strength, f32(0.0), f32(1.0)),
		},
		flags = {
			has_normal ? 1.0 : 0.0,
			has_orm ? 1.0 : 0.0,
			has_emissive ? 1.0 : 0.0,
			material_effective_alpha_cutoff(mat),
		},
	}
}

// gfx shader-set name for draw_mesh. Returned strings are literals — safe to
// hold in draw commands across the frame.
material_shader_name :: proc(shader: Material_Shader) -> string {
	switch shader {
	case .Unlit: return "unlit"
	case .Lit:   return "lit"
	}
	return "unlit"
}

// Resolves a material guid to draw state for gfx.draw_mesh. Empty guid or
// any load failure falls back to plain white drawn with `fallback`: meshes
// pass Lit, so an unassigned slot is shaded like a default material, quads
// keep Unlit, so a sprite without a material stays flat. material_data (temp-allocated,
// nil when the shader has no property block) is the packed UBO for the
// custom shader's material block; extra_textures (temp-allocated, nil unless
// the custom shader declares samplers past binding 0) holds bindings 1..N —
// nil entries bind white.
// Public resolve for preview/tooling draws (the editor's thumbnails): the
// shader name, bound texture, tint, packed property block and extra textures
// one gfx.draw_quad call needs. The returned slices are cached by the material
// system — do not free.
material_resolve_draw :: proc(guid: Asset_GUID) -> (shader: string, tex: ^gfx.Texture, color: [4]f32, material_data: []u8, extra_textures: []^gfx.Texture) {
	s, t, c, d, e, _, _, _ := _resolve_material_ex(guid)
	return s, t, c, d, e
}

material_resolve_draw_ex :: proc(guid: Asset_GUID) -> (shader: string, tex: ^gfx.Texture, color: [4]f32, material_data: []u8, extra_textures: []^gfx.Texture, double_sided: bool) {
	s, t, c, d, e, ds, _, _ := _resolve_material_ex(guid)
	return s, t, c, d, e, ds
}

material_resolve_draw_full :: proc(guid: Asset_GUID, fallback := Material_Shader.Lit) -> (shader: string, tex: ^gfx.Texture, color: [4]f32, material_data: []u8, extra_textures: []^gfx.Texture, double_sided: bool, blend_mode: Material_Blend_Mode, alpha_cutoff: f32) {
	return _resolve_material_ex(guid, fallback)
}

_resolve_material :: proc(guid: Asset_GUID, fallback := Material_Shader.Unlit) -> (shader: string, tex: ^gfx.Texture, color: [4]f32, material_data: []u8, extra_textures: []^gfx.Texture) {
	s, t, c, d, e, _, _, _ := _resolve_material_ex(guid, fallback)
	return s, t, c, d, e
}

@(private = "file")
_Resolved_Mat_Cache_Entry :: struct {
	shader:         string,
	tex:            ^gfx.Texture,
	color:          [4]f32,
	material_data:  []u8,
	extra_textures: []^gfx.Texture,
	double_sided:   bool,
	blend_mode:     Material_Blend_Mode,
	alpha_cutoff:   f32,
}

@(private = "file")
_mat_frame_cache: map[Asset_GUID]_Resolved_Mat_Cache_Entry
@(private = "file")
_mat_frame_cache_idx: u64 = max(u64)
@(private = "file")
_mat_frame_cache_gen: u64 = 0

material_resolve_cache_invalidate :: proc() {
	_mat_frame_cache_gen += 1
	if _mat_frame_cache != nil {
		clear(&_mat_frame_cache)
	}
	_mat_frame_cache_idx = max(u64)
}

@(private = "file")
_mat_frame_cache_gen_seen: u64 = 0

_resolve_material_ex :: proc(guid: Asset_GUID, fallback := Material_Shader.Unlit) -> (shader: string, tex: ^gfx.Texture, color: [4]f32, material_data: []u8, extra_textures: []^gfx.Texture, double_sided: bool, blend_mode: Material_Blend_Mode, alpha_cutoff: f32) {
	shader = material_shader_name(fallback)
	color = {1, 1, 1, 1}
	blend_mode = .Opaque
	if guid == {} do return

	// Cache resolved UBO + extra_textures slices ONCE per unique material GUID per live frame so
	// repeated draws sharing a material reuse identical slice pointers (enabling pass.odin
	// batching & sampler fast-skip without risking dangling interior pointers across map rehash).
	cur_f := gfx.frame_index
	use_frame_cache := cur_f > 0
	if use_frame_cache {
		if _mat_frame_cache == nil {
			_mat_frame_cache = make(map[Asset_GUID]_Resolved_Mat_Cache_Entry, 32, runtime.default_allocator())
		}
		if _mat_frame_cache_idx != cur_f || _mat_frame_cache_gen_seen != _mat_frame_cache_gen {
			clear(&_mat_frame_cache)
			_mat_frame_cache_idx = cur_f
			_mat_frame_cache_gen_seen = _mat_frame_cache_gen
		} else if cached, hit := _mat_frame_cache[guid]; hit {
			return cached.shader, cached.tex, cached.color, cached.material_data, cached.extra_textures, cached.double_sided, cached.blend_mode, cached.alpha_cutoff
		}
	}

	mat, ok := material_load(guid)
	if !ok do return
	shader = material_shader_name(mat.shader)
	double_sided = mat.double_sided
	blend_mode = mat.blend_mode
	alpha_cutoff = material_effective_alpha_cutoff(mat^)
	used_custom := false
	if mat.custom_shader != {} {
		// Unresolvable custom shader (missing toolchain, compile error) keeps
		// the built-in fallback instead of dropping the draw.
		if sr, sr_ok := shader_load(mat.custom_shader); sr_ok {
			shader = sr.name
			material_data = _material_pack_properties(mat, sr)
			extra_textures = _material_resolve_textures(mat, sr)
			used_custom = true
		}
	}
	if !used_custom && shader == "lit" {
		n_tex: ^gfx.Texture
		orm_tex: ^gfx.Texture
		em_tex: ^gfx.Texture
		if mat.normal_map != {} {
			if t, t_ok := texture_load(mat.normal_map); t_ok do n_tex = t.gfx
		}
		if mat.orm_map != {} {
			if t, t_ok := texture_load(mat.orm_map); t_ok do orm_tex = t.gfx
		}
		if mat.emissive_map != {} {
			if t, t_ok := texture_load(mat.emissive_map); t_ok do em_tex = t.gfx
		}
		if n_tex != nil || orm_tex != nil || em_tex != nil {
			extra := make([]^gfx.Texture, 3, context.temp_allocator)
			extra[0] = n_tex
			extra[1] = orm_tex
			extra[2] = em_tex
			extra_textures = extra
		}
		ubo := material_pack_lit_ubo(mat^, n_tex != nil, orm_tex != nil, em_tex != nil)
		ubo_buf := make([]u8, size_of(Lit_Material_UBO), context.temp_allocator)
		runtime.mem_copy_non_overlapping(raw_data(ubo_buf), &ubo, size_of(Lit_Material_UBO))
		material_data = ubo_buf
	}
	color = mat.color
	if mat.texture != {} {
		if t, t_ok := texture_load(mat.texture); t_ok {
			tex = t.gfx
		}
	}
	if use_frame_cache {
		_mat_frame_cache[guid] = _Resolved_Mat_Cache_Entry{
			shader         = shader,
			tex            = tex,
			color          = color,
			material_data  = material_data,
			extra_textures = extra_textures,
			double_sided   = double_sided,
			blend_mode     = blend_mode,
			alpha_cutoff   = alpha_cutoff,
		}
	}
	return
}

// Extra sampler bindings 1..num_samplers-1 for the custom shader
// (temp-allocated; nil when the shader only uses the main texture). Slot i
// holds binding i+1; unassigned/unloadable rows stay nil (white at bind).
_material_resolve_textures :: proc(mat: ^Material, sr: ^Shader_Runtime) -> []^gfx.Texture {
	if sr.num_samplers <= 1 do return nil
	extra := make([]^gfx.Texture, sr.num_samplers - 1, context.temp_allocator)
	for st in sr.textures {
		if st.binding == 0 || int(st.binding - 1) >= len(extra) do continue
		for &mt in mat.textures {
			if mt.name != st.name || mt.texture == {} do continue
			if t, t_ok := texture_load(mt.texture); t_ok {
				extra[st.binding - 1] = t.gfx
			}
			break
		}
	}
	return extra
}

// Packs Material.properties into the shader's reflected UBO layout
// (temp-allocated; zero-filled for properties the material doesn't set).
_material_pack_properties :: proc(mat: ^Material, sr: ^Shader_Runtime) -> []u8 {
	if sr.block_size == 0 do return nil
	data := make([]u8, sr.block_size, context.temp_allocator)
	for sp in sr.properties {
		for &mp in mat.properties {
			if mp.name != sp.name do continue
			value := mp.value
			value_bytes := (^[16]u8)(&value)
			copy_sz := min(u64(sp.size), 16)
			if u64(sp.offset) <= u64(len(data)) && copy_sz <= u64(len(data)) - u64(sp.offset) {
				copy(data[sp.offset:], value_bytes[:copy_sz])
			}
			break
		}
	}
	return data
}

// Reconciles the material's property AND texture rows with the shader's
// reflected members: missing rows are added (zero-valued/empty), rows whose
// name isn't in the shader are REMOVED — including all of them when
// custom_shader is cleared. The editor calls this for the open material
// every frame, so the inspector always shows exactly the shader's rows. A
// shader that fails to load (compile error, missing toolchain) leaves the
// rows untouched instead of destroying values. Returns true on change.
material_sync_properties :: proc(mat: ^Material) -> bool {
	changed := false
	if mat.custom_shader == {} {
		if len(mat.properties) > 0 {
			prop_alloc := mat.properties.allocator if mat.properties.allocator.procedure != nil else context.allocator
			for &mp in mat.properties {
				delete(mp.name, prop_alloc)
			}
			clear(&mat.properties)
			changed = true
		}
		if len(mat.textures) > 0 {
			tex_alloc := mat.textures.allocator if mat.textures.allocator.procedure != nil else context.allocator
			for &mt in mat.textures {
				delete(mt.name, tex_alloc)
			}
			clear(&mat.textures)
			changed = true
		}
		return changed
	}
	sr, ok := shader_load(mat.custom_shader)
	if !ok do return false

	for i := 0; i < len(mat.properties); {
		found := false
		for sp in sr.properties {
			if sp.name == mat.properties[i].name {
				found = true
				break
			}
		}
		if found {
			i += 1
			continue
		}
		mat_alloc := mat.properties.allocator.procedure != nil ? mat.properties.allocator : context.allocator
		delete(mat.properties[i].name, mat_alloc)
		ordered_remove(&mat.properties, i)
		changed = true
	}
	outer: for sp in sr.properties {
		for &mp in mat.properties {
			if mp.name == sp.name do continue outer
		}
		mat_alloc := mat.properties.allocator.procedure != nil ? mat.properties.allocator : context.allocator
		append(&mat.properties, Material_Property{name = strings.clone(sp.name, mat_alloc)})
		changed = true
	}

	// Texture rows: same reconcile against the reflected samplers, skipping
	// binding 0 (that's Material.texture / the sprite's own texture).
	for i := 0; i < len(mat.textures); {
		found := false
		for st in sr.textures {
			if st.binding != 0 && st.name == mat.textures[i].name {
				found = true
				break
			}
		}
		if found {
			i += 1
			continue
		}
		tex_alloc := mat.textures.allocator.procedure != nil ? mat.textures.allocator : context.allocator
		delete(mat.textures[i].name, tex_alloc)
		ordered_remove(&mat.textures, i)
		changed = true
	}
	tex_outer: for st in sr.textures {
		if st.binding == 0 do continue
		for &mt in mat.textures {
			if mt.name == st.name do continue tex_outer
		}
		tex_alloc := mat.textures.allocator.procedure != nil ? mat.textures.allocator : context.allocator
		append(&mat.textures, Material_Texture{name = strings.clone(st.name, tex_alloc)})
		changed = true
	}
	return changed
}

material_cache: map[Asset_GUID]Material
// Explicit flag: an empty map still compares equal to nil in Odin, so the
// map itself can't distinguish "initialized" from "headless context without
// a cache" (where loads must fail instead of inserting).
_material_cache_ready: bool

@(private = "file")
_Pending_Mat_Commit :: struct {
	guid: Asset_GUID,
	mat:  Material,
}

@(private = "file")
_pending_mat_commits: [dynamic]_Pending_Mat_Commit

material_cache_init :: proc() {
	material_cache = make(map[Asset_GUID]Material, runtime.default_allocator())
	_material_cache_ready = true
}

material_cache_shutdown :: proc() {
	material_resolve_cache_invalidate()
	delete(_mat_frame_cache)
	_mat_frame_cache = nil
	alloc := runtime.default_allocator()
	for &pc in _pending_mat_commits {
		_material_destroy_with(&pc.mat, alloc)
	}
	delete(_pending_mat_commits)
	_pending_mat_commits = nil
	cache_alloc := material_cache.allocator if material_cache.allocator.procedure != nil else runtime.default_allocator()
	for _, &mat in material_cache {
		_material_destroy_with(&mat, cache_alloc)
	}
	delete(material_cache)
	material_cache = nil
	_material_cache_ready = false
}

// Queues a validated material preview/swap to be committed atomically at the next frame boundary
// before render passes run. Coalesces repeated updates per GUID with zero leaks.
material_queue_commit :: proc(guid: Asset_GUID, mat: Material) {
	if guid == {} do return
	alloc := runtime.default_allocator()
	if _pending_mat_commits == nil {
		_pending_mat_commits = make([dynamic]_Pending_Mat_Commit, 0, 4, alloc)
	}
	cloned := _material_clone(mat, alloc)
	for &pc in _pending_mat_commits {
		if pc.guid == guid {
			_material_destroy_with(&pc.mat, alloc)
			pc.mat = cloned
			return
		}
	}
	append(&_pending_mat_commits, _Pending_Mat_Commit{guid = guid, mat = cloned})
}

// Drains queued material commits right after gfx.frame_begin(). Marks probes dirty on change.
material_flush_pending_commits :: proc() -> int {
	if len(_pending_mat_commits) == 0 do return 0
	alloc := runtime.default_allocator()
	committed := 0
	any_changed := false
	for &pc in _pending_mat_commits {
		if _material_cache_ready {
			changed := true
			if existing, ok := &material_cache[pc.guid]; ok && _material_equal(existing^, pc.mat) {
				changed = false
			}
			material_preview(pc.guid, pc.mat)
			if changed do any_changed = true
			committed += 1
		}
		_material_destroy_with(&pc.mat, alloc)
	}
	clear(&_pending_mat_commits)
	if any_changed {
		reflection_probes_mark_all_dirty()
		world_sdf_mark_dirty()
	}
	return committed
}

// Materials hold no GPU resources, so unlike texture/mesh loads this works
// headless — but only in contexts that initialized the cache.
material_load :: proc(guid: Asset_GUID) -> (^Material, bool) {
	if mat, ok := &material_cache[guid]; ok {
		return mat, true
	}
	if !_material_cache_ready do return nil, false

	path, path_ok := asset_db_get_path(uuid.Identifier(guid))
	if !path_ok do return nil, false
	data, read_err := vfs_read_entire_file(path, context.temp_allocator)
	if read_err != nil do return nil, false

	alloc := material_cache.allocator if material_cache.allocator.procedure != nil else runtime.default_allocator()
	mat, parse_ok := _material_parse(data, alloc)
	if !parse_ok do return nil, false
	material_cache[guid] = mat
	return &material_cache[guid], true
}

material_unload :: proc(guid: Asset_GUID) {
	material_resolve_cache_invalidate()
	if mat, ok := &material_cache[guid]; ok {
		alloc := material_cache.allocator if material_cache.allocator.procedure != nil else runtime.default_allocator()
		_material_destroy_with(mat, alloc)
		delete_key(&material_cache, guid)
	}
}

// Editor hook: pushes (possibly unsaved) inspector values into the cache so
// material edits render live. Deep-cloned — the inspector owns its instance
// and may free it; skipped when the cache already matches (per-frame call).
material_preview :: proc(guid: Asset_GUID, mat: Material) {
	if !_material_cache_ready do return
	alloc := material_cache.allocator if material_cache.allocator.procedure != nil else runtime.default_allocator()
	if existing, ok := &material_cache[guid]; ok {
		if _material_equal(existing^, mat) do return
		_material_destroy_with(existing, alloc)
	}
	material_cache[guid] = _material_clone(mat, alloc)
	material_resolve_cache_invalidate()
}

// Cache invalidation for external file changes, called from asset_db_refresh
// (editor saves push values directly via material_preview).
material_path_changed :: proc(path: string) {
	if !strings.has_suffix(path, ".mat") do return
	if guid, ok := asset_db_get_guid(path); ok {
		material_unload(Asset_GUID(guid))
	}
}

material_destroy_with :: proc(mat: ^Material, alloc := context.allocator) {
	if mat == nil do return
	tag_alloc := mat._surface_tag_alloc if mat._surface_tag_alloc.procedure != nil else (mat.properties.allocator if mat.properties.allocator.procedure != nil else (mat.textures.allocator if mat.textures.allocator.procedure != nil else alloc))
	if mat._surface_tag_owned && len(mat.surface_tag) > 0 {
		delete(mat.surface_tag, tag_alloc)
	}
	prop_alloc := mat.properties.allocator if mat.properties.allocator.procedure != nil else alloc
	for &prop in mat.properties {
		delete(prop.name, prop_alloc)
	}
	delete(mat.properties)
	tex_alloc := mat.textures.allocator if mat.textures.allocator.procedure != nil else alloc
	for &tex in mat.textures {
		delete(tex.name, tex_alloc)
	}
	delete(mat.textures)
	mat^ = {}
}

_material_destroy_with :: proc(mat: ^Material, alloc := context.allocator) {
	material_destroy_with(mat, alloc)
}

// Frees what a material owns and leaves it zeroed (docs/Components.md,
// "Lifecycle procs").
cleanup_Material :: proc(mat: ^Material) {
	material_destroy_with(mat, context.allocator)
}

material_clone :: proc(mat: Material, alloc := context.allocator) -> Material {
	return _material_clone(mat, alloc)
}

_material_clone :: proc(mat: Material, alloc := context.allocator) -> Material {
	cloned := mat
	if len(mat.surface_tag) > 0 {
		cloned.surface_tag = strings.clone(mat.surface_tag, alloc)
		cloned._surface_tag_owned = true
		cloned._surface_tag_alloc = alloc
	} else {
		cloned.surface_tag = ""
		cloned._surface_tag_owned = false
		cloned._surface_tag_alloc = {}
	}
	cloned.properties = make([dynamic]Material_Property, 0, len(mat.properties), alloc)
	for prop in mat.properties {
		append(&cloned.properties, Material_Property{name = strings.clone(prop.name, alloc), value = prop.value})
	}
	cloned.textures = make([dynamic]Material_Texture, 0, len(mat.textures), alloc)
	for tex in mat.textures {
		append(&cloned.textures, Material_Texture{name = strings.clone(tex.name, alloc), texture = tex.texture})
	}
	return cloned
}

_material_equal :: proc(a, b: Material) -> bool {
	if a.shader != b.shader || a.blend_mode != b.blend_mode || a.custom_shader != b.custom_shader || a.texture != b.texture || a.color != b.color do return false
	if a.double_sided != b.double_sided || a.emission_color != b.emission_color || a.emission_intensity != b.emission_intensity do return false
	if a.metallic != b.metallic || a.roughness != b.roughness || a.normal_map != b.normal_map || a.normal_scale != b.normal_scale do return false
	if a.orm_map != b.orm_map || a.ao_strength != b.ao_strength || a.emissive_map != b.emissive_map || a.alpha_cutoff != b.alpha_cutoff do return false
	if a.surface_tag != b.surface_tag do return false
	if len(a.properties) != len(b.properties) do return false
	for prop, i in a.properties {
		if prop.name != b.properties[i].name || prop.value != b.properties[i].value do return false
	}
	if len(a.textures) != len(b.textures) do return false
	for tex, i in a.textures {
		if tex.name != b.textures[i].name || tex.texture != b.textures[i].texture do return false
	}
	return true
}

// Fast prefix check for Zero-JSON `HTMAT001` binary material files.
material_bytes_is_binary :: #force_inline proc(data: []u8) -> bool {
	return len(data) >= 8 && string(data[:8]) == MATERIAL_BINARY_MAGIC
}

// Encodes a `Material` struct into Zero-JSON binary TLV (`HTMAT001`) with CRC32 integrity
// and embedded `__type_guid` + hyphenated ASCII UUIDs for catalog/dependency harvesting.
material_encode_binary :: proc(mat: Material, allocator := context.temp_allocator) -> ([]u8, bool) {
	m := mat
	on_validate_Material(&m)
	payload, ok := tlv_encode_any(&m, typeid_of(Material), context.temp_allocator, "__type_guid", MATERIAL_TYPE_GUID_STR)
	if !ok || len(payload) == 0 do return nil, false

	out := make([]u8, MATERIAL_BINARY_HDR_SZ + len(payload), allocator)
	copy(out[0:8], MATERIAL_BINARY_MAGIC)
	endian.put_u32(out[8:12], .Little, MATERIAL_BINARY_VERSION)
	endian.put_u32(out[12:16], .Little, 0) // flags reserved
	endian.put_u32(out[16:20], .Little, u32(len(payload)))
	endian.put_u32(out[20:24], .Little, hash.crc32(payload))
	copy(out[MATERIAL_BINARY_HDR_SZ:], payload)
	return out, true
}

// Decodes strict Zero-JSON `HTMAT001` binary TLV bytes into `Material`.
// Rejects truncated headers, unknown format versions, corrupted CRC32, or legacy JSON.
material_decode_binary :: proc(data: []u8, alloc := context.allocator) -> (Material, bool) {
	if !material_bytes_is_binary(data) || len(data) < MATERIAL_BINARY_HDR_SZ do return {}, false
	ver, vok := endian.get_u32(data[8:12], .Little)
	plen, lok := endian.get_u32(data[16:20], .Little)
	expected_crc, cok := endian.get_u32(data[20:24], .Little)
	if !vok || !lok || !cok || ver != MATERIAL_BINARY_VERSION do return {}, false
	if plen == 0 || int(plen) != len(data) - MATERIAL_BINARY_HDR_SZ do return {}, false

	payload := data[MATERIAL_BINARY_HDR_SZ:]
	if hash.crc32(payload) != expected_crc do return {}, false
	if !tlv_validate_full(payload) do return {}, false

	mat := Material{
		shader         = .Lit,
		blend_mode     = .Opaque,
		color          = {1, 1, 1, 1},
		roughness      = 0.65,
		normal_scale   = 1.0,
		ao_strength    = 1.0,
		emission_color = {1, 1, 1},
	}
	if !tlv_decode_over_reset(payload, &mat, typeid_of(Material), alloc) {
		mat._surface_tag_owned = len(mat.surface_tag) > 0
		mat._surface_tag_alloc = mat._surface_tag_owned ? alloc : {}
		_material_destroy_with(&mat, alloc)
		return {}, false
	}
	mat._surface_tag_owned = len(mat.surface_tag) > 0
	mat._surface_tag_alloc = mat._surface_tag_owned ? alloc : {}
	on_validate_Material(&mat)
	return mat, true
}

// =============================================================================
// OPEN-ENDED ENTITY SURFACE TAG & WORLD BOUNDS RESOLUTION HOOKS
// =============================================================================

Entity_Surface_Tag_Hook :: proc(ent: Transform_Handle) -> Gameplay_Tag
Entity_Bounds_Hook      :: proc(ent: Transform_Handle) -> (center: [3]f32, radius: f32, ok: bool)

@(private = "file") _surface_tag_hooks: [8]Entity_Surface_Tag_Hook
@(private = "file") _surface_tag_hook_count: int
@(private = "file") _bounds_hooks: [8]Entity_Bounds_Hook
@(private = "file") _bounds_hook_count: int

entity_register_surface_tag_hook :: proc(fn: Entity_Surface_Tag_Hook) {
	if fn == nil do return
	for i in 0 ..< _surface_tag_hook_count {
		if _surface_tag_hooks[i] == fn do return
	}
	if _surface_tag_hook_count < len(_surface_tag_hooks) {
		_surface_tag_hooks[_surface_tag_hook_count] = fn
		_surface_tag_hook_count += 1
	}
}

entity_register_bounds_hook :: proc(fn: Entity_Bounds_Hook) {
	if fn == nil do return
	for i in 0 ..< _bounds_hook_count {
		if _bounds_hooks[i] == fn do return
	}
	if _bounds_hook_count < len(_bounds_hooks) {
		_bounds_hooks[_bounds_hook_count] = fn
		_bounds_hook_count += 1
	}
}

// Resolves an entity's open-ended physical surface Gameplay_Tag via:
//   1. Plugin hooks (e.g. `CSGVolume.surface_tag` / custom material)
//   2. `MeshRenderer` primary material `surface_tag`
//   3. Direct `"Surface.*"` gameplay tag on the entity itself
entity_resolve_surface_tag :: proc(ent: Transform_Handle) -> Gameplay_Tag {
	w := ctx_world()
	if w == nil || ent == {} || !pool_valid(&w.transforms, Handle(ent)) do return GAMEPLAY_TAG_NONE

	for i in 0 ..< _surface_tag_hook_count {
		if fn := _surface_tag_hooks[i]; fn != nil {
			if tag := fn(ent); tag != GAMEPLAY_TAG_NONE do return tag
		}
	}
	if _, mr := transform_get_comp(ent, MeshRenderer); mr != nil {
		for mguid in mr.materials {
			if mguid == {} do continue
			if mat, ok := material_load(mguid); ok && mat != nil && mat.surface_tag != "" {
				return gameplay_tag_make(mat.surface_tag)
			}
		}
	}
	if surf_root, ok_sr := gameplay_tag_find("Surface"); ok_sr {
		if t := pool_get(&w.transforms, Handle(ent)); t != nil {
			n_tags := int(min(t.tags.count, TRANSFORM_MAX_TAGS))
			for ti in 0 ..< n_tags {
				tag := t.tags.tags[ti]
				if gameplay_tag_matches(tag, surf_root) do return tag
			}
		}
	}
	return GAMEPLAY_TAG_NONE
}

// Resolves an entity's approximate world bounding sphere (for surface VFX spreading & spatial queries).
entity_resolve_world_bounds :: proc(ent: Transform_Handle) -> (center: [3]f32, radius: f32, ok: bool) {
	w := ctx_world()
	if w == nil || ent == {} || !pool_valid(&w.transforms, Handle(ent)) do return {}, 0, false

	for i in 0 ..< _bounds_hook_count {
		if fn := _bounds_hooks[i]; fn != nil {
			if c, r, bok := fn(ent); bok do return c, r, true
		}
	}
	tw := transform_world(ent)
	if _, mf := transform_get_comp(ent, MeshFilter); mf != nil && mf.mesh.guid != {} {
		if mesh, mok := mesh_load_filter(mf); mok && mesh != nil && mesh.aabb_min != mesh.aabb_max {
			lctr := (mesh.aabb_min + mesh.aabb_max) * 0.5
			lhalf := (mesh.aabb_max - mesh.aabb_min) * 0.5
			m := trs_matrix(tw.position, tw.rotation, tw.scale)
			wc := m * [4]f32{lctr.x, lctr.y, lctr.z, 1.0}
			sx := abs(m[0, 0]) * lhalf.x + abs(m[0, 1]) * lhalf.y + abs(m[0, 2]) * lhalf.z
			sy := abs(m[1, 0]) * lhalf.x + abs(m[1, 1]) * lhalf.y + abs(m[1, 2]) * lhalf.z
			sz := abs(m[2, 0]) * lhalf.x + abs(m[2, 1]) * lhalf.y + abs(m[2, 2]) * lhalf.z
			r := max(sx*sx + sy*sy + sz*sz, 0.0625)
			return wc.xyz, math.sqrt(r), true
		}
	}
	max_s := max(abs(tw.scale.x), max(abs(tw.scale.y), abs(tw.scale.z)))
	return tw.position, max(max_s * 0.5, 0.35), true
}

// Writes a `Material` struct atomically to `filepath` in Zero-JSON `HTMAT001` binary TLV format.
material_save_to_file :: proc(filepath: string, mat: Material) -> bool {
	if len(filepath) == 0 do return false
	if !path_is_writable_in_active_project(filepath) do return false
	blob, ok := material_encode_binary(mat, context.temp_allocator)
	if !ok || len(blob) == 0 do return false
	return os_write_file_atomic(filepath, blob)
}

// Strict Zero-JSON `HTMAT001` binary parser front door.
_material_parse :: proc(data: []u8, alloc := context.allocator) -> (Material, bool) {
	return material_decode_binary(data, alloc)
}
