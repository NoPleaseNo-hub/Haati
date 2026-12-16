# Haati Engine Manual (v0.1.0-alpha)

Welcome to **Haati** (*built on the MoonHug game engine*). This quick reference covers the core workflow for creating projects, building levels, writing Odin / `.bodin` gameplay logic, authoring materials & audio, debugging performance, and packaging standalone builds.

## 1. Workspace Panels (Editor Workflow)

- **Project Hub** (`--project-hub` or hold `Shift` on launch): Create or switch between isolated game projects (`haati.project` + `assets/`).
- **Hierarchy** (`Ctrl+4`): Scene entity tree, nesting, prefab instances, visibility toggles, and drag-and-drop parenting.
- **File Explorer** (`Ctrl+5`): Collapsible **PROJECT** and **ENGINE** Quick Access sections, live search, async thumbnail previews, and context creation (`Assets/Create/*`).
- **Inspector** (`Ctrl+3`): Live property editor for transforms, components, Gameplay Tags, materials (with 1-click jump to Material Shader Graph), and async asset pickers.
- **Scene3D & Game** (`Ctrl+1` / `Ctrl+2`): 3D authoring viewport with CAD/CSG tools, `[Lit | Unlit | FakeLight]` modes, and live Play/Simulate preview.

## 2. How a Game Is Constructed

1. **Greybox & Carve Arena**: Enter CAD Mode in Scene3D (`Tools 1–7`) to sketch `CSGVolume` geometry; right-click multi-selected brushes for Union, Subtract, Intersect, or Join Brushes.
2. **Faker CSG Hybrid & Pure-Odin Physics**: Keep lightweight CSG + 64³ voxel SDF hulls for Macklin SDF / 3D physics (`core_components/physics_sdf`, `core_components/physics3d`) and runtime mesh-stamp carving (`csg.mesh_stamp`, `csg.mesh_stamp_impact`), layering art meshes on top.
3. **Core Modules vs Optional Plugins**: Core engine systems live in `core_components/`; optional add-ons and demos live in `plugins/` (toggleable in Project Settings -> Plugins).
4. **Paired `.odin` + `.bodin` (V3) Scripting**:
   - Gameplay scripts in `assets/scripts/` pair clean `.odin` source with a zero-JSON binary `.bodin` (`HTBDN003`) visual layout sidecar, organized around slim domain packages (`hot.`, `csg.`, `phys.`, `vfx.`, `audio.`, `anim.`, `move.`).
   - Visual graphs execute immediately in the in-engine Register Bytecode VM (<0.1 ms) and support **in-place Compound Comment-Bubble Expand** (`+`/`-`) and `Shift+Click` free-space pocket expansion.
   - **Odin Micro-Studio** provides syntax highlighting, async `odin check` diagnostics, struct padding inspection + 1-click Auto-Align, Drum Focus & Range sliders, Smart Fold, and `Ctrl+Drag` symbol drops into Blueprint Studio.
   - **Hot Reload v2.5** patches edited proc bodies in RAM via per-package `.obj` hot-patching (Tier 1) and falls back to SHM Relaunch (Tier 2) for struct/signature changes.
5. **Materials, Motion & Spatial Audio**:
   - **Material Shader Graph** (`Window -> Material Shader Graph`) authors PBR and custom fragment shaders with live mesh preview and inspectable code.
   - **Motion & Curve Studio** edits animation curves and maps imported rigs onto Control Rig controls (`ArmatureDeformedMesh`).
   - **Spatial Audio Mixer** provides Master/SFX/Music/Voice buses, 3D attenuation, and ray-traced obstacle occlusion/LPF.

## 3. Lighting, Real-Time GI & Reflections

- Lights default to `ambient = 0.0` — sealed rooms and unlit areas render **pitch black** in `Lit` mode (use Scene3D `[Unlit]` or `[FakeLight]` while editing dark interiors).
- All 3D meshes — CSG brushes, Faker meshes, static glTF meshes, and `ArmatureDeformedMesh` characters — cast real-time GPU shadows via the `4096×4096` 16-tile Shadow Atlas (3-cascade Directional CSM, Spot cones, and dual 6-face Point cubemaps).
- **2 Real-Time GI Solvers** backed by a `0.20 m` sparse voxel Brickmap and 2-cascade World SDF: **Screen-Probe Lumen** and **Cascaded SDFGI** (switchable in Graphics Settings), paired with DFAO, GTAO, SSCS contact shadows, and wall-occluded SSR + dynamic ReflectionProbes.
- Custom `.glsl` shaders can `#include "lighting_common.glsl"` and call `eval_light_shadow(...)` with `u_shadow_map` reserved at `set=2, binding=7`.

## 4. Wolf Guard V4, Overwatch & Standalone Packaging

- **Wolf Guard V4** isolates faulting editor panels in-process, clamps NaN/Inf transforms proactively, snapshots scenes asynchronously into a 32 MB double-buffered binary SHM vault (`HTWG0004`), and redacts host user paths (`C:\Users\<name>`) from crash/hang diagnostics.
- Toggle **Overwatch** from the top-right corner button to record live frame timings, worker thread utilization, and crash breadcrumbs via `builds/Haati_Overwatch` (`.exe` on Windows) into `logs/overwatch/`.
- Click **Package** (or run `haati package --project=<dir>`) to bundle project scenes, referenced assets, and `packages/essentials/*` into a standalone `.pak` player build.
- CLI commands: `haati.bat` (Windows) or `./haati.sh` (macOS / Linux / SteamOS) wrapping `setup | run | check | shaders | test | build | overwatch | package | scene-info`.
