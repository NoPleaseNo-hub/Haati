package icons

// Phosphor Regular icon codepoints (`haati/external/fonts/phosphor/Phosphor.ttf`, MIT license).
//
// Because Phosphor's Private Use Area codepoints overlap Material Symbols (`U+E000..U+F8FF`),
// wrap Phosphor glyph text/buttons inside `widgets.push_phosphor_font()` / `widgets.pop_phosphor_font()`
// or use `widgets.phosphor_icon_button()` / `widgets.phosphor_ghost_icon_button()`!

ICON_PH_MIN :: 0xe000
ICON_PH_MAX :: 0xf8ff

// 3D / CAD / CSG Geometry & Drawer Chrome
ICON_PH_CUBE              :: "\ue1da" // cube
ICON_PH_CUBE_FOCUS        :: "\ued0a" // cube-focus
ICON_PH_CUBE_TRANSPARENT  :: "\uec7c" // cube-transparent (wireframe / X-ray cage)
ICON_PH_BOUNDING_BOX      :: "\ue6ce" // bounding-box (vertex / corner grips)
ICON_PH_LINE_SEGMENT      :: "\ue6d2" // line-segment (edge selection)
ICON_PH_LINE_SEGMENTS     :: "\ue6d4" // line-segments (polyline path)
ICON_PH_BEZIER_CURVE      :: "\ueb00" // bezier-curve (smooth spline with handles)
ICON_PH_SQUARE            :: "\ue45e" // square (face selection)
ICON_PH_VECTOR_THREE      :: "\uee62" // vector-three (3D gizmo / Vec3)
ICON_PH_VECTOR_TWO        :: "\uee64" // vector-two (2D UV / Vec2)
ICON_PH_THREE_D           :: "\uea5a" // three-d
ICON_PH_PERSPECTIVE       :: "\uebe6" // perspective
ICON_PH_SPHERE            :: "\uee66" // sphere
ICON_PH_CYLINDER          :: "\ue8fc" // cylinder
ICON_PH_POLYGON           :: "\ue6d0" // polygon
ICON_PH_PENTAGON          :: "\uec7e" // pentagon
ICON_PH_HEXAGON           :: "\ue2ae" // hexagon
ICON_PH_TRIANGLE          :: "\ue4b0" // triangle / wedge
ICON_PH_UNITE             :: "\ue87e" // unite (CSG Union circles)
ICON_PH_SUBTRACT          :: "\uebd6" // subtract (CSG Difference circles)
ICON_PH_INTERSECT         :: "\ue2d2" // intersect (CSG Intersect circles)
ICON_PH_EXCLUDE           :: "\ue882" // exclude (CSG XOR circles)
ICON_PH_UNITE_SQUARE      :: "\ue878" // unite-square (CSG Boolean Union A+B)
ICON_PH_SUBTRACT_SQUARE   :: "\uebd4" // subtract-square (CSG Boolean Subtract A-B)
ICON_PH_INTERSECT_SQUARE  :: "\ue87a" // intersect-square (CSG Boolean Intersect A&B)
ICON_PH_EXCLUDE_SQUARE    :: "\ue880" // exclude-square (CSG Boolean Exclude)
ICON_PH_SCISSORS          :: "\ueae0" // scissors (Clip Plane Slicer)
ICON_PH_BOMB              :: "\uee0a" // bomb (Geo-Mod Blast)
ICON_PH_WAVE_SINE         :: "\uea9a" // wave-sine (Soft Deform Wave)
ICON_PH_WALL              :: "\ue688" // wall (Architectural Wall / Prefab)
ICON_PH_STAIRS            :: "\ue8ec" // stairs (Parametric Stairs)
ICON_PH_COMPASS_TOOL      :: "\uea0e" // compass-tool
ICON_PH_PENCIL_RULER      :: "\ue906" // pencil-ruler
ICON_PH_RULER             :: "\ue6b8" // ruler
ICON_PH_PUSH_PIN          :: "\ue3e2" // push-pin (Pinned Drawer)
ICON_PH_PUSH_PIN_SLASH    :: "\ue3e4" // push-pin-slash (Unpinned Popover)
ICON_PH_SIDEBAR           :: "\ueab6" // sidebar (Dock Left / Right)
ICON_PH_RESIZE            :: "\ued6e" // resize

