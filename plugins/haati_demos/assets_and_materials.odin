package haati_demos

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import engine "haati:engine"
import gfx "haati:engine/gfx"

// Procedural Geometry GUIDs
PROVING_SPHERE_GUID      :: engine.Asset_GUID{0xA7, 0x01, 0x00, 0x01, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x01}
PROVING_CUBE_GUID        :: engine.Asset_GUID{0xA7, 0x01, 0x00, 0x02, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x02}
PROVING_PILLAR_GUID      :: engine.Asset_GUID{0xA7, 0x01, 0x00, 0x03, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x03}
PROVING_BEVEL_CRATE_GUID :: engine.Asset_GUID{0xA7, 0x01, 0x00, 0x04, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x04}

// Named Hero Material GUIDs
PG_MAT_CHROME_GUID           :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x01, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x11}
PG_MAT_BRUSHED_STEEL_GUID    :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x02, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x12}
PG_MAT_GOLD_GUID             :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x03, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x13}
PG_MAT_COPPER_GUID           :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x04, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x14}
PG_MAT_CAR_PAINT_RED_GUID    :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x05, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x15}
PG_MAT_MATTE_CONCRETE_GUID   :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x06, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x16}
PG_MAT_DARK_BASALT_GUID      :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x07, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x17}
PG_MAT_OLIVE_ARMOR_GUID      :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x08, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x18}
PG_MAT_BLACK_RUBBER_GUID     :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x09, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x19}
PG_MAT_GLOSSY_OBSIDIAN_GUID  :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x0A, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x1A}
PG_MAT_STRIPE_TEAL_GUID      :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x0B, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x1B}
PG_MAT_STRIPE_AMBER_GUID     :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x0C, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x1C}
PG_MAT_EMISSIVE_CYAN_GUID    :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x0D, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x1D}
PG_MAT_EMISSIVE_MAGENTA_GUID :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x0E, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x1E}
PG_MAT_EMISSIVE_AMBER_GUID   :: engine.Asset_GUID{0xA7, 0x02, 0x00, 0x0F, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x1F}

// Demo Plugin Custom Shader & Material Asset GUIDs (`plugins/haati_demos/assets/{shaders,materials}/`)
PG_DEMO_SHADER_FRESNEL_GUID    :: engine.Asset_GUID{0xD4, 0x01, 0x00, 0x01, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x01}
PG_DEMO_SHADER_HOLOGRAM_GUID   :: engine.Asset_GUID{0xD4, 0x01, 0x00, 0x02, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x02}
PG_DEMO_SHADER_IRIDESCENT_GUID :: engine.Asset_GUID{0xD4, 0x01, 0x00, 0x03, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x03}
PG_DEMO_SHADER_PORTAL_GEL_GUID :: engine.Asset_GUID{0xD4, 0x01, 0x00, 0x04, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x04}

PG_DEMO_MAT_FRESNEL_GUID       :: engine.Asset_GUID{0xD4, 0x02, 0x00, 0x01, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x11}
PG_DEMO_MAT_HOLOGRAM_GUID      :: engine.Asset_GUID{0xD4, 0x02, 0x00, 0x02, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x12}
PG_DEMO_MAT_IRIDESCENT_GUID    :: engine.Asset_GUID{0xD4, 0x02, 0x00, 0x03, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x13}
PG_DEMO_MAT_PORTAL_GEL_GUID    :: engine.Asset_GUID{0xD4, 0x02, 0x00, 0x04, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x14}

// Procedural Surface Detail Texture GUIDs
PG_TEX_CONCRETE_ALB_GUID :: engine.Asset_GUID{0xA7, 0x04, 0x00, 0x01, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x51}
PG_TEX_CONCRETE_NRM_GUID :: engine.Asset_GUID{0xA7, 0x04, 0x00, 0x02, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x52}
PG_TEX_CONCRETE_ORM_GUID :: engine.Asset_GUID{0xA7, 0x04, 0x00, 0x03, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x53}
PG_TEX_BASALT_ALB_GUID   :: engine.Asset_GUID{0xA7, 0x04, 0x00, 0x04, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x54}
PG_TEX_BASALT_NRM_GUID   :: engine.Asset_GUID{0xA7, 0x04, 0x00, 0x05, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x55}
PG_TEX_METAL_NRM_GUID    :: engine.Asset_GUID{0xA7, 0x04, 0x00, 0x06, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x56}
PG_TEX_METAL_ORM_GUID    :: engine.Asset_GUID{0xA7, 0x04, 0x00, 0x07, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x57}
PG_TEX_BASALT_ORM_GUID   :: engine.Asset_GUID{0xA7, 0x04, 0x00, 0x08, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x58}

PG_MAT_METALLIC_STEPS  :: [5]f32{0.00, 0.25, 0.50, 0.75, 1.00}
PG_MAT_ROUGHNESS_STEPS :: [5]f32{0.05, 0.22, 0.42, 0.68, 0.92}

pg_matrix_mat_guid :: proc(m_idx, r_idx: int) -> engine.Asset_GUID {
	m := clamp(m_idx, 0, 4)
	r := clamp(r_idx, 0, 4)
	return engine.Asset_GUID{0xA7, 0x03, u8(m), u8(r), 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, u8(0x20 + m * 5 + r)}
}

PG_Material_Def :: struct {
	guid:               engine.Asset_GUID,
	file_slug:          string,
	color:              [4]f32,
	metallic:           f32,
	roughness:          f32,
	emission_color:     [3]f32,
	emission_intensity: f32,
	tex_guid:           engine.Asset_GUID,
	normal_guid:        engine.Asset_GUID,
	orm_guid:           engine.Asset_GUID,
}

