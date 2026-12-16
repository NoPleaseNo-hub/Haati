# Haati Engine

> *"It compiles. All tests pass. That tells you the tests pass. It does not tell you the thing works."*
> — every engine programmer, eventually

**Haati** is a cross-platform 3D game engine and integrated Odin studio for **Windows x64**,
**SteamOS / Linux (`x64` & `arm64`)**, and **macOS (`arm64` Apple Silicon & `x64`)**, forked from
the [MoonHug](LICENSE) engine (zlib). It has grown a lot of features in a short time. Read that
sentence again, slowly, because it is both the selling point and the warning label.

**In one line:** multicore cross-platform game engine & integrated Odin studio (MoonHug fork):
pure-Odin 3D & Macklin SDF physics, destructible Faker CSG, binary `.bodin` V3 visual scripting with
Register Bytecode VM + Hot Reload v2.5 static `@(hot_proc)` execution, Material Shader Graph v2,
Control Rig Motion & Curve Studio, spatial Audio Mixer with ray-traced occlusion, Vulkan/Metal HDR
rendering with 2 real-time GI solvers + sparse brickmap, on-demand 3D NavMesh & async EQS,
`.pak` / `.app` / SteamOS packaging, and **Wolf Guard V4** proactive crash protection + Overwatch
frame-spike telemetry.

See [CHANGELOG.md](CHANGELOG.md) for what changed in the latest update and [MANUAL.md](MANUAL.md) for the editor quick reference.

---

## Where It Actually Stands

**Status: `v0.1.0-alpha` (Early Alpha).** Core editor, rendering, physics, CSG, scripting, audio,
motion, and standalone `.pak` packaging pipelines compile cleanly and pass automated leak-checked
test suites, but APIs, UI layouts, and asset schemas are still evolving rapidly prior to `v1.0`.

Supported host & target platforms:
- **Windows x64** — SDL3 + Vulkan (`SPIR-V`), Win32 GDI Overwatch & Wolf Guard Guardian.
- **SteamOS / Linux (`x64` & `arm64`)** — SDL3 + Vulkan (`SPIR-V`), Gamescope single-window
  auto-detection, KDE Plasma 6 / XDG Trash, POSIX SHM Wolf Guard Vault + SDL3/ImGui Overwatch.
- **macOS (`arm64` Apple Silicon & `x64`)** — SDL3 + Metal (`MSL`), Retina HiDPI font rasterization,
  Dark Aqua chrome, ad-hoc codesigning, `.app` bundle packaging, and POSIX SHM Wolf Guard Vault.

### Current Capabilities & Known Limitations (`v0.1.0-alpha`)
- **Runtime DLL footprint:** Zero gameplay-script DLLs and zero external Jolt physics DLLs. Windows
  builds ship with 8 SDL3 + SDL3_mixer codec DLLs (`SDL3.dll`, `SDL3_mixer.dll`, `libogg-0.dll`,
  `libopus-0.dll`, `libopusfile-0.dll`, `libwavpack-1.dll`, `libgme.dll`, `libxmp.dll`).
- **Binary vs text formats:** Scenes (`HTSCN001`), visual graph sidecars (`HTBDN003`), Wolf Guard
  SHM vaults (`HTWG0004`), and `.pak` bundles use compact binary TLV formats; human-editable project
  and settings files (`haati.project`, `haati.plugin`, editor settings) use plain text/JSON/KV.
- **Audio & Gameplay APIs:** Spatial Audio Mixer supports buses, 3D rolloff, and ray-traced obstacle
  occlusion/LPF; convolution/algorithmic reverb DSP is planned post-0.1. `hotGAS` is an Odin-native
  ability/modifier API (dedicated Blueprint node bindings are planned post-0.1).
- **Windows build prerequisites:** Compiling native editor/player binaries requires MSVC / Visual
  Studio Build Tools (`link.exe` + Windows SDK); `rc.exe` is optional during packaging (falls back
  cleanly to precompiled `haati/editor/haati.res`).

---

## What's In The Box

### Editor & Odin Micro-Studio
- **Project Hub** — resizable startup launcher (`--project-hub` or hold `Shift`), `Ctrl+Wheel` /
  `Cmd+Wheel` zoom scaling, template scaffolding, and isolated external project folders.
