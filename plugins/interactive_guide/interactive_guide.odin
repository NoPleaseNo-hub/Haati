package interactive_guide

// =============================================================================
// INTERACTIVE BEGINNER BUILDER GUIDE — CORE KNOWLEDGE BASE & NESTED SEARCH
// =============================================================================
// Pure Odin runtime package (zero ImGui imports so `haati test` tests every
// glossary term, rich-text markup link, nested search filter, and scene audit).

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "haati:engine"
import physics3d "haati:packages/physics3d"

Glossary_Domain :: enum u8 {
	Memory_And_Code = 0,
	Geometry_CSG_SDF = 1,
	Physics_Movement = 2,
	Rendering_Shaders = 3,
	Engine_And_Apps = 4,
}

GLOSSARY_DOMAIN_LABELS := [Glossary_Domain]string{
	.Memory_And_Code   = "Memory & Code",
	.Geometry_CSG_SDF  = "Geometry, CSG & SDF",
	.Physics_Movement  = "Physics & Movement",
	.Rendering_Shaders = "Lighting & Shaders",
	.Engine_And_Apps   = "Engine, UI & Apps",
}

Glossary_Term :: struct {
	id:            string,
	term:          string,
	stands_for:    string,
	aliases:       string,
	domain:        Glossary_Domain,
	plain_english: string,
	analogy:       string,
	in_haati:      string,
	related_ids:   []string,
}

