package hierarchy

// Unified Node & Component Catalog — single source of truth for creating
// Nodes, multi-component Node Bundles, Components (with automatic companion
// resolution), Blueprints (.bodin), and Testing Levels across the
// Inspector, Scene Hierarchy, and Scene3D Viewport (`Shift+A` / Right-Click).

import "core:encoding/uuid"
import "core:fmt"
import "core:mem"
import "core:path/filepath"
import "core:strings"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import "haati:editor/icons"
import inspector "haati:editor/inspector"
import thm "haati:editor/theme"
import undo "haati:editor/undo"
import vs "haati:editor/visual_script"
import "haati:editor/widgets"
import hooks "haati:editor/plugin_hooks"

// Callback wired by `inspector_panel` so newly created scripts show in its quick-attach banner
// without introducing a cycle back from `hierarchy` to `inspector_panel`.
on_script_created: proc(struct_name, norm_path: string)

Catalog_Mode :: enum {
	Add_Node,
	Attach_Component,
}

Catalog_Category :: enum {
	All = 0,
	Render_3D,
	Physics_3D,
	Anim_Rig,
	AI_Nav,
	TwoD_UI,
	Audio,
	Timeline,
	Testing_Levels,
	Scripts,
	Misc,
}

Catalog_PG_Build_Kind :: hooks.Catalog_PG_Build_Kind

Catalog_Light_Preset :: enum {
	None,
	Directional,
	Point,
	Spot,
}

Catalog_Bundle_Spec :: struct {
	name:          string,
	node_name:     string,
	category:      Catalog_Category,
	primary_key:   engine.TypeKey,
	keys:          []engine.TypeKey,
	light_preset:  Catalog_Light_Preset,
	pg_build_kind: Catalog_PG_Build_Kind,
	desc:          string,
}

Catalog_Item_Kind :: enum {
	Bundle,
	Component_Node,
	Component_Attach,
	Blueprint,
}

Catalog_Item :: struct {
	kind:          Catalog_Item_Kind,
	name:          string,
	node_name:     string,
	category:      Catalog_Category,
	primary_key:   engine.TypeKey,
	keys:          []engine.TypeKey,
	light_preset:  Catalog_Light_Preset,
	pg_build_kind: Catalog_PG_Build_Kind,
	bp_path:       string,
	src_path:      string,
	desc:          string,
	icon:          cstring,
	col:           im.Vec4,
	badge_tag:     string,
	already_has:   bool,
}

CATALOG_MODAL_TITLE :: "Haati Node & Component Catalog"

@(private = "file")
_uc_open: bool = false
@(private = "file")
_uc_open_pending: bool = false
@(private = "file")
_uc_mode: Catalog_Mode = .Add_Node
@(private = "file")
_uc_cat: Catalog_Category = .All
@(private = "file")
_uc_highlight_idx: int = 0
@(private = "file")
_uc_target_tH: engine.Transform_Handle = {}
@(private = "file")
_uc_parent_tH: engine.Transform_Handle = {}
@(private = "file")
_uc_force_root: bool = false
@(private = "file")
_uc_use_world_pos: bool = false
@(private = "file")
_uc_world_pos: [3]f32
@(private = "file")
_uc_search_buf: [128]u8
@(private = "file")
_uc_new_script_mode: bool = false
@(private = "file")
_uc_new_script_focus: bool = false
@(private = "file")
_uc_new_script_name_buf: [128]u8
@(private = "file")
_uc_new_script_folder_buf: [256]u8

@(private = "file")
_CUBE_MESH_GUID_STR :: "9b978885-12f8-4d30-be4d-d9c2c2074477"
@(private = "file")
_DEFAULT_MAT_GUID_STR :: "86518465-b823-4eb9-b3f5-c0deef450fc6"