- **Inspector V2, File Explorer & Material Studio v2** — visual + code-backed PBR/fragment shader
  authoring with live mesh preview, async thumbnail asset pickers, collapsible **PROJECT / ENGINE**
  Quick Access sections, Gameplay Tags, Vec3 gizmos, and optional `haati_demos` proving ground scenes.
- **Embedded Odin Micro-Studio** — syntax highlighting, autocomplete, user snippets, Find/Replace,
  struct padding & alignment inspector with 1-click Auto-Align, Drum Focus & Range zoom sliders,
  Smart Fold / Collapse All, and background `odin check` diagnostics on a low-priority worker subprocess.
- **Full-declaration editing & call-site refactor queue** — procedures edit as complete
  `name :: proc(...) -> (...) { }` declarations with AST-backed call-site review across writable scripts.
- **Editable engine sources (with banner)** — `haati/engine`, `haati/editor`, `core_components/`, and
  `plugins/` open unlocked with a `[Core Script]` warning banner so you can inspect or tune engine
  code directly at your discretion.

### Blueprint Studio & Hot Reload v2.5
- `.bodin` = zero-JSON V3 (`HTBDN003`) / V2 layout sidecar paired with pure `<name>.odin` source,
  using slim domain packages (`hot.`, `csg.`, `phys.`, `vfx.`, `audio.`, `anim.`, `move.`).
  Visual graphs execute immediately in the sub-millisecond Register Bytecode VM and support
  in-place **Compound Comment-Bubble Expand** (`+`/`-` and `Shift+Click` free-space pockets).
- **2-Tier Hot Reload v2.5** — Tier 1 recompiles only the modified package to a tiny `.obj` and
  patches proc bodies live in RAM; Tier 2 (SHM Zero-Disk Relaunch) handles struct/signature changes
  with full LLVM inlining and zero runtime script DLLs.
- **Wolf Guard V2 Script Protection:**
  - **`hot.state_v2` field-by-field migration** — preserves live entity state across struct field
    reordering, numeric widening (`i32 -> f32`), vector resizing (`[2]f32 -> [3]f32`), and newly
    added `` `default:"..."` `` fields without zero-wiping gameplay state.
  - **Shadow Sandbox Pre-Flight** — dry-runs candidate code against live entity checkpoints (`dt = 0`)
    before committing a swap; crashing candidates are rejected with zero side effects.
  - **Wolf Guard Post-Swap Probation** — monitors newly swapped scripts for 120 frames, automatically
    restoring pre-tick entity state and rolling back to the last known-good version on fault or canary corruption.

### Runtime & Rendering
- **Pure-Odin 3D & Macklin SDF Physics** (`core_components/physics3d`, `core_components/physics_sdf`,
  Box2D in `plugins/physics2d`): zero external Jolt DLL; rigidbodies, colliders, ropes,
  gravity fields, joints, composable character movement library (`move.`), and analytic/SDF collision.
- **Destructible CSG ("Faker CSG")** (`core_components/cad_csg`): runtime booleans, `csg.mesh_stamp`
  & `csg.mesh_stamp_impact` surface deformation/carving, 64³ voxel SDF wrapping, and multi-option collider generation.
- **Motion & Spatial Audio** (`core_components/motion`, `core_components/audio`): Control Rig
  retargeting (`ArmatureDeformedMesh`), curve editor, mixer buses, and ray-traced obstacle occlusion/LPF.
- **Rendering & Real-Time GI** (`haati/engine/gfx`): precompiled SPIR-V (Vulkan) + MSL (Metal) shaders,
  4096×4096 16-tile shadow atlas (directional CSM, spot, dual point cubemaps), `0.20 m` 3-level `u64`
  sparse voxel Brickmap + 2-cascade World SDF, **2 switchable GI solvers** (`Screen-Probe Lumen` and
  `Cascaded SDFGI`), DFAO + GTAO + SSCS contact shadows, wall-occluded SSR &
  dynamic ReflectionProbes, dual-filter HDR bloom, and `Lit / Unlit / FakeLight` modes.
- **On-Demand 3D NavMesh & Async EQS** (`haati/engine/navigation_volume3d.odin`, `haati/engine/eqs.odin`):
  tiled walkable + 3D navigation with destruction quarantine and generic worker-thread spatial queries.