pg_hero_material_defs :: proc() -> [15]PG_Material_Def {
	return [15]PG_Material_Def{
		{PG_MAT_CHROME_GUID,           "pg_mirror_chrome",     {0.92, 0.93, 0.95, 1.0}, 1.00, 0.05, {}, 0.0, {}, {}, {}},
		{PG_MAT_BRUSHED_STEEL_GUID,    "pg_brushed_steel",     {0.72, 0.75, 0.79, 1.0}, 1.00, 0.34, {}, 0.0, {}, PG_TEX_METAL_NRM_GUID, PG_TEX_METAL_ORM_GUID},
		{PG_MAT_GOLD_GUID,             "pg_anodized_gold",     {0.96, 0.76, 0.28, 1.0}, 1.00, 0.14, {}, 0.0, {}, {}, {}},
		{PG_MAT_COPPER_GUID,           "pg_machined_copper",   {0.92, 0.48, 0.34, 1.0}, 1.00, 0.22, {}, 0.0, {}, {}, {}},
		{PG_MAT_CAR_PAINT_RED_GUID,    "pg_car_paint_crimson", {0.72, 0.06, 0.08, 1.0}, 0.82, 0.10, {}, 0.0, {}, {}, {}},
		{PG_MAT_MATTE_CONCRETE_GUID,   "pg_matte_concrete",    {0.70, 0.71, 0.69, 1.0}, 0.00, 0.88, {}, 0.0, PG_TEX_CONCRETE_ALB_GUID, PG_TEX_CONCRETE_NRM_GUID, PG_TEX_CONCRETE_ORM_GUID},
		{PG_MAT_DARK_BASALT_GUID,      "pg_dark_basalt",       {0.24, 0.26, 0.30, 1.0}, 0.00, 0.82, {}, 0.0, PG_TEX_BASALT_ALB_GUID,   PG_TEX_BASALT_NRM_GUID,   PG_TEX_BASALT_ORM_GUID},
		{PG_MAT_OLIVE_ARMOR_GUID,      "pg_olive_armor_steel", {0.28, 0.33, 0.26, 1.0}, 0.78, 0.38, {}, 0.0, {}, PG_TEX_METAL_NRM_GUID, PG_TEX_METAL_ORM_GUID},
		{PG_MAT_BLACK_RUBBER_GUID,     "pg_matte_rubber",      {0.08, 0.08, 0.09, 1.0}, 0.00, 0.92, {}, 0.0, {}, {}, {}},
		{PG_MAT_GLOSSY_OBSIDIAN_GUID,  "pg_glossy_obsidian",   {0.05, 0.06, 0.08, 1.0}, 0.15, 0.06, {}, 0.0, {}, {}, {}},
		{PG_MAT_STRIPE_TEAL_GUID,      "pg_accent_teal",       {0.08, 0.62, 0.68, 1.0}, 0.10, 0.45, {}, 0.0, {}, {}, {}},
		{PG_MAT_STRIPE_AMBER_GUID,     "pg_accent_amber",      {0.88, 0.58, 0.10, 1.0}, 0.20, 0.42, {}, 0.0, {}, {}, {}},
		{PG_MAT_EMISSIVE_CYAN_GUID,    "pg_emissive_cyan",     {0.06, 0.18, 0.24, 1.0}, 0.15, 0.35, {0.10, 0.85, 1.00}, 4.5, {}, {}, {}},
		{PG_MAT_EMISSIVE_MAGENTA_GUID, "pg_emissive_magenta",  {0.20, 0.04, 0.18, 1.0}, 0.10, 0.40, {1.00, 0.16, 0.82}, 4.2, {}, {}, {}},
		{PG_MAT_EMISSIVE_AMBER_GUID,   "pg_emissive_amber",    {0.24, 0.12, 0.03, 1.0}, 0.10, 0.38, {1.00, 0.58, 0.12}, 4.8, {}, {}, {}},
	}
}

pg_build_uv_sphere :: proc(slices, stacks: int, alloc := context.temp_allocator) -> ([dynamic]gfx.Vertex, [dynamic]u32) {
	verts := make([dynamic]gfx.Vertex, 0, (slices + 1) * (stacks + 1), alloc)
	inds  := make([dynamic]u32, 0, slices * stacks * 6, alloc)
	w := [4]u8{255, 255, 255, 255}
	r :: f32(0.5)

	for iy in 0 ..= stacks {
		v := f32(iy) / f32(stacks)
		phi := v * math.PI
		sin_p := math.sin(phi)
		cos_p := math.cos(phi)
		for ix in 0 ..= slices {
			u := f32(ix) / f32(slices)
			theta := u * 2.0 * math.PI
			n := [3]f32{sin_p * math.cos(theta), cos_p, sin_p * math.sin(theta)}
			append(&verts, gfx.Vertex{
				position = n * r,
				normal   = n,
				uv       = {u, v},
				color    = w,
			})
		}
	}

	stride := u32(slices + 1)
	for iy in 0 ..< stacks {
		for ix in 0 ..< slices {
			a := u32(iy) * stride + u32(ix)
			b := a + 1
			c := a + stride
			d := c + 1
			if iy != 0 {
				append(&inds, a, b, c)
			}
			if iy != stacks - 1 {
				append(&inds, b, d, c)
			}
		}
	}
	return verts, inds
}