GLOSSARY_TERMS := [?]Glossary_Term{
	// --- Memory & Coding ---
	{
		id            = "heap",
		term          = "Heap",
		stands_for    = "Dynamic / Heap Memory",
		aliases       = "heap malloc new free allocator dynamic memory leak",
		domain        = .Memory_And_Code,
		plain_english = "A shared warehouse of RAM where programs ask for flexible, long-lived chunks of memory while running.",
		analogy       = "Renting a storage unit when you do not know how many boxes you will have — remember to return the key (free) when finished.",
		in_haati      = "Haati keeps gameplay updates off the heap using fixed-size pools, generational handles, and `temp_allocator` resets every frame so there are no garbage-collection stutters.",
		related_ids   = {"stack", "arena", "pointer"},
	},
	{
		id            = "stack",
		term          = "Stack",
		stands_for    = "Call Stack Memory",
		aliases       = "stack local variables scope automatic lifetime",
		domain        = .Memory_And_Code,
		plain_english = "Fast scratch memory inside a procedure for fixed-size local variables that disappear automatically when the procedure returns.",
		analogy       = "A stack of cafeteria trays: the last tray placed on top is always the first one cleared away.",
		in_haati      = "Small math values (`f32`, `[3]f32`, `Hot_Entity`) live on the stack for zero allocation cost; very large structs belong on a `Pool` or heap.",
		related_ids   = {"heap", "arena"},
	},
	{
		id            = "arena",
		term          = "Arena / Temp Allocator",
		stands_for    = "Linear Frame Scratch Arena",
		aliases       = "arena temp_allocator scratch linear allocator free_all",
		domain        = .Memory_And_Code,
		plain_english = "A temporary memory bucket you can drop strings or lists into during one frame, then wipe all at once at the end of the frame.",
		analogy       = "Writing notes on a whiteboard during a meeting and erasing the whole board in one swipe afterwards.",
		in_haati      = "Most UI formatting and search results in Haati use `context.temp_allocator`, cleared automatically every frame.",
		related_ids   = {"heap", "stack"},
	},
	{
		id            = "pointer",
		term          = "Pointer (^T / ^Ref)",
		stands_for    = "Memory Address / By-Reference Link",
		aliases       = "pointer ref rawptr address dereference mutate in place",
		domain        = .Memory_And_Code,
		plain_english = "Instead of handing someone a photocopy of a variable, a pointer hands them the exact address so edits change the original.",
		analogy       = "Giving someone your Google Doc link instead of emailing a separate PDF copy.",
		in_haati      = "Blueprint pins show a filled circle for Copy (`T`) and a diamond `^Ref` for Pointer (`^T`) so you know whether edits affect the stored variable.",
		related_ids   = {"handle", "struct"},
	},
	{
		id            = "slice",
		term          = "Slice ([]T)",
		stands_for    = "Pointer + Length Window",
		aliases       = "slice view array window subslice range",
		domain        = .Memory_And_Code,
		plain_english = "A lightweight view pointing to a run of items inside an array (where it starts + how many items), without copying anything.",
		analogy       = "Saying 'read pages 10 to 20 of that book' without tearing the pages out.",
		in_haati      = "Haati's Visual Graphs support `Sub_Slice` on arrays to read windows cleanly without copying buffers.",
		related_ids   = {"dynamic_array", "pointer"},
	},
	{
		id            = "dynamic_array",
		term          = "Dynamic Array",
		stands_for    = "[dynamic]T Growable List",
		aliases       = "dynamic array list vector append resize",
		domain        = .Memory_And_Code,
		plain_english = "A list that automatically grows when you append more items to it, backed by heap memory.",
		analogy       = "An accordion folder that expands as you add more documents.",
		in_haati      = "Blueprints support Fixed `[N]T`, Bounded (`[Cap]T` + count, zero heap), Slice `[]T`, and `[dynamic]T` lists.",
		related_ids   = {"heap", "slice"},
	},
	{
		id            = "struct",
		term          = "Struct",
		stands_for    = "Data Structure / Bundle of Fields",
		aliases       = "struct record object fields data pod",
		domain        = .Memory_And_Code,
		plain_english = "A named bundle of related fields grouped together (for example `health: f32`, `speed: f32`, `is_grounded: bool`).",
		analogy       = "A character's ID card with labeled boxes for Name, Speed, and HP.",
		in_haati      = "Every Component (`CharacterController3D`, `Camera`, `Button`) and custom Blueprint data type is an Odin `struct`.",
		related_ids   = {"enum", "component"},
	},
	{
		id            = "enum",
		term          = "Enum",
		stands_for    = "Enumeration / Fixed Set of Choices",
		aliases       = "enum options choices switch state mode",
		domain        = .Memory_And_Code,
		plain_english = "A fixed dropdown list of named options (such as `.Pressed`, `.Released`, `.Both`) so invalid states are impossible.",
		analogy       = "Traffic light states: Red, Yellow, Green — never 'Purple'.",
		in_haati      = "Works seamlessly with Blueprint `Switch_Value` and `BitSet_Op` nodes and Inspector dropdowns.",
		related_ids   = {"struct"},
	},
	{
		id            = "handle",
		term          = "Handle (Generational)",
		stands_for    = "Slot Index + Generation ID",
		aliases       = "handle transform_handle hot_entity pool aba stale safe reference",
		domain        = .Memory_And_Code,
		plain_english = "A safe ID ticket (`index` + `generation` counter) instead of a raw pointer, so if an object is destroyed, old tickets immediately know it is gone.",
		analogy       = "A numbered coat-check ticket stamped with today's date so yesterday's ticket cannot claim someone else's coat.",
		in_haati      = "`Transform_Handle` and `Hot_Entity` use generational handles inside `Pool(T)` to prevent use-after-free crashes.",
		related_ids   = {"pointer", "entity"},
	},
	{
		id            = "guid",
		term          = "GUID / UUID",
		stands_for    = "Globally Unique Identifier",
		aliases       = "guid uuid 128-bit asset id meta rename safe",
		domain        = .Memory_And_Code,
		plain_english = "A unique 128-bit ID assigned to assets and component types so moving or renaming files never breaks scene links.",
		analogy       = "A permanent passport number — changing your shirt or moving houses does not change the number.",
		in_haati      = "Stored in `<asset>.meta` files and `@(typ_guid={...})` attributes on components.",
		related_ids   = {"scene", "prefab"},
	},
	{
		id            = "c_abi",
		term          = "C-ABI",
		stands_for    = "C Application Binary Interface",
		aliases       = "abi c_abi dll boundary hot_api proc \"c\" calling convention",
		domain        = .Memory_And_Code,
		plain_english = "A universal contract for how compiled code lays out bytes and calls functions across DLL boundaries safely.",
		analogy       = "Standardized shipping containers so two different factories can swap cargo without custom cranes.",
		in_haati      = "`Engine_Hot_API` uses `C-ABI` (`Hot_Entity`, POD structs) so `F7` hot-reloaded DLLs talk safely to `Haati.exe`.",
		related_ids   = {"hot_reload", "handle"},
	},
	{
		id            = "hot_reload",
		term          = "Hot-Reload (F7)",
		stands_for    = "Live Gameplay Code Swap",
		aliases       = "hot_reload f7 hot_cartridge dll live swap iterate",
		domain        = .Memory_And_Code,
		plain_english = "Rebuilding gameplay scripts into `hot_cartridge.dll` and swapping them into the running game without restarting the editor.",
		analogy       = "Swapping a race car's steering wheel logic cleanly between laps without rebuilding the track.",
		in_haati      = "Press `F7` to compile `.bodin` / `@(hot_proc)` scripts (~240 ms) with rollback protection if anything faults.",
		related_ids   = {"c_abi", "bodin"},
	},
	{
		id            = "delegate",
		term          = "Delegate",
		stands_for    = "Callable Procedure Reference / Event Hook",
		aliases       = "delegate callback event bind input trigger procedure",
		domain        = .Memory_And_Code,
		plain_english = "A wire or handle pointing to a procedure ('run THIS action later when Jump is pressed' or 'when a button is clicked').",
		analogy       = "Leaving a callback phone number at a desk: 'Call me when my order is ready.'",
		in_haati      = "Cyan diamond `Delegate` pins connect a `Custom_Proc_Entry` directly to `Bind_Input_Action`, `Bind_Input_Vector`, or `Delegate_Bind`.",
		related_ids   = {"bodin", "ui_canvas"},
	},
	{
		id            = "dt",
		term          = "dt (Delta Time)",
		stands_for    = "Seconds Elapsed Since Last Frame",
		aliases       = "dt delta time framerate independent speed seconds object_dt",
		domain        = .Memory_And_Code,
		plain_english = "How long one frame took in seconds (about `0.0167` at 60 FPS). Multiply speed by `dt` so characters move at the same speed on 60 Hz and 144 Hz monitors.",
		analogy       = "Distance = Speed × Time: walking 5 m/s always covers 5 meters in 1 second no matter how fast your watch ticks.",
		in_haati      = "`Event_Tick` provides `Raw dt` and `Object dt` (scaled by slow-mo / TimeScale zones).",
		related_ids   = {"fixed_update"},
	},
	{
		id            = "fixed_update",
		term          = "Fixed Tick / Update",
		stands_for    = "Constant-Step Physics Loop",
		aliases       = "fixed tick physics step timestep accumulator interpolation",
		domain        = .Memory_And_Code,
		plain_english = "Running physics in steady, identical time slices (e.g. 60 times/sec) regardless of visual frame rate so jumps and collisions behave consistently.",
		analogy       = "A metronome ticking steadily while the camera pans smoothly between beats.",
		in_haati      = "`CharacterController3D` and `Rigidbody` step inside Physics Fixed Tick (`physics3d_step`) after reading `desired_velocity`.",
		related_ids   = {"dt", "character_controller"},
	},
	{
		id            = "deterministic",
		term          = "Deterministic",
		stands_for    = "Same Inputs -> Same Output Every Time",
		aliases       = "deterministic repeatable seeded consistent replay",
		domain        = .Memory_And_Code,
		plain_english = "Behavior that produces identical results given the same starting state and inputs, instead of random drift.",
		analogy       = "A recipe using exact grams rather than 'a pinch of this'.",
		in_haati      = "Tiled navmesh baking, fixed-step physics, and `.bodin` bytecode VM loop fuses keep simulation predictable.",
		related_ids   = {"fixed_update", "vm"},
	},

	// --- Geometry, CSG & SDF ---
	{
		id            = "csg",
		term          = "CSG",
		stands_for    = "Constructive Solid Geometry",
		aliases       = "csg constructive solid geometry brush union subtract intersect carve cad geomod",
		domain        = .Geometry_CSG_SDF,
		plain_english = "Building 3D levels and props by adding, subtracting, and intersecting solid shapes (boxes, cylinders, wedges, arches) like digital clay or woodshop blocks.",
		analogy       = "Carving a doorway by taking a solid wall block and subtracting a smaller door-shaped block out of it.",
		in_haati      = "In Haati's `cad_csg` plugin (`CSGVolume`), `+` Additive brushes build geometry and `-` Subtractive brushes carve holes — even dynamically at runtime!",
		related_ids   = {"boolean", "sdf", "brickmap"},
	},
	{
		id            = "sdf",
		term          = "SDF (often mistyped FSD)",
		stands_for    = "Signed Distance Field",
		aliases       = "sdf fsd signed distance field distance field world_sdf physics_sdf collision",
		domain        = .Geometry_CSG_SDF,
		plain_english = "A 3D grid or formula that tells any point in space: 'How many meters away is the nearest solid wall? (Negative = inside solid, 0 = on surface, Positive = open air).'",
		analogy       = "Hot-and-cold radar telling you the exact distance to the nearest wall in every direction.",
		in_haati      = "Haati uses SDFs for BOTH Macklin 3D Physics (`physics_sdf`, capsule/character sweeps, rigids) AND Global Illumination / DFAO (`world_sdf`).",
		related_ids   = {"csg", "voxel", "brickmap", "capsule_sweep"},
	},
	{
		id            = "boolean",
		term          = "Boolean (CSG)",
		stands_for    = "Union / Subtract / Intersect Shape Ops",
		aliases       = "boolean union subtract intersect carve hollow combine",
		domain        = .Geometry_CSG_SDF,
		plain_english = "Combining two 3D volumes by merging them (`Union`), carving one out of the other (`Subtract`), or keeping only where they overlap (`Intersect`).",
		analogy       = "Cookie cutters (`Subtract`), welding metal parts together (`Union`), or finding overlap (`Intersect`).",
		in_haati      = "Select 2+ `CSGVolume` objects (`Ctrl+Click`) and right-click in Scene 3D for instant Union, Subtract, Intersect, or Join Brushes.",
		related_ids   = {"csg", "pivot"},
	},
	{
		id            = "voxel",
		term          = "Voxel",
		stands_for    = "Volume Pixel (3D Grid Cell)",
		aliases       = "voxel cell 3d grid cube 0.20m",
		domain        = .Geometry_CSG_SDF,
		plain_english = "A tiny 3D cube in a spatial grid — the 3D equivalent of a 2D pixel on your screen.",
		analogy       = "A single LEGO brick inside a huge 3D grid.",
		in_haati      = "Haati's World Brickmap stores sparse `0.20 m` occupancy voxels (64 voxels per 4×4×4 brick) for fast lighting & physics traces.",
		related_ids   = {"brickmap", "sdf"},
	},
	{
		id            = "brickmap",
		term          = "Brickmap",
		stands_for    = "Sparse 3-Level 4x4x4 Voxel Hierarchy",
		aliases       = "brickmap supergrid brick 4x4x4 sparse acceleration raymarch dda",
		domain        = .Geometry_CSG_SDF,
		plain_english = "A memory-smart 3D map that skips empty air in big chunks and only stores tiny 4×4×4 voxel bricks where walls actually exist.",
		analogy       = "A street atlas that skips empty ocean pages and only prints detailed street blocks where buildings stand.",
		in_haati      = "Powers sharp GI bounce lighting (`Radiance_Cascades` / `Screen_Probe_Lumen`) and triangle-accurate static mesh SDF physics (`MeshCollider`).",
		related_ids   = {"voxel", "sdf", "gi"},
	},
	{
		id            = "mesh",
		term          = "Mesh (Triangles / .glb)",
		stands_for    = "3D Surface Made of Vertices & Triangles",
		aliases       = "mesh glb fbx model vertices triangles meshfilter meshrenderer",
		domain        = .Geometry_CSG_SDF,
		plain_english = "A hollow 3D shell made out of connected triangles used to draw props, characters, and environments.",
		analogy       = "An origami sculpture folded from paper triangles.",
		in_haati      = "`MeshFilter` picks which `.glb`/CSG mesh to draw, and `MeshRenderer` draws it with a `Material`.",
		related_ids   = {"csg", "lod", "pbr"},
	},
	{
		id            = "transform",
		term          = "Transform",
		stands_for    = "Position + Rotation + Scale + Parent",
		aliases       = "transform pos position rotation scale parent child hierarchy local world",
		domain        = .Geometry_CSG_SDF,
		plain_english = "Every object's location, facing direction, size, and parent-child link in the 3D world.",
		analogy       = "A seat bolted inside a moving bus: the seat's local position stays fixed inside the bus while its world position moves with the bus.",
		in_haati      = "Child objects (like a `Camera` attached under `Player`) inherit their parent's position and rotation automatically.",
		related_ids   = {"entity", "forward", "euler", "quaternion"},
	},
	{
		id            = "forward",
		term          = "Forward Axis (-Z)",
		stands_for    = "Where Objects & Cameras Look (-Z)",
		aliases       = "forward axis -z +x right +y up camera facing coordinate system",
		domain        = .Geometry_CSG_SDF,
		plain_english = "In Haati's 3D right-handed coordinates: `+Y` is Up, `+X` is Right, and `-Z` is Forward (into the screen).",
		analogy       = "Standing on a stage facing `-Z`: stepping to your right is `+X`, jumping up is `+Y`, walking forward is `-Z`.",
		in_haati      = "`Camera` looks along `-Z` and `[Transform] Get Axes` outputs the rotated world `Forward (-Z)`, `Right (+X)`, and `Up (+Y)` for WASD movement.",
		related_ids   = {"transform", "camera", "euler"},
	},
	{
		id            = "quaternion",
		term          = "Quaternion ([4]f32)",
		stands_for    = "4-Number Gimbal-Lock-Free 3D Rotation",
		aliases       = "quaternion quat xyzw rotation orientation gimbal lock",
		domain        = .Geometry_CSG_SDF,
		plain_english = "A 4-number math representation `(x, y, z, w)` of 3D orientation that never glitches or locks up when looking straight up/down.",
		analogy       = "A gyroscope that can spin smoothly in any 3D direction without mechanical hinges jamming.",
		in_haati      = "`Transform.rotation` is stored as a quaternion internally; use `[Transform] Set Rotation (Euler Deg)` when driving yaw/pitch from mouse look.",
		related_ids   = {"euler", "transform"},
	},
	{
		id            = "euler",
		term          = "Euler Angles (Deg)",
		stands_for    = "Pitch (X), Yaw (Y), Roll (Z) in Degrees",
		aliases       = "euler pitch yaw roll degrees turn rotate mouse look",
		domain        = .Geometry_CSG_SDF,
		plain_english = "Human-friendly rotation measured in degrees around three axes: Pitch (nod up/down), Yaw (turn left/right), Roll (tilt sideways).",
		analogy       = "Airplane controls: nose up/down = Pitch, compass turn = Yaw, wing tilt = Roll.",
		in_haati      = "Keep `yaw` and clamped `pitch` (`-85..+85`) in two Blueprint float variables and feed `[Transform] Set Rotation (Euler Deg)`.",
		related_ids   = {"quaternion", "transform", "forward"},
	},
	{
		id            = "pivot",
		term          = "Pivot",
		stands_for    = "Origin Point Around Which an Object Moves/Rotates",
		aliases       = "pivot origin center rotate anchor door hinge",
		domain        = .Geometry_CSG_SDF,
		plain_english = "The `(0, 0, 0)` reference point of an object — rotating the object spins it around its pivot.",
		analogy       = "A door's hinges are its pivot: put the pivot in the middle and it spins like a revolving door; put it on the edge and it swings like a normal door.",
		in_haati      = "Right-click any `CSGVolume` in Scene 3D to `Center Pivot to Geometry` or `Drop Bottom to Y=0`.",
		related_ids   = {"transform", "csg"},
	},
	{
		id            = "aabb",
		term          = "AABB",
		stands_for    = "Axis-Aligned Bounding Box",
		aliases       = "aabb bounds box min max broadphase",
		domain        = .Geometry_CSG_SDF,
		plain_english = "The tightest un-rotated rectangular box around an object, used by physics and rendering to quickly test if two things might touch.",
		analogy       = "The rectangular cardboard shipping box that an oddly shaped toy fits inside.",
		in_haati      = "Used across physics broadphase, frustum culling, `CSG_Chunk` bounds, and `mesh_local_bounds`.",
		related_ids   = {"collider", "mesh"},
	},
	{
		id            = "lod",
		term          = "LOD",
		stands_for    = "Level of Detail",
		aliases       = "lod level of detail performance distance",
		domain        = .Geometry_CSG_SDF,
		plain_english = "Using simpler geometry, fewer rays, or coarser grids for distant objects so frame rates stay fast.",
		analogy       = "Drawing a distant tree with a quick brushstroke instead of painting every individual leaf.",
		in_haati      = "Haati uses near/far cascades in `world_sdf`, `sdfgi`, and `Radiance_Cascades` so close details stay sharp at low cost.",
		related_ids   = {"brickmap", "sdf"},
	},

	// --- Physics & Movement ---
	{
		id            = "collider",
		term          = "Collider",
		stands_for    = "Invisible Solid Shape for Physics Hits",
		aliases       = "collider boxcollider spherecollider capsulecollider meshcollider solid floor wall",
		domain        = .Physics_Movement,
		plain_english = "The invisible collision boundary (`Box`, `Sphere`, `Capsule`, `Cylinder`, `Mesh`) that blocks players, balls, and raycasts.",
		analogy       = "An invisible glass bumper surrounding a 3D art statue so players cannot walk through it.",
		in_haati      = "Static floors/walls only need a `BoxCollider` (or `CSGVolume`). Do NOT add an extra solid collider to an entity that already has `CharacterController3D`.",
		related_ids   = {"rigidbody", "trigger", "character_controller"},
	},
	{
		id            = "rigidbody",
		term          = "Rigidbody",
		stands_for    = "Simulated Physics Mass (Gravity, Bounces, Impulses)",
		aliases       = "rigidbody dynamic mass gravity velocity impulse physics crate ball",
		domain        = .Physics_Movement,
		plain_english = "Makes an object fall under gravity, tumble, bounce, and react when bumped or pushed by forces.",
		analogy       = "Turning a cardboard prop into a real wooden crate that topples over when hit.",
		in_haati      = "Attach `Rigidbody` + a collider (`BoxCollider`, etc.) for crates/projectiles; use `CharacterController3D` (not `Rigidbody`) for responsive FPS/TPS player movement.",
		related_ids   = {"collider", "kinematic", "character_controller"},
	},
	{
		id            = "kinematic",
		term          = "Kinematic",
		stands_for    = "Code-Driven Solid Body (Not Pushed by Gravity/Impacts)",
		aliases       = "kinematic moving platform elevator door physics",
		domain        = .Physics_Movement,
		plain_english = "A solid physics body moved deliberately by your script (like an elevator or swinging door) that pushes other objects without getting knocked away itself.",
		analogy       = "A subway train on rails — pedestrians bounce off it, not the other way around.",
		in_haati      = "Toggle `is_kinematic = true` on `Rigidbody` for animated doors/elevators; `CharacterController3D` also sweeps cinematically against walls.",
		related_ids   = {"rigidbody", "character_controller"},
	},
	{
		id            = "trigger",
		term          = "Trigger Volume",
		stands_for    = "Non-Solid Overlap Detector (`is_trigger`)",
		aliases       = "trigger sensor overlap zone checkpoint pickup event_on_trigger",
		domain        = .Physics_Movement,
		plain_english = "An invisible zone that objects pass right through while firing an `Event: On Trigger` signal when someone steps inside.",
		analogy       = "An automatic grocery-store door sensor — it notices you walked in without blocking your path.",
		in_haati      = "Check `is_trigger = true` on any collider and listen with `Event: On Trigger` in a Blueprint or `sensor_begin_events()` in Odin.",
		related_ids   = {"collider", "raycast"},
	},
	{
		id            = "raycast",
		term          = "Raycast",
		stands_for    = "Invisible Laser Probe Returning First Hit",
		aliases       = "raycast ray line of sight hitscan laser pick interact",
		domain        = .Physics_Movement,
		plain_english = "Shoots an imaginary straight laser from point A in direction D and reports the first solid surface hit, its distance, and surface normal.",
		analogy       = "Pointing a laser pointer at a wall and reading the distance and angle where the dot lands.",
		in_haati      = "Available via `[Physics] Raycast` Blueprint node, `hot.physics_raycast`, and `physics3d.raycast_masked`.",
		related_ids   = {"collider", "sdf"},
	},
	{
		id            = "capsule_sweep",
		term          = "Capsule Sweep",
		stands_for    = "Sliding a Pill Shape Along Movement Path",
		aliases       = "capsule sweep cast slide stairs slope bevel player",
		domain        = .Physics_Movement,
		plain_english = "Instead of moving a point, slides a smooth pill shape forward, stepping up small stairs and gliding cleanly along walls.",
		analogy       = "Sliding a smooth bar of soap along a tiled corner — rounded ends stop it from snagging on floor seams.",
		in_haati      = "`CharacterController3D` uses `sdf_capsule_cast` against the SDF physics world for stair-stepping, slope limits, and floor snapping.",
		related_ids   = {"character_controller", "sdf"},
	},
	{
		id            = "character_controller",
		term          = "CharacterController3D",
		stands_for    = "Swept Capsule Motor (NO Prebuilt Controls)",
		aliases       = "charactercontroller3d character controller player motor movement jump ground",
		domain        = .Physics_Movement,
		plain_english = "A physical capsule motor that handles gravity, floor detection, slopes, stairs, and wall sliding — while YOU decide all input, speed, jumping, and camera rules.",
		analogy       = "A car chassis with tires and suspension, waiting for you to wire your own steering wheel and gas pedal.",
		in_haati      = "Feed velocity via `[Character] Move`, trigger jumps via `[Character] Jump`, and read `Is Grounded` via `[Character] Get State` (or `physics3d.character_move/try_jump` in Odin).",
		related_ids   = {"capsule_sweep", "fixed_update", "collider"},
	},
	{
		id            = "gravity",
		term          = "Gravity",
		stands_for    = "Downward Acceleration (`m/s^2`)",
		aliases       = "gravity fall jump arc gravityfield",
		domain        = .Physics_Movement,
		plain_english = "Constant downward pull pulling airborne rigidbodies and characters back toward the ground (Earth is `~9.81 m/s^2`; snappy games often use `18–25`).",
		analogy       = "The invisible downward magnet keeping players grounded and shaping jump arcs.",
		in_haati      = "`CharacterController3D.gravity` defaults to `20.0 m/s^2` for responsive jumps; `GravityField` volumes can override local gravity.",
		related_ids   = {"character_controller", "rigidbody"},
	},
	{
		id            = "spring_arm",
		term          = "SpringArm3D",
		stands_for    = "Wall-Aware Third-Person Camera Boom",
		aliases       = "springarm spring arm third person camera clip boom",
		domain        = .Physics_Movement,
		plain_english = "Holds a third-person camera behind a character and automatically pulls it closer whenever a wall comes between them.",
		analogy       = "A telescoping selfie stick that retracts whenever it touches a wall behind you.",
		in_haati      = "Attach `SpringArm3D` to a camera boom entity and parent your `Camera` underneath it.",
		related_ids   = {"camera", "raycast"},
	},

	// --- Rendering & Shaders ---
	{
		id            = "gi",
		term          = "GI (Global Illumination)",
		stands_for    = "Indirect Bounced Light Between Surfaces",
		aliases       = "gi global illumination bounce light lumen sdfgi",
		domain        = .Rendering_Shaders,
		plain_english = "Light bouncing off sunlit floors and walls onto shadowed corners so shadows have natural color and warmth instead of flat black.",
		analogy       = "Sunshine hitting a red brick floor and casting a soft warm glow onto a nearby shaded white wall.",
		in_haati      = "Configurable in Settings -> Graphics (`Off`, `Screen_Probe_Lumen`, `Cascaded_SDFGI`, `Radiance_Cascades`).",
		related_ids   = {"radiance_cascades", "brickmap", "ao"},
	},
	{
		id            = "radiance_cascades",
		term          = "Radiance Cascades",
		stands_for    = "Multi-Scale Screen + World Ray-Merged GI",
		aliases       = "radiance cascades rc gi cascade near far",
		domain        = .Rendering_Shaders,
		plain_english = "A modern GI technique that traces dense rays nearby and coarser rays far away, merging them smoothly without heavy temporal smearing.",
		analogy       = "Checking sharp details right in front of you with fine probes while summarizing distant room light with wide probes.",
		in_haati      = "`GI_Solver_Mode.Radiance_Cascades` (Mode 3) traces upper-hemisphere rays against Screen Space + the 3D Brickmap.",
		related_ids   = {"gi", "brickmap"},
	},
	{
		id            = "pbr",
		term          = "PBR",
		stands_for    = "Physically Based Rendering",
		aliases       = "pbr albedo roughness metallic material lighting",
		domain        = .Rendering_Shaders,
		plain_english = "Describing materials by real physical traits (`Albedo` base color, `Roughness` matte-vs-mirror, `Metallic` dielectric-vs-metal) so they look right in any light.",
		analogy       = "Setting 'rough concrete' vs 'brushed steel' once instead of painting fake highlights onto textures.",
		in_haati      = "Used across all standard Materials, CSG face materials, and Material Shader Graphs.",
		related_ids   = {"shader", "hdr", "gi"},
	},
	{
		id            = "ao",
		term          = "AO (GTAO / DFAO)",
		stands_for    = "Ambient Occlusion (Crevice Contact Darkening)",
		aliases       = "ao gtao dfao ambient occlusion crevice contact shadow",
		domain        = .Rendering_Shaders,
		plain_english = "Subtle darkening in tight corners, cracks, and under furniture where ambient room light has a hard time reaching.",
		analogy       = "Look where two sofa cushions meet — the deep seam is naturally darker even in a bright room.",
		in_haati      = "Haati combines screen-space `GTAO` with 3D `World SDF` `DFAO` in the Post-FX pipeline.",
		related_ids   = {"gi", "sdf"},
	},
	{
		id            = "ubo",
		term          = "UBO",
		stands_for    = "Uniform Buffer Object",
		aliases       = "ubo uniform buffer gpu shader constant struct",
		domain        = .Rendering_Shaders,
		plain_english = "A small packet of settings (camera matrices, fog color, exposure) uploaded from CPU code to GPU shaders once per frame or pass.",
		analogy       = "A printed job sheet handed to every factory worker before they process thousands of pixels.",
		in_haati      = "CPU structs in `haati/engine/gfx/` match GLSL `layout(uniform)` structs byte-for-byte.",
		related_ids   = {"shader"},
	},
	{
		id            = "shader",
		term          = "Shader (.glsl -> .spv)",
		stands_for    = "Small Program Running in Parallel on the GPU",
		aliases       = "shader glsl spirv spv compute vertex fragment gpu",
		domain        = .Rendering_Shaders,
		plain_english = "A program running simultaneously across thousands of GPU cores to shade pixels (`frag`), place vertices (`vert`), or trace lighting/physics (`comp`).",
		analogy       = "Thousands of tiny painters coloring every pixel on screen at once.",
		in_haati      = "Engine shaders compile via `haati shaders` (`glslc` -> SPIR-V / MSL) and custom material shaders work in Material Shader Graph.",
		related_ids   = {"ubo", "pbr", "hdr"},
	},
	{
		id            = "hdr",
		term          = "HDR & Tonemapping",
		stands_for    = "High Dynamic Range -> Screen Colors",
		aliases       = "hdr bloom tonemap aces exposure linear srgb",
		domain        = .Rendering_Shaders,
		plain_english = "Doing lighting math with real bright values above `1.0` (e.g. a `10.0` sun or `5.0` neon lamp), then gently compressing them to `0..1` for monitors.",
		analogy       = "Camera exposure balancing bright sunlight and indoor shade instead of clipping to flat white.",
		in_haati      = "Controlled per `Camera` (`exposure`, `bloom_enabled`, `tonemap_mode`) in `composite_tonemap.frag.glsl`.",
		related_ids   = {"pbr", "camera"},
	},

	// --- Engine, UI & Apps ---
	{
		id            = "ecs",
		term          = "ECS",
		stands_for    = "Entity-Component Architecture",
		aliases       = "ecs entity component system data oriented pool",
		domain        = .Engine_And_Apps,
		plain_english = "Building objects by snapping modular capabilities (`Transform` + `Camera` + `CharacterController3D`) onto a lightweight ID instead of rigid inheritance trees.",
		analogy       = "Attaching LEGO accessories to a blank figurine: give it wheels, a light, or a script as needed.",
		in_haati      = "Haati stores each component type in a fast contiguous `Pool(T)` (`@component`) so systems loop cleanly over data.",
		related_ids   = {"entity", "component", "scene"},
	},
	{
		id            = "entity",
		term          = "Entity",
		stands_for    = "A Thing in Your Scene (Transform Node)",
		aliases       = "entity gameobject node transform object actor",
		domain        = .Engine_And_Apps,
		plain_english = "Any named thing in the Hierarchy tree (`Player`, `Floor`, `Door`, `MainMenuButton`) that holds a position and components.",
		analogy       = "An empty labeled box on a shelf that becomes a Camera, Player, or Menu Panel once you put components inside it.",
		in_haati      = "Represented by `Transform_Handle` inside a `Scene` and `Hot_Entity` inside gameplay scripts.",
		related_ids   = {"ecs", "component", "transform", "handle"},
	},
	{
		id            = "component",
		term          = "Component",
		stands_for    = "Modular Trait Attached to an Entity",
		aliases       = "component @(component) inspector meshrenderer camera button script",
		domain        = .Engine_And_Apps,
		plain_english = "One specific ability attached to an entity — such as drawing a 3D mesh, casting light, running physics, showing a UI button, or running a Blueprint.",
		analogy       = "Apps installed on a phone: Camera app, Flashlight, Notes — add only what that entity needs.",
		in_haati      = "Add components in the Inspector (`+ Add Component`) or declare custom Odin components with `@(component={...})`.",
		related_ids   = {"ecs", "entity", "struct"},
	},
	{
		id            = "scene",
		term          = "Scene (.scene / HTSCN001)",
		stands_for    = "Saved Level, World, or App Screen",
		aliases       = "scene level world htscn001 file save open main.scene",
		domain        = .Engine_And_Apps,
		plain_english = "A saved file containing a tree of entities, their components, lighting, and UI — either a game level or a program's main window.",
		analogy       = "A theater stage setup (or an app screen layout) saved so it loads back identically.",
		in_haati      = "Stored under `<project>/assets/scenes/` (supports fast tagged binary `HTSCN001` or readable JSON).",
		related_ids   = {"entity", "prefab", "guid"},
	},
	{
		id            = "camera",
		term          = "Camera",
		stands_for    = "Eye Rendering the 3D/2D World to Screen",
		aliases       = "camera fov projection perspective orthographic near far clip",
		domain        = .Engine_And_Apps,
		plain_english = "The viewpoint component that renders the scene to the Game view and standalone window (`Perspective` for 3D games, `Orthographic` for 2D/UI apps).",
		analogy       = "The movie camera filming the stage — you can parent it to a Player's head or place it in front of a UI Canvas.",
		in_haati      = "At least one enabled `Camera` entity in your scene is needed so Play Mode displays a view.",
		related_ids   = {"forward", "transform", "hdr"},
	},
	{
		id            = "prefab",
		term          = "Prefab (Nested Scene)",
		stands_for    = "Reusable Saved Entity Blueprint Template",
		aliases       = "prefab reusable template override instance nested scene",
		domain        = .Engine_And_Apps,
		plain_english = "A reusable saved entity subtree (for instance an Enemy, Door, or UI Dialog Card) you can stamp 50 times while still tweaking per-copy overrides.",
		analogy       = "A rubber stamp or cookie recipe: change the master recipe once and every instance gets the update.",
		in_haati      = "Spawned in Scenes or dynamically at runtime using `[Entity] Spawn Prefab` (`scene_instantiate_guid_nested`).",
		related_ids   = {"scene", "guid"},
	},
	{
		id            = "bodin",
		term          = ".bodin Blueprint",
		stands_for    = "Blueprint Odin (Visual Graph + Real Odin Code)",
		aliases       = "bodin blueprint visual script graph node wire pin vm",
		domain        = .Engine_And_Apps,
		plain_english = "Haati's visual scripting file: drag-and-drop event/logic nodes connected by wires, stored cleanly alongside real Odin code.",
		analogy       = "Wiring LEGO Mindstorms / Unreal Blueprint blocks together that can run instantly AND compile to native machine code.",
		in_haati      = "Attach `VisualScriptRunner` to any entity and point `graph_path` to your `.bodin` file.",
		related_ids   = {"blackboard", "vm", "delegate", "hot_reload"},
	},
	{
		id            = "blackboard",
		term          = "Blackboard",
		stands_for    = "Per-Entity Live Variable Storage for Scripts",
		aliases       = "blackboard variables state per entity instance override",
		domain        = .Engine_And_Apps,
		plain_english = "Each entity's private notebook holding its Blueprint variables (like `move_speed`, `yaw`, `score`) so two enemies never overwrite each other.",
		analogy       = "Each student having their own scratchpad with the same labeled blanks (`Score`, `HP`) filled with their own numbers.",
		in_haati      = "Managed by `VG_Runtime_Blackboard`; variables marked with the Eye icon can be customized per entity in Inspector.",
		related_ids   = {"bodin", "vm"},
	},
	{
		id            = "vm",
		term          = "Bytecode VM",
		stands_for    = "Sub-Millisecond In-Editor Graph Runner",
		aliases       = "vm virtual machine register bytecode instant run",
		domain        = .Engine_And_Apps,
		plain_english = "A lightweight built-in runner that compiles visual node graphs in `< 1 ms` right inside the editor without needing an external C compiler first.",
		analogy       = "Playing sheet music directly off a fast piano roll before cutting a vinyl record (`F7`).",
		in_haati      = "`visual_script_vm.odin` runs `.bodin` graphs immediately on Play while `F7` builds native `.dll` machine code.",
		related_ids   = {"bodin", "blackboard", "hot_reload"},
	},
	{
		id            = "navmesh",
		term          = "NavMesh",
		stands_for    = "Navigation Mesh (Walkable Floor Map for AI)",
		aliases       = "navmesh navigation ai pathfinding astar agent",
		domain        = .Engine_And_Apps,
		plain_english = "An invisible map of walkable floors and ramps generated from level geometry so NPCs can steer around walls automatically.",
		analogy       = "Highlighted hiking trails showing an AI agent everywhere it can safely walk without bumping into cliffs.",
		in_haati      = "Haati's tiled async NavMesh (`navigation_tiled.odin`) updates dynamically when CSG walls are blown apart!",
		related_ids   = {"csg", "ecs"},
	},
	{
		id            = "vfs",
		term          = "VFS & .pak",
		stands_for    = "Virtual File System & Packed Asset Archive",
		aliases       = "vfs pak mhpak001 package export ship distribution",
		domain        = .Engine_And_Apps,
		plain_english = "A unified file reader that reads loose files during editing and seamlessly switches to one single packed `.pak` archive when you export your app.",
		analogy       = "Working from loose folders on your desk while drafting, then zipping everything cleanly into one suitcase when shipping.",
		in_haati      = "`haati package` packs referenced assets into `MHPAK001` `.pak` alongside a standalone `.exe`.",
		related_ids   = {"savegame", "scene"},
	},
	{
		id            = "shm",
		term          = "SHM (Shared Memory)",
		stands_for    = "OS Shared RAM Channel (Used by Overwatch)",
		aliases       = "shm shared memory overwatch ipc flight recorder seqlock",
		domain        = .Engine_And_Apps,
		plain_english = "A piece of RAM shared directly between two separate programs so a monitor process can record telemetry even if the main app freezes.",
		analogy       = "A transparent glass window into a kitchen counter where an observer writes down every order on a separate clipboard.",
		in_haati      = "Powers `Haati_Overwatch.exe` (`overwatch_ipc`) to capture spike/crash timelines with 0 ns overhead when stopped.",
		related_ids   = {"arena", "hot_reload"},
	},
	{
		id            = "ui_canvas",
		term          = "UICanvas & MHGUI",
		stands_for    = "2D Interface Tree (Panels, Buttons, Text, Layouts)",
		aliases       = "ui canvas recttransform mhgui button image layoutgroup text app program",
		domain        = .Engine_And_Apps,
		plain_english = "Haati's resolution-aware 2D UI system (`Canvas` + `RectTransform` + `Image` + `Button` + `Text` + `LayoutGroup`) for both game HUDs and full non-game desktop/tool apps.",
		analogy       = "Interactive webpage boxes anchored to corners or stacked automatically into rows and columns.",
		in_haati      = "Buttons automatically track hover/press states and fire `button_clicked(btn)` / click callbacks; `LayoutGroup` arranges lists without manual pixel math.",
		related_ids   = {"entity", "component", "savegame"},
	},
	{
		id            = "savegame",
		term          = "Save_Archive (HSVG0001)",
		stands_for    = "Checksummed Binary Save & Settings File",
		aliases       = "savegame save archive binary atomic hsvg0001 data persistence app",
		domain        = .Engine_And_Apps,
		plain_english = "A crash-safe binary key/value save container with automatic checksums and atomic file replacement so sudden power loss never corrupts user data.",
		analogy       = "Writing the new save file to a fresh sheet before swapping it cleanly onto the shelf.",
		in_haati      = "`engine.savegame_*` stores ints, floats, strings, vec3s, and raw bytes for either game saves or non-game app data.",
		related_ids   = {"vfs", "ui_canvas"},
	},
	{
		id            = "mcp",
		term          = "MCP Bridge",
		stands_for    = "Model Context Protocol Local Automation Bridge",
		aliases       = "mcp agent automation bridge port 6600",
		domain        = .Engine_And_Apps,
		plain_english = "An optional local JSON bridge (`127.0.0.1:6600`) allowing external tools or AI assistants to inspect scene state safely.",
		analogy       = "A local remote-control port you can turn on when pairing an assistant tool with the running editor.",
		in_haati      = "Managed by `editor/mcp_bridge.odin`.",
		related_ids   = {"entity", "scene"},
	},
	{
		id            = "input",
		term          = "Input Manager & Actions",
		stands_for    = "Named Action / 2D Vector Input Mapping System",
		aliases       = "input manager action axis vector deadzone keybind wasd mouse look",
		domain        = .Engine_And_Apps,
		plain_english = "Translates physical keys, mouse motion, and gamepad sticks into named Actions (like `Jump`) or 2D Vectors (like `Move` and `Look`) with configurable sensitivity and deadzones.",
		analogy       = "Labeling switches 'Lights' and 'Throttle' so your game code never cares whether the player pressed W, Spacebar, or pushed an analog thumbstick.",
		in_haati      = "Edited in `Window -> Input Manager`. Mouse deltas with `is_look = true` are scaled by `0.002` radians per count before firing delegates in `.bodin` or Odin.",
		related_ids   = {"delegate", "bodin", "character_controller"},
	},
	{
		id            = "pawn",
		term          = "Pawn (Body vs Camera)",
		stands_for    = "Separately Controllable Body Entity & View Entity",
		aliases       = "pawn possess controller body pawn camera pawn spectate vehicle turret",
		domain        = .Physics_Movement,
		plain_english = "A physical body entity you move (`BodyPawn` with `CharacterController3D`) kept independent from the eye entity (`CameraPawn` with `Camera`) so you can switch bodies, possess vehicles, or go third-person/spectator at will.",
		analogy       = "A radio-controlled car and the drone camera filming it: separating them lets the drone follow the car, zoom out for RTS, or follow a different car without rebuilding the car.",
		in_haati      = "Create `BodyPawn` and `CameraPawn` as independent entities, or optionally parent a boom if you want rigid attachment. Both can run their own `.bodin` or Odin scripts.",
		related_ids   = {"character_controller", "camera", "entity"},
	},
}