- **Packaging** (`haati package`): builds standalone distributables with `.pak` archives — `.exe` folder
  on Windows, self-contained `<Game>.app` bundle on macOS, and `<Game>.sh` + `<Game>.desktop` + bundled
  runtime `.so` libraries for SteamOS / Linux.

### Wolf Guard V4 & Frame-Spike Telemetry
- **Wolf Guard V4 ("Bodyguard, Not Necromancer")** — in-process proactive safety + out-of-process
  resurrection daemon:
  - **In-sandbox recovery** (Windows `SIGABRT`/assertion & SEH isolation) quarantines broken editor
    surfaces instead of crashing the whole editor.
  - **32 MB double-buffered Kernel RAM Vault** (`CreateFileMappingW` on Windows, POSIX `shm_open` on
    macOS & SteamOS) written asynchronously via zero-JSON dirty-bitmask `HTWG0004` binary snapshots
    across worker cores (`virtual.Arena` + `job_parallel_for`).
  - **Proactive firewalls** — NaN/Inf/zero-quaternion TRS clamping, subsystem circuit-breakers, RAM
    budgeting, soft-freeze tripwires, and a live Shield HUD indicator.
- **Overwatch** (`builds/Haati_Overwatch[.exe]`) — out-of-process frame-spike recorder and hardware
  telemetry monitor (WDDM PDH on Windows, `/proc` + AMDGPU DRM `fdinfo` on SteamOS/Linux,
  `sysctl`/`host_statistics`/`proc_pidinfo` on macOS).

### Scene Format
- **`HTSCN001`** binary `.scene`: tagged binary payload, CRC32-checked, with an embedded UTF-8
  summary (hierarchy + dependency GUIDs) at the front:
  ```bash
  ./haati.sh scene-info path/to/level.scene   # macOS / SteamOS / Linux
  .\haati.bat scene-info path\to\level.scene  # Windows
  ```

---

## Quick Start

### Windows (PowerShell / CMD)
```powershell
cd Haati_Engine

# First-time setup (vendored C libs, plugin links in haati/packages/)
.\haati.bat setup

# Build & launch the editor (add --project-hub to start in the Project Hub)
.\haati.bat run

# Typecheck / test / adversarial / stress / package standalone game
.\haati.bat check --project-hub
.\haati.bat test
.\haati.bat test --adversarial
.\haati.bat test --stress
.\haati.bat package --project=C:\Path\To\MyGame
```

### SteamOS / Linux & macOS
On immutable **SteamOS** (no `sudo` or `pacman` needed!) or any Linux / macOS machine without Odin installed, `./haati.sh bootstrap-odin` downloads a portable Odin toolchain directly into `tools/odin/`.

Prerequisites:
- **macOS:** `xcode-select --install` and `brew install sdl3 sdl3_mixer`
- **Ubuntu / Debian:** `sudo apt install build-essential libsdl3-dev libsdl3-mixer-dev`
- **Arch / Desktop Linux:** `sudo pacman -S base-devel sdl3 sdl3_mixer` *(on SteamOS, bundle `libSDL3.so.0` and `libSDL3_mixer.so.0` into `haati/lib/linux/` or use system/Homebrew SDL3 + SDL3_mixer)*

```bash
cd Haati_Engine
chmod +x haati.sh

# Optional: portable Odin install into tools/odin/ (zero sudo required)
./haati.sh bootstrap-odin

# First-time setup (builds Box2D, stb, cgltf, and Dear ImGui static archives)
./haati.sh setup

# Build & launch the editor
./haati.sh run

# Typecheck / test / adversarial / stress / package standalone game (.app on macOS, .sh + .desktop on SteamOS/Linux)
./haati.sh check --project-hub
./haati.sh test
./haati.sh test --adversarial
./haati.sh test --stress
./haati.sh package --project=/path/to/MyGame
```

> On Windows, remove NTFS junctions with `cmd /c rmdir "<path>"` (or `haati.bat clean`), **never** a recursive delete on a junction target.

## License

zlib — see [LICENSE](LICENSE). All original MoonHug copyright notices are preserved.
Third-party components and icon/font licenses are listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
