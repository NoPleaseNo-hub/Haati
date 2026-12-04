package icons

// Material Symbols Outlined icon codepoints, as UTF-8 string literals for use in
// imgui text/labels (e.g. `im.Button(ICON_MD_FOLDER + " Assets")`).
//
// imgui does NOT do ligatures, so icons are addressed by their raw Private Use
// Area codepoint (\uXXXX), NOT their ligature name. Values are generated from
// external/fonts/material/MaterialSymbolsOutlined.codepoints; add more entries
// from that file as needed. Font license: Apache-2.0 (see external/fonts/material).
//
// The merge range loaded by editor_fonts_init covers the PUA block these live
// in, so any codepoint from the map works once added here.

ICON_MD_MIN :: 0xe000   // Material Symbols PUA range (inclusive)
ICON_MD_MAX :: 0xf8ff


// Project / assets
ICON_MD_FOLDER      :: "\ue2c7"   // folder
ICON_MD_FOLDER_OPEN :: "\ue2c8"   // folder_open
ICON_MD_FOLDER_LINK :: "\ue157"   // link: a symlinked folder (plugin links in packages/)
ICON_MD_DESCRIPTION :: "\ue873"   // description
ICON_MD_IMAGE       :: "\ue3f4"   // image
ICON_MD_MOVIE       :: "\ue684"   // movie
ICON_MD_MUSIC_NOTE  :: "\ue405"   // music_note

// Scene / hierarchy
ICON_MD_LAYERS         :: "\ue53b"   // layers
ICON_MD_STAT_0         :: "\ue697"   // stat_0 (plain object row in hierarchy)
ICON_MD_STACKS         :: "\uf720"   // stacks (scene/prefab)
ICON_MD_STACKS_VARIANT :: "\uf569"   // scene variant (AssetDB root_info.is_variant)
ICON_MD_WIDGETS        :: "\ue1bd"   // widgets
ICON_MD_DEPLOYED_CODE  :: "\uf720"   // deployed_code
ICON_MD_VISIBILITY     :: "\ue8f4"   // visibility
ICON_MD_VISIBILITY_OFF :: "\ue8f5"   // visibility_off

// Disclosure / navigation / arrows
ICON_MD_CHEVRON_RIGHT   :: "\ue5cc"   // chevron_right
ICON_MD_CHEVRON_LEFT    :: "\ue5cb"   // chevron_left
ICON_MD_EXPAND_MORE     :: "\ue5cf"   // expand_more (chevron down)
ICON_MD_EXPAND_LESS     :: "\ue5ce"   // expand_less (chevron up)
ICON_MD_ARROW_RIGHT     :: "\ue5df"   // arrow_right
ICON_MD_ARROW_LEFT      :: "\ue5de"   // arrow_left
ICON_MD_ARROW_DROP_DOWN :: "\ue5c5"   // arrow_drop_down (filled triangle down ▾)
ICON_MD_ARROW_DROP_UP   :: "\ue5c7"   // arrow_drop_up (filled triangle up ▴)