@(private = "file")
_build_unit_cube :: proc(alloc := context.temp_allocator) -> ([dynamic]gfx.Vertex, [dynamic]u32) {
	verts := make([dynamic]gfx.Vertex, 0, 24, alloc)
	inds  := make([dynamic]u32, 0, 36, alloc)
	w := [4]u8{255, 255, 255, 255}
	h :: f32(0.5)

	faces := [6][5][3]f32{
		{{-h, -h,  h}, { h, -h,  h}, { h,  h,  h}, {-h,  h,  h}, { 0,  0,  1}}, // +Z
		{{ h, -h, -h}, {-h, -h, -h}, {-h,  h, -h}, { h,  h, -h}, { 0,  0, -1}}, // -Z
		{{ h, -h,  h}, { h, -h, -h}, { h,  h, -h}, { h,  h,  h}, { 1,  0,  0}}, // +X
		{{-h, -h, -h}, {-h, -h,  h}, {-h,  h,  h}, {-h,  h, -h}, {-1,  0,  0}}, // -X
		{{-h,  h,  h}, { h,  h,  h}, { h,  h, -h}, {-h,  h, -h}, { 0,  1,  0}}, // +Y
		{{-h, -h, -h}, { h, -h, -h}, { h, -h,  h}, {-h, -h,  h}, { 0, -1,  0}}, // -Y
	}
	uvs := [4][2]f32{{0, 1}, {1, 1}, {1, 0}, {0, 0}}

	for f in faces {
		bv := u32(len(verts))
		n := f[4]
		for k in 0 ..< 4 {
			append(&verts, gfx.Vertex{position = f[k], normal = n, uv = uvs[k], color = w})
		}
		append(&inds, bv + 0, bv + 1, bv + 2, bv + 0, bv + 2, bv + 3)
	}
	return verts, inds
}

@(private = "file")
_build_oct_pillar :: proc(sides: int = 12, alloc := context.temp_allocator) -> ([dynamic]gfx.Vertex, [dynamic]u32) {
	verts := make([dynamic]gfx.Vertex, 0, sides * 6 + 4, alloc)
	inds  := make([dynamic]u32, 0, sides * 12, alloc)
	w := [4]u8{255, 255, 255, 255}
	r :: f32(0.5)
	hy :: f32(0.5)

	// Smooth-ish side walls + flat caps
	for i in 0 ..< sides {
		u0 := f32(i) / f32(sides)
		u1 := f32(i + 1) / f32(sides)
		a0 := u0 * 2.0 * math.PI
		a1 := u1 * 2.0 * math.PI
		n0 := [3]f32{math.cos(a0), 0, math.sin(a0)}
		n1 := [3]f32{math.cos(a1), 0, math.sin(a1)}
		bv := u32(len(verts))
		append(&verts,
			gfx.Vertex{position = {n0.x * r, -hy, n0.z * r}, normal = n0, uv = {u0, 1}, color = w},
			gfx.Vertex{position = {n1.x * r, -hy, n1.z * r}, normal = n1, uv = {u1, 1}, color = w},
			gfx.Vertex{position = {n1.x * r,  hy, n1.z * r}, normal = n1, uv = {u1, 0}, color = w},
			gfx.Vertex{position = {n0.x * r,  hy, n0.z * r}, normal = n0, uv = {u0, 0}, color = w},
		)
		append(&inds, bv + 0, bv + 2, bv + 1, bv + 0, bv + 3, bv + 2)
	}

	top_c := u32(len(verts))
	append(&verts, gfx.Vertex{position = {0, hy, 0}, normal = {0, 1, 0}, uv = {0.5, 0.5}, color = w})
	bot_c := u32(len(verts))
	append(&verts, gfx.Vertex{position = {0, -hy, 0}, normal = {0, -1, 0}, uv = {0.5, 0.5}, color = w})
	for i in 0 ..< sides {
		a0 := f32(i) / f32(sides) * 2.0 * math.PI
		a1 := f32(i + 1) / f32(sides) * 2.0 * math.PI
		p0 := [3]f32{math.cos(a0) * r, 0, math.sin(a0) * r}
		p1 := [3]f32{math.cos(a1) * r, 0, math.sin(a1) * r}
		tv := u32(len(verts))
		append(&verts,
			gfx.Vertex{position = {p0.x, hy, p0.z}, normal = {0, 1, 0}, uv = {0.5 + p0.x, 0.5 + p0.z}, color = w},
			gfx.Vertex{position = {p1.x, hy, p1.z}, normal = {0, 1, 0}, uv = {0.5 + p1.x, 0.5 + p1.z}, color = w},
		)
		append(&inds, top_c, tv + 1, tv + 0)
		bvv := u32(len(verts))
		append(&verts,
			gfx.Vertex{position = {p0.x, -hy, p0.z}, normal = {0, -1, 0}, uv = {0.5 + p0.x, 0.5 + p0.z}, color = w},
			gfx.Vertex{position = {p1.x, -hy, p1.z}, normal = {0, -1, 0}, uv = {0.5 + p1.x, 0.5 + p1.z}, color = w},
		)
		append(&inds, bot_c, bvv + 0, bvv + 1)
	}
	return verts, inds
}