// =============================================================================
// Rich Text Parser (`{term:id|Display Text}` -> Interactive Hover Segments)
// =============================================================================

Rich_Segment :: struct {
	text:    string,
	term_id: string, // Non-empty when clickable/hoverable glossary term
}

guide_find_term_by_id :: proc(id: string) -> (term: Glossary_Term, ok: bool) {
	if id == "" do return {}, false
	for t in GLOSSARY_TERMS {
		if t.id == id do return t, true
	}
	return {}, false
}

// Splits text containing `{term:id|Display}` or `{term:id}` tags into plain + interactive segments.
// Unclosed or malformed `{...` sequences degrade safely to literal text.
guide_tokenize_rich_text :: proc(input: string, allocator := context.temp_allocator) -> []Rich_Segment {
	out := make([dynamic]Rich_Segment, 0, 8, allocator)
	if input == "" do return out[:]

	prefix :: "{term:"
	i := 0
	n := len(input)
	for i < n {
		rel := strings.index(input[i:], prefix)
		if rel < 0 {
			append(&out, Rich_Segment{text = strings.clone(input[i:], allocator)})
			break
		}
		if rel > 0 {
			append(&out, Rich_Segment{text = strings.clone(input[i:i + rel], allocator)})
		}
		tag_start := i + rel
		body_start := tag_start + len(prefix)
		close_rel := strings.index_byte(input[body_start:], '}')
		if close_rel < 0 {
			// Unclosed tag -> emit remainder verbatim as plain text.
			append(&out, Rich_Segment{text = strings.clone(input[tag_start:], allocator)})
			break
		}
		body := input[body_start:body_start + close_rel]
		pipe := strings.index_byte(body, '|')
		term_id := strings.trim_space(body[:pipe] if pipe >= 0 else body)
		disp := body[pipe + 1:] if (pipe >= 0 && pipe + 1 < len(body)) else ""
		if disp == "" {
			if gt, ok := guide_find_term_by_id(term_id); ok {
				disp = gt.term
			} else {
				disp = term_id
			}
		}
		if term_id != "" {
			append(&out, Rich_Segment{
				text    = strings.clone(disp, allocator),
				term_id = strings.clone(term_id, allocator),
			})
		} else {
			append(&out, Rich_Segment{text = strings.clone(input[tag_start:body_start + close_rel + 1], allocator)})
		}
		i = body_start + close_rel + 1
	}
	return out[:]
}