// CAD / Drafting / Geometry / Level Blocking
ICON_MD_ARCHITECTURE    :: "\uea3b"   // architecture (compass / drafting tool)
ICON_MD_STRAIGHTEN      :: "\ue41c"   // straighten (ruler / measure)
ICON_MD_MEASURING_TAPE  :: "\uf6af"   // measuring_tape (precision CAD tape)
ICON_MD_POLYLINE        :: "\uebbb"   // polyline (vector / CAD path)
ICON_MD_LINE_CURVE      :: "\uf757"   // line_curve (smooth Bezier / Catmull-Rom spline)
ICON_MD_DIAGONAL_LINE   :: "\uf41e"   // diagonal_line (edge selection / chord)
ICON_MD_SHAPE_LINE      :: "\uf8d3"   // shape_line (wireframe / profile sketch)
ICON_MD_SHAPES          :: "\ue602"   // shapes (primitive spawner)
ICON_MD_SQUARE          :: "\ueb36"   // square (polygon face / quad)
ICON_MD_SQUARE_DOT      :: "\uf3b3"   // square_dot (face center / vertex snap)
ICON_MD_CHANGE_HISTORY  :: "\ue86b"   // change_history (triangle / wedge / prism)
ICON_MD_PENTAGON        :: "\ueb50"   // pentagon (polygon shape)
ICON_MD_HEXAGON         :: "\ueb39"   // hexagon (prism / mesh primitive)
ICON_MD_STACK_HEXAGON   :: "\uf41c"   // stack_hexagon (compound hulls / multi-prim)
ICON_MD_CATEGORY        :: "\ue72c"   // category (shapes / primitives)
ICON_MD_MODELING        :: "\uf3aa"   // modeling (3D polygon mesh modeling)
ICON_MD_VIEW_IN_AR      :: "\uefc9"   // view_in_ar (3D cube / volume)
ICON_MD_3D_ROTATION     :: "\ue84d"   // 3d_rotation
ICON_MD_ORBIT           :: "\uf426"   // orbit (quaternion / gimbal / orbital)
ICON_MD_GRID_3X3        :: "\uf015"   // grid_3x3 (3x3 bitset / matrix / array grid)
ICON_MD_GRID_4X4        :: "\uf016"   // grid_4x4 (precision CAD / UV grid)
ICON_MD_JOIN_FULL       :: "\uf84f"   // join_full (CSG union A + B)
ICON_MD_JOIN_LEFT       :: "\ueaf2"   // join_left (CSG subtract A - B)
ICON_MD_JOIN_RIGHT      :: "\ueaea"   // join_right (CSG subtract B - A)
ICON_MD_JOIN_INNER      :: "\ueaf4"   // join_inner (CSG intersect A & B)
ICON_MD_DIFFERENCE      :: "\ueb7d"   // difference (CSG boolean difference)
ICON_MD_MITRE           :: "\uf547"   // mitre (bevel / chamfer corner)
ICON_MD_DESTRUCTION     :: "\uf585"   // destruction (Geo-Mod blast / shatter)
ICON_MD_CUT             :: "\uf08b"   // cut (2-point clip plane slice)
ICON_MD_WAVES           :: "\ue176"   // waves (soft deformer / shockwave ripple)
ICON_MD_BRICK           :: "\uf388"   // brick (architectural prefab / masonry)
ICON_MD_STAIRS          :: "\uf1a9"   // stairs (parametric staircase)
ICON_MD_DRAW            :: "\ue746"   // draw (sketch / profile)
ICON_MD_PAN_TOOL        :: "\ue925"   // pan_tool (hand / pan)
ICON_MD_BACK_HAND       :: "\ue764"   // back_hand (hand pose)
ICON_MD_VIDEOCAM        :: "\ue04b"   // videocam (camera)
ICON_MD_CAMERASWITCH    :: "\uefeb"   // cameraswitch (view switch)
ICON_MD_ADS_CLICK       :: "\ue762"   // ads_click (target / snap point)
ICON_MD_DESELECT        :: "\uebb6"   // deselect

// Log levels (console) & Help / Manual
ICON_MD_INFO          :: "\uf52b"   // info
ICON_MD_WARNING       :: "\uf083"   // warning
ICON_MD_ERROR         :: "\uf8b6"   // error
ICON_MD_HELP          :: "\ue8fd"   // help ('?' circle for toolbar & manual)
ICON_MD_MENU_BOOK     :: "\uea19"   // menu_book (in-engine user manual)