// Watertight rounded 1x1x1 beveled crate mesh using exact SDF clamp projection so
// shared edges & corners evaluate identical 3D positions with zero corner spikes.
pg_build_beveled_crate :: proc(alloc := context.temp_allocator) -> ([dynamic]gfx.Vertex, [dynamic]u32) {
	N :: 6
	h :: f32(0.5)
	bevel :: f32(0.075)
	inner := h - bevel

	verts := make([dynamic]gfx.Vertex, 0, 6 * N * N, alloc)
	inds  := make([dynamic]u32, 0, 6 * (N - 1) * (N - 1) * 6, alloc)
	w := [4]u8{255, 255, 255, 255}

	face_axes := [6][3][3]f32{
		{{ 1, 0, 0}, {0,  1, 0}, { 0,  0,  1}}, // +Z
		{{-1, 0, 0}, {0,  1, 0}, { 0,  0, -1}}, // -Z
		{{ 0, 0,-1}, {0,  1, 0}, { 1,  0,  0}}, // +X
		{{ 0, 0, 1}, {0,  1, 0}, {-1,  0,  0}}, // -X
		{{ 1, 0, 0}, {0,  0,-1}, { 0,  1,  0}}, // +Y
		{{ 1, 0, 0}, {0,  0, 1}, { 0, -1,  0}}, // -Y
	}
	mid := inner + bevel * 0.45
	grid_u := [N]f32{-h, -mid, -inner, +inner, +mid, +h}

	for fa in face_axes {
		u_ax := fa[0]
		v_ax := fa[1]
		n_ax := fa[2]
		bv := u32(len(verts))
		for iy in 0 ..< N {
			for ix in 0 ..< N {
				gu := grid_u[ix]
				gv := grid_u[iy]
				q := n_ax * h + u_ax * gu + v_ax * gv
				core := [3]f32{
					clamp(q.x, -inner, inner),
					clamp(q.y, -inner, inner),
					clamp(q.z, -inner, inner),
				}
				n := linalg.normalize0(q - core)
				p := core + n * bevel
				append(&verts, gfx.Vertex{
					position = p,
					normal   = n,
					uv       = {gu + 0.5, gv + 0.5},
					color    = w,
				})
			}
		}
		for iy in 0 ..< N - 1 {
			for ix in 0 ..< N - 1 {
				a := bv + u32(iy * N + ix)
				b := a + 1
				c := a + u32(N)
				d := c + 1
				append(&inds, a, b, d, a, d, c)
			}
		}
	}
	return verts, inds
}

_pg_hash2d :: #force_inline proc(x, y, seed: i32, period: i32) -> f32 {
	px := ((x % period) + period) % period
	py := ((y % period) + period) % period
	h := u32(px) * 374761393 + u32(py) * 668265263 + u32(seed) * 1442695041
	h = (h ~ (h >> 13)) * 1274126177
	h = h ~ (h >> 16)
	return f32(h & 0xFFFF) / 65535.0
}

_pg_vnoise_tile :: proc(u, v: f32, cells: i32, seed: i32) -> f32 {
	gx := u * f32(cells)
	gy := v * f32(cells)
	ix := i32(math.floor(gx))
	iy := i32(math.floor(gy))
	fx := gx - f32(ix)
	fy := gy - f32(iy)
	sx := fx * fx * (3.0 - 2.0 * fx)
	sy := fy * fy * (3.0 - 2.0 * fy)
	n00 := _pg_hash2d(ix,     iy,     seed, cells)
	n10 := _pg_hash2d(ix + 1, iy,     seed, cells)
	n01 := _pg_hash2d(ix,     iy + 1, seed, cells)
	n11 := _pg_hash2d(ix + 1, iy + 1, seed, cells)
	nx0 := n00 + (n10 - n00) * sx
	nx1 := n01 + (n11 - n01) * sx
	return nx0 + (nx1 - nx0) * sy
}

_pg_fbm_tile :: proc(u, v: f32, base_cells: i32, seed: i32) -> f32 {
	val := f32(0)
	amp := f32(0.55)
	norm := f32(0)
	cells := base_cells
	for o in 0 ..< 4 {
		val += _pg_vnoise_tile(u, v, cells, seed + i32(o) * 97) * amp
		norm += amp
		amp *= 0.5
		cells *= 2
	}
	return val / norm
}