@(private = "file")
_CATALOG_BUNDLES := [?]Catalog_Bundle_Spec{
	// 3D & Rendering
	{
		name         = "Mesh",
		node_name    = "Mesh",
		category     = .Render_3D,
		primary_key  = .MeshRenderer,
		keys         = {.MeshFilter, .MeshRenderer},
		desc         = "3D Mesh entity (Transform + MeshFilter + MeshRenderer with default cube & PBR material).",
	},
	{
		name         = "SkinnedMesh",
		node_name    = "SkinnedMesh",
		category     = .Render_3D,
		primary_key  = .SkinnedMeshRenderer,
		keys         = {.MeshFilter, .SkinnedMeshRenderer},
		desc         = "Skeletal animated 3D mesh (Transform + MeshFilter + SkinnedMeshRenderer).",
	},
	{
		name         = "CSG Volume",
		node_name    = "CSGVolume",
		category     = .Render_3D,
		primary_key  = .CSGVolume,
		keys         = {.CSGVolume},
		desc         = "Destructible CSG / .fmesh blockout volume with GPU soft-deform & voxel cutting.",
	},
	{
		name         = "Camera 3D",
		node_name    = "Camera3D",
		category     = .Render_3D,
		primary_key  = .Camera,
		keys         = {.Camera},
		desc         = "Perspective camera (Transform + Camera).",
	},
	{
		name         = "Directional Light (Sun)",
		node_name    = "DirectionalLight3D",
		category     = .Render_3D,
		primary_key  = .Light,
		keys         = {.Light},
		light_preset = .Directional,
		desc         = "Sun directional light angled for shadows (Transform + Light).",
	},
	{
		name         = "Point Light (Omni)",
		node_name    = "PointLight3D",
		category     = .Render_3D,
		primary_key  = .Light,
		keys         = {.Light},
		light_preset = .Point,
		desc         = "Omnidirectional local light with shadow casting (Transform + Light).",
	},
	{
		name         = "Spot Light (Cone)",
		node_name    = "SpotLight3D",
		category     = .Render_3D,
		primary_key  = .Light,
		keys         = {.Light},
		light_preset = .Spot,
		desc         = "Conical spot light with shadow casting (Transform + Light).",
	},
	{
		name         = "Reflection Probe",
		node_name    = "ReflectionProbe",
		category     = .Render_3D,
		primary_key  = .ReflectionProbe,
		keys         = {.ReflectionProbe},
		desc         = "Cubemap environment reflection & diffuse GI probe.",
	},
	{
		name         = "GPU VFX Emitter",
		node_name    = "GPU_VFX_Emitter",
		category     = .Render_3D,
		primary_key  = .GPU_VFX_Emitter,
		keys         = {.GPU_VFX_Emitter},
		desc         = "GPU-only AAA SDF particle, smoke & ribbon emitter (Transform + GPU_VFX_Emitter).",
	},
	// Physics 3D
	{
		name         = "RigidBody 3D",
		node_name    = "RigidBody3D",
		category     = .Physics_3D,
		primary_key  = .Rigidbody,
		keys         = {.Rigidbody, .BoxCollider},
		desc         = "Dynamic physics body + box collider (Transform + Rigidbody + BoxCollider).",
	},
	{
		name         = "SpringArm 3D (Camera Boom)",
		node_name    = "SpringArm3D",
		category     = .Physics_3D,
		primary_key  = .SpringArm3D,
		keys         = {.SpringArm3D},
		desc         = "Collision-aware third-person camera boom arm.",
	},
	// Audio
	{
		name         = "Audio Source (3D)",
		node_name    = "AudioSource",
		category     = .Audio,
		primary_key  = .AudioSource,
		keys         = {.AudioSource},
		desc         = "3D spatial audio emitter with WorldSDF air occlusion, diffraction, room bounce & submix bus routing.",
	},
	{
		name         = "Audio Listener",
		node_name    = "AudioListener",
		category     = .Audio,
		primary_key  = .AudioListener,
		keys         = {.AudioListener},
		desc         = "3D spatial audio ear / microphone attached to the active camera or player.",
	},
	// Animation & Control Rig
	{
		name         = "Armature Deformed Mesh",
		node_name    = "ArmatureDeformedMesh",
		category     = .Anim_Rig,
		primary_key  = .ArmatureDeformedMesh,
		keys         = {.ControlRig, .ArmatureDeformedMesh},
		desc         = "Procedural skinned character rig (Transform + ControlRig + ArmatureDeformedMesh).",
	},
	// 2D & UI
	{
		name         = "Sprite 2D",
		node_name    = "Sprite2D",
		category     = .TwoD_UI,
		primary_key  = .SpriteRenderer,
		keys         = {.SpriteRenderer},
		desc         = "2D sprite renderer node.",
	},
	{
		name         = "RigidBody 2D",
		node_name    = "RigidBody2D",
		category     = .TwoD_UI,
		primary_key  = .Rigidbody2D,
		keys         = {.Rigidbody2D, .BoxCollider2D},
		desc         = "2D physics body + box collider.",
	},
	{
		name         = "Canvas (UI Root)",
		node_name    = "Canvas",
		category     = .TwoD_UI,
		primary_key  = .Canvas,
		keys         = {.Canvas, .CanvasScaler, .GraphicRaycaster},
		desc         = "Root UI Canvas (Canvas + CanvasScaler + GraphicRaycaster).",
	},
	{
		name         = "Button (UI)",
		node_name    = "Button",
		category     = .TwoD_UI,
		primary_key  = .Button,
		keys         = {.RectTransform, .Image, .Button},
		desc         = "Interactive UI button (RectTransform + Image + Button).",
	},
	{
		name         = "Text (UI Label)",
		node_name    = "Text",
		category     = .TwoD_UI,
		primary_key  = .Text,
		keys         = {.RectTransform, .Text},
		desc         = "UI text label (RectTransform + Text).",
	},
	{
		name         = "Image (UI)",
		node_name    = "Image",
		category     = .TwoD_UI,
		primary_key  = .Image,
		keys         = {.RectTransform, .Image},
		desc         = "UI image widget (RectTransform + Image).",
	},
	{
		name         = "Layout Group (UI Container)",
		node_name    = "LayoutGroup",
		category     = .TwoD_UI,
		primary_key  = .LayoutGroup,
		keys         = {.RectTransform, .LayoutGroup},
		desc         = "Automatic UI layout container (RectTransform + LayoutGroup).",
	},
}

catalog_category_meta :: proc(cat: Catalog_Category) -> (label: string, icon: cstring, col: im.Vec4) {
	switch cat {
	case .All:            return "All",            icons.ICON_MD_WIDGETS,       {0.78, 0.84, 0.94, 1.0}
	case .Render_3D:      return "3D & Render",    icons.ICON_MD_DEPLOYED_CODE, {0.32, 0.74, 0.98, 1.0}
	case .Physics_3D:     return "Physics 3D",     icons.ICON_MD_OPEN_WITH,     {0.95, 0.58, 0.18, 1.0}
	case .Anim_Rig:       return "Anim & Rig",     icons.ICON_MD_ANIMATION,     {0.78, 0.48, 0.98, 1.0}
	case .AI_Nav:         return "AI & NavMesh",   icons.ICON_MD_ROUTE,         {0.38, 0.84, 0.68, 1.0}
	case .TwoD_UI:        return "2D & UI",        icons.ICON_MD_LAYERS,        {0.85, 0.85, 0.92, 1.0}
	case .Audio:          return "Audio",          icons.ICON_MD_VOLUME_UP,     {0.95, 0.42, 0.70, 1.0}
	case .Timeline:       return "Timeline/Tween", icons.ICON_MD_PLAY_CIRCLE,   {0.55, 0.75, 0.95, 1.0}
	case .Testing_Levels: return "Testing Levels", icons.ICON_MD_SCIENCE,       {0.25, 0.90, 0.78, 1.0}
	case .Scripts:        return "Custom Scripts", icons.ICON_MD_CODE,          {0.20, 0.95, 0.55, 1.0}
	case .Misc:           return "Gameplay/Misc",  icons.ICON_MD_EXTENSION,     {0.55, 0.85, 0.65, 1.0}
	}
	return "Gameplay/Misc", icons.ICON_MD_EXTENSION, {0.55, 0.85, 0.65, 1.0}
}

