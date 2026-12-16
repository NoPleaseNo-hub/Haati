# Changelog

All notable updates to **Haati Engine** are recorded here.

---

## v0.1.0-alpha — First Public Alpha Baseline

### Blueprint Studio, Odin Micro-Studio & Hot Reload v2.5
- **Hybrid In-Place Compound Expand (`+`/`-` & `Shift+Click`)**: Expand helper proc call nodes in-place inside collapsible comment bubbles (or into free-space pockets) with deterministic layout push-out, adaptive `Condition` / `Math_Expr` input sizing with automatic sibling nudging, nested cycle/depth guards, and round-trip `.bodin` V3 (`HTBDN003`) persistence.
- **Inline Odin Type Autocomplete**: Replaced closed Type/Container dropdowns in **Structs & Fields**, **Self-State Variables**, and **Details** with sleek inline `name : type` fields backed by live Odin autocomplete — supporting GPU `f16`, pointers (`^T`), slices/dynamic/fixed arrays, `bit_set`, `bit_field`, local script structs/enums, and `Proc_Catalog` package types.
- **Hot Reload v2.5 & Seamless Doppelgänger Relaunch v2**: Added Tier 1 per-package `.obj` live proc-body patching alongside Two-Phase Pre-Warm-Then-Snap SHM Relaunch (restoring open windows, pop-out OS viewports, and focus with zero double scene load), plus slim domain scripting packages (`hot.`, `csg.`, `phys.`, `vfx.`, `audio.`, `anim.`, `move.`).
- **Odin Micro-Studio Polish**: Added struct byte/padding alignment lens + 1-click Auto-Align, unlocked core engine script editing with clear warning banner, expanded Drum Focus (up to `3.0x`) & Range sliders, Smart Fold / Collapse All, cursor-anchored `Ctrl+Wheel` scroll/grid zoom, true glyph-ink optical icon centering across UI scales, and async workspace file discovery.
- **Lighting & Skybox Fixes**: Directional light linear RGB color now tints the procedural skybox sun disc & horizon tint, and upward-facing floors use hemispherical diagonal sky-escape rays + 5-tap cone DFAO (eliminating phantom double shadows beneath floating objects while keeping sealed rooms dark).
- **File Explorer & Inspector Ergonomics**: Added collapsible **PROJECT / ENGINE** Quick Access sections, async thumbnail previews in asset dropdowns, and Material Studio v2 with code-backed shader graphs + live preview meshes.

### Core Modules, Motion, Spatial Audio & Packaging
- **Core Module Consolidation**: Moved `cad_csg`, `physics3d`, `physics_sdf`, `audio`, `motion`, `input_manager`, `text`, and `sprites` under `core_components/` and retired legacy `plugins/moonhug_animation/`.
- **Motion & Curve Studio (`core_components/motion`)**: Added Control Rig retargeting (`ArmatureDeformedMesh`), curve editing, and humanoid bone normalization without JSON animation pipelines.
- **Spatial Audio Mixer (`core_components/audio`)**: Added mixer buses, 3D attenuation, and ray-traced obstacle occlusion/LPF.
- **Standalone `.pak` Packaging & Privacy Hardening**:
  - Fixed `--scene` `.pak` closure to always ship `packages/essentials/*` default PBR shaders/materials and multi-scene project graphs.
  - Added automatic Windows `.rc -> .res` compiler discovery with clean fallback to precompiled `haati/editor/haati.res` when `rc.exe` is unavailable, plus single-build headless import reuse and cached `haati_cli.exe` invocation.
  - Hardened Overwatch hang stack traces and Wolf Guard recovery metadata (`project_root_hash` + `redact_report_path` / `redact_report_text`) so host `C:\Users\<name>` paths never leak into logs or popups.

---

## v0.116.0 (Pre-Split Internal Milestone) — Real-Time GI & Brickmap, Wolf Guard V4, Pure-Odin Physics, Material Studio & Cross-Platform Support

### Rendering, Global Illumination & Reflections
- **3 Switchable Real-Time GI Solvers** backed by a `0.20 m` 3-level `u64` sparse voxel Brickmap and 2-cascade World SDF (`0.18 m` near / `0.80 m` far):
  - **Screen-Probe Lumen** (`lumen_sp_trace`, `lumen_sp_filter_sh`, `lumen_sp_gather`, temporal accumulation & A-Trous denoiser) with world-space corridor seeding and screen-space HDR disocclusion fallback when no probe data covers a surface.
  - **Cascaded SDFGI** (`sdfgi_update`, `sdfgi_apply`) expanded to `2.0 m` near (`32×16×32 m`, forward-biased `+4.0 m` along camera look for ~20 m forward reach) and `5.5 m` far (`88×44×88 m`), with unified brickmap probe relocation and zero fast-move bright-flash pop.
  - **Radiance Cascades** (`rc_cascade`, `rc_resolve`) 2-cascade screen-anchored angular intervals.