// Actions
ICON_MD_CLOSE         :: "\ue5cd"   // close (clear search)
ICON_MD_OPEN_IN_NEW   :: "\ue89e"   // open_in_new (pop out as floating external window)
ICON_MD_DOCK          :: "\uf2e0"   // dock (re-dock floating window)
ICON_MD_FOLDER_CHECK  :: "\uf3d7"   // folder_check (sample installed by copy)
ICON_MD_LINK          :: "\ue250"   // link (sample installed by symlink)
ICON_MD_SEARCH        :: "\uef7a"   // search (object picker button; also in inspector package)
ICON_MD_PLAY_ARROW    :: "\ue037"   // play_arrow (Simulate resume)
ICON_MD_PLAY_CIRCLE   :: "\ue1c4"   // play_circle (toolbar Simulate button)
ICON_MD_PAUSE         :: "\ue034"   // pause (Simulate pause)
ICON_MD_STOP          :: "\ue047"   // stop (Simulate stop)
ICON_MD_SKIP_NEXT     :: "\ue044"   // skip_next (Simulate step one frame)
ICON_MD_FIRST_PAGE    :: "\ue5dc"   // first_page (jump to the start of a clip)
ICON_MD_LAST_PAGE     :: "\ue5dd"   // last_page (jump to the end of a clip)
ICON_MD_PREV_KEY      :: "\ueac3"   // keyboard_double_arrow_left (previous keyframe)
ICON_MD_NEXT_KEY      :: "\ueac9"   // keyboard_double_arrow_right (next keyframe)
ICON_MD_RECORD        :: "\ue061"   // fiber_manual_record (arm keyframe recording)
ICON_MD_KEYFRAME      :: "\uf51a"   // a keyframe
ICON_MD_VOLUME_UP     :: "\ue050"   // volume_up (sequencer track audible)
ICON_MD_VOLUME_OFF    :: "\ue04f"   // volume_off (sequencer track muted)
ICON_MD_RUN_CONFIG    :: "\ue869"   // run/build config (toolbar Play button)
ICON_MD_CONSTRUCTION  :: "\uea3c"   // construction (toolbar Build & Run with current scene)
ICON_MD_SAVE          :: "\ue161"   // save
ICON_MD_UNDO          :: "\ue166"   // undo
ICON_MD_REDO               :: "\ue15a"   // redo
ICON_MD_ADD                :: "\ue145"   // add
ICON_MD_ADD_CIRCLE_OUTLINE :: "\ue990"   // add_circle_outline
ICON_MD_REMOVE             :: "\ue15b"   // remove (minus / step out)
ICON_MD_ZOOM_IN            :: "\ue8ff"   // zoom_in
ICON_MD_ZOOM_OUT           :: "\ue900"   // zoom_out
ICON_MD_GRID_VIEW          :: "\ue9b0"   // grid_view (2x2 rounded tile grid)
ICON_MD_DELETE             :: "\ue92e"   // delete
ICON_MD_CHECK         :: "\ue668"   // check
ICON_MD_EDIT          :: "\uf097"   // edit
ICON_MD_CONTENT_COPY  :: "\ue14d"   // content_copy
ICON_MD_CONTENT_CUT   :: "\ue14e"   // content_cut
ICON_MD_CONTENT_PASTE :: "\ue14f"   // content_paste
ICON_MD_MORE_HORIZ    :: "\ue5d3"   // more_horiz
ICON_MD_MENU          :: "\ue5d4"   // menu ("..." dropdown / overflow menu)
ICON_MD_LOCK          :: "\ue897"   // lock (inspector pinned to its target)
ICON_MD_LOCK_OPEN     :: "\ue898"   // lock_open (inspector follows the selection)
ICON_MD_SETTINGS      :: "\ue8b8"   // settings
ICON_MD_PALETTE       :: "\ue40a"   // palette (.mat material asset)
ICON_MD_CODE          :: "\ue86f"   // code (.glsl shader asset)
ICON_MD_REFRESH       :: "\ue5d5"   // refresh
ICON_MD_SYNC          :: "\ue627"   // sync
ICON_MD_ACCOUNT_TREE  :: "\ue97a"   // account_tree (node graph; also in app_editor's tween view)
ICON_MD_BOLT          :: "\uea0b"   // bolt (event-driven / zero-idle / VFX)
ICON_MD_DIAMOND       :: "\uead5"   // diamond (Odin delegate / ^Ref pin badge)
ICON_MD_CIRCLE        :: "\uef4a"   // circle (value / copy pin badge)
ICON_MD_RADIO_CHECKED :: "\ue837"   // radio_button_checked
ICON_MD_RADIO_UNCHECKED :: "\ue836" // radio_button_unchecked
ICON_MD_CLOSE_FULLSCREEN :: "\uf1cf" // close_fullscreen (restore window)
ICON_MD_FULLSCREEN    :: "\ue5d0"   // fullscreen
ICON_MD_FULLSCREEN_EXIT :: "\ue5d1" // fullscreen_exit
ICON_MD_CROP_SQUARE   :: "\ue3c6"   // crop_square (maximize window)
ICON_MD_FILTER_NONE   :: "\ue3e0"   // filter_none (restore overlapping squares)
ICON_MD_FUNCTIONS     :: "\ue24a"   // functions (pure math / sigma symbol)
ICON_MD_FUNCTION      :: "\uf866"   // function (f(x) procedure symbol)
ICON_MD_VARIABLES     :: "\uf851"   // variables (x variable symbol)
ICON_MD_VARIABLE_ADD  :: "\uf51e"   // variable_add (add Blueprint variable)
ICON_MD_DATA_OBJECT   :: "\uead3"   // data_object (struct {} symbol)
ICON_MD_DATA_ARRAY    :: "\uead1"   // data_array ([] slice / array symbol)
ICON_MD_DATA_TABLE    :: "\ue99c"   // data_table (DataTable / map symbol)
ICON_MD_VIEW_ARRAY    :: "\ue8ea"   // view_array ([]T slice view symbol)
ICON_MD_STACKS_LAYERS :: "\uf500"   // stacks (dynamic / bounded stack symbol)
ICON_MD_CODE_BLOCKS   :: "\uf84d"   // code_blocks (Odin code block / snippet)
ICON_MD_CHECKLIST     :: "\ue6b1"   // checklist (enum symbol)
ICON_MD_NUMBERS       :: "\ueac7"   // numbers (# integer type symbol)
ICON_MD_PERCENT       :: "\ueb58"   // percent (float / ratio type symbol)
ICON_MD_TEXT_FIELDS   :: "\ue262"   // text_fields (string type symbol)
ICON_MD_TOGGLE_ON     :: "\ue9f6"   // toggle_on (bool type symbol)
ICON_MD_TAG           :: "\ue9ef"   // tag (Gameplay_Tag symbol)
ICON_MD_TOKEN         :: "\uea25"   // token (const / union / token symbol)
ICON_MD_KEY           :: "\ue73c"   // key (keyword / map key symbol)
ICON_MD_ELECTRIC_BOLT :: "\uec1c"   // electric_bolt (@(hot_proc) hot-swap symbol)
ICON_MD_LINE_END_ARROW_NOTCH :: "\uf81c" // line_end_arrow_notch (Exec flow pin)
ICON_MD_LINE_END_DIAMOND     :: "\uf81a" // line_end_diamond (^Ref pointer pin)
ICON_MD_LINE_END_CIRCLE      :: "\uf81b" // line_end_circle (Copy value pin)
ICON_MD_LINE_END_SQUARE      :: "\uf819" // line_end_square (Struct / block pin)
ICON_MD_LINE_START_ARROW     :: "\uf817" // line_start_arrow_notch (Output / return pin)
ICON_MD_GAMEPAD       :: "\ue30f"   // gamepad (input binding / gameplay)
ICON_MD_AUTO_AWESOME  :: "\ue65f"   // auto_awesome (particle / VFX)
ICON_MD_BLUR_ON       :: "\ue3a5"   // blur_on (GPU particle field)
ICON_MD_LINK_OFF      :: "\ue16f"   // link_off (unbind input / delegate)
ICON_MD_CALL_SPLIT    :: "\ue0b6"   // call_split (branch)