catalog_classify_component :: proc(key: engine.TypeKey, src_path: string) -> (cat: Catalog_Category, icon: cstring, col: im.Vec4) {
	p_lower := strings.to_lower(src_path, context.temp_allocator)
	if _vh_is_custom_script_path(src_path) {
		return .Scripts, icons.ICON_MD_CODE, {0.20, 0.95, 0.55, 1.0}
	}
	if strings.contains(p_lower, "proving_ground") || strings.contains(p_lower, "haati_demos") {
		return .Testing_Levels, icons.ICON_MD_SCIENCE, {0.25, 0.90, 0.78, 1.0}
	}
	if key == .NavMeshAgent || key == .NavInvoker || strings.contains(p_lower, "navmesh") {
		return .AI_Nav, icons.ICON_MD_ROUTE, {0.38, 0.84, 0.68, 1.0}
	}
	if key == .SpringArm3D {
		return .Physics_3D, icons.ICON_MD_OPEN_WITH, {1.0, 0.72, 0.18, 1.0}
	}
	if strings.contains(p_lower, "physics3d") || key == .SpringBone || key == .SDFTestBall {
		return .Physics_3D, icons.ICON_MD_WIDGETS, {0.95, 0.58, 0.18, 1.0}
	}
	if (strings.contains(p_lower, "control_rig") || strings.contains(p_lower, "animation")) &&
	   !strings.contains(p_lower, "sequencer/track") {
		return .Anim_Rig, icons.ICON_MD_ANIMATION, {0.78, 0.48, 0.98, 1.0}
	}
	if key == .Camera {
		return .Render_3D, icons.ICON_MD_VISIBILITY, {0.20, 0.85, 0.95, 1.0}
	}
	if key == .Light {
		return .Render_3D, icons.ICON_MD_RECORD, {1.0, 0.82, 0.20, 1.0}
	}
	if key == .MeshFilter || key == .MeshRenderer || key == .SkinnedMeshRenderer ||
	   key == .GPU_VFX_Emitter || key == .CSGVolume || key == .ReflectionProbe {
		return .Render_3D, icons.ICON_MD_DEPLOYED_CODE, {0.30, 0.72, 0.98, 1.0}
	}
	if strings.contains(p_lower, "audio") && !strings.contains(p_lower, "sequencer") {
		return .Audio, icons.ICON_MD_VOLUME_UP, {0.95, 0.42, 0.70, 1.0}
	}
	if strings.contains(p_lower, "physics2d") || strings.contains(p_lower, "sprites") {
		return .TwoD_UI, icons.ICON_MD_IMAGE, {0.25, 0.85, 0.55, 1.0}
	}
	if strings.contains(p_lower, "ui_canvas") || strings.contains(p_lower, "haati_ui") || strings.contains(p_lower, "text") {
		return .TwoD_UI, icons.ICON_MD_LAYERS, {0.85, 0.85, 0.92, 1.0}
	}
	if strings.contains(p_lower, "sequencer") || strings.contains(p_lower, "tween") {
		return .Timeline, icons.ICON_MD_PLAY_CIRCLE, {0.55, 0.75, 0.95, 1.0}
	}
	return .Misc, icons.ICON_MD_EXTENSION, {0.55, 0.85, 0.65, 1.0}
}

@(private = "file") _COMPANIONS_MESH_FILTER := [?]engine.TypeKey{.MeshFilter}
@(private = "file") _COMPANIONS_CONTROL_RIG := [?]engine.TypeKey{.ControlRig}
@(private = "file") _COMPANIONS_RECT := [?]engine.TypeKey{.RectTransform}
@(private = "file") _COMPANIONS_RECT_IMAGE := [?]engine.TypeKey{.RectTransform, .Image}

// Returns companion component types required alongside `key` so attaching a renderer
// or UI widget automatically brings its missing prerequisites along.
catalog_required_companions :: proc(key: engine.TypeKey) -> []engine.TypeKey {
	#partial switch key {
	case .MeshRenderer, .SkinnedMeshRenderer:
		return _COMPANIONS_MESH_FILTER[:]
	case .ArmatureDeformedMesh:
		return _COMPANIONS_CONTROL_RIG[:]
	case .Button:
		return _COMPANIONS_RECT_IMAGE[:]
	case .Image, .Text, .LayoutGroup:
		return _COMPANIONS_RECT[:]
	}
	return nil
}

@(private = "file")
_catalog_apply_comp_defaults :: proc(
	tH:           engine.Transform_Handle,
	key:          engine.TypeKey,
	ptr:          rawptr,
	light_preset: Catalog_Light_Preset = .None,
	adjust_xform: bool = false,
) {
	if ptr == nil do return
	w := engine.ctx_world()
	#partial switch key {
	case .MeshFilter:
		if mf := cast(^engine.MeshFilter)ptr; mf != nil && engine.asset_guid_is_empty(mf.mesh.guid) {
			if guid, err := uuid.read(_CUBE_MESH_GUID_STR); err == nil {
				mf.mesh = engine.PPtr{guid = engine.Asset_GUID(guid)}
			}
		}
	case .MeshRenderer:
		if mr := cast(^engine.MeshRenderer)ptr; mr != nil && len(mr.materials) == 0 {
			if guid, err := uuid.read(_DEFAULT_MAT_GUID_STR); err == nil {
				append(&mr.materials, engine.Asset_GUID(guid))
			}
		}
	case .Light:
		if l := cast(^engine.Light)ptr; l != nil {
			engine.reset_Light(l)
			switch light_preset {
			case .Point:
				l.type      = .Point
				l.intensity = 1.6
				l.range     = 14.0
			case .Spot:
				l.type             = .Spot
				l.intensity        = 2.0
				l.range            = 16.0
				l.spot_angle       = 42.0
				l.inner_spot_angle = 28.0
			case .Directional, .None:
			}
		}
		if adjust_xform && w != nil {
			if tl := engine.pool_get(&w.transforms, engine.Handle(tH)); tl != nil {
				if tl.position.y < 0.5 do tl.position.y += 4.5
				if tl.rotation == engine.QUAT_IDENTITY {
					tl.rotation = {-0.402641, 0.272532, 0.127084, 0.864361}
				}
			}
		}
	case .Camera:
		if c := cast(^engine.Camera)ptr; c != nil {
			c.fov       = 60.0
			c.near_clip = 0.3
			c.far_clip  = 1000.0
		}
	}
}