// Strips `{term:id|Display}` markup into clean searchable plain text.
guide_strip_rich_markup :: proc(input: string, allocator := context.temp_allocator) -> string {
	segs := guide_tokenize_rich_text(input, context.temp_allocator)
	sb := strings.builder_make(allocator)
	for s in segs {
		strings.write_string(&sb, s.text)
	}
	return strings.to_string(sb)
}

// =============================================================================
// Nested Search Scopes ("Search Bar for a Search Bar")
// =============================================================================

Guide_Scope_ID :: enum u8 {
	Start_Zero     = 0,
	Character_DIY  = 1,
	Worlds_CSG_SDF = 2,
	Physics        = 3,
	Input          = 4,
	Scripting      = 5,
	Any_Program    = 6,
	Glossary       = 7,
	Live_Audit     = 8,
}

Guide_Scope :: struct {
	id:         Guide_Scope_ID,
	title:      string,
	short_desc: string,
	keywords:   string,
	inner_hint: string,
	subtags:    []string,
}

GUIDE_SCOPES := [Guide_Scope_ID]Guide_Scope{
	.Start_Zero = {
		id         = .Start_Zero,
		title      = "Start From Zero",
		short_desc = "First 5 minutes: Entities, Components, Scenes & Play",
		keywords   = "beginner start zero coding entity component transform scene play viewports basics",
		inner_hint = "Search beginner basics (e.g. entity, component, scene, camera)...",
		subtags    = {"Concepts", "First Scene"},
	},
	.Character_DIY = {
		id         = .Character_DIY,
		title      = "DIY Character Controller",
		short_desc = "Build your own player controller step by step (NO prebuilt one!)",
		keywords   = "character controller player wasd move jump camera mouse look mouselook yaw pitch fps third person diy",
		inner_hint = "Search controller steps (e.g. ground, camera, move, jump, mouse look)...",
		subtags    = {"Setup", "Movement", "Jump", "Look"},
	},
	.Worlds_CSG_SDF = {
		id         = .Worlds_CSG_SDF,
		title      = "Worlds, CSG & SDF",
		short_desc = "CAD rooms, Subtract doorways, Voxels, SDF/FSD & Brickmaps",
		keywords   = "cad csg boolean union subtract intersect sdf fsd voxel brickmap destruction room level",
		inner_hint = "Search world building (e.g. boolean, subtract, sdf, fsd, voxel, brickmap)...",
		subtags    = {"CAD & Booleans", "SDF & Voxels"},
	},
	.Physics = {
		id         = .Physics,
		title      = "Physics & Collisions",
		short_desc = "Colliders, Rigidbodies, Triggers, Raycasts & Spring Arms",
		keywords   = "physics collider box sphere capsule rigidbody kinematic trigger overlap raycast spring arm gravity",
		inner_hint = "Search physics topics (e.g. collider, trigger, raycast, gravity, rigidbody)...",
		subtags    = {"Bodies", "Queries"},
	},
	.Input = {
		id         = .Input,
		title      = "Input & Controls",
		short_desc = "Keybindings, Move/Look vectors, ESC mouse unlock & Gamepad",
		keywords   = "input manager keyboard mouse gamepad move look priority consume escape capture rebind",
		inner_hint = "Search input topics (e.g. action, vector, escape, gamepad, priority)...",
		subtags    = {"Bindings", "Mouse & Focus"},
	},
	.Scripting = {
		id         = .Scripting,
		title      = "Blueprints (.bodin) & Coding",
		short_desc = "Visual wiring, Delegates, Memory (Heap/Stack) & F7 Hot-Reload",
		keywords   = "bodin blueprint visual script delegate variable ptr ref odin hot_proc f7 vm loop array struct",
		inner_hint = "Search scripting topics (e.g. bodin, delegate, variable, f7, vm, odin)...",
		subtags    = {"Visual Graphs", "Memory & Hot Reload"},
	},
	.Any_Program = {
		id         = .Any_Program,
		title      = "Build Any App / Program",
		short_desc = "Non-game UI apps: MHGUI Canvas, Buttons, Saves & Packaging",
		keywords   = "app program non-game software tool gui ui canvas recttransform mhgui button layout text save archive package exe pak",
		inner_hint = "Search app-building topics (e.g. ui, button, layout, save, export, exe)...",
		subtags    = {"2D UI", "Data & Export"},
	},
	.Glossary = {
		id         = .Glossary,
		title      = "Terms & Acronyms (A-Z)",
		short_desc = "Instant plain-English dictionary: Heap, CSG, SDF/FSD, ECS, VFS...",
		keywords   = "glossary dictionary acronym term meaning heap stack csg sdf fsd ecs abi vbo ubo gi pbr ao vfs shm",
		inner_hint = "Search any term or acronym (e.g. heap, csg, sdf, fsd, abi, delegate)...",
		subtags    = {"Memory & Code", "Geometry, CSG & SDF", "Physics & Movement", "Lighting & Shaders", "Engine, UI & Apps"},
	},
	.Live_Audit = {
		id         = .Live_Audit,
		title      = "Live Scene & System Audit",
		short_desc = "Check your active scene right now for common setup gotchas",
		keywords   = "audit verify check inspect scene camera ground player collider script ui readiness bug",
		inner_hint = "Filter live checks (e.g. camera, collider, player, ui, warning)...",
		subtags    = {"All Checks", "Warnings Only"},
	},
}

// =============================================================================
// Guided Interactive Lessons
// =============================================================================

Guide_Step :: struct {
	title:        string,
	detail:       string,
	action_hint:  string,
}

Guide_Action_Kind :: enum u8 {
	None = 0,
	Open_Blueprint_Studio  = 1,
	Open_Odin_Studio       = 2,
	Open_Input_Manager     = 3,
	Open_CAD_CSG           = 4,
	Open_Inspector         = 5,
	Spawn_Bare_Floor       = 6,
	Spawn_Bare_Body_Pawn   = 7,
	Open_Scene_Settings    = 8,
	Spawn_Bare_Camera_Pawn = 9,
}

Guide_Lesson :: struct {
	scope:      Guide_Scope_ID,
	subtag:     string,
	title:      string,
	keywords:   string,
	difficulty: string,
	overview:   string,
	steps:      []Guide_Step,
	code_title: string,
	code:       string,
	tip:        string,
	actions:    []Guide_Action_Kind,
}