// Builds & uploads crisp tileable procedural architectural concrete / basalt / brushed metal textures.
_pg_register_procedural_textures :: proc() {
	RES :: 512
	N   :: RES * RES

	h_conc := make([]f32, N, context.temp_allocator)
	alb    := make([]u8, N * 4, context.temp_allocator)
	nrm    := make([]u8, N * 4, context.temp_allocator)
	orm    := make([]u8, N * 4, context.temp_allocator)

	// 1. Architectural Cast Concrete Formwork Panels (2x2 panels per tile + crisp chamfer seams + tie-rod cones + micro grain)
	for y in 0 ..< RES {
		v := f32(y) / f32(RES)
		py := (v * 2.0) - math.floor(v * 2.0)
		pan_y := i32(math.floor(v * 2.0))
		seam_y := min(py, 1.0 - py)
		for x in 0 ..< RES {
			u := f32(x) / f32(RES)
			px := (u * 2.0) - math.floor(u * 2.0)
			pan_x := i32(math.floor(u * 2.0))
			seam_x := min(px, 1.0 - px)

			seam_d := min(seam_x, seam_y)
			seam_groove := f32(1.0) - math.smoothstep(f32(0.005), f32(0.017), seam_d)

			// 4 crisp formwork tie-rod recesses per panel with subtle raised collar lip
			dimple := f32(0.0)
			lip := f32(0.0)
			tx := min(abs(px - 0.16), abs(px - 0.84))
			ty := min(abs(py - 0.16), abs(py - 0.84))
			dr := math.sqrt(tx * tx + ty * ty)
			if dr < 0.042 {
				dimple = 1.0 - math.smoothstep(f32(0.012), f32(0.026), dr)
				lip = (1.0 - abs(dr - 0.030) / 0.010)
				lip = clamp(lip, 0.0, 1.0) * 0.12
			}

			panel_tint := (_pg_hash2d(pan_x, pan_y, 313, 2) - 0.5) * 0.06
			macro := _pg_fbm_tile(u, v, 8, 17)
			grain := _pg_vnoise_tile(u, v, 96, 91)
			height := clamp(0.55 + (macro - 0.5) * 0.14 + (grain - 0.5) * 0.16 + panel_tint + lip - seam_groove * 0.48 - dimple * 0.36, 0.0, 1.0)
			idx := y * RES + x
			h_conc[idx] = height

			ao_val := clamp(1.0 - seam_groove * 0.46 - dimple * 0.34 - (1.0 - macro) * 0.04, 0.38, 1.0)
			luma := clamp(0.76 + panel_tint + (macro - 0.5) * 0.06 + (grain - 0.5) * 0.07 - seam_groove * 0.25 - dimple * 0.20, 0.34, 0.98)
			rough_mul := clamp(0.88 + (1.0 - macro) * 0.10 + seam_groove * 0.10, 0.72, 1.0)

			p4 := idx * 4
			c_u8 := u8(clamp(luma * 255.0, 0.0, 255.0))
			alb[p4 + 0] = c_u8
			alb[p4 + 1] = c_u8
			alb[p4 + 2] = u8(clamp((luma * 0.99) * 255.0, 0.0, 255.0))
			alb[p4 + 3] = 255

			orm[p4 + 0] = u8(clamp(ao_val * 255.0, 0.0, 255.0))
			orm[p4 + 1] = u8(clamp(rough_mul * 255.0, 0.0, 255.0))
			orm[p4 + 2] = 0
			orm[p4 + 3] = 255
		}
	}
	for y in 0 ..< RES {
		ym := (y - 1 + RES) % RES
		yp := (y + 1) % RES
		for x in 0 ..< RES {
			xm := (x - 1 + RES) % RES
			xp := (x + 1) % RES
			dx := (h_conc[y * RES + xp] - h_conc[y * RES + xm]) * 2.4
			dy := (h_conc[yp * RES + x] - h_conc[ym * RES + x]) * 2.4
			nn := linalg.normalize0([3]f32{-dx, -dy, 1.0})
			p4 := (y * RES + x) * 4
			nrm[p4 + 0] = u8(clamp((nn.x * 0.5 + 0.5) * 255.0, 0.0, 255.0))
			nrm[p4 + 1] = u8(clamp((nn.y * 0.5 + 0.5) * 255.0, 0.0, 255.0))
			nrm[p4 + 2] = u8(clamp((nn.z * 0.5 + 0.5) * 255.0, 0.0, 255.0))
			nrm[p4 + 3] = 255
		}
	}
	_, _ = engine.texture_upsert_procedural(PG_TEX_CONCRETE_ALB_GUID, alb, RES, RES)
	_, _ = engine.texture_upsert_procedural(PG_TEX_CONCRETE_NRM_GUID, nrm, RES, RES)
	_, _ = engine.texture_upsert_procedural(PG_TEX_CONCRETE_ORM_GUID, orm, RES, RES)

	// 2. Honed Dark Basalt Flooring Tile: glossy polished stone interior (~0.29 roughness) + crisp matte mortar grout (~0.82 roughness)
	for y in 0 ..< RES {
		v := f32(y) / f32(RES)
		sy := min(v, 1.0 - v)
		for x in 0 ..< RES {
			u := f32(x) / f32(RES)
			sx := min(u, 1.0 - u)
			edge_d := min(sx, sy)
			border := f32(1.0) - math.smoothstep(f32(0.004), f32(0.013), edge_d)
			bevel_lip := clamp(1.0 - abs(edge_d - 0.015) / 0.006, 0.0, 1.0) * 0.08
			f1 := _pg_fbm_tile(u, v, 10, 401)
			f2 := _pg_vnoise_tile(u, v, 80, 709)
			idx := y * RES + x
			h_conc[idx] = clamp(0.52 + (f1 - 0.5) * 0.14 + (f2 - 0.5) * 0.12 + bevel_lip - border * 0.38, 0.0, 1.0)
			luma := clamp(0.80 + (f1 - 0.5) * 0.12 + (f2 - 0.5) * 0.10 - border * 0.30, 0.28, 1.0)
			ao_b := clamp(1.0 - border * 0.48 - (1.0 - f1) * 0.05, 0.44, 1.0)
			// Base roughness = 0.82 -> orm.g ~ 0.48 on honed stone (~0.39 satin-matte, zero screen-border SSR band!) and 1.0 in mortar seams
			r_tile := clamp(0.46 + (1.0 - f1) * 0.10 + (f2 - 0.5) * 0.05, 0.40, 0.58)
			r_orm  := linalg.lerp(r_tile, f32(1.0), border)
			p4 := idx * 4
			alb[p4 + 0] = u8(clamp(luma * 245.0, 0.0, 255.0))
			alb[p4 + 1] = u8(clamp(luma * 250.0, 0.0, 255.0))
			alb[p4 + 2] = u8(clamp(luma * 255.0, 0.0, 255.0))
			alb[p4 + 3] = 255

			orm[p4 + 0] = u8(clamp(ao_b * 255.0, 0.0, 255.0))
			orm[p4 + 1] = u8(clamp(r_orm * 255.0, 0.0, 255.0))
			orm[p4 + 2] = 0
			orm[p4 + 3] = 255
		}
	}
	for y in 0 ..< RES {
		ym := (y - 1 + RES) % RES
		yp := (y + 1) % RES
		for x in 0 ..< RES {
			xm := (x - 1 + RES) % RES
			xp := (x + 1) % RES
			dx := (h_conc[y * RES + xp] - h_conc[y * RES + xm]) * 2.6
			dy := (h_conc[yp * RES + x] - h_conc[ym * RES + x]) * 2.6
			nn := linalg.normalize0([3]f32{-dx, -dy, 1.0})
			p4 := (y * RES + x) * 4
			nrm[p4 + 0] = u8(clamp((nn.x * 0.5 + 0.5) * 255.0, 0.0, 255.0))
			nrm[p4 + 1] = u8(clamp((nn.y * 0.5 + 0.5) * 255.0, 0.0, 255.0))
			nrm[p4 + 2] = u8(clamp((nn.z * 0.5 + 0.5) * 255.0, 0.0, 255.0))
			nrm[p4 + 3] = 255
		}
	}
	_, _ = engine.texture_upsert_procedural(PG_TEX_BASALT_ALB_GUID, alb, RES, RES)
	_, _ = engine.texture_upsert_procedural(PG_TEX_BASALT_NRM_GUID, nrm, RES, RES)
	_, _ = engine.texture_upsert_procedural(PG_TEX_BASALT_ORM_GUID, orm, RES, RES)

	// 3. Brushed Armor / Steel Micro-Brush Normal + ORM
	for y in 0 ..< RES {
		v := f32(y) / f32(RES)
		row_n := _pg_vnoise_tile(0.25, v, 96, 881)
		for x in 0 ..< RES {
			u := f32(x) / f32(RES)
			fine := _pg_vnoise_tile(u * 0.25, v, 64, 991)
			idx := y * RES + x
			h_conc[idx] = clamp(0.5 + (row_n - 0.5) * 0.32 + (fine - 0.5) * 0.14, 0.0, 1.0)
			p4 := idx * 4
			r_mod := clamp(0.84 + (row_n - 0.5) * 0.28 + (fine - 0.5) * 0.12, 0.55, 1.0)
			orm[p4 + 0] = 245
			orm[p4 + 1] = u8(clamp(r_mod * 255.0, 0.0, 255.0))
			orm[p4 + 2] = 0
			orm[p4 + 3] = 255
		}
	}
	for y in 0 ..< RES {
		ym := (y - 1 + RES) % RES
		yp := (y + 1) % RES
		for x in 0 ..< RES {
			xm := (x - 1 + RES) % RES
			xp := (x + 1) % RES
			dx := (h_conc[y * RES + xp] - h_conc[y * RES + xm]) * 1.4
			dy := (h_conc[yp * RES + x] - h_conc[ym * RES + x]) * 1.4
			nn := linalg.normalize0([3]f32{-dx, -dy, 1.0})
			p4 := (y * RES + x) * 4
			nrm[p4 + 0] = u8(clamp((nn.x * 0.5 + 0.5) * 255.0, 0.0, 255.0))
			nrm[p4 + 1] = u8(clamp((nn.y * 0.5 + 0.5) * 255.0, 0.0, 255.0))
			nrm[p4 + 2] = u8(clamp((nn.z * 0.5 + 0.5) * 255.0, 0.0, 255.0))
			nrm[p4 + 3] = 255
		}
	}
	_, _ = engine.texture_upsert_procedural(PG_TEX_METAL_NRM_GUID, nrm, RES, RES)
	_, _ = engine.texture_upsert_procedural(PG_TEX_METAL_ORM_GUID, orm, RES, RES)
}