@(private = "file")
_catalog_trigger_pg_build :: proc(kind: Catalog_PG_Build_Kind, key: engine.TypeKey, ptr: rawptr) {
	if ptr == nil || kind == .None do return
	if hooks.catalog_pg_build != nil {
		hooks.catalog_pg_build(kind, key, ptr)
	}
}

// Attaches `key` (along with any missing required companion components) to `tH`
// inside a single Undo group with smart defaults.
catalog_attach_component_with_companions :: proc(tH: engine.Transform_Handle, key: engine.TypeKey) -> bool {
	w := engine.ctx_world()
	if w == nil || tH == {} || !engine.pool_valid(&w.transforms, engine.Handle(tH)) do return false
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return false
	_, existing_idx := engine.transform_find_comp(t, key)
	if existing_idx >= 0 do return false

	g := undo.group_begin(fmt.tprintf("Add %v", key))
	defer undo.group_end(&g)

	companions := catalog_required_companions(key)
	added_companions := make([dynamic]engine.Handle, 0, len(companions), context.temp_allocator)
	for comp_k in companions {
		t_now := engine.pool_get(&w.transforms, engine.Handle(tH))
		if t_now == nil do break
		if _, has_idx := engine.transform_find_comp(t_now, comp_k); has_idx >= 0 do continue
		owned_c, ptr_c := engine.transform_add_comp(tH, comp_k)
		if ptr_c != nil {
			append(&added_companions, owned_c.handle)
			_catalog_apply_comp_defaults(tH, comp_k, ptr_c)
			if t_after := engine.pool_get(&w.transforms, engine.Handle(tH)); t_after != nil {
				undo.record_add_component(tH, owned_c.handle, len(t_after.components) - 1)
				if t_after.scene != nil do t_after.scene.dirty = true
			}
		}
	}

	owned, ptr := engine.transform_add_comp(tH, key)
	if ptr == nil {
		// Roll back any companion components we just attached so failed attachment never orphans them.
		for i := len(added_companions) - 1; i >= 0; i -= 1 {
			engine.transform_remove_comp(tH, added_companions[i])
		}
		return false
	}
	_catalog_apply_comp_defaults(tH, key, ptr)
	if t_curr := engine.pool_get(&w.transforms, engine.Handle(tH)); t_curr != nil {
		undo.record_add_component(tH, owned.handle, len(t_curr.components) - 1)
		if t_curr.scene != nil do t_curr.scene.dirty = true
	}
	if sc := engine.sm_scene_get_active(); sc != nil do sc.dirty = true
	undo.group_commit(&g)
	_vh_select_node(tH, ping = false)
	return true
}

// Spawns a new scene node under `parent_h` (or scene Root if `force_root`) with
// `keys` attached, optional world placement, smart defaults, and Undo tracking.
catalog_spawn_node :: proc(
	node_name:     string,
	keys:          []engine.TypeKey = nil,
	parent_h:      engine.Transform_Handle = {},
	force_root:    bool = false,
	use_world_pos: bool = false,
	world_pos:     [3]f32 = {},
	light_preset:  Catalog_Light_Preset = .None,
	pg_build_kind: Catalog_PG_Build_Kind = .None,
) -> engine.Transform_Handle {
	scene := engine.sm_ensure_active_scene()
	w := engine.ctx_world()
	if scene == nil || w == nil do return {}

	actual_parent := parent_h
	if force_root || actual_parent == {} || !engine.pool_valid(&w.transforms, engine.Handle(actual_parent)) {
		actual_parent = engine.Transform_Handle(scene.root.handle)
	}

	g := undo.group_begin(fmt.tprintf("Create %s", node_name))
	defer undo.group_end(&g)
	undo.record_selection_snapshot()

	newH := engine.transform_new(node_name, actual_parent)
	if newH == {} do return {}
	engine.transform_ensure_unique_name(newH)

	if use_world_pos {
		engine.transform_set_world_position(newH, world_pos)
	}

	t := engine.pool_get(&w.transforms, engine.Handle(newH))
	if t != nil && actual_parent != engine.Transform_Handle(scene.root.handle) {
		pw := engine.transform_world(actual_parent)
		safe_scale := [3]f32{
			pw.scale.x != 0 ? pw.scale.x : 1,
			pw.scale.y != 0 ? pw.scale.y : 1,
			pw.scale.z != 0 ? pw.scale.z : 1,
		}
		t.scale = [3]f32{1, 1, 1} / safe_scale
		if !use_world_pos && hooks.phys.spring_arm_child_local_offset != nil {
			if offset, ok := hooks.phys.spring_arm_child_local_offset(actual_parent); ok {
				t.position = offset
			}
		}
	}

	for key in keys {
		_, ptr := engine.transform_add_comp(newH, key)
		if ptr != nil {
			_catalog_apply_comp_defaults(newH, key, ptr, light_preset, adjust_xform = true)
			_catalog_trigger_pg_build(pg_build_kind, key, ptr)
		}
	}

	// Snapshot the fully configured subtree ONCE so Undo/Redo restores the exact
	// unique name, world position, parent-compensated scale, and component defaults.
	undo.record_create(newH, actual_parent)

	scene.dirty = true
	undo.group_commit(&g)
	_vh_select_node(newH, ping = true)
	_vh_scroll_to_selected = true
	return newH
}

@(private = "file")
_catalog_compose_keys_with_companions :: proc(key: engine.TypeKey, alloc := context.temp_allocator) -> []engine.TypeKey {
	req := catalog_required_companions(key)
	if len(req) == 0 {
		res := make([]engine.TypeKey, 1, alloc)
		res[0] = key
		return res
	}
	res := make([]engine.TypeKey, len(req) + 1, alloc)
	copy(res, req)
	res[len(req)] = key
	return res
}

@(private = "file")
_catalog_is_bundle_primary :: proc(key: engine.TypeKey) -> bool {
	if key == .Light do return true
	for &b in _CATALOG_BUNDLES {
		if b.primary_key == key do return true
	}
	for p in hooks.catalog_testing_presets() {
		if p.primary_key == key do return true
	}
	return false
}