GUIDE_LESSONS := [?]Guide_Lesson{
	// --- 1. Start From Zero ---
	{
		scope      = .Start_Zero,
		subtag     = "Concepts",
		title      = "How Haati Works (Zero-Code Mental Model)",
		keywords   = "ecs entity component transform scene asset mental model how it works",
		difficulty = "Start Here",
		overview   = "Every game OR desktop program in Haati is built from just four simple LEGO pieces: a {term:scene|Scene} holds {term:entity|Entities}, each {term:entity|Entity} has a {term:transform|Transform} (where it sits), and you snap {term:component|Components} onto it to give it looks, physics, UI, or logic.",
		steps      = {
			{
				title       = "1. Entities are empty containers",
				detail      = "An {term:entity|Entity} starts as just a name and a {term:transform|Transform}. It is NOT a player, floor, or button until you attach {term:component|Components} to it.",
				action_hint = "Look at the Hierarchy panel on the left: every row is an Entity.",
			},
			{
				title       = "2. Components give powers",
				detail      = "Need 3D visibility? Add MeshFilter + MeshRenderer. Need a floor that blocks feet? Add a {term:collider|BoxCollider}. Need custom behavior? Add VisualScriptRunner ({term:bodin|.bodin}).",
				action_hint = "Click any entity, then inspect its components in the Inspector.",
			},
			{
				title       = "3. Play Mode runs your scene safely",
				detail      = "When you press Play in the top toolbar, Haati simulates your scene and automatically restores your saved edit-time layout when you stop.",
				action_hint = "Always make sure one active {term:camera|Camera} exists so Game view knows what to show!",
			},
		},
		tip     = "Hover ANY underlined blue term anywhere in this guide to read its plain-English meaning without losing your spot.",
		actions = {.Open_Inspector, .Open_Blueprint_Studio},
	},
	{
		scope      = .Start_Zero,
		subtag     = "First Scene",
		title      = "Creating Your First Empty Playground",
		keywords   = "first scene floor camera light quick start play empty world",
		difficulty = "Start Here",
		overview   = "To test anything in 3D, a clean empty {term:scene|Scene} only needs three things: a solid floor, a {term:camera|Camera} looking at it, and a light (or sky light).",
		steps      = {
			{
				title       = "Place a solid Floor",
				detail      = "A flat 20×1×20 cube with a {term:collider|BoxCollider} gives objects and characters a surface to stand on. Or carve a whole bunker with {term:csg|CSGVolume}!",
				action_hint = "Use 'Spawn Bare Floor' below if your current scene has no floor yet.",
			},
			{
				title       = "Verify your Camera points along -Z",
				detail      = "Remember Haati's {term:forward|Forward Axis (-Z)}: an unrotated {term:camera|Camera} faces straight toward `-Z`. Place it a bit behind (`+Z`) or parent it inside your own Player.",
				action_hint = "Check the Live Scene Audit tab anytime to verify floor and camera presence.",
			},
		},
		tip     = "Not building a 3D game? You can switch the Camera to Orthographic and put {term:ui_canvas|UICanvas + Buttons} in front of it for a pure 2D program.",
		actions = {.Spawn_Bare_Floor, .Open_CAD_CSG},
	},
	{
		scope      = .Start_Zero,
		subtag     = "Concepts",
		title      = "Scenes = Spawnable Objects (Projectiles, Guns, Map Pieces) + core:mem Arena",
		keywords   = "scene prefab spawn projectile bullet gun weapon map piece instantiate core:mem arena dynamic_arena memory",
		difficulty = "Essential",
		overview   = "In Haati, **everything you spawn is a `{term:scene|.scene}`**: projectiles, guns, pickup crates, enemies, doors, AND modular map rooms! Save any object or chunk as a `.scene` asset, spawn copies on demand, and manage wave/room memory cleanly with `{term:arena|core:mem Arena}`.",
		steps      = {
			{
				title       = "1. Anything can be saved & spawned as a .scene",
				detail      = "Build a Bullet, Weapon, or Corridor Section in its own `.scene` file (even nesting a Barrel `.scene` inside a Turret `.scene`). At runtime, call `[Entity] Spawn Prefab` in `.bodin`, `hot.spawn_prefab(...)` in scripts, or `engine.scene_instantiate_guid(guid, root_tH)` in engine plugins (`scene_instantiate_guid` caches the unpacked bytes automatically!).",
				action_hint = "Use `engine.scene_instantiate_guid_nested` in editor tools when you want live `{term:prefab|NestedScene}` overrides preserved.",
			},
			{
				title       = "2. Scene-scoped memory with core:mem.Arena / Dynamic_Arena",
				detail      = "When spawning waves of objects or loading temporary level data in Odin, initialize a `{term:arena|mem.Arena}` (fixed scratch buffer) or `mem.Dynamic_Arena` (growable blocks) for that level/system. Every temp slice or spawn list uses the arena allocator, and ONE `mem.dynamic_arena_destroy(&arena)` frees everything instantaneously on unload!",
				action_hint = "For 1-frame scratch (strings, spawn batches, raycast hits), `context.temp_allocator` IS already an engine-managed Arena!",
			},
		},
		code_title = "Spawning .scene Objects & Managing Scene Memory with core:mem Arenas",
		code       = `package game_scripts
import "core:mem"
import "haati:engine"
import hot "haati:engine/hot_api"

// A) Hot Script: Spawn any .scene (bullet, gun, corridor chunk, prop) in 1 line:
fire_projectile :: proc(muzzle_pos: [3]f32, muzzle_rot: [4]f32) {
	bullet := hot.spawn_prefab("assets/prefabs/bullet.scene", muzzle_pos, muzzle_rot)
	_ = bullet
}

// B) Wave / Level Arena: Group many dynamic allocations and free them all at once:
Wave_Scratch :: struct {
	arena: mem.Dynamic_Arena,
}

build_wave_spawn_plan :: proc(ws: ^Wave_Scratch, count: int) -> [][3]f32 {
	a := mem.dynamic_arena_allocator(&ws.arena)
	pts := make([][3]f32, count, a)
	// ... fill spawn points ...
	// Later on wave end: mem.dynamic_arena_free_all(&ws.arena) (or destroy on unload!)
	return pts
}`,
		tip     = "Rule of thumb: entities live in Haati's `Scene` pools (`destroy_entity` recycles them), while custom level/procedural arrays live cleanly inside `core:mem` Arenas.",
		actions = {.Open_Blueprint_Studio, .Open_Odin_Studio},
	},

	// --- 2. DIY Character Controller (ZERO prebuilt controller!) ---
	{
		scope      = .Character_DIY,
		subtag     = "Setup",
		title      = "0. Build Your Own Controller (Separate Body Pawn & Camera Pawn)",
		keywords   = "diy philosophy pawn separate camera pawn body pawn possessed charactercontroller3d unreal zero code",
		difficulty = "Overview",
		overview   = "Unlike Unreal (which bundles Mesh, Capsule, Movement, AND Camera into one rigid `ACharacter`), Haati encourages keeping your **{term:pawn|Body Pawn}** (`CharacterController3D`) and **{term:pawn|Camera Pawn}** (`Camera`) as **separate independent Entities** you possess and wire yourself — zero prebuilt controller forced on you!",
		steps      = {
			{
				title       = "Why Separate Camera Pawn + Body Pawn wins",
				detail      = "Because your Camera is its own independent Entity at Scene Root (not glued permanently inside one capsule's head), your Camera Pawn can smoothly switch from following a human `BodyPawn`, to possessing a vehicle or turret, pulling back into top-down RTS, or flying into free spectator mode.",
				action_hint = "If you ever want rigid 1-entity attachment, you CAN parent `CameraPawn` under `BodyPawn` — it is YOUR choice!",
			},
			{
				title       = "What CharacterController3D + YOU handle",
				detail      = "`CharacterController3D` handles `{term:capsule_sweep|swept capsule}` collision, slopes, stairs, and gravity inside `{term:fixed_update|Fixed Tick}`. YOU wire input bindings, facing, crouch/sprint, jumping, and which Body Pawn your Camera Pawn tracks.",
				action_hint = "Use the two separate bare buttons below (`Spawn Bare Body Pawn` + `Spawn Bare Camera Pawn`) and wire Lessons 1-5.",
			},
		},
		tip     = "Both buttons spawn ZERO scripts — leaving 100% of possession, movement, and camera follow in your hands!",
		actions = {.Spawn_Bare_Floor, .Spawn_Bare_Body_Pawn, .Spawn_Bare_Camera_Pawn},
	},
	{
		scope      = .Character_DIY,
		subtag     = "Setup",
		title      = "1. Floor + Bare Body Pawn (No Duplicate Collider Trap)",
		keywords   = "floor body pawn charactercontroller3d capsule collider ground trap setup",
		difficulty = "Step 1",
		overview   = "Give the world solid ground, then spawn an independent `{term:pawn|BodyPawn}` entity with `CharacterController3D`. Avoid one classic beginner trap: do NOT attach a second solid `CapsuleCollider` on `BodyPawn` — `CharacterController3D` already creates its own swept capsule!",
		steps      = {
			{
				title       = "Ensure solid world ground exists",
				detail      = "Create a `Floor` entity at `(0, -0.5, 0)` with size `(20, 1, 20)` and a {term:collider|BoxCollider} (or carve a room with `CSGVolume`).",
				action_hint = "Click 'Spawn Bare Floor' if your scene needs quick ground.",
			},
			{
				title       = "Create 'BodyPawn' with CharacterController3D (only)",
				detail      = "Place `BodyPawn` at `(0, 1.2, 0)` with `CharacterController3D` (`radius = 0.35`, `height = 1.8`, `gravity = 20.0`, `step_offset = 0.35`). Zero camera or duplicate solid collider attached!",
				action_hint = "Press Play once even before adding scripts: gravity should drop `BodyPawn` cleanly onto `Floor`.",
			},
			{
				title       = "Attach VisualScriptRunner for your Body Pawn logic",
				detail      = "Add `VisualScriptRunner` to `BodyPawn`, create `assets/scripts/body_pawn.bodin` in Blueprint Studio, and assign `graph_path`.",
				action_hint = "Next, create your independent `CameraPawn` in Step 2!",
			},
		},
		tip     = "Live Scene Audit checks for extra solid colliders on `CharacterController3D` entities automatically.",
		actions = {.Spawn_Bare_Floor, .Spawn_Bare_Body_Pawn, .Open_Blueprint_Studio},
	},
	{
		scope      = .Character_DIY,
		subtag     = "Setup",
		title      = "2. Independent Camera Pawn & Haati's `-Z` Forward Rule",
		keywords   = "camera pawn independent separate root follow transform eye -z forward axis look",
		difficulty = "Step 2",
		overview   = "Spawn `{term:pawn|CameraPawn}` as a **separate root `{term:entity|Entity}`** holding `{term:camera|Camera}` (NOT forced inside `BodyPawn`). Your `CameraPawn` script simply stores an `Eye` reference (`possessed_body: Entity`) and updates its position/look independently!",
		steps      = {
			{
				title       = "Place CameraPawn at Scene Root + pick target",
				detail      = "Create `CameraPawn` with a `Camera` component. In `CameraPawn`'s `.bodin` (or Odin component), add variable `possessed_body: Entity` (with Eye icon toggled on!) and drag `BodyPawn` into it in the Inspector.",
				action_hint = "To possess a different vehicle or drone mid-game, just reassign `possessed_body` at runtime!",
			},
			{
				title       = "Follow Body Pawn position + eye offset, rotate separately",
				detail      = "Keep `BodyPawn` Yaw (`Y`) level with the ground and put `CameraPawn` Pitch (`X`) + smooth boom/head offset `(0, 0.7, 0)` on `CameraPawn` itself. Both default to facing `{term:forward|-Z (0, 0, -1)}` with Right = `(+1, 0, 0)`.",
				action_hint = "Click 'Spawn Bare Camera Pawn' below if you haven't added one yet.",
			},
		},
		tip     = "Want a third-person chase camera? Offset `CameraPawn` behind `BodyPawn` along `-Get_Axes(CameraPawn).Forward * arm_length`!",
		actions = {.Spawn_Bare_Camera_Pawn, .Open_Inspector},
	},
	{
		scope      = .Character_DIY,
		subtag     = "Movement",
		title      = "3. Wire WASD Movement in .bodin (Zero Code)",
		keywords   = "wasd move input vector bind_input_vector on_move character_move velocity vec3_scale_add",
		difficulty = "Step 3",
		overview   = "In `{term:bodin|.bodin}` Blueprint Studio, you connect Input Manager's `Move` (`[2]f32` vector where `x = A/D` and `y = S/W`) to `[Character] Move` using only atomic visual nodes!",
		steps      = {
			{
				title       = "Add a variable & Custom Procedure",
				detail      = "In Left Panel (`My Blueprint`): add Float variable `move_speed = 6.0` (enable Eye icon so you can tweak speed live in Inspector!). Then add `[Proc] + Custom Procedure` named `On_Move`.",
				action_hint = "`On_Move` automatically exposes `Input Vec2` (`x = right/left`, `y = forward/back`).",
			},
			{
				title       = "Bind Move Vector once in Event_Init",
				detail      = "Add `Event: On Init` and `[Input] Bind Input Vector (Move / Look) -> Proc` (`is_look = false`). Connect `On_Move`'s cyan {term:delegate|Delegate} pin into `Target Proc`.",
				action_hint = "Zero per-frame `Event_Tick` needed — Input Manager invokes `On_Move` cleanly when `Input` updates!",
			},
			{
				title       = "Build World Velocity from Forward & Right",
				detail      = "Split `Input Vec2` (right-click pin -> Split) into `x` and `y`. Drop `[Transform] Get Axes`: multiply `Forward` by `Input.y * move_speed` (`Vec3_Scale_Add` from `{0,0,0}`), then chain another `Vec3_Scale_Add` adding `Right` × `(Input.x * move_speed)`.",
				action_hint = "Plug the combined `[3]f32` velocity into `[Character] Move (Velocity)`.",
			},
		},
		tip     = "When `[Character] Move` has `Target` left unwired, it automatically targets `self` (the entity running the Blueprint).",
		actions = {.Open_Blueprint_Studio, .Open_Input_Manager},
	},
	{
		scope      = .Character_DIY,
		subtag     = "Jump",
		title      = "4. Wire Jump & Grounded Check in .bodin (Zero Code)",
		keywords   = "jump space action bind_input_action branch_if character_get_state character_jump grounded",
		difficulty = "Step 4",
		overview   = "Wire `Jump` using Input Manager's action binding + `[Character] Get State` + `[Character] Jump`. That way you control when jumping is allowed (grounded only, double jump, stamina cost, etc.).",
		steps      = {
			{
				title       = "Add Float variable & `On_Jump` procedure",
				detail      = "Add Float variable `jump_speed = 7.5`. Add `[Proc] + Custom Procedure` named `On_Jump`.",
				action_hint = "In `Input Manager` (Tools -> Input Manager), verify `Jump` is mapped to `Space` (or rebind it there).",
			},
			{
				title       = "Bind Action `Jump` in Event_Init",
				detail      = "Chain `[Input] Bind Input Action` (`action = Jump`, `trigger = Pressed`) after your `Bind Input Vector` node in `Event_Init`, and wire `On_Jump`'s cyan {term:delegate|Delegate} pin into it.",
				action_hint = "Trigger Edge `.Pressed` fires once the instant Space goes down.",
			},
			{
				title       = "Guard with Is Grounded -> Character_Jump",
				detail      = "From `On_Jump`'s `Exec`: optionally add `Branch_If` fed by `[Character] Get State -> Is Grounded` (so you can add coyote-time or sound effects on `True`), then execute `[Character] Jump` with `Jump Speed = jump_speed`.",
				action_hint = "Test Play + Spacebar! Want double-jump? Track an `air_jumps` Int variable in your Blueprint.",
			},
		},
		tip     = "`[Character] Jump` also already checks `is_grounded` inside and outputs `Jumped (bool)` — great for playing a footstep/jump sound cue only when a jump actually succeeded.",
		actions = {.Open_Blueprint_Studio, .Open_Input_Manager},
	},
	{
		scope      = .Character_DIY,
		subtag     = "Look",
		title      = "5. Mouse Look (Yaw & Pitch) + Optional Odin Version",
		keywords   = "mouse look yaw pitch set_transform_euler bind_input_vector look math_expr clamp odin component",
		difficulty = "Step 5",
		overview   = "Turn your possessed `{term:pawn|BodyPawn}` left/right (`Yaw`) using `Look.x` and tilt your separate `{term:pawn|CameraPawn}` up/down (`Pitch`) + sync Yaw using `Look.y`/`Look.x`. Remember: `{term:input|Input Manager}` multiplies raw mouse counts by `0.002` radians (~`0.115 deg` per count), so multiply by `57.3` × sensitivity in degrees!",
		steps      = {
			{
				title       = "Bind Look Vector (`is_look = true`) in Event_Init",
				detail      = "On `CameraPawn`: add variables `yaw: f32 = 0`, `pitch: f32 = 0`, `look_deg_scale: f32 = 57.3`, and `body_pawn: Entity` (Eye-marked so you pick `BodyPawn` in Inspector!). Wire `Bind Input Vector (Look)` -> `On_Look`.",
				action_hint = "Select `CameraPawn` in Hierarchy and drop `BodyPawn` into `body_pawn` in the Inspector.",
			},
			{
				title       = "Apply Yaw to BodyPawn, Yaw+Pitch to CameraPawn",
				detail      = "In `On_Look`: compute `yaw = yaw - Input.x * look_deg_scale` and `pitch = clamp(pitch - Input.y * look_deg_scale, -85, 85)` via `[Math] Math Expression`. Call `[Transform] Set Rotation (Euler Deg)` on `body_pawn` (`Yaw = yaw`) and on `self` (`CameraPawn`, `Pitch = pitch, Yaw = yaw`).",
				action_hint = "Because `Set_Transform_Euler` accepts ANY `Target` Entity, your `CameraPawn` can drive `BodyPawn` rotation directly!",
			},
			{
				title       = "Optional: Prefer pure Odin `@(component)`?",
				detail      = "Put a minimal `CameraPawn` script in `assets/scripts/diy_pawns.odin`, hit `F7` (or rebuild), and tweak possession, smoothing, or third-person boom directly in Odin!",
				action_hint = "In Play Mode, press `ESC` to release mouse capture and click back inside Game view to re-capture.",
			},
		},
		code_title = "Optional Separate BodyPawn & CameraPawn Starter (Odin)",
		code       = `package game_scripts
import "core:math"
import "haati:engine"
import physics3d "haati:packages/physics3d"
import input_mgr "haati:packages/input_manager"

// Independent CameraPawn that possesses any separate BodyPawn Entity!
DIYCameraPawn :: struct {
	using base:     engine.CompData,
	possessed_body: engine.Ref_Local, // pick BodyPawn in Inspector
	eye_height:     f32,
	look_sens:      f32,
	yaw_deg:        f32 ` + "`json:\"-\"`" + `,
	pitch_deg:      f32 ` + "`json:\"-\"`" + `,
}

@(update)
diy_camera_pawn_tick :: proc(dt: f32) {
	// Read input_mgr.get_look_vector(), update yaw_deg & clamp pitch_deg,
	// follow engine.transform_world_position(body) + {0, eye_height, 0},
	// and drive body's yaw + CharacterController3D movement!
}`,
		tip     = "Press `ESC` while testing mouse look in Play Mode to get your cursor back cleanly!",
		actions = {.Open_Blueprint_Studio, .Open_Odin_Studio, .Open_Input_Manager},
	},

	// --- 3. Worlds, CSG & SDF ---
	{
		scope      = .Worlds_CSG_SDF,
		subtag     = "CAD & Booleans",
		title      = "CAD Blockout & CSG Booleans (Carving Rooms)",
		keywords   = "cad csg blockout room doorway window subtract union intersect brush stack pivot",
		difficulty = "Beginner",
		overview   = "Use `{term:csg|CAD & CSG}` to build playable rooms, ramps, stairs, arches, and bunkers directly inside the viewport — no external Blender export required while prototyping.",
		steps      = {
			{
				title       = "Add Brushes in CAD Mode",
				detail      = "Open `CAD & CSG Blockout`, switch Scene3D into CAD Mode, and drag out Boxes, Cylinders, Wedges, Polygon Extrusions, Stairs, or Arches.",
				action_hint = "Hold `Ctrl+Click` to multi-select two overlapping volumes.",
			},
			{
				title       = "Right-Click -> Boolean Subtract (A - B)",
				detail      = "Right-click anywhere in Scene 3D on 2+ selected CSGs to `Union (A+B)`, `Subtract (A-B)` (carves doorways/windows and removes cutter B by default), `Intersect (A&B)`, or `Join Brushes`.",
				action_hint = "In the CSGVolume Brush Stack, `-` cutters carve `+` blocks ABOVE them — drag cutters lower if needed!",
			},
		},
		tip     = "Want your room centered neatly? Right-click the CSGVolume -> `Center Pivot to Geometry` or `Drop Bottom to Y=0`.",
		actions = {.Open_CAD_CSG},
	},
	{
		scope      = .Worlds_CSG_SDF,
		subtag     = "SDF & Voxels",
		title      = "SDF (FSD), Voxels & Brickmaps Plainly Explained",
		keywords   = "sdf fsd signed distance field voxel brickmap lighting destruction physics",
		difficulty = "Concept",
		overview   = "Seeing `{term:sdf|SDF}` (sometimes typed `FSD`), `{term:voxel|Voxel}`, and `{term:brickmap|Brickmap}` in settings? They all describe one idea: fast 3D distance & occupancy maps so physics and bounce lighting run in real time.",
		steps      = {
			{
				title       = "What SDF does for Physics & Lighting",
				detail      = "Instead of testing a player's capsule against 100,000 tiny triangles every millisecond, Haati's `{term:sdf|Signed Distance Field}` tells you the exact distance to solid rock in one lookup — powering `{term:capsule_sweep|CharacterController3D}`, destructible craters, and `{term:ao|DFAO}`/`{term:gi|GI}`.",
				action_hint = "Open Settings -> Graphics to toggle or tune `world_sdf_enabled` and `gi_solver_mode`.",
			},
			{
				title       = "What Brickmaps add (0.20 m Precision)",
				detail      = "Smooth distance fields can round off sharp architectural corners. `{term:brickmap|Brickmaps}` store sparse `0.20 m` surface bricks only near walls so bounced light respects thin walls cleanly.",
				action_hint = "Brickmaps update automatically when CSG geometry is carved or rebuilt.",
			},
		},
		tip     = "Note: In Haati menus, `SDF` = Signed Distance Field (`World SDF`, `physics_sdf`). People occasionally mistype it as `FSD` — searching `fsd` here always finds `SDF`!",
		actions = {.Open_Scene_Settings, .Open_CAD_CSG},
	},

	// --- 4. Physics & Collisions ---
	{
		scope      = .Physics,
		subtag     = "Bodies",
		title      = "Choosing: Static Collider vs Rigidbody vs Character",
		keywords   = "collider static rigidbody charactercontroller3d which component physics",
		difficulty = "Beginner",
		overview   = "Picking the right physics component takes 10 seconds once you know the three roles: Static `{term:collider|Colliders}` (never move / level walls), `{term:rigidbody|Rigidbodies}` (thrown/falling props), and `{term:character_controller|CharacterController3D}` (player & AI motors).",
		steps      = {
			{
				title       = "Floors & Walls -> BoxCollider / MeshCollider / CSGVolume",
				detail      = "Do NOT put a `Rigidbody` on a floor — otherwise gravity will make your floor fall into space!",
				action_hint = "A bare `BoxCollider` with no `Rigidbody` is automatically static.",
			},
			{
				title       = "Crates, Balls, Debris -> Rigidbody + Collider",
				detail      = "Add `Rigidbody` + `BoxCollider` (or `SphereCollider`, `CapsuleCollider`). Check `{term:kinematic|is_kinematic}` if your script animates a moving platform.",
				action_hint = "Use `[Physics] Add Impulse` in `.bodin` to launch Rigidbodies on hit.",
			},
			{
				title       = "Players & Bipeds -> CharacterController3D (alone)",
				detail      = "Use `CharacterController3D` by itself (no duplicate solid collider needed). Drive it cleanly with horizontal velocities and jumps.",
				action_hint = "Need a pickup radius or footstep sensor around the player? Attach a separate Collider with `is_trigger = true`.",
			},
		},
		tip     = "Rule of thumb: `Rigidbody` for things pushed BY the world; `CharacterController3D` for characters controlled BY input or AI.",
		actions = {.Open_Inspector},
	},
	{
		scope      = .Physics,
		subtag     = "Queries",
		title      = "Triggers, Raycasts & SpringArm3D Camera Booms",
		keywords   = "trigger overlap raycast springarm3d third person pickup checkpoint",
		difficulty = "Beginner",
		overview   = "Three non-destructive ways entities sense the world: `{term:trigger|Trigger Volumes}` notice when someone walks in, `{term:raycast|Raycasts}` probe along a line (shooting / `[E] Interact`), and `{term:spring_arm|SpringArm3D}` keeps third-person cameras outside walls.",
		steps      = {
			{
				title       = "Checkpoint / Door Sensor -> `is_trigger = true`",
				detail      = "Enable `is_trigger` on a `BoxCollider` and add `Event: On Trigger` in that entity's `.bodin` Blueprint to react to `Other Entity`.",
				action_hint = "Triggers do NOT physically block characters or Rigidbodies.",
			},
			{
				title       = "Line-of-Sight / Interact -> `[Physics] Raycast`",
				detail      = "Feed `{term:camera|Camera}` world position as `Origin` and `{term:forward|Get Axes -> Forward}` as `Dir` into `[Physics] Raycast` to see what the player is looking at.",
				action_hint = "Combine with `Hit`, `Point`, `Normal`, and `Entity` output pins.",
			},
		},
		tip     = "Third-person game? Put `SpringArm3D` on a boom entity rotated by `Yaw/Pitch` and parent `Camera` beneath it.",
		actions = {.Open_Blueprint_Studio, .Open_Inspector},
	},

	// --- 5. Input & Controls ---
	{
		scope      = .Input,
		subtag     = "Bindings",
		title      = "Actions, Move/Look Vectors & Listener Priority",
		keywords   = "input manager action jump vector move look priority consume rebind key",
		difficulty = "Beginner",
		overview   = "Never hardcode raw keys like `key_down(.SPACE)` in 10 scripts when `{term:delegate|Input Manager}` can route logical Actions (`Jump`, `ToggleMenu`) and 2D Vectors (`Move`, `Look`) cleanly with priorities and user rebinding.",
		steps      = {
			{
				title       = "Configure keys in Input Manager",
				detail      = "Open `Tools -> Input Manager` to view or remap Primary PC, Secondary PC, and Gamepad bindings for `Move_Forward/Back/Left/Right`, `Jump`, `Duck`, `Dash_Action`, or your own Custom Actions.",
				action_hint = "Custom actions you create in Input Manager appear directly in Blueprint `Bind Input Action` dropdowns!",
			},
			{
				title       = "Priority & Consume prevent overlapping inputs",
				detail      = "If a Pause Menu (`priority = 100`) and Player (`priority = 10`) both listen to an action, higher priority runs first and setting `consume = true` blocks the lower listener.",
				action_hint = "In `.bodin`, bind inputs once inside `Event_Init` and let Haati auto-clean on destroy/Stop.",
			},
		},
		tip     = "Need temporary dev shortcuts while prototyping? `[DEV] Bind Debug Key` lets you test keys directly without polluting project keybindings.",
		actions = {.Open_Input_Manager, .Open_Blueprint_Studio},
	},
	{
		scope      = .Input,
		subtag     = "Mouse & Focus",
		title      = "Mouse Capture, ESC Unlock & UI Click Blocking",
		keywords   = "mouse capture lock relative cursor esc escape ui focus game view",
		difficulty = "Common Gotcha",
		overview   = "Whenever any script claims `Look` (`Bind_Input_Vector (Look)` or `claim_look`), Input Manager automatically switches the OS mouse to relative-delta mode once Game view has focus — and automatically unlocks it when you press `ESC` or open an overlay UI.",
		steps      = {
			{
				title       = "Why your cursor disappears in Play Mode",
				detail      = "Relative mouse mode hides the cursor so turning 360 degrees never hits monitor edges. Press `ESC` once to unlock your cursor; click inside the Game view again to re-lock.",
				action_hint = "Mouse buttons bound via Input Manager automatically ignore clicks when the cursor is hovering over interactive UI.",
			},
			{
				title       = "Building a windowed app (NOT FPS mouse-look)?",
				detail      = "Simply do NOT bind `Look` (`is_look = false` only, or use `MHGUI` buttons), and the mouse stays a normal desktop cursor at all times!",
				action_hint = "When all Look listeners unbind (`Unbind_Input_Vector`), mouse relative mode automatically turns back off.",
			},
		},
		tip     = "Alt-tabbing out of Haati automatically releases relative mouse capture so your desktop never gets trapped.",
		actions = {.Open_Input_Manager},
	},

	// --- 6. Blueprints (.bodin) & Coding ---
	{
		scope      = .Scripting,
		subtag     = "Visual Graphs",
		title      = "Inside `.bodin`: Graphs, Variables, Delegates & Zero-Cost Idle",
		keywords   = "bodin blueprint graph variable eye instance editable delegate custom proc event_init event_tick",
		difficulty = "Beginner",
		overview   = "A `{term:bodin|.bodin}` file holds visual nodes AND readable Odin code together. Unlike traditional heavy engines, Blueprints without `Event_Tick` cost `0.00 ns` per frame until an event fires them!",
		steps      = {
			{
				title       = "Yellow Copy (`T`) vs Diamond `{term:pointer|Ref (^T)}`",
				detail      = "Reading a `Copy` value lets you compute math safely without touching the original variable. Passing a `^Ref` allows nodes or Odin functions to modify a variable directly in-place.",
				action_hint = "Blueprints enforce compatible pin types on wire drop so type mismatches are caught before Play.",
			},
			{
				title       = "Eye Toggle -> Per-Entity Inspector Tweaks",
				detail      = "Click the Eye icon next to any variable in `My Blueprint` (`move_speed`, `door_height`, etc.) and every entity using that Blueprint gets its own independent slider in the Scene Inspector.",
				action_hint = "Great for one `Door` Blueprint reused across 10 doors with different heights/speeds.",
			},
		},
		tip     = "Graphs start immediately in `< 1 ms` via the built-in `{term:vm|Register Bytecode VM}` when you press Play; press `F7` anytime to compile native x64 `.dll` code.",
		actions = {.Open_Blueprint_Studio, .Open_Odin_Studio},
	},
	{
		scope      = .Scripting,
		subtag     = "Memory & Hot Reload",
		title      = "Heap vs Stack, Frame Time (`dt`) & Safe Hot-Reload (`F7`)",
		keywords   = "heap stack arena memory dt c_abi hot_reload f7 odin micro studio crash guard",
		difficulty = "Concept",
		overview   = "Understand the two questions every beginner hears in coding: 'Where does data live ({term:stack|Stack} vs {term:heap|Heap})?' and 'How do my edits go live (`{term:hot_reload|F7}`)?'",
		steps      = {
			{
				title       = "{term:stack|Stack} vs {term:heap|Heap} (Why Haati uses Pools)",
				detail      = "Temporary local numbers live on the `{term:stack|Stack}` (instant, self-cleaning). Growing lists or persistent objects live on the `{term:heap|Heap}` or `{term:arena|Temp Arena}`. Haati stores entities & components in pre-allocated pools and Blueprint variables in `{term:blackboard|Blackboards}` so you don't have to manage manual `malloc`/`free`.",
				action_hint = "Hover {term:heap|Heap}, {term:stack|Stack}, or {term:arena|Temp Allocator} above to compare them.",
			},
			{
				title       = "Always scale continuous motion by `{term:dt|dt}`",
				detail      = "When setting positions manually in `Event_Tick`, multiply speed by `dt` (`pos += dir * speed * dt`). Note: `{term:character_controller|CharacterController3D}` already multiplies your `desired_velocity` by `fixed_dt` internally!",
				action_hint = "That means `[Character] Move` takes meters/second velocity directly — do NOT multiply by `dt` again.",
			},
		},
		tip     = "If an `F7` script ever panics or faults, Haati's Sandbox & Wolf Guard roll back cleanly to the last good generation instead of losing your scene.",
		actions = {.Open_Odin_Studio},
	},
	{
		scope      = .Scripting,
		subtag     = "Memory & Hot Reload",
		title      = "Grabbing Attached Components: Safe (`if` check) vs Unsafe",
		keywords   = "get component transform_get_comp pool_get safe if check nil unsafe crash assertion get_component",
		difficulty = "Essential",
		overview   = "When a script runs on an `{term:entity|Entity}`, you often want another `{term:component|Component}` attached to the same entity (its `Transform`, `CharacterController3D`, `Light`, etc.). Here is BOTH the safe nil-checked pattern and the fast unsafe pattern when you guarantee the component exists.",
		steps      = {
			{
				title       = "1. Safe Pattern (`if` check or Blueprint `Found` pin)",
				detail      = "Use `if tr := engine.pool_get(&w.transforms, engine.Handle(self)); tr != nil { ... }` or `if _, cc := engine.transform_get_comp(self, physics3d.CharacterController3D); cc != nil { ... }`. In `.bodin`, use `[Entity] Get Component` -> wire `Found (bool)` into `Branch_If`.",
				action_hint = "Always prefer the safe `if` check when components might be optional, destroyed, or still setting up!",
			},
			{
				title       = "2. Fast Unsafe Pattern (Direct Dereference / `assert`)",
				detail      = "If you KNOW the entity always owns that component (e.g. a rigid prefab invariant), `_, cc := engine.transform_get_comp(self, physics3d.CharacterController3D); cc.move_velocity = ...` skips the branch — OR use `assert(cc != nil)` so Wolf Guard rolls back cleanly with a clear line number if someone accidentally removes it in the Inspector.",
				action_hint = "Without `if cc != nil`, reading `cc.field` when `cc == nil` is a null-pointer crash (`SIGSEGV`).",
			},
		},
		code_title = "Grabbing Sibling Components: Safe vs Unsafe (Odin)",
		code       = `package game_scripts
import "haati:engine"
import physics3d "haati:packages/physics3d"

update_pawn :: proc(w: ^engine.World, entity: engine.Transform_Handle, vel: [3]f32) {
	// SAFE WAY: nil check protects against missing/removed components (zero crashes)
	if _, cc := engine.transform_get_comp(entity, physics3d.CharacterController3D); cc != nil {
		physics3d.character_move(cc, vel)
	}
	if tr := engine.pool_get(&w.transforms, engine.Handle(entity)); tr != nil {
		tr.position.y += 0.0
	}

	// UNSAFE / DIRECT WAY: assumes component is ALWAYS attached!
	// If removed in Inspector, dereferencing 'unsafe_cc.move_velocity' crashes!
	_, unsafe_cc := engine.transform_get_comp(entity, physics3d.CharacterController3D)
	assert(unsafe_cc != nil, "update_pawn requires CharacterController3D") // Caught cleanly by Wolf Guard
	physics3d.character_move(unsafe_cc, vel)
}`,
		tip     = "Note: Inside `@(hot_script)` / `.bodin` scripts, built-in `hot.get_pos(self)`, `hot.character_move(self, v)`, and `hot.get_forward(self)` already perform safe C-ABI nil checks inside the engine!",
		actions = {.Open_Odin_Studio, .Open_Blueprint_Studio},
	},

	// --- 7. Build Any App / Program ---
	{
		scope      = .Any_Program,
		subtag     = "2D UI",
		title      = "Building Non-Game Programs with MHGUI (Canvas, Buttons, Text)",
		keywords   = "app software program tool gui ui canvas recttransform image button layoutgroup text non-game",
		difficulty = "Beginner",
		overview   = "Haati is not restricted to 3D shooters — with `{term:ui_canvas|Canvas + RectTransform + MHGUI}` (`Image`, `Button`, `LayoutGroup`) + `Text` + an Orthographic `{term:camera|Camera}`, you can build calculators, dashboards, audio tools, visual editors, or desktop utilities.",
		steps      = {
			{
				title       = "1. Create a UI Canvas Root + Camera",
				detail      = "Add an entity with `Camera` (`projection = Orthographic`), and an entity with `Canvas` + `CanvasScaler`. Every UI child underneath uses `RectTransform` anchors (`Top_Left`, `Center`, `Stretch`) instead of 3D meters.",
				action_hint = "Anchor presets keep buttons cleanly aligned when the user resizes the window!",
			},
			{
				title       = "2. Snap on Image, Text, Button & LayoutGroup",
				detail      = "Add `Image` for panel backgrounds, `Text` for labels/readouts, `Button` for clickable controls (`highlighted`, `pressed`, `disabled` tints), and `LayoutGroup` to auto-stack menus or toolbars horizontally/vertically.",
				action_hint = "Important: a `Button` needs `Image` (or `Text`) with `raycast_target = true` so the pointer can hit it!",
			},
			{
				title       = "3. React to Clicks in Odin or Blueprint",
				detail      = "In Odin `@(update)` scripts, query `mhgui.button_clicked(btn)` or register `mhgui.button_set_on_click(btn, my_proc)`. Keep your cursor unlocked by simply not binding a 3D Look vector.",
				action_hint = "Use `canvas.render` + `ui_is_pointer_over_ui()` so UI clicks stay crisp.",
			},
		},
		code_title = "Minimal Non-Game App UI Button Handler (Odin)",
		code       = `package my_app
import "haati:engine"
import mhgui "haati:packages/mhgui"

@(update)
app_ui_tick :: proc(dt: f32) {
	w := engine.ctx_world()
	if w == nil do return
	it := engine.pool_iterator(mhgui.buttons(w))
	for btn, _ in engine.pool_next(&it) {
		if mhgui.button_clicked(btn) {
			engine.print_screen("App action triggered!", key = "btn_click")
		}
	}
}`,
		tip     = "Want rich desktop-style windows/tables/plots too? Haati also compiles ImGui editor/tool panels as plugins (`@(editor_window=...)`).",
		actions = {.Open_Inspector, .Open_Odin_Studio},
	},
	{
		scope      = .Any_Program,
		subtag     = "Data & Export",
		title      = "Saving User Data (Save_Archive) & Shipping Standalone Apps",
		keywords   = "savegame save archive export package exe pak standalone distribute app program",
		difficulty = "Beginner",
		overview   = "Every real app needs persistent user files and a clean standalone installer/folder. Haati ships `{term:savegame|Save_Archive (HSVG0001)}` for crash-safe binary saving and `{term:vfs|haati package}` to export a standalone `.exe` + `.pak`.",
		steps      = {
			{
				title       = "Crash-Safe App/Game Persistence",
				detail      = "Use `engine.savegame_init`, `savegame_set_*` (`i32`, `f32`, `string`, `bool`, `bytes`), and `savegame_write_atomic` to store app state, user preferences, or game saves with Fnv1a64 checksums.",
				action_hint = "Atomic write guarantees a sudden crash never leaves a half-written corrupted file.",
			},
			{
				title       = "Exporting Standalone `.exe` + `.pak`",
				detail      = "Run `.\\tools\\odin\\odin.exe run tools/haati -- package --name=MyApp --scene=assets/scenes/main.scene` inside `Haati_Engine` to produce an optimized `-o:speed` standalone executable with all used assets packed into `{term:vfs|MHPAK001}`.",
				action_hint = "Pass `--console` if you are building a headless CLI server/tool or want terminal stdout.",
			},
		},
		tip     = "Only assets referenced by your boot scene/catalog closure are packed into `.pak`, keeping exported programs lean.",
		actions = {.Open_Odin_Studio},
	},
}

