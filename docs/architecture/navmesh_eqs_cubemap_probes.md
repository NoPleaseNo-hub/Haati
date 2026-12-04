# Architecture Design: On-Demand NavMesh -> Async EQS -> Dynamic Cubemap Probes

This document captures the unified three-layer spatial intelligence and rayless indirect-lighting architecture for Haati Engine.

---

## Overview & Data Flow

Rather than placing baked nav-volumes and static lightmap probes manually on every destructible or hand-edited brush, the three systems compose cleanly in sequence:

1. **On-Demand World-As-NavMesh (`navigation.odin`, `navigation_tiled.odin`, `component_NavMeshAgent.odin`)**
   Maintains a live, lazily tiled walkable surface map driven by CSG + Physics3D geometry providers without requiring bounding volume actors.
2. **Generic Async EQS (`EQS_Run_Query`)**
   Queries the live NavMesh, Physics3D world, and entity transforms asynchronously across worker jobs, returning generic typed buffers (`rawptr` + element count + `Type_GUID`/size) for Blueprint or Odin callers to cast directly to `[]Vec3`, `[]Hot_Entity`, or custom POD structs.
3. **Dynamic Time-Sliced Cubemap Probes**
   Places a sliding 3D grid of low-resolution cubemap probes around the active camera, using NavMesh + EQS spatial clearance tests to reject solid CSG interiors automatically, amortized across frames for rayless reflections and spherical-harmonic (SH) diffuse light bounces.

---

## System 1 — On-Demand World-As-NavMesh & Natural Corridor Steering

### 1.1 Existing Foundation
- `haati/engine/navigation_tiled.odin` already implements:
  - 16m × 16m XZ tiles (`NAV_TILE_SIZE :: 16.0`), Coarse (`16x16`) + Fine (`64x64`, `0.25m`) stages.
  - Pluggable `nav_register_geometry_provider` collecting static renderers, `physics3d` static colliders, and `cad_csg` chunks.
  - Destruction quarantine (`quarantine_until`, `navmesh_notify_geometry_changed`) so blast craters invalidate dirty tiles cleanly without mid-destruction bake thrash.

### 1.2 "Whole World Is NavMesh" On-Demand Activation
- **Zero Volume Placement:** Remove the requirement for a designer to place a finite `NavMeshBounds` box. Any active `Camera` or `NavMeshAgent` registers an **Interest Bubble** (e.g., camera radius 64m + agent local horizon 32m).
- **Priority Tile Queue:** Tiles overlapping active agents or the viewport camera compile Fine (`64x64`) meshes on worker threads; distant out-of-range tiles either remain Coarse or evict via an LRU tile cap.
- **On-Demand Path Requests:** `nav_agent_set_destination` prioritizes baking missing tiles intersecting the straight-line corridor AABB between `start` and `goal`, using Coarse polygons immediately while Fine tiles stream in transparently (`nm.version` bump re-plans active agents automatically).

### 1.3 Corner-Hugging Prevention & Hybrid Corridor Steering
- Standard funnel smoothing pulls string paths flush against polygon corners, making enemies rub walls and doorframes:
  1. **Clearance-Weighted Portal Bias:** During A* + funnel smoothing (`navmesh_find_path` / `navmesh_stitch_seams`), record wall distance per polygon edge during erosion and push funnel portal endpoints inward by `min(agent.radius * 1.6, portal_half_width * 0.4)`.
  2. **Lookahead Corridor + Tactical Node Layer:** Overlay lightweight tactical visibility/cover nodes (built cleanly via System 2 EQS generators) over NavMesh corridors so AI steers smoothly through room centers, doorways, and flanking arcs instead of sliding along wall vertices.

---

## System 2 — Generic Async EQS (`EQS_Run_Query`)

EQS should NOT hardcode dozens of one-off query types (`FindFlank`, `FindHealthPack`, etc.). Instead, it provides **one composable async query runner** parameterized by reusable generator/filter/scorer Odin or Blueprint procedures.

### 2.1 Execution Model (Async Compute + Delegate Callback)
- **Inputs to `EQS_Run_Query`:**
  - `querier: Hot_Entity` and `origin: [3]f32`
  - `generator_proc` (produces candidate `[3]f32` points or `Hot_Entity` handles on worker job: NavMesh ring/grid, sphere overlap, bone/socket list, or cover edges)
  - `scorer_chain` (0..N reusable `@(hot_proc)` / Blueprint procedures scoring each candidate `score_fn(item, ctx) -> f32` and filtering below threshold)
  - `max_results: i32`
  - `on_complete: Hot_Delegate` (receives result buffer when background job finishes)