@(private = "file")
_catalog_bundle_icon_and_color :: proc(b: Catalog_Bundle_Spec) -> (cstring, im.Vec4) {
	if b.pg_build_kind != .None {
		return icons.ICON_MD_SCIENCE, {0.25, 0.90, 0.78, 1.0}
	}
	if b.primary_key == .Light {
		return icons.ICON_MD_RECORD, {1.0, 0.82, 0.20, 1.0}
	}
	_, icon, col := catalog_classify_component(b.primary_key, "")
	return icon, col
}

// Builds the deduplicated list of catalog entries for `mode`, attaching status against `target_t`.
catalog_collect_items :: proc(
	mode:       Catalog_Mode,
	target_t:   ^engine.Transform,
	alloc       := context.temp_allocator,
) -> []Catalog_Item {
	items := make([dynamic]Catalog_Item, 0, 96, alloc)

	if mode == .Add_Node {
		for &b in _CATALOG_BUNDLES {
			ic, col := _catalog_bundle_icon_and_color(b)
			tag := "Level" if b.pg_build_kind != .None else "Bundle"
			if len(b.keys) == 1 && b.pg_build_kind == .None && b.light_preset == .None {
				tag = "Node"
			}
			append(&items, Catalog_Item{
				kind          = .Bundle,
				name          = b.name,
				node_name     = b.node_name,
				category      = b.category,
				primary_key   = b.primary_key,
				keys          = b.keys,
				light_preset  = b.light_preset,
				pg_build_kind = b.pg_build_kind,
				desc          = b.desc,
				icon          = ic,
				col           = col,
				badge_tag     = tag,
			})
		}

		// Optional plugin-registered Testing Levels (e.g. haati_demos Proving Ground).
		for p in hooks.catalog_testing_presets() {
			append(&items, Catalog_Item{
				kind          = .Bundle,
				name          = p.name,
				node_name     = p.node_name,
				category      = .Testing_Levels,
				primary_key   = p.primary_key,
				keys          = p.keys,
				pg_build_kind = p.pg_build_kind,
				desc          = p.desc,
				icon          = icons.ICON_MD_SCIENCE,
				col           = {0.25, 0.90, 0.78, 1.0},
				badge_tag     = "Level",
			})
		}

		for key in engine.TypeKey {
			if key == engine.INVALID_TYPE_KEY || _catalog_is_bundle_primary(key) do continue
			src_path, _, is_comp := inspector.component_source_location(key)
			if !is_comp do continue
			comp_name := fmt.tprintf("%v", key)
			cat, icon, col := catalog_classify_component(key, src_path)
			keys := _catalog_compose_keys_with_companions(key, alloc)
			req := catalog_required_companions(key)
			tag := len(req) > 0 ? fmt.tprintf("Bundle (+%v)", req[len(req) - 1]) : "Node"
			append(&items, Catalog_Item{
				kind        = .Component_Node,
				name        = comp_name,
				node_name   = comp_name,
				category    = cat,
				primary_key = key,
				keys        = keys,
				src_path    = src_path,
				icon        = icon,
				col         = col,
				badge_tag   = tag,
			})
		}
	} else {
		for key in engine.TypeKey {
			if key == engine.INVALID_TYPE_KEY do continue
			src_path, _, is_comp := inspector.component_source_location(key)
			if !is_comp do continue
			comp_name := fmt.tprintf("%v", key)
			cat, icon, col := catalog_classify_component(key, src_path)
			already_has := false
			if target_t != nil {
				_, idx := engine.transform_find_comp(target_t, key)
				already_has = idx >= 0
			}
			req := catalog_required_companions(key)
			tag := "Attached" if already_has else (len(req) > 0 ? fmt.tprintf("+%v", req[len(req) - 1]) : "Component")
			append(&items, Catalog_Item{
				kind        = .Component_Attach,
				name        = comp_name,
				node_name   = comp_name,
				category    = cat,
				primary_key = key,
				keys        = _catalog_compose_keys_with_companions(key, alloc),
				src_path    = src_path,
				icon        = icon,
				col         = col,
				badge_tag   = tag,
				already_has = already_has,
			})
		}
	}

	bp_assets := vs.list_blueprint_assets_cached(alloc, force_refresh = _uc_open_pending)
	for bp_rel in bp_assets {
		bname := filepath.base(bp_rel)
		stem := strings.trim_suffix(bname, ".bodin")
		append(&items, Catalog_Item{
			kind      = .Blueprint,
			name      = fmt.tprintf("Blueprint: %s", stem),
			node_name = stem,
			category  = .Scripts,
			bp_path   = bp_rel,
			src_path  = bp_rel,
			desc      = fmt.tprintf("Attach or spawn '%s' Blueprint script (%s).", stem, bp_rel),
			icon      = icons.ICON_MD_SCHEMA,
			col       = {0.44, 0.82, 0.96, 1.0},
			badge_tag = "Blueprint",
		})
	}

	return items[:]
}

@(private = "file")
_uc_reset_modal_state :: proc(mode: Catalog_Mode, target_tH, parent_tH: engine.Transform_Handle, force_root, use_world_pos: bool, world_pos: [3]f32) {
	_uc_mode = mode
	_uc_target_tH = target_tH
	_uc_parent_tH = parent_tH
	_uc_force_root = force_root
	_uc_use_world_pos = use_world_pos
	_uc_world_pos = world_pos
	_uc_cat = .All
	_uc_highlight_idx = 0
	_uc_new_script_mode = false
	_uc_new_script_focus = false
	mem.zero(&_uc_search_buf, len(_uc_search_buf))
	_uc_open = true
	_uc_open_pending = true
}

unified_catalog_open_attach :: proc(target_tH: engine.Transform_Handle) {
	_uc_reset_modal_state(.Attach_Component, target_tH, target_tH, false, false, {})
}

unified_catalog_open_add_node :: proc(parent_tH: engine.Transform_Handle, force_root: bool = false) {
	_uc_reset_modal_state(.Add_Node, parent_tH, parent_tH, force_root, false, {})
}

unified_catalog_open_spawn_at_pos :: proc(parent_tH: engine.Transform_Handle, world_pos: [3]f32) {
	_uc_reset_modal_state(.Add_Node, parent_tH, parent_tH, parent_tH == {}, true, world_pos)
}