// =============================================================================
// Nested Search Procedures (Powered by `engine.search_query`)
// =============================================================================

// Outer Search Bar (Level 1): returns matching scopes ordered by relevance.
guide_search_scopes :: proc(outer_query: string, allocator := context.temp_allocator) -> []Guide_Scope_ID {
	out := make([dynamic]Guide_Scope_ID, 0, len(GUIDE_SCOPES), allocator)
	q := strings.trim_space(outer_query)
	if q == "" {
		for s in GUIDE_SCOPES {
			append(&out, s.id)
		}
		return out[:]
	}

	pq := engine.prepare_search_query(q, context.temp_allocator)
	if pq.term_count == 0 {
		for s in GUIDE_SCOPES {
			append(&out, s.id)
		}
		return out[:]
	}

	Scored :: struct {
		id:    Guide_Scope_ID,
		score: int,
	}
	scored := make([dynamic]Scored, 0, len(GUIDE_SCOPES), context.temp_allocator)

	for s in GUIDE_SCOPES {
		best := engine.search_rank_fields(&pq, false, s.title, s.short_desc, s.keywords)

		// Also peek into child lessons / glossary terms belonging to this scope so searching
		// a specific child word ("fsd", "heap", "jump") in the outer bar surfaces the owning search area!
		if s.id == .Glossary {
			for gt in GLOSSARY_TERMS {
				r := engine.search_rank_fields(&pq, false, gt.term, gt.stands_for, gt.aliases)
				if r > 0 {
					best = max(best, r / 2 + 1)
				}
			}
		} else {
			for l in GUIDE_LESSONS {
				if l.scope != s.id do continue
				r := engine.search_rank_fields(&pq, false, l.title, l.keywords, l.overview)
				if r > 0 {
					best = max(best, r / 2 + 1)
				}
			}
		}

		if best > 0 {
			append(&scored, Scored{id = s.id, score = best})
		}
	}

	slice.sort_by(scored[:], proc(a, b: Scored) -> bool {
		if a.score != b.score do return a.score > b.score
		return int(a.id) < int(b.id)
	})
	for sc in scored {
		append(&out, sc.id)
	}
	return out[:]
}