_pg_register_preview_mat :: proc(
	guid: engine.Asset_GUID,
	color: [4]f32,
	metallic, roughness: f32,
	em_col: [3]f32 = {},
	em_int: f32 = 0.0,
	tex_guid: engine.Asset_GUID = {},
	normal_guid: engine.Asset_GUID = {},
	orm_guid: engine.Asset_GUID = {},
) {
	m: engine.Material
	engine.reset_Material(&m)
	defer engine.cleanup_Material(&m)
	m.shader             = .Lit
	m.color              = color
	m.metallic           = metallic
	m.roughness          = roughness
	m.emission_color     = em_col
	m.emission_intensity = em_int
	m.texture            = tex_guid
	m.normal_map         = normal_guid
	m.normal_scale       = 1.0
	m.orm_map            = orm_guid
	m.ao_strength        = 0.85
	engine.material_preview(guid, m)
}

@(private = "package")
_pg_assets_ready: bool

// Registers all procedural calibration meshes and the full 5x5 + 15-hero PBR material library.
proving_ground_ensure_assets :: proc() {
	if _pg_assets_ready &&
	   engine.mesh_is_cached(PROVING_SPHERE_GUID) &&
	   engine.mesh_is_cached(PROVING_CUBE_GUID) &&
	   engine.mesh_is_cached(PROVING_PILLAR_GUID) &&
	   engine.mesh_is_cached(PROVING_BEVEL_CRATE_GUID) {
		return
	}
	_pg_register_procedural_textures()

	sv, si := pg_build_uv_sphere(64, 32, context.temp_allocator)
	engine.mesh_upsert_procedural(PROVING_SPHERE_GUID, sv[:], si[:], nil, true, false)

	cv, ci := _build_unit_cube(context.temp_allocator)
	engine.mesh_upsert_procedural(PROVING_CUBE_GUID, cv[:], ci[:], nil, true, false)

	pv, pi := _build_oct_pillar(12, context.temp_allocator)
	engine.mesh_upsert_procedural(PROVING_PILLAR_GUID, pv[:], pi[:], nil, true, false)

	bv, bi := pg_build_beveled_crate(context.temp_allocator)
	engine.mesh_upsert_procedural(PROVING_BEVEL_CRATE_GUID, bv[:], bi[:], nil, true, false)

	m_steps := PG_MAT_METALLIC_STEPS
	r_steps := PG_MAT_ROUGHNESS_STEPS
	for m_i in 0 ..< 5 {
		for r_i in 0 ..< 5 {
			_pg_register_preview_mat(
				pg_matrix_mat_guid(m_i, r_i),
				{0.84, 0.80, 0.75, 1.0},
				m_steps[m_i],
				r_steps[r_i],
			)
		}
	}

	heroes := pg_hero_material_defs()
	for h in heroes {
		_pg_register_preview_mat(h.guid, h.color, h.metallic, h.roughness, h.emission_color, h.emission_intensity, h.tex_guid, h.normal_guid, h.orm_guid)
	}
	_pg_assets_ready = true
}