@(private = "file")
_uc_prefill_new_script :: proc(preferred: string) {
	mem.zero(&_uc_new_script_name_buf, len(_uc_new_script_name_buf))
	mem.zero(&_uc_new_script_folder_buf, len(_uc_new_script_folder_buf))
	def_name := _vh_default_odin_component_name(preferred)
	copy(_uc_new_script_name_buf[:len(_uc_new_script_name_buf) - 1], def_name)
	def_folder := _vh_default_odin_component_folder()
	if len(def_folder) > 0 {
		copy(_uc_new_script_folder_buf[:len(_uc_new_script_folder_buf) - 1], def_folder)
	}
}

@(private = "file")
_uc_activate_item :: proc(item: Catalog_Item, valid_target: bool) -> bool {
	if item.already_has && _uc_mode == .Attach_Component do return false

	if item.kind == .Blueprint {
		if _uc_mode == .Attach_Component && valid_target {
			_, _ = vh_attach_script_asset(_uc_target_tH, item.bp_path, false)
		} else {
			parent_h := engine.Transform_Handle{}
			if !_uc_force_root && _uc_parent_tH != {} {
				parent_h = _uc_parent_tH
			}
			spawn_pos := _uc_world_pos if _uc_use_world_pos else [3]f32{}
			_, _ = vh_attach_script_asset(parent_h, item.bp_path, true, spawn_pos)
		}
		return true
	}

	if _uc_mode == .Attach_Component && valid_target {
		return catalog_attach_component_with_companions(_uc_target_tH, item.primary_key)
	}

	spawned := catalog_spawn_node(
		item.node_name,
		item.keys,
		_uc_parent_tH,
		_uc_force_root,
		_uc_use_world_pos,
		_uc_world_pos,
		item.light_preset,
		item.pg_build_kind,
	)
	return spawned != {}
}

@(private = "file")
_uc_item_composition_text :: proc(item: Catalog_Item, mode: Catalog_Mode) -> string {
	if len(item.desc) > 0 do return item.desc
	if item.kind == .Blueprint do return fmt.tprintf("Blueprint script: %s", item.bp_path)
	if len(item.keys) == 0 do return "Empty Transform Node"

	b := strings.builder_make(context.temp_allocator)
	if mode == .Attach_Component {
		strings.write_string(&b, "Attaches: ")
		strings.write_string(&b, fmt.tprintf("%v", item.primary_key))
		req := catalog_required_companions(item.primary_key)
		if len(req) > 0 {
			strings.write_string(&b, "  (auto-adds ")
			for ck, i in req {
				if i > 0 do strings.write_string(&b, ", ")
				strings.write_string(&b, fmt.tprintf("%v", ck))
			}
			strings.write_string(&b, ")")
		}
	} else {
		strings.write_string(&b, "Creates: Transform")
		for k in item.keys {
			strings.write_string(&b, " + ")
			strings.write_string(&b, fmt.tprintf("%v", k))
		}
	}
	if len(item.src_path) > 0 {
		strings.write_string(&b, "   |   ")
		strings.write_string(&b, item.src_path)
	}
	return strings.to_string(b)
}

@(private = "file")
_uc_item_delayed_tooltip_text :: proc(item: Catalog_Item, mode: Catalog_Mode) -> string {
	comp := _uc_item_composition_text(item, mode)
	if item.kind == .Blueprint do return comp

	// Zero-hardcoding live Odin doc & field lookup from `Proc_Catalog` for ANY built-in, plugin, or user @(component)!
	type_cand := ""
	if item.primary_key != engine.INVALID_TYPE_KEY && (len(item.keys) > 0 || item.kind == .Component_Attach) {
		type_cand = fmt.tprintf("%v", item.primary_key)
	} else if len(item.keys) > 0 && item.keys[0] != engine.INVALID_TYPE_KEY {
		type_cand = fmt.tprintf("%v", item.keys[0])
	}
	live_doc := type_cand != "" ? engine.proc_catalog_format_type_doc(type_cand, context.temp_allocator) : ""
	if live_doc == "" && item.node_name != "" && item.node_name != type_cand {
		live_doc = engine.proc_catalog_format_type_doc(item.node_name, context.temp_allocator)
	}
	if live_doc == "" do return comp
	return fmt.tprintf("%s\n\n%s", comp, live_doc)
}

@(private = "file")
_uc_draw_create_script_panel :: proc(p: thm.Theme_Palette) -> bool {
	root_label := engine.has_active_project() ? engine.active_project_name() : "assets/scripts"
	im.TextColoredUnformatted(p.status_success, fmt.ctprintf("%s  Create New Odin Gameplay Component (.odin)", icons.ICON_MD_CODE))
	im.TextDisabled("%s", fmt.ctprintf("Creates a new @(component) struct in %s/ and opens it in your IDE.", root_label))
	im.Separator()
	im.Spacing()

	im.Text("Component Struct Name (PascalCase):")
	if _uc_new_script_focus {
		im.SetKeyboardFocusHere()
		_uc_new_script_focus = false
	}
	im.SetNextItemWidth(668)
	enter_pressed := im.InputTextWithHint(
		"##UCCatalogNewCompName",
		"Enter component struct name (e.g. CamPawn)...",
		cstring(raw_data(_uc_new_script_name_buf[:])),
		len(_uc_new_script_name_buf),
		{.EnterReturnsTrue},
	)

	raw_name := strings.trim_space(string(cstring(raw_data(_uc_new_script_name_buf[:]))))
	struct_name := _vh_sanitize_odin_identifier(raw_name)

	im.Spacing()
	clean_sub := _vh_draw_odin_folder_selector_and_preview("UCCatalog", &_uc_new_script_folder_buf, struct_name, 668)

	im.Spacing()
	im.Separator()
	im.Spacing()

	can_create := engine.has_active_project() && len(struct_name) > 0
	if !can_create do im.BeginDisabled()
	im.PushStyleColorImVec4(.Button, {0.16, 0.46, 0.32, 0.95})
	im.PushStyleColorImVec4(.ButtonHovered, {0.22, 0.58, 0.40, 1.0})
	if im.Button(fmt.ctprintf("%s  Create & Open in IDE", icons.ICON_MD_CHECK), {210, 32}) || (enter_pressed && can_create) {
		if created_path, ok := _vh_create_and_open_odin_component(struct_name, clean_sub); ok {
			if on_script_created != nil {
				on_script_created(struct_name, created_path)
			}
			_uc_new_script_mode = false
			_uc_open = false
			im.CloseCurrentPopup()
			im.PopStyleColor(2)
			if !can_create do im.EndDisabled()
			return true
		}
	}
	im.PopStyleColor(2)
	if !can_create do im.EndDisabled()

	im.SameLine(0, 10)
	if im.Button(fmt.ctprintf("%s  Back to Catalog", icons.ICON_MD_WIDGETS), {160, 32}) {
		_uc_new_script_mode = false
	}
	return false
}