// Drawer / Docking / Panel Chrome
ICON_MD_PUSH_PIN          :: "\uf10d"   // push_pin (pin drawer open)
ICON_MD_KEEP              :: "\uf027"   // keep (pinned state)
ICON_MD_UNPIN             :: "\ue6f9"   // unpin / keep_off (unpinned auto-collapse state)
ICON_MD_DOCK_TO_LEFT      :: "\uf7e5"   // dock_to_left (dock CAD rail to left edge)
ICON_MD_DOCK_TO_RIGHT     :: "\uf7e4"   // dock_to_right (dock CAD rail to right edge)
ICON_MD_DOCK_TO_BOTTOM    :: "\uf7e6"   // dock_to_bottom (dock panel to bottom edge)
ICON_MD_LEFT_PANEL_OPEN   :: "\uf716"   // left_panel_open
ICON_MD_LEFT_PANEL_CLOSE  :: "\uf717"   // left_panel_close
ICON_MD_RIGHT_PANEL_OPEN  :: "\uf704"   // right_panel_open
ICON_MD_RIGHT_PANEL_CLOSE :: "\uf705"   // right_panel_close
ICON_MD_RESIZE            :: "\uf707"   // resize (resize drawer / panel)
ICON_MD_RECENTER          :: "\uf4c0"   // recenter (reset floating panel position)
ICON_MD_DRAG_PAN          :: "\uf71e"   // drag_pan (float / move panel)