// Inner Search Bar (Level 2) for lesson scopes: returns indices into `GUIDE_LESSONS`.
guide_search_lessons_in_scope :: proc(
	scope:     Guide_Scope_ID,
	inner_q:   string,
	subtag:    string = "",
	allocator  := context.temp_allocator,
) -> []int {
	out := make([dynamic]int, 0, len(GUIDE_LESSONS), allocator)
	q := strings.trim_space(inner_q)
	has_q := q != ""
	pq: engine.Prepared_Search_Query
	if has_q {
		pq = engine.prepare_search_query(q, context.temp_allocator)
		has_q = pq.term_count > 0
	}

	Scored_Lesson :: struct {
		idx:   int,
		score: int,
	}
	scored := make([dynamic]Scored_Lesson, 0, len(GUIDE_LESSONS), context.temp_allocator)

	for l, idx in GUIDE_LESSONS {
		if l.scope != scope do continue
		if subtag != "" && subtag != "All" && l.subtag != subtag do continue
		if !has_q {
			append(&scored, Scored_Lesson{idx = idx, score = 1})
			continue
		}
		plain_ov := guide_strip_rich_markup(l.overview, context.temp_allocator)
		sb := strings.builder_make(context.temp_allocator)
		for st in l.steps {
			strings.write_string(&sb, guide_strip_rich_markup(st.title, context.temp_allocator))
			strings.write_byte(&sb, ' ')
			strings.write_string(&sb, guide_strip_rich_markup(st.detail, context.temp_allocator))
			strings.write_byte(&sb, ' ')
		}
		rank := engine.search_rank_fields(&pq, false, l.title, l.keywords, plain_ov, strings.to_string(sb))
		if rank > 0 {
			append(&scored, Scored_Lesson{idx = idx, score = rank})
		}
	}

	if has_q {
		slice.sort_by(scored[:], proc(a, b: Scored_Lesson) -> bool {
			if a.score != b.score do return a.score > b.score
			return a.idx < b.idx
		})
	}
	for s in scored {
		append(&out, s.idx)
	}
	return out[:]
}