// Draws the unified Node & Component Catalog modal when open. Called once per frame in editor main loop.
unified_catalog_draw_modal :: proc() {
	if !_uc_open do return

	if _uc_open_pending || !im.IsPopupOpen(CATALOG_MODAL_TITLE, {}) {
		im.OpenPopup(CATALOG_MODAL_TITLE, {})
		_uc_open_pending = false
	}
	widgets.center_next_window_on_active_monitor(.Appearing)
	im.SetNextWindowSize({700, 560}, .Appearing)

	if !im.BeginPopupModal(CATALOG_MODAL_TITLE, &_uc_open, {.NoResize}) {
		return
	}
	defer im.EndPopup()

	p := thm.palette()
	if _uc_new_script_mode {
		_ = _uc_draw_create_script_panel(p)
		if im.IsKeyPressed(.Escape, false) {
			_uc_new_script_mode = false
		}
		return
	}

	w := engine.ctx_world()
	target_t: ^engine.Transform = nil
	valid_target := _uc_target_tH != {} && w != nil && engine.pool_valid(&w.transforms, engine.Handle(_uc_target_tH))
	if valid_target {
		target_t = engine.pool_get(&w.transforms, engine.Handle(_uc_target_tH))
	} else if _uc_mode == .Attach_Component {
		_uc_mode = .Add_Node
	}

	parent_t: ^engine.Transform = nil
	valid_parent := _uc_parent_tH != {} && w != nil && engine.pool_valid(&w.transforms, engine.Handle(_uc_parent_tH))
	if valid_parent {
		parent_t = engine.pool_get(&w.transforms, engine.Handle(_uc_parent_tH))
	}

	// ── HEADER: Title + Mode Toggle + Parent/Root Target Toggle ──
	if _uc_mode == .Attach_Component && target_t != nil {
		im.TextColoredUnformatted(p.accent, fmt.ctprintf("%s  Attach Component to '%s'", icons.ICON_MD_WIDGETS, target_t.name))
	} else if _uc_use_world_pos {
		im.TextColoredUnformatted(p.accent, fmt.ctprintf("%s  Spawn Node at [%.1f, %.1f, %.1f]", icons.ICON_MD_ADD, _uc_world_pos.x, _uc_world_pos.y, _uc_world_pos.z))
	} else {
		parent_label := "Scene Root" if (_uc_force_root || parent_t == nil) else parent_t.name
		im.TextColoredUnformatted(p.accent, fmt.ctprintf("%s  Add Node under '%s'", icons.ICON_MD_ACCOUNT_TREE, parent_label))
	}

	// Mode pills on right side of header
	if valid_target {
		im.SameLine(im.GetWindowWidth() - 254)
		add_active := _uc_mode == .Add_Node
		im.PushStyleColorImVec4(.Button, add_active ? p.accent_soft : p.bg_elevated)
		if im.SmallButton(fmt.ctprintf("%s Add Node##UCModeNode", icons.ICON_MD_ACCOUNT_TREE)) {
			_uc_mode = .Add_Node
			_uc_highlight_idx = 0
		}
		im.PopStyleColor(1)
		im.SameLine(0, 4)
		im.PushStyleColorImVec4(.Button, !add_active ? p.accent_soft : p.bg_elevated)
		if im.SmallButton(fmt.ctprintf("%s Attach Comp##UCModeComp", icons.ICON_MD_WIDGETS)) {
			_uc_mode = .Attach_Component
			_uc_highlight_idx = 0
		}
		im.PopStyleColor(1)
	}
	im.Separator()

	// Quick actions & target placement strip in Add_Node mode
	if _uc_mode == .Add_Node {
		if im.SmallButton(fmt.ctprintf("%s  Empty Node##UCEmptyNode", icons.ICON_MD_ACCOUNT_TREE)) {
			_ = catalog_spawn_node("Node", nil, _uc_parent_tH, _uc_force_root, _uc_use_world_pos, _uc_world_pos)
			_uc_open = false
			im.CloseCurrentPopup()
			return
		}
		widgets.tooltip("Create an empty Transform node")
		im.SameLine(0, 6)
		if im.SmallButton(fmt.ctprintf("%s  Child Scene...##UCInstScene", icons.ICON_MD_PLAY_CIRCLE)) {
			_uc_open = false
			im.CloseCurrentPopup()
			_vh_open_instantiate_modal(_uc_force_root)
			return
		}
		widgets.tooltip("Instantiate a nested .scene prefab as a child node")

		if valid_parent {
			im.SameLine(0, 14)
			child_lbl := fmt.ctprintf("Child of '%s'##UCTgtChild", parent_t.name)
			im.PushStyleColorImVec4(.Button, !_uc_force_root ? p.accent_soft : p.bg_elevated)
			if im.SmallButton(child_lbl) {
				_uc_force_root = false
			}
			im.PopStyleColor(1)
			im.SameLine(0, 4)
			im.PushStyleColorImVec4(.Button, _uc_force_root ? p.accent_soft : p.bg_elevated)
			if im.SmallButton("Scene Root##UCTgtRoot") {
				_uc_force_root = true
			}
			im.PopStyleColor(1)
		}
		im.Spacing()
	}

	// ── SEARCH BAR ──
	sr := widgets.search_bar(_uc_search_buf[:], widgets.Search_Bar_Opts{
		id         = "##UCFilter",
		hint       = "Search nodes, bundles, components, or scripts (Up/Down/Enter)...",
		mode       = .Popup,
		width      = 676,
		auto_focus = im.IsWindowAppearing(),
	})
	if sr.changed || sr.cleared {
		_uc_highlight_idx = 0
	}
	filter_terms := widgets.search_terms(sr.query)
	im.Spacing()

	all_items := catalog_collect_items(_uc_mode, target_t, context.temp_allocator)
	cat_counts: [len(Catalog_Category)]int
	for item in all_items {
		if len(filter_terms) > 0 {
			cat_lbl, _, _ := catalog_category_meta(item.category)
			if !widgets.search_match(item.name, filter_terms) &&
			   !widgets.search_match(cat_lbl, filter_terms) &&
			   !widgets.search_match(item.desc, filter_terms) {
				continue
			}
		}
		cat_counts[int(Catalog_Category.All)] += 1
		cat_counts[int(item.category)] += 1
	}

	filtered := make([dynamic]Catalog_Item, 0, len(all_items), context.temp_allocator)
	for item in all_items {
		if _uc_cat != .All && item.category != _uc_cat do continue
		if len(filter_terms) > 0 {
			cat_lbl, _, _ := catalog_category_meta(item.category)
			if !widgets.search_match(item.name, filter_terms) &&
			   !widgets.search_match(cat_lbl, filter_terms) &&
			   !widgets.search_match(item.desc, filter_terms) {
				continue
			}
		}
		append(&filtered, item)
	}

	nav_moved := false
	if len(filtered) > 0 {
		if im.IsKeyPressed(.DownArrow) { _uc_highlight_idx += 1; nav_moved = true }
		if im.IsKeyPressed(.UpArrow)   { _uc_highlight_idx -= 1; nav_moved = true }
		_uc_highlight_idx = clamp(_uc_highlight_idx, 0, len(filtered) - 1)
		if im.IsKeyPressed(.Enter, false) || im.IsKeyPressed(.KeypadEnter, false) {
			if _uc_activate_item(filtered[_uc_highlight_idx], valid_target) {
				_uc_open = false
				im.CloseCurrentPopup()
				return
			}
		}
	}

	// ── SPLIT BODY: Left Category Rail + Right Item List ──
	body_h: f32 = _uc_mode == .Add_Node ? 336.0 : 364.0
	if im.BeginChild("##UCCatRail", {176, body_h}, {.Borders}) {
		for cat in Catalog_Category {
			lbl, ic, col := catalog_category_meta(cat)
			cnt := cat_counts[int(cat)]
			selected := _uc_cat == cat
			im.PushIDInt(i32(cat))
			if cnt == 0 && cat != .All do im.BeginDisabled()
			im.PushStyleColorImVec4(.Text, thm.adapt_badge_color(col))
			row_lbl := fmt.ctprintf("%s  %s (%d)", ic, lbl, cnt)
			if im.Selectable(row_lbl, selected, {}, {162, 24}) {
				_uc_cat = cat
				_uc_highlight_idx = 0
			}
			im.PopStyleColor(1)
			if cnt == 0 && cat != .All do im.EndDisabled()
			im.PopID()
		}
	}
	im.EndChild()

	im.SameLine(0, 8)
	if im.BeginChild("##UCItemList", {492, body_h}, {.Borders}) {
		if len(filtered) == 0 {
			im.TextDisabled("No matching items in this category.")
			if len(sr.query) > 0 {
				cand := _vh_sanitize_odin_identifier(sr.query)
				if len(cand) > 0 {
					im.Spacing()
					im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_success, 0.22))
					if im.Button(fmt.ctprintf("%s  Create New Odin Component '%s' (.odin)...", icons.ICON_MD_CODE, cand), {460, 28}) {
						_uc_prefill_new_script(cand)
						_uc_new_script_mode = true
						_uc_new_script_focus = true
					}
					im.PopStyleColor(1)
				}
			}
		}

		widgets.focus_list_begin()
		for item, idx in filtered {
			im.PushIDInt(i32(idx) * 17 + i32(item.kind))
			disabled := item.already_has && _uc_mode == .Attach_Component
			item_col := thm.adapt_badge_color(item.col)

			row_res := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
				id           = "##uc_row",
				label        = item.name,
				icon         = item.icon,
				subtitle     = fmt.tprintf("[%s]", item.badge_tag),
				text_color   = item_col,
				accent_color = item_col,
				selected     = idx == _uc_highlight_idx,
				disabled     = disabled,
				row_height   = 26.0,
				scroll_into  = nav_moved,
				tooltip_doc  = _uc_item_delayed_tooltip_text(item, _uc_mode),
			})
			if row_res.hovered && !nav_moved {
				_uc_highlight_idx = idx
			}
			if row_res.clicked {
				_uc_highlight_idx = idx
				if _uc_activate_item(item, valid_target) {
					widgets.focus_list_end()
					_uc_open = false
					im.CloseCurrentPopup()
					im.PopID()
					im.EndChild()
					return
				}
			}
			im.PopID()
		}
		widgets.focus_list_end()
	}
	im.EndChild()

	// ── FOOTER: Preview strip + Actions ──
	im.Spacing()
	if len(filtered) > 0 && _uc_highlight_idx >= 0 && _uc_highlight_idx < len(filtered) {
		im.TextDisabled("%s", fmt.ctprintf("%s", _uc_item_composition_text(filtered[_uc_highlight_idx], _uc_mode)))
	} else {
		im.TextDisabled("Select an item or press Enter to create / attach.")
	}
	im.Spacing()

	im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_success, 0.20))
	im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.status_success, 0.32))
	if im.Button(fmt.ctprintf("%s  + Create New Odin Component (.odin)...", icons.ICON_MD_CODE), {300, 30}) {
		pref := ""
		if len(sr.query) > 0 {
			pref = sr.query
		} else if target_t != nil {
			pref = target_t.name
		}
		_uc_prefill_new_script(pref)
		_uc_new_script_mode = true
		_uc_new_script_focus = true
	}
	im.PopStyleColor(2)

	im.SameLine(576.0)
	if im.Button(fmt.ctprintf("%s  Close", icons.ICON_MD_CLOSE), {108, 30}) || im.IsKeyPressed(.Escape, false) {
		_uc_open = false
		im.CloseCurrentPopup()
	}
}