// Removes procedural meshes & materials registered by Proving Ground (used by clean test teardowns).
proving_ground_unload_procedural_assets :: proc() {
	_pg_assets_ready = false
	engine.mesh_remove_procedural(PROVING_SPHERE_GUID, false)
	engine.mesh_remove_procedural(PROVING_CUBE_GUID, false)
	engine.mesh_remove_procedural(PROVING_PILLAR_GUID, false)
	engine.mesh_remove_procedural(PROVING_BEVEL_CRATE_GUID, false)
	engine.texture_unload(PG_TEX_CONCRETE_ALB_GUID)
	engine.texture_unload(PG_TEX_CONCRETE_NRM_GUID)
	engine.texture_unload(PG_TEX_CONCRETE_ORM_GUID)
	engine.texture_unload(PG_TEX_BASALT_ALB_GUID)
	engine.texture_unload(PG_TEX_BASALT_NRM_GUID)
	engine.texture_unload(PG_TEX_BASALT_ORM_GUID)
	engine.texture_unload(PG_TEX_METAL_NRM_GUID)
	engine.texture_unload(PG_TEX_METAL_ORM_GUID)
	for m_i in 0 ..< 5 {
		for r_i in 0 ..< 5 {
			engine.material_unload(pg_matrix_mat_guid(m_i, r_i))
		}
	}
	for h in pg_hero_material_defs() {
		engine.material_unload(h.guid)
	}
}

// Exports all 40 calibrated PBR materials (`5x5 Matrix` + `15 Hero`) as real inspectable `.mat` files under `assets/materials/proving_ground/`.
proving_ground_export_mat_files :: proc(base_dir: string = "assets/materials/proving_ground") -> int {
	if !engine.path_is_writable_in_active_project(base_dir) do return 0
	_ = os.make_directory_all(base_dir)
	written := 0

	write_one :: proc(
		path: string,
		color: [4]f32,
		metallic, roughness: f32,
		em_col: [3]f32,
		em_int: f32,
		tex_guid: engine.Asset_GUID = {},
		normal_guid: engine.Asset_GUID = {},
		orm_guid: engine.Asset_GUID = {},
	) -> bool {
		m: engine.Material
		engine.reset_Material(&m)
		defer engine.cleanup_Material(&m)
		m.shader             = .Lit
		m.color              = color
		m.metallic           = metallic
		m.roughness          = roughness
		m.emission_color     = em_col
		m.emission_intensity = em_int
		m.texture            = tex_guid
		m.normal_map         = normal_guid
		m.normal_scale       = 1.0
		m.orm_map            = orm_guid
		m.ao_strength        = 0.85
		return engine.material_save_to_file(path, m)
	}

	m_steps := PG_MAT_METALLIC_STEPS
	r_steps := PG_MAT_ROUGHNESS_STEPS
	for m_i in 0 ..< 5 {
		for r_i in 0 ..< 5 {
			path := fmt.tprintf("%s/matrix_m%02d_r%02d.mat", base_dir, int(m_steps[m_i] * 100), int(r_steps[r_i] * 100))
			if write_one(path, {0.84, 0.80, 0.75, 1.0}, m_steps[m_i], r_steps[r_i], {}, 0.0) {
				written += 1
			}
		}
	}
	for h in pg_hero_material_defs() {
		path := fmt.tprintf("%s/%s.mat", base_dir, h.file_slug)
		if write_one(path, h.color, h.metallic, h.roughness, h.emission_color, h.emission_intensity, h.tex_guid, h.normal_guid, h.orm_guid) {
			written += 1
		}
	}
	return written
}