// Scene view overlays (dock.odin)
ICON_MD_DRAG_INDICATOR :: "\ue945"   // drag_indicator (overlay grip handle, vertical dots)
ICON_MD_DRAG_HANDLE    :: "\ue25d"   // drag_handle (overlay grip handle, horizontal bars)
ICON_MD_OPEN_WITH      :: "\ue89f"   // open_with (move tool)
ICON_MD_ROTATE_RIGHT   :: "\ue41a"   // rotate_right (rotate tool)
ICON_MD_OPEN_IN_FULL   :: "\uf1ce"   // open_in_full (scale tool)
ICON_MD_ARROW_SELECTOR :: "\uf82f"   // arrow_selector_tool (picker tool)
ICON_MD_PUBLIC         :: "\ue80b"   // public/globe (global gizmo space)
ICON_MD_GRID_ON        :: "\uf015"   // grid_on (grid settings overlay)
ICON_MD_SNAP           :: "\uea49"   // square_foot (snap settings)
ICON_MD_TRIP_ORIGIN    :: "\ue57b"   // trip_origin (gizmo at active pivot)
ICON_MD_CENTER_FOCUS   :: "\ue3dc"   // filter_center_focus (gizmo at selection center)

// Components / Rig / Audio / VFX / AI / Diagnostics (usable inline in default UI font & 3D scene gizmos)
ICON_MD_LIGHTBULB         :: "\ue90f" // lightbulb (PointLight / quick tip)
ICON_MD_WB_SUNNY          :: "\ue430" // wb_sunny (DirectionalLight / sky)
ICON_MD_FLASHLIGHT_ON     :: "\uf00b" // flashlight_on (SpotLight)
ICON_MD_SPEAKER           :: "\ue32d" // speaker (AudioSource)
ICON_MD_GRAPHIC_EQ        :: "\ue1b8" // graphic_eq (audio mixer / DSP)
ICON_MD_SPATIAL_AUDIO     :: "\uebeb" // spatial_audio (3D spatial audio)
ICON_MD_SKELETON          :: "\uf899" // skeleton (ControlRig / bone hierarchy)
ICON_MD_DIRECTIONS_RUN    :: "\ue566" // directions_run (Humanoid / character controller)
ICON_MD_ACCESSIBILITY_NEW :: "\ue92c" // accessibility_new (IK pose / rig target)
ICON_MD_PSYCHOLOGY        :: "\uea4a" // psychology (AI brain / behavior)
ICON_MD_SMART_TOY         :: "\uf06c" // smart_toy (NavMeshAgent / agent)
ICON_MD_ROUTE             :: "\ueacd" // route (NavMesh / spline route)
ICON_MD_EXPLORE           :: "\ue87a" // explore (compass / world nav)
ICON_MD_RADAR             :: "\uf04e" // radar (sensor / sweep cast)
ICON_MD_MEMORY            :: "\ue322" // memory (allocator / profiler / RAM Vault)
ICON_MD_TERMINAL          :: "\ueb8e" // terminal (CLI / Odin build)
ICON_MD_BUG_REPORT        :: "\ue868" // bug_report (debugger / sandbox trap)
ICON_MD_BUILD             :: "\uf8cd" // build (wrench / build tools)
ICON_MD_HANDYMAN          :: "\uf10b" // handyman (quick-fix tools)
ICON_MD_BRUSH             :: "\ue3ae" // brush (CSG / paint brush)
ICON_MD_FORMAT_PAINT      :: "\ue243" // format_paint (material painter)
ICON_MD_TEXTURE           :: "\ue421" // texture (texture asset)
ICON_MD_WATER             :: "\uf084" // water (fluid / ripple)
ICON_MD_AIR               :: "\uefd8" // air (wind zone)
ICON_MD_FIRE              :: "\uef55" // local_fire_department (fire / thruster VFX)
ICON_MD_SHIELD            :: "\ue9e0" // shield (collision / defense)
ICON_MD_GPP_MAYBE         :: "\uf014" // gpp_maybe (unsafe / sandbox warning)
ICON_MD_ROCKET_LAUNCH     :: "\ueb9b" // rocket_launch (launch / simulation)
ICON_MD_SCHEMA            :: "\ue4fd" // schema (Blueprint / state schema)
ICON_MD_MEDIATION         :: "\uefa7" // mediation (event / delegate bus)
ICON_MD_SCIENCE           :: "\uea4b" // science (sandbox / experimental)