- **Zero Hardcoded Return Shapes (`rawptr` + Cast Pattern):**
  - Instead of separate query APIs per struct type, completion passes a `Hot_EQS_Result` packet:
    - `items_ptr: rawptr`
    - `item_count: i32`
    - `elem_size: i32`
    - `type_tag: u64` (`hot.type_tag_hash`)
  - Blueprint/Odin callers cast `items_ptr` via an explicit typed View/Cast node (e.g., `[]Vec3`, `[]Hot_Entity`, or `[]EQS_Scored_Point`) backed by temporary/pooled query ring memory valid for the callback frame (or copyable into an actor's Blueprint array).
  - Reuses the engine's existing `Engine_Hot_API` raw-pointer validation and sandbox fault safety model.

### 2.2 Built-In Reusable Building Blocks (Combinable, Not Monolithic)
- **Generators:** `Nav_Grid_Around`, `Nav_Ring_Donut`, `Corridor_Waypoints`, `CSG_Exposed_Edges`, `Entity_Tag_Set`.
- **Filters / Tests:** `Test_Nav_Reachable`, `Test_Line_Of_Sight`, `Test_Distance_Range`, `Test_Dot_Facing`, `Test_Wall_Clearance` (critical for System 3!).

---

## System 3 — Dynamic Time-Sliced Cubemap Probes (Rayless GI & Reflections)

### 3.1 Core Idea
Instead of runtime raytracing, place low-resolution dynamic cubemap probes around the active viewport camera and update them incrementally:
- **Camera-Centered Sliding 3D Grid (Clipmap Cascades):**
  - **Cascade 0 (Near Detail):** e.g., `4m` spacing, `32x32` per face, radius ~24m around active camera.
  - **Cascade 1 (Mid Ambient):** e.g., `12m` spacing, `16x16` per face, radius ~72m.
  - World-snapped integer grid coordinates prevent shimmering/popping as the camera translates; only perimeter probes recycle into the leading edge when crossing cell boundaries.

### 3.2 Avoiding Solid CSG / Wall Interiors via NavMesh + EQS
- **Why Naive Grids Fail:** Uniform 3D grids inevitably land inside solid CSG walls or underground blocks, capturing pitch-black faces that leak dark splotches onto adjacent floors.
- **Solution Using Systems 1 & 2:**
  - Before activating a probe slot `(gx, gy, gz)`, run a fast clearance probe (NavMesh surface height + `Test_Wall_Clearance` / `physics_overlap_sphere` or CSG signed-solid check).
  - If a candidate grid point lies inside solid geometry, **EQS offsets** the sample to the nearest valid open-air neighbor within `0.45 * cell_spacing` along the free gradient; if completely buried inside a closed solid, mark the probe **Dormant (zero update cost)**.
  - **Destruction Integration:** When CAD/CSG blasts a crater (`navmesh_notify_geometry_changed`), probes within the dirty AABB are marked dirty and bumped to the front of the recapture queue so newly carved tunnels pick up sky/bounce lighting automatically!

### 3.3 Frame Budget & Time-Slicing
- Never capture all 6 faces of multiple cubemaps in one frame:
  - Maintain a dirty/age priority queue (`Probe_Update_Queue`).
  - Render **1 face per frame** (or `N` faces per frame per quality preset) at low resolution (`16x16`..`64x64`), re-using the existing world render path (`Render_View` without post-AA overhead).
  - Every time the 6th face of a probe completes:
    - Downsample mip-chain on GPU for glossy roughness-based specular cubemap lookup.
    - Convolve into **L1/L2 Spherical Harmonics (9×3 floats)** for cheap trilinear indirect diffuse light bounces!
  - **Manual Author Probes:** Designers can still place explicit `ReflectionProbe` overrides for hero mirrors, puddles, or glass rooms with higher update priority/resolution.

### 3.4 Settings Manager Controls (`ProjectSettings` / `EngineSettings`)
Expose quality scaling in `Edit -> Settings...` so hardware targets remain smooth:
- `gi_probes_enabled: bool`
- `gi_probe_quality_preset` (`Low / Medium / High / Custom`)
- `gi_probe_face_resolution` (`16 / 32 / 64`)
- `gi_probe_faces_per_frame` (`1 .. 6`)
- `gi_probe_grid_spacing_m` & `gi_probe_max_active_count`

---

## Phased Implementation Roadmap

### Phase 1 — Concrete Next Vertical Slice (Recommended Starting Point)
1. Add camera/agent **Interest Bubble + Lazy Tile Priority** in `haati/engine/navigation_tiled.odin` (no manual volume required).
2. Add **clearance-biased funnel endpoint offset** in `haati/engine/navigation.odin` (`navmesh_find_path`) + unit tests in `haati/tests/` proving paths clear walls cleanly instead of hugging corners.
3. Introduce `EQS_Run_Query` core job runner + `EQS_Result` packet (`rawptr` + count + `type_tag`) in `haati/engine/eqs.odin` + Blueprint node `EQS_Run_Query` in `visual_script.odin`.

### Phase 2 — Reusable EQS Blocks & CSG Edge/Clearance Generators
- Add Nav-grid, donut, wall-clearance, and LoS scorer blocks (`hot.eqs_*`), plus a debug visualizer drawing scored points via `print_world_3d` / `gizmos`.

### Phase 3 — Dynamic Cubemap Probe Ring & Time-Sliced Capture
- Implement camera-snapped probe cascade slots validated against CSG/Physics3D clearance, capturing 1 cubemap face per frame into a cubemap array texture and updating L1/L2 SH diffuse irradiance.

### Phase 4 — Shader Sampling, CSG Blast Refreshes & Settings Presets
- Sample SH bounce + specular cubemap array in PBR shaders, hook `navmesh_notify_geometry_changed` / CAD CSG crater events into the probe priority queue, and wire Settings Manager presets.