// Exports 5 standalone, copy-paste-ready Odin SDF VFX example scripts under `assets/scripts/vfx_examples/`.
proving_ground_export_vfx_odin_examples :: proc(base_dir: string = "assets/scripts/vfx_examples") -> int {
	if !engine.path_is_writable_in_active_project(base_dir) do return 0
	_ = os.make_directory_all(base_dir)
	pkg_name, _ := engine.expected_odin_package_for_dir(base_dir, "", context.temp_allocator)
	if pkg_name == "" do pkg_name = "vfx_examples"
	pkg_hdr := fmt.tprintf("package %s", pkg_name)
	written := 0

	examples := [5][2]string{
		{"01_sdf_plasma_cascade.odin", `package vfx_examples

// Showcase 1: Sweeping HDR Plasma Cascade + Async GPU -> CPU SDF Impact Callback.
// Attach to any entity with a GPU_VFX_Emitter set to .SDF_Sparks & sdf_mode = .Bounce.

import "core:math"
import hot "haati:engine/hot_api"
import "haati:engine/vfx"

@(hot_proc)
example_plasma_cascade_tick :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame == nil do return
	phase := hot.slot_ref_f32(&frame.inputs[2])
	home  := hot.slot_ref_vec3(&frame.inputs[3])
	if phase == nil || home == nil do return
	if phase^ <= 0.00001 do home^ = hot.get_world_pos(api, self)
	prev_t := phase^
	phase^ += dt

	if pos := hot.pos_ref(api, self); pos != nil {
		pos.x = home.x + math.sin(phase^ * 2.4) * 2.0
	}
	mix_k := 0.5 + 0.5 * math.sin(phase^ * 0.9)
	vfx.set_color(
		api,
		self,
		{math.lerp(f32(3.6), f32(0.45), mix_k), math.lerp(f32(1.45), f32(2.35), mix_k), math.lerp(f32(0.28), f32(3.85), mix_k), 1.0},
		{1.0, 0.25, 0.85, 0.0},
	)
	if math.floor(phase^ / 2.0) > math.floor(prev_t / 2.0) {
		vfx.emit_burst(api, self, 160, {}, false)
	}
}

@(hot_proc)
example_on_sdf_impact :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame == nil || api == nil do return
	hit_pos   := hot.slot_read_vec3(&frame.inputs[0])
	hit_nrm   := hot.slot_read_vec3(&frame.inputs[1])
	impact_sp := hot.slot_read_f32(&frame.inputs[2])
	if impact_sp > 4.0 && api.emit_gameplay_event != nil {
		emit_pos := hit_pos + hit_nrm * 0.04
		_ = api.emit_gameplay_event("VFX.Spark.Hit", self, {}, {emit_pos.x, emit_pos.y, emit_pos.z, impact_sp}, 0)
	}
}
`},
		{"02_sdf_thermal_chimney.odin", `package vfx_examples

// Showcase 2: Thermal Chimney — Rising embers couple thermal heat into spatial-hash smoke.
// Pair an .SDF_Sparks ember emitter (heat_emission = 4.2) with a .Volumetric_Smoke
// emitter using p2p_mode = .Heat_Smoke and sdf_mode = .Slide.

import "core:math"
import hot "haati:engine/hot_api"
import "haati:engine/vfx"

@(hot_proc)
example_thermal_hearth_tick :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame == nil do return
	phase := hot.slot_ref_f32(&frame.inputs[2])
	if phase == nil do return
	prev_t := phase^
	phase^ += dt

	surge := 0.5 + 0.5 * math.sin(phase^ * 1.4)
	vfx.set_rate(api, self, 140.0 + surge * 95.0)
	if math.floor(phase^ / 3.0) > math.floor(prev_t / 3.0) {
		vfx.emit_burst(api, self, 36, {}, false)
	}
}
`},
		{"03_sdf_helix_ribbons.odin", `package vfx_examples

// Showcase 3: Helical 64-Node HDR Energy Ribbons colliding with World SDF architecture.
// Attach to a GPU_VFX_Emitter configured with .Energy_Ribbon and sdf_mode = .Bounce.

import "core:math"
import hot "haati:engine/hot_api"
import "haati:engine/vfx"

@(hot_proc)
example_helix_ribbons_tick :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame == nil do return
	phase := hot.slot_ref_f32(&frame.inputs[2])
	home  := hot.slot_ref_vec3(&frame.inputs[3])
	if phase == nil || home == nil do return
	if phase^ <= 0.00001 do home^ = hot.get_world_pos(api, self)
	phase^ += dt

	ang := phase^ * 1.9
	att := [3]f32{
		home.x + math.cos(ang) * 2.6,
		home.y + 1.85 + math.sin(phase^ * 2.6) * 1.3,
		home.z + math.sin(ang) * 2.6,
	}
	vfx.set_attractor(api, self, att, 10.5)
}
`},
		{"04_sdf_boids_aviary.odin", `package vfx_examples

// Showcase 4: Zero-CPU GPU Spatial-Hash Boids Swarm chasing an orbital figure-8 lure
// while automatically banking around pillars via World SDF.

import "core:math"
import hot "haati:engine/hot_api"
import "haati:engine/vfx"

@(hot_proc)
example_boids_flock_tick :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame == nil do return
	phase := hot.slot_ref_f32(&frame.inputs[2])
	home  := hot.slot_ref_vec3(&frame.inputs[3])
	if phase == nil || home == nil do return
	if phase^ <= 0.00001 do home^ = hot.get_world_pos(api, self)
	phase^ += dt

	lure := [3]f32{
		home.x + math.sin(phase^ * 1.15) * 2.45,
		home.y + 0.45 + math.sin(phase^ * 2.30) * 0.65,
		home.z + math.sin(phase^ * 0.575) * 2.15,
	}
	vfx.set_attractor(api, self, lure, 7.5)
}
`},
		{"05_sdf_fluid_aqueduct.odin", `package vfx_examples

// Showcase 5: Hydro-SDF Aqueduct — Cohesive Screen-Space Fluid Rendering (.Liquid_Gel)
// flowing as one unified glossy liquid ribbon around a CSG splitter wedge.
// Attach to a GPU_VFX_Emitter with .Liquid_Gel, sdf_mode = .Slide, p2p_mode = .Fluid.

import "core:math"
import hot "haati:engine/hot_api"
import "haati:engine/vfx"

@(hot_proc)
example_fluid_fountain_tick :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame == nil do return
	phase := hot.slot_ref_f32(&frame.inputs[2])
	home  := hot.slot_ref_vec3(&frame.inputs[3])
	if phase == nil || home == nil do return
	if phase^ <= 0.00001 do home^ = hot.get_world_pos(api, self)
	phase^ += dt

	if pos := hot.pos_ref(api, self); pos != nil {
		pos.x = home.x + math.sin(phase^ * 1.15) * 0.42
	}
	wave := 0.5 + 0.5 * math.sin(phase^ * 1.4)
	vfx.set_rate(api, self, 440.0 + wave * 90.0)
}
`},
	}

	for ex in examples {
		path := fmt.tprintf("%s/%s", base_dir, ex[0])
		src := ex[1]
		if pkg_name != "vfx_examples" {
			src, _ = strings.replace(ex[1], "package vfx_examples", pkg_hdr, 1, context.temp_allocator)
		}
		if !engine.path_is_writable_in_active_project(path) do continue
		if engine.os_write_file_atomic(path, transmute([]u8)src) {
			written += 1
		}
	}
	return written
}