// Windows
ICON_MD_LANDSCAPE      :: "\ue564" // landscape (Scene)
ICON_MD_SPORTS_ESPORTS :: "\uea28" // sports_esports (Game)
ICON_MD_TUNE           :: "\ue429" // tune (Inspector)
ICON_MD_LIST_ALT       :: "\ue677" // list_alt (Console: a log list)
ICON_MD_RECEIPT_LONG   :: "\uef6e" // receipt_long (Output)
ICON_MD_HISTORY        :: "\ue8b3" // history (History)
ICON_MD_ANIMATION      :: "\ue71c" // animation (Animation)
ICON_MD_HUB            :: "\ue9f4" // hub (Playable Graph)
ICON_MD_VIEW_TIMELINE  :: "\ueb85" // view_timeline (Sequencer)
ICON_MD_SHOW_CHART     :: "\ue6e1" // show_chart (Tween Graph)
ICON_MD_EXTENSION      :: "\ue87b" // extension (plugin windows without an icon of their own)
ICON_MD_CROP           :: "\ue3be" // crop (Sprite Editor)
ICON_MD_CROP_FREE      :: "\ue3c2" // crop_free (Handles tool)
ICON_MD_KEYBOARD       :: "\ue312" // keyboard (Input Debug)
ICON_MD_SCREEN_ROTATION :: "\ue1c1" // screen_rotation (Game view size flip)

// The built-in views' window titles: icon, name, and the name again after
// ###. imgui hashes only the text after ### and saves settings under it, so
// the id is the plain name it always was and saved layouts carry over.
// Every place that names a window (Begin, the dock layout, focus requests)
// uses these.
// Note: TITLE_SCENE was originally called "Scene" (" Scene###Scene"). Renamed to
// "Scene3D" to clearly distinguish the 3D scene viewport window from "Scene 2D"
// and from `.scene` level assets. Keeping "###Scene" preserves saved imgui.ini layouts.
TITLE_SCENE             :: ICON_MD_LANDSCAPE + " Scene3D###Scene"
TITLE_SCENE_2D          :: ICON_MD_GRID_4X4 + " Scene 2D###Scene 2D"
TITLE_GAME              :: ICON_MD_SPORTS_ESPORTS + " Game###Game"
TITLE_CONSOLE           :: ICON_MD_LIST_ALT + " Console###Console"
TITLE_OUTPUT            :: ICON_MD_RECEIPT_LONG + " Output###Output"
TITLE_HISTORY           :: ICON_MD_HISTORY + " History###History"
TITLE_ANIMATION         :: ICON_MD_ANIMATION + " Animation###Animation"
TITLE_PLAYABLE_GRAPH    :: ICON_MD_HUB + " Playable Graph###Playable Graph"
TITLE_INPUT_DEBUG       :: ICON_MD_KEYBOARD + " Input Debug###Input Debug"