// Scripting / Blueprints / IDE Pins & Symbols
ICON_PH_BLUEPRINT         :: "\ueda0" // blueprint (.bodin / Blueprint Studio)
ICON_PH_BRACKETS_CURLY    :: "\ue860" // brackets-curly (struct / block {})
ICON_PH_BRACKETS_SQUARE   :: "\ue85e" // brackets-square (slice / array [])
ICON_PH_BRACKETS_ANGLE    :: "\ue862" // brackets-angle (generic / template <>)
ICON_PH_BRACKETS_ROUND    :: "\ue864" // brackets-round (tuple / params ())
ICON_PH_DOTS_NINE         :: "\ue1fc" // dots-nine (3x3 Blueprint array pin grid)
ICON_PH_GRID_NINE         :: "\uec8c" // grid-nine (3x3 matrix / bitset)
ICON_PH_FUNCTION          :: "\uebe4" // function f(x)
ICON_PH_SIGMA             :: "\ueab8" // sigma (pure math / sum)
ICON_PH_FLOW_ARROW        :: "\ue6ec" // flow-arrow (Exec / wire flow)
ICON_PH_DIAMOND           :: "\ue1ec" // diamond (^Ref / Delegate pin)
ICON_PH_DIAMONDS_FOUR     :: "\ue8f4" // diamonds-four (struct / enum variants)
ICON_PH_BINARY            :: "\uee60" // binary (BitSet / raw bytes)
ICON_PH_HASH              :: "\ue2a2" // hash (integer / ID)
ICON_PH_TAG               :: "\ue478" // tag (Gameplay_Tag)
ICON_PH_TAG_CHEVRON       :: "\ue672" // tag-chevron (Output pin / tag)
ICON_PH_MEMORY            :: "\ue9c4" // memory (rawptr / RAM)
ICON_PH_CODE              :: "\ue1bc" // code (.odin source)
ICON_PH_CODE_BLOCK        :: "\ueafe" // code-block
ICON_PH_FILE_CODE         :: "\ue914" // file-code
ICON_PH_TERMINAL_WINDOW   :: "\ueae8" // terminal-window
ICON_PH_TREE_STRUCTURE    :: "\ue67c" // tree-structure (hierarchy / AST)
ICON_PH_GIT_BRANCH        :: "\ue278" // git-branch
ICON_PH_BUG               :: "\ue5f4" // bug (diagnostics / debugger)
ICON_PH_DATABASE          :: "\ue1de" // database
ICON_PH_PACKAGE           :: "\ue390" // package
ICON_PH_STACK             :: "\ue466" // stack (layers / dynamic array)

// Components / Rig / AI / VFX / Audio / Gameplay
ICON_PH_BONE               :: "\ue7f2" // bone (skeleton / ControlRig)
ICON_PH_PERSON_SIMPLE_RUN  :: "\ue730" // person-simple-run (character / humanoid)
ICON_PH_BRAIN              :: "\ue74e" // brain (AI / state machine)
ICON_PH_ROBOT              :: "\ue762" // robot (NavMeshAgent / bot)
ICON_PH_PATH               :: "\ue39c" // path (NavMesh / spline path)
ICON_PH_LIGHTNING          :: "\ue2de" // lightning (event / trigger / hot-reload)
ICON_PH_FLAME              :: "\ue624" // flame (VFX / fire / emitter)
ICON_PH_DROP               :: "\ue210" // drop (fluid / particle)
ICON_PH_WIND               :: "\ue5d2" // wind (airflow / force zone)
ICON_PH_SUN                :: "\ue472" // sun (DirectionalLight / sky)
ICON_PH_LIGHTBULB          :: "\ue2dc" // lightbulb (PointLight)
ICON_PH_FLASHLIGHT         :: "\ue246" // flashlight (SpotLight)
ICON_PH_CAMERA             :: "\ue10e" // camera
ICON_PH_VIDEO_CAMERA       :: "\ue4da" // video-camera
ICON_PH_SPEAKER_HIGH       :: "\ue44a" // speaker-high (AudioSource)
ICON_PH_WAVEFORM           :: "\ue802" // waveform (audio waveform)
ICON_PH_CROSSHAIR          :: "\ue1d6" // crosshair (aim / pick target)
ICON_PH_SWORD              :: "\ue5ba" // sword (combat / melee)
ICON_PH_SHIELD             :: "\ue40a" // shield (armor / collision guard)
ICON_PH_SHIELD_WARNING     :: "\ue412" // shield-warning (unsafe / sandbox guard)
ICON_PH_GAME_CONTROLLER    :: "\ue26e" // game-controller (input / play)
ICON_PH_WRENCH             :: "\ue5d4" // wrench (tools)
ICON_PH_HAMMER             :: "\ue80e" // hammer (build)
ICON_PH_GEAR               :: "\ue270" // gear (settings)
ICON_PH_SLIDERS_HORIZONTAL :: "\ue434" // sliders-horizontal (inspector / params)
ICON_PH_FADERS             :: "\ue228" // faders (audio / post-fx mixer)