// Inner Search Bar (Level 2) for `.Glossary`: returns indices into `GLOSSARY_TERMS`.
guide_search_glossary :: proc(
	inner_q:       string,
	domain_filter: int = -1, // -1 = all domains, 0..4 = Glossary_Domain
	allocator      := context.temp_allocator,
) -> []int {
	out := make([dynamic]int, 0, len(GLOSSARY_TERMS), allocator)
	q := strings.trim_space(inner_q)
	has_q := q != ""
	pq: engine.Prepared_Search_Query
	if has_q {
		pq = engine.prepare_search_query(q, context.temp_allocator)
		has_q = pq.term_count > 0
	}

	Scored_Term :: struct {
		idx:   int,
		score: int,
	}
	scored := make([dynamic]Scored_Term, 0, len(GLOSSARY_TERMS), context.temp_allocator)

	for gt, idx in GLOSSARY_TERMS {
		if domain_filter >= 0 && int(gt.domain) != domain_filter do continue
		if !has_q {
			append(&scored, Scored_Term{idx = idx, score = 1})
			continue
		}
		rank := engine.search_rank_fields(&pq, false, gt.term, gt.stands_for, gt.aliases, gt.plain_english, gt.in_haati)
		if rank > 0 {
			append(&scored, Scored_Term{idx = idx, score = rank})
		}
	}

	if has_q {
		slice.sort_by(scored[:], proc(a, b: Scored_Term) -> bool {
			if a.score != b.score do return a.score > b.score
			return a.idx < b.idx
		})
	}
	for s in scored {
		append(&out, s.idx)
	}
	return out[:]
}

// Checks sibling scopes when a user's inner query finds nothing in the current scope so we can
// offer a 1-click "Found N matches in '<Other Scope>'" jump pill.
guide_count_cross_scope_matches :: proc(
	exclude_scope: Guide_Scope_ID,
	query:         string,
) -> (best_scope: Guide_Scope_ID, best_count: int, total_other: int) {
	q := strings.trim_space(query)
	if q == "" do return exclude_scope, 0, 0
	for s in GUIDE_SCOPES {
		if s.id == exclude_scope || s.id == .Live_Audit do continue
		cnt := 0
		if s.id == .Glossary {
			cnt = len(guide_search_glossary(q, -1, context.temp_allocator))
		} else {
			cnt = len(guide_search_lessons_in_scope(s.id, q, "", context.temp_allocator))
		}
		if cnt > 0 {
			total_other += cnt
			if cnt > best_count {
				best_count = cnt
				best_scope = s.id
			}
		}
	}
	return
}

// Tier 3 Filter inside an open lesson (`Filter steps inside this lesson...`).
guide_step_matches_filter :: proc(step: Guide_Step, step_query: string) -> bool {
	q := strings.trim_space(step_query)
	if q == "" do return true
	pq := engine.prepare_search_query(q, context.temp_allocator)
	if pq.term_count == 0 do return true
	t_plain := guide_strip_rich_markup(step.title, context.temp_allocator)
	d_plain := guide_strip_rich_markup(step.detail, context.temp_allocator)
	h_plain := guide_strip_rich_markup(step.action_hint, context.temp_allocator)
	return engine.search_match_fields(&pq, t_plain, d_plain, h_plain)
}

// =============================================================================
// Live Scene & System Readiness Audit
// =============================================================================

Scene_Check_Status :: enum u8 {
	Pass = 0,
	Warn = 1,
	Info = 2,
}

Scene_Audit_Item :: struct {
	id:       string,
	title:    string,
	status:   Scene_Check_Status,
	detail:   string,
	fix_hint: string,
}

Scene_Audit_Report :: struct {
	entity_count:      int,
	camera_count:      int,
	ground_count:      int,
	char_count:        int,
	char_script_count: int,
	ui_control_count:  int,
	warn_count:        int,
	items:             []Scene_Audit_Item,
}

@(private = "file")
_char_has_redundant_solid_collider :: proc(w: ^engine.World, tH: engine.Transform_Handle) -> bool {
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return false
	for owned in t.components {
		#partial switch owned.handle.type_key {
		case .BoxCollider:
			if p := physics3d.box_colliders(w); p != nil {
				if c := engine.pool_get(p, owned.handle); c != nil && c.enabled && !c.is_trigger do return true
			}
		case .SphereCollider:
			if p := physics3d.sphere_colliders(w); p != nil {
				if c := engine.pool_get(p, owned.handle); c != nil && c.enabled && !c.is_trigger do return true
			}
		case .CapsuleCollider:
			if p := physics3d.capsule_colliders(w); p != nil {
				if c := engine.pool_get(p, owned.handle); c != nil && c.enabled && !c.is_trigger do return true
			}
		case .CylinderCollider:
			if p := physics3d.cylinder_colliders(w); p != nil {
				if c := engine.pool_get(p, owned.handle); c != nil && c.enabled && !c.is_trigger do return true
			}
		case .MeshCollider:
			if p := physics3d.mesh_colliders(w); p != nil {
				if c := engine.pool_get(p, owned.handle); c != nil && c.enabled && !c.is_trigger do return true
			}
		}
	}
	return false
}

@(private = "file")
_subtree_has_camera :: proc(w: ^engine.World, tH: engine.Transform_Handle, depth := 0) -> bool {
	if w == nil || depth > 8 || !engine.pool_valid(&w.transforms, engine.Handle(tH)) do return false
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return false
	if _, ci := engine.transform_find_comp(t, .Camera); ci >= 0 do return true
	for ch in t.children {
		if _subtree_has_camera(w, engine.Transform_Handle(ch.handle), depth + 1) do return true
	}
	return false
}

guide_audit_active_scene :: proc(allocator := context.temp_allocator) -> (rep: Scene_Audit_Report) {
	items := make([dynamic]Scene_Audit_Item, 0, 8, allocator)
	w := engine.ctx_world()
	sc := engine.sm_scene_get_active()

	if w == nil {
		append(&items, Scene_Audit_Item{
			id       = "no_world",
			title    = "No Active World",
			status   = .Warn,
			detail   = "No world context is currently loaded.",
			fix_hint = "Open or create a scene via File Explorer.",
		})
		rep.warn_count = 1
		rep.items = items[:]
		return rep
	}

	redundant_char_colliders := 0
	missing_script_files := 0
	has_cam_under_char := false

	it := engine.pool_iterator(&w.transforms)
	for tr, h in engine.pool_next(&it) {
		if tr == nil || !tr.is_active do continue
		rep.entity_count += 1
		th := engine.Transform_Handle(h)

		has_cc := false
		for owned in tr.components {
			#partial switch owned.handle.type_key {
			case .Camera:
				rep.camera_count += 1
			case .BoxCollider, .MeshCollider, .CSGVolume:
				rep.ground_count += 1
			case .CharacterController3D:
				rep.char_count += 1
				has_cc = true
			case .Button, .Image, .LayoutGroup, .Canvas:
				rep.ui_control_count += 1
			}
		}

		if has_cc {
			if _char_has_redundant_solid_collider(w, th) {
				redundant_char_colliders += 1
			}
			if _subtree_has_camera(w, th) {
				has_cam_under_char = true
			}
			if _, vsr := engine.transform_get_comp(th, engine.VisualScriptRunner); vsr != nil && vsr.enabled {
				rep.char_script_count += 1
				if vsr.graph_path != "" {
					found_graph := engine.vfs_exists(vsr.graph_path)
					if !found_graph {
						if proj := engine.active_project_root(); proj != "" {
							proj_cand, _ := filepath.join({proj, vsr.graph_path}, context.temp_allocator)
							if engine.vfs_exists(proj_cand) do found_graph = true
						}
					}
					if !found_graph {
						eng_cand := engine.engine_file_path(vsr.graph_path, context.temp_allocator)
						cleaned, _ := filepath.clean(vsr.graph_path, context.temp_allocator)
						if os.exists(eng_cand) || os.exists(cleaned) {
							found_graph = true
						}
					}
					if !found_graph do missing_script_files += 1
				}
			}
		}
	}

	// 1. Scene item
	scene_label := sc != nil && sc.path != "" ? sc.path : "(Unsaved / Runtime Scene)"
	append(&items, Scene_Audit_Item{
		id       = "scene_loaded",
		title    = fmt.tprintf("Active Scene: %s (%d active entities)", scene_label, rep.entity_count),
		status   = rep.entity_count > 0 ? .Pass : .Info,
		detail   = "Entities carry transforms and components in the active world.",
		fix_hint = rep.entity_count > 0 ? "" : "Create entities in Hierarchy or use a starter helper.",
	})

	// 2. Camera check
	if rep.camera_count == 0 {
		rep.warn_count += 1
		append(&items, Scene_Audit_Item{
			id       = "camera",
			title    = "No Active Camera Found",
			status   = .Warn,
			detail   = "Without a Camera entity, Play Mode has nothing to render.",
			fix_hint = "Add a Camera entity (or parent one under your Player looking along -Z).",
		})
	} else {
		detail := fmt.tprintf("%d Camera(s) active.%s", rep.camera_count, has_cam_under_char ? " At least one Camera is attached to a CharacterController3D." : "")
		append(&items, Scene_Audit_Item{
			id     = "camera",
			title  = "Camera Present",
			status = .Pass,
			detail = strings.clone(detail, allocator),
		})
	}

	// 3. Walkable ground check
	if rep.ground_count == 0 {
		rep.warn_count += 1
		append(&items, Scene_Audit_Item{
			id       = "ground",
			title    = "No Static Floor / CSG Ground Detected",
			status   = .Warn,
			detail   = "No BoxCollider, MeshCollider, or CSGVolume was found in the scene.",
			fix_hint = "Click 'Spawn Bare Floor' in Start From Zero / DIY Character Controller, or build a room in CAD Mode.",
		})
	} else {
		append(&items, Scene_Audit_Item{
			id     = "ground",
			title  = fmt.tprintf("Solid World Geometry Present (%d colliders/CSGs)", rep.ground_count),
			status = .Pass,
			detail = "Characters and Rigidbodies have solid collision surfaces to stand on.",
		})
	}

	// 4. DIY Character Controller check
	if rep.char_count == 0 {
		append(&items, Scene_Audit_Item{
			id       = "character",
			title    = "No CharacterController3D in Scene Yet",
			status   = .Info,
			detail   = "Zero prebuilt controller is forced on you — spawn a bare BodyPawn + separate CameraPawn when ready.",
			fix_hint = "Open 'DIY Character Controller' -> Spawn Bare Body Pawn + Spawn Bare Camera Pawn.",
		})
	} else {
		if redundant_char_colliders > 0 {
			rep.warn_count += 1
			append(&items, Scene_Audit_Item{
				id       = "char_dup_col",
				title    = fmt.tprintf("%d Character(s) Have an Extra Non-Trigger Collider", redundant_char_colliders),
				status   = .Warn,
				detail   = "CharacterController3D already creates its own swept capsule. Non-trigger colliders on the same entity are ignored/suppressed during movement.",
				fix_hint = "Remove extra solid colliders from the Character entity (or enable `is_trigger = true` if you wanted a sensor).",
			})
		} else {
			append(&items, Scene_Audit_Item{
				id     = "character",
				title  = fmt.tprintf("CharacterController3D Ready (%d entity)", rep.char_count),
				status = .Pass,
				detail = "Swept capsule motor active with clean collider setup.",
			})
		}

		if rep.char_script_count == 0 {
			append(&items, Scene_Audit_Item{
				id       = "char_script",
				title    = "Character Has No Blueprint Script Attached Yet",
				status   = .Info,
				detail   = "That is normal while setting up! Gravity works right away, and WASD/Jump/Look wait for your own `.bodin` or Odin component.",
				fix_hint = "Attach `VisualScriptRunner` and follow Lessons 3-5 in 'DIY Character Controller'.",
			})
		} else if missing_script_files > 0 {
			rep.warn_count += 1
			append(&items, Scene_Audit_Item{
				id       = "char_script_missing",
				title    = "VisualScriptRunner Points to a Missing `.bodin` Path",
				status   = .Warn,
				detail   = "The file path set on `VisualScriptRunner.graph_path` was not found on disk.",
				fix_hint = "Create/save the `.bodin` file in Blueprint Studio and pick it in Inspector.",
			})
		} else {
			append(&items, Scene_Audit_Item{
				id     = "char_script_ok",
				title  = fmt.tprintf("Character Blueprint Script Wired (%d)", rep.char_script_count),
				status = .Pass,
				detail = "VisualScriptRunner points to a valid `.bodin` graph.",
			})
		}
	}

	// 5. UI / Non-Game App check
	append(&items, Scene_Audit_Item{
		id       = "ui_app",
		title    = fmt.tprintf("2D / Non-Game UI Nodes: %d component(s)", rep.ui_control_count),
		status   = rep.ui_control_count > 0 ? .Pass : .Info,
		detail   = rep.ui_control_count > 0 ? "UICanvas / MHGUI controls are active in this scene." : "Building a desktop tool or HUD? Add Canvas + RectTransform + Image/Button/Text.",
		fix_hint = rep.ui_control_count > 0 ? "" : "See 'Build Any App / Program' for a 3-step UI program guide.",
	})

	rep.items = items[:]
	return rep
}