- **Multi-Slab CSG Corner & Lip Leak Fixes**:
  - Brickmap direct shading now samples shadow taps strictly from actual exposed voxels (`exp_mask`), stays conservative on partially abutted overhang/corner bricks, gates sky ambient by brickmap sky visibility (keeping sealed interiors pitch black), and removes unexposed cross-face radiance borrowing across all tracers.
  - Safe camera-biased corner ray origins (`bm_safe_ray_origin`), zero `step == 0` sky escape through thin CSG slabs, and tightened wall-visibility probe margins.
  - Fixed DFAO concave-corner inversion (`eval_world_dfao`) so tight corners under overhangs darken instead of flipping bright.
- **Wall-Occluded Reflections (SSR + ReflectionProbes + Sky Specular)**:
  - Screen-Space Reflections (`composite_tonemap.frag.glsl`) now catch wall-divider crossings via binary search, reject backface X-ray hits, and terminate behind solid dividers instead of reflecting rooms behind walls on continuous reflective slabs.
  - `eval_reflection_probes_ex` gates probe weights via World-SDF segment visibility across walls, and `eval_analytic_sky_spec` uses an 8-step adaptive SDF march.
- **GTAO, Bent Normals, SSCS Contact Shadows, GPU Mesh Deform & Slime Lens SDF Shader** compiled to both SPIR-V (Vulkan) and MSL (Metal).

### Wolf Guard V4 ("Bodyguard, Not Necromancer")
- **In-Process Proactive Defense**: Windows `SIGABRT`/assertion & SEH sandbox recovery isolates faulting editor panels/surfaces instead of crashing the whole editor; added proactive NaN/Inf/zero-quaternion TRS clamping, subsystem circuit-breakers, soft-freeze tripwires, and a live Shield HUD indicator.
- **32 MB Double-Buffered Kernel RAM Vault**: Replaced legacy synchronous JSON snapshots with asynchronous multi-core (`virtual.Arena` + `job_parallel_for`) zero-JSON dirty-bitmask `HTWG0004` binary snapshots across `Slot 0` / `Slot 1`.
- **Full Watchdog -> Wolf Guard Unification**: Retired legacy `watchdog.odin` and unified IPC + out-of-process Overwatch guardian across Windows, Linux/SteamOS, and macOS.

### Physics, Destructible CSG & Spatial AI
- **Pure-Odin 3D & SDF Physics** (`plugins/physics3d`, `plugins/physics_sdf`): Replaced external `joltc.dll` with native Odin rigidbodies, XPBD/SI SDF solvers, ropes (`PhysicsRope3D`), gravity fields (`GravityField`), particles, and character controllers.
- **Destructible CSG Upgrades** (`plugins/cad_csg`): Added `64³` voxel SDF wrapping, analytic collider wrapping, and runtime destruction API.
- **On-Demand 3D NavMesh & Async EQS**: Added `navigation_volume3d.odin`, `NavInvoker`, generic async `EQS_Run_Query` spatial queries, and dynamic time-sliced `ReflectionProbe` placement.

### Editor, Material Studio, IDE & Hot Cartridge V2
- **V2 Hot Cartridge (`F7`)**: Field-by-field `hot.state_v2` state migration, Shadow Sandbox Pre-Flight (`dt = 0`), 120-frame Wolf Guard post-swap probation with automatic rollback, and dirty micro-unit partial swaps.
- **Inspector V2, Material Studio & Unified Catalog**: Redesigned property inspector (`inspector_v2.odin`), interactive Material Studio, Gameplay Tags, Vec3 world gizmos, dockable drawers, Interactive Guide, and Proving Ground test scenes.
- **Odin Micro-Studio & `.bodin` Hardening**: Added user snippets, hardened incremental typing/incomplete-syntax handling, infinite-loop protection, and fixed ImGui zoom-HUD assert crashes & Project Hub relaunch hangs.
- **Cross-Platform Tooling**: Added `haati.bat`, `haati.sh` (with zero-sudo `bootstrap-odin` for immutable SteamOS), Linux/macOS Overwatch telemetry, and POSIX SHM Wolf Guard Vault.

### Verification & Adversarial Testing
- Expanded automated verification to **65 unit/invariant tests** + **22 adversarial curveball tests** (human typo/WIP torture, infinite-loop hot-reload sandbox rejection, Wolf Guard V4 double-buffer corruption/OOM/cycle recovery, frame-spike & zero-allocation gates) — all passing with `Tracking_Allocator` zero-leak / zero-bad-free enforcement.
