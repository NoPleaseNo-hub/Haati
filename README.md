# Haati Engine

> *"It compiles. All tests pass. That tells you the tests pass. It does not tell you the thing works."*
> — every engine programmer, eventually

**Haati** is a cross-platform 3D game engine and integrated Odin studio for **Windows x64**,
**SteamOS / Linux (`x64` & `arm64`)**, and **macOS (`arm64` Apple Silicon & `x64`)**, forked from
the [MoonHug](LICENSE) engine (zlib). It has grown a lot of features in a short time. Read that
sentence again, slowly, because it is both the selling point and the warning label.

**In one line:** multicore cross-platform game engine & integrated Odin studio (MoonHug fork):
pure-Odin 3D & SDF physics, destructible CSG, `.bodin` visual scripting with V2 `F7` hot-cartridge
state migration & rollback, Vulkan/Metal HDR rendering with 3 real-time GI solvers + sparse brickmap,
on-demand 3D NavMesh & async EQS, `.pak` / `.app` / SteamOS packaging, and **Wolf Guard V4**
proactive crash protection + Overwatch frame-spike telemetry.

See [CHANGELOG.md](CHANGELOG.md) for what changed in the latest update and [MANUAL.md](MANUAL.md) for the editor quick reference.

---

## Where It Actually Stands

**Status: pre-alpha. Personal project. Not production-ready. Not close.**

Supported host & target platforms:
- **Windows x64** — SDL3 + Vulkan (`SPIR-V`), Win32 GDI Overwatch & Wolf Guard Guardian.
- **SteamOS / Linux (`x64` & `arm64`)** — SDL3 + Vulkan (`SPIR-V`), Gamescope single-window
  auto-detection, KDE Plasma 6 / XDG Trash, POSIX SHM Wolf Guard Vault + SDL3/ImGui Overwatch.
- **macOS (`arm64` Apple Silicon & `x64`)** — SDL3 + Metal (`MSL`), Retina HiDPI font rasterization,
  Dark Aqua chrome, ad-hoc codesigning, `.app` bundle packaging, and POSIX SHM Wolf Guard Vault.

---

## What's In The Box

### Editor & Odin Micro-Studio
- **Project Hub** — resizable startup launcher (`--project-hub` or hold `Shift`), `Ctrl+Wheel` /
  `Cmd+Wheel` zoom scaling, template scaffolding, and isolated external project folders.
- **Inspector V2, Unified Catalog & Material Studio** — node/property PBR material authoring,
  Gameplay Tags, Vec3 gizmos, and interactive in-editor guide / proving ground scenes.
- **Embedded Odin IDE** — syntax highlighting, autocomplete, user snippets, Find/Replace, background
  `odin check` diagnostics on a low-priority worker subprocess (in-RAM syntax pass first, real compiler second).
- **Full-declaration editing & call-site refactor queue** — procedures edit as complete
  `name :: proc(...) -> (...) { }` declarations with AST-backed call-site review across writable scripts.
- **Read-only engine sources** — `haati/engine`, `haati/editor`, `haati/packages`, `plugins/`,
  `tools/` and built-in hot scripts open read-only: inspect, copy, or clone into your own `.bodin`.

### Blueprint Studio & V2 Hot Cartridge (`F7`)
- `.bodin` = one file holding real Odin source ("Zone 1") plus generated graph code and layout.
  Graphs and `@(hot_script)` / `@(hot_reload)` Odin scripts compile into native `.dll` / `.so` / `.dylib`
  cartridges (`F7`).
- **V2 Hot Cartridge Upgrade:**
  - **`hot.state_v2` field-by-field migration** — preserves live entity state across struct field
    reordering, numeric widening (`i32 -> f32`), vector resizing (`[2]f32 -> [3]f32`), and newly
    added `` `default:"..."` `` fields without zero-wiping gameplay state.
  - **Shadow Sandbox Pre-Flight** — dry-runs candidate code against live entity checkpoints (`dt = 0`)
    before committing a swap; crashing candidates are rejected with zero side effects.
  - **Wolf Guard Post-Swap Probation** — monitors newly swapped scripts for 120 frames, automatically
    restoring pre-tick entity state and rolling back to the last known-good version on fault or canary corruption.
  - **Dirty Micro-Unit Partial Swaps** — compiles and patches only edited script units without
    resetting sibling hot scripts.

### Runtime & Rendering
- **Pure-Odin 3D & SDF Physics** (`plugins/physics3d`, `plugins/physics_sdf`, Box2D in `plugins/physics2d`):
  zero external Jolt DLL; rigidbodies, colliders, ropes, gravity fields, joints, character controller,
  and analytic/SDF collision primitives.
- **Destructible CSG ("Faker CSG")** (`plugins/cad_csg`): runtime booleans, surface stamps, GPU mesh
  deformation, 64³ voxel SDF wrapping, and multi-option collider generation.
- **Rendering & Real-Time GI** (`haati/engine/gfx`): precompiled SPIR-V (Vulkan) + MSL (Metal) shaders,
  4096×4096 16-tile shadow atlas (directional CSM, spot, dual point cubemaps), `0.20 m` 3-level `u64`
  sparse voxel Brickmap + 2-cascade World SDF, **3 switchable GI solvers** (`Screen-Probe Lumen`,
  `Cascaded SDFGI`, `Radiance Cascades`), DFAO + GTAO + SSCS contact shadows, wall-occluded SSR &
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
- **macOS:** `xcode-select --install` and `brew install sdl3`
- **Ubuntu / Debian:** `sudo apt install build-essential cmake libsdl3-dev`
- **Arch / Desktop Linux:** `sudo pacman -S base-devel cmake sdl3` *(on SteamOS, bundle `libSDL3.so.0` into `haati/lib/linux/` or use system/Homebrew SDL3)*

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
