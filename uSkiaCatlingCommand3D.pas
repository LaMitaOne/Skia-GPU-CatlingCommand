{*******************************************************************************
  TSkiaCatlingCommand3D v0.72 (Skia4Delphi + OpenGL 4.3 Compute Shader Hybrid)
********************************************************************************
  Real-time 3D voxel falling-sand RTS ("Catling Command") rendered inside an
  FMX Skia4Delphi control (TSkiaCustomThreadedBase derivative), visually
  inspired by the glowing, soft-particle look of Yutani C.H.A.O.S.
  The whole simulation lives on the GPU. A dedicated offscreen OpenGL 4.3
  Core context is created inside the background render thread and drives
  the compute passes of the fixed 25 Hz tick:
    1. COMMANDS  - applies brush strokes, clear commands and seeded arena
                   generation (bases, silos, hills, lakes/fords, trees).
    2. UNITS     - applies one-shot voxel stamps (team debris cubes, wreck
                   debris, mortar payload balls, debris clears) and marks
                   their 8x8x8 occupancy cells.
    3. DETONATE  - 3D sphere explosions (Nitro / gunpowder / shells) with
                   integrity damage, ignition and knockback velocity.
    4. PLAN      - per-voxel movement intents + atomic destination claims
                   (powders, collapsed rubble and loose team armor slide
                   into all 8 diagonal directions -> real 3D cones; liquids
                   displace by density; gases rise).
    5. PHYSICS   - resolves the claims into the ping-pong voxel SSBO and runs
                   the receiver-side reaction table for all materials,
                   including bottom-supported statics for Wall and Wood.
    6. RENDER    - per-pixel 3D DDA voxel raymarcher with soft round particle
                   splats, translucency with depth absorption, desert sun,
                   short shadows, edge AO, procedural 3D SDF units/silos,
                   two-stage laser beams, track marks and flat dust veils.
  The finished frame is wrapped zero-overhead via TSkImage.MakeFromRaster
  (GL_BGRA -> BGRA8888, async ping-pong PBO readback) and composited onto the
  Skia canvas together with a clickable, dockable sidebar (left or right),
  transparent material-coloured minimap and status overlay.
  World: twenty-three presets from 64x48x64 up to 2048x48x2048 (every
  axis a multiple of 8, two tall cubic compact sizes 96x96x96 /
  128x128x128, and a 16:9-like rectangular family up to 512x64x288) in a
  ping-pong SSBO (one uint32 per voxel: material | life | velocity |
  tap-spawn | integrity), dispatched in 3D workgroups of
  local_size 4x4x4. Buffers are reallocated per active preset (Int64 /
  NativeInt sizes with glGetError OOM fallback), uGridDim passes the active
  bounds, and the ground line stays low (Y = 18..22 at Y = 48 / Y = 24..28
  at Y = 64).
  RTS features: full unit list (sukTank, sukSoldier / Catling, sukHeli)
  with unified direct control via FControlledUnitIdx (F / Control button
  cycles the camera exterior -> interior -> off, Esc returns to RTS),
  destructible rocket silos, dynamic arena water
  level (BaseH - 2), open sand-castle base walls, seeded rolling topography
  around a one-third-height baseline with biome crusts (desert / grassland
  / night), seed-driven winding roads, valley lakes, dry-ground trees, the
  dig tool (hide hole / tunnel), the FX SSBO (binding 11) for track marks
  (96) and dust (32), drifting puff clouds and a coarse fog-of-war grid
  (binding 12).
  Controls:
    - Left mouse  : paint selected material (cursor sphere shown), fire
                    mortar in Mortar mode, fire rocket in Heli mode, box /
                    click select when Select is armed, click (hole) or drag
                    (tunnel) in Dig mode.
    - Right / middle mouse drag : orbit 3D camera (yaw / pitch).
    - Right click : quick move / attack order in Build/RTS; cancels Dig mode.
    - Mouse wheel : zoom (0.12..14.0) or scroll the open world size list.
    - WASD / Arrows : pan camera (or steer controlled unit / Heli mode).
    - Q / E       : camera height (or heli altitude / catling special & dig).
    - F / Esc     : toggle direct control on selected unit / exit or deselect.
    - F1..F4      : Build/RTS, Mortar, Heli, Only Build. Home resets view.
  Author:  Lara Miriam Tamy Reschke
  License: Apache 2.0
  SPDX-License-Identifier: Apache-2.0
*******************************************************************************}

unit uSkiaCatlingCommand3D;
{$Q-}
{$R-}

interface

uses
  System.SysUtils, System.Types, System.Classes, System.Math, System.UITypes,  System.Diagnostics,
  System.IOUtils, System.Generics.Collections, System.JSON, System.ZLib,
  System.NetEncoding, System.SyncObjs, Winapi.Windows, Winapi.ShellAPI,
  FMX.Types, FMX.Controls, FMX.Forms, FMX.Skia, FMX.Dialogs, System.Skia,
  Yutani.MeshLoader, uSkiaCustomThreadedBase, uSkiaCatlingCommand3DShaders,
  uSkiaCatlingCommandGame, uOpenRAMapLoader;

const
  { World size presets - every axis a multiple of 8. The ACTIVE size is a
    runtime uniform (uGridDim in the shaders) instead of fixed constants;
    the voxel / plan / claim SSBOs are allocated for the ACTIVE preset and
    cleanly reallocated (Int64/NativeInt sizes) whenever the preset changes,
    so a 2048-wide world only ever occupies memory while it is actually
    selected. All dispatches stay true 3D workgroup dispatches (dim div 4,
    no 1D limit is ever hit: 2048/4 = 512 groups per axis, and 512^3 total
    groups is far above the 65535 limit ONLY in the Y dimension - X/Z are
    separate limits of 2^31-1, so even 2048-wide worlds dispatch fine).
    The flat (Y = 48) and normal (Y = 64) families keep the ground line low
    (Y = 18..22 / Y = 24..28) so no unnecessarily thick sand block forms.
    The appended rectangular family keeps a compact or 16:9-like footprint
    (64x48x64 up to 512x64x288) for wide shallow battlefields. }
  WORLD_PRESETS: array[0..22, 0..2] of Integer = ((64, 48, 64),       // 0: tiny square / integrated GPU
    (96, 48, 64),       // 1: compact 3:2 rectangle
    (96, 48, 96),       // 2: compact / integrated GPU
    (96, 96, 96),       // 3: tall cubic compact
    (128, 48, 72),      // 4: 16:9 rectangle
    (128, 48, 128),     // 5: standard flat
    (128, 96, 128),     // 6: tall standard
    (128, 128, 128),    // 7: tall cubic standard
    (192, 48, 112),     // 8: 16:9 rectangle
    (192, 48, 192),     // 9: medium flat
    (256, 48, 144),     // 10: 16:9 rectangle
    (256, 64, 256),     // 11: large
    (384, 48, 216),     // 12: 16:9 rectangle
    (384, 48, 384),     // 13: very large flat
    (512, 64, 288),     // 14: 16:9 rectangle / RTX
    (512, 64, 512),     // 15: huge / RTX
    (768, 48, 768),     // 16: ultra flat / RTX
    (768, 64, 768),     // 17: ultra / RTX
    (1024, 48, 1024),   // 18: max flat / RTX
    (1024, 64, 1024),   // 19: max / RTX
    (1280, 48, 1280),   // 20: test 78.6M / RTX
    (1536, 48, 1536),   // 21: test 113.2M / RTX
    (2048, 48, 2048));  // 22: test 201.3M / RTX
  WORLD_PRESET_COUNT = 23;
  DEFAULT_GRID_PRESET = 2;



  { Fixed physics tick: the cell simulation runs decoupled from the render
    rate (25 Hz), camera and rendering stay free. }
  TICK_HZ = 25;
  TICK_INTERVAL = 1.0 / TICK_HZ;
  MAX_TICKS_PER_FRAME = 4;
  { Command buffer (8 uints per command, see SRC_COMMANDS). The seeded
    arena builds inside ~500 commands; an imported OpenRA map streams its
    terrain as run-length box commands, so 4096 slots keep a full import
    (terrain runs + cliff skirts + base structures + actor props) inside
    one rebuild. The pass evaluates every command for every voxel once per
    rebuild, and AddCmd drops anything past the budget silently. }
  MAX_COMMANDS = 4096;
  CMD_FIELD_COUNT = 8;
  CMD_SPHERE = 1;
  CMD_CLEAR = 2;
  CMD_BOX = 3;
  CMD_SHELL = 4;
  CMD_TOPO = 5;
  CMD_CARVE = 6;   // hard box clear through solids (dam-breach valley cut)

  { Blast queue: [0] = count, then voxelIdx, radius*4, force triples }
  BLAST_QUEUE_MAX = 16;
  BLAST_QUEUE_UINTS = 64;
  { CPU blast queue of the game layer (mortar / rockets / shells) }
  MAX_CPU_BLASTS = 48;
  { Unit voxel stamps (clear + write records of 4 uints) }
  MAX_UNIT_STAMPS = 8192;
  { SDF unit render buffer - one record of 15 floats per unit: pos xyz,
    heading, kind + flags, cat state / heli pitch, turret yaw, shudder,
    laser vis timer, laser target xyz, terrain pitch, terrain roll,
    normalized HP fraction (alive voxels / spawn voxels; silos pin 1.0).
    The two ROCKET SILOS ride along as extra records (kindflags bit 5)
    while they stand - uploaded every render frame after the CPU
    prefilter. kindflags bit 6 marks a SELECTED player unit (the ground
    selection ring of SRC_RENDER). The capacity covers the full symmetric
    per-side cap (2000 units) plus the two silo records. }
  MAX_SDF_UNITS = 2002;
  SDF_UNIT_FLOATS = 15;
  { Active projectile trail buffer (binding 15) - one record of 8 floats
    per live projectile of the game layer: position xyz, velocity xyz
    (voxels/s), kind + team (0 mortar, 1 rocket, 2 shell +8 enemy), age
    (seconds since launch) and payload id. SRC_RENDER composites the
    soft volumetric fire trail from these records. }
  MAX_PROJ_TRAILS = 48;
  PROJ_TRAIL_FLOATS = 8;
  { Hybrid SDF tree canopy buffer (binding 13) - one record of 8 floats
    per tree anchor: X, Y, Z, crown radius, trunk height, sway phase,
    palm flag, spare (mirrors TSBXTree of the game layer). }
  MAX_TREES = 64;
  TREE_FLOATS = 8;
  { Brick occupancy (binding 14): one uint per 4x4x4-voxel brick. The
    PLAN / PHYSICS passes keep it awake around moving cells; SRC_RENDER
    skips empty air bricks in a single read during the DDA. }
  BRICK_OCC_BINDING = 14;
  { Optional local .glb soldier models (SRC_MODELS): the per-side point
    clouds (side 0 = models\toon_cat_free.glb, side 1 = models\Rat.glb)
    live in the ModelPts SSBO (binding 16, 8 floats per point: x, y, z,
    r, g, b, a, spare); the per-unit transforms of every living
    sukSoldier of a modelled side ride the ModelXf SSBO (binding 17,
    16 floats per record). The pass splats the points depth-tested
    against the voxel terrain after SRC_RENDER wrote the image. }
  MAX_MODEL_PTS = 12000;         // point budget per side (decimated above)
  MODEL_PT_FLOATS = 8;
  MAX_MODEL_UNITS = 2000;       // living modelled soldiers per frame
  MODEL_XF_FLOATS = 16;
  MODEL_PT_BINDING = 16;
  MODEL_XF_BINDING = 17;
  { Grounded contact shadows (SRC_SHADOWS): one record of 8 floats per
    living unit (X, Z, ground-surface Y, AGL, footprint radius, kind,
    spare, spare) rides the ShadowBuf SSBO (binding 18); the pass blends
    a soft dark ellipse onto the terrain surface under each unit before
    the model splats draw. The capacity mirrors the SDF unit buffer so
    every unit of the full symmetric per-side cap keeps its shadow. }
  MAX_SHADOW_RECS = 2002;
  SHADOW_REC_FLOATS = 8;
  SHADOW_BINDING = 18;
  { Render scale while the camera moves: 0.75x per axis strictly during
    active orbit / pan / wheel zoom, returning to 1.0x at rest. }
  CAMERA_MOVE_SCALE = 0.75;
  { Dam-breach arena: roughly one in four random seeds builds the dam
    layout (deep lower valley + elevated reservoir behind a destructible
    retaining wall; DamWaterY = BaseH + 10). }
  DAM_CHANCE_MOD = 4;
  DAM_WATER_DY = 10;
  { FX render buffer (binding 11) - the track marks (96 records of 7
    floats: X, Z, DirX, DirZ, Width, Age, MaxAge) and the flat dust puffs
    (32 records of 7 floats: X, Y, Z, Radius, Age, MaxAge, pad) of the game
    layer ring buffers, each prefixed by their live count. Pure render
    data for SRC_RENDER (soft MAT_SAND darkening + warm sand veils). }
  FX_TRACK_MAX = 96;
  FX_DUST_MAX = 32;
  FX_REC_FLOATS = 7;
  FX_DUST_BASE = 2 + FX_TRACK_MAX * FX_REC_FLOATS;       // = 674
  FX_FLOATS = FX_DUST_BASE + FX_DUST_MAX * FX_REC_FLOATS; // = 898

  { Fog of war: one visibility cell covers FOG_CELL x FOG_CELL voxels of
    the ground plane; friendly units sight their surroundings at the
    per-kind radius (voxels). }
  FOG_CELL = 4;
  SIGHT_TANK = 22;
  SIGHT_SOLDIER = 18;
  SIGHT_HELI = 30;
  { Pick result: 8 floats (mode, voxelIdx, hit xyz, normal xyz) }
  PICK_DATA_FLOATS = 8;
  PICK_DATA_BYTES = PICK_DATA_FLOATS * 4;
  { World-space box of the simulation (mirror of the shader constants) }
  BOX_MIN_X = -0.60;
  BOX_MIN_Y = -0.50;
  BOX_MIN_Z = -0.60;
  BOX_MAX_X = 0.60;
  BOX_MAX_Y = 0.50;
  BOX_MAX_Z = 0.60;
  VOXEL_WORLD = 0.0125;
  { Camera }
  CAMERA_FOV_Y = 52 * PI / 180.0;
  { Toolbar button ids }
  BTN_BRUSH_MINUS = 100;
  BTN_BRUSH_PLUS = 101;
  BTN_RESET = 102;
  BTN_DOCK_SWITCH = 107;
  BTN_MODE_FIRST = 109;    // 109..112 -> Build/RTS, Mortar, Heli, Only Build
  BTN_SPAWN_TANK = 113;
  BTN_SPAWN_SOLDIER = 114;
  BTN_SELECT_SHOOT = 115;  // combined RTS Select / Shoot command tool
  { BTN_SPAWN_HELI sits on its OWN id 133, safely outside the world-size
    range 116..131 - see the uniqueness table below. }
  BTN_SPAWN_HELI = 133;    // "Heli +" - a new heli over the base
  BTN_CONTROL_UNIT = 135;  // take over the selected unit (like hotkey F)
  { Compact "Dig" button directly NEXT to Select - issues the dig order
    (CatState = 1 + the 1:1 sand heap behind the digger) to the selected
    catlings, or sets the dig target on the next field click. }
  BTN_DIG = 134;           // "Dig" - shovel order for catlings
  { The Mortar mode button sits DIRECTLY ABOVE the charge row as a small
    group with a shared frame - the charge ids neighbour it tightly. }
  BTN_MORTAR_GROUP = 132; // mortar button of the charge group
  BTN_WORLD_FIRST = 116;   // 116..131 -> the sixteen world size presets
  BTN_WORLD_LAST = 131;
  BTN_WORLD_COMBO = 130;  // closed combo row INSIDE the preset id range
  { "Unit Control" group header above the spawn row - switches to the
    selection tool in Build mode so the next click selects units. }
  BTN_UNIT_CONTROL = 136;
  BTN_CHARGE_FIRST = 140;   // 140..145 -> mortar charges (Blast..Nitro)
  BTN_CHARGE_COUNT = 6;
  { Settings tab controls (page 2 of the right-hand PageControl) - the ids
    sit above every other range so the shared ToolbarClicked switch stays
    unambiguous. }
  BTN_PAGE_PLAY = 150;            // PageControl tab 1 header "Play"
  BTN_PAGE_BUILD = 149;           // PageControl tab 2 header "Build"
  BTN_PAGE_SETTINGS = 151;        // PageControl tab 3 header "Settings"
  BTN_PROP_FIRST = 2000;          // visible rows of the Build prop browser
  BUILD_VISIBLE_ROWS = 28;
  BTN_SET_INVX = 152;             // invert orbit drag X
  BTN_SET_INVY = 153;             // invert orbit drag Y
  BTN_SET_INVWHEEL = 154;         // invert wheel zoom
  BTN_SET_CLOUDS = 155;           // show drifting cloud puffs
  BTN_SET_FOW = 156;              // enable fog of war
  BTN_SET_TOD_MINUS = 157;        // time of day -0.5h
  BTN_SET_TOD_PLUS = 158;         // time of day +0.5h
  BTN_SET_TOD_MORNING = 159;      // preset 8.0h
  BTN_SET_TOD_DAY = 160;          // preset 13.0h
  BTN_SET_TOD_EVENING = 161;      // preset 18.5h
  BTN_SET_TOD_NIGHT = 162;        // preset 23.0h
  BTN_SET_CAMSPEED_MINUS = 163;   // camera speed -0.2
  BTN_SET_CAMSPEED_PLUS = 164;    // camera speed +0.2
  BTN_SET_STYLE_VOXEL = 165;      // render style 0: classic voxel
  BTN_SET_STYLE_BRICK = 166;      // render style 1: brick studs
  BTN_SET_STYLE_CLAY = 167;       // render style 2: clay smoothing
  BTN_SET_WEATHER_AUTO = 168;     // weather auto (from biome)
  BTN_SET_WEATHER_CLEAR = 169;    // weather clear
  BTN_SET_WEATHER_RAIN = 170;     // weather rain
  BTN_SET_WEATHER_SNOW = 171;     // weather snow
  { FPS selector cells of the Settings tab: 30 / 45 / 60 / 90 / 120 / 240.
    FpsCap 0 would mean unlimited, but the UI always pins one of the six. }
  BTN_SET_FPS_30 = 172;          // render rate cap 30 fps
  BTN_SET_FPS_45 = 173;          // render rate cap 45 fps
  BTN_SET_FPS_60 = 174;          // render rate cap 60 fps
  BTN_SET_FPS_90 = 175;          // render rate cap 90 fps
  BTN_SET_FPS_120 = 176;         // render rate cap 120 fps
  BTN_SET_FPS_240 = 177;         // render rate cap 240 fps
  BTN_SET_FPS_FIRST = 172;       // id span of the six fps cells
  BTN_SET_FPS_LAST = 177;
  { Info / FPS banner toggle of the Settings tab: the top banner (grid size,
    FPS, mode + direct-control status) is hidden by default and only drawn
    while this toggle is on; hidden, its rect stops blocking field clicks. }
  BTN_SET_INFOPANEL = 178;       // show / hide the info + FPS banner
  { OpenRA map import: the Play toolbar button cycles through the maps of
    the OpenRAMaps folder; the Settings tab carries its own map loading
    row plus the download link row directly above it. }
  BTN_LOAD_OPENRA = 180;          // Play toolbar: cycle + import next map
  BTN_SET_DOWNLOAD_OPENRA = 181;  // Settings: open https://resource.openra.net/maps/
  BTN_SET_LOAD_OPENRA = 182;      // Settings: cycle + import next map
  { Symmetric per-side unit cap stepper of the Settings tab: [-] / [+] walk
    the preset ladder UNIT_CAP_VALUES, the centered label between the two
    buttons shows the active value ("Units/Side %d"). Both armies (player
    spawn buttons and enemy AI reinforcements) share this single limit. }
  BTN_SET_MAXUNITS_MINUS = 183;   // units-per-side cap one preset down
  BTN_SET_MAXUNITS_PLUS = 184;    // units-per-side cap one preset up
  { Fullscreen toggle of the Settings tab: flips the host form between
    windowed and borderless full-screen (via OnFullscreenToggle so the
    control stays decoupled from uMainForm; without a handler the control
    switches its own parent form). }
  BTN_SET_FULLSCREEN = 185;       // toggle the parent form fullscreen state
  BTN_SET_CLOSE = 198;            // close the host form from Settings
  { Internal render resolution stepper of the Settings tab: [-] / [+] walk
    RENDER_RES_PRESETS without wrapping, the centered label between the two
    buttons shows the preset. The 3D passes (raymarch, shadows, model splats)
    run at that size while the Skia overlays stay at widget size. }
  BTN_SET_RENDERRES_MINUS = 196;  // render resolution one preset down
  BTN_SET_RENDERRES_PLUS = 197;   // render resolution one preset up
  { Build tab map + prop persistence: Save exports the live voxel grid and
    every alive placed prop as one zlib+base64 JSON file, Load restores it. }
  BTN_SET_SAVE = 186;             // Build tab: export map + props (JSON)
  BTN_SET_LOAD = 187;             // Build tab: import map + props (JSON)
  { Bottom-centre prop bar slots (Build tab placement + selection actions).
    The slot list maps sequentially onto these ids; 193..195 stay open for
    future batch actions (e.g. a Landing Pad). }
  BTN_PROPBAR_FIRST = 188;        // first prop bar slot id
  BTN_PROPBAR_LAST = 195;         // last reserved prop bar slot id
  FPS_CAP_VALUES: array[0..5] of Integer = (30, 45, 60, 90, 120, 240);
  { Preset ladder of the symmetric per-side unit cap (default 256). The
    stepper resolves the current value to the nearest preset and moves one
    slot; TSandboxGame.SetMaxUnitsPerSide clamps into 100..1000. }
  UNIT_CAP_VALUES: array[0..5] of Integer = (100, 200, 256, 500, 750, 1000);
  { Internal render resolution ladder (Settings tab stepper, default index 3
    = 1280x720): the raymarch, shadow and model passes run at this size,
    clamped against GL_MAX_TEXTURE_SIZE of the offscreen context, and the
    finished frame is scaled into the widget on composite. All entries share
    the 16:9 aspect so the camera tan-FOV pair follows the target size. }
  RENDER_RES_COUNT = 9;
  RENDER_RES_DEFAULT = 3;
  RENDER_RES_PRESETS: array[0..RENDER_RES_COUNT - 1, 0..1] of Integer = ((640, 360),
    (800, 450), (960, 540), (1280, 720), (1360, 768), (1600, 900),
    (1920, 1080), (2560, 1440), (3840, 2160));
  { Bytes per voxel of the ping-pong voxel SSBOs (one uint32: material |
    life | velocity | tap-spawn | integrity) - the save / load readback and
    upload size the whole grid through this element size. }
  VOXEL_ELEM_SIZE = 4;
  { Cached prop point clouds: every unique .glb the Build tab places occupies
    one slot of MAX_MODEL_PTS points inside the shared ModelPts SSBO (behind
    the two side models at slots 0 / 1). A round-robin allocator replaces
    the least recently filled slot when more unique models are used. }
  PROP_CLOUD_SLOTS = 32;
  { Prop cloud normalization: the largest horizontal extent maps to
    PROP_TARGET_EXTENT voxels and the height stays proportional but capped,
    so any authored model unit lands at a placeable building footprint. }
  PROP_TARGET_EXTENT = 7.0;
  PROP_MAX_HEIGHT = 18.0;
  { Upper bound of alive placed props (the transform record buffer caps the
    render anyway; the export only lists alive entries). }
  MAX_PLACED_PROPS = 256;
  { BUTTON ID UNIQUENESS TABLE (verified - no duplicate ids anywhere):
      0..16        17 material buttons (ID = index into MATERIAL_BUTTONS)
      100 BTN_BRUSH_MINUS, 101 BTN_BRUSH_PLUS, 102 BTN_RESET
      107 BTN_DOCK_SWITCH
      109..112     mode buttons (BTN_MODE_FIRST..+3; the Heli slot 111 has
                   no sidebar button - its cockpit view rides the Direct
                   Control camera cycle, F3 still switches the mode)
      113 BTN_SPAWN_TANK, 114 BTN_SPAWN_SOLDIER
      115 BTN_SELECT_SHOOT, 132 BTN_MORTAR_GROUP, 135 BTN_CONTROL_UNIT
      116..129, 131 world presets (BTN_WORLD_FIRST..BTN_WORLD_LAST)
      130 BTN_WORLD_COMBO (label row between the two stepper ids)
      133 BTN_SPAWN_HELI, 134 BTN_DIG
      140..145     6 mortar charges (BTN_CHARGE_FIRST..+5)
      150..178     Settings tab controls (pages, toggles, presets, +/-,
                    style + weather selector buttons, info panel toggle)
      180          BTN_LOAD_OPENRA (Play toolbar map import)
      181..182     BTN_SET_DOWNLOAD_OPENRA / BTN_SET_LOAD_OPENRA
                   (Settings tab OpenRA rows)
      183..184     BTN_SET_MAXUNITS_MINUS / BTN_SET_MAXUNITS_PLUS
                   (Settings tab units-per-side stepper)
      185          BTN_SET_FULLSCREEN (Settings tab fullscreen toggle)
      186..187     BTN_SET_SAVE / BTN_SET_LOAD (Build tab map + prop files)
      188..195     BTN_PROPBAR_FIRST..BTN_PROPBAR_LAST
                   (bottom prop bar: 188 Rotate, 189 Place, 190 Abort,
                   191 Repair, 192 Destroy, 193..195 reserved)
      196..197     BTN_SET_RENDERRES_MINUS / BTN_SET_RENDERRES_PLUS
                   (Settings tab render resolution stepper)
      198          BTN_SET_CLOSE (Settings tab close)
      200..211     bottom command bar buttons (BTN_CMD_MOVE..BTN_CMD_HOVER)
      1000+i       rows of the open world combo dropdown
    ComputeToolbar, HitTestToolbar, ToolbarClicked and DrawHUD all share
    exactly these values. }

  { ---- bottom-centre unit command bar ----------------------------------------
    Context-sensitive command buttons of the current selection, centred in
    the free play field above the bottom edge. Pick-mode buttons (Move,
    Dig, Tunnel, Trap, Mortar, Attack, Acid) ARM a pick mode - the next
    field click issues the order at the 3D pick and Esc / a right click
    cancels; the remaining buttons fire immediately. }
  BTN_CMD_MOVE = 200;      // pick: move the selection to the clicked ground
  BTN_CMD_STOP = 201;      // immediate: drop every order of the selection
  BTN_CMD_CONTROL = 202;   // immediate: take over / release direct control
  BTN_CMD_CLEAR = 203;     // immediate: clear the selection
  BTN_CMD_DIG = 204;       // pick: plain dig pit at the clicked ground
  BTN_CMD_TUNNEL = 205;    // pick (drag): carve a tunnel along the drag line
  BTN_CMD_TRAP = 206;      // pick: hide-hole trap, catling rests in cover
  BTN_CMD_ACID = 207;      // pick: acid hairball volley at the clicked spot
  BTN_CMD_MORTAR = 208;    // pick: player mortar shell at the clicked ground
  BTN_CMD_HOLD = 209;      // immediate: tanks hold position (keep firing)
  BTN_CMD_ATTACK = 210;    // pick: attack the clicked unit / ground point
  BTN_CMD_HOVER = 211;     // immediate: helis hover at their current spot
  CMD_BAR_BTN_MAX = 12;   // fixed button slots of the layout record

type
  { Game modes of the sidebar / F1..F4. sbmOnlyBuild disables the enemy AI,
    the enemy spawns and all enemy fire - a calm sandbox for building and
    physics testing (the player keeps every building tool). sbmDig is the
    DIG TOOL target mode - armed by the Dig button, it stays active (and
    the button stays highlighted) until a hide-hole / tunnel order was set
    or Esc / a right click cancels it. It has no mode button in the mode
    row (F1..F4 keep their slots) and its ordinal sits BEHIND the four
    UI modes on purpose. }
  TSandboxMode = (sbmBuild, sbmMortar, sbmHeli, sbmOnlyBuild, sbmDig);
  { NOTE: TSbxUnitKind (sukTank / sukSoldier) is declared in uSkiaCatlingCommandoGame and used from there. }

  { 3D scene presets (also reachable from code via LoadPreset) - the Arena is the single battle field preset. }

  TPowder3DPreset = (pdArena);
  { Simple 3D vector used for the orbit camera }

  TVec3 = record
    X, Y, Z: Single;
  end;
  {$SCOPEDENUMS ON}

  TMaterialType = (mtEmpty, mtSand, mtWater, mtWall, mtWood, mtFire, mtPowder, mtNitro, mtTap, mtEraser, mtOil, mtLava, mtSteam, mtAcid, mtSalt, mtPlant, mtIce,
    { sandbox battle: unit armor clusters (player cyan / enemy red) }
    mtArmorP, mtArmorE,
    { cohesive subsoil of the generated terrain }
    mtSoil,
    { slow-settling physical snow that melts into water on heat }
    mtSnow);
  {$SCOPEDENUMS OFF}

  { Toolbar button kinds for layout + hit-testing (used on both threads).
    bkDig = the compact shovel button next to Select; bkPage = a PageControl
    tab header; bkSetting = a Settings page row / toggle / preset;
    bkOpenRA = the OpenRA map import button of the Play toolbar. }

  TPowderButtonKind = (bkMaterial, bkDock, bkBrushMinus, bkBrushPlus, bkReset, bkWorld, bkMode, bkSpawn, bkSelect, bkDig, bkCharge, bkMortarGroup, bkControl, bkUnitControl, bkPage, bkSetting, bkOpenRA);

  TPowderButton = record
    Kind: TPowderButtonKind;
    ID: Integer;
    Rect: TRectF;
  end;

  TPowderToolbar = record
    { 1 dock + 17 materials + 2 brush + 1 reset + 1 select + 1 dig + 1 world
      combo + 4 modes + 1 mortar group + 6 charges + 1 unit control
      + 3 spawns + 1 control + 1 OpenRA map import
      = 42 buttons of the Play page (the Settings page uses the 3 shared tab
      headers plus its own setting rows incl. the two OpenRA rows and the
      render resolution stepper). The array keeps
      generous slack so future rows never overflow. }
    Buttons: array[0..71] of TPowderButton;
    Count: Integer;
    BarRect: TRectF;
    { Common frame rect of the mortar + charge group }
    GroupRect: TRectF;
    { PageControl tab strip of the right-hand panel: two tabs ("Play" /
      "Settings"), ready for dedicated "Build" / "Sandbox" tabs later. }
    TabPlay, TabBuild, TabSettings: TRectF;
    { Active page (0 = Play, 1 = Settings, 2 = Build); content below strip. }
    Page: Integer;
    ShowLabels: Boolean;
  end;
  { One button of the bottom-centre unit command bar. }

  TCmdBarButton = record
    ID: Integer;      // BTN_CMD_* id
    Caption: string;  // short label drawn centred in the rect
    Rect: TRectF;     // screen rect of the button inside the bar
    Dim: Boolean;     // action currently unavailable (grey caption)
  end;
  { Full layout of the command bar. The button set derives from the shared
    prop state (placement preview / selected props, both guarded by
    FParamLock) and the passed selected-unit kinds, so the drawing (worker
    thread) and the hit-testing (main thread) always agree on the exact
    rects. }

  TCmdBarLayout = record
    BarRect: TRectF;   // the rounded background rect (empty when hidden)
    Count: Integer;    // live buttons (0 = bar hidden, no selection)
    { centred caption above the bar (active prop label or the selected
      prop summary); stays empty for the plain unit command bar }
    LabelTxt: string;
    Buttons: array[0..CMD_BAR_BTN_MAX - 1] of TCmdBarButton;
  end;
  { Actions of the bottom-centre prop bar. The slot list maps sequentially
    onto BTN_PROPBAR_FIRST..BTN_PROPBAR_LAST: 188 Rotate, 189 Place,
    190 Abort, 191 Repair, 192 Destroy. }

  TPropBarAction = (paRotate, paPlace, paAbort, paRepair, paDestroy);

const
  { Prop bar slot ids: BTN_PROPBAR_FIRST + Ord(TPropBarAction). }
  BTN_PROPBAR_ROTATE = BTN_PROPBAR_FIRST + 0;   // 188
  BTN_PROPBAR_PLACE = BTN_PROPBAR_FIRST + 1;    // 189
  BTN_PROPBAR_ABORT = BTN_PROPBAR_FIRST + 2;    // 190
  BTN_PROPBAR_REPAIR = BTN_PROPBAR_FIRST + 3;   // 191
  BTN_PROPBAR_DESTROY = BTN_PROPBAR_FIRST + 4;  // 192

type
  { One placed Build-tab prop instance. Positions and yaw are voxel-space
    Singles (yaw in degrees); Radius is the XZ bounding radius of the
    normalized cloud; dead entries leave the array on the next pack. }
  TPlacedProp = record
    ID: Integer;
    ModelPath: string;   // absolute path of the source .glb
    LabelName: string;   // browser entry caption of the model
    X, Y, Z: Single;     // anchor position (voxel coordinates)
    Yaw: Single;         // heading around Y (degrees)
    Radius: Single;      // XZ bounding radius of the cloud (voxels)
    HP, MaxHP: Single;
    Selected: Boolean;
    Alive: Boolean;
    { Cached index into FPropCloudPath / FPropCloudPts, -1 = no registered
      slot; PropCloudSlotFor re-points it on registration and eviction. }
    CloudSlot: Integer;
  end;
  { Material toolbar entry (18 materials, same order as the buttons) }

  TMaterialButtonDef = record
    Mat: TMaterialType;
    Caption: string;
    Swatch: TAlphaColor;
  end;

  TSkiaCatlingCommando3D = class(TSkiaCustomThreadedBase)
  private
    { Offscreen OpenGL 4.3 context - created ONLY on the render/worker thread }
    FDummyWnd: HWND;
    FDummyDC: HDC;
    FGLContext: HGLRC;
    FGLInitialized: Boolean;
    FGLFailed: Boolean;
    FErrorMsg: string;

    { True while the mouse is over the sidebar or info panel (worker thread) }
    FOverUI: Boolean;

    { Info / FPS banner visibility (worker thread): hidden at startup, the
      Settings tab toggle shows it again. While hidden the banner is not
      drawn and its rect stops blocking clicks. }
      FShowInfoPanel: Boolean;

    { Compute programs }
      FCmdProgram: Cardinal;
    FDetonateProgram: Cardinal;
    FPlanProgram: Cardinal;
    FPhysProgram: Cardinal;
    FRenderProgram: Cardinal;
    { Point-splat pass of the optional local .glb soldier models. }
    FModelProgram: Cardinal;

    { GPU buffers }
    FVoxels: array[0..1] of Cardinal;      // ping-pong voxel SSBOs
    FPlanBuf: Cardinal;                     // movement intents
    FClaimBuf: Cardinal;                    // atomic destination claims
    FCmdBuf: Cardinal;                      // CPU command list upload
    FBlastQueue: array[0..1] of Cardinal;   // ping-pong explosion queues
    FPickBuf: Cardinal;                      // GPU mouse pick result
    FPickPBOs: array[0..2] of Cardinal;     // pick readback ping-pong

    FGridIndex: Integer;                    // 0/1: which voxel buffer is current
    FBlastIndex: Integer;                   // 0/1: which blast queue is read
    FFrame: Cardinal;

    { Output texture + async image readback }
    FOutputTex: Cardinal;
    FTexWidth: Integer;
    FTexHeight: Integer;
    FPixelBuffer: TBytes;
    FPBOs: array[0..2] of Cardinal;
    FPBOSize: NativeInt;
    FPBOIndex: Integer;
    FPBOFilled: Integer;


    { Uniform locations }
    FLocCmd_Frame: Integer;
    FLocCmd_Count: Integer;
    FLocDet_Frame: Integer;
    FLocPlan_Frame: Integer;
    FLocPlan_Water: Integer;
    FLocPhys_Frame: Integer;
    FLocPhys_Water: Integer;
    { Time of day / weather / flash uniforms of the PHYSICS snow melt }
    FLocPhys_TimeOfDay: Integer;
    FLocPhys_Weather: Integer;
    FLocPhys_FlashCount: Integer;
    FLocPhys_FlashPosRad: Integer;
    FLocR_Res: Integer;
    FLocR_CamPos: Integer;
    FLocR_CamFwd: Integer;
    FLocR_CamRight: Integer;
    FLocR_CamUp: Integer;
    FLocR_TanFov: Integer;
    FLocR_Time: Integer;
    FLocR_GroundY: Integer;
    FLocR_MousePix: Integer;
    FLocR_PickActive: Integer;
    FLocR_CursorPos: Integer;
    FLocR_CursorRadius: Integer;
    FLocR_CursorVisible: Integer;
    FLocR_Night: Integer;
    FLocR_Biome: Integer;
    FLocR_FogActive: Integer;
    FLocR_FlashCount: Integer;
    FLocR_FlashPosRad: Integer;
    FLocR_FlashColInt: Integer;
    FLocR_TimeOfDay: Integer;
    FLocR_ShowClouds: Integer;
    { Eased cloud visibility 0..1: the worker relaxes this toward the
      Settings toggle every frame so whole cloud layer fades in / out
      smoothly instead of popping (SRC_RENDER reads uCloudFade). }
    FCloudFade: Single;
    FLocR_CloudFade: Integer;
    FLocR_RenderStyle: Integer;
    FLocR_Weather: Integer;
    FLocR_TreeCount: Integer;
    { Active projectile trails (binding 15) + live count uniform. }
    FProjTrailBuf: Cardinal;
    FProjTrailData: array[0..MAX_PROJ_TRAILS * PROJ_TRAIL_FLOATS - 1] of Single;
    FProjTrailCount: Integer;
    FLocR_ProjCount: Integer;

    { Optional local .glb soldier models (SRC_MODELS): per-side resolved
      flags (missing file / empty set keeps the procedural catling SDF of
      that side), normalized point sets in the flat upload layout, the
      per-frame transform records and the dispatch thread total. }
      FModelSide: array[0..1] of Boolean;
    FModelPtData: array[0..2 * MAX_MODEL_PTS * MODEL_PT_FLOATS - 1] of Single;
    FModelPtCount: array[0..1] of Integer;
    FModelScale: array[0..1] of Single;    // uniform world scale per side
    FModelStripY: array[0..1] of Single;   // local Y of the HP collar strip
    { Normalized extents of each side's cloud (local units): the vertical
      height feeds the strip seat, eye band and gait thresholds; the
      horizontal length feeds the tail / eye thresholds and amplitudes. }
    FModelMaxLY: array[0..1] of Single;
    FModelMaxLen: array[0..1] of Single;
    FModelXfBuf: Cardinal;
    FModelPtBuf: Cardinal;
    FModelXfData: array[0..MAX_MODEL_UNITS * MODEL_XF_FLOATS - 1] of Single;
    FModelXfCount: Integer;
    FModelSplatTotal: Integer;             // threads of the splat dispatch
    FLocM_Res: Integer;
    FLocM_CamPos: Integer;
    FLocM_CamFwd: Integer;
    FLocM_CamRight: Integer;
    FLocM_CamUp: Integer;
    FLocM_TanFov: Integer;
    FLocM_UnitCount: Integer;
    FLocM_FogActive: Integer;
    FLocM_Grid: Integer;
    { shared clock + per-side extent uniforms of the splat pass }
    FLocM_Time: Integer;
    FLocM_Dim0: Integer;
    FLocM_Dim1: Integer;

    { Grounded contact shadows (SRC_SHADOWS): one record per living unit
      per frame (only units the player side can see - a tunnelled or
      unspotted unit never casts a telltale shadow), the record buffer
      and the dispatch count. }
      FShadowProgram: Cardinal;
    FShadowBuf: Cardinal;
    FShadowData: array[0..MAX_SHADOW_RECS * SHADOW_REC_FLOATS - 1] of Single;
    FShadowCount: Integer;
    FLocS_Res: Integer;
    FLocS_CamPos: Integer;
    FLocS_CamFwd: Integer;
    FLocS_CamRight: Integer;
    FLocS_CamUp: Integer;
    FLocS_TanFov: Integer;
    FLocS_Count: Integer;
    FLocS_TimeOfDay: Integer;
    FLocS_Grid: Integer;

    { Shared UI state (guarded by FParamLock) }
    FParamLock: TCriticalSection;
    FMousePos: TPointF;
    FPainting: Boolean;
    FOrbiting: Boolean;
    FOrbitLast: TPointF;
    FSelectedMaterial: TMaterialType;
    FBrushRadius: Integer;
    FPendingPreset: Integer;
    FPendingClear: Boolean;
    FGroundLevel: Integer;
    FSidebarRight: Boolean;          // toolbar on the right side of the viewport

    { Orbit camera state (guarded by FParamLock). The *Tgt values and
      FTargetX/Y/Z carry the input targets the main thread writes; the
      worker eases the actual yaw / pitch / distance and the FLook* view
      point toward them every frame, so every input moves gently. }
    FYaw: Single;
    FPitch: Single;
    FDist: Single;
    FYawTgt, FPitchTgt, FDistTgt: Single;  // input targets
    FLookX, FLookY, FLookZ: Single;       // eased look-at position
    FTargetX, FTargetY, FTargetZ: Single; // camera look-at target (pannable)

    { Mouse pick result (worker thread only) }
    FPickData: array[0..PICK_DATA_FLOATS - 1] of Single;
    FPickFilled: Integer;
    FPickIndex: Integer;

    FPickMode: Integer;               // 0 = miss, 1 = voxel hit, 2 = ground
    FPickX, FPickY, FPickZ: Integer;  // hit voxel
    FPickNX, FPickNY, FPickNZ: Single; // hit surface normal
    FPickGX, FPickGZ: Integer;        // ground plane hit column

    { Viewport size of the last frame (worker thread only) }
    FViewW: Integer;
    FViewH: Integer;
    { Simulation raster size of the last RENDERED frame: the throttled
      FPS-cap slots re-composite FPixelBuffer with exactly these dims. }
    FSimLastW: Integer;
    FSimLastH: Integer;
    { Active index into RENDER_RES_PRESETS (guarded by FParamLock); the
      worker resolves the actual pass size against FGLMaxTexSize. }
    FRenderResIndex: Integer;
    { GL_MAX_TEXTURE_SIZE of the offscreen context (0 = not queried yet). }
    FGLMaxTexSize: Integer;
    { Command bar layout of the current frame (worker thread only): RenderFrame
      computes it once under the param lock, DrawHUD reuses it for painting. }
    FFrameCmdBar: TCmdBarLayout;

    { Command list (worker thread only) }
    FCmdData: array[0..MAX_COMMANDS * CMD_FIELD_COUNT - 1] of Cardinal;
    FCmdCount: Integer;

    { Compute-thread FPS measurement }
    FGPUFrameCount: Integer;
    FGPULastTime: Double;
    FGPURealFPS: Integer;

    { ---- Sandbox battle (uSkiaCatlingCommandoGame) -------------------------- }
    { Runtime grid dimensions (multiples of 8; the SSBOs are sized for the
      ACTIVE preset and reallocated on every switch, uGridDim tells the
      shaders the active region) }
      FGridX, FGridY, FGridZ: Integer;
    FWorkX, FWorkY, FWorkZ: Integer;      // dispatch = dim div 4
    FGridPreset: Integer;                 // index into WORLD_PRESETS
    FBoxMinX, FBoxMinY, FBoxMinZ: Single; // world-space box of the simulation
    FBoxMaxX, FBoxMaxY, FBoxMaxZ: Single;

    { Fixed-tick accumulator (25 Hz simulation, free render rate) }
    FLastFrameTime: Double;
    FTickAccum: Double;
    { Timestamp of the last rendered frame (FPS cap of the Settings tab) }
    FRenderLastTime: Double;

    { Game layer (state owned by the worker thread) }
    FGame: TSandboxGame;
    FMode: TSandboxMode;
    FSharedSelCount: Integer;             // selection count for the UI thread

    { Pending UI intents (guarded by FParamLock) }
    FPendingGameMode: Integer;            // -1 = none
    FPendingWorldSize: Integer;           // -1 = none
    FPendingSpawnUnit: Integer;           // 0 none, 1 tank, 2 catling
    FPendingMoveOrder: Boolean;
    FPendingMoveX, FPendingMoveZ: Integer; // -1 = use the 3D pick
    FPendingMortar: Boolean;
    FPendingRocket: Boolean;
    FPendingDeselect: Boolean;
    FPendingSelectClick: Boolean;        // short LMB click of the Select tool
    { Shift state of that short click (toggled selection while held). }
    FPendingSelectShift: Boolean;
    { DIG TOOL pending intents (guarded by FParamLock). FPendingDigRelease is
      set on MouseUp of the dig mode; the worker then resolves FDigStart*
      (the pick captured at the press) + its own current pick into a hide
      hole (3D dist < 3.0) or a tunnel order. }
    FPendingDigRelease: Boolean;
    { Dig start point captured on MouseDown of the dig mode
      (a copy of the published shared pick of that frame). }
    FDigStartMode: Integer;               // 0 = miss, 1 = voxel hit, 2 = ground
    FDigStartPX, FDigStartPY, FDigStartPZ: Integer;
    FDigStartGX, FDigStartGZ: Integer;
    FDigDragUI: Boolean;                  // LMB currently held in the dig mode
    { ---- bottom-centre unit command bar (guarded by FParamLock) --------- }
    { Armed pick-mode button id (BTN_CMD_MOVE / DIG / TUNNEL / TRAP / ACID /
      MORTAR / ATTACK, 0 = none): the next field click issues the order at
      the 3D pick; Esc or a right click cancels it. The main thread arms /
      disarms it, the worker reads it for the accent highlight. }
    FCmdBarPick: Integer;
    { Immediate-action button id fired by a bar button press (Stop /
      Control / Clear / Hold / Hover) - drained once per tick by the
      worker and forwarded to the game layer. }
    FPendingCmdAction: Integer;
    { Pick-mode order to execute at the worker's current 3D pick (set on
      the field MouseUp while a pick mode was armed). }
    FPendingCmdPick: Integer;
    { True while the current LMB press began on the field with a pick mode
      armed - the release issues the order only for such presses. }
    FCmdFieldPress: Boolean;
    { Tunnel start point captured on MouseDown while the command-bar tunnel
      pick is armed (a copy of the published shared pick of that frame). }
    FCmdTunStartMode: Integer;            // 0 = miss, 1 = voxel hit, 2 = ground
    FCmdTunStartPX, FCmdTunStartPY, FCmdTunStartPZ: Integer;
    FCmdTunStartGX, FCmdTunStartGZ: Integer;
    { Selected-kind bitmask mirror (1 catling, 2 tank, 4 heli) published by
      the worker each frame; the main thread derives the identical command
      bar layout from it for the hit test. }
    FSharedSelKinds: Integer;
    { The pick of the last rendered frame, published by the worker for the
      MAIN thread (the dig tool captures its start point on MouseDown,
      which runs on the main thread). }
    FSharedPickMode: Integer;
    FSharedPickX, FSharedPickY, FSharedPickZ: Integer;
    FSharedPickGX, FSharedPickGZ: Integer;
    FPendingMortarCharge: Integer;        // -1 = none, else 0..5 charge index
    FKeys: array[0..255] of Boolean;      // held key state (KeyDown/KeyUp)
    FSelectDrag: Boolean;                 // box select running (Shift or tool)
    FSelectMoved: Single;                 // drag distance of the current select
    FSelectTool: Boolean;                  // Select/Shoot tool armed (no painting)
    FMortarCharge: Integer;              // 0..5 selected mortar charge
    FSelectX0, FSelectY0, FSelectX1, FSelectY1: Single; // screen rect
    FOrbitMoved: Single;                  // right-drag distance (click vs orbit)
    { Unified direct control. True = advance the camera cycle of the taken
      over unit; the worker translates it into FGame.ControlSelectedUnit /
      ReleaseControl and feeds TSbxControlInput from the held keys. }
    FPendingControlToggle: Boolean;
    FControlledActive: Boolean;           // worker-side mirror for the HUD
    { Camera cycle of the active direct control: 0 = off, 1 = exterior
      chase view, 2 = interior cockpit view of the controlled heli. Each
      Direct Control click (button / F) advances the cycle; an external
      end of the control (unit destroyed, Esc or cockpit right-click
      exit, Only Build switch) resets it to 0. Worker side. }
    FControlCam: Integer;
    { Esc / cockpit right-click exit request drained by the worker. }
    FPendingControlExit: Boolean;
    { Published mirror of FControlCam for the main-thread mouse paths. }
    FSharedControlCam: Integer;
    { one-shot LMB / RMB intents of the directly controlled unit }
    FPendingControlFire: Boolean;
    FPendingControlDig: Boolean;

    { Heightmap / occupancy readback }
    FHeightTex: Cardinal;                 // R8UI W x Z topmost solid voxel
    FSurfaceTex: Cardinal;                // R8UI W x Z surface material id
    FBedTex: Cardinal;                    // R8UI W x Z water bed Y
    FOccTex: Cardinal;                    // R8UI 3D occupancy (W/8 x H/8 x Z/8)
    FHeightPBOs: array[0..2] of Cardinal; // 3-slot GL_PIXEL_PACK_BUFFER ring
    FSurfPBOs: array[0..2] of Cardinal;   // surface material readback PBOs
    FBedPBOs: array[0..2] of Cardinal;    // water bed readback PBOs
    FHeightPBOIndex: Integer;
    FSurfPBOIndex: Integer;
    FBedPBOIndex: Integer;
    FHeightFilled: Integer;
    FSurfFilled: Integer;
    FBedFilled: Integer;

    FHeightValid: Boolean;
    FHeightMap: TBytes;                   // W*Z bytes, topmost solid voxel
    FSurfaceMap: TBytes;                  // W*Z bytes, surface material ids
    FBedMap: TBytes;                      // W*Z bytes, water bed Y per column
    FMinimapImage: ISkImage;              // cached heightmap image
    FMinimapBits: TBytes;                 // backing raster of FMinimapImage
    { Reusable Skia objects of the overlay draw passes (worker thread only):
      the shared paint is reset to Fill before each pass and every drawing
      call sets its own colour / stroke state first, so the cached state
      never leaks between passes. Interface refs release themselves when
      the control is destroyed. }
    FOverlayTypeface: ISkTypeface;
    FOverlayPaint: ISkPaint;
    FOverlayFont9, FOverlayFont9Half, FOverlayFont10, FOverlayFont10Half: ISkFont;
    FOverlayFont12, FOverlayFont12Half, FOverlayFont13, FOverlayFont30: ISkFont;
    FMinimapDirty: Boolean;

    { World size combo box: closed row shows the active size, clicking it
      opens a scrollable dropdown list over the play field. The dropdown
      state is worker-thread render state, the pending index travels
      through FPendingWorldSize as usual. }
      FWorldComboOpen: Boolean;
    FWorldComboScroll: Integer;          // first visible row of the dropdown

    { Arena random layout seed: every Reset / world rebuild picks one of the
      tank-suitable terrain variants through this seed; -1 = random. }
    FArenaSeed: Integer;
    { Biome / waterline of the built arena (0 = desert, 1 = grassland,
      2 = night; FWaterLevel 0 = no waterline absorption). }
    FMapBiome: Integer;
    FWaterLevel: Integer;
    { Dam-breach arena state (worker side): FDamMap marks a built dam
      layout, FDamCX the wall centre column, FDamWaterY the reservoir
      waterline and FDamResSide the half holding the reservoir (0 = player
      half, 1 = AI half). BuildGameCommands samples the wall line against
      the heightmap readback and refills the reservoir through the far
      back edge once the wall drops below the waterline. }
    FDamMap: Boolean;
    FDamCX, FDamWaterY, FDamResSide: Integer;

    { ---- OpenRA map import ---------------------------------------------- }
    { Pending import request (guarded by FParamLock): the main thread file
      dialog hands the picked map path to the worker, which loads + builds
      the voxel world from it inside BuildCommands. FOpenRAStatus* carry
      the brief status line DrawHUD shows. }
      FPendingOpenRALoad: Boolean;
    FPendingOpenRAPath: string;
    FOpenRAStatus: string;
    FOpenRAStatusFrames: Integer;
    { Worker-side import state: the loaded map record of the pending build
      and the queue flag BuildCommands drains (both touched only by the
      worker thread - no lock needed). }
    FOpenRABuildQueued: Boolean;
    FOpenRAMapData: TOpenRAMapData;

    { Fog of war grid (SSBO binding 12): FFogCells holds one 0/1/2 state
      per coarse FOG_CELL x FOG_CELL cell, FFogVis is the per-tick visible
      scratch and FFogUpload the uint-packed staging for the GPU. }
      FFogBuf: Cardinal;
    FFogCells: TBytes;
    FFogVis: TBytes;
    FFogUpload: TBytes;

    { uMaxActiveY of the ray clip box + tMax ray length }
    FLocR_MaxActiveY: Integer;
    FLocR_TMax: Integer;
    FLocR_UnitCount: Integer;
    FMaxActiveY: Integer;                 // cached clip height (voxels)
    FTMax: Single;                         // raymarch distance limit
    { SDF unit render SSBO (binding 10) + CPU staging }
    FSdfUnitBuf: Cardinal;
    FSdfUnitData: array[0..MAX_SDF_UNITS * SDF_UNIT_FLOATS - 1] of Single;
    FSdfUnitCount: Integer;
    { FX render SSBO (binding 11) + CPU staging - track marks + dust puffs
      of the game layer ring buffers. }
    FFxBuf: Cardinal;
    FFxData: array[0..FX_FLOATS - 1] of Single;
    { Hybrid SDF tree canopy SSBO (binding 13) + CPU staging (mirrors the
      TSBXTree anchors of the game layer). }
    FTreeBuf: Cardinal;
    FTreeData: array[0..MAX_TREES * TREE_FLOATS - 1] of Single;
    FTreeCount: Integer;
    FFxDirty: Boolean;
    FTreesDirty: Boolean;
    { 4x4x4 brick occupancy SSBO (binding 14), maintained by PLAN / PHYSICS
      and read by the render DDA; rebuilt once per world switch. }
    FBrickBuf: Cardinal;
    { CPU staging of the live point flashes (two vec4 arrays of 8 slots,
      uploaded straight into the uFlashPosRad / uFlashColInt uniforms). }
    FFlashPosRad: array[0..SBX_FLASH_MAX * 4 - 1] of Single;
    FFlashColInt: array[0..SBX_FLASH_MAX * 4 - 1] of Single;
    { Chase camera of the directly controlled unit }
    FChaseYaw: Single;                     // last chase heading (smoothed)

    { ---- right-hand PageControl (Play / Settings) ------------------------ }
    { Active page of the right-hand PageControl: 0 = "Play" (the existing
      controls), 1 = "Settings". The record copy of TCommandSettings is
      guarded by FParamLock; the worker applies it live every frame. }
    FPage: Integer;
    FSettings: TCommandSettings;
    { Fullscreen mirror of the Settings toggle: flipped on the MAIN thread
      by the BTN_SET_FULLSCREEN click (resynced from the live host form
      first), read by the Settings page painter. The actual window switch
      happens through OnFullscreenToggle so the control stays decoupled
      from uMainForm; without a handler the control toggles its own parent
      form directly. }
    FFullscreenOn: Boolean;
    FSavedWinBounds: TRect;
    FSavedWinState: TWindowState;
    FSavedBorderStyle: TFmxFormBorderStyle;
    FHasSavedWinState: Boolean;
    FOnFullscreenToggle: TNotifyEvent;

    { Build tab catalogue: flat list of teal category headers and sorted
      .glb entries scanned once from Models\<folder>. }
      FPropIsHeader: array of Boolean;
    FPropLabel: array of string;
    FPropPath: array of string;
    FPropScroll: Integer;
    FSelectedPropPath: string;
    FSelectedPropPts: TArray<TMeshParticlePoint>;
    { Caption of the picked browser entry (mirror of FSelectedPropPath's
      label for the placement bar). }
    FSelectedPropLabel: string;
    { ---- Build tab prop placement (shared state, guarded by FParamLock) -- }
    { Current placement yaw in degrees; picking a DIFFERENT browser entry
      resets it to 0, consecutive placements of the same prop keep it. }
    FPropPlaceYaw: Single;
    { Cached prop point clouds: one slot of MAX_MODEL_PTS points per unique
      .glb behind the two side models of the shared ModelPts SSBO. The
      registry + flat data are written under FParamLock (main thread pick,
      worker placement / import), FPropCloudDirty tells the GL thread to
      re-upload the prop section. }
    FPropCloudPath: array[0..PROP_CLOUD_SLOTS - 1] of string;
    FPropCloudPts: array[0..PROP_CLOUD_SLOTS - 1] of Integer;
    FPropCloudRadius: array[0..PROP_CLOUD_SLOTS - 1] of Single;
    FPropCloudNext: Integer;              // round-robin slot allocator
    FPropCloudDirty: Boolean;             // GL re-upload of the prop section
    FPropCloudData: TArray<Single>;       // PROP_CLOUD_SLOTS * MAX_MODEL_PTS * MODEL_PT_FLOATS
    { ---- placed prop instances (worker thread only) ---------------------- }
    { Alive placed props of the session; every mutation (place, rotate,
      repair, destroy, ground re-seat, damage) runs on the worker, the main
      thread only sees the published selection mirrors below. }
    FPlacedProps: array of TPlacedProp;
    FNextPropID: Integer;
    { Map provenance of the active terrain for the JSON export: 'preset',
      'oramap' or 'custom' (imported save), its display name and the
      relative path under OpenRAMaps\ when an .oramap was loaded. }
    FMapSource: string;
    FMapExportName: string;
    FOpenRARelPath: string;
    { Pending prop intents (main thread sets, worker drains). }
    FPendingPropPlace: Boolean;           // LMB / Place button at the pick
    FPendingPropRotate: Boolean;          // R key or Rotate button
    FPendingPropDestroy: Boolean;         // Delete key or Destroy button
    FPendingPropDeselect: Boolean;        // Ctrl+A unit select-all clears props
    FPendingPropSave: Boolean;            // export map + props to JSON
    FPendingPropLoad: Boolean;            // import map + props from JSON
    FPendingPropSavePath: string;
    FPendingPropLoadPath: string;
    { Published prop selection summary (worker writes each frame under
      FParamLock, the main-thread command bar layout reads it). }
    FSharedPropSelCount: Integer;
    FSharedPropSelLabel: string;
    FSharedPropSelRepair: Boolean;

    { Settings change notification for the worker (set by the main thread). }
    FSettingsDirty: Boolean;
    { True while the camera is actively moving (orbit drag / pan keys /
      wheel zoom); the render scale drops to 0.75x per axis until rest. }
    FCameraMoving: Boolean;
    FCameraLastMove: Double;
    FWheelPlaneY: Single;

    { New compute programs + uniforms }
    FHeightProgram: Cardinal;
    FOccProgram: Cardinal;
    FUnitsProgram: Cardinal;
    FLocCmd_Grid: Integer;
    FLocDet_Grid: Integer;
    FLocPlan_Grid: Integer;
    FLocPhys_Grid: Integer;
    FLocR_Grid: Integer;
    FLocHeight_Grid: Integer;
    FLocOcc_Grid: Integer;
    FLocUnits_Grid: Integer;
    FLocUnits_Start: Integer;
    FLocUnits_Count: Integer;
    FLocUnits_Phase: Integer;
    FCpuBlastBuf: Cardinal;               // SSBO binding 8
    FUnitStampBuf: Cardinal;              // SSBO binding 9
    FCpuBlastData: array[0..MAX_CPU_BLASTS * 3] of Cardinal;
    FStampData: array[0..1 + MAX_UNIT_STAMPS * 4] of Cardinal;

    { Last render camera (worker) for the HUD projection }
    FCamEye, FCamFwd, FCamRight, FCamUp: TVec3;
    FCamTanX, FCamTanY: Single;

    { GL plumbing }
    function InitOffscreenGL: Boolean;
    procedure CleanupOffscreenGL;
    procedure EnsureOutputTexture(W, H: Integer);
    { Allocates a zero-filled SSBO. Returns False when the driver rejected the
      allocation (GL_OUT_OF_MEMORY / GL_INVALID_VALUE) - OOM fallback. }
    function CreateZeroSSBO(var Buf: Cardinal; SizeBytes: NativeInt; ClearValue: Cardinal): Boolean;
    procedure RunSimulationTick(const ATime: Double);
    procedure RenderFrame(const ATime: Double; ViewW, ViewH, SimW, SimH: Integer);

    { Command list + presets }
    procedure AddCmd(const Fields: array of Cardinal);
    procedure AddClearCmd;
    procedure AddSphereCmd(AX, AY, AZ, ARadius: Integer; AMat: TMaterialType; AScatter: Boolean);
    procedure AddBoxCmd(AX0, AX1, AY0, AY1, AZ0, AZ1: Integer; AMat: TMaterialType);
    procedure AddShellCmd(ACX, ACZ, AY0, AY1: Integer; AOuter, AInner: Single; AMat: TMaterialType);
    { Seeded rolling topography command: soil body, biome crust, valley
      water and the graded base pads / road segments (see SRC_COMMANDS
      type 5). }
    procedure AddTopoCmd(ABaseH, ASeed, AWaterLevel, ABiome: Integer);
    { Hard box carve through solids (see SRC_COMMANDS type 6). }
    procedure AddCarveCmd(AX0, AX1, AY0, AY1, AZ0, AZ1: Integer);
    procedure BuildPresetCommands(APreset: Integer);
    { Builds the voxel world of an imported OpenRA map: tiles -> terrain
      around the base line, actors -> bases / trees / walls / barrels, and
      the two farthest mpspawn actors seat the side bases + silos. }
    procedure BuildOpenRAMapCommands(const MapData: TOpenRAMapData);
    procedure BuildCommands;

    { Pick + camera }
    procedure UpdatePickFromData;
    function ComputePaintCenter(AMat: TMaterialType; ALevel: Integer; out CX, CY, CZ: Integer): Boolean;
    procedure ComputeCamera(out Eye, Fwd, Right, Up: TVec3);
    procedure ComputeHeliCamera(out Eye, Fwd, Right, Up: TVec3);
    { Chase camera of the directly controlled unit - follows Pos + Heading of
      the unit, clipped to PlayRect so the sidebar stays free; returns
      False while the RTS camera should stay active. }
    function ComputeChaseCamera(out Eye, Fwd, Right, Up: TVec3): Boolean;
    { Builds the unified TSbxControlInput from the held keys + the mouse
      (turret aim / dig / fire / special), consumed per tick. }
    function ControlInputFromKeys: TSbxControlInput;
    { Recompute FMaxActiveY (ray clip) + FTMax per frame. }
    procedure UpdateMaxActiveY;
    { Fills the SDF unit buffer with all units that survive the CPU prefilter
      (behind camera / beyond tMax + 8 dropped), then uploads it into the
      render SSBO (binding 10). Alpha is the tick interpolation factor
      (FTickAccum / TICK_INTERVAL clamped 0..1): every unit transform is
      blended between its previous and current tick state, so the SDFs,
      headlight cones and laser origins move smoothly at the free render
      rate between the fixed 25 Hz simulation states. }
    procedure UploadSdfUnits(const Eye, Fwd: TVec3; Alpha: Single);
    { Uploads the track marks + dust puffs of the game layer ring buffers
      into the FX SSBO (binding 11) for SRC_RENDER. }
    procedure UploadFxBuffers;
    { Uploads the active point flashes of the game layer pool into the
      uFlashPosRad / uFlashColInt uniforms of SRC_RENDER. }
    procedure UploadFlashes;
    { Copies the live flash pool into the CPU staging arrays and returns the
      slot count - shared by the RENDER upload and the PHYSICS snow melt. }
    function FillFlashStaging: Integer;
    { Resolves the Settings weather mode to the shader value (0 clear, 1 rain,
      2 snow): Auto derives rain for grassland and snow for the snow biome. }
    function ResolveWeather: Integer;
    { Publishes the brief OpenRA import status line (thread-safe: both the
      main-thread click and the worker load path report through here). }
    procedure SetOpenRAStatus(const AMsg: string);
    { Uploads the hybrid SDF tree anchors into the tree SSBO (binding 13). }
    procedure UploadTrees;
    { Uploads the active projectiles of the game layer (position, velocity,
      kind + team, age, payload) into the trail SSBO (binding 15) so
      SRC_RENDER draws soft volumetric fire trails instead of 2D lines. }
    procedure UploadProjTrails;
    { ---- optional local .glb soldier models (SRC_MODELS) ------------------- }
    { Probes models\toon_cat_free.glb (side 0) and models\Rat.glb (side 1)
      once at startup; each side resolves independently - a missing file
      or empty point set keeps the procedural catling SDF of that side. }
    procedure LoadSideModels;
    { Loader adapter of one side: fills the flat point array and returns
      the point count plus the normalized extents (max local height and
      length - see the marked block inside for the Yutani.MeshLoader call). }
    function LoadSideModelPoints(const APath: string; ASide: Integer; out APtCount: Integer; out AMaxLocalY: Single; out AMaxLocalLen: Single): Boolean;
    { Fills the per-frame transform records of every living sukSoldier of
      a modelled side (position / heading / scale / tint / hp / flags /
      serial seed / measured speed) into FModelXfData and computes the
      dispatch thread total. }
    procedure UploadModels(const Eye, Fwd: TVec3; Alpha: Single);
    { Binds the model buffers + the render camera + the gait clock and
      dispatches the SRC_MODELS splat pass over the final image. }
    procedure RunModelSplatPass(const Eye, Fwd, Right, Up: TVec3; SimW, SimH: Integer; FogOn: Integer; ATime: Double);
    { ---- Build tab prop placement (shared parts guarded by FParamLock) --- }
    { Loads one prop .glb into the normalized flat cloud layout (side-0
      Z-up -> Y-up mapping, XZ centred, min Y at 0, uniform scale to
      PROP_TARGET_EXTENT / PROP_MAX_HEIGHT) and returns its point count
      plus the XZ bounding radius. }
    function LoadPropCloudPoints(const APath: string; Slot: Integer; out APtCount: Integer; out ARadius: Single): Boolean;
    { Returns the cache slot of a model path, filling the next round-robin
      slot (disk load + dirty flag) when the path is not cached yet; -1
      when the file is missing or degenerate. Caller holds FParamLock. }
    function PropCloudSlotFor(const APath: string): Integer;
    { Lookup-only variant: the slot of an already cached path, -1 when the
      model has no slot yet. Caller holds FParamLock. }
    function FindPropCloudSlot(const APath: string): Integer;
    { GL-thread upload of the cached prop cloud section into the ModelPts
      SSBO behind the two side models (runs once after any slot fill). }
    procedure UploadPropClouds;
    { Appends the transform records of the placement ghost and every alive
    placed prop to FModelXfData after the soldier records. }
    procedure AppendPropModelRecords(var Cnt: Integer);
    { Resolves the current worker pick into a terrain anchor for the
      placement preview / placement itself; False while no pick exists or
      the heightmap has not arrived yet. }
    function ResolvePropAnchor(out AX, AY, AZ: Single): Boolean;
    { Places one instance of the picked browser prop at the current anchor
      with FPropPlaceYaw (worker thread). }
    procedure PlacePropAtAnchor;
    { Closest alive placed prop under a click (screen projection plus the
      picked cell's XZ distance against Radius); -1 when none matches. }
    function PickClickableProp(const Click: TPointF): Integer;
    { Prop selection helpers (worker thread): plain click clears units and
      every other prop, Shift toggles; ClearPropSelection drops all. }
    procedure ApplyPropClickSelect(Idx: Integer; ShiftHeld: Boolean);
    procedure ClearPropSelection;
    procedure RotateSelectedProps(Deg: Single);
    procedure RepairSelectedProps;
    { Burst (dust from the rotated points + a small crater impulse) of one
      entry without touching the array; the caller flags it dead and packs. }
    procedure DestroyPropAt(I: Integer);
    { Compacts the dead entries out of FPlacedProps. }
    procedure PackDeadProps;
    procedure DestroySelectedProps;
    { Eases the Y of every alive prop onto the live terrain surface when
      the column below it shifted (craters, digs, collapses). }
    procedure UpdatePlacedPropsGround;
    { Splash damage of the CPU blast queue against alive props; entries
      reaching HP <= 0 burst apart exactly like an explicit destroy. }
    procedure DamagePlacedPropsInRadius(X, Y, Z, Radius, Damage: Single);
    { ---- map + prop JSON persistence (worker thread, GL context held) --- }
    { Synchronous readback of the ACTIVE voxel SSBO into a fresh byte
      buffer sized gridX * gridY * gridZ * VOXEL_ELEM_SIZE. }
    procedure ReadActiveVoxels(out Raw: TBytes);
    { Writes the restored voxel payload into BOTH ping-pong SSBOs, wakes
      the brick occupancy mask and re-runs the heightmap / occupancy
      passes plus their PBO readback queue exactly like a tick, so the
      CPU-side maps refresh on the next tick. }
    procedure UploadRestoredVoxels(const Raw: TBytes);
    function SaveMapToFile(const APath: string): Boolean;
    procedure LoadMapFromFile(const APath: string);
    { ---- grounded contact shadows (SRC_SHADOWS) ---------------------------- }
    { Fills one shadow record per living unit the player side can see
      (tunnelled / unspotted units get none - a roof above the head or a
      fogged position must never betray itself through a shadow). }
    procedure UploadShadows(const Eye, Fwd: TVec3);
    { Binds the shadow records + the render camera + the time-of-day sun
      direction and dispatches the SRC_SHADOWS ellipse pass over the
      final image (runs after SRC_RENDER and before the model splats). }
    procedure RunShadowPass(const Eye, Fwd, Right, Up: TVec3; SimW, SimH: Integer; TimeOfDay: Single);
    { Clears the brick occupancy mask (binding 14) on the GPU - the next
      PLAN / PHYSICS pass pair rebuilds it around the live simulation. }
    procedure ResetBrickOccupancy;
    { Refreshes the coarse visibility grid from the friendly units and
      uploads it into the fog SSBO (binding 12): 0 = unexplored, 1 =
      explored shroud, 2 = currently visible. }
    procedure UpdateFogGrid;
    function VoxelToWorld(X, Y, Z: Integer): TVec3;
    function WorldToView(const P: TVec3): TPointF;
    { Single-click unit hit test of the Select tool (worker thread, uses
      the camera of the last rendered frame): projects every alive friendly
      unit's world centre (U.CX, U.PosY + U.FH * 0.5, U.CZ) to the view and
      also checks the horizontal distance against the picked world ray /
      cell, returning the CLOSEST unit inside the generous clickable radius
      (22.0 screen pixels or 2.4 voxels in XZ / U.FH + 2.0 vertically with
      extra vertical allowance for airborne sukHeli). Returns nil when no
      friendly unit is clickable at the click point. }
    function PickClickableUnit(const Click: TPointF): TSbxUnit;

    { Sandbox battle helpers (worker thread unless noted otherwise) }
    procedure ApplyPendingGameActions;
    procedure ApplyWorldSize(APreset: Integer);
    { Resolves the current worker pick (voxel hit or ground column) into a
      friendly BURIED tank within ~4 voxels - the dig tool then orders the
      selected catlings to shovel the covering bulk matter off its hull.
      Returns nil when no such tank stands under the pick. }
    function FindBuriedTankAtPick: TSbxUnit;
    { Points the orbit camera target AND the eased look-at exactly onto the
      ground surface of the player base column (PBX = Max(6, FGridX div 12),
      PBZ = FGridZ div 2): the ground Y comes from the player side's base
      line SideBaseH(0) converted into world height. Called on startup, on
      every level reset / next-arena rebuild and after a world size switch,
      so the camera always opens framing the own base at ground level
      instead of the map centre air. }
    procedure FocusCameraOnPlayerBase;
    procedure BuildGameCommands;
    procedure UploadGameBuffers;
    function UploadStamps(ArmorOnly: Boolean; out ClearCnt, WriteCnt: Integer): Boolean;
    procedure RunUnitsPass(ClearCnt, WriteCnt: Integer);
    function HeliInputFromKeys: TSbxHeliInput;

    { HUD (drawn in RenderEffect on the worker thread) }
    { Swatch colour of the currently selected mortar charge - the mortar
      button derives its warm, slightly brightened colour from it so both
      visibly belong together. }
    function ChargeBaseColor: TAlphaColor;
    function ComputeToolbar(W, H: Single): TPowderToolbar;
    function HitTestToolbar(X, Y, W, H: Single): Integer;
    function HitTestWorldCombo(X, Y, W, H: Single; Fallback: Integer): Integer;
    procedure ToolbarClicked(ID: Integer);
    { Steps the symmetric per-side unit cap through the preset ladder
      UNIT_CAP_VALUES one slot up / down (Dir = -1 / +1): the current value
      resolves to the nearest preset first, the ladder ends clamp. }
    function StepUnitCap(Value, Dir: Integer): Integer;
    { Walks the FMX parent chain up to the hosting form (nil while the
      control is not parented yet); the fullscreen fallback path switches
      its FullScreen property directly. Main thread only. }
    function HostForm: TForm;
    { Pure layout of the bottom-centre unit command bar from the viewport
      size and the selected-kind bitmask - drawing and hit-testing both
      call it, so their rects always agree. }
    function ComputeCmdBar(W, H: Single; SelKinds: Integer): TCmdBarLayout;
    { Button id of the command bar at (X, Y); -1 when the point lies on the
      bar background, and the layout's Count is 0 (bar hidden) for an empty
      selection. }
    function HitTestCmdBar(const Layout: TCmdBarLayout; X, Y: Single): Integer;
    { Executes a command-bar button id against the game layer (immediate
      actions and pick-mode orders at the resolved 3D pick). Worker side. }
    procedure ExecuteCmdBar(ID: Integer);
    { Creates the cached overlay Skia objects on first use (worker thread). }
    procedure EnsureOverlayCache;
    procedure DrawHUD(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);
    { True when an enemy unit stands on a fog-of-war cell the player has
      not actively sighted (visibility value below 2) - the overlay marks
      and the minimap dots of such units stay hidden. }
    function EnemyHiddenByFog(const U: TSbxUnit): Boolean;
    { Position-based core of the same sight test (voxel X / Z): the enemy
      rocket silo and every other non-unit marker filter through the
      identical fog rule the units use. }
    function EnemyPosHiddenByFog(X, Z: Single): Boolean;
    { Same sight test for an enemy projectile tracer position. }
    function EnemyProjHiddenByFog(const P: TSbxProjectile): Boolean;
    function MinimapRect(W, H: Single): TRectF;
    function PlayRect(W, H: Single): TRectF;
    procedure RebuildMinimapImage;
    procedure DrawMinimap(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);
    procedure DrawWorldCombo(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);
    { Right-hand PageControl: the shared tab strip plus the Play page (the
      existing controls) and the Settings page (toggles, camera speed and
      the time-of-day slider with the four preset buttons). }
    procedure ScanBuildPropFolders;
    procedure DrawPageTabs(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);
    procedure DrawBuildPage(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);
    procedure DrawSettingsPage(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);

    procedure DrawCockpit(const ACanvas: ISkCanvas; const APlay: TRectF);
    { Compact control hints + HP of the directly controlled unit, drawn
      instead of the fixed cockpit while the chase camera runs. }
    procedure DrawChaseHints(const ACanvas: ISkCanvas; const APlay: TRectF);
    procedure DrawGameOverlay(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);

    { Setters }
    procedure SetSelectedMaterial(Value: TMaterialType);
    procedure SetBrushRadius(Value: Integer);
    procedure SetGroundLevel(Value: Integer);
    procedure SetSidebarRight(Value: Boolean);
    function GetRealFPS: Integer;
  protected
    procedure RenderEffect(const ACanvas: ISkCanvas; const ADest: TRectF; const ATime: Double); override;
    procedure MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Single); override;
    procedure MouseMove(Shift: TShiftState; X, Y: Single); override;
    procedure MouseUp(Button: TMouseButton; Shift: TShiftState; X, Y: Single); override;
    procedure MouseWheel(Shift: TShiftState; WheelDelta: Integer; var Handled: Boolean); override;
    procedure KeyDown(var Key: Word; var KeyChar: Char; Shift: TShiftState); override;
    procedure KeyUp(var Key: Word; var KeyChar: Char; Shift: TShiftState); override;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;

    { Queues a 3D scene preset for the next frame (code API; Reset rebuilds the arena directly) }
    procedure LoadPreset(APreset: TPowder3DPreset);

    { Clears the whole voxel box on the next frame }
    procedure ResetSimulation;

    function GetMaterialName(MatType: TMaterialType): string;
    procedure SetMasterVolume(Value: Single);
    property RealFPS: Integer read GetRealFPS;
    property SelectedMaterial: TMaterialType read FSelectedMaterial write SetSelectedMaterial;
    property BrushRadius: Integer read FBrushRadius write SetBrushRadius;
    property GroundLevel: Integer read FGroundLevel write SetGroundLevel;
    { Toolbar/sidebar side: True = right (default), False = left }
    property SidebarRight: Boolean read FSidebarRight write SetSidebarRight;
    { Fired on the MAIN thread whenever the Settings fullscreen toggle
      flips: the host form (uMainForm) applies its own FullScreen property
      inside the handler and can read the requested state from
      FullscreenOn, keeping the control fully decoupled from the form.
      Without a handler the control toggles its parent form itself. }
    property OnFullscreenToggle: TNotifyEvent read FOnFullscreenToggle write FOnFullscreenToggle;
    { Mirror of the fullscreen state the Settings toggle maintains (False =
      windowed); the OnFullscreenToggle handler reads the new value. }
    property FullscreenOn: Boolean read FFullscreenOn;
  end;

implementation

const
  { OpenGL constants (+ copy/pick extensions) }
  GL_COMPUTE_SHADER = $91B9;
  GL_COMPILE_STATUS = $8B81;
  GL_LINK_STATUS = $8B82;
  GL_SHADER_STORAGE_BARRIER_BIT = $2000;
  GL_SHADER_IMAGE_ACCESS_BARRIER_BIT = $0020;
  GL_TEXTURE_FETCH_BARRIER_BIT = $0008;
  GL_FALSE = 0;
  GL_SHADER_STORAGE_BUFFER = $90D2;
  GL_DYNAMIC_COPY = $88EA;
  GL_TEXTURE_2D = $0DE1;
  GL_RGBA8 = $8058;
  GL_BGRA = $80E1;
  GL_UNSIGNED_BYTE = $1401;
  GL_LINEAR = $2601;
  GL_TEXTURE_MIN_FILTER = $2801;
  GL_TEXTURE_MAG_FILTER = $2800;
  GL_TEXTURE_WRAP_S = $2802;
  GL_TEXTURE_WRAP_T = $2803;
  GL_CLAMP_TO_EDGE = $812F;
  GL_R32UI = $8234;              // 32-bit uint internal format (glClearBufferData)
  GL_RED_INTEGER = $8D94;        // texture format (single uint channel)
  GL_UNSIGNED_INT = $1405;        // texture type
  GL_WRITE_ONLY = $88B9;
  GL_READ_WRITE = $88BA;
  GL_READ_ONLY = $88B8;
  GL_TEXTURE_3D = $806F;
  GL_R8UI = $8232;              // R8UI texture internal format (heightmap/occupancy)
  GL_NEAREST = $2600;
  GL_PIXEL_PACK_BUFFER = $88EB;  // PBO target for async readback
  GL_STREAM_READ = $88E1;
  GL_MAP_READ_BIT = $0001;
  GL_COPY_READ_BUFFER = $8F36;   // glCopyBufferSubData sources
  GL_COPY_WRITE_BUFFER = $8F37;
{ GL error ids (only the ones the OOM fallback needs) }
  GL_NO_ERROR = 0;
  GL_INVALID_VALUE = $0501;
  GL_OUT_OF_MEMORY = $0505;
  { SSBO size limit queried via glGetInteger64v (GL_MAX_SHADER_STORAGE_BLOCK_SIZE) }
  GL_MAX_SHADER_STORAGE_BLOCK_SIZE = $90D0;
  { Texture size limit queried via glGetIntegerv (render preset clamp) }
  GL_MAX_TEXTURE_SIZE = $0D33;
  CLAIM_NONE_VALUE = Cardinal($FFFFFFFF);
  SIDEBAR_WIDTH = 168.0;
  INFO_PANEL_MAX_W = 460.0;
  INFO_PANEL_MIN_W = 200.0;
  INFO_PANEL_H = 52.0;
  WGL_CONTEXT_MAJOR_VERSION_ARB = $2091;
  WGL_CONTEXT_MINOR_VERSION_ARB = $2092;
  WGL_CONTEXT_PROFILE_MASK_ARB = $9126;
  WGL_CONTEXT_CORE_PROFILE_BIT_ARB = $00000001;
  GL43_ATTRIBS: array[0..6] of Integer = (WGL_CONTEXT_MAJOR_VERSION_ARB, 4, WGL_CONTEXT_MINOR_VERSION_ARB, 3, WGL_CONTEXT_PROFILE_MASK_ARB, WGL_CONTEXT_CORE_PROFILE_BIT_ARB, 0);
  { Material toolbar: 17 buttons (mtEmpty == "Air" clears dynamic cells,
    mtEraser removes even solids). Order matches the layout. }
  MATERIAL_BUTTONS: array[0..16] of TMaterialButtonDef = ((
    Mat: TMaterialType.mtSand;
    Caption: 'Sand';
    Swatch: $FFEDD583
  ), (
    Mat: TMaterialType.mtWater;
    Caption: 'Water';
    Swatch: $FF4080FF
  ), (
    Mat: TMaterialType.mtOil;
    Caption: 'Oil';
    Swatch: $FF7A5C2E
  ), (
    Mat: TMaterialType.mtLava;
    Caption: 'Lava';
    Swatch: $FFFF3300
  ), (
    Mat: TMaterialType.mtAcid;
    Caption: 'Acid';
    Swatch: $FFCCFF00
  ), (
    Mat: TMaterialType.mtNitro;
    Caption: 'Nitro';
    Swatch: $FF00FF66
  ), (
    Mat: TMaterialType.mtSalt;
    Caption: 'Salt';
    Swatch: $FFF2F5FF
  ), (
    Mat: TMaterialType.mtPowder;
    Caption: 'Powder';
    Swatch: $FF6E6E74
  ), (
    Mat: TMaterialType.mtWall;
    Caption: 'Wall';
    Swatch: $FF8C8C96
  ), (
    Mat: TMaterialType.mtWood;
    Caption: 'Wood';
    Swatch: $FF9A6238
  ), (
    Mat: TMaterialType.mtPlant;
    Caption: 'Plant';
    Swatch: $FF22B14C
  ), (
    Mat: TMaterialType.mtIce;
    Caption: 'Ice';
    Swatch: $FF99DDFF
  ), (
    Mat: TMaterialType.mtFire;
    Caption: 'Fire';
    Swatch: $FFFF6A22
  ), (
    Mat: TMaterialType.mtSteam;
    Caption: 'Steam';
    Swatch: $FFD6DAE2
  ), (
    Mat: TMaterialType.mtTap;
    Caption: 'Tap';
    Swatch: $FFFFF3B8
  ), (
    Mat: TMaterialType.mtEraser;
    Caption: 'Erase';
    Swatch: $FF44444E
  ), (
    Mat: TMaterialType.mtEmpty;
    Caption: 'Air';
    Swatch: $FF15151E
  ));
  MATERIAL_BUTTON_COUNT = 17;
  MODE_CAPTIONS: array[0..3] of string = ('Build/RTS', 'Mortar', 'Heli', 'Only Build');
  { World size preset labels of the compact combo box (indices line up with
    WORLD_PRESETS; the flat families carry a low ground line, the appended
    rectangular family the compact / 16:9-like footprints). }
  WORLD_CAPTIONS: array[0..WORLD_PRESET_COUNT - 1] of string = ('64x48x64', '96x48x64', '96x48x96', '96x96x96', '128x48x72', '128x48x128', '128x96x128', '128x128x128', '192x48x112', '192x48x192', '256x48x144', '256x64x256', '384x48x216', '384x48x384', '512x64x288', '512x64x512', '768x48x768', '768x64x768', '1024x48x1024', '1024x64x1024', '1280x48x1280', '1536x48x1536', '2048x48x2048');
  WORLD_HINTS: array[0..WORLD_PRESET_COUNT - 1] of string = ('tiny iGPU', 'compact wide', 'compact iGPU', 'tall cubic compact', 'std wide', 'std flat', 'tall std', 'tall cubic std', 'medium wide', 'medium flat', 'large wide', 'large', 'very large wide', 'very large flat', 'huge wide RTX', 'huge RTX', 'ultra flat RTX', 'ultra RTX', 'max flat RTX', 'max RTX', 'test 78.6M RTX', 'test 113.2M RTX', 'test 201.3M RTX');
  { Visible rows of the open dropdown list (scrollable beyond that). }
  WORLD_COMBO_ROWS = 8;
  { Mortar charge row: index 0 keeps the real powder explosion, the others
    land a ball of the material (index -> TMaterialType ordinal). }
  CHARGE_CAPTIONS: array[0..BTN_CHARGE_COUNT - 1] of string = ('Blast', 'Sand', 'Water', 'Oil', 'Lava', 'Nitro');
  CHARGE_MATS: array[0..BTN_CHARGE_COUNT - 1] of Integer = (0, Ord(TMaterialType.mtSand), Ord(TMaterialType.mtWater), Ord(TMaterialType.mtOil), Ord(TMaterialType.mtLava), Ord(TMaterialType.mtNitro));

type
  PFNWGLCREATECONTEXTATTRIBSARBPROC = function(hDC: HDC; hShareContext: HGLRC; const attribList: PInteger): HGLRC; stdcall;

  PFNGLGETINTEGER64VPROC = procedure(pname: Cardinal; params: PInt64); stdcall;

  PFNGLGETINTEGERVPROC = procedure(pname: Cardinal; params: PInteger); stdcall;

  PFNGLCREATESHADERPROC = function(shaderType: Cardinal): Cardinal; stdcall;

  PFNGLSHADERSOURCEPROC = procedure(shader: Cardinal; count: Integer; str: PPAnsiChar; len: PInteger); stdcall;

  PFNGLCOMPILESHADERPROC = procedure(shader: Cardinal); stdcall;

  PFNGLDELETESHADERPROC = procedure(shader: Cardinal); stdcall;

  PFNGLGETSHADERIVPROC = procedure(shader: Cardinal; pname: Cardinal; params: PInteger); stdcall;

  PFNGLGETSHADERINFOLOGPROC = procedure(shader: Cardinal; bufSize: Integer; length: PInteger; infoLog: PAnsiChar); stdcall;

  PFNGLCREATEPROGRAMPROC = function: Cardinal; stdcall;

  PFNGLATTACHSHADERPROC = procedure(programObj: Cardinal; shader: Cardinal); stdcall;

  PFNGLLINKPROGRAMPROC = procedure(programObj: Cardinal); stdcall;

  PFNGLDELETEPROGRAMPROC = procedure(programObj: Cardinal); stdcall;

  PFNGLGETPROGRAMIVPROC = procedure(programObj: Cardinal; pname: Cardinal; params: PInteger); stdcall;

  PFNGLGETPROGRAMINFOLOGPROC = procedure(programObj: Cardinal; bufSize: Integer; length: PInteger; infoLog: PAnsiChar); stdcall;

  PFNGLUSEPROGRAMPROC = procedure(programObj: Cardinal); stdcall;

  PFNGLGETUNIFORMLOCATIONPROC = function(programObj: Cardinal; name: PAnsiChar): Integer; stdcall;

  PFNGLUNIFORM1FPROC = procedure(location: Integer; v: Single); stdcall;

  PFNGLUNIFORM2FPROC = procedure(location: Integer; x: Single; y: Single); stdcall;

  PFNGLUNIFORM3FPROC = procedure(location: Integer; x: Single; y: Single; z: Single); stdcall;

  PFNGLUNIFORM4FVPROC = procedure(location: Integer; count: Integer; v: PSingle); stdcall;

  PFNGLUNIFORM1IPROC = procedure(location: Integer; v: Integer); stdcall;

  PFNGLUNIFORM1UIPROC = procedure(location: Integer; v: Cardinal); stdcall;

  PFNGLCLEARBUFFERDATAPROC = procedure(target: Cardinal; internalformat: Cardinal; format: Cardinal; type_: Cardinal; data: Pointer); stdcall;

  PFNGLDISPATCHCOMPUTEPROC = procedure(num_groups_x, num_groups_y, num_groups_z: Cardinal); stdcall;

  PFNGLMEMORYBARRIERPROC = procedure(barriers: Cardinal); stdcall;

  PFNGLGENBUFFERSPROC = procedure(n: Integer; buffers: PCardinal); stdcall;

  PFNGLDELETEBUFFERSPROC = procedure(n: Integer; buffers: PCardinal); stdcall;

  PFNGLBINDBUFFERPROC = procedure(target: Cardinal; buffer: Cardinal); stdcall;

  PFNGLBUFFERDATAPROC = procedure(target: Cardinal; size: NativeInt; data: Pointer; usage: Cardinal); stdcall;

  PFNGLBUFFERSUBDATAPROC = procedure(target: Cardinal; offset: NativeInt; size: NativeInt; data: Pointer); stdcall;

  PFNGLCOPYBUFFERSUBDATAPROC = procedure(readTarget, writeTarget: Cardinal; readOffset, writeOffset, size: NativeInt); stdcall;

  PFNGLMAPBUFFERRANGEPROC = function(target: Cardinal; offset: NativeInt; length: NativeInt; access: Cardinal): Pointer; stdcall;

  PFNGLUNMAPBUFFERPROC = function(target: Cardinal): ByteBool; stdcall;

  PFNGLBINDBUFFERBASEPROC = procedure(target: Cardinal; index: Cardinal; buffer: Cardinal); stdcall;

  PFNGLTEXSTORAGE2DPROC = procedure(target: Cardinal; levels: Integer; internalformat: Cardinal; width, height: Integer); stdcall;

  PFNGLTEXSTORAGE3DPROC = procedure(target: Cardinal; levels: Integer; internalformat: Cardinal; width, height, depth: Integer); stdcall;

  PFNGLUNIFORM3IPROC = procedure(location: Integer; x, y, z: Integer); stdcall;

  PFNGLBINDIMAGETEXTUREPROC = procedure(unit_: Cardinal; texture: Cardinal; level: Integer; layered: Byte; layer: Integer; access: Cardinal; format: Cardinal); stdcall;

function wglGetProcAddress(name: PAnsiChar): Pointer; stdcall; external 'opengl32.dll';

function wglCreateContext(hdc: hdc): HGLRC; stdcall; external 'opengl32.dll';

function wglDeleteContext(hglrc: hglrc): BOOL; stdcall; external 'opengl32.dll';

function wglMakeCurrent(hdc: hdc; hglrc: hglrc): BOOL; stdcall; external 'opengl32.dll';

function glGetError: Cardinal; stdcall; external 'opengl32.dll';

procedure glGenTextures(n: Integer; textures: PCardinal); stdcall; external 'opengl32.dll';

procedure glDeleteTextures(n: Integer; textures: PCardinal); stdcall; external 'opengl32.dll';

procedure glBindTexture(target: Cardinal; texture: Cardinal); stdcall; external 'opengl32.dll';

procedure glTexParameteri(target: Cardinal; pname: Cardinal; param: Integer); stdcall; external 'opengl32.dll';

procedure glGetTexImage(target: Cardinal; level: Integer; format: Cardinal; type_: Cardinal; pixels: Pointer); stdcall; external 'opengl32.dll';
// glActiveTexture (OpenGL 1.3): on some
// Windows systems the static opengl32.dll import does NOT expose this entry
// point at load time (the DLL forwards it via the ICD, which isn't present
// until a context is current). Resolve it dynamically: first try
// wglGetProcAddress (works for GL >= 1.2 entry points once a context is
// current), then fall back to LoadLibrary+GetProcAddress on opengl32.dll
// itself (some drivers only expose it through the DLL, not through
// wglGetProcAddress).

type
  PFNGLACTIVETEXTUREPROC = procedure(texture: Cardinal); stdcall;

var
  glCreateShader: PFNGLCREATESHADERPROC;
  glShaderSource: PFNGLSHADERSOURCEPROC;
  glCompileShader: PFNGLCOMPILESHADERPROC;
  glDeleteShader: PFNGLDELETESHADERPROC;
  glGetShaderiv: PFNGLGETSHADERIVPROC;
  glGetShaderInfoLog: PFNGLGETSHADERINFOLOGPROC;
  glCreateProgram: PFNGLCREATEPROGRAMPROC;
  glAttachShader: PFNGLATTACHSHADERPROC;
  glLinkProgram: PFNGLLINKPROGRAMPROC;
  glDeleteProgram: PFNGLDELETEPROGRAMPROC;
  glGetProgramiv: PFNGLGETPROGRAMIVPROC;
  glGetProgramInfoLog: PFNGLGETPROGRAMINFOLOGPROC;
  glUseProgram: PFNGLUSEPROGRAMPROC;
  glGetUniformLocation: PFNGLGETUNIFORMLOCATIONPROC;
  glUniform1f: PFNGLUNIFORM1FPROC;
  glUniform2f: PFNGLUNIFORM2FPROC;
  glUniform3f: PFNGLUNIFORM3FPROC;
  glUniform4fv: PFNGLUNIFORM4FVPROC;
  glUniform1i: PFNGLUNIFORM1IPROC;
  glUniform1ui: PFNGLUNIFORM1UIPROC;
  glClearBufferData: PFNGLCLEARBUFFERDATAPROC;
  glDispatchCompute: PFNGLDISPATCHCOMPUTEPROC;
  glMemoryBarrier: PFNGLMEMORYBARRIERPROC;
  glGenBuffers: PFNGLGENBUFFERSPROC;
  glDeleteBuffers: PFNGLDELETEBUFFERSPROC;
  glBindBuffer: PFNGLBINDBUFFERPROC;
  glBufferData: PFNGLBUFFERDATAPROC;
  glBufferSubData: PFNGLBUFFERSUBDATAPROC;
  glCopyBufferSubData: PFNGLCOPYBUFFERSUBDATAPROC;
  glMapBufferRange: PFNGLMAPBUFFERRANGEPROC;
  glUnmapBuffer: PFNGLUNMAPBUFFERPROC;
  glBindBufferBase: PFNGLBINDBUFFERBASEPROC;
  glTexStorage2D: PFNGLTEXSTORAGE2DPROC;
  glTexStorage3D: PFNGLTEXSTORAGE3DPROC;
  glUniform3i: PFNGLUNIFORM3IPROC;
  glBindImageTexture: PFNGLBINDIMAGETEXTUREPROC;
  glActiveTexture: PFNGLACTIVETEXTUREPROC;
  glGetInteger64v: PFNGLGETINTEGER64VPROC;
  glGetIntegerv: PFNGLGETINTEGERVPROC;

var
  { Invariant '.' decimal settings for the JSON export floats - built once
    in the initialization below so a German / French OS locale never leaks
    a comma into the file. }
  GInvFS: TFormatSettings;


{ Small math helpers (kept local to avoid depending on System.Math.Vector) }

function IsLightColor(C: TAlphaColor): Boolean;
var
  R, G, B: Integer;
begin
  R := (C shr 16) and $FF;
  G := (C shr 8) and $FF;
  B := C and $FF;
  Result := (R + G + B) > 450; // average luminance > 150
end;

function ComputeInfoRect(W, H: Single; ASideRight: Boolean): TRectF;
var
  MaxW, InfoW, InfoX: Single;
begin
  MaxW := W - SIDEBAR_WIDTH - 32;
  InfoW := MaxW;
  if InfoW > INFO_PANEL_MAX_W then
    InfoW := INFO_PANEL_MAX_W;
  if InfoW < INFO_PANEL_MIN_W then
    InfoW := INFO_PANEL_MIN_W;
  if ASideRight then
    InfoX := 8
  else
    InfoX := 8 + SIDEBAR_WIDTH + 10;
  Result := RectF(InfoX, 6, InfoX + InfoW, 6 + INFO_PANEL_H);
end;

function ClampI(Value, Lo, Hi: Integer): Integer;
begin
  if Value < Lo then
    Result := Lo
  else if Value > Hi then
    Result := Hi
  else
    Result := Value;
end;

function ClampF(Value, Lo, Hi: Single): Single;
begin
  if Value < Lo then
    Result := Lo
  else if Value > Hi then
    Result := Hi
  else
    Result := Value;
end;
{ Default orbit distance of a world size: roughly 0.72 of the longer
  horizontal axis (in world units), so compact maps open framed close to
  the action and huge maps pull back far enough to read the whole field. }

function DefaultOrbitDist(GridX, GridZ: Integer): Single;
begin
  Result := 0.72 * Max(GridX, GridZ) * VOXEL_WORLD;
end;
{ Deterministic arena RNG: the terrain variant of every arena rebuild
  comes from this worker-thread-owned LCG - System.Random is not thread-safe
  and the layout must be reproducible for a given seed. }

var
  ArenaSeedState: Cardinal = $9E3779B9;

function ArenaRandom(N: Integer): Integer;
begin
  if N <= 0 then
    Exit(0);
  ArenaSeedState := ArenaSeedState * 1664525 + 1013904223;
  Result := (ArenaSeedState shr 16) mod Cardinal(N);
end;

function VecCross(const A, B: TVec3): TVec3;
begin
  Result.X := A.Y * B.Z - A.Z * B.Y;
  Result.Y := A.Z * B.X - A.X * B.Z;
  Result.Z := A.X * B.Y - A.Y * B.X;
end;

function VecDot(const A, B: TVec3): Single;
begin
  Result := A.X * B.X + A.Y * B.Y + A.Z * B.Z;
end;

function VecLen(const A: TVec3): Single;
begin
  Result := Sqrt(VecDot(A, A));
end;

function VecNormalize(const A: TVec3): TVec3;
var
  L: Single;
begin
  L := VecLen(A);
  if L < 0.000001 then
  begin
    Result.X := 0;
    Result.Y := 1;
    Result.Z := 0;
  end
  else
  begin
    Result.X := A.X / L;
    Result.Y := A.Y / L;
    Result.Z := A.Z / L;
  end;
end;

function CompileComputeShader(const Src: AnsiString): Cardinal;
var
  Shader: Cardinal;
  P: PAnsiChar;
  L, Ok: Integer;
  Log: array[0..2047] of AnsiChar;
begin
  Shader := glCreateShader(GL_COMPUTE_SHADER);
  P := PAnsiChar(Src);
  L := Length(Src);
  glShaderSource(Shader, 1, @P, @L);
  glCompileShader(Shader);
  glGetShaderiv(Shader, GL_COMPILE_STATUS, @Ok);
  if Ok = GL_FALSE then
  begin
    FillChar(Log, SizeOf(Log), 0);
    glGetShaderInfoLog(Shader, SizeOf(Log), nil, Log);
    glDeleteShader(Shader);
    raise Exception.Create('Compute Compile Error: ' + string(Log));
  end;
  Result := glCreateProgram();
  glAttachShader(Result, Shader);
  glLinkProgram(Result);
  glDeleteShader(Shader);
  glGetProgramiv(Result, GL_LINK_STATUS, @Ok);
  if Ok = GL_FALSE then
  begin
    FillChar(Log, SizeOf(Log), 0);
    glGetProgramInfoLog(Result, SizeOf(Log), nil, Log);
    glDeleteProgram(Result);
    raise Exception.Create('Program Link Error: ' + string(Log));
  end;
end;
{ TSkiaCatlingCommando3D }

constructor TSkiaCatlingCommando3D.Create(AOwner: TComponent);
var
  I: Integer;
begin
  inherited;
  FParamLock := TCriticalSection.Create;
  HitTest := True;
  CanFocus := True;

  FSelectedMaterial := TMaterialType.mtSand;
  FBrushRadius := 3;
  FGroundLevel := 0;
  FSidebarRight := True;
  FYaw := -1.32;
  FPitch := 0.44;
  FYawTgt := -1.32;
  FPitchTgt := 0.44;

  { Orbit distance scales with the active world size; both the eased value
  and its target start there (set again below once the grid constants are
  initialised). }
  FDist := 2.75;
  FDistTgt := 2.75;
  FTargetX := 0;
  FTargetY := 0;
  FTargetZ := 0;
  FLookX := 0;
  FLookY := 0;
  FLookZ := 0;
  FFxDirty := True;
  FTreesDirty := True;

  FVoxels[0] := 0;
  FVoxels[1] := 0;
  FPlanBuf := 0;
  FClaimBuf := 0;
  FCmdBuf := 0;
  FBlastQueue[0] := 0;
  FBlastQueue[1] := 0;
  FPickBuf := 0;
  FPickPBOs[0] := 0;
  FPickPBOs[1] := 0;
  FPickPBOs[2] := 0;
  FGridIndex := 0;
  FBlastIndex := 0;
  FFrame := 0;
  FCmdCount := 0;

  FOutputTex := 0;
  FTexWidth := 0;
  FTexHeight := 0;
  FPBOs[0] := 0;
  FPBOs[1] := 0;
  FPBOs[2] := 0;
  FPBOSize := 0;
  FPBOIndex := 0;
  FPBOFilled := 0;
  FPickFilled := 0;

  FPickIndex := 0;
  FPickMode := 0;
  FPickX := 0;
  FPickY := 0;
  FPickZ := 0;
  FPickNX := 0;
  FPickNY := 1;
  FPickNZ := 0;
  FPickGX := 0;
  FPickGZ := 0;

  FViewW := 0;
  FViewH := 0;
  FSimLastW := 0;
  FSimLastH := 0;
  FRenderResIndex := RENDER_RES_DEFAULT;
  FGLMaxTexSize := 0;
  FGPUFrameCount := 0;
  FOverUI := True;
  FShowInfoPanel := False;   // the info / FPS banner starts hidden
  FGPULastTime := 0;
  FRenderLastTime := 0;
  FGPURealFPS := 0;

  // ---- Sandbox battle extension ------------------------------------------
  FGridPreset := DEFAULT_GRID_PRESET;
  FGridX := WORLD_PRESETS[DEFAULT_GRID_PRESET][0];
  FGridY := WORLD_PRESETS[DEFAULT_GRID_PRESET][1];
  FGridZ := WORLD_PRESETS[DEFAULT_GRID_PRESET][2];
  FWorkX := FGridX div 4;
  FWorkY := FGridY div 4;
  FWorkZ := FGridZ div 4;
  FBoxMinX := -FGridX * 0.5 * VOXEL_WORLD;
  FBoxMinY := -FGridY * 0.5 * VOXEL_WORLD;
  FBoxMinZ := -FGridZ * 0.5 * VOXEL_WORLD;
  FBoxMaxX := FGridX * 0.5 * VOXEL_WORLD;
  FBoxMaxY := FGridY * 0.5 * VOXEL_WORLD;
  FBoxMaxZ := FGridZ * 0.5 * VOXEL_WORLD;
  { Startup orbit distance scales with the active world size; the look-at
  starts on the ground surface of the player base column (the base line
  falls back to the default ground formula until the first arena build
  reports the real one - the arena reset below re-focuses it). }
  FDist := DefaultOrbitDist(FGridX, FGridZ);
  FDistTgt := FDist;
  FLastFrameTime := 0;
  FTickAccum := 0;
  FGame := TSandboxGame.Create;
  { Optional local .glb soldier models: probe both side files once. A
    missing file / empty point set keeps the procedural catling SDF of
    that side - the sides resolve independently. }
  FModelProgram := 0;
  FModelPtBuf := 0;
  FModelXfBuf := 0;
  FModelSide[0] := False;
  FModelSide[1] := False;
  FModelPtCount[0] := 0;
  FModelPtCount[1] := 0;
  FModelScale[0] := 1.0;
  FModelScale[1] := 1.0;
  FModelStripY[0] := 0.8;
  FModelStripY[1] := 0.8;
  FModelMaxLY[0] := 1.7;
  FModelMaxLY[1] := 1.7;
  FModelMaxLen[0] := 2.2;
  FModelMaxLen[1] := 2.2;
  FModelXfCount := 0;
  FModelSplatTotal := 0;
  { contact shadows: no program / buffer yet, no records }
  FShadowProgram := 0;
  FShadowBuf := 0;
  FShadowCount := 0;
  LoadSideModels;
  FPropScroll := 0;
  FSelectedPropPath := '';
  FSelectedPropLabel := '';
  { placement + instance state: no prop picked yet, empty cloud cache and
    no placed entries; the map provenance starts at the default preset }
  FPropPlaceYaw := 0;
  for I := 0 to PROP_CLOUD_SLOTS - 1 do
  begin
    FPropCloudPath[I] := '';
    FPropCloudPts[I] := 0;
    FPropCloudRadius[I] := 0;
  end;
  FPropCloudNext := 0;
  FPropCloudDirty := False;
  SetLength(FPropCloudData, PROP_CLOUD_SLOTS * MAX_MODEL_PTS * MODEL_PT_FLOATS);
  if Length(FPropCloudData) > 0 then
    FillChar(FPropCloudData[0], Length(FPropCloudData) * SizeOf(Single), 0);
  SetLength(FPlacedProps, 0);
  FNextPropID := 1;
  FMapSource := 'preset';
  FMapExportName := '';
  FOpenRARelPath := '';
  FPendingPropPlace := False;
  FPendingPropRotate := False;
  FPendingPropDestroy := False;
  FPendingPropDeselect := False;
  FPendingPropSave := False;
  FPendingPropLoad := False;
  FPendingPropSavePath := '';
  FPendingPropLoadPath := '';
  FSharedPropSelCount := 0;
  FSharedPropSelLabel := '';
  FSharedPropSelRepair := False;
  ScanBuildPropFolders;
  FMode := sbmBuild;

  FSharedSelCount := 0;
  FPendingGameMode := -1;
  // The first simulation tick applies the default world preset, which creates
  // the heightmap + occupancy textures and queues the arena.
  FPendingWorldSize := DEFAULT_GRID_PRESET;
  FPendingSpawnUnit := 0;
  FPendingMoveOrder := False;
  FPendingMoveX := -1;
  FPendingMoveZ := -1;
  FPendingMortar := False;
  FPendingRocket := False;
  FPendingDeselect := False;
  FPendingSelectClick := False;
  FPendingSelectShift := False;
  FPendingDigRelease := False;   // no dig release pending
  FDigStartMode := 0;            // ... and no captured start point
  FDigStartPX := 0;
  FDigStartPY := 0;
  FDigStartPZ := 0;
  FDigStartGX := 0;
  FDigStartGZ := 0;
  FDigDragUI := False;
  { command bar: no pick mode armed, no pending actions, nothing selected }
  FCmdBarPick := 0;
  FPendingCmdAction := 0;
  FPendingCmdPick := 0;
  FCmdFieldPress := False;
  FCmdTunStartMode := 0;
  FCmdTunStartPX := 0;
  FCmdTunStartPY := 0;
  FCmdTunStartPZ := 0;
  FCmdTunStartGX := 0;
  FCmdTunStartGZ := 0;
  FSharedSelKinds := 0;
  FSharedPickMode := 0;          // published pick starts invalid
  FSharedPickX := 0;
  FSharedPickY := 0;
  FSharedPickZ := 0;
  FSharedPickGX := 0;
  FSharedPickGZ := 0;
  FPendingMortarCharge := -1;
  FillChar(FKeys, SizeOf(FKeys), 0);
  FSelectDrag := False;
  FSelectMoved := 0;
  FSelectTool := True;   // the selection tool starts active
  FMortarCharge := 0;      // Blast is the default mortar charge
  FSelectX0 := 0;
  FSelectY0 := 0;
  FSelectX1 := 0;
  FSelectY1 := 0;
  FOrbitMoved := 0;
  // direct control + culling state
  FPendingControlToggle := False;
  FControlledActive := False;
  FControlCam := 0;
  FPendingControlExit := False;
  FSharedControlCam := 0;
  FPendingControlFire := False;
  FPendingControlDig := False;
  FChaseYaw := 0;
  FMaxActiveY := 24;
  FTMax := 320.0;
  FSdfUnitBuf := 0;
  FSdfUnitCount := 0;
  FFxBuf := 0;   // FX SSBO created in InitOffscreenGL
  FTreeBuf := 0; // tree SSBO created in InitOffscreenGL
  FTreeCount := 0;
  FProjTrailBuf := 0; // projectile trail SSBO created in InitOffscreenGL
  FProjTrailCount := 0;
  { Clouds start faded out; the worker eases the value toward the
    Settings toggle so the first frames fade the layer in gently. }
  FCloudFade := 0;
  FBrickBuf := 0; // brick occupancy SSBO created in InitOffscreenGL
  { Right-hand PageControl: start on the Play page with default settings
    (13.0h = bright day, clouds and fog of war on). }
  FPage := 0;
  FSettings.InvertMouseX := False;
  FSettings.InvertMouseY := False;
  FSettings.InvertWheelZoom := False;
  FSettings.CameraSpeed := 1.0;
  FSettings.ShowClouds := True;
  FSettings.EnableFogOfWar := True;
  FSettings.TimeOfDay := 13.0;
  FSettings.RenderStyle := 0;
  FSettings.WeatherMode := 0;
  FSettings.FpsCap := 60;   // default render rate limit (Settings tab)
  TargetFPS := FSettings.FpsCap;
  FSettings.MaxUnitsPerSide := 256;   // symmetric army cap (Settings tab)
  { Fullscreen mirror starts windowed; the toggle flips it on the main
    thread and the host form follows through OnFullscreenToggle. }
  FFullscreenOn := False;
  FOnFullscreenToggle := nil;
  { Startup forward of the symmetric unit cap - the worker refresh below
    re-applies it every tick, so later Settings changes arrive on their
    own (SetMaxUnitsPerSide clamps into 100..1000). }
  FGame.SetMaxUnitsPerSide(FSettings.MaxUnitsPerSide);
  FSettingsDirty := False;
  FCameraMoving := False;
  FCameraLastMove := 0;
  FHeightTex := 0;
  FSurfaceTex := 0;
  FBedTex := 0;
  FOccTex := 0;
  FHeightPBOs[0] := 0;
  FHeightPBOs[1] := 0;
  FHeightPBOs[2] := 0;
  FSurfPBOs[0] := 0;
  FSurfPBOs[1] := 0;
  FSurfPBOs[2] := 0;
  FBedPBOs[0] := 0;
  FBedPBOs[1] := 0;
  FBedPBOs[2] := 0;
  FHeightPBOIndex := 0;
  FSurfPBOIndex := 0;
  FBedPBOIndex := 0;
  FHeightFilled := 0;
  FSurfFilled := 0;
  FBedFilled := 0;

  FHeightValid := False;
  FMinimapImage := nil;
  FMinimapDirty := True;
  FWorldComboOpen := False;
  FWorldComboScroll := 0;
  FArenaSeed := -1;   // -1 = draw a fresh random terrain variant each rebuild
  FMapBiome := 0;     // desert until the first arena build
  FWaterLevel := 0;   // no waterline absorption until the first arena build
  { OpenRA import state: no pending load, no status line yet. }
  FPendingOpenRALoad := False;
  FPendingOpenRAPath := '';
  FOpenRAStatus := '';
  FOpenRAStatusFrames := 0;
  FOpenRABuildQueued := False;
  FFogBuf := 0;       // fog SSBO created in InitOffscreenGL
  FHeightProgram := 0;
  FOccProgram := 0;
  FUnitsProgram := 0;
  FLocCmd_Grid := 0;
  FLocDet_Grid := 0;
  FLocPlan_Grid := 0;
  FLocPhys_Grid := 0;
  FLocR_Grid := 0;
  FLocHeight_Grid := 0;
  FLocOcc_Grid := 0;
  FLocUnits_Grid := 0;
  FLocUnits_Start := 0;
  FLocUnits_Count := 0;
  FLocUnits_Phase := 0;
  FCpuBlastBuf := 0;
  FUnitStampBuf := 0;
  FCpuBlastData[0] := 0;
  FStampData[0] := 0;
  FStampData[1] := 0;
  FillChar(FCamEye, SizeOf(FCamEye), 0);
  FillChar(FCamFwd, SizeOf(FCamFwd), 0);
  FillChar(FCamRight, SizeOf(FCamRight), 0);
  FillChar(FCamUp, SizeOf(FCamUp), 0);
  FCamTanX := 0;
  FCamTanY := 0;
  FocusCameraOnPlayerBase;
  // Auto-load the battle arena so the control starts as a playable sandbox
  // skirmish the moment it is dropped on a form with Active := True.
  FPendingPreset := 1 + Ord(TPowder3DPreset.pdArena);
end;

destructor TSkiaCatlingCommando3D.Destroy;
begin
  // inherited first: stops the render thread before we release the GL context
  inherited;
  CleanupOffscreenGL;
  FreeAndNil(FGame);
  FParamLock.Free;
end;

function TSkiaCatlingCommando3D.GetRealFPS: Integer;
begin
  if Active and (FGPURealFPS > 0) then
    Result := FGPURealFPS
  else
    Result := inherited RealFPS;
end;

procedure TSkiaCatlingCommando3D.SetSelectedMaterial(Value: TMaterialType);
begin
  FParamLock.Acquire;
  try
    FSelectedMaterial := Value;
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaCatlingCommando3D.SetBrushRadius(Value: Integer);
begin
  FParamLock.Acquire;
  try
    FBrushRadius := ClampI(Value, 1, 10);
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaCatlingCommando3D.SetGroundLevel(Value: Integer);
begin
  FParamLock.Acquire;
  try
    FGroundLevel := ClampI(Value, 0, FGridY - 1);
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaCatlingCommando3D.SetSidebarRight(Value: Boolean);
begin
  FParamLock.Acquire;
  try
    FSidebarRight := Value;
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaCatlingCommando3D.LoadPreset(APreset: TPowder3DPreset);
begin
  FParamLock.Acquire;
  try
    FPendingPreset := 1 + Ord(APreset);
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaCatlingCommando3D.ResetSimulation;
begin
  FParamLock.Acquire;
  try
    FPendingClear := True;
  finally
    FParamLock.Release;
  end;
end;

function TSkiaCatlingCommando3D.GetMaterialName(MatType: TMaterialType): string;
begin
  case MatType of
    TMaterialType.mtEmpty:
      Result := 'Air';
    TMaterialType.mtSand:
      Result := 'Sand';
    TMaterialType.mtWater:
      Result := 'Water';
    TMaterialType.mtWall:
      Result := 'Wall';
    TMaterialType.mtWood:
      Result := 'Wood';
    TMaterialType.mtFire:
      Result := 'Fire';
    TMaterialType.mtPowder:
      Result := 'Gunpowder';
    TMaterialType.mtNitro:
      Result := 'Nitro';
    TMaterialType.mtTap:
      Result := 'Tap';
    TMaterialType.mtEraser:
      Result := 'Eraser';
    TMaterialType.mtOil:
      Result := 'Oil';
    TMaterialType.mtLava:
      Result := 'Lava';
    TMaterialType.mtSteam:
      Result := 'Steam';
    TMaterialType.mtAcid:
      Result := 'Acid';
    TMaterialType.mtSalt:
      Result := 'Salt';
    TMaterialType.mtPlant:
      Result := 'Plant';
    TMaterialType.mtIce:
      Result := 'Ice';
    TMaterialType.mtArmorP:
      Result := 'Armor';
    TMaterialType.mtArmorE:
      Result := 'Enemy Armor';
    TMaterialType.mtSoil:
      Result := 'Soil';
    TMaterialType.mtSnow:
      Result := 'Snow';
  else
    Result := 'Unknown';
  end;
end;

function TSkiaCatlingCommando3D.InitOffscreenGL: Boolean;
var
  PFD: TPixelFormatDescriptor;
  PF: Integer;
  TempCtx: hglrc;
  wglCreateContextAttribsARB: PFNWGLCREATECONTEXTATTRIBSARBPROC;
  ZeroVal: Cardinal;
  MaxTex: Integer;
begin
  if FGLInitialized then
    Exit(True);
  if FGLFailed then
    Exit(False);
  try
    FDummyWnd := CreateWindowEx(0, 'STATIC', 'SkiaGLPowder3DDummy', WS_POPUP, 0, 0, 16, 16, 0, 0, HInstance, nil);
    if FDummyWnd = 0 then
      raise Exception.Create('CreateWindowEx failed');
    FDummyDC := GetDC(FDummyWnd);
    FillChar(PFD, SizeOf(PFD), 0);
    PFD.nSize := SizeOf(PFD);
    PFD.nVersion := 1;
    PFD.dwFlags := PFD_DRAW_TO_WINDOW or PFD_SUPPORT_OPENGL or PFD_DOUBLEBUFFER;
    PFD.iPixelType := PFD_TYPE_RGBA;
    PFD.cColorBits := 32;
    PF := ChoosePixelFormat(FDummyDC, @PFD);
    SetPixelFormat(FDummyDC, PF, @PFD);
    TempCtx := wglCreateContext(FDummyDC);
    wglMakeCurrent(FDummyDC, TempCtx);
    wglCreateContextAttribsARB := wglGetProcAddress('wglCreateContextAttribsARB');
    if Assigned(wglCreateContextAttribsARB) then
    begin
      FGLContext := wglCreateContextAttribsARB(FDummyDC, 0, @GL43_ATTRIBS);
      wglMakeCurrent(0, 0);
      wglDeleteContext(TempCtx);
      wglMakeCurrent(FDummyDC, FGLContext);
    end
    else
      FGLContext := TempCtx;
    glCreateShader := wglGetProcAddress('glCreateShader');
    glShaderSource := wglGetProcAddress('glShaderSource');
    glCompileShader := wglGetProcAddress('glCompileShader');
    glDeleteShader := wglGetProcAddress('glDeleteShader');
    glGetShaderiv := wglGetProcAddress('glGetShaderiv');
    glGetShaderInfoLog := wglGetProcAddress('glGetShaderInfoLog');
    glCreateProgram := wglGetProcAddress('glCreateProgram');
    glAttachShader := wglGetProcAddress('glAttachShader');
    glLinkProgram := wglGetProcAddress('glLinkProgram');
    glDeleteProgram := wglGetProcAddress('glDeleteProgram');
    glGetProgramiv := wglGetProcAddress('glGetProgramiv');
    glGetProgramInfoLog := wglGetProcAddress('glGetProgramInfoLog');
    glUseProgram := wglGetProcAddress('glUseProgram');
    glGetUniformLocation := wglGetProcAddress('glGetUniformLocation');
    glUniform1f := wglGetProcAddress('glUniform1f');
    glUniform2f := wglGetProcAddress('glUniform2f');
    glUniform3f := wglGetProcAddress('glUniform3f');
    glUniform4fv := wglGetProcAddress('glUniform4fv');
    glUniform1i := wglGetProcAddress('glUniform1i');
    glUniform1ui := wglGetProcAddress('glUniform1ui');
    glClearBufferData := wglGetProcAddress('glClearBufferData');
    glDispatchCompute := wglGetProcAddress('glDispatchCompute');
    glMemoryBarrier := wglGetProcAddress('glMemoryBarrier');
    glGenBuffers := wglGetProcAddress('glGenBuffers');
    glDeleteBuffers := wglGetProcAddress('glDeleteBuffers');
    glBindBuffer := wglGetProcAddress('glBindBuffer');
    glBufferData := wglGetProcAddress('glBufferData');
    glBufferSubData := wglGetProcAddress('glBufferSubData');
    glCopyBufferSubData := wglGetProcAddress('glCopyBufferSubData');
    glMapBufferRange := wglGetProcAddress('glMapBufferRange');
    glUnmapBuffer := wglGetProcAddress('glUnmapBuffer');
    glBindBufferBase := wglGetProcAddress('glBindBufferBase');
    glTexStorage2D := wglGetProcAddress('glTexStorage2D');
    glTexStorage3D := wglGetProcAddress('glTexStorage3D');
    glUniform3i := wglGetProcAddress('glUniform3i');
    glBindImageTexture := wglGetProcAddress('glBindImageTexture');
    // glActiveTexture (GL 1.3): try wglGetProcAddress first; some drivers only
    // expose it via the opengl32.dll export table, so fall back to
    // LoadLibrary+GetProcAddress if wglGetProcAddress returns nil.
    glActiveTexture := wglGetProcAddress('glActiveTexture');
    if not Assigned(glActiveTexture) then
      glActiveTexture := GetProcAddress(LoadLibrary('opengl32.dll'), 'glActiveTexture');
    // glGetInteger64v (GL 3.0+): optional loader for the SSBO size limit query
    glGetInteger64v := wglGetProcAddress('glGetInteger64v');
    // glGetIntegerv (GL 1.0): render preset clamp against GL_MAX_TEXTURE_SIZE
    glGetIntegerv := wglGetProcAddress('glGetIntegerv');
    if not Assigned(glGetIntegerv) then
      glGetIntegerv := GetProcAddress(LoadLibrary('opengl32.dll'), 'glGetIntegerv');
    if Assigned(glGetIntegerv) then
    begin
      MaxTex := 0;
      glGetIntegerv(GL_MAX_TEXTURE_SIZE, @MaxTex);
      if MaxTex > 0 then
        FGLMaxTexSize := MaxTex;
    end;
    if not Assigned(glDispatchCompute) or not Assigned(glBindImageTexture) then
      raise Exception.Create('OpenGL 4.3 Compute Shader nicht unterstuetzt');
    if not Assigned(glMapBufferRange) or not Assigned(glUnmapBuffer) then
      raise Exception.Create('OpenGL PBO (glMapBufferRange) nicht unterstuetzt');
    if not Assigned(glActiveTexture) then
      raise Exception.Create('glActiveTexture nicht unterstuetzt (OpenGL 1.3 erforderlich)');
    if not Assigned(glUniform1ui) then
      raise Exception.Create('glUniform1ui nicht unterstuetzt (OpenGL 3.0 erforderlich)');
    if not Assigned(glClearBufferData) then
      raise Exception.Create('glClearBufferData nicht unterstuetzt (OpenGL 4.3 erforderlich)');
    if not Assigned(glCopyBufferSubData) then
      raise Exception.Create('glCopyBufferSubData nicht unterstuetzt (OpenGL 3.1 erforderlich)');
    if not Assigned(glTexStorage2D) then
      raise Exception.Create('glTexStorage2D nicht unterstuetzt (OpenGL 4.2 erforderlich)');
    if not Assigned(glTexStorage3D) then
      raise Exception.Create('glTexStorage3D nicht unterstuetzt (OpenGL 4.2 erforderlich)');
    if not Assigned(glUniform3i) then
      raise Exception.Create('glUniform3i nicht unterstuetzt');

    // ---- Compile the five compute passes ---------------------------------
    FCmdProgram := CompileComputeShader(SRC_COMMANDS);
    FDetonateProgram := CompileComputeShader(SRC_DETONATE);
    FPlanProgram := CompileComputeShader(SRC_PLAN);
    FPhysProgram := CompileComputeShader(SRC_PHYSICS);
    FRenderProgram := CompileComputeShader(SRC_RENDER);
    FHeightProgram := CompileComputeShader(SRC_HEIGHTMAP);
    FOccProgram := CompileComputeShader(SRC_OCCUPANCY);
    FUnitsProgram := CompileComputeShader(SRC_UNITS);
    { Point-splat pass of the optional .glb soldier models - compiled even
      when no model file loaded (the dispatch below is count-gated). }
    FModelProgram := CompileComputeShader(SRC_MODELS);
    { Grounded contact shadows of the living units (drawn after the main
      render pass, before the model splats). }
    FShadowProgram := CompileComputeShader(SRC_SHADOWS);
    FLocCmd_Frame := glGetUniformLocation(FCmdProgram, 'uFrame');
    FLocCmd_Count := glGetUniformLocation(FCmdProgram, 'uCmdCount');
    FLocCmd_Grid := glGetUniformLocation(FCmdProgram, 'uGridDim');
    FLocDet_Frame := glGetUniformLocation(FDetonateProgram, 'uFrame');
    FLocDet_Grid := glGetUniformLocation(FDetonateProgram, 'uGridDim');
    FLocPlan_Frame := glGetUniformLocation(FPlanProgram, 'uFrame');
    FLocPlan_Grid := glGetUniformLocation(FPlanProgram, 'uGridDim');
    FLocPlan_Water := glGetUniformLocation(FPlanProgram, 'uWaterLevel');
    FLocPhys_Frame := glGetUniformLocation(FPhysProgram, 'uFrame');
    FLocPhys_Grid := glGetUniformLocation(FPhysProgram, 'uGridDim');
    FLocPhys_Water := glGetUniformLocation(FPhysProgram, 'uWaterLevel');
    FLocPhys_TimeOfDay := glGetUniformLocation(FPhysProgram, 'uTimeOfDay');
    FLocPhys_Weather := glGetUniformLocation(FPhysProgram, 'uWeather');
    FLocPhys_FlashCount := glGetUniformLocation(FPhysProgram, 'uFlashCount');
    FLocPhys_FlashPosRad := glGetUniformLocation(FPhysProgram, 'uFlashPosRad[0]');
    FLocR_Res := glGetUniformLocation(FRenderProgram, 'uRes');
    FLocR_CamPos := glGetUniformLocation(FRenderProgram, 'uCamPos');
    FLocR_CamFwd := glGetUniformLocation(FRenderProgram, 'uCamFwd');
    FLocR_CamRight := glGetUniformLocation(FRenderProgram, 'uCamRight');
    FLocR_CamUp := glGetUniformLocation(FRenderProgram, 'uCamUp');
    FLocR_TanFov := glGetUniformLocation(FRenderProgram, 'uTanFov');
    FLocR_Time := glGetUniformLocation(FRenderProgram, 'uTime');
    FLocR_GroundY := glGetUniformLocation(FRenderProgram, 'uGroundY');
    FLocR_MousePix := glGetUniformLocation(FRenderProgram, 'uMousePix');
    FLocR_PickActive := glGetUniformLocation(FRenderProgram, 'uPickActive');
    FLocR_CursorPos := glGetUniformLocation(FRenderProgram, 'uCursorPos');
    FLocR_CursorRadius := glGetUniformLocation(FRenderProgram, 'uCursorRadius');
    FLocR_CursorVisible := glGetUniformLocation(FRenderProgram, 'uCursorVisible');
    FLocR_Grid := glGetUniformLocation(FRenderProgram, 'uGridDim');
    // ray clip height of the active-region bounding box
    FLocR_MaxActiveY := glGetUniformLocation(FRenderProgram, 'uMaxActiveY');
    FLocR_TMax := glGetUniformLocation(FRenderProgram, 'uTMax');
    FLocR_UnitCount := glGetUniformLocation(FRenderProgram, 'uUnitCount');
    FLocR_Night := glGetUniformLocation(FRenderProgram, 'uNight');
    FLocR_Biome := glGetUniformLocation(FRenderProgram, 'uBiome');
    FLocR_FogActive := glGetUniformLocation(FRenderProgram, 'uFogActive');
    FLocR_FlashCount := glGetUniformLocation(FRenderProgram, 'uFlashCount');
    FLocR_FlashPosRad := glGetUniformLocation(FRenderProgram, 'uFlashPosRad[0]');
    FLocR_FlashColInt := glGetUniformLocation(FRenderProgram, 'uFlashColInt[0]');
    FLocR_TimeOfDay := glGetUniformLocation(FRenderProgram, 'uTimeOfDay');
    FLocR_ShowClouds := glGetUniformLocation(FRenderProgram, 'uShowClouds');
    FLocR_CloudFade := glGetUniformLocation(FRenderProgram, 'uCloudFade');
    FLocR_ProjCount := glGetUniformLocation(FRenderProgram, 'uProjCount');
    FLocR_RenderStyle := glGetUniformLocation(FRenderProgram, 'uRenderStyle');
    FLocR_Weather := glGetUniformLocation(FRenderProgram, 'uWeather');
    FLocR_TreeCount := glGetUniformLocation(FRenderProgram, 'uTreeCount');
    { SRC_MODELS splat pass uniforms (camera mirrors SRC_RENDER). }
    FLocM_Res := glGetUniformLocation(FModelProgram, 'uRes');
    FLocM_CamPos := glGetUniformLocation(FModelProgram, 'uCamPos');
    FLocM_CamFwd := glGetUniformLocation(FModelProgram, 'uCamFwd');
    FLocM_CamRight := glGetUniformLocation(FModelProgram, 'uCamRight');
    FLocM_CamUp := glGetUniformLocation(FModelProgram, 'uCamUp');
    FLocM_TanFov := glGetUniformLocation(FModelProgram, 'uTanFov');
    FLocM_UnitCount := glGetUniformLocation(FModelProgram, 'uModelUnitCount');
    FLocM_FogActive := glGetUniformLocation(FModelProgram, 'uFogActive');
    FLocM_Grid := glGetUniformLocation(FModelProgram, 'uGridDim');
    FLocM_Time := glGetUniformLocation(FModelProgram, 'uTime');
    FLocM_Dim0 := glGetUniformLocation(FModelProgram, 'uModelDim0');
    FLocM_Dim1 := glGetUniformLocation(FModelProgram, 'uModelDim1');
    { SRC_SHADOWS contact shadow pass uniforms (camera + sun direction). }
    FLocS_Res := glGetUniformLocation(FShadowProgram, 'uRes');
    FLocS_CamPos := glGetUniformLocation(FShadowProgram, 'uCamPos');
    FLocS_CamFwd := glGetUniformLocation(FShadowProgram, 'uCamFwd');
    FLocS_CamRight := glGetUniformLocation(FShadowProgram, 'uCamRight');
    FLocS_CamUp := glGetUniformLocation(FShadowProgram, 'uCamUp');
    FLocS_TanFov := glGetUniformLocation(FShadowProgram, 'uTanFov');
    FLocS_Count := glGetUniformLocation(FShadowProgram, 'uShadowCount');
    FLocS_TimeOfDay := glGetUniformLocation(FShadowProgram, 'uTimeOfDay');
    FLocS_Grid := glGetUniformLocation(FShadowProgram, 'uGridDim');
    FLocHeight_Grid := glGetUniformLocation(FHeightProgram, 'uGridDim');
    FLocOcc_Grid := glGetUniformLocation(FOccProgram, 'uGridDim');
    FLocUnits_Grid := glGetUniformLocation(FUnitsProgram, 'uGridDim');
    FLocUnits_Start := glGetUniformLocation(FUnitsProgram, 'uStampStart');
    FLocUnits_Count := glGetUniformLocation(FUnitsProgram, 'uStampCount');
    FLocUnits_Phase := glGetUniformLocation(FUnitsProgram, 'uStampPhase');

    // ---- Create the GPU buffers -------------------------------------------
    // Ping-pong voxel SSBOs: one uint32 per voxel, zeroed = MAT_EMPTY.
    // Allocated for the ACTIVE world preset (Int64 byte sizes - a
    // 2048x48x2048 test world needs ~786 MB per buffer, which still fits
    // 64-bit size types but must never be multiplied in 32-bit
    // intermediates); ApplyWorldSize reallocates them cleanly on every
    // preset switch (with the OOM fallback). The active region is
    // addressed through the uGridDim uniform.
    ZeroVal := 0;
    if not CreateZeroSSBO(FVoxels[0], NativeInt(Int64(FGridX) * FGridY * FGridZ * 4), ZeroVal) then
      raise Exception.Create('Voxel SSBO 0 allocation failed (VRAM?)');
    if not CreateZeroSSBO(FVoxels[1], NativeInt(Int64(FGridX) * FGridY * FGridZ * 4), ZeroVal) then
      raise Exception.Create('Voxel SSBO 1 allocation failed (VRAM?)');
    if not CreateZeroSSBO(FPlanBuf, NativeInt(Int64(FGridX) * FGridY * FGridZ * 4), ZeroVal) then
      raise Exception.Create('Plan SSBO allocation failed (VRAM?)');
    if not CreateZeroSSBO(FClaimBuf, NativeInt(Int64(FGridX) * FGridY * FGridZ * 4), CLAIM_NONE_VALUE) then
      raise Exception.Create('Claim SSBO allocation failed (VRAM?)');
    CreateZeroSSBO(FBlastQueue[0], BLAST_QUEUE_UINTS * 4, ZeroVal);
    CreateZeroSSBO(FBlastQueue[1], BLAST_QUEUE_UINTS * 4, ZeroVal);
    CreateZeroSSBO(FPickBuf, PICK_DATA_BYTES, ZeroVal);

    // CPU blast queue of the game layer (binding 8) + unit voxel stamps
    // (binding 9), both re-uploaded every simulation tick: the buffers are
    // preallocated at the caps below and every tick uploads only the active
    // prefix through glBufferSubData - the shaders bound their reads by the
    // count header / count uniform, so the stale tail is never read.
    glGenBuffers(1, @FCpuBlastBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FCpuBlastBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, NativeInt((1 + MAX_CPU_BLASTS * 3) * 4), nil, GL_DYNAMIC_COPY);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 8, FCpuBlastBuf);
    glGenBuffers(1, @FUnitStampBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FUnitStampBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, NativeInt((2 + MAX_UNIT_STAMPS * 4) * 4), nil, GL_DYNAMIC_COPY);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 9, FUnitStampBuf);
    // SDF unit render buffer (15-float records)
    glGenBuffers(1, @FSdfUnitBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FSdfUnitBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, NativeInt(MAX_SDF_UNITS * SDF_UNIT_FLOATS * 4), nil, GL_DYNAMIC_COPY);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 10, FSdfUnitBuf);
    // FX render buffer - track marks + dust puffs
    glGenBuffers(1, @FFxBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FFxBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, FX_FLOATS * 4, nil, GL_DYNAMIC_COPY);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 11, FFxBuf);
    // Hybrid SDF tree canopy buffer (8-float records, binding 13)
    glGenBuffers(1, @FTreeBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FTreeBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, MAX_TREES * TREE_FLOATS * 4, nil, GL_DYNAMIC_COPY);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 13, FTreeBuf);
    // Active projectile trail buffer (8-float records, binding 15)
    glGenBuffers(1, @FProjTrailBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FProjTrailBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, MAX_PROJ_TRAILS * PROJ_TRAIL_FLOATS * 4, nil, GL_DYNAMIC_COPY);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 15, FProjTrailBuf);
    // Optional .glb soldier models: the point clouds (8 floats per point)
    // live in one shared buffer (binding 16) - the two side clouds at
    // slots 0 / 1 (static, resolved at startup) and the cached Build-tab
    // prop clouds behind them (re-uploaded on demand through the dirty
    // flag, see UploadPropClouds). The per-frame transform records of
    // soldiers + props ride the ModelXf SSBO (binding 17).
    glGenBuffers(1, @FModelPtBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FModelPtBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, (2 + PROP_CLOUD_SLOTS) * MAX_MODEL_PTS * MODEL_PT_FLOATS * 4, nil, GL_DYNAMIC_COPY);
    glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, 2 * MAX_MODEL_PTS * MODEL_PT_FLOATS * 4, @FModelPtData[0]);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, MODEL_PT_BINDING, FModelPtBuf);
    glGenBuffers(1, @FModelXfBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FModelXfBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, MAX_MODEL_UNITS * MODEL_XF_FLOATS * 4, nil, GL_DYNAMIC_COPY);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, MODEL_XF_BINDING, FModelXfBuf);
    // Contact shadow records (binding 18) - refilled every render frame.
    glGenBuffers(1, @FShadowBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FShadowBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, MAX_SHADOW_RECS * SHADOW_REC_FLOATS * 4, nil, GL_DYNAMIC_COPY);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, SHADOW_BINDING, FShadowBuf);
    // Brick occupancy mask (4x4x4 bricks, binding 14) - sized for the
    // active grid; ApplyWorldSize reallocates it on every preset switch.
    glGenBuffers(1, @FBrickBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FBrickBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, NativeInt(((FGridX + 3) div 4) * ((FGridY + 3) div 4) * ((FGridZ + 3) div 4)) * 4, nil, GL_DYNAMIC_COPY);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, BRICK_OCC_BINDING, FBrickBuf);
    ResetBrickOccupancy;
    // Fog of war grid (visibility states 0/1/2 per coarse cell), sized for
    // the active world preset; ApplyWorldSize reallocates it on preset
    // switches and every tick uploads the prefix through glBufferSubData.
    glGenBuffers(1, @FFogBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FFogBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, NativeInt(((FGridX + FOG_CELL - 1) div FOG_CELL) * ((FGridZ + FOG_CELL - 1) div FOG_CELL)) * 4, nil, GL_DYNAMIC_COPY);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 12, FFogBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);

    // Command upload buffer (CPU writes, GPU reads)
    glGenBuffers(1, @FCmdBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FCmdBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, NativeInt(MAX_COMMANDS * CMD_FIELD_COUNT * 4), nil, GL_DYNAMIC_COPY);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);

    // Pick readback PBO ping-pong (tiny 32-byte transfers)
    glGenBuffers(3, @FPickPBOs[0]);
    for MaxTex := 0 to 2 do
    begin
      glBindBuffer(GL_PIXEL_PACK_BUFFER, FPickPBOs[MaxTex]);
      glBufferData(GL_PIXEL_PACK_BUFFER, PICK_DATA_BYTES, nil, GL_STREAM_READ);
    end;
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    FPickIndex := 0;
    FPickFilled := 0;


    FGLInitialized := True;
    Result := True;
  except
    on E: Exception do
    begin
      FErrorMsg := E.Message;
      FGLFailed := True;
      Result := False;
    end;
  end;
end;
{ Allocates a zero-filled SSBO of SizeBytes and clears it on the GPU.
  OOM safety: after glBufferData the error flag is checked - when the driver
  reports GL_OUT_OF_MEMORY (VRAM exhausted) or GL_INVALID_VALUE (size
  beyond GL_MAX_SHADER_STORAGE_BLOCK_SIZE / driver limit) the buffer is
  deleted again and False is returned so the caller can fall back to the
  previous world preset instead of crashing or rendering garbage. }

function TSkiaCatlingCommando3D.CreateZeroSSBO(var Buf: Cardinal; SizeBytes: NativeInt; ClearValue: Cardinal): Boolean;
var
  Err: Cardinal;
begin
  Result := False;
  glGetError; // clear any stale error before the allocation
  glGenBuffers(1, @Buf);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, Buf);
  glBufferData(GL_SHADER_STORAGE_BUFFER, SizeBytes, nil, GL_DYNAMIC_COPY);
  Err := glGetError;
  if (Err = GL_OUT_OF_MEMORY) or (Err = GL_INVALID_VALUE) then
  begin
    // allocation rejected: delete the (possibly half-created) buffer again
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
    glDeleteBuffers(1, @Buf);
    Buf := 0;
    Exit(False);
  end;
  // Zero-CPU initialization on the GPU (takes only
  // milliseconds even for multi-megabyte buffers).
  glClearBufferData(GL_SHADER_STORAGE_BUFFER, GL_R32UI, GL_RED_INTEGER, GL_UNSIGNED_INT, @ClearValue);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
  glGetError; // swallow benign errors of the clear (buffer is allocated)
  Result := True;
end;

procedure TSkiaCatlingCommando3D.CleanupOffscreenGL;
begin
  if FGLContext <> 0 then
  begin
    try
      if (FDummyDC <> 0) and wglMakeCurrent(FDummyDC, FGLContext) then
      begin
        if FCmdProgram <> 0 then
          glDeleteProgram(FCmdProgram);
        if FDetonateProgram <> 0 then
          glDeleteProgram(FDetonateProgram);
        if FPlanProgram <> 0 then
          glDeleteProgram(FPlanProgram);
        if FPhysProgram <> 0 then
          glDeleteProgram(FPhysProgram);
        if FRenderProgram <> 0 then
          glDeleteProgram(FRenderProgram);
        if FHeightProgram <> 0 then
          glDeleteProgram(FHeightProgram);
        if FOccProgram <> 0 then
          glDeleteProgram(FOccProgram);
        if FUnitsProgram <> 0 then
          glDeleteProgram(FUnitsProgram);
        if FModelProgram <> 0 then
          glDeleteProgram(FModelProgram);
        if FShadowProgram <> 0 then
          glDeleteProgram(FShadowProgram);
        if FVoxels[0] <> 0 then
          glDeleteBuffers(1, @FVoxels[0]);
        if FVoxels[1] <> 0 then
          glDeleteBuffers(1, @FVoxels[1]);
        if FPlanBuf <> 0 then
          glDeleteBuffers(1, @FPlanBuf);
        if FClaimBuf <> 0 then
          glDeleteBuffers(1, @FClaimBuf);
        if FCmdBuf <> 0 then
          glDeleteBuffers(1, @FCmdBuf);
        if (FBlastQueue[0] <> 0) or (FBlastQueue[1] <> 0) then
          glDeleteBuffers(2, @FBlastQueue[0]);
        if FPickBuf <> 0 then
          glDeleteBuffers(1, @FPickBuf);
        if (FPickPBOs[0] <> 0) or (FPickPBOs[1] <> 0) or (FPickPBOs[2] <> 0) then
          glDeleteBuffers(3, @FPickPBOs[0]);

        if FCpuBlastBuf <> 0 then
          glDeleteBuffers(1, @FCpuBlastBuf);
        if FUnitStampBuf <> 0 then
          glDeleteBuffers(1, @FUnitStampBuf);
        if FSdfUnitBuf <> 0 then
          glDeleteBuffers(1, @FSdfUnitBuf);
        if FFxBuf <> 0 then
          glDeleteBuffers(1, @FFxBuf);
        if FTreeBuf <> 0 then
          glDeleteBuffers(1, @FTreeBuf);
        if FProjTrailBuf <> 0 then
          glDeleteBuffers(1, @FProjTrailBuf);
        if FModelPtBuf <> 0 then
          glDeleteBuffers(1, @FModelPtBuf);
        if FModelXfBuf <> 0 then
          glDeleteBuffers(1, @FModelXfBuf);
        if FShadowBuf <> 0 then
          glDeleteBuffers(1, @FShadowBuf);
        if FBrickBuf <> 0 then
          glDeleteBuffers(1, @FBrickBuf);
        if FFogBuf <> 0 then
          glDeleteBuffers(1, @FFogBuf);
        if FHeightTex <> 0 then
          glDeleteTextures(1, @FHeightTex);
        if FSurfaceTex <> 0 then
          glDeleteTextures(1, @FSurfaceTex);
        if FBedTex <> 0 then
          glDeleteTextures(1, @FBedTex);
        if FOccTex <> 0 then
          glDeleteTextures(1, @FOccTex);
        if (FHeightPBOs[0] <> 0) or (FHeightPBOs[1] <> 0) or (FHeightPBOs[2] <> 0) then
          glDeleteBuffers(3, @FHeightPBOs[0]);
        if (FSurfPBOs[0] <> 0) or (FSurfPBOs[1] <> 0) or (FSurfPBOs[2] <> 0) then
          glDeleteBuffers(3, @FSurfPBOs[0]);
        if (FBedPBOs[0] <> 0) or (FBedPBOs[1] <> 0) or (FBedPBOs[2] <> 0) then
          glDeleteBuffers(3, @FBedPBOs[0]);
        if (FPBOs[0] <> 0) or (FPBOs[1] <> 0) or (FPBOs[2] <> 0) then
          glDeleteBuffers(3, @FPBOs[0]);

        if FOutputTex <> 0 then
          glDeleteTextures(1, @FOutputTex);
        wglMakeCurrent(0, 0);
      end;
      wglDeleteContext(FGLContext);
    except
    end;
    FGLContext := 0;
  end;
  if (FDummyWnd <> 0) and (FDummyDC <> 0) then
    ReleaseDC(FDummyWnd, FDummyDC);
  if FDummyWnd <> 0 then
    DestroyWindow(FDummyWnd);
  FDummyWnd := 0;
  FDummyDC := 0;
  FGLInitialized := False;
end;

procedure TSkiaCatlingCommando3D.EnsureOutputTexture(W, H: Integer);
var
  NewSize: NativeInt;
  I: Integer;
begin
  if (FOutputTex <> 0) and (FTexWidth = W) and (FTexHeight = H) then
    Exit;
  if FOutputTex <> 0 then
    glDeleteTextures(1, @FOutputTex);
  FTexWidth := W;
  FTexHeight := H;
  SetLength(FPixelBuffer, W * H * 4);
  FillChar(Pointer(FPixelBuffer)^, Length(FPixelBuffer), 0);
  glGenTextures(1, @FOutputTex);
  glBindTexture(GL_TEXTURE_2D, FOutputTex);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
  glTexStorage2D(GL_TEXTURE_2D, 1, GL_RGBA8, W, H);
  glBindTexture(GL_TEXTURE_2D, 0);

  // (Re)create the two PBOs used for the async glGetTexImage readback.
  // The first frame shows the zeroed CPU
  // buffer while the first PBO transfer is still in flight.
  for I := 0 to 2 do
    if FPBOs[I] <> 0 then
      glDeleteBuffers(1, @FPBOs[I]);
  FPBOs[0] := 0;
  FPBOs[1] := 0;
  FPBOs[2] := 0;
  glGenBuffers(3, @FPBOs[0]);
  NewSize := NativeInt(W) * NativeInt(H) * 4;
  FPBOSize := NewSize;
  for I := 0 to 2 do
  begin
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FPBOs[I]);
    glBufferData(GL_PIXEL_PACK_BUFFER, NewSize, nil, GL_STREAM_READ);
  end;
  glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
  FPBOIndex := 0;
  FPBOFilled := 0;
end;
{ =============================================================================
  COMMAND LIST (worker thread only)
  Commands are 8 uints each - see SRC_COMMANDS for the encoding. The list is
  rebuilt every frame from the pending actions + the current brush stroke.
============================================================================= }

procedure TSkiaCatlingCommando3D.AddCmd(const Fields: array of Cardinal);
var
  I: Integer;
begin
  if FCmdCount >= MAX_COMMANDS then
    Exit;
  for I := 0 to High(Fields) do
    FCmdData[FCmdCount * CMD_FIELD_COUNT + I] := Fields[I];
  Inc(FCmdCount);
end;

procedure TSkiaCatlingCommando3D.AddClearCmd;
begin
  AddCmd([CMD_CLEAR, 0, 0, 0, 0, 0, 0, 0]);
end;

procedure TSkiaCatlingCommando3D.AddSphereCmd(AX, AY, AZ, ARadius: Integer; AMat: TMaterialType; AScatter: Boolean);
var
  Flags: Cardinal;
begin
  if AScatter then
    Flags := 1
  else
    Flags := 0;
  AddCmd([CMD_SPHERE, Cardinal(AX), Cardinal(AY), Cardinal(AZ), Cardinal(Round(ARadius * 4)), Flags, 0, Cardinal(Ord(AMat))]);
end;

procedure TSkiaCatlingCommando3D.AddBoxCmd(AX0, AX1, AY0, AY1, AZ0, AZ1: Integer; AMat: TMaterialType);
begin
  AddCmd([CMD_BOX, Cardinal(AX0), Cardinal(AX1), Cardinal(AY0), Cardinal(AY1), Cardinal(AZ0), Cardinal(AZ1), Cardinal(Ord(AMat))]);
end;

procedure TSkiaCatlingCommando3D.AddShellCmd(ACX, ACZ, AY0, AY1: Integer; AOuter, AInner: Single; AMat: TMaterialType);
begin
  AddCmd([CMD_SHELL, Cardinal(ACX), Cardinal(ACZ), Cardinal(AY0), Cardinal(AY1), Cardinal(Round(AOuter * 4)), Cardinal(Round(AInner * 4)), Cardinal(Ord(AMat))]);
end;

procedure TSkiaCatlingCommando3D.AddTopoCmd(ABaseH, ASeed, AWaterLevel, ABiome: Integer);
begin
  AddCmd([CMD_TOPO, Cardinal(ABaseH), Cardinal(ASeed), Cardinal(AWaterLevel), Cardinal(ABiome), 0, 0, 0]);
end;
{ Hard box carve: clears the region out of everything (solids included) -
  the dam-breach layout uses it to cut the lower valley into the generated
  topography. Same field layout as the box fill. }

procedure TSkiaCatlingCommando3D.AddCarveCmd(AX0, AX1, AY0, AY1, AZ0, AZ1: Integer);
begin
  AddCmd([CMD_CARVE, Cardinal(AX0), Cardinal(AX1), Cardinal(AY0), Cardinal(AY1), Cardinal(AZ0), Cardinal(AZ1), 0]);
end;
{ =============================================================================
  OPENRA MAP IMPORT
  Builds the voxel world of a loaded TOpenRAMapData record. The playable
  Bounds rectangle maps onto the active grid through nearest-cell sampling
  of the column-major tile layer (index SrcX * MapH + SrcY); the tileset
  name picks the biome, and the template ids sort into four terrain bands
  around the base line: water pockets sunk to BaseH - 3 and flooded up to
  the waterline, clear ground at BaseH with a biome crust, roads at the
  same level with a sand crust, and cliff ridges rising BaseH + 5 .. + 7
  with sloped soil skirts around their feet. The actor layer seats both
  sides at the two farthest mpspawn sites: each site's anchor search picks
  the flattest dry neighbourhood, a circular spawn pad of radius 6 is
  levelled around it (soil fills / cliff carves) and the base ring, silo
  anchor, ramp and heli pad follow through the game layer on the levelled
  pad. The actor layer also plants voxel trees from the t* / tc* types on
  locally flat dry columns, raises low destructible wall segments behind
  fenc / barb and small nitro / oil clusters behind barl / brl3 / oilb.
  Terrain commands are run-length merged along every source row, so a
  full import stays far below the command budget on every world size (the
  grid bands of one source row share one box).
============================================================================= }

procedure TSkiaCatlingCommando3D.BuildOpenRAMapCommands(const MapData: TOpenRAMapData);
const
  { Heuristic template bands of the classic OpenRA tilesets (temperate /
    desert / snow share the template layout roughly): the low ids are the
    water / shore cluster, the rough band holds cliffs, the upper band the
    paved roads. Everything else reads as clear buildable ground. }
  OPENRA_WATER_MAX = 24;
  OPENRA_CLIFF_MIN = 140;
  OPENRA_CLIFF_MAX = 175;
  OPENRA_ROAD_MIN = 176;
  OPENRA_ROAD_MAX = 260;
  OPENRA_MAX_TREES = 24;
var
  BaseH, BedY, WaterLevel, Biome: Integer;
  ClearCrust: TMaterialType;
  BX, BY, BW, BH: Integer;
  { Encoded per-cell terrain key of the bounds rectangle: cls * 16 + skirt
    where cls is 0 water / 1 clear / 2 road / 5..7 cliff standing at
    BaseH + cls, and skirt is 0 flat or the raised skirt band (2..3) of a
    cliff-adjacent ground cell. }
  Keys: TBytes;
  C, R, K, Run0, X0, X1, Z0, Z1, Cls, Skirt: Integer;
  Tile: TOpenRATile;
  { mpspawn collection + base structure loop state }
  A: TOpenRAActor;
  SpawnX, SpawnZ: array of Integer;
  SpawnN, I, J, BestI, BestJ: Integer;
  BestD, D: Single;
  Side, SideH, BaseX, BaseZ, MX, MY, MZ, SX0, SX1: Integer;
  { Actor props: grid position + class lookup }
  GX, GZ, TreesDone: Integer;
  { Top solid height of the imported terrain under a tree anchor. }
  H: Integer;
  TrunkH: Integer;
  TreeRec: TSBXTree;
  { True when the actor's source cell is locally flat, dry ground. }

  function PropCellOK(ACellX, ACellY: Integer): Boolean;
  var
    PC, PR, PK: Integer;
  begin
    Result := False;
    PC := ACellX - BX;
    PR := ACellY - BY;
    if (PC < 0) or (PR < 0) or (PC >= BW) or (PR >= BH) then
      Exit;
    PK := Keys[PR * BW + PC];
    { locally flat dry ground: clear or road class without a cliff skirt }
    Result := (((PK div 16) = 1) or ((PK div 16) = 2)) and ((PK mod 16) = 0);
  end;
  { Tree actor types: t## and tc## (digits after the optional 'c'). }

  function IsTreeType(const S: string): Boolean;
  var
    Q: Integer;
    R: string;
  begin
    Result := False;
    if (Length(S) < 3) or (S[1] <> 't') then
      Exit;
    R := Copy(S, 2, MaxInt);
    if (R[1] = 'c') and (Length(R) > 1) then
      R := Copy(R, 2, MaxInt);
    for Q := 1 to Length(R) do
      if (R[Q] < '0') or (R[Q] > '9') then
        Exit;
    Result := True;
  end;
  { Final top-solid height of the imported terrain at a grid column (the
    band classification of its source cell); returns -1 for water columns
    and cells outside the writable field - callers treat both as "not
    dry". }

  function BandHeight(X, Z: Integer): Integer;
  var
    PC, PR, PK, Cls, Skirt: Integer;
  begin
    Result := -1;
    if (X < 1) or (X > FGridX - 2) or (Z < 1) or (Z > FGridZ - 2) then
      Exit;
    PC := (X * BW) div FGridX;
    PR := (Z * BH) div FGridZ;
    if (PC < 0) or (PC >= BW) or (PR < 0) or (PR >= BH) then
      Exit;
    PK := Keys[PR * BW + PC];
    Cls := PK div 16;
    Skirt := PK mod 16;
    if Cls = 0 then
      Exit;                        // water column - never dry
    if Cls >= 5 then
      Result := BaseH + Cls - 1     // cliff ridge band top
    else
      Result := BaseH - 1 + Skirt;  // clear / road (+ optional skirt)
  end;
  { Seats ONE side of the imported map at its mpspawn cell (MX, MZ):
    1. the anchor search scans radius 8 around the mpspawn cell for the
       dry column whose 5x5 neighbourhood (X-2..X+2, Z-2..Z+2) shows the
       smallest MaxH - MinH height spread (water columns excluded),
    2. the circular spawn pad of radius 6 around the chosen anchor is
       levelled to the median dry height: low gaps beneath the pad level
       (water pockets included) fill up with mtSoil while cliff overhangs
       above the pad carve cleanly up to FGridY - 2 via AddCarveCmd - so
       neither tanks nor catlings spawn inside a cliff face or
       overhanging an edge, and
    3. the game layer receives the anchor as the side's base site, the
       pad surface as the side's ground line and the pad itself (centre +
       standing level PadY) for the start army clamp of BeginBattle. }

  procedure SeatSide(ASide, AMX, AMZ: Integer);
  const
    PAD_R = 6;      // levelled spawn pad radius (voxels)
    SEARCH_R = 8;   // anchor search radius around the mpspawn cell
  var
    DX, DZ, NX, NZ, H, MinH, MaxH: Integer;
    Spread, BestSpread, Dist2, BestDist2: Integer;
    AX, AZ: Integer;
    Heights: array[0..(2 * PAD_R + 1) * (2 * PAD_R + 1) - 1] of Integer;
    NH, I2, J2, T2, PadTop, PadY: Integer;
    MinX, MaxX, MinZ, MaxZ: Integer;
    XW, RowX0, RowX1, ZRow, FillBase: Integer;
    NeedFill, NeedCarve: Boolean;
  begin
    { ---- 1. anchor: flattest dry 5x5 within radius 8 of the mpspawn ---- }
    { The anchor keeps its whole pad inside the writable field (>= PAD_R + 1
      from every edge); degenerate tiny worlds fall back onto the centre. }
    MinX := Min(PAD_R + 1, FGridX div 2);
    MaxX := Max(FGridX - PAD_R - 2, FGridX div 2);
    MinZ := Min(PAD_R + 1, FGridZ div 2);
    MaxZ := Max(FGridZ - PAD_R - 2, FGridZ div 2);
    AX := AMX;
    AZ := AMZ;
    BestSpread := MaxInt;
    BestDist2 := MaxInt;
    for DZ := -SEARCH_R to SEARCH_R do
      for DX := -SEARCH_R to SEARCH_R do
      begin
        Dist2 := DX * DX + DZ * DZ;
        if Dist2 > SEARCH_R * SEARCH_R then
          Continue;   // circular search area
        NX := AMX + DX;
        NZ := AMZ + DZ;
        if (NX < MinX) or (NX > MaxX) or (NZ < MinZ) or (NZ > MaxZ) then
          Continue;
        if BandHeight(NX, NZ) < 0 then
          Continue;   // the anchor itself must be a dry column
        MinH := MaxInt;
        MaxH := -MaxInt;
        for J2 := -2 to 2 do
          for I2 := -2 to 2 do
          begin
            H := BandHeight(NX + I2, NZ + J2);
            if H < 0 then
              Continue;   // water columns stay excluded from the spread
            if H < MinH then
              MinH := H;
            if H > MaxH then
              MaxH := H;
          end;
        Spread := MaxH - MinH;
        { the smallest spread wins; equal spreads resolve to the cell
          closest to the mpspawn }
        if (Spread < BestSpread) or ((Spread = BestSpread) and (Dist2 < BestDist2)) then
        begin
          BestSpread := Spread;
          BestDist2 := Dist2;
          AX := NX;
          AZ := NZ;
        end;
      end;
    { ---- 2. median dry height of the circular pad ------------------------ }
    NH := 0;
    for DZ := -PAD_R to PAD_R do
      for DX := -PAD_R to PAD_R do
      begin
        if (DX * DX + DZ * DZ) > (PAD_R * PAD_R) then
          Continue;
        H := BandHeight(AX + DX, AZ + DZ);
        if H >= 0 then
        begin
          Heights[NH] := H;
          Inc(NH);
        end;
      end;
    if NH = 0 then
      PadTop := BaseH - 1      // degenerate (all water): clear-ground level
    else
    begin
      { insertion sort, median = the middle sample }
      for I2 := 1 to NH - 1 do
      begin
        T2 := Heights[I2];
        J2 := I2 - 1;
        while (J2 >= 0) and (Heights[J2] > T2) do
        begin
          Heights[J2 + 1] := Heights[J2];
          Dec(J2);
        end;
        Heights[J2 + 1] := T2;
      end;
      PadTop := Heights[NH div 2];
    end;
    PadY := PadTop + 1;   // standing level = first air voxel above the pad
    { ---- 3. level the pad: fill low gaps, carve cliff overhangs ---------- }
    { Per Z row the circle spans one contiguous X band, so the whole
      levelling costs at most two commands per row: low gaps (dry lows and
      water pockets alike) fill up to the pad surface with mtSoil, while
      everything above the pad surface carves cleanly away up to FGridY - 2. }
    for DZ := -PAD_R to PAD_R do
    begin
      if FCmdCount >= MAX_COMMANDS - 16 then
        Break;   // never eat the budget of the closing perimeter trim
      XW := Trunc(Sqrt(PAD_R * PAD_R - DZ * DZ));
      RowX0 := Max(1, AX - XW);
      RowX1 := Min(FGridX - 2, AX + XW);
      ZRow := AZ + DZ;
      if (RowX1 < RowX0) or (ZRow < 1) or (ZRow > FGridZ - 2) then
        Continue;
      NeedFill := False;
      NeedCarve := False;
      FillBase := MaxInt;
      for DX := RowX0 to RowX1 do
      begin
        H := BandHeight(DX, ZRow);
        if H < 0 then
        begin
          { water column: the fill starts at the water sheet cell so the
            pocket closes with dry soil up to the pad surface }
          FillBase := Min(FillBase, Max(2, BaseH - 2));
          NeedFill := True;
        end
        else if H < PadTop then
        begin
          FillBase := Min(FillBase, H + 1);
          NeedFill := True;
        end
        else if H > PadTop then
          NeedCarve := True;
      end;
      if NeedFill and (FillBase <= PadTop) then
        AddBoxCmd(RowX0, RowX1, FillBase, PadTop, ZRow, ZRow, TMaterialType.mtSoil);
      if NeedCarve and (PadY <= FGridY - 2) then
        AddCarveCmd(RowX0, RowX1, PadY, FGridY - 2, ZRow, ZRow);
    end;
    { ---- 4. hand the anchor + pad to the game layer ---------------------- }
    FGame.SetSideBasePos(ASide, AX, AZ);
    FGame.SetSideGround(ASide, PadTop);
    FGame.SetSpawnPad(ASide, AX, AZ, PadY);
  end;

begin
  { An imported map is never a dam layout - clear the flags of the previous
    arena build so the breach refill stays off. }
  FDamMap := False;
  FDamCX := 0;
  FDamWaterY := 0;
  FDamResSide := 0;
  { Base line + waterline of the imported world (same anchors as the
    seeded arena, so every unit rule keeps working). The terrain bands
    below wear their crust at cell BaseH - 1, so the top solid cell of
    the imported floor is BaseH - 1 - exactly the value the side ground
    line describes (the seeded arena passes its own top cell too). Every
    structure built at SideH + 1 therefore rests flush on the crust:
    ring walls, silo anchor and modules neither float nor sink. }
  BaseH := FGridY div 3;
  BedY := Max(2, BaseH - 10);
  WaterLevel := EnsureRange(BaseH - 2, 4, FGridY - 8);
  FWaterLevel := WaterLevel;
  FGame.SetArenaGround(BaseH - 1);
  FGame.ClearTrees;
  { Tileset -> biome: SNOW / WINTER -> 3, DESERT -> 0, TEMPERAT(E) -> 1,
    anything else reads as temperate grassland. }
  Biome := 1;
  if (Pos('SNOW', MapData.Tileset) > 0) or (Pos('WINTER', MapData.Tileset) > 0) then
    Biome := 3
  else if Pos('DESERT', MapData.Tileset) > 0 then
    Biome := 0
  else if Pos('TEMPERAT', MapData.Tileset) > 0 then
    Biome := 1;
  FMapBiome := Biome;
  case Biome of
    1:
      ClearCrust := TMaterialType.mtPlant;
    3:
      ClearCrust := TMaterialType.mtSnow;
  else
    ClearCrust := TMaterialType.mtSand;
  end;
  BX := MapData.BoundsX;
  BY := MapData.BoundsY;
  BW := Max(1, MapData.BoundsW);
  BH := Max(1, MapData.BoundsH);
  if (BW > MapData.MapW) or (BH > MapData.MapH) then
    Exit;   // bounds exceed the tile layer - nothing sane to build
  { ---- classify every bounds cell -------------------------------------- }
  SetLength(Keys, BW * BH);
  for R := 0 to BH - 1 do
    for C := 0 to BW - 1 do
    begin
      if (BX + C < 0) or (BX + C >= MapData.MapW) or (BY + R < 0) or (BY + R >= MapData.MapH) then
      begin
        Keys[R * BW + C] := 16;   // off-map reads as clear ground
        Continue;
      end;
      Tile := MapData.Tiles[(BX + C) * MapData.MapH + (BY + R)];
      if Tile.TileID <= OPENRA_WATER_MAX then
        Keys[R * BW + C] := 0 * 16
      else if (Tile.TileID >= OPENRA_CLIFF_MIN) and (Tile.TileID <= OPENRA_CLIFF_MAX) then
        Keys[R * BW + C] := (5 + (Tile.TileIndex mod 3)) * 16
      else if (Tile.TileID >= OPENRA_ROAD_MIN) and (Tile.TileID <= OPENRA_ROAD_MAX) then
        Keys[R * BW + C] := 2 * 16
      else
        Keys[R * BW + C] := 1 * 16;
    end;
  { ---- sloped soil skirts around cliff feet ----------------------------- }
  { Every clear / road cell with a cliff neighbour rises to an intermediate
    terrace (about half the cliff height), so the ridges step down to the
    plain instead of dropping a sheer face. }
  for R := 0 to BH - 1 do
    for C := 0 to BW - 1 do
    begin
      K := Keys[R * BW + C];
      Cls := K div 16;
      if (Cls <> 1) and (Cls <> 2) then
        Continue;
      Skirt := 0;
      if (C > 0) and ((Keys[R * BW + C - 1] div 16) >= 5) then
        Skirt := (Keys[R * BW + C - 1] div 16) div 2;
      if (C < BW - 1) and ((Keys[R * BW + C + 1] div 16) >= 5) and ((Keys[R * BW + C + 1] div 16) div 2 > Skirt) then
        Skirt := (Keys[R * BW + C + 1] div 16) div 2;
      if (R > 0) and ((Keys[(R - 1) * BW + C] div 16) >= 5) and ((Keys[(R - 1) * BW + C] div 16) div 2 > Skirt) then
        Skirt := (Keys[(R - 1) * BW + C] div 16) div 2;
      if (R < BH - 1) and ((Keys[(R + 1) * BW + C] div 16) >= 5) and ((Keys[(R + 1) * BW + C] div 16) div 2 > Skirt) then
        Skirt := (Keys[(R + 1) * BW + C] div 16) div 2;
      Keys[R * BW + C] := Cls * 16 + Skirt;
    end;
  { ---- emit the terrain as run-length boxes ------------------------------ }
  { Consecutive source cells of one row sharing the same key merge into a
    single box spanning their combined grid band - real maps hold long
    uniform runs, so the command count follows the map complexity, never
    the world size. A solid SOIL foundation slab closes the underside
    first: every terrain band above starts at BedY, so nothing can ever
    drop out or hang beneath the imported map. }
  AddBoxCmd(1, FGridX - 2, 0, BedY - 1, 1, FGridZ - 2, TMaterialType.mtSoil);
  for R := 0 to BH - 1 do
  begin
    if FCmdCount >= MAX_COMMANDS - 8 then
      Break;   // never eat the budget of the closing perimeter trim
    Z0 := (R * FGridZ) div BH;
    Z1 := ((R + 1) * FGridZ) div BH - 1;
    if Z1 < Z0 then
      Continue;
    Z0 := Max(1, Z0);
    Z1 := Min(FGridZ - 2, Z1);
    if Z1 < Z0 then
      Continue;
    C := 0;
    while C < BW do
    begin
      K := Keys[R * BW + C];
      Run0 := C;
      while (C < BW) and (Keys[R * BW + C] = K) do
        Inc(C);
      X0 := (Run0 * FGridX) div BW;
      X1 := (C * FGridX) div BW - 1;
      if X1 < X0 then
        Continue;
      X0 := Max(1, X0);
      X1 := Min(FGridX - 2, X1);
      if X1 < X0 then
        Continue;
      Cls := K div 16;
      Skirt := K mod 16;
      case Cls of
        0:
          begin
            { water: soil bed sunk to BaseH - 3, water sheet up to the
              waterline }
            AddBoxCmd(X0, X1, BedY, BaseH - 3, Z0, Z1, TMaterialType.mtSoil);
            AddBoxCmd(X0, X1, BaseH - 2, WaterLevel, Z0, Z1, TMaterialType.mtWater);
          end;
        1, 2:
          begin
            { clear ground / road at BaseH: soil body plus a one-voxel
              crust (biome crust on clear cells, sand on roads) }
            AddBoxCmd(X0, X1, BedY, BaseH - 2, Z0, Z1, TMaterialType.mtSoil);
            if Cls = 2 then
              AddBoxCmd(X0, X1, BaseH - 1, BaseH - 1, Z0, Z1, TMaterialType.mtSand)
            else
              AddBoxCmd(X0, X1, BaseH - 1, BaseH - 1, Z0, Z1, ClearCrust);
            if Skirt > 0 then
              AddBoxCmd(X0, X1, BaseH, BaseH + Skirt - 1, Z0, Z1, TMaterialType.mtSoil);
          end;
      else
        begin
          { cliff ridge: solid soil body up to the band top (BaseH + 5 .. 7) }
          AddBoxCmd(X0, X1, BedY, BaseH + Cls - 1, Z0, Z1, TMaterialType.mtSoil);
        end;
      end;
    end;
  end;
  { ---- mpspawn actors: the two farthest seat the two sides -------------- }
  SpawnN := 0;
  SetLength(SpawnX, Length(MapData.Actors));
  SetLength(SpawnZ, Length(MapData.Actors));
  for I := 0 to Length(MapData.Actors) - 1 do
  begin
    A := MapData.Actors[I];
    if (A.ActorType <> 'mpspawn') or (A.CellX < BX) or (A.CellX >= BX + BW) or (A.CellY < BY) or (A.CellY >= BY + BH) then
      Continue;
    SpawnX[SpawnN] := EnsureRange(((A.CellX - BX) * FGridX) div BW, 4, FGridX - 5);
    SpawnZ[SpawnN] := EnsureRange(((A.CellY - BY) * FGridZ) div BH, 4, FGridZ - 5);
    Inc(SpawnN);
  end;
  SetLength(SpawnX, SpawnN);
  SetLength(SpawnZ, SpawnN);
  { Reset both sides to the formula sites first (a previous import may
    have seated them elsewhere), then apply the picked mpspawn sites. }
  FGame.SetSideBasePos(0, -1, -1);
  FGame.SetSideBasePos(1, -1, -1);
  if SpawnN >= 2 then
  begin
    BestD := -1.0;
    BestI := 0;
    BestJ := 1;
    for I := 0 to SpawnN - 1 do
      for J := I + 1 to SpawnN - 1 do
      begin
        D := Hypot(SpawnX[I] - SpawnX[J], SpawnZ[I] - SpawnZ[J]);
        if D > BestD then
        begin
          BestD := D;
          BestI := I;
          BestJ := J;
        end;
      end;
    { the smaller grid X takes the player half (side 0); SeatSide searches
      the flattest dry anchor around each mpspawn, levels the circular
      spawn pad around it and seats base + ground + pad on it }
    if SpawnX[BestI] <= SpawnX[BestJ] then
    begin
      SeatSide(0, SpawnX[BestI], SpawnZ[BestI]);
      SeatSide(1, SpawnX[BestJ], SpawnZ[BestJ]);
    end
    else
    begin
      SeatSide(0, SpawnX[BestJ], SpawnZ[BestJ]);
      SeatSide(1, SpawnX[BestI], SpawnZ[BestI]);
    end;
  end
  else if SpawnN = 1 then
    SeatSide(0, SpawnX[0], SpawnZ[0]);
  { ---- base structures of both sides (ring wall + modules) -------------- }
  for Side := 0 to 1 do
  begin
    SideH := FGame.SideBaseH(Side);
    if Side = 0 then
      BaseX := FGame.PlayerBaseX
    else
      BaseX := FGame.EnemyBaseX;
    BaseX := EnsureRange(BaseX, 6, FGridX - 7);
    BaseZ := EnsureRange(FGame.SideBaseZ(Side), 7, FGridZ - 8);
    { open sand ring wall with a wide exit towards the map centre }
    AddBoxCmd(BaseX - 4, BaseX + 4, SideH + 1, SideH + 3, BaseZ - 5, BaseZ + 5, TMaterialType.mtSand);
    AddBoxCmd(BaseX - 3, BaseX + 3, SideH + 1, SideH + 3, BaseZ - 4, BaseZ + 4, TMaterialType.mtEmpty);
    if Side = 0 then
      AddBoxCmd(BaseX + 3, BaseX + 4, SideH + 1, SideH + 3, BaseZ - 4, BaseZ + 4, TMaterialType.mtEmpty)
    else
      AddBoxCmd(BaseX - 4, BaseX - 3, SideH + 1, SideH + 3, BaseZ - 4, BaseZ + 4, TMaterialType.mtEmpty);
    { rocket silo anchor voxel (the single source of truth is SiloPos) }
    if FGame.SiloPos(Side, MX, MY, MZ) then
      AddBoxCmd(MX, MX, SideH + 1, SideH + 1, MZ, MZ, TMaterialType.mtWall);
    { tank ramp: stepped sand staircase, core = top step }
    if FGame.ModuleCore(Side, smkRamp, MX, MY, MZ) then
      for I := 0 to 2 do
      begin
        if Side = 0 then
        begin
          SX0 := MX - 1 - 2 * (2 - I);
          SX1 := SX0 + 2;
        end
        else
        begin
          SX1 := MX + 1 + 2 * (2 - I);
          SX0 := SX1 - 2;
        end;
        AddBoxCmd(SX0, SX1, SideH + 1, SideH + 1 + I, MZ - 2, MZ + 2, TMaterialType.mtSand);
      end;
    { heli pad: flat sand pad with a wood beacon, core = beacon top }
    if FGame.ModuleCore(Side, smkPad, MX, MY, MZ) then
    begin
      AddBoxCmd(MX - 2, MX + 2, SideH + 1, SideH + 1, MZ - 2, MZ + 2, TMaterialType.mtSand);
      AddBoxCmd(MX, MX, SideH + 2, MY, MZ, MZ, TMaterialType.mtWood);
    end;
  end;
  { ---- actor props: trees, fences, barrels ------------------------------ }
  TreesDone := 0;
  for I := 0 to Length(MapData.Actors) - 1 do
  begin
    A := MapData.Actors[I];
    if (A.CellX < BX) or (A.CellX >= BX + BW) or (A.CellY < BY) or (A.CellY >= BY + BH) then
      Continue;   // actor outside the playable bounds
    GX := EnsureRange(((A.CellX - BX) * FGridX) div BW, 2, FGridX - 3);
    GZ := EnsureRange(((A.CellY - BY) * FGridZ) div BH, 2, FGridZ - 3);
    if IsTreeType(A.ActorType) then
    begin
      { voxel tree on a locally flat dry column: trunk + plant crown plus
        the soft SDF canopy record }
      if (TreesDone >= OPENRA_MAX_TREES) or (FCmdCount >= MAX_COMMANDS - 8) then
        Break;
      if not PropCellOK(A.CellX, A.CellY) then
        Continue;
      { keep the trunk + crown footprint (GX +/- 1) inside the writable
        field with margin on both axes }
      GX := EnsureRange(GX, 4, FGridX - 5);
      GZ := EnsureRange(GZ, 4, FGridZ - 5);
      { the trunk may only root where the imported terrain is locally
        flat and dry: the anchor column and all 4 cardinal neighbours
        expose the exact same top solid height H (BandHeight reports -1
        for water columns and cells outside the field) }
      H := BandHeight(GX, GZ);
      if (H >= 0) and (BandHeight(GX + 1, GZ) = H) and (BandHeight(GX - 1, GZ) = H) and (BandHeight(GX, GZ + 1) = H) and (BandHeight(GX, GZ - 1) = H) then
      begin
        TrunkH := 2 + ((A.CellX + A.CellY) mod 2);
        AddBoxCmd(GX, GX, H + 1, H + TrunkH, GZ, GZ, TMaterialType.mtWood);
        AddBoxCmd(GX - 1, GX + 1, H + TrunkH + 1, H + TrunkH + 1, GZ - 1, GZ + 1, TMaterialType.mtPlant);
        AddBoxCmd(GX, GX, H + TrunkH + 2, H + TrunkH + 2, GZ, GZ, TMaterialType.mtPlant);
        TreeRec.X := GX + 0.5;
        TreeRec.Y := H + 1.0;
        TreeRec.Z := GZ + 0.5;
        TreeRec.CrownR := 1.6 + ((A.CellX * 7 + A.CellY * 3) mod 10) * 0.1;
        TreeRec.TrunkH := TrunkH;
        TreeRec.Phase := ((A.CellX * 31 + A.CellY * 17) mod 628) * 0.01;
        TreeRec.Palm := False;
        FGame.AddTree(TreeRec);
        Inc(TreesDone);
      end;
    end
    else if (Copy(A.ActorType, 1, 4) = 'fenc') or (Copy(A.ActorType, 1, 4) = 'barb') then
    begin
      { low destructible wall segment: one column wide, three long, two tall }
      if FCmdCount >= MAX_COMMANDS - 8 then
        Break;
      if not PropCellOK(A.CellX, A.CellY) then
        Continue;
      AddBoxCmd(GX, GX, BaseH, BaseH + 1, Max(1, GZ - 1), Min(FGridZ - 2, GZ + 1), TMaterialType.mtWall);
    end
    else if (A.ActorType = 'barl') or (Copy(A.ActorType, 1, 4) = 'brl3') then
    begin
      { explosive barrel: a small nitro cluster }
      if FCmdCount >= MAX_COMMANDS - 8 then
        Break;
      if not PropCellOK(A.CellX, A.CellY) then
        Continue;
      AddBoxCmd(GX, GX + 1, BaseH, BaseH, GZ, GZ + 1, TMaterialType.mtNitro);
    end
    else if Copy(A.ActorType, 1, 4) = 'oilb' then
    begin
      { oil derrick / blob: a small oil cluster }
      if FCmdCount >= MAX_COMMANDS - 8 then
        Break;
      if not PropCellOK(A.CellX, A.CellY) then
        Continue;
      AddBoxCmd(GX, GX + 1, BaseH, BaseH, GZ, GZ + 1, TMaterialType.mtOil);
    end;
  end;
  { ---- clean outer perimeter trim ----------------------------------------
    The outermost voxel ring of the grid stays empty: four hard carve
    planes clear the border columns after every fill, so no stray border
    cell ever hangs over the map footprint or drops outside it (commands
    apply in order - the late carve wins over any earlier fill). }
  AddCarveCmd(0, 0, 0, FGridY - 1, 0, FGridZ - 1);
  AddCarveCmd(FGridX - 1, FGridX - 1, 0, FGridY - 1, 0, FGridZ - 1);
  AddCarveCmd(0, FGridX - 1, 0, FGridY - 1, 0, 0);
  AddCarveCmd(0, FGridX - 1, 0, FGridY - 1, FGridZ - 1, FGridZ - 1);
  { the fresh world frames the own (possibly custom) base again }
  FocusCameraOnPlayerBase;
end;

procedure TSkiaCatlingCommando3D.BuildPresetCommands(APreset: Integer);
type
  { Local exclusion rectangle of the terrain scatter (trees) -
    build-time only, no game state. }
  TSbxArea = record
    X0, X1, Z0, Z1: Integer;
  end;
var
  I: Integer;
  BaseH, PBX: Integer;
  Side, MX, MY, MZ, SX0, SX1: Integer;
  Seed, Biome, RoadCount, ModK: Integer;
  { Target water level of the arena, derived from the chosen map height -
    see the computation below. }
  WaterLevel: Integer;
  { Dam-breach wall segment loop state: the straight Z runs of the curved
    retaining wall (the layout itself lives in the FDamMap / FDamCX /
    FDamWaterY / FDamResSide fields). }
  DamX0, DamX1, DamBow: Integer;
  DamSeg, DamZ0, DamZ1: Integer;
  { Per-half ground line of the base ring walls and module cores (the dam
    arena lifts the reservoir-side base onto the shoreline terrace). }
  SideH: Integer;
  { Dry shoreline terrace of the dam arena: radius, centre column and
    the trimmed box bounds around the reservoir-side base. }
  TerraceR, TerrCX, TerrX0, TerrX1, TerrZ0, TerrZ1: Integer;
  { Drivable ramp off the terrace: lane width, start / end columns, the
    graded step line and the per-column step heights. RampStepY is the
    cleanly rounded integer level of one column - the carve and both fill
    commands share it so every step lands on whole voxel rows. }
  RampX0, RampZ, RampW, RampX, RampEndX, RampLen: Integer;
  RampStepY: Integer;
  RampTop, RampBot, RampStep, RampY: Single;
  { Exclusion zones of the tree placement search (bases, modules, roads). }
  Areas: array of TSbxArea;
  TreeTarget, TreesDone, TreeN, TrunkH, Half, CrownX, CrownZ, OffX, OffZ: Integer;
  CrownY, CrownDX, CrownDZ: Integer;
  TX, TZ, SurY, Attempt: Integer;
  { Local slope test of the tree anchor: the trunk base (first air voxel
    above the anchor crust) and the exact-flatness verdict of all 4
    cardinal neighbours. }
  TrunkBase: Integer;
  SlopeOK: Boolean;
  FailTries: Integer;
  Found: Boolean;
  TreeXs, TreeZs: array[0..35] of Integer;   // up to 36 trees + slack
  { Hybrid SDF canopy mirror of every planted tree (fed to the game layer). }
  TreeRec: TSBXTree;
  { Adds an exclusion rectangle (bases / modules / graded road bands, so
    trees never grow on the pads and roads). }

  procedure AddArea(X0, X1, Z0, Z1: Integer);
  var
    N: Integer;
  begin
    N := Length(Areas);
    SetLength(Areas, N + 1);
    Areas[N].X0 := X0;
    Areas[N].X1 := X1;
    Areas[N].Z0 := Z0;
    Areas[N].Z1 := Z1;
  end;
  { True when (X, Z) lies inside any exclusion rectangle (with Margin). }

  function InArea(X, Z, Margin: Integer): Boolean;
  var
    K: Integer;
  begin
    Result := False;
    for K := 0 to High(Areas) do
      if (X >= Areas[K].X0 - Margin) and (X <= Areas[K].X1 + Margin) and (Z >= Areas[K].Z0 - Margin) and (Z <= Areas[K].Z1 + Margin) then
        Exit(True);
  end;
  { True when another tree already stands within 3 voxels of (X, Z). }

  function TreeTooClose(X, Z: Integer): Boolean;
  var
    K: Integer;
  begin
    Result := False;
    for K := 0 to TreeN - 1 do
      if (Abs(TreeXs[K] - X) <= 3) and (Abs(TreeZs[K] - Z) <= 3) then
        Exit(True);
  end;
  { Height field around the baseH-anchored baseline - the CPU mirror of
    topoHeight in SRC_COMMANDS (the shader builds the very same columns):
    a broad gently undulating plain plus seeded single hills on a coarse
    cell lattice. PCGHash / PCGRnd01 replicate the GPU pcgHash / rnd01
    bit for bit (uint math through UInt64 so no overflow check fires). }

  function PCGHash(V: Cardinal): Cardinal;
  var
    S, Wd: Cardinal;
  begin
    S := Cardinal((UInt64(V) * 747796405 + 2891336453) and $FFFFFFFF);
    Wd := Cardinal((UInt64((S shr ((S shr 28) + 4)) xor S) * 277803737) and $FFFFFFFF);
    Result := (Wd shr 22) xor Wd;
  end;

  function PCGRnd01(S: Cardinal): Single;
  begin
    Result := PCGHash(S) / 4294967295.0;
  end;

  function TopoVNoise(X, Z: Single; SD: Cardinal): Single;
  var
    IX, IZ: Integer;
    FX, FZ, UX, UZ: Single;
    A, B, C, D: Single;
  begin
    IX := Floor(X);
    IZ := Floor(Z);
    if IX < 0 then
      IX := 0;
    if IZ < 0 then
      IZ := 0;
    FX := X - Floor(X);
    FZ := Z - Floor(Z);
    UX := FX * FX * (3.0 - 2.0 * FX);
    UZ := FZ * FZ * (3.0 - 2.0 * FZ);
    A := PCGRnd01(SD + Cardinal(IX) * 7919 + Cardinal(IZ) * 104729);
    B := PCGRnd01(SD + 101 + Cardinal(IX + 1) * 7919 + Cardinal(IZ) * 104729);
    C := PCGRnd01(SD + 202 + Cardinal(IX) * 7919 + Cardinal(IZ + 1) * 104729);
    D := PCGRnd01(SD + 303 + Cardinal(IX + 1) * 7919 + Cardinal(IZ + 1) * 104729);
    Result := (A + (B - A) * UX) * (1.0 - UZ) + (C + (D - C) * UX) * UZ;
  end;
  { GLSL smoothstep curve (edge0..edge1), identical on both terrain mirrors. }

  function TopoSmoothStep(E0, E1, V: Single): Single;
  var
    T: Single;
  begin
    T := EnsureRange((V - E0) / (E1 - E0), 0.0, 1.0);
    Result := T * T * (3.0 - 2.0 * T);
  end;
  { Seeded single hills on a coarse 16-voxel cell lattice: every cell whose
    hash opens 1-of-5 grows one broad smoothstep cone. Corner and edge
    cells grow taller so ridges read along the map border; bases and
    roads flatten the height afterwards. }

  function TopoMountains(X, Z: Single): Single;
  const
    CELL = 16.0;
  var
    GX, GZ: Integer;
    CX, CZ, Rad, Hgt, CtrX, CtrZ, EdgeX, EdgeZ: Single;
    DX, DZ, BorderK, Dist, M, Cone: Single;
    MH: Cardinal;
  begin
    M := 0.0;
    for GZ := -1 to 1 do
      for GX := -1 to 1 do
      begin
        CX := Floor(X / CELL) + GX;
        CZ := Floor(Z / CELL) + GZ;
        if (CX < 0.0) or (CZ < 0.0) then
          Continue;
        MH := PCGHash(Cardinal(Seed) + 5003 + Cardinal(Trunc(CX)) * 2749 + Cardinal(Trunc(CZ)) * 8191);
        if (MH mod 5) <> 1 then
          Continue;
        Rad := 9.0 + 7.0 * PCGRnd01(PCGHash(MH + 71));
        Hgt := 5.0 + 5.0 * PCGRnd01(PCGHash(MH + 113));
        CtrX := (CX + 0.5) * CELL + (PCGRnd01(PCGHash(MH + 29)) - 0.5) * 8.0;
        CtrZ := (CZ + 0.5) * CELL + (PCGRnd01(PCGHash(MH + 43)) - 0.5) * 8.0;
        EdgeX := EnsureRange(CtrX, 2.0, FGridX - 3.0);
        EdgeZ := EnsureRange(CtrZ, 2.0, FGridZ - 3.0);
        DX := CtrX - EdgeX;
        DZ := CtrZ - EdgeZ;
        BorderK := 1.0 + 0.6 * TopoSmoothStep(2.0, 10.0, Sqrt(DX * DX + DZ * DZ));
        Dist := Sqrt(Sqr(X - CtrX) + Sqr(Z - CtrZ));
        Cone := Hgt * BorderK * (1.0 - TopoSmoothStep(Rad * 0.45, Rad, Dist));
        if Cone > M then
          M := Cone;
      end;
    Result := M;
  end;
  { Lake bowls on a coarse cell lattice: sparse seeded depressions whose
    smoothstep rim blends into the surrounding plain. Mirrors topoLakes
    of SRC_COMMANDS. }

  function TopoLakes(X, Z: Single): Single;
  const
    CELL = 24.0;
  var
    GX, GZ: Integer;
    CX, CZ, Rad, CtrX, CtrZ, Dist, F, Bowl: Single;
    LH: Cardinal;
  begin
    F := 0.0;
    for GZ := -1 to 1 do
      for GX := -1 to 1 do
      begin
        CX := Floor(X / CELL) + GX;
        CZ := Floor(Z / CELL) + GZ;
        if (CX < 0.0) or (CZ < 0.0) then
          Continue;
        LH := PCGHash(Cardinal(Seed) + 9001 + Cardinal(Trunc(CX)) * 3313 + Cardinal(Trunc(CZ)) * 6427);
        if (LH mod 6) <> 2 then
          Continue;
        Rad := 8.0 + 6.0 * PCGRnd01(PCGHash(LH + 37));
        CtrX := (CX + 0.5) * CELL + (PCGRnd01(PCGHash(LH + 41)) - 0.5) * 12.0;
        CtrZ := (CZ + 0.5) * CELL + (PCGRnd01(PCGHash(LH + 47)) - 0.5) * 12.0;
        Dist := Sqrt(Sqr(X - CtrX) + Sqr(Z - CtrZ));
        Bowl := 1.0 - TopoSmoothStep(Rad * 0.5, Rad, Dist);
        if Bowl > F then
          F := Bowl;
      end;
    Result := F;
  end;
  { Gentle meandering river: the centre line drifts on two value-noise
    waves, the bed smoothsteps out into the banks. Mirrors topoRiver of
    SRC_COMMANDS. }

  function TopoRiver(X, Z: Single): Single;
  var
    RH: Cardinal;
    ZC, A1, A2, ZR, HW, D: Single;
  begin
    RH := PCGHash(Cardinal(Seed) + 77003);
    ZC := 10.0 + (FGridZ - 20.0) * PCGRnd01(PCGHash(RH + 7));
    if FGridZ < 26.0 then
      ZC := FGridZ * 0.5;
    A1 := 8.0 + 8.0 * PCGRnd01(PCGHash(RH + 13));
    A2 := 3.0 + 4.0 * PCGRnd01(PCGHash(RH + 19));
    ZR := ZC + (TopoVNoise(X * 0.043 + 17.0, 5.0, Cardinal(Seed) + 8801) - 0.5) * A1 + (TopoVNoise(X * 0.091 + 53.0, 23.0, Cardinal(Seed) + 8801) - 0.5) * A2;
    HW := 2.2 + 1.6 * PCGRnd01(PCGHash(RH + 25));
    D := Abs(Z - ZR);
    if D > HW + 5.0 then
      Exit(0.0);
    Result := 1.0 - TopoSmoothStep(HW, HW + 5.0, D);
  end;

  function TopoWave(X, Z: Integer): Single;
  var
    Amp, N0, Roll, M, H, LF, RF, F, VF, Bed, WL: Single;
  begin
    Amp := FGridY / 48.0;
    { gentle broad undulation of the plain (1..2 voxels, very low
      frequency) - neighbouring columns never saw-tooth }
    N0 := TopoVNoise(X * 0.031 + 211.0, Z * 0.031 + 43.0, Seed + 977);
    Roll := (N0 - 0.5) * 2.0;
    { seeded single hills on the coarse cell lattice }
    M := TopoMountains(X, Z);
    H := BaseH + 1 + (Roll + M) * Amp;
    { lakes and the meandering river carve smooth bowls below the
      waterline; the bed sinks 3..5 voxels under the waterline at the
      centre and blends back into the plain at the bank }
    if WaterLevel > 0 then
      WL := WaterLevel
    else
      WL := 1e9;
    LF := TopoLakes(X, Z);
    RF := TopoRiver(X, Z);
    if LF > RF then
      F := LF
    else
      F := RF;
    if F > 0.0001 then
    begin
      VF := Max(3, BaseH - (FGridY div 12)) + 1.0;
      Bed := H + (WL - (3.0 + 2.0 * F) - H) * F;
      if Bed < VF then
        Bed := VF;
      if Bed < H then
        H := Bed;
    end;
    Result := H;
  end;

  function Rnd01Of(V: Cardinal): Single;
  begin
    Result := V / 4294967295.0;
  end;
  { Road segment control values - the CPU mirror of roadSeg in
    SRC_COMMANDS (seeded per segment: the x band spans the whole map so
    every segment forms one continuous lane that links both base pads,
    the centre line wanders as a sine curve or a straight angled lane). }

  procedure RoadSeg(RI: Integer; out X0, X1, ZC, Curve, Slope: Single);
  var
    RH: Cardinal;
    RK: Single;
  begin
    RH := PCGHash(Cardinal(Seed) + 1009 * Cardinal(RI + 1));
    X0 := 1.0;
    X1 := FGridX - 2.0;
    ZC := 6.0 + ((FGridZ - 12) * Rnd01Of(PCGHash(RH + 51)));
    RK := Rnd01Of(PCGHash(RH + 97));
    if RK < 0.5 then
    begin
      Curve := 1.0;
      Slope := 0.0;
    end
    else
    begin
      Curve := 0.0;
      Slope := (RK - 0.75) * 0.22;
    end;
  end;
  { Centre line z of road segment RI at column X - mirrors roadCenterZ
    of SRC_COMMANDS. }

  function RoadCenterZ(X: Single; RI: Integer): Single;
  var
    X0, X1, ZC, Curve, Slope: Single;
    RH: Cardinal;
  begin
    RoadSeg(RI, X0, X1, ZC, Curve, Slope);
    if Curve > 0.5 then
    begin
      RH := PCGHash(Cardinal(Seed) + 1009 * Cardinal(RI + 1));
      Result := ZC + (3.0 + 9.0 * Rnd01Of(PCGHash(RH + 133))) * Sin((X - X0) * 0.06 + 6.28318 * Rnd01Of(PCGHash(RH + 181)));
    end
    else
      Result := ZC + Slope * (X - X0);
  end;
  { Flattened surface of a column - the CPU mirror of topoFlatten in
    SRC_COMMANDS: the graded base pads, module pads and seeded road bands
    ease the natural height back toward the flat baseline. Trees must test
    their anchor against THIS height, not the raw wave, or a trunk rooted
    on the natural crest sinks into the graded fill of a neighbouring pad. }

  function TopoFlatHeight(X, Z: Integer): Single;
  var
    H, DPad, DMod, D, XQ, DX, DZ, ZC, Curve, Slope, X0, X1: Single;
    RI, S: Integer;
    PBXF, CZF, MZ0, MZ1, MZ2, BX: Single;
  begin
    H := TopoWave(X, Z);
    PBXF := Max(6, Floor(FGridX / 12.0));
    CZF := Floor(FGridZ * 0.5);
    MZ0 := Floor(FGridZ / 6.0);
    MZ1 := Floor(FGridZ / 3.0);
    MZ2 := Floor((5.0 * FGridZ) / 6.0);
    // distance to the two flattened base pads around the ring castles
    DPad := 1e9;
    DX := Max(PBXF - 6.0 - X, Max(X - (PBXF + 6.0), 0.0));
    DZ := Max(CZF - 6.0 - Z, Max(Z - (CZF + 6.0), 0.0));
    if Hypot(DX, DZ) < DPad then
      DPad := Hypot(DX, DZ);
    DX := Max((FGridX - 1.0 - PBXF) - 6.0 - X, Max(X - (FGridX - 1.0 - PBXF + 6.0), 0.0));
    DZ := Max(CZF - 6.0 - Z, Max(Z - (CZF + 6.0), 0.0));
    if Hypot(DX, DZ) < DPad then
      DPad := Hypot(DX, DZ);
    // distance to the small module pads (both sides, three Z rows each)
    DMod := 1e9;
    for S := 0 to 1 do
    begin
      if S = 0 then
        BX := PBXF
      else
        BX := FGridX - 1.0 - PBXF;
      DX := Max(BX - 6.0 - X, Max(X - (BX + 6.0), 0.0));
      DZ := Max(MZ0 - 3.0 - Z, Max(Z - (MZ0 + 3.0), 0.0));
      if Hypot(DX, DZ) < DMod then
        DMod := Hypot(DX, DZ);
      DZ := Max(MZ1 - 3.0 - Z, Max(Z - (MZ1 + 3.0), 0.0));
      if Hypot(DX, DZ) < DMod then
        DMod := Hypot(DX, DZ);
      DZ := Max(MZ2 - 3.0 - Z, Max(Z - (MZ2 + 3.0), 0.0));
      if Hypot(DX, DZ) < DMod then
        DMod := Hypot(DX, DZ);
    end;
    { shoulder blends exactly as topoFlatten in SRC_COMMANDS: the base
      pads ease back into the natural shape over 8 voxels, the module
      pads over 6 - separate distances, separate radii }
    if DPad < 8.0 then
      H := BaseH + 1.0 + (H - (BaseH + 1.0)) * EnsureRange(DPad / 8.0, 0.0, 1.0);
    if DMod < 6.0 then
      H := BaseH + 1.0 + (H - (BaseH + 1.0)) * EnsureRange(DMod / 6.0, 0.0, 1.0);
    // graded road shoulders of the seed-driven segments
    for RI := 0 to RoadCount - 1 do
    begin
      RoadSeg(RI, X0, X1, ZC, Curve, Slope);
      XQ := Min(Max(Single(X), X0), X1);
      if X < X0 then
        DX := X0 - X
      else if X > X1 then
        DX := X - X1
      else
        DX := 0.0;
      DZ := Z - RoadCenterZ(XQ, RI);
      D := Hypot(DX, DZ);
      if D < 11.0 then
        H := BaseH + 1.0 + (H - (BaseH + 1.0)) * EnsureRange(D / 11.0, 0.0, 1.0);
    end;
    Result := H;
  end;
  { Topmost solid cell of the generated column (the crust voxel), with the
    same clamps the shader applies: the valley floor dips at most to
    BaseH - FGridY/12 (never below Y = 3), the crest never rises past
    BaseH + FGridY/3 nor above FGridY - 6 (open sky above the peaks).
    The height INCLUDES the pad / road flattening so the surface mirrors
    the column the shader actually builds. }

  function TopoSurface(X, Z: Integer): Integer;
  var
    H, ValFloor: Integer;
  begin
    H := Floor(TopoFlatHeight(X, Z) + 0.5);
    ValFloor := Max(3, BaseH - (FGridY div 12));
    if H < ValFloor then
      H := ValFloor;
    if H > BaseH + (FGridY div 3) then
      H := BaseH + (FGridY div 3);
    if H > FGridY - 6 then
      H := FGridY - 6;
    Result := H - 1;
  end;
  { True when (X, Z) lies on or near any seeded road segment (inside the
    graded band plus its shoulder blend) - trees only stand on natural
    ground. Mirrors roadDist of SRC_COMMANDS (wide core lane + 11-voxel
    shoulder grading). }

  function OnRoad(X, Z: Integer): Boolean;
  var
    RI: Integer;
    X0, X1, ZC, Curve, Slope, XQ, DX, DZ: Single;
  begin
    Result := False;
    for RI := 0 to 2 do
    begin
      if RI >= RoadCount then
        Break;
      RoadSeg(RI, X0, X1, ZC, Curve, Slope);
      XQ := Min(Max(Single(X), X0), X1);
      if X < X0 then
        DX := X0 - X
      else if X > X1 then
        DX := X - X1
      else
        DX := 0.0;
      DZ := Z - RoadCenterZ(XQ, RI);
      if Hypot(DX, DZ) <= 11.0 then
        Exit(True);
    end;
  end;

begin
  AddClearCmd;
  { Every rebuild starts dam-free - only the seeded arena below raises a
    dam layout (the OpenRA import resets the fields the same way). }
  FDamMap := False;
  FDamCX := 0;
  FDamWaterY := 0;
  FDamResSide := 0;
  // The arena was authored for 96x96 ground area; it is stretched onto the
  // active world size so it works on every grid (Y stays absolute).
  // The BASES are plain open sand-castle ring walls around the base centre
  // columns; the destructible module cores (mortar / ramp / pad gates) are
  // built separately at the positions the game layer computes.
  if APreset = 1 then
  begin
    // ---- Battle arena: player left, AI right, seeded biome terrain ----
    // Base ground line measured upward from the bottom floor (Y = 0):
    // BaseH := FGridY div 3 leaves roughly two thirds of the grid height
    // above it as open sky and headroom for tall peaks. Wide flat maps
    // (FGridX >= 192) keep generous open sky this way instead of filling
    // the box to the top.
    BaseH := FGridY div 3;
    // Tell the game layer the ground line its castle core modules sit on
    // (ModuleCore is the single source of truth for both sides), and drop
    // any custom base sites a previous OpenRA import seated - the seeded
    // arena always builds at the formula positions.
    FGame.SetArenaGround(BaseH);
    FGame.SetSideBasePos(0, -1, -1);
    FGame.SetSideBasePos(1, -1, -1);
    { Base centre column of both halves (player left / AI right) - the
      position every base structure, start army and reinforcement spawn
      anchors around. }
    PBX := Max(6, FGridX div 12);
    { A fresh arena starts without tree anchors - the scatter below fills
      the list again (SetWorld already cleared it on world size switches). }
    FGame.ClearTrees;
    { The TARGET WATER LEVEL sits just below the baseline: WaterLevel =
      BaseH - 2, clamped to a sane band anchored at FGridY. Valleys below
      the level fill with water up to it (never above), so only genuine
      valleys flood while the graded pads and roads stay dry on every
      world size. }
    WaterLevel := EnsureRange(BaseH - 2, 4, FGridY - 8);
    FWaterLevel := WaterLevel;
    { Layout seed: 0 = desert (sand crust, warm sky), 1 = grassland
      (grass crust, denser trees), 2 = night biome, 3 = snow biome
      (1-voxel mtIce / snow-tinted crust over dark mtSoil, so blasts and
      digging expose dark subsoil craters beneath the snow). The rolling
      hills, valleys, ridges and the road segments all derive from the
      seed. }
    Seed := FArenaSeed;
    if Seed < 0 then
      Seed := ArenaRandom(1000000);
    Biome := Seed mod 4;
    FMapBiome := Biome;
    { The Settings tab stays untouched on arena (re)builds - the player's
    time of day, weather, style and toggles carry over to the new seed.
    The night biome pins its own lighting through the uBiome uniform. }
    { 0..3 seed-driven road segments wander across the map (some seeds
      produce zero roads); the tree placement mirrors the same count. }
    RoadCount := (Seed shr 16) and 3;
    { Rolling topography command: every column fills with cohesive mtSoil
      up to its seeded multi-wave height and wears a 1-voxel biome crust
      (desert sand / grassland plant / snow biome bright mtIce), with
      exposed rock on the steeper slopes, packed sand on the graded road
      bands and valley water up to the waterline. Only the compact base
      pads and the seeded winding road segments are flat. }
    AddTopoCmd(BaseH, Seed, WaterLevel, Biome);
    { ---- OPTIONAL DAM-BREACH LAYOUT ------------------------------------
      Roughly one in four random arena seeds builds a dam map instead of
      the rolling topography read: a deep lower valley on one half (floor
      around BaseH - 3), an elevated reservoir basin on the opposite half
      (floor around BaseH + 1) filled with water up to FDamWaterY =
      BaseH + 10, separated by a thick curved retaining dam wall (3..4
      voxels thick, crest at FDamWaterY + 2) of destructible mtWall and
      mtSoil - mortars, tanks or Catling tunnels at the base can breach
      it and let the reservoir pour into the valley. }
    { The dam layout flags live in the FDamMap / FDamCX / FDamWaterY /
      FDamResSide fields so BuildGameCommands can read them after the
      build - a non-dam seed leaves them at the reset values above. }
    FDamMap := ((Seed shr 5) mod DAM_CHANCE_MOD) = 0;
    if FDamMap then
    begin
      { Reservoir waterline: anchored at the vertical grid height FGridY -
        the crest at FDamWaterY + 2 never rises past FGridY - 6, so the
        upper sky above the dam stays open on every world size. }
      FDamWaterY := EnsureRange(BaseH + DAM_WATER_DY, 8, FGridY - 8);
      { the wall runs along Z across the middle of the map; a dedicated
        seed bit spreads the player start fairly 50/50 between the dry
        shoreline terrace on the reservoir side (top) and the valley
        (bottom), independent of the dam bow }
      if ((Seed shr 9) and 1) = 0 then
      begin
        FDamResSide := 0;   // player top: reservoir on the player half
        FDamCX := FGridX div 3;
      end
      else
      begin
        FDamResSide := 1;   // player bottom: reservoir on the AI half
        FDamCX := (2 * FGridX) div 3;
      end;
      { carve the LOWER VALLEY half down to about BaseH - 3 (a hard carve
        command - the generated topography is solid soil) }
      if FDamResSide = 0 then
        AddCarveCmd(0, FDamCX - 3, Max(3, BaseH - (FGridY div 12)) + 1, FGridY - 2, 1, FGridZ - 2)
      else
        AddCarveCmd(FDamCX + 3, FGridX - 1, Max(3, BaseH - (FGridY div 12)) + 1, FGridY - 2, 1, FGridZ - 2);
      { level the RESERVOIR BASIN half: soil body up to BaseH + 1 }
      if FDamResSide = 0 then
        AddBoxCmd(1, FDamCX - 4, Max(3, BaseH - (FGridY div 12)) + 1, BaseH + 1, 1, FGridZ - 2, TMaterialType.mtSoil)
      else
        AddBoxCmd(FDamCX + 4, FGridX - 2, Max(3, BaseH - (FGridY div 12)) + 1, BaseH + 1, 1, FGridZ - 2, TMaterialType.mtSoil);
      { fill the reservoir with water up to FDamWaterY }
      if FDamResSide = 0 then
        AddBoxCmd(1, FDamCX - 4, BaseH + 2, FDamWaterY, 1, FGridZ - 2, TMaterialType.mtWater)
      else
        AddBoxCmd(FDamCX + 4, FGridX - 2, BaseH + 2, FDamWaterY, 1, FGridZ - 2, TMaterialType.mtWater);
      { straight soil abutment on the reservoir side of the curved wall:
        it spans every bow position, rises one above the waterline and so
        seals the gap between the basin edge and the wall footprint -
        without it the reservoir drains sideways over the natural
        terrain whenever the bow bends away from the basin }
      if FDamResSide = 0 then
        AddBoxCmd(FDamCX - 3, FDamCX + 1, Max(3, BaseH - (FGridY div 12)), FDamWaterY + 1, 1, FGridZ - 2, TMaterialType.mtSoil)
      else
        AddBoxCmd(FDamCX + 1, FDamCX + 3, Max(3, BaseH - (FGridY div 12)), FDamWaterY + 1, 1, FGridZ - 2, TMaterialType.mtSoil);
      { basin rim along the outer map edges of the reservoir half: the
        natural border columns stay far below the waterline, so solid
        soil strips one above FDamWaterY keep the water inside until the
        dam itself breaks }
      if FDamResSide = 0 then
      begin
        AddBoxCmd(0, FDamCX + 1, Max(3, BaseH - (FGridY div 12)), FDamWaterY + 1, 0, 0, TMaterialType.mtSoil);
        AddBoxCmd(0, FDamCX + 1, Max(3, BaseH - (FGridY div 12)), FDamWaterY + 1, FGridZ - 1, FGridZ - 1, TMaterialType.mtSoil);
        AddBoxCmd(0, 0, Max(3, BaseH - (FGridY div 12)), FDamWaterY + 1, 0, FGridZ - 1, TMaterialType.mtSoil);
      end
      else
      begin
        AddBoxCmd(FDamCX + 1, FGridX - 1, Max(3, BaseH - (FGridY div 12)), FDamWaterY + 1, 0, 0, TMaterialType.mtSoil);
        AddBoxCmd(FDamCX + 1, FGridX - 1, Max(3, BaseH - (FGridY div 12)), FDamWaterY + 1, FGridZ - 1, FGridZ - 1, TMaterialType.mtSoil);
        AddBoxCmd(FGridX - 1, FGridX - 1, Max(3, BaseH - (FGridY div 12)), FDamWaterY + 1, 0, FGridZ - 1, TMaterialType.mtSoil);
      end;
      { the CURVED RETAINING WALL: 3..4 voxels thick along Z with a gentle
        sine curve in X, crest at FDamWaterY + 2 - destructible mtWall core
        over mtSoil shoulders so a breach at the base drains the reservoir.
        The curve is approximated by a few straight Z runs (each one box
        command) so the command budget stays small on every world size. }
      DamSeg := 8;
      if FGridZ < 48 then
        DamSeg := 4;
      for I := 0 to DamSeg - 1 do
      begin
        if FCmdCount >= MAX_COMMANDS - 6 then
          Break;   // never eat the command budget
        DamZ0 := (I * FGridZ) div DamSeg;
        DamZ1 := ((I + 1) * FGridZ) div DamSeg - 1;
        DamBow := Round(Sin((DamZ0 + DamZ1) * 0.5 / Max(1, FGridZ - 1) * PI) * 2.0);
        DamX0 := FDamCX + DamBow - 1;
        DamX1 := FDamCX + DamBow + 2;
        AddBoxCmd(DamX0, DamX1, Max(3, BaseH - (FGridY div 12)), FDamWaterY + 2, DamZ0, DamZ1, TMaterialType.mtWall);
        AddBoxCmd(DamX0, DamX0, Max(3, BaseH - (FGridY div 12)), BaseH, DamZ0, DamZ1, TMaterialType.mtSoil);
        AddBoxCmd(DamX1, DamX1, Max(3, BaseH - (FGridY div 12)), BaseH, DamZ0, DamZ1, TMaterialType.mtSoil);
      end;
      { dam maps keep the reservoir water supported behind the wall: the
        waterline absorption of the shader must not drain it }
      FWaterLevel := FDamWaterY;
      { ---- DRY SHORELINE TERRACE around the upper-side base --------------
        A solid mtSoil bank topped with a sand crust rises to FDamWaterY + 1
        around the reservoir-side base position (radius roughly 18..21,
        clear of the dam wall crest), so the base structure, the start
        army and every reinforcement spawn stand on a WIDE dry plateau
        at FDamWaterY + 2 instead of submerged in the reservoir water -
        the silo anchor sits cleanly seated on the terrace top with full
        headroom, never clipped by the dam wall trim or the waterline.
        The game layer receives the raised ground line through
        SetSideGround, and a sloped soil ramp grades the terrace edge on
        the dam flank down into the lower valley so tanks and catlings
        drive off the plateau instead of dropping over the terrace rim. }
      TerraceR := 18 + ArenaRandom(4);   // 18..21 voxel radius
      if FDamResSide = 0 then
        TerrCX := PBX
      else
        TerrCX := FGridX - 1 - PBX;
      TerrCX := EnsureRange(TerrCX, 4, FGridX - 5);
      TerrX0 := Max(1, TerrCX - TerraceR);
      TerrX1 := Min(FGridX - 2, TerrCX + TerraceR);
      TerrZ0 := Max(1, (FGridZ div 2) - TerraceR);
      TerrZ1 := Min(FGridZ - 2, (FGridZ div 2) + TerraceR);
      { keep the terrace clear of the dam wall crest: trim the box on the
        wall side so the bank never buries the retaining wall }
      if FDamResSide = 0 then
        TerrX1 := Min(TerrX1, FDamCX - 4)
      else
        TerrX0 := Max(TerrX0, FDamCX + 4);
      if TerrX1 > TerrX0 then
      begin
        AddBoxCmd(TerrX0, TerrX1, 1, FDamWaterY, TerrZ0, TerrZ1, TMaterialType.mtSoil);
        AddBoxCmd(TerrX0, TerrX1, FDamWaterY + 1, FDamWaterY + 1, TerrZ0, TerrZ1, TMaterialType.mtSand);
        { the reservoir-side half's ground line sits on the terrace top:
          modules, silo anchor and the spawn height gate follow it. }
        FGame.SetSideGround(FDamResSide, FDamWaterY + 2);
        { ---- OFF-PLATEAU RAMP: a continuous sloped soil road graded from
          the terrace top down along the dam flank into the lower valley,
          so ground units drive off the upper platform cleanly. The ramp
          leaves the terrace on the wall side at mid-Z and steps down one
          voxel per column pair; each step is a flat sand-capped soil box
          spanning the full ramp width, giving a smooth drivable grade. }
        RampTop := FDamWaterY + 1;
        RampBot := Max(3, BaseH - (FGridY div 12)) + 1;
        if RampBot >= RampTop then
          RampBot := RampTop - 1;
        RampZ := FGridZ div 2;
        RampW := 3;   // half-width: the drivable lane spans 7 columns
        if FDamResSide = 0 then
        begin
          { reservoir on the player half: the ramp runs from the terrace
            edge towards the dam, then bends along the dam flank down to
            the valley floor }
          RampX := TerrX1;
          RampEndX := FDamCX + 4;
        end
        else
        begin
          RampX := TerrX0;
          RampEndX := FDamCX - 4;
        end;
        RampLen := Abs(RampEndX - RampX) + 1;
        if RampLen < 2 then
          RampLen := 2;
        RampStep := (RampTop - RampBot) / RampLen;
        for I := 0 to RampLen - 1 do
        begin
          if FCmdCount >= MAX_COMMANDS - 3 then
            Break;   // never eat the command budget
          if FDamResSide = 0 then
            RampX0 := RampX + I
          else
            RampX0 := RampX - I;
          RampY := RampTop - Round(RampStep * I);
          if RampY < RampBot then
            RampY := RampBot;
          { integer step line: the carve and both fills share one cleanly
            rounded Y so no column ever truncates to a mismatched level }
          RampStepY := Round(RampY);
          { carve the lane clear above the step (a HARD carve through the
            solid terrace rim - applyPaint would leave solids standing) and
            fill the step body, so the ramp cuts through the terrace edge
            instead of climbing it }
          AddCarveCmd(RampX0, RampX0, RampStepY + 1, FGridY - 4, RampZ - RampW, RampZ + RampW);
          AddBoxCmd(RampX0, RampX0, 1, RampStepY, RampZ - RampW, RampZ + RampW, TMaterialType.mtSoil);
          AddBoxCmd(RampX0, RampX0, RampStepY + 1, RampStepY + 1, RampZ - RampW, RampZ + RampW, TMaterialType.mtSand);
        end;
      end;
    end;
    // ---- OPEN SAND CASTLES (no floor plates, no floating roofs) ----------
    // Base centre column (player left / AI right); every base is ONLY an
    // earthed, open-topped ring wall of MAT_SAND:
    //   - height SideH + 1 .. SideH + 3 (3 sand voxels above the flat floor)
    //     where SideH is the half's own ground line (the dam arena lifts
    //     the reservoir-side base onto the shoreline terrace)
    //   - NO stone sockets, NO mtArmorP/mtArmorE marker strips at SideH + 2,
    //     NO full mtWood roof plate at SideH + 4, NO stone ground plates -
    //     the flat arena floor IS the base ground.
    //   - a WIDE exit opening faces the battlefield centre so every unit
    //     standing on the flat floor can drive out freely at once.
    // All units spawn directly on the flat floor (SideH) - nothing
    // elevated, nothing to ramp down from, nothing floating above them.
    for Side := 0 to 1 do
    begin
      SideH := FGame.SideBaseH(Side);
      // outer ring wall footprint (sand, open top - no lid of any kind)
      if Side = 0 then
        AddBoxCmd(Max(1, PBX - 4), PBX + 4, SideH + 1, SideH + 3, (FGridZ div 2) - 5, (FGridZ div 2) + 5, TMaterialType.mtSand)
      else
        AddBoxCmd(FGridX - 1 - PBX - 4, FGridX - 1 - PBX + 4, SideH + 1, SideH + 3, (FGridZ div 2) - 5, (FGridZ div 2) + 5, TMaterialType.mtSand);
      // hollow the interior down to the flat floor: the inside of the ring
      // stays clear air above SideH, units stand directly on the floor
      if Side = 0 then
        AddBoxCmd(Max(1, PBX - 3), PBX + 3, SideH + 1, SideH + 3, (FGridZ div 2) - 4, (FGridZ div 2) + 4, TMaterialType.mtEmpty)
      else
        AddBoxCmd(FGridX - 1 - PBX - 3, FGridX - 1 - PBX + 3, SideH + 1, SideH + 3, (FGridZ div 2) - 4, (FGridZ div 2) + 4, TMaterialType.mtEmpty);
      // WIDE EXIT towards the battlefield centre: carve the full wall height
      // (SideH + 1 .. SideH + 3) out of the ring-facing side across 9 voxels
      // of Z around the base centre - tanks and catlings leave instantly.
      if Side = 0 then
        AddBoxCmd(PBX + 3, PBX + 4, SideH + 1, SideH + 3, (FGridZ div 2) - 4, (FGridZ div 2) + 4, TMaterialType.mtEmpty)
      else
        AddBoxCmd(FGridX - 1 - PBX - 4, FGridX - 1 - PBX - 3, SideH + 1, SideH + 3, (FGridZ div 2) - 4, (FGridZ div 2) + 4, TMaterialType.mtEmpty);
      // ---- Castle core modules (both halves) ------------------------------
      // The FUNCTION GATES of the game layer (mortar fire / tank spawns /
      // heli radar) stand OUTSIDE the base rings along Z (D/6, D/3, 5D/6) -
      // they are small pure-sand shapes (plus a single wood beacon voxel),
      // NOT base floor plates or floating roofs: everything stands earthed
      // on the flat floor and is fully destructible.
      // The mortar gate is the ROCKET SILO - exactly ONE
      // destructible mtWall ANCHOR VOXEL directly on the flat floor at
      // (SiloX, SideH + 1, SiloZ). The single wall voxel holds against the
      // powder physics while every blast / shovel can still destroy it.
      // The VISIBLE silo
      // look (flat ring, open hatch, subtle team glow rim) is a pure render
      // SDF over this position (evalSiloSDF, uploaded while intact), and
      // the mortar shells launch fixed at (SiloX, SideH + 5.0, SiloZ) -
      // see TSandboxGame.FireMortar / SiloIntact.
      // Tank ramp: stepped sand staircase - core = top step.
      // Heli pad: flat sand pad with a wood beacon - core = beacon top.
      if FGame.SiloPos(Side, MX, MY, MZ) then
        // exactly ONE anchor voxel - the whole silo gameplay-wise
        AddBoxCmd(MX, MX, SideH + 1, SideH + 1, MZ, MZ, TMaterialType.mtWall);
      if FGame.ModuleCore(Side, smkRamp, MX, MY, MZ) then
        for I := 0 to 2 do
        begin
          if Side = 0 then
          begin
            SX0 := MX - 1 - 2 * (2 - I);
            SX1 := SX0 + 2;
          end
          else
          begin
            SX1 := MX + 1 + 2 * (2 - I);
            SX0 := SX1 - 2;
          end;
          AddBoxCmd(SX0, SX1, SideH + 1, SideH + 1 + I, MZ - 2, MZ + 2, TMaterialType.mtSand);
        end;
      if FGame.ModuleCore(Side, smkPad, MX, MY, MZ) then
      begin
        AddBoxCmd(MX - 2, MX + 2, SideH + 1, SideH + 1, MZ - 2, MZ + 2, TMaterialType.mtSand);
        AddBoxCmd(MX, MX, SideH + 2, MY, MZ, MZ, TMaterialType.mtWood);
      end;
    end;
    { ---- Exclusion zones for the tree scatter ----
      Both base pads (with their graded shoulders) and the module pads
      keep the trees on the natural rolling ground - the exclusion rects
      cover each flat band plus its shoulder blend and the tree margin.
      The seed-driven road segments wander across random parts of the
      map, so their footprint is tested per candidate (OnRoad). }
    AddArea(Max(1, PBX - 16), PBX + 16, (FGridZ div 2) - 16, (FGridZ div 2) + 16);
    AddArea(FGridX - 1 - PBX - 16, Min(FGridX - 2, FGridX - 1 - PBX + 16), (FGridZ div 2) - 16, (FGridZ div 2) + 16);
    for Side := 0 to 1 do
      for ModK := 0 to 2 do
        if FGame.ModulePos(Side, TSbxModuleKind(ModK), MX, MZ) then
          AddArea(MX - 14, MX + 14, MZ - 11, MZ + 11);

    { =====================================================================
      DETERMINISTIC DRY-GROUND TREES - grassland grows a denser stand
      (26..36 trees), desert and night a sparser one (14..24), HARD-CAPPED
      at 36 and clamped against the MAX_COMMANDS - 4 budget so even 1024+
      worlds build in a blink (the COMMANDS pass evaluates every command
      for every voxel once per rebuild). A tree only stands on DRY columns:
      the BaseH-anchored TopoSurface height (the exact mirror of the
      shader terrain) clears the waterline strictly with one spare voxel,
      so the column holds no water voxel at all. The trees are
      compact: a 1x1 mtWood trunk of 2..4 voxels (rarely 5) standing on
      the generated surface, palms lean 1 voxel sideways from half the
      height up, and the crowns are mostly flat 3x1x3 or two-layer 3x2x3
      mtPlant caps; only ~20 % grow the big 5x2x5 crown without the
      outermost corners (= a 5x3 + 3x5 cross). The crowns are REAL voxels,
      so uMaxActiveY of the ray clip includes them automatically via the
      heightmap.
      ===================================================================== }
    if FDamMap then
      TreeTarget := 0   // dam maps grow no tree scatter (the halves are terraced)
    else if Biome = 1 then
      TreeTarget := 26 + ((Seed shr 11) mod 11)
    else if Biome = 3 then
      // snow biome: sparse conifer-like stand over the dark subsoil
      TreeTarget := 10 + ((Seed shr 11) mod 7)
    else
      TreeTarget := 14 + ((Seed shr 11) mod 11);
    if TreeTarget > 36 then
      TreeTarget := 36;                           // HARD CAP (array bound)
    TreesDone := 0;
    TreeN := 0;
    FailTries := 0;
    while (TreesDone < TreeTarget) and (FailTries < 60) do
    begin
      if FCmdCount >= MAX_COMMANDS - 4 then
        Break;   // never eat the command budget (AddCmd drops silently)
      // deterministic spot search: any dry natural column outside the
      // exclusion bands and off the seeded roads, cancel after too many
      // failures
      Found := False;
      for Attempt := 0 to 19 do
      begin
        TX := 6 + ArenaRandom(Max(1, FGridX - 12));
        TZ := 6 + ArenaRandom(Max(1, FGridZ - 12));
        SurY := TopoSurface(TX, TZ);
        { Only natural, unflattened columns take a tree: the raw wave height
          must match the flattened surface, so trunks and SDF canopies sit
          flush on top of the terrain instead of sinking into slopes. All
          4 CARDINAL neighbours must sit at EXACTLY the anchor height -
          perfectly flat local ground - so the 1x1 trunk never roots on
          the flank of a topoMountains cone where a higher neighbour
          column would bury it or a lower one leave it hanging over an
          edge. The candidates stay >= 6 voxels inside both map axes, so
          border mountain boosts can never push a tree onto the rim. }
        SlopeOK := (TopoSurface(TX + 1, TZ) = SurY) and (TopoSurface(TX - 1, TZ) = SurY) and (TopoSurface(TX, TZ + 1) = SurY) and (TopoSurface(TX, TZ - 1) = SurY);
        { the trunk roots flush on the anchor column: its base is the
          first air voxel above the crust, level with all four
          neighbours }
        TrunkBase := SurY + 1;
        if (not InArea(TX, TZ, 2)) and (not TreeTooClose(TX, TZ)) and (not OnRoad(TX, TZ)) and (SurY >= WaterLevel + 2) and SlopeOK and (Floor(TopoWave(TX, TZ) + 0.5) - 1 = SurY) then
        begin
          { The tallest crown (CrownR up to 3.5 + trunk 5) must stay inside
            the SDF crown headroom below the grid ceiling, so ridge trees
            never clip flat at the top of the box. }
          if SurY + 10 > FGridY - 9 then
            Continue;   // too high: try the next candidate column
          Found := True;
          Break;
        end;
      end;
      if not Found then
      begin
        Inc(FailTries);
        Continue;
      end;
      FailTries := 0;
      // ---- build the tree (2..4 box commands) --------------------------
      // compact trunk of 2..4 voxels, rarely a taller one (5), rooted
      // flush on the anchor column surface (TrunkBase = SurY + 1)
      TrunkH := 2 + ArenaRandom(3);
      if ArenaRandom(9) = 0 then
        TrunkH := 5;
      CrownX := TX;
      CrownZ := TZ;
      if (ArenaRandom(10) < 4) and (TrunkH >= 4) then
      begin
        // PALM: the lower half stands straight, the upper half leans
        // exactly 1 voxel sideways (alternating X / Z via the seed)
        Half := TrunkH div 2;
        if ArenaRandom(2) = 0 then
        begin
          OffX := 1 - 2 * ArenaRandom(2);   // +1 or -1
          OffZ := 0;
          AddBoxCmd(TX, TX, TrunkBase, TrunkBase + Half - 1, TZ, TZ, TMaterialType.mtWood);
          AddBoxCmd(TX + OffX, TX + OffX, TrunkBase + Half, TrunkBase + TrunkH - 1, TZ, TZ, TMaterialType.mtWood);
          CrownX := TX + OffX;
        end
        else
        begin
          OffX := 0;
          OffZ := 1 - 2 * ArenaRandom(2);
          AddBoxCmd(TX, TX, TrunkBase, TrunkBase + Half - 1, TZ, TZ, TMaterialType.mtWood);
          AddBoxCmd(TX, TX, TrunkBase + Half, TrunkBase + TrunkH - 1, TZ + OffZ, TZ + OffZ, TMaterialType.mtWood);
          CrownZ := TZ + OffZ;
        end
      end
      else
        // straight trunk: one 1x1 column of mtWood
        AddBoxCmd(TX, TX, TrunkBase, TrunkBase + TrunkH - 1, TZ, TZ, TMaterialType.mtWood);
      // crown on the trunk top: a voxelized leaf cluster (3x2x3 sphere
      // shape of mtPlant) so every leaf cell collides, burns and shatters
      // on its own; the soft SDF canopy renders from the tree record on
      // top with wind sway
      MY := TrunkBase + TrunkH;
      for CrownY := 0 to 1 do
        for CrownDX := -1 to 1 do
          for CrownDZ := -1 to 1 do
          begin
            { sphere mask: corners drop out, the centre column always stays }
            if (Abs(CrownDX) = 1) and (Abs(CrownDZ) = 1) and (CrownY = 1) then
              Continue;
            if FCmdCount >= MAX_COMMANDS - 2 then
              Break;
            AddBoxCmd(CrownX + CrownDX, CrownX + CrownDX, MY + CrownY, MY + CrownY, CrownZ + CrownDZ, CrownZ + CrownDZ, TMaterialType.mtPlant);
          end;
      { hybrid SDF canopy mirror: the soft crown renders above the intact
        trunk anchor (CrownR / TrunkH / sway phase / palm lean flag). The
        anchor rides at TrunkBase - the first air voxel above the crust -
        so the voxel trunk and the SDF canopy share the exact same ground
        contact height. }
      TreeRec.X := TX + 0.5;
      TreeRec.Y := TrunkBase;
      TreeRec.Z := TZ + 0.5;
      if ArenaRandom(5) = 0 then
        TreeRec.CrownR := 2.6 + ArenaRandom(10) * 0.1
      else
        TreeRec.CrownR := 1.6 + ArenaRandom(10) * 0.1;
      TreeRec.TrunkH := TrunkH;
      TreeRec.Phase := ArenaRandom(628) * 0.01;
      TreeRec.Palm := (CrownX <> TX) or (CrownZ <> TZ);
      FGame.AddTree(TreeRec);
      TreeXs[TreeN] := TX;
      TreeZs[TreeN] := TZ;
      Inc(TreeN);
      Inc(TreesDone);
    end;
    { The tree records live in the game layer; a fresh arena clears the
      previous anchors first (SetWorld also resets them on a size switch). }
  end;
end;

procedure TSkiaCatlingCommando3D.BuildCommands;
var
  CX, CY, CZ: Integer;
  Painting, Scatter: Boolean;
  Mat: TMaterialType;
  BR, GL: Integer;
begin
  FCmdCount := 0;
  FParamLock.Acquire;
  try
    if FPendingClear then
    begin
      AddClearCmd;
      FPendingClear := False;
    end;
    if FPendingPreset > 0 then
    begin
      BuildPresetCommands(FPendingPreset);
      FPendingPreset := 0;
    end;
    { The queued OpenRA import builds its world after the clear command
      above (the queue flag is worker-local - set by the tick's load path
      in ApplyPendingGameActions, drained here once). }
    if FOpenRABuildQueued then
    begin
      FOpenRABuildQueued := False;
      BuildOpenRAMapCommands(FOpenRAMapData);
    end;
    Mat := FSelectedMaterial;
    BR := FBrushRadius;
    GL := FGroundLevel;
    // Painting requires a held left button + the cursor inside the viewport
    Painting := (FPainting and (not FOverUI) and (FPickMode > 0));
  finally
    FParamLock.Release;
  end;
  if Painting and ComputePaintCenter(Mat, GL, CX, CY, CZ) then
  begin
    // Dynamic materials spray with the scattered airbrush flag, solids and
    // the eraser paint continuously (2D behaviour).
    case Mat of
      TMaterialType.mtSand, TMaterialType.mtSalt, TMaterialType.mtPowder, TMaterialType.mtWater, TMaterialType.mtOil, TMaterialType.mtLava, TMaterialType.mtAcid, TMaterialType.mtNitro, TMaterialType.mtFire, TMaterialType.mtSteam, TMaterialType.mtSnow:
        Scatter := True;
    else
      Scatter := False;
    end;
    AddSphereCmd(CX, CY, CZ, BR, Mat, Scatter);
  end;
end;
{ =============================================================================
  MOUSE PICK + ORBIT CAMERA
============================================================================= }

procedure TSkiaCatlingCommando3D.UpdatePickFromData;
var
  Idx, Mode: Integer;
begin
  FPickMode := 0;
  Mode := Trunc(FPickData[0]);
  if Mode = 1 then
  begin
    // Exact 3D-DDA voxel hit (written by the RENDER pass)
    Idx := Trunc(FPickData[1]);
    if (Idx >= 0) and (Idx < FGridX * FGridY * FGridZ) then
    begin
      FPickX := Idx mod FGridX;
      FPickY := (Idx div FGridX) mod FGridY;
      FPickZ := Idx div (FGridX * FGridY);
      FPickNX := FPickData[5];
      FPickNY := FPickData[6];
      FPickNZ := FPickData[7];
      FPickMode := 1;
    end;
  end
  else if Mode = 2 then
  begin
    // Ground plane fallback (empty box): world hit -> grid column
    FPickGX := ClampI(Trunc((FPickData[2] - FBoxMinX) / VOXEL_WORLD), 0, FGridX - 1);
    FPickGZ := ClampI(Trunc((FPickData[4] - FBoxMinZ) / VOXEL_WORLD), 0, FGridZ - 1);
    FPickMode := 2;
  end;
  // publish the fresh pick for the MAIN thread - the dig
  // tool captures the start point of a click / drag on MouseDown, which
  // runs there (the pick itself stays worker-owned).
  FParamLock.Acquire;
  try
    FSharedPickMode := FPickMode;
    FSharedPickX := FPickX;
    FSharedPickY := FPickY;
    FSharedPickZ := FPickZ;
    FSharedPickGX := FPickGX;
    FSharedPickGZ := FPickGZ;
  finally
    FParamLock.Release;
  end;
end;

function TSkiaCatlingCommando3D.ComputePaintCenter(AMat: TMaterialType; ALevel: Integer; out CX, CY, CZ: Integer): Boolean;
begin
  Result := False;
  if FPickMode = 1 then
  begin
    if AMat = TMaterialType.mtEraser then
    begin
      // The eraser eats the surface itself, everything else is painted
      // one step in front of it (along the DDA face normal).
      CX := FPickX;
      CY := FPickY;
      CZ := FPickZ;
    end
    else
    begin
      CX := FPickX + Round(FPickNX);
      CY := FPickY + Round(FPickNY);
      CZ := FPickZ + Round(FPickNZ);
    end;
    Result := True;
  end
  else if FPickMode = 2 then
  begin
    CX := FPickGX;
    CY := ALevel;
    CZ := FPickGZ;
    Result := True;
  end;
  if Result then
  begin
    CX := ClampI(CX, 0, FGridX - 1);
    CY := ClampI(CY, 0, FGridY - 1);
    CZ := ClampI(CZ, 0, FGridZ - 1);
  end;
end;

procedure TSkiaCatlingCommando3D.ComputeCamera(out Eye, Fwd, Right, Up: TVec3);
const
  WORLD_UP: TVec3 = (
    X: 0.0;
    Y: 1.0;
    Z: 0.0
  );
var
  HorizR: Single;
begin
  // Spherical orbit around the eased look-at point (FLookX/Y/Z)
  HorizR := FDist * Cos(FPitch);
  Eye.X := FLookX + HorizR * Sin(FYaw);
  Eye.Y := FLookY + FDist * Sin(FPitch);
  Eye.Z := FLookZ + HorizR * Cos(FYaw);
  // eye -> target
  Fwd.X := FLookX - Eye.X;
  Fwd.Y := FLookY - Eye.Y;
  Fwd.Z := FLookZ - Eye.Z;
  Fwd := VecNormalize(Fwd);
  Right := VecNormalize(VecCross(Fwd, WORLD_UP));
  Up := VecCross(Right, Fwd);
end;
{ =============================================================================
  GPU SIMULATION PIPELINE (worker thread, fixed 25 Hz tick)
  COMMANDS -> UNITS (one-shot stamp list) -> DETONATE -> PLAN -> PHYSICS
  (ping-pong) -> HEIGHTMAP -> OCCUPANCY -> height PBO readback queue.
  The RENDER pass runs every frame (free rate) in RenderFrame below, so the
  camera and the mouse pick stay smooth while the cell physics is fixed.
  Living units are drawn by their SDFs, the stamp list carries only the
  one-shot debris / payload records applied once per tick by RunUnitsPass.
============================================================================= }

procedure TSkiaCatlingCommando3D.RunSimulationTick(const ATime: Double);
var
  Mapped: Pointer;
  ZeroVal, ClaimNoneVal: Cardinal;
  HI: TSbxHeliInput;
  CI: TSbxControlInput;
  ClearCnt, WriteCnt, FlashCnt: Integer;
  ArenaReset: Boolean;
  UnitsCap: Integer;
begin
  wglMakeCurrent(FDummyDC, FGLContext);

  // ---- 1. Async readbacks (R8UI W*Z each, written one tick ago) ------------
  // Heightmap: topmost solid voxel per column. SurfaceMap: the material id
  // of that voxel (colours the minimap by the real terrain material).
  if (FHeightFilled >= 2) and (Length(FHeightMap) >= FGridX * FGridZ) then
  begin
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FHeightPBOs[(FHeightPBOIndex + 1) mod 3]);
    Mapped := glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, NativeInt(Int64(FGridX) * FGridZ), GL_MAP_READ_BIT);
    if Mapped <> nil then
    begin
      System.Move(Mapped^, FHeightMap[0], FGridX * FGridZ);
      glUnmapBuffer(GL_PIXEL_PACK_BUFFER);
      FHeightValid := True;
      FMinimapDirty := True;
    end;
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
  end;
  if (FSurfFilled >= 2) and (Length(FSurfaceMap) >= FGridX * FGridZ) then
  begin
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FSurfPBOs[(FSurfPBOIndex + 1) mod 3]);
    Mapped := glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, NativeInt(Int64(FGridX) * FGridZ), GL_MAP_READ_BIT);
    if Mapped <> nil then
    begin
      System.Move(Mapped^, FSurfaceMap[0], FGridX * FGridZ);
      glUnmapBuffer(GL_PIXEL_PACK_BUFFER);
      FMinimapDirty := True;
    end;
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
  end;
  if (FBedFilled >= 2) and (Length(FBedMap) >= FGridX * FGridZ) then
  begin
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FBedPBOs[(FBedPBOIndex + 1) mod 3]);
    Mapped := glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, NativeInt(Int64(FGridX) * FGridZ), GL_MAP_READ_BIT);
    if Mapped <> nil then
    begin
      System.Move(Mapped^, FBedMap[0], FGridX * FGridZ);
      glUnmapBuffer(GL_PIXEL_PACK_BUFFER);
    end;
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
  end;

  { Water bed Y rides the same one-tick delay as the heightmap: it completes
    the per-column triple (surface Y, material, bed Y) the A* water rules
    read. }
  if (FBedFilled >= 2) and (Length(FBedMap) >= FGridX * FGridZ) then
  begin
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FBedPBOs[(FBedPBOIndex + 1) mod 3]);
    Mapped := glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, NativeInt(Int64(FGridX) * FGridZ), GL_MAP_READ_BIT);
    if Mapped <> nil then
    begin
      System.Move(Mapped^, FBedMap[0], FGridX * FGridZ);
      glUnmapBuffer(GL_PIXEL_PACK_BUFFER);
    end;
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
  end;

  // ---- 2. UI intents + game logic step (25 Hz) -----------------------------
  ApplyPendingGameActions;
  if FHeightValid then
    FGame.SetHeightmap(FHeightMap, True)
  else
    FGame.SetHeightmap(FHeightMap, False);
  { The surface material map feeds the bulk-matter classification (buried
    tanks + catling dig steps). It rides the same validity flag as the
    heightmap (both PBOs were queued together). }
  if FHeightValid then
    FGame.SetSurfaceMap(FSurfaceMap, True)
  else
    FGame.SetSurfaceMap(FSurfaceMap, False);
  { Water bed Y of each column - feeds the A* water-depth rules of the
    ground units (tanks / catlings). Same validity flag as the heightmap. }
  if FHeightValid then
    FGame.SetBedMap(FBedMap, True)
  else
    FGame.SetBedMap(FBedMap, False);
  { Unified direct control - the pending F/Control click is applied INSIDE
    the worker before the game step, then the held keys feed the
    TSbxControlInput of the taken-over unit (any kind). Every click
    advances the camera cycle: off -> exterior chase view -> interior
    cockpit of the same heli (ground units have no cockpit and exit
    straight away) -> off again. }
  if FPendingControlToggle then
  begin
    FPendingControlToggle := False;
    if FGame.ControlledUnitIdx < 0 then
    begin
      { off -> take over the selected unit in the exterior chase view }
      if FGame.ControlSelectedUnit <> nil then
        FControlCam := 1;
    end
    else if FControlCam = 2 then
    begin
      { interior cockpit -> release the unit back to the normal view }
      FGame.ReleaseControl;
      FControlCam := 0;
    end
    else if (FGame.ControlledUnit <> nil) and (FGame.ControlledUnit.Kind = sukHeli) then
    begin
      { exterior -> interior cockpit; the SAME heli stays under control,
        only the camera moves into the machine }
      FControlCam := 2;
    end
    else
    begin
      { exterior with a ground unit has no cockpit - the cycle exits }
      FGame.ReleaseControl;
      FControlCam := 0;
    end;
  end;
  { Esc or a cockpit right-click ends the direct control at once, no
    matter which cycle state was active }
  if FPendingControlExit then
  begin
    FPendingControlExit := False;
    if FGame.ControlledUnitIdx >= 0 then
      FGame.ReleaseControl;
    FControlCam := 0;
  end;
  HI := HeliInputFromKeys;
  CI := ControlInputFromKeys;
  { Resolved weather drives both the shader overlays and the sparse physical
    precipitation seeding of the game layer. }
  FGame.SetWeather(ResolveWeather);
  { Symmetric per-side unit cap: the Settings stepper writes the record on
    the main thread, the worker forwards the live value here every tick so
    the enemy AI reinforcement gates follow a changed cap at once. }
  FParamLock.Acquire;
  try
    UnitsCap := FSettings.MaxUnitsPerSide;
  finally
    FParamLock.Release;
  end;
  FGame.SetMaxUnitsPerSide(UnitsCap);
  FGame.Update(TICK_INTERVAL, HI, CI);
  FGame.UpdateAmbienceSfx(FMapBiome, False, 0.30);
  FParamLock.Acquire;
  try
    { the control ended externally (controlled unit destroyed, game-layer
      release): the camera cycle restarts from the off state }
    if FGame.ControlledUnit = nil then
      FControlCam := 0;
    FControlledActive := (FGame.ControlledUnit <> nil);
    FSharedControlCam := FControlCam;
  finally
    FParamLock.Release;
  end;
  { ---- NEXT LEVEL: the completed arena rebuilds automatically ------------- }
  { UpdateVictory sets the flag once the banner runs out. The host draws
    a fresh arena seed, clears every pending blast / stamp / order and queues
    the arena preset rebuild exactly like the Reset button - SetWorld then
    starts the new battle as soon as the first heightmap of the fresh
    terrain arrives. }
  if FGame.NextLevelPending then
  begin
    FParamLock.Acquire;
    try
      FPendingSpawnUnit := 0;
      FPendingMoveOrder := False;
      FPendingMortar := False;
      FPendingRocket := False;
      FPendingDigRelease := False;
      FPendingClear := True;
      FPendingPreset := 1 + Ord(TPowder3DPreset.pdArena);
    finally
      FParamLock.Release;
    end;
    FArenaSeed := -1;
    FGame.SetWorld(FGridX, FGridY, FGridZ);
    FHeightValid := False;
    FMinimapImage := nil;
    FMinimapDirty := True;
    { the fresh arena starts framing the own base at ground level again }
    FocusCameraOnPlayerBase;
  end;
  // ---- 3. Command list (brush / presets + AI walls) ------------------------
  FParamLock.Acquire;
  try
    ArenaReset := (FPendingPreset = 1); // the arena preset id
  finally
    FParamLock.Release;
  end;
  if ArenaReset then
  begin
    // The Arena preset rebuilds the field. SetWorld MUST run BEFORE
    // BuildCommands: it resets the game layer (including FBaseH), and the
    // preset commands then report the real ground line back through
    // SetArenaGround. With the heli spawning at Y = FBaseH + 10 this
    // order guarantees the calm hover height is correct on every rebuild
    // (a stale FBaseH could spawn it inside terrain -> instant crash ->
    // respawn loop). A fresh battle then waits for the first heightmap of
    // the new terrain (two ticks).
    FGame.SetWorld(FGridX, FGridY, FGridZ);
    FHeightValid := False;
    FMinimapImage := nil;
    FMinimapDirty := True;
    { the rebuilt arena opens framing the own base at ground level }
    FocusCameraOnPlayerBase;
  end;
  BuildCommands;
  BuildGameCommands;
  if FCmdCount > 0 then
  begin
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FCmdBuf);
    glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, NativeInt(FCmdCount * CMD_FIELD_COUNT * 4), @FCmdData[0]);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
  end;

  // ---- 4. CPU blasts + unit voxel stamps -----------------------------------
  UploadGameBuffers;
  ClearCnt := Integer(FStampData[0]);
  WriteCnt := Integer(FStampData[1]);

  // ---- 5. Clear the claim buffer + the blast queue being written -----------
  ClaimNoneVal := CLAIM_NONE_VALUE;
  ZeroVal := 0;
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FClaimBuf);
  glClearBufferData(GL_SHADER_STORAGE_BUFFER, GL_R32UI, GL_RED_INTEGER, GL_UNSIGNED_INT, @ClaimNoneVal);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FBlastQueue[FBlastIndex xor 1]);
  glClearBufferData(GL_SHADER_STORAGE_BUFFER, GL_R32UI, GL_RED_INTEGER, GL_UNSIGNED_INT, @ZeroVal);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);

  // ---- 7. COMMANDS pass (0=Voxels, 1=Commands, 2=BrickOcc) ----------------
  if FCmdCount > 0 then
  begin
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, FVoxels[FGridIndex]);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 1, FCmdBuf);
    if FBrickBuf <> 0 then
      glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 2, FBrickBuf);
    glUseProgram(FCmdProgram);
    glUniform1ui(FLocCmd_Frame, FFrame);
    glUniform1i(FLocCmd_Count, FCmdCount);
    glUniform3i(FLocCmd_Grid, FGridX, FGridY, FGridZ);
    glDispatchCompute(FWorkX, FWorkY, FWorkZ);
    glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);
  end;
  // ---- 8. UNITS pass (one-shot stamp list) --------------------------------
  RunUnitsPass(ClearCnt, WriteCnt);
  // ---- 9. DETONATE pass (0=Voxels, 1=BlastR, 2=BlastW, 3=CpuBlasts, 4=BrickOcc)
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, FVoxels[FGridIndex]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 1, FBlastQueue[FBlastIndex]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 2, FBlastQueue[FBlastIndex xor 1]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 3, FCpuBlastBuf);
  if FBrickBuf <> 0 then
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 4, FBrickBuf);
  glUseProgram(FDetonateProgram);
  glUniform1ui(FLocDet_Frame, FFrame);
  glUniform3i(FLocDet_Grid, FGridX, FGridY, FGridZ);
  glDispatchCompute(FWorkX, FWorkY, FWorkZ);
  glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);
  // ---- 10. PLAN pass (0=Voxels, 1=Plans, 2=Claims, 3=BrickOcc) ------------
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, FVoxels[FGridIndex]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 1, FPlanBuf);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 2, FClaimBuf);
  if FBrickBuf <> 0 then
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 3, FBrickBuf);
  glUseProgram(FPlanProgram);
  glUniform1ui(FLocPlan_Frame, FFrame);
  glUniform3i(FLocPlan_Grid, FGridX, FGridY, FGridZ);
  glUniform1i(FLocPlan_Water, FWaterLevel);
  glDispatchCompute(FWorkX, FWorkY, FWorkZ);
  glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);
  // ---- 11. PHYSICS pass (0=VoxelsA, 1=VoxelsB, 2=Plans, 3=Claims, 4=BrickOcc)
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, FVoxels[FGridIndex]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 1, FVoxels[FGridIndex xor 1]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 2, FPlanBuf);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 3, FClaimBuf);
  if FBrickBuf <> 0 then
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 4, FBrickBuf);
  glUseProgram(FPhysProgram);
  glUniform1ui(FLocPhys_Frame, FFrame);
  glUniform3i(FLocPhys_Grid, FGridX, FGridY, FGridZ);
  glUniform1i(FLocPhys_Water, FWaterLevel);
  FParamLock.Acquire;
  try
    glUniform1f(FLocPhys_TimeOfDay, FSettings.TimeOfDay);
  finally
    FParamLock.Release;
  end;
  glUniform1i(FLocPhys_Weather, ResolveWeather);
  FlashCnt := FillFlashStaging;
  glUniform1i(FLocPhys_FlashCount, FlashCnt);
  if FlashCnt > 0 then
    glUniform4fv(FLocPhys_FlashPosRad, FlashCnt, @FFlashPosRad[0]);
  glDispatchCompute(FWorkX, FWorkY, FWorkZ);
  glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);
  FGridIndex := FGridIndex xor 1;
  FBlastIndex := FBlastIndex xor 1;
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, FVoxels[FGridIndex]);


  // ---- 12. HEIGHTMAP pass (R8UI topmost solid voxel + surface material
  //      + water bed Y) -----------------------------------------------------
  glUseProgram(FHeightProgram);
  glUniform3i(FLocHeight_Grid, FGridX, FGridY, FGridZ);
  glBindImageTexture(2, FHeightTex, 0, 0, 0, GL_WRITE_ONLY, GL_R8UI);
  glBindImageTexture(3, FSurfaceTex, 0, 0, 0, GL_WRITE_ONLY, GL_R8UI);
  glBindImageTexture(4, FBedTex, 0, 0, 0, GL_WRITE_ONLY, GL_R8UI);
  glDispatchCompute(FGridX div 8, FGridZ div 8, 1);
  glMemoryBarrier(GL_SHADER_IMAGE_ACCESS_BARRIER_BIT);

  // ---- 13. OCCUPANCY pass (coarse 8x8x8 blocks for the DDA skip) ------------
  glUseProgram(FOccProgram);
  glUniform3i(FLocOcc_Grid, FGridX, FGridY, FGridZ);
  glBindImageTexture(1, FOccTex, 0, 1, 0, GL_WRITE_ONLY, GL_R8UI);
  glDispatchCompute((FGridX div 8 + 3) div 4, (FGridY div 8 + 3) div 4, (FGridZ div 8 + 3) div 4);
  glMemoryBarrier(GL_SHADER_IMAGE_ACCESS_BARRIER_BIT);

  // ---- 14. Queue the heightmap + surface readbacks into PBOs (async) ---------
  if FHeightPBOs[FHeightPBOIndex] <> 0 then
  begin
    glBindTexture(GL_TEXTURE_2D, FHeightTex);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FHeightPBOs[FHeightPBOIndex]);
    glGetTexImage(GL_TEXTURE_2D, 0, GL_RED_INTEGER, GL_UNSIGNED_BYTE, nil);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    glBindTexture(GL_TEXTURE_2D, 0);
    FHeightPBOIndex := (FHeightPBOIndex + 1) mod 3;
    if FHeightFilled < 2 then
      Inc(FHeightFilled);
  end;
  // surface material id of the same topmost voxel (minimap colours)
  if FSurfPBOs[FSurfPBOIndex] <> 0 then
  begin
    glBindTexture(GL_TEXTURE_2D, FSurfaceTex);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FSurfPBOs[FSurfPBOIndex]);
    glGetTexImage(GL_TEXTURE_2D, 0, GL_RED_INTEGER, GL_UNSIGNED_BYTE, nil);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    glBindTexture(GL_TEXTURE_2D, 0);
    FSurfPBOIndex := (FSurfPBOIndex + 1) mod 3;
    if FSurfFilled < 2 then
      Inc(FSurfFilled);
  end;
  // water bed Y of the column (A* water-depth rules)
  if FBedPBOs[FBedPBOIndex] <> 0 then
  begin
    glBindTexture(GL_TEXTURE_2D, FBedTex);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FBedPBOs[FBedPBOIndex]);
    glGetTexImage(GL_TEXTURE_2D, 0, GL_RED_INTEGER, GL_UNSIGNED_BYTE, nil);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    glBindTexture(GL_TEXTURE_2D, 0);
    FBedPBOIndex := (FBedPBOIndex + 1) mod 3;
    if FBedFilled < 2 then
      Inc(FBedFilled);
  end;



  // ---- 15. Fog of war grid (coarse visibility from the friendly units) ----
  UpdateFogGrid;
  FFxDirty := True;
  FTreesDirty := True;
  Inc(FFrame);
  glUseProgram(0);
end;

procedure TSkiaCatlingCommando3D.RenderFrame(const ATime: Double; ViewW, ViewH, SimW, SimH: Integer);
type
  TFnFenceSync = function(Condition, Flags: Cardinal): Pointer; stdcall;
  TFnClientWaitSync = function(Sync: Pointer; Flags: Cardinal; Timeout: UInt64): Cardinal; stdcall;
  TFnDeleteSync = procedure(Sync: Pointer); stdcall;
const
  SYNC_GPU_COMMANDS_COMPLETE = $9117;
  ALREADY_SIGNALED = $911A;
  CONDITION_SATISFIED = $911C;
{$J+}
  SyncLoaded: Boolean = False;
  FnFenceSync: TFnFenceSync = nil;
  FnClientWaitSync: TFnClientWaitSync = nil;
  FnDeleteSync: TFnDeleteSync = nil;
  ImgFences: array[0..2] of Pointer = (nil, nil, nil);
{$J-}
var
  Mapped: Pointer;
  WritePBO: Cardinal;
  ReadSlot: Integer;
  CanReadImg: Boolean;
  WaitRes: Cardinal;
  Eye, Fwd, Right, UpV: TVec3;
  TanY, MX, MY: Single;
  PickX, PickY, PickActive, CursorVis: Integer;
  CX, CY, CZ: Integer;
  CurWX, CurWY, CurWZ, CurR: Single;
  Bar: TPowderToolbar;
  BR, GL: Integer;
  MatC: TMaterialType;
  InfoRect: TRectF;
  SideLocal: Boolean;
  CmdKinds: Integer;
  CmdL: TCmdBarLayout;
  MM: TRectF;
  NightV: Single;
  FogOn: Integer;
  WeatherV: Integer;
  SettingsLocal: TCommandSettings;
  CameraDelta: Single;
begin
  if wglGetCurrentContext <> FGLContext then
    wglMakeCurrent(FDummyDC, FGLContext);
  if not SyncLoaded then
  begin
    SyncLoaded := True;
    @FnFenceSync := wglGetProcAddress('glFenceSync');
    @FnClientWaitSync := wglGetProcAddress('glClientWaitSync');
    @FnDeleteSync := wglGetProcAddress('glDeleteSync');
  end;
  EnsureOutputTexture(SimW, SimH);
  if FOccTex = 0 then
    Exit;
  if FPBOFilled >= 2 then
  begin
    ReadSlot := (FPBOIndex + 1) mod 3;
    CanReadImg := True;
    if (ImgFences[ReadSlot] <> nil) and Assigned(FnClientWaitSync) then
    begin
      WaitRes := FnClientWaitSync(ImgFences[ReadSlot], 0, 0);
      CanReadImg := (WaitRes = ALREADY_SIGNALED) or (WaitRes = CONDITION_SATISFIED);
      if CanReadImg and Assigned(FnDeleteSync) then
      begin
        FnDeleteSync(ImgFences[ReadSlot]);
        ImgFences[ReadSlot] := nil;
      end;
    end;
    if CanReadImg then
    begin
      glBindBuffer(GL_PIXEL_PACK_BUFFER, FPBOs[ReadSlot]);
      Mapped := glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, FPBOSize, GL_MAP_READ_BIT);
      if Mapped <> nil then
      begin
        System.Move(Mapped^, Pointer(FPixelBuffer)^, FPBOSize);
        glUnmapBuffer(GL_PIXEL_PACK_BUFFER);
      end;
      glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    end;
  end;
  if FPickFilled >= 2 then
  begin
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FPickPBOs[(FPickIndex + 1) mod 3]);
    Mapped := glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, PICK_DATA_BYTES, GL_MAP_READ_BIT);
    if Mapped <> nil then
    begin
      System.Move(Mapped^, FPickData[0], PICK_DATA_BYTES);
      glUnmapBuffer(GL_PIXEL_PACK_BUFFER);
    end;
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    UpdatePickFromData;
  end;
  FParamLock.Acquire;
  try
    FYaw := FYaw + (FYawTgt - FYaw) * 0.22;
    FPitch := FPitch + (FPitchTgt - FPitch) * 0.22;
    FDist := FDist + (FDistTgt - FDist) * 0.22;
    FLookX := FLookX + (FTargetX - FLookX) * 0.22;
    FLookY := FLookY + (FTargetY - FLookY) * 0.22;
    FLookZ := FLookZ + (FTargetZ - FLookZ) * 0.22;
    CameraDelta := Abs(FYawTgt - FYaw) + Abs(FPitchTgt - FPitch) + Abs(FDistTgt - FDist) + Abs(FTargetX - FLookX) + Abs(FTargetY - FLookY) + Abs(FTargetZ - FLookZ);
    if (ATime - FCameraLastMove) < 0.25 then
      CameraDelta := CameraDelta + 1.0;
    FCameraMoving := CameraDelta > 0.0035;
  finally
    FParamLock.Release;
  end;
  if (FControlCam = 2) or (not ComputeChaseCamera(Eye, Fwd, Right, UpV)) then
  begin
    if (FControlCam = 2) or (FMode = sbmHeli) then
      ComputeHeliCamera(Eye, Fwd, Right, UpV)
    else
      ComputeCamera(Eye, Fwd, Right, UpV);
  end;
  FCamEye := Eye;
  FCamFwd := Fwd;
  FCamRight := Right;
  FCamUp := UpV;
  TanY := Tan(CAMERA_FOV_Y * 0.5);
  FCamTanY := TanY;
  FCamTanX := TanY * SimW / Max(SimH, 1);
  FGame.SetAudioListener((Eye.X - FBoxMinX) / VOXEL_WORLD, (Eye.Y - FBoxMinY) / VOXEL_WORLD, (Eye.Z - FBoxMinZ) / VOXEL_WORLD, Right.X, Right.Z);
  Bar := ComputeToolbar(ViewW, ViewH);
  FParamLock.Acquire;
  try
    MX := FMousePos.X;
    MY := FMousePos.Y;
    BR := FBrushRadius;
    GL := FGroundLevel;
    MatC := FSelectedMaterial;
    SideLocal := FSidebarRight;
    CmdKinds := FSharedSelKinds;
  finally
    FParamLock.Release;
  end;
  InfoRect := ComputeInfoRect(ViewW, ViewH, SideLocal);
  if (FMode = sbmHeli) or (FControlCam = 2) then
    MM := RectF(0, 0, 0, 0)
  else
    MM := MinimapRect(ViewW, ViewH);
  FParamLock.Acquire;
  try
    CmdL := ComputeCmdBar(ViewW, ViewH, CmdKinds);
    FFrameCmdBar := CmdL;
  finally
    FParamLock.Release;
  end;
  FOverUI := (MX < 0) or (MY < 0) or (MX > ViewW) or (MY > ViewH) or Bar.BarRect.Contains(PointF(MX, MY)) or (FShowInfoPanel and InfoRect.Contains(PointF(MX, MY))) or ((MM.Width > 0) and MM.Contains(PointF(MX, MY))) or ((CmdL.Count > 0) and CmdL.BarRect.Contains(PointF(MX, MY)));
  PickX := ClampI(Trunc(MX * SimW / Max(ViewW, 1)), 0, SimW - 1);
  PickY := ClampI(Trunc(MY * SimH / Max(ViewH, 1)), 0, SimH - 1);
  if not FOverUI then
    PickActive := 1
  else
    PickActive := 0;
  CursorVis := 0;
  CurWX := 0;
  CurWY := 0;
  CurWZ := 0;
  CurR := (BR + 0.35) * VOXEL_WORLD;
  if (PickActive = 1) and (FMode <> sbmHeli) and (FMode <> sbmMortar) and (FMode <> sbmDig) and (FControlCam <> 2) and (not FSelectTool) and ComputePaintCenter(MatC, GL, CX, CY, CZ) then
  begin
    CursorVis := 1;
    CurWX := FBoxMinX + (CX + 0.5) * VOXEL_WORLD;
    CurWY := FBoxMinY + (CY + 0.5) * VOXEL_WORLD;
    CurWZ := FBoxMinZ + (CZ + 0.5) * VOXEL_WORLD;
  end;
  glUseProgram(FRenderProgram);
  glBindImageTexture(0, FOutputTex, 0, 0, 0, GL_WRITE_ONLY, GL_RGBA8);
  glBindImageTexture(1, FOccTex, 0, 1, 0, GL_READ_ONLY, GL_R8UI);
  if FBrickBuf <> 0 then
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, BRICK_OCC_BINDING, FBrickBuf);
  glUniform2f(FLocR_Res, SimW, SimH);
  glUniform3f(FLocR_CamPos, Eye.X, Eye.Y, Eye.Z);
  glUniform3f(FLocR_CamFwd, Fwd.X, Fwd.Y, Fwd.Z);
  glUniform3f(FLocR_CamRight, Right.X, Right.Y, Right.Z);
  glUniform3f(FLocR_CamUp, UpV.X, UpV.Y, UpV.Z);
  glUniform2f(FLocR_TanFov, FCamTanX, TanY);
  glUniform1f(FLocR_Time, ATime);
  glUniform1i(FLocR_GroundY, GL);
  glUniform2f(FLocR_MousePix, PickX, PickY);
  glUniform1i(FLocR_PickActive, PickActive);
  glUniform3f(FLocR_CursorPos, CurWX, CurWY, CurWZ);
  glUniform1f(FLocR_CursorRadius, CurR);
  glUniform1i(FLocR_CursorVisible, CursorVis);
  glUniform3i(FLocR_Grid, FGridX, FGridY, FGridZ);
  UpdateMaxActiveY;
  UploadSdfUnits(Eye, Fwd, ClampF(FTickAccum / TICK_INTERVAL, 0.0, 1.0));
  UploadFxBuffers;
  UploadFlashes;
  UploadTrees;
  UploadProjTrails;
  UploadModels(Eye, Fwd, ClampF(FTickAccum / TICK_INTERVAL, 0.0, 1.0));
  glUniform1i(FLocR_MaxActiveY, FMaxActiveY);
  glUniform1f(FLocR_TMax, FTMax);
  glUniform1i(FLocR_UnitCount, FSdfUnitCount);
  if FMapBiome = 2 then
    NightV := 1.0
  else
    NightV := 0.0;
  FParamLock.Acquire;
  try
    SettingsLocal := FSettings;
  finally
    FParamLock.Release;
  end;
  if FGame.OnlyBuild or (not SettingsLocal.EnableFogOfWar) then
    FogOn := 0
  else
    FogOn := 1;
  glUniform1f(FLocR_Night, NightV);
  glUniform1i(FLocR_Biome, FMapBiome);
  glUniform1i(FLocR_FogActive, FogOn);
  glUniform1f(FLocR_TimeOfDay, SettingsLocal.TimeOfDay);
  if SettingsLocal.ShowClouds then
  begin
    glUniform1i(FLocR_ShowClouds, 1);
    if FCloudFade < 1.0 then
      FCloudFade := Min(1.0, FCloudFade + 0.06);
  end
  else
  begin
    glUniform1i(FLocR_ShowClouds, 0);
    if FCloudFade > 0.0 then
      FCloudFade := Max(0.0, FCloudFade - 0.06);
  end;
  glUniform1f(FLocR_CloudFade, FCloudFade);
  glUniform1i(FLocR_RenderStyle, EnsureRange(SettingsLocal.RenderStyle, 0, 2));
  WeatherV := ResolveWeather;
  glUniform1i(FLocR_Weather, WeatherV);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, FVoxels[FGridIndex]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 1, FPickBuf);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 2, FSdfUnitBuf);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 3, FFxBuf);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 4, FFogBuf);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 5, FTreeBuf);
  if FBrickBuf <> 0 then
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 6, FBrickBuf);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 7, FProjTrailBuf);
  glDispatchCompute((SimW + 15) div 16, (SimH + 15) div 16, 1);
  glMemoryBarrier(GL_SHADER_IMAGE_ACCESS_BARRIER_BIT or GL_SHADER_STORAGE_BARRIER_BIT or GL_TEXTURE_FETCH_BARRIER_BIT);
  UploadShadows(Eye, Fwd);
  if FShadowCount > 0 then
    RunShadowPass(Eye, Fwd, Right, UpV, SimW, SimH, SettingsLocal.TimeOfDay);
  if FModelSplatTotal > 0 then
    RunModelSplatPass(Eye, Fwd, Right, UpV, SimW, SimH, FogOn, ATime);
  glBindBuffer(GL_COPY_READ_BUFFER, FPickBuf);
  glBindBuffer(GL_COPY_WRITE_BUFFER, FPickPBOs[FPickIndex]);
  glCopyBufferSubData(GL_COPY_READ_BUFFER, GL_COPY_WRITE_BUFFER, 0, 0, PICK_DATA_BYTES);
  glBindBuffer(GL_COPY_READ_BUFFER, 0);
  glBindBuffer(GL_COPY_WRITE_BUFFER, 0);
  FPickIndex := (FPickIndex + 1) mod 3;
  if FPickFilled < 2 then
    Inc(FPickFilled);
  if (ImgFences[FPBOIndex] <> nil) and Assigned(FnDeleteSync) then
  begin
    FnDeleteSync(ImgFences[FPBOIndex]);
    ImgFences[FPBOIndex] := nil;
  end;
  WritePBO := FPBOs[FPBOIndex];
  glBindBuffer(GL_PIXEL_PACK_BUFFER, WritePBO);
  glBindTexture(GL_TEXTURE_2D, FOutputTex);
  glGetTexImage(GL_TEXTURE_2D, 0, GL_BGRA, GL_UNSIGNED_BYTE, nil);
  glBindTexture(GL_TEXTURE_2D, 0);
  glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
  if Assigned(FnFenceSync) then
    ImgFences[FPBOIndex] := FnFenceSync(SYNC_GPU_COMMANDS_COMPLETE, 0);
  FPBOIndex := (FPBOIndex + 1) mod 3;
  if FPBOFilled < 2 then
    Inc(FPBOFilled);
  glUseProgram(0);
end;


{ =============================================================================
  TOOLBAR LAYOUT + HIT-TESTING
  ComputeToolbar is a pure function of (W, H) so the main thread (mouse
  hit-testing) and the worker thread (drawing) always agree on the layout.
============================================================================= }

{ The mortar button carries the SAME base colour as the currently selected
  charge material (Blast = warm orange, Sand = ochre, Water = blue, Oil =
  brown, Lava = red, Nitro = green), brightened by ~18% and shifted
  slightly warmer - the group reads as "these belong together" at one
  glance, and the lighter mortar cap signals "launcher". }
{ =============================================================================
  BOTTOM-CENTRE UNIT COMMAND BAR
  Context-sensitive command buttons of the current selection, centred
  inside the free play field (the viewport minus the sidebar strip) with a
  10 px bottom margin. The layout is a pure function of (W, H, selected
  kinds) so the worker-side drawing and the main-thread hit-testing always
  agree on the exact rects; the worker publishes the selected-kind bitmask
  as FSharedSelKinds for the main thread.
============================================================================= }

{ Pure layout of the command bar. The button set follows the kinds of the
  current selection: Move / Stop / Control / Clear always, Dig / Tunnel /
  Trap / Acid for catlings, Mortar / Hold for tanks, Attack / Hover for
  helis (the union shows for mixed selections). The bar centres
  horizontally inside the free play field, clamped with at least 8 px of
  clearance from the sidebar edge; a selection of many kinds shrinks the
  button width rather than overflowing. }

function TSkiaCatlingCommando3D.ComputeCmdBar(W, H: Single; SelKinds: Integer): TCmdBarLayout;
const
  BTN_W = 50.0;        // preferred button width
  BTN_H = 22.0;        // button height
  GAP = 4.0;           // horizontal gap between buttons
  PAD = 6.0;           // inner padding of the bar background
  BOTTOM_MARGIN = 10.0; // gap between the bar and the bottom edge
  EDGE_CLEAR = 8.0;    // minimum clearance from the sidebar edge
var
  IDs: array[0..CMD_BAR_BTN_MAX - 1] of Integer;
  Slots: array[0..2] of TPropBarAction;
  N, I: Integer;
  Play: TRectF;
  AvailW, BarW, BarH, BW, X, Y: Single;
begin
  Result.Count := 0;
  Result.BarRect := RectF(0, 0, 0, 0);
  Result.LabelTxt := '';
  { The prop bar outranks the unit command bar: while a Build-tab entry is
    picked the placement slots [Rotate / Place / Abort] show, with an alive
    prop selection the [Rotate / Repair / Destroy] slots. Both states and
    the selection mirrors are shared fields - the caller holds FParamLock. }
  if (FPage = 2) and (FSelectedPropPath <> '') then
  begin
    Slots[0] := paRotate;
    Slots[1] := paPlace;
    Slots[2] := paAbort;
    N := 3;
    for I := 0 to N - 1 do
      IDs[I] := BTN_PROPBAR_FIRST + Ord(Slots[I]);
    Result.LabelTxt := FSelectedPropLabel;
  end
  else if FSharedPropSelCount > 0 then
  begin
    Slots[0] := paRotate;
    Slots[1] := paRepair;
    Slots[2] := paDestroy;
    N := 3;
    for I := 0 to N - 1 do
      IDs[I] := BTN_PROPBAR_FIRST + Ord(Slots[I]);
    Result.LabelTxt := FSharedPropSelLabel;
  end
  else if SelKinds = 0 then
    Exit   // no selection of any kind - the bar hides completely
  else
  begin
    { button set of the unit selection (union when mixed) }
    N := 0;
    IDs[N] := BTN_CMD_MOVE;
    Inc(N);
    IDs[N] := BTN_CMD_STOP;
    Inc(N);
    IDs[N] := BTN_CMD_CONTROL;
    Inc(N);
    IDs[N] := BTN_CMD_CLEAR;
    Inc(N);
    if (SelKinds and 1) <> 0 then
    begin
      IDs[N] := BTN_CMD_DIG;
      Inc(N);
      IDs[N] := BTN_CMD_TUNNEL;
      Inc(N);
      IDs[N] := BTN_CMD_TRAP;
      Inc(N);
      IDs[N] := BTN_CMD_ACID;
      Inc(N);
    end;
    if (SelKinds and 2) <> 0 then
    begin
      IDs[N] := BTN_CMD_MORTAR;
      Inc(N);
      IDs[N] := BTN_CMD_HOLD;
      Inc(N);
    end;
    if (SelKinds and 4) <> 0 then
    begin
      IDs[N] := BTN_CMD_ATTACK;
      Inc(N);
      IDs[N] := BTN_CMD_HOVER;
      Inc(N);
    end;
  end;
  { geometry: centred inside the free play field with the edge clearance;
    the button width shrinks (never below 30 px) when the row would not fit }
  Play := PlayRect(W, H);
  AvailW := Play.Width - 2 * EDGE_CLEAR;
  BarH := BTN_H + 2 * PAD;
  BW := BTN_W;
  BarW := N * BW + (N - 1) * GAP + 2 * PAD;
  if BarW > AvailW then
  begin
    BW := Max(30.0, (AvailW - 2 * PAD - (N - 1) * GAP) / N);
    BarW := N * BW + (N - 1) * GAP + 2 * PAD;
    if BarW > AvailW then
      BarW := AvailW;
  end;
  X := Play.Left + (Play.Width - BarW) * 0.5;
  if X < Play.Left + EDGE_CLEAR then
    X := Play.Left + EDGE_CLEAR;
  if X + BarW > Play.Right - EDGE_CLEAR then
    X := Play.Right - EDGE_CLEAR - BarW;
  if X < 0 then
    X := 0;
  Y := H - BOTTOM_MARGIN - BarH;
  Result.BarRect := RectF(X, Y, X + BarW, Y + BarH);
  for I := 0 to N - 1 do
  begin
    Result.Buttons[I].ID := IDs[I];
    Result.Buttons[I].Dim := False;
    case IDs[I] of
      BTN_CMD_MOVE:
        Result.Buttons[I].Caption := 'Move';
      BTN_CMD_STOP:
        Result.Buttons[I].Caption := 'Stop';
      BTN_CMD_CONTROL:
        Result.Buttons[I].Caption := 'Control';
      BTN_CMD_CLEAR:
        Result.Buttons[I].Caption := 'Clear';
      BTN_CMD_DIG:
        Result.Buttons[I].Caption := 'Dig';
      BTN_CMD_TUNNEL:
        Result.Buttons[I].Caption := 'Tunnel';
      BTN_CMD_TRAP:
        Result.Buttons[I].Caption := 'Trap';
      BTN_CMD_ACID:
        Result.Buttons[I].Caption := 'Acid';
      BTN_CMD_MORTAR:
        Result.Buttons[I].Caption := 'Mortar';
      BTN_CMD_HOLD:
        Result.Buttons[I].Caption := 'Hold';
      BTN_CMD_ATTACK:
        Result.Buttons[I].Caption := 'Attack';
      BTN_PROPBAR_ROTATE:
        Result.Buttons[I].Caption := 'Rotate';
      BTN_PROPBAR_PLACE:
        Result.Buttons[I].Caption := 'Place';
      BTN_PROPBAR_ABORT:
        Result.Buttons[I].Caption := 'Abort';
      BTN_PROPBAR_REPAIR:
        begin
          Result.Buttons[I].Caption := 'Repair';
          { nothing selected is damaged - the action stays visible but
            greyed until a blast or shell dents one of the props }
          Result.Buttons[I].Dim := not FSharedPropSelRepair;
        end;
      BTN_PROPBAR_DESTROY:
        Result.Buttons[I].Caption := 'Destroy';
    else
      Result.Buttons[I].Caption := 'Hover';
    end;
    Result.Buttons[I].Rect := RectF(X + PAD + I * (BW + GAP), Y + PAD, X + PAD + I * (BW + GAP) + BW, Y + PAD + BTN_H);
  end;
  Result.Count := N;
end;
{ Button id of the command bar at (X, Y): -1 when the point lies on the
  bar background or outside the bar entirely. }

function TSkiaCatlingCommando3D.HitTestCmdBar(const Layout: TCmdBarLayout; X, Y: Single): Integer;
var
  I: Integer;
begin
  Result := -1;
  if Layout.Count = 0 then
    Exit;
  if not Layout.BarRect.Contains(PointF(X, Y)) then
    Exit;
  for I := 0 to Layout.Count - 1 do
    if Layout.Buttons[I].Rect.Contains(PointF(X, Y)) then
      Exit(Layout.Buttons[I].ID);
end;
{ Executes one command-bar button id against the game layer (worker side,
  called from the pending drain of ApplyPendingGameActions). Immediate
  buttons act at once; pick-mode buttons resolve the target cell from the
  worker's current 3D pick (voxel hit or ground column) - the tunnel order
  pairs the press-captured start point with the release pick. }

procedure TSkiaCatlingCommando3D.ExecuteCmdBar(ID: Integer);
var
  OX, OZ, OY: Integer;
  U: TSbxUnit;
  TValid: Boolean;
  TSX, TSY, TSZ: Integer;
  PropPlacing: Boolean;
begin
  if ID = 0 then
    Exit;
  case ID of
    BTN_CMD_STOP:
      FGame.OrderSelectedStop;
    BTN_CMD_CONTROL:
      { same takeover / release toggle as the F key - the drain later in
        this tick applies it to the first selected own unit }
      FPendingControlToggle := True;
    BTN_CMD_CLEAR:
      FGame.ClearSelection;
    BTN_CMD_HOLD:
      FGame.OrderSelectedHold;
    BTN_CMD_HOVER:
      FGame.OrderSelectedHover;
    BTN_PROPBAR_ROTATE:
      begin
        { placement mode steps the shared preview yaw; a prop selection
          turns every selected instance }
        FParamLock.Acquire;
        try
          PropPlacing := (FPage = 2) and (FSelectedPropPath <> '');
          if PropPlacing then
          begin
            FPropPlaceYaw := FPropPlaceYaw + 15.0;
            if FPropPlaceYaw >= 360.0 then
              FPropPlaceYaw := FPropPlaceYaw - 360.0;
          end;
        finally
          FParamLock.Release;
        end;
        if not PropPlacing then
          RotateSelectedProps(15.0);
      end;
    BTN_PROPBAR_PLACE:
      PlacePropAtAnchor;
    BTN_PROPBAR_ABORT:
      begin
        { the picked entry drops - the field clicks return to the regular
          tools, the browser keeps its highlight-free state }
        FParamLock.Acquire;
        try
          FSelectedPropPath := '';
          FSelectedPropLabel := '';
          FSelectedPropPts := nil;
        finally
          FParamLock.Release;
        end;
      end;
    BTN_PROPBAR_REPAIR:
      { a no-op while nothing selected is damaged (the button renders
        dimmed through the published mirror) }
      RepairSelectedProps;
    BTN_PROPBAR_DESTROY:
      DestroySelectedProps;
  else
    begin
      { pick-mode order: resolve the target cell from the current 3D pick }
      OX := -1;
      OZ := -1;
      OY := 0;
      if FPickMode = 1 then
      begin
        OX := FPickX;
        OZ := FPickZ;
        OY := FPickY;
      end
      else if FPickMode = 2 then
      begin
        OX := FPickGX;
        OZ := FPickGZ;
        OY := FGame.TerrainY(FPickGX, FPickGZ);
      end;
      if OX < 0 then
        Exit;   // no valid pick under the release - the order is dropped
      case ID of
        BTN_CMD_MOVE:
          FGame.OrderSelected(OX, OZ);
        BTN_CMD_DIG:
          FGame.OrderSelectedDigPlain(OX, OY, OZ);
        BTN_CMD_TRAP:
          FGame.OrderSelectedDigHole(OX, OY, OZ);
        BTN_CMD_ACID:
          { acid volley: the exact picked target point (the voxel centre
            of the voxel hit, or the ground column plus its surface
            height) reaches the game layer unrounded }
          if FPickMode = 1 then
            FGame.OrderSelectedAcid(FPickX + 0.5, FPickY + 0.5, FPickZ + 0.5)
          else
            FGame.OrderSelectedAcid(FPickGX + 0.5, FGame.TerrainY(FPickGX, FPickGZ) + 0.5, FPickGZ + 0.5);
        BTN_CMD_MORTAR:
          FGame.FireMortar(OX + 0.5, OY, OZ + 0.5);
        BTN_CMD_ATTACK:
          begin
            { an enemy unit under the pick becomes an explicit unit order,
              anything else an attack-move onto the picked ground }
            if FPickMode = 1 then
            begin
              U := FGame.UnitAt(FPickX, FPickY, FPickZ);
              if (U <> nil) and U.IsEnemy then
              begin
                FGame.OrderSelectedAttackUnit(U);
                Exit;
              end;
            end;
            FGame.OrderSelectedAttackPoint(OX, OZ);
          end;
        BTN_CMD_TUNNEL:
          begin
            { the start point was captured at the press (the published
              shared pick of that frame), the end point is the release pick }
            TValid := False;
            FParamLock.Acquire;
            try
              if FCmdTunStartMode = 1 then
              begin
                TSX := FCmdTunStartPX;
                TSY := FCmdTunStartPY;
                TSZ := FCmdTunStartPZ;
                TValid := True;
              end
              else if FCmdTunStartMode = 2 then
              begin
                TSX := FCmdTunStartGX;
                TSZ := FCmdTunStartGZ;
                TSY := FGame.TerrainY(TSX, TSZ);
                TValid := True;
              end;
            finally
              FParamLock.Release;
            end;
            if TValid then
              FGame.OrderSelectedDigTunnel(TSX, TSY, TSZ, OX, OY, OZ);
          end;
      end;
    end;
  end;
end;

function TSkiaCatlingCommando3D.ChargeBaseColor: TAlphaColor;
var
  MatId, ChargeIdx: Integer;
  R, G, B: Integer;
begin
  // material id of the selected charge (CHARGE_MATS: 0 = Blast). The
  // charge index is main-thread state - take it under the param lock.
  FParamLock.Acquire;
  try
    ChargeIdx := FMortarCharge;
  finally
    FParamLock.Release;
  end;
  MatId := CHARGE_MATS[ChargeIdx];
  case MatId of
    Ord(TMaterialType.mtSand):
      begin
        R := $ED;
        G := $D5;
        B := $83;
      end;
    Ord(TMaterialType.mtWater):
      begin
        R := $40;
        G := $80;
        B := $FF;
      end;
    Ord(TMaterialType.mtOil):
      begin
        R := $7A;
        G := $5C;
        B := $2E;
      end;
    Ord(TMaterialType.mtLava):
      begin
        R := $FF;
        G := $33;
        B := $00;
      end;
    Ord(TMaterialType.mtNitro):
      begin
        R := $00;
        G := $FF;
        B := $66;
      end;
  else
    begin
      R := $FF;
      G := $96;
      B := $40;
    end; // Blast: warm gunpowder orange
  end;
  { +15..20% brightness, nudged warmer: R+8, G+5, B stays - a hue-shifted
    lighter twin of the charge swatch (never clipping past 255) }
  R := Min(255, (R * 118) div 100 + 8);
  G := Min(255, (G * 118) div 100 + 5);
  B := (B * 112) div 100;
  Result := TAlphaColor($FF000000 or (R shl 16) or (G shl 8) or B);
end;

function TSkiaCatlingCommando3D.ComputeToolbar(W, H: Single): TPowderToolbar;
const
  Margin = 8.0;
  GAP = 3.0;
  DOCK_H = 26.0;
  INNER_PAD = 6.0;
  BRUSH_BTN_W = 26.0;
  TAB_H = 22.0;
var
  Side: Boolean;
  ContentX, ContentW, Y, RowH, AvailH, Third, Half: Single;
  GroupTop, GroupBottom: Single;
  I, Col, Row: Integer;

  procedure AddButton(AKind: TPowderButtonKind; AID: Integer; const R: TRectF);
  begin
    if Result.Count > High(Result.Buttons) then
      Exit;
    Result.Buttons[Result.Count].Kind := AKind;
    Result.Buttons[Result.Count].ID := AID;
    Result.Buttons[Result.Count].Rect := R;
    Result.Count := Result.Count + 1;
  end;

begin
  Result.Count := 0;
  Result.ShowLabels := True;
  Result.BarRect := RectF(0, 0, 0, 0);
  Result.GroupRect := RectF(0, 0, 0, 0);
  Result.TabPlay := RectF(0, 0, 0, 0);
  Result.TabBuild := RectF(0, 0, 0, 0);
  Result.TabSettings := RectF(0, 0, 0, 0);

  Result.Page := 0;
  if (W < 320) or (H < 200) then
    Exit;

  FParamLock.Acquire;
  try
    Side := FSidebarRight;
    Result.Page := FPage;
  finally
    FParamLock.Release;
  end;

  if Side then
    Result.BarRect := RectF(W - SIDEBAR_WIDTH - Margin, Margin, W - Margin, H - Margin)
  else
    Result.BarRect := RectF(Margin, Margin, Margin + SIDEBAR_WIDTH, H - Margin);

  ContentX := Result.BarRect.Left + INNER_PAD;
  ContentW := Result.BarRect.Width - 2 * INNER_PAD;
  Y := Result.BarRect.Top + INNER_PAD;

  // ---- PageControl tab strip: "Play" | "Settings" --------------------------
  // Two tabs share the strip (BTN_PAGE_PLAY / BTN_PAGE_SETTINGS); further
  // tabs ("Build", "Sandbox") can extend the row later - the content of
  // every page starts below TabH.
  Third := (ContentW - 4) / 3;
  Result.TabPlay := RectF(ContentX, Y, ContentX + Third, Y + TAB_H);
  Result.TabBuild := RectF(ContentX + Third + 2, Y, ContentX + 2 * Third + 2, Y + TAB_H);
  Result.TabSettings := RectF(ContentX + 2 * Third + 4, Y, ContentX + ContentW, Y + TAB_H);
  AddButton(TPowderButtonKind.bkPage, BTN_PAGE_PLAY, Result.TabPlay);
  AddButton(TPowderButtonKind.bkPage, BTN_PAGE_BUILD, Result.TabBuild);
  AddButton(TPowderButtonKind.bkPage, BTN_PAGE_SETTINGS, Result.TabSettings);
  Y := Y + TAB_H + 4;

  if Result.Page = 2 then
  begin
    { two compact full-width action rows (map + prop JSON export / import)
      sit above the prop browser; the browser keeps the remaining rows }
    RowH := Max(16.0, (Result.BarRect.Bottom - INNER_PAD - Y) / BUILD_VISIBLE_ROWS - 1.0);
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_SAVE, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + 1.0;
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_LOAD, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + 1.0;
    for I := 0 to BUILD_VISIBLE_ROWS - 3 do
    begin
      if Y + RowH > Result.BarRect.Bottom - INNER_PAD then
        Break;
      AddButton(TPowderButtonKind.bkSetting, BTN_PROP_FIRST + I, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
      Y := Y + RowH + 1.0;
    end;
    Exit;
  end;

  if Result.Page = 1 then
  begin
    { ---- SETTINGS page --------------------------------------------------
      Live settings bound to TCommandSettings: the three inversion toggles,
      the camera speed row, the clouds / fog of war toggles, the
      units-per-side cap stepper row, the time of day row with its four
      preset buttons, the three render style selector buttons (Voxel /
      Brick / Clay), the four weather mode selector buttons (Auto / Clear /
      Rain / Snow), the FPS selector, the info banner toggle and the
      fullscreen toggle. }
    RowH := 24.0;
    // inversion toggles
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_INVX, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_INVY, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_INVWHEEL, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP + 4;
    // camera speed row: [-] value [+]
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_CAMSPEED_MINUS, RectF(ContentX, Y, ContentX + BRUSH_BTN_W, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_CAMSPEED_PLUS, RectF(ContentX + ContentW - BRUSH_BTN_W, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
    // cloud / fog of war toggles
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_CLOUDS, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_FOW, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP + 4;
    { units-per-side cap row: [-] value [+] stepping the preset ladder
      (100..1000); both armies share this symmetric limit }
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_MAXUNITS_MINUS, RectF(ContentX, Y, ContentX + BRUSH_BTN_W, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_MAXUNITS_PLUS, RectF(ContentX + ContentW - BRUSH_BTN_W, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
    // time of day row: [-] value [+], then the four preset buttons
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_TOD_MINUS, RectF(ContentX, Y, ContentX + BRUSH_BTN_W, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_TOD_PLUS, RectF(ContentX + ContentW - BRUSH_BTN_W, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
    Half := (ContentW - 2) / 2;
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_TOD_MORNING, RectF(ContentX, Y, ContentX + Half, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_TOD_DAY, RectF(ContentX + Half + 2, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + 2;
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_TOD_EVENING, RectF(ContentX, Y, ContentX + Half, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_TOD_NIGHT, RectF(ContentX + Half + 2, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP + 4;
    // visual style row: Voxel | Brick | Clay (three selector buttons)
    Third := (ContentW - 4) / 3;
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_STYLE_VOXEL, RectF(ContentX, Y, ContentX + Third, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_STYLE_BRICK, RectF(ContentX + Third + 2, Y, ContentX + 2 * Third + 2, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_STYLE_CLAY, RectF(ContentX + 2 * Third + 4, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
    // weather row: Auto | Clear | Rain | Snow (four selector buttons)
    Half := (ContentW - 6) / 4;
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_WEATHER_AUTO, RectF(ContentX, Y, ContentX + Half, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_WEATHER_CLEAR, RectF(ContentX + Half + 2, Y, ContentX + 2 * Half + 2, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_WEATHER_RAIN, RectF(ContentX + 2 * Half + 4, Y, ContentX + 3 * Half + 4, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_WEATHER_SNOW, RectF(ContentX + 3 * Half + 6, Y, ContentX + ContentW, Y + RowH));
    // the FPS label row needs clear air above the selector band
    Y := Y + RowH + GAP + 16.0;
    // FPS row: 30 | 45 | 60 | 90 | 120 | 240 (six selector buttons)
    Half := (ContentW - 10) / 6;
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_FPS_30, RectF(ContentX, Y, ContentX + Half, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_FPS_45, RectF(ContentX + Half + 2, Y, ContentX + 2 * Half + 2, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_FPS_60, RectF(ContentX + 2 * Half + 4, Y, ContentX + 3 * Half + 4, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_FPS_90, RectF(ContentX + 3 * Half + 6, Y, ContentX + 4 * Half + 6, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_FPS_120, RectF(ContentX + 4 * Half + 8, Y, ContentX + 5 * Half + 8, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_FPS_240, RectF(ContentX + 5 * Half + 10, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
    // info / FPS banner toggle (full-width row, ON = the banner is drawn)
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_INFOPANEL, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
    { fullscreen toggle (full-width row): switches the host form between
      windowed and borderless via the OnFullscreenToggle callback }
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_FULLSCREEN, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP + 4;
    { render resolution stepper row: [-] preset label [+] - the internal 3D
      pass size, independent of the widget size }
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_RENDERRES_MINUS, RectF(ContentX, Y, ContentX + BRUSH_BTN_W, Y + RowH));
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_RENDERRES_PLUS, RectF(ContentX + ContentW - BRUSH_BTN_W, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
    { OpenRA block: the DOWNLOAD link row sits directly above the map
      loading row - the link opens the OpenRA maps catalogue
      https://resource.openra.net/maps/ in the browser, the row below
      cycles through the OpenRAMaps folder exactly like the
      Play toolbar button. }
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_DOWNLOAD_OPENRA, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + 2;
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_LOAD_OPENRA, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP + 4;
    AddButton(TPowderButtonKind.bkSetting, BTN_SET_CLOSE, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
    Exit;
  end;

  { ---- PLAY page: the existing right-hand controls ----------------------- }

  // Adaptive row height: 35 rows (1 dock + 17 materials + 1 brush row +
  // 1 reset + 1 select tool + 1 world combo row + 1 mode row (3 buttons)
  // + 1 mortar button + 2 charge rows (3 columns) + 1 unit control row
  // + 2 spawn rows + 1 control row + 1 OpenRA map import row).
  AvailH := Result.BarRect.Height - 2 * INNER_PAD - TAB_H - 4;
  RowH := (AvailH - 34 * GAP) / 35.0;
  if RowH > 26 then
    RowH := 26;
  if RowH < 14 then
    RowH := 14;

  // Row 1: Dock switch button
  AddButton(TPowderButtonKind.bkDock, BTN_DOCK_SWITCH, RectF(ContentX, Y, ContentX + ContentW, Y + DOCK_H));
  Y := Y + DOCK_H + GAP;

  // Rows 2..18: the 17 materials vertically stacked
  for I := 0 to MATERIAL_BUTTON_COUNT - 1 do
  begin
    AddButton(TPowderButtonKind.bkMaterial, I, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
  end;

  Y := Y + 4; // extra gap before brush row

  // Brush row: [-]  [Brush: N]  [+]
  AddButton(TPowderButtonKind.bkBrushMinus, BTN_BRUSH_MINUS, RectF(ContentX, Y, ContentX + BRUSH_BTN_W, Y + RowH));
  AddButton(TPowderButtonKind.bkBrushPlus, BTN_BRUSH_PLUS, RectF(ContentX + ContentW - BRUSH_BTN_W, Y, ContentX + ContentW, Y + RowH));
  Y := Y + RowH + GAP;

  // Reset: rebuilds the battlefield and draws a NEW random arena variant
  AddButton(TPowderButtonKind.bkReset, BTN_RESET, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
  Y := Y + RowH + GAP;

  { ---- GAME section (compact, same dark style) --------------------------- }
  Y := Y + 3;

  { SELECT row - the combined Select / Shoot tool (left, ~72% of the width)
    with the compact DIG button (right, ~28%) DIRECTLY beside it. Select
    arms the selection mode IMMEDIATELY (FSelectTool := True / FMode stays
    sbmBuild - one click is enough, no second button); Dig orders the
    selected catlings to shovel (BTN_DIG, same row height but smaller
    width so the pair reads as one command group). Both rects are shared
    by HitTestToolbar / ToolbarClicked / DrawHUD. }
  AddButton(TPowderButtonKind.bkSelect, BTN_SELECT_SHOOT, RectF(ContentX, Y, ContentX + ContentW * 0.70, Y + RowH));
  AddButton(TPowderButtonKind.bkDig, BTN_DIG, RectF(ContentX + ContentW * 0.72, Y, ContentX + ContentW, Y + RowH));
  Y := Y + RowH + GAP;

  // World size combo row: one compact closed row - [-] on the left,
  // the active size label centred, [+] on the right, in the same dark
  // style as the brush row. Clicking the label field (BTN_WORLD_COMBO)
  // opens the scrollable dropdown list over the play field (DrawWorldCombo).
  AddButton(TPowderButtonKind.bkWorld, BTN_WORLD_FIRST, RectF(ContentX, Y, ContentX + BRUSH_BTN_W, Y + RowH));
  AddButton(TPowderButtonKind.bkWorld, BTN_WORLD_COMBO, RectF(ContentX + BRUSH_BTN_W + 2, Y, ContentX + ContentW - BRUSH_BTN_W - 2, Y + RowH));
  AddButton(TPowderButtonKind.bkWorld, BTN_WORLD_FIRST + 1, RectF(ContentX + ContentW - BRUSH_BTN_W, Y, ContentX + ContentW, Y + RowH));
  Y := Y + RowH + GAP;

  { Mode row: Build/RTS | Mortar | Only Build - the standalone Heli inside
    view button is gone (the Direct Control cycle reaches the cockpit
    instead), so the three remaining modes share one row and every button
    below moves up. }
  Half := (ContentW - 2) / 2;   // the spawn rows further below reuse this
  Third := (ContentW - 4) / 3;
  AddButton(TPowderButtonKind.bkMode, BTN_MODE_FIRST + Ord(sbmBuild), RectF(ContentX, Y, ContentX + Third, Y + RowH));
  AddButton(TPowderButtonKind.bkMode, BTN_MODE_FIRST + Ord(sbmMortar), RectF(ContentX + Third + 2, Y, ContentX + 2 * Third + 2, Y + RowH));
  AddButton(TPowderButtonKind.bkMode, BTN_MODE_FIRST + Ord(sbmOnlyBuild), RectF(ContentX + 2 * Third + 4, Y, ContentX + ContentW, Y + RowH));
  Y := Y + RowH + GAP;

  { MORTAR GROUP - the mortar button sits DIRECTLY ABOVE the charge row as
    one connected group with a small shared frame. The group occupies three
    rows: the mortar button (full width) on top, then the 3x2 charge grid
    underneath - HitTestToolbar reads the very same rects, and DrawHUD
    paints the common frame + the colour coupling. }
  GroupTop := Y - 2;                       // frame overhang of the group
  AddButton(TPowderButtonKind.bkMortarGroup, BTN_MORTAR_GROUP, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
  Y := Y + RowH + 2;                       // tight inner gap (group look)
  // Mortar charges: Blast | Sand | Water / Oil | Lava | Nitro (3x2)
  Third := (ContentW - 4) / 3;
  for I := 0 to BTN_CHARGE_COUNT - 1 do
  begin
    Col := I mod 3;
    Row := I div 3;
    AddButton(TPowderButtonKind.bkCharge, BTN_CHARGE_FIRST + I, RectF(ContentX + Col * (Third + 2), Y + Row * (RowH + 2), ContentX + Col * (Third + 2) + Third, Y + Row * (RowH + 2) + RowH));
  end;
  Y := Y + 2 * RowH + 2 * 2;
  GroupBottom := Y - 2;
  Result.GroupRect := RectF(ContentX - 2, GroupTop, ContentX + ContentW + 2, GroupBottom);

  // Unit Control group header: coloured full-width button above the spawn
  // row (one click switches to the selection tool in Build mode)
  AddButton(TPowderButtonKind.bkUnitControl, BTN_UNIT_CONTROL, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
  Y := Y + RowH + 2;

  // Spawn row: Tank + | Catling + | Heli +  (three spawns)
  AddButton(TPowderButtonKind.bkSpawn, BTN_SPAWN_TANK, RectF(ContentX, Y, ContentX + Half, Y + RowH));
  AddButton(TPowderButtonKind.bkSpawn, BTN_SPAWN_SOLDIER, RectF(ContentX + Half + 2, Y, ContentX + ContentW, Y + RowH));
  Y := Y + RowH + 2;
  AddButton(TPowderButtonKind.bkSpawn, BTN_SPAWN_HELI, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
  // Control button: take over the selected unit (like hotkey F)
  Y := Y + RowH + 2;
  AddButton(TPowderButtonKind.bkControl, BTN_CONTROL_UNIT, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
  Y := Y + RowH + GAP;
  { LOAD OPENRA MAP - opens a file dialog and rebuilds the level from the
    picked map (see ToolbarClicked). Full-width row like the other
    command buttons. }
  AddButton(TPowderButtonKind.bkOpenRA, BTN_LOAD_OPENRA, RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
  Y := Y + RowH + GAP;
end;

function TSkiaCatlingCommando3D.HitTestToolbar(X, Y, W, H: Single): Integer;
var
  TB: TPowderToolbar;
  I: Integer;
begin
  Result := -1;
  TB := ComputeToolbar(W, H);
  for I := 0 to TB.Count - 1 do
    if TB.Buttons[I].Rect.Contains(PointF(X, Y)) then
      Exit(TB.Buttons[I].ID);
end;
{ Hit-tests the OPEN world size dropdown: rows of the scrollable list
  return 1000 + preset index; a click outside the list closes it again
  (handled in ToolbarClicked / MouseDown). The geometric layout mirrors
  DrawWorldCombo exactly (same row metrics). }

function TSkiaCatlingCommando3D.HitTestWorldCombo(X, Y, W, H: Single; Fallback: Integer): Integer;
const
  ROW_H = 22.0;
  LIST_W = 150.0;
var
  TB: TPowderToolbar;
  ComboRect, ListRect: TRectF;
  I, Row, First: Integer;
begin
  Result := Fallback;
  if not FWorldComboOpen then
    Exit;
  TB := ComputeToolbar(W, H);
  if TB.Count = 0 then
    Exit;
  ComboRect := RectF(0, 0, 0, 0);
  for I := 0 to TB.Count - 1 do
    if TB.Buttons[I].ID = BTN_WORLD_COMBO then
    begin
      ComboRect := TB.Buttons[I].Rect;
      Break;
    end;
  if ComboRect.Width <= 0 then
    Exit;
  ListRect := RectF(TB.BarRect.Left + 6, ComboRect.Bottom + 4, TB.BarRect.Left + 6 + LIST_W, ComboRect.Bottom + 4 + ROW_H * WORLD_COMBO_ROWS);
  if not ListRect.Contains(PointF(X, Y)) then
  begin
    // click outside the open list = close it, keep nothing else armed
    Result := -2;
    Exit;
  end;
  First := FWorldComboScroll;
  if First < 0 then
    First := 0;
  if First > WORLD_PRESET_COUNT - WORLD_COMBO_ROWS then
    First := WORLD_PRESET_COUNT - WORLD_COMBO_ROWS;
  Row := Trunc((Y - ListRect.Top) / ROW_H);
  I := First + Row;
  if (I >= 0) and (I < WORLD_PRESET_COUNT) then
    Result := 1000 + I; // dropdown row id (see ToolbarClicked)
end;

procedure TSkiaCatlingCommando3D.ToolbarClicked(ID: Integer);
var
  { OpenRA import (main thread): the file dialog and the resolved map
    path handed to the worker thread (.oramap archive or map folder). }
  Dlg: TOpenDialog;
  { Save dialog of the map + prop export (separate FMX dialog class). }
  SaveDlg: TSaveDialog;
  PickedPath: string;
  { Host form of the fullscreen toggle (main thread parent chain walk). }
  Frm: TForm;
begin
  if ID = -2 then
  begin
    // click outside the open world combo: just close it
    FWorldComboOpen := False;
    Exit;
  end;
  if ID < 0 then
    Exit;
  if ID < MATERIAL_BUTTON_COUNT then
  begin
    FSelectedMaterial := MATERIAL_BUTTONS[ID].Mat;
    { any material click paints again: the selection tool drops and the
      mode returns to Build from Mortar, Heli or Dig; Only Build stays on
      so the calm sandbox keeps its enemy silence }
    FSelectTool := False;
    if not FGame.OnlyBuild then
      FPendingGameMode := 0;
  end
  else if ID = BTN_BRUSH_MINUS then
  begin
    FBrushRadius := ClampI(FBrushRadius - 1, 1, 10);
  end
  else if ID = BTN_BRUSH_PLUS then
  begin
    FBrushRadius := ClampI(FBrushRadius + 1, 1, 10);
  end
  else if ID = BTN_RESET then
  begin
    // RESET = fresh battle: clear the box, rebuild the battlefield and
    // draw a fresh random arena seed, so every reset produces a new map
    // layout and biome.
    FArenaSeed := -1;
    FPendingClear := True;
    FPendingPreset := 1 + Ord(TPowder3DPreset.pdArena);
    FPainting := False;
  end
  else if ID = BTN_DOCK_SWITCH then
  begin
    FSidebarRight := not FSidebarRight;
    FPainting := False;
    FOrbiting := False;
  end
  else if ID = BTN_WORLD_COMBO then
  begin
    // open / close the world size dropdown (rendered over the play field;
    // the rows themselves are hit-tested against the open list)
    FWorldComboOpen := not FWorldComboOpen;
    FPainting := False;
  end
  else if (ID >= 1000) and (ID < 1000 + WORLD_PRESET_COUNT) then
  begin
    // dropdown row click: pick that world size and close the list
    FPendingWorldSize := ID - 1000;
    FWorldComboOpen := False;
    FPainting := False;
  end
  else if ID = BTN_WORLD_FIRST then
  begin
    // stop at the smallest preset without wrapping around to the largest
    if FGridPreset > 0 then
      FPendingWorldSize := FGridPreset - 1;
    FPainting := False;
  end
  else if ID = BTN_WORLD_FIRST + 1 then
  begin
    // stop at the largest preset without wrapping back to the smallest
    if FGridPreset < WORLD_PRESET_COUNT - 1 then
      FPendingWorldSize := FGridPreset + 1;
    FPainting := False;
  end
  else if (ID >= BTN_MODE_FIRST) and (ID <= BTN_MODE_FIRST + 3) then
  begin
    FPendingGameMode := ID - BTN_MODE_FIRST;
    FPainting := False;
  end
  else if ID = BTN_SELECT_SHOOT then
  begin
    { ONE click on Select arms the selection mode IMMEDIATELY - FSelectTool
      turns on (and stays on until another tool needs the left button), the
      mode switches to Build/RTS so the click is never swallowed by Mortar /
      Heli / Only Build. A repeat click simply KEEPS it armed. }
    FSelectTool := True;
    FPendingGameMode := 0; // sbmBuild = Build/RTS (select + orders active)
    FPainting := False;
  end
  else if ID = BTN_DIG then
  begin
    { "Dig" arms the DIG TOOL TARGET MODE (FMode = sbmDig) - the button stays
      highlighted until a hide-hole / tunnel order was actually set or Esc
      / a right click cancels it. A short left click on the play field
      orders a hide hole at the pick, a left drag orders a tunnel from the
      pressed start to the released end point (thin cyan preview line while
      dragging - see DrawGameOverlay). }
    FPendingGameMode := 4;  // sbmDig (ordinal of the dig tool mode)
    FSelectTool := True;   // keep the selection usable inside the mode
    FPainting := False;
  end
  else if (ID >= BTN_CHARGE_FIRST) and (ID <= BTN_CHARGE_FIRST + BTN_CHARGE_COUNT - 1) then
  begin
    { mortar charge selection (applied by the worker each tick); picking
      a charge also arms Mortar mode right away so the next field click
      fires it }
    FMortarCharge := ID - BTN_CHARGE_FIRST;
    FPendingMortarCharge := FMortarCharge;
    FPendingGameMode := 1;
    FSelectTool := False;
    FPainting := False;
  end
  else if ID = BTN_SPAWN_TANK then
    FPendingSpawnUnit := 1
  else if ID = BTN_SPAWN_SOLDIER then
    FPendingSpawnUnit := 2
  else if ID = BTN_SPAWN_HELI then
    // "Heli +" - a fresh player heli over the base
    FPendingSpawnUnit := 3
  else if ID = BTN_UNIT_CONTROL then
  begin
    // "Unit Control" group header: switch to the selection tool in
    // Build mode so the next field click selects units
    FSelectTool := True;
    FPendingGameMode := 0;
    FPainting := False;
  end
  else if ID = BTN_CONTROL_UNIT then
  begin
    // take over the selected unit / release it (hotkey F)
    FPendingControlToggle := True;
    FPainting := False;
  end
  else if ID = BTN_MORTAR_GROUP then
  begin
    // the mortar button of the charge group switches into
    // the Mortar mode (same as F2 / the mode row), keeping the charge
    FPendingGameMode := 1;
    FPainting := False;
  end
  { ---- PageControl tabs ------------------------------------------------- }
  else if ID = BTN_PAGE_PLAY then
  begin
    // tab 1 "Play": the existing right-hand controls
    FPage := 0;
    FPainting := False;
  end
  else if ID = BTN_PAGE_BUILD then
  begin
    // tab 2 "Build": sorted .glb prop folders
    FPage := 2;
    FPainting := False;
  end
  else if ID = BTN_PAGE_SETTINGS then
  begin
    // tab 3 "Settings": the live TCommandSettings page
    FPage := 1;
    FPainting := False;
  end
  else if (ID >= BTN_PROP_FIRST) and (ID < BTN_PROP_FIRST + BUILD_VISIBLE_ROWS) then
  begin
    if (FPropScroll + (ID - BTN_PROP_FIRST) >= 0) and (FPropScroll + (ID - BTN_PROP_FIRST) < Length(FPropPath)) and (not FPropIsHeader[FPropScroll + (ID - BTN_PROP_FIRST)]) then
    begin
      PickedPath := FPropPath[FPropScroll + (ID - BTN_PROP_FIRST)];
      if not SameText(PickedPath, FSelectedPropPath) then
        FPropPlaceYaw := 0;
      { Load into the shared slot cache before publishing FSelectedPropPath so
        the worker thread never sees a path whose slot is still empty. }
      PropCloudSlotFor(PickedPath);
      FSelectedPropLabel := FPropLabel[FPropScroll + (ID - BTN_PROP_FIRST)];
      FSelectedPropPath := PickedPath;
      FCmdBarPick := 0;
      SetOpenRAStatus('prop: ' + FSelectedPropLabel);
    end;
    FPainting := False;
  end
  else if ID = BTN_SET_SAVE then
  begin
    { map + prop export: the dialog runs on the main thread, the worker
      performs the voxel readback and writes the JSON file }
    SaveDlg := TSaveDialog.Create(nil);
    try
      SaveDlg.Title := 'Save Map + Props';
      SaveDlg.Filter := 'Catling Command Map (*.ccmap.json)|*.ccmap.json|JSON (*.json)|*.json';
      if FMapExportName <> '' then
        SaveDlg.FileName := ChangeFileExt(FMapExportName, '') + '.ccmap.json'
      else
        SaveDlg.FileName := 'map.ccmap.json';
      if SaveDlg.Execute then
      begin
        FPendingPropSavePath := SaveDlg.FileName;
        FPendingPropSave := True;
      end;
    finally
      SaveDlg.Free;
    end;
    FPainting := False;
  end
  else if ID = BTN_SET_LOAD then
  begin
    { map + prop import: the picked file is validated + applied by the
      worker on the GL thread (voxel upload, heightmap rebuild, props) }
    Dlg := TOpenDialog.Create(nil);
    try
      Dlg.Title := 'Load Map + Props';
      Dlg.Filter := 'Catling Command Map (*.ccmap.json;*.json)|*.ccmap.json;*.json|All Files (*.*)|*.*';
      if Dlg.Execute then
      begin
        FPendingPropLoadPath := Dlg.FileName;
        FPendingPropLoad := True;
      end;
    finally
      Dlg.Free;
    end;
    FPainting := False;
  end

  { ---- Settings tab controls (live-bound to TCommandSettings) ----------- }
  else if ID = BTN_SET_INVX then
    FSettings.InvertMouseX := not FSettings.InvertMouseX
  else if ID = BTN_SET_INVY then
    FSettings.InvertMouseY := not FSettings.InvertMouseY
  else if ID = BTN_SET_INVWHEEL then
    FSettings.InvertWheelZoom := not FSettings.InvertWheelZoom
  else if ID = BTN_SET_CLOUDS then
    FSettings.ShowClouds := not FSettings.ShowClouds
  else if ID = BTN_SET_FOW then
    FSettings.EnableFogOfWar := not FSettings.EnableFogOfWar
  else if ID = BTN_SET_CAMSPEED_MINUS then
    FSettings.CameraSpeed := EnsureRange(FSettings.CameraSpeed - 0.2, 0.4, 1.6)
  else if ID = BTN_SET_CAMSPEED_PLUS then
    FSettings.CameraSpeed := EnsureRange(FSettings.CameraSpeed + 0.2, 0.4, 1.6)
  else if ID = BTN_SET_TOD_MINUS then
  begin
    FSettings.TimeOfDay := FSettings.TimeOfDay - 0.5;
    if FSettings.TimeOfDay < 0.0 then
      FSettings.TimeOfDay := FSettings.TimeOfDay + 24.0;
  end
  else if ID = BTN_SET_TOD_PLUS then
  begin
    FSettings.TimeOfDay := FSettings.TimeOfDay + 0.5;
    if FSettings.TimeOfDay > 24.0 then
      FSettings.TimeOfDay := FSettings.TimeOfDay - 24.0;
  end
  else if ID = BTN_SET_TOD_MORNING then
    FSettings.TimeOfDay := 8.0
  else if ID = BTN_SET_TOD_DAY then
    FSettings.TimeOfDay := 13.0
  else if ID = BTN_SET_TOD_EVENING then
    FSettings.TimeOfDay := 18.5
  else if ID = BTN_SET_TOD_NIGHT then
    FSettings.TimeOfDay := 23.0
  else if ID = BTN_SET_STYLE_VOXEL then
    FSettings.RenderStyle := 0
  else if ID = BTN_SET_STYLE_BRICK then
    FSettings.RenderStyle := 1
  else if ID = BTN_SET_STYLE_CLAY then
    FSettings.RenderStyle := 2
  else if ID = BTN_SET_WEATHER_AUTO then
    FSettings.WeatherMode := 0
  else if ID = BTN_SET_WEATHER_CLEAR then
    FSettings.WeatherMode := 1
  else if ID = BTN_SET_WEATHER_RAIN then
    FSettings.WeatherMode := 2
  else if ID = BTN_SET_WEATHER_SNOW then
    FSettings.WeatherMode := 3
  else if (ID >= BTN_SET_FPS_FIRST) and (ID <= BTN_SET_FPS_LAST) then
  begin
    // FPS selector row: pin both the local cap and the worker thread target
    FSettings.FpsCap := FPS_CAP_VALUES[ID - BTN_SET_FPS_FIRST];
    TargetFPS := FSettings.FpsCap;
  end

  else if ID = BTN_SET_INFOPANEL then
    // show / hide the info + FPS banner (hidden by default at startup)
    FShowInfoPanel := not FShowInfoPanel
  else if ID = BTN_SET_MAXUNITS_MINUS then
    // units-per-side cap: one preset slot down the ladder (100..1000)
    FSettings.MaxUnitsPerSide := StepUnitCap(FSettings.MaxUnitsPerSide, -1)
  else if ID = BTN_SET_MAXUNITS_PLUS then
    // units-per-side cap: one preset slot up the ladder (100..1000)
    FSettings.MaxUnitsPerSide := StepUnitCap(FSettings.MaxUnitsPerSide, 1)
  else if ID = BTN_SET_RENDERRES_MINUS then
    // render resolution: one preset down, stops at the smallest (no wrap)
    FRenderResIndex := Max(0, FRenderResIndex - 1)
  else if ID = BTN_SET_RENDERRES_PLUS then
    // render resolution: one preset up, stops at the largest (no wrap)
    FRenderResIndex := Min(RENDER_RES_COUNT - 1, FRenderResIndex + 1)
  else if ID = BTN_SET_FULLSCREEN then
  begin
    Frm := HostForm;
    if Frm <> nil then
      FFullscreenOn := Frm.FullScreen;
    FFullscreenOn := not FFullscreenOn;
    if Frm <> nil then
    begin
      if FFullscreenOn then
      begin
        FSavedBorderStyle := Frm.BorderStyle;
        FSavedWinState := Frm.WindowState;
        FSavedWinBounds := Frm.Bounds;
        FHasSavedWinState := True;
      end;
      if Assigned(FOnFullscreenToggle) then
        FOnFullscreenToggle(Self)
      else
        Frm.FullScreen := FFullscreenOn;
      if (not FFullscreenOn) and FHasSavedWinState then
      begin
        Frm.FullScreen := False;
        Frm.BorderStyle := FSavedBorderStyle;
        Frm.WindowState := TWindowState.wsNormal;
        Frm.Bounds := FSavedWinBounds;
        if FSavedWinState <> TWindowState.wsNormal then
          Frm.WindowState := FSavedWinState;
      end;
    end
    else if Assigned(FOnFullscreenToggle) then
      FOnFullscreenToggle(Self);
    FPainting := False;
  end
  else if ID = BTN_SET_CLOSE then
  begin
    FPainting := False;
    Frm := HostForm;
    if Frm <> nil then
      TThread.Queue(nil,
        procedure
        begin
          Frm.Close;
        end);
  end

  { ---- OpenRA map import (Play toolbar + Settings row share the dialog) -- }
  else if (ID = BTN_LOAD_OPENRA) or (ID = BTN_SET_LOAD_OPENRA) then
  begin
    { A real file dialog picks the map: .oramap archives open directly, a
      picked map.yaml resolves to its unpacked map folder. The worker
      thread loads + validates the pick and rebuilds the level; a broken
      file only costs the status line. }
    Dlg := TOpenDialog.Create(nil);
    try
      Dlg.Title := 'Load OpenRA Map';
      Dlg.InitialDir := ExtractFilePath(ParamStr(0)) + 'OpenRAMaps\';
      Dlg.Filter := 'OpenRA Maps (*.oramap;map.yaml)|*.oramap;map.yaml|All Files (*.*)|*.*';
      if Dlg.Execute then
      begin
        if SameText(ExtractFileName(Dlg.FileName), 'map.yaml') then
          PickedPath := ExtractFileDir(Dlg.FileName)
        else
          PickedPath := Dlg.FileName;
        FParamLock.Acquire;
        try
          FPendingOpenRALoad := True;
          FPendingOpenRAPath := PickedPath;
        finally
          FParamLock.Release;
        end;
        SetOpenRAStatus('loading ' + ExtractFileName(PickedPath) + '...');
      end;
    finally
      Dlg.Free;
    end;
    FPainting := False;
  end
  else if ID = BTN_SET_DOWNLOAD_OPENRA then
  begin
    // open the OpenRA maps catalogue in the system browser
    ShellExecute(0, 'open', 'https://resource.openra.net/maps/', nil, nil, SW_SHOWNORMAL);
    FPainting := False;
  end;
end;

function TSkiaCatlingCommando3D.StepUnitCap(Value, Dir: Integer): Integer;
var
  I, Best, BestD: Integer;
begin
  { resolve the current value to the NEAREST preset slot (values from the
    ladder always match exactly; the nearest search keeps a custom value
    inside the ladder too), then move one slot in the requested direction }
  Best := 0;
  BestD := MaxInt;
  for I := 0 to High(UNIT_CAP_VALUES) do
    if Abs(UNIT_CAP_VALUES[I] - Value) < BestD then
    begin
      BestD := Abs(UNIT_CAP_VALUES[I] - Value);
      Best := I;
    end;
  Best := EnsureRange(Best + Dir, 0, High(UNIT_CAP_VALUES));
  Result := UNIT_CAP_VALUES[Best];
end;

function TSkiaCatlingCommando3D.HostForm: TForm;
var
  P: TFmxObject;
begin
  Result := nil;
  P := Parent;
  while P <> nil do
  begin
    if P is TForm then
      Exit(TForm(P));
    P := P.Parent;
  end;
end;
{ =============================================================================
  PAGECONTROL (right-hand panel): Play / Settings tabs
  The tab strip hosts the existing Play controls on tab 1; the Settings tab
  binds the live TCommandSettings record. Further tabs ("Build", "Sandbox")
  extend the strip later without touching the page content below it.
============================================================================= }

procedure TSkiaCatlingCommando3D.ScanBuildPropFolders;
var
  BaseDir, FolderName, F, Tmp: string;
  Folders, Files: TArray<string>;
  N, I, J: Integer;
begin
  SetLength(FPropIsHeader, 0);
  SetLength(FPropLabel, 0);
  SetLength(FPropPath, 0);
  BaseDir := ExtractFilePath(ParamStr(0)) + 'Models\';
  if not TDirectory.Exists(BaseDir) then
    Exit;
  { every subfolder of Models\ joins the browser automatically; the list is
    sorted case-insensitively by folder name so the categories keep a
    stable alphabetical order whatever the file system reports }
  Folders := TDirectory.GetDirectories(BaseDir);
  for I := 1 to Length(Folders) - 1 do
  begin
    Tmp := Folders[I];
    J := I - 1;
    while (J >= 0) and (AnsiCompareText(Folders[J], Tmp) > 0) do
    begin
      Folders[J + 1] := Folders[J];
      Dec(J);
    end;
    Folders[J + 1] := Tmp;
  end;
  for I := 0 to Length(Folders) - 1 do
  begin
    FolderName := ExtractFileName(ExcludeTrailingPathDelimiter(Folders[I]));
    { empty folders (no .glb at all) never reach the browser }
    Files := TDirectory.GetFiles(Folders[I], '*.glb');
    if Length(Files) = 0 then
      Continue;
    N := Length(FPropLabel);
    SetLength(FPropIsHeader, N + 1);
    SetLength(FPropLabel, N + 1);
    SetLength(FPropPath, N + 1);
    FPropIsHeader[N] := True;
    FPropLabel[N] := FolderName;
    FPropPath[N] := '';
    TArray.Sort<string>(Files);
    for F in Files do
    begin
      N := Length(FPropLabel);
      SetLength(FPropIsHeader, N + 1);
      SetLength(FPropLabel, N + 1);
      SetLength(FPropPath, N + 1);
      FPropIsHeader[N] := False;
      FPropLabel[N] := ChangeFileExt(ExtractFileName(F), '');
      FPropPath[N] := F;
    end;
  end;
end;

procedure TSkiaCatlingCommando3D.DrawBuildPage(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);
var
  TB: TPowderToolbar;
  Paint: ISkPaint;
  Font: ISkFont;
  I, Idx: Integer;
  Btn: TPowderButton;
  Txt: string;
  TW: Single;
begin
  TB := ComputeToolbar(ViewW, ViewH);
  EnsureOverlayCache;
  Paint := FOverlayPaint;
  Paint.Style := TSkPaintStyle.Fill;
  Font := FOverlayFont9Half;
  for I := 0 to TB.Count - 1 do
  begin
    Btn := TB.Buttons[I];
    if Btn.Kind <> TPowderButtonKind.bkSetting then
      Continue;
    if (Btn.ID = BTN_SET_SAVE) or (Btn.ID = BTN_SET_LOAD) then
    begin
      { compact full-width persistence rows above the browser }
      Paint.Style := TSkPaintStyle.Fill;
      Paint.Color := $FF123B42;
      ACanvas.DrawRoundRect(Btn.Rect, 3, 3, Paint);
      Paint.Color := $FF5CE1E6;
      if Btn.ID = BTN_SET_SAVE then
        Txt := 'Save Map + Props'
      else
        Txt := 'Load Map + Props';
      TW := Font.MeasureText(Txt);
      ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 8) * 0.5, Font, Paint);
      Continue;
    end;
    Idx := FPropScroll + (Btn.ID - BTN_PROP_FIRST);
    if (Idx < 0) or (Idx >= Length(FPropLabel)) then
      Continue;
    if FPropIsHeader[Idx] then
    begin
      Paint.Style := TSkPaintStyle.Fill;
      Paint.Color := $FF123B42;
      ACanvas.DrawRoundRect(Btn.Rect, 3, 3, Paint);
      Paint.Color := $FF5CE1E6;
      ACanvas.DrawSimpleText(FPropLabel[Idx], Btn.Rect.Left + 6, Btn.Rect.Top + (Btn.Rect.Height + 8) * 0.5, Font, Paint);
    end
    else
    begin
      Paint.Style := TSkPaintStyle.Fill;
      if FPropPath[Idx] = FSelectedPropPath then
        Paint.Color := $FF26334A
      else
        Paint.Color := $FF18202E;
      ACanvas.DrawRoundRect(Btn.Rect, 3, 3, Paint);
      Paint.Color := $FFE6ECF5;
      ACanvas.DrawSimpleText(FPropLabel[Idx], Btn.Rect.Left + 6, Btn.Rect.Top + (Btn.Rect.Height + 8) * 0.5, Font, Paint);
    end;
  end;
end;



{ Draws the shared tab strip of the right-hand PageControl. The active tab
  is highlighted, the inactive one dims - both rects come from the toolbar
  layout so hit-testing and drawing agree. }
procedure TSkiaCatlingCommando3D.DrawPageTabs(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);
var
  TB: TPowderToolbar;
  Paint: ISkPaint;
  Font: ISkFont;
  Txt: string;
  TW, CX, MX, MY: Single;
  HoverID, I: Integer;
  R: TRectF;
  ID: Integer;
begin
  TB := ComputeToolbar(ViewW, ViewH);
  if TB.Count = 0 then
    Exit;
  EnsureOverlayCache;
  Paint := FOverlayPaint;
  Paint.Style := TSkPaintStyle.Fill;
  Font := FOverlayFont10;
  FParamLock.Acquire;
  try
    MX := FMousePos.X;
    MY := FMousePos.Y;
  finally
    FParamLock.Release;
  end;
  HoverID := HitTestToolbar(MX, MY, ViewW, ViewH);
  for I := 0 to 2 do
  begin
    if I = 0 then
    begin
      R := TB.TabPlay;
      ID := BTN_PAGE_PLAY;
      Txt := 'Play';
    end
    else if I = 1 then
    begin
      R := TB.TabBuild;
      ID := BTN_PAGE_BUILD;
      Txt := 'Build';
    end
    else
    begin
      R := TB.TabSettings;
      ID := BTN_PAGE_SETTINGS;
      Txt := 'Settings';
    end;
    if ((I = 0) and (FPage = 0)) or ((I = 1) and (FPage = 2)) or ((I = 2) and (FPage = 1)) then
    begin
      Paint.Style := TSkPaintStyle.Fill;
      Paint.Color := $FF26334A;
      ACanvas.DrawRoundRect(R, 4, 4, Paint);
      Paint.Style := TSkPaintStyle.Stroke;
      Paint.StrokeWidth := 1.5;
      Paint.Color := $FFE0E8F5;
      ACanvas.DrawRoundRect(R, 4, 4, Paint);
      Paint.Style := TSkPaintStyle.Fill;
      Paint.Color := $FFE0E8F5;
    end
    else
    begin
      Paint.Style := TSkPaintStyle.Fill;
      Paint.Color := $FF232C3C;
      ACanvas.DrawRoundRect(R, 4, 4, Paint);
      if ID = HoverID then
      begin
        Paint.Style := TSkPaintStyle.Stroke;
        Paint.StrokeWidth := 1.2;
        Paint.Color := $80FFFFFF;
        ACanvas.DrawRoundRect(R, 4, 4, Paint);
      end;
      Paint.Style := TSkPaintStyle.Fill;
      Paint.Color := $FFB8C4D8;
    end;
    TW := Font.MeasureText(Txt);
    CX := R.Left + (R.Width - TW) * 0.5;
    ACanvas.DrawSimpleText(Txt, CX, R.Top + (R.Height + 9) * 0.5, Font, Paint);
  end;
end;
{ Draws the Settings page rows: every button of kind bkSetting renders its
  caption plus the live value of the bound TCommandSettings field. }

procedure TSkiaCatlingCommando3D.DrawSettingsPage(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);
var
  TB: TPowderToolbar;
  Paint: ISkPaint;
  Font, SmallFont: ISkFont;
  I, HoverID, ResIdx: Integer;
  MX, MY: Single;
  Btn: TPowderButton;
  S: TCommandSettings;
  Txt, Val: string;
  TW: Single;
begin
  TB := ComputeToolbar(ViewW, ViewH);
  if TB.Count = 0 then
    Exit;
  FParamLock.Acquire;
  try
    S := FSettings;
    ResIdx := FRenderResIndex;
  finally
    FParamLock.Release;
  end;
  EnsureOverlayCache;
  Paint := FOverlayPaint;
  Paint.Style := TSkPaintStyle.Fill;
  Font := FOverlayFont10Half;
  SmallFont := FOverlayFont9;
  FParamLock.Acquire;
  try
    MX := FMousePos.X;
    MY := FMousePos.Y;
  finally
    FParamLock.Release;
  end;
  HoverID := HitTestToolbar(MX, MY, ViewW, ViewH);
  for I := 0 to TB.Count - 1 do
  begin
    Btn := TB.Buttons[I];
    if Btn.Kind <> TPowderButtonKind.bkSetting then
      Continue;
    // card background + hover
    Paint.Style := TSkPaintStyle.Fill;
    Paint.Color := $FF232C3C;
    ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
    if Btn.ID = HoverID then
    begin
      Paint.Style := TSkPaintStyle.Stroke;
      Paint.StrokeWidth := 1.2;
      Paint.Color := $80FFFFFF;
      ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
    end;
    Paint.Style := TSkPaintStyle.Fill;
    // caption + live value of the bound field
    Val := '';
    case Btn.ID of
      BTN_SET_INVX:
        begin
          Txt := 'Invert Mouse X';
          if S.InvertMouseX then
            Val := 'ON';
        end;
      BTN_SET_INVY:
        begin
          Txt := 'Invert Mouse Y';
          if S.InvertMouseY then
            Val := 'ON';
        end;
      BTN_SET_INVWHEEL:
        begin
          Txt := 'Invert Wheel Zoom';
          if S.InvertWheelZoom then
            Val := 'ON';
        end;
      BTN_SET_CLOUDS:
        begin
          Txt := 'Clouds';
          if S.ShowClouds then
            Val := 'ON';
        end;
      BTN_SET_FOW:
        begin
          Txt := 'Fog of War';
          if S.EnableFogOfWar then
            Val := 'ON';
        end;
      BTN_SET_CAMSPEED_MINUS, BTN_SET_CAMSPEED_PLUS:
        begin
          Txt := '';
          Val := '';
        end;
      BTN_SET_TOD_MINUS, BTN_SET_TOD_PLUS:
        begin
          Txt := '';
          Val := '';
        end;
      BTN_SET_MAXUNITS_MINUS, BTN_SET_MAXUNITS_PLUS:
        begin
          Txt := '';
          Val := '';
        end;
      BTN_SET_RENDERRES_MINUS, BTN_SET_RENDERRES_PLUS:
        begin
          Txt := '';
          Val := '';
        end;
      BTN_SET_TOD_MORNING:
        Txt := 'Morning';
      BTN_SET_TOD_DAY:
        Txt := 'Day';
      BTN_SET_TOD_EVENING:
        Txt := 'Evening';
      BTN_SET_TOD_NIGHT:
        Txt := 'Night';
      BTN_SET_STYLE_VOXEL:
        Txt := 'Voxel';
      BTN_SET_STYLE_BRICK:
        Txt := 'Brick';
      BTN_SET_STYLE_CLAY:
        Txt := 'Toon';
      BTN_SET_WEATHER_AUTO:
        Txt := 'Auto';
      BTN_SET_WEATHER_CLEAR:
        Txt := 'Clear';
      BTN_SET_WEATHER_RAIN:
        Txt := 'Rain';
      BTN_SET_WEATHER_SNOW:
        Txt := 'Snow';
      BTN_SET_FPS_30:
        Txt := '30';
      BTN_SET_FPS_45:
        Txt := '45';
      BTN_SET_FPS_60:
        Txt := '60';
      BTN_SET_FPS_90:
        Txt := '90';
      BTN_SET_FPS_120:
        Txt := '120';
      BTN_SET_FPS_240:
        Txt := '240';
      BTN_SET_INFOPANEL:
        begin
          Txt := 'Show Info / FPS';
          if FShowInfoPanel then
            Val := 'ON';
        end;
      BTN_SET_FULLSCREEN:
        begin
          Txt := 'Fullscreen';
          if FFullscreenOn then
            Val := 'ON'
          else
            Val := 'OFF';
        end;
      BTN_SET_DOWNLOAD_OPENRA:
        Txt := 'Download OpenRA Maps';
      BTN_SET_LOAD_OPENRA:
        Txt := 'Load OpenRA Map';
      BTN_SET_CLOSE:
        Txt := 'Close';
    else
      Txt := '';
    end;
    if Btn.ID = BTN_SET_INVX then
      Paint.Color := $FFF2F6FC
    else
      Paint.Color := $FFE6ECF5;
    if (Btn.ID = BTN_SET_CAMSPEED_MINUS) or (Btn.ID = BTN_SET_TOD_MINUS) or (Btn.ID = BTN_SET_MAXUNITS_MINUS) or (Btn.ID = BTN_SET_RENDERRES_MINUS) then
    begin
      Txt := '-';
      TW := Font.MeasureText(Txt);
      ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 10) * 0.5, Font, Paint);
    end
    else if (Btn.ID = BTN_SET_CAMSPEED_PLUS) or (Btn.ID = BTN_SET_TOD_PLUS) or (Btn.ID = BTN_SET_MAXUNITS_PLUS) or (Btn.ID = BTN_SET_RENDERRES_PLUS) then
    begin
      Txt := '+';
      TW := Font.MeasureText(Txt);
      ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 10) * 0.5, Font, Paint);
    end
    else if (((Btn.ID >= BTN_SET_STYLE_VOXEL) and (Btn.ID <= BTN_SET_WEATHER_SNOW)) or ((Btn.ID >= BTN_SET_FPS_FIRST) and (Btn.ID <= BTN_SET_FPS_LAST))) and (Txt <> '') then
    begin
      { compact selector cell: the label sits centred with no side state
        text; the active option carries a bright border and the cyan
        caption colour, inactive cells stay plain. }
      if ((Btn.ID = BTN_SET_STYLE_VOXEL) and (S.RenderStyle = 0)) or ((Btn.ID = BTN_SET_STYLE_BRICK) and (S.RenderStyle = 1)) or ((Btn.ID = BTN_SET_STYLE_CLAY) and (S.RenderStyle = 2)) or ((Btn.ID = BTN_SET_WEATHER_AUTO) and (S.WeatherMode = 0)) or ((Btn.ID = BTN_SET_WEATHER_CLEAR) and (S.WeatherMode = 1)) or ((Btn.ID = BTN_SET_WEATHER_RAIN) and (S.WeatherMode = 2)) or ((Btn.ID = BTN_SET_WEATHER_SNOW) and (S.WeatherMode = 3)) or ((Btn.ID >= BTN_SET_FPS_FIRST) and (Btn.ID <= BTN_SET_FPS_LAST) and (S.FpsCap = FPS_CAP_VALUES[Btn.ID - BTN_SET_FPS_FIRST])) then
      begin
        Paint.Style := TSkPaintStyle.Stroke;
        Paint.StrokeWidth := 1.4;
        Paint.Color := $FF7FE0FF;
        ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
        Paint.Style := TSkPaintStyle.Fill;
        Paint.Color := $FF7FE0FF;
      end
      else
        Paint.Color := $FFE6ECF5;
      TW := Font.MeasureText(Txt);
      ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 10) * 0.5, Font, Paint);
    end
    else if Txt <> '' then
    begin
      // toggle row: caption left, state right (ON highlighted)
      ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + 8, Btn.Rect.Top + (Btn.Rect.Height + 10) * 0.5, Font, Paint);
      if Val = 'ON' then
        Paint.Color := $FF7FE0FF
      else
        Paint.Color := $FF7A8698;
      TW := SmallFont.MeasureText(Val);
      ACanvas.DrawSimpleText(Val, Btn.Rect.Right - TW - 8, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
    end;
  end;
  { Value labels centred between the +/- buttons of the slider rows: camera
    speed (0.4..1.6), the time of day (0..24 h), the symmetric units-per-side
    cap (100..1000) and the render resolution preset. The rows are located
    through their button ids. }
  for I := 0 to TB.Count - 1 do
  begin
    Btn := TB.Buttons[I];
    if Btn.ID = BTN_SET_CAMSPEED_MINUS then
    begin
      Txt := format('Cam Speed %.1f', [S.CameraSpeed]);
      TW := SmallFont.MeasureText(Txt);
      Paint.Color := $FFE6ECF5;
      ACanvas.DrawSimpleText(Txt, Btn.Rect.Right + 4, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
    end
    else if Btn.ID = BTN_SET_TOD_MINUS then
    begin
      Txt := format('Time %.1f h', [S.TimeOfDay]);
      TW := SmallFont.MeasureText(Txt);
      Paint.Color := $FFE6ECF5;
      ACanvas.DrawSimpleText(Txt, Btn.Rect.Right + 4, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
    end
    else if Btn.ID = BTN_SET_MAXUNITS_MINUS then
    begin
      { symmetric army cap: the same live limit gates the player spawn
        buttons and the enemy AI reinforcements }
      Txt := format('Units/Side %d', [S.MaxUnitsPerSide]);
      TW := SmallFont.MeasureText(Txt);
      Paint.Color := $FFE6ECF5;
      ACanvas.DrawSimpleText(Txt, Btn.Rect.Right + 4, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
    end
    else if Btn.ID = BTN_SET_RENDERRES_MINUS then
    begin
      { internal 3D pass size (raymarch / shadow / model splats); the HUD
        overlays stay at widget size }
      Txt := format('Res %d x %d', [RENDER_RES_PRESETS[ResIdx][0], RENDER_RES_PRESETS[ResIdx][1]]);
      TW := SmallFont.MeasureText(Txt);
      Paint.Color := $FFE6ECF5;
      ACanvas.DrawSimpleText(Txt, Btn.Rect.Right + 4, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
    end
    else if Btn.ID = BTN_SET_FPS_30 then
    begin
      { row caption above the FPS cells, centred over the whole row }
      Txt := format('FPS (%d)', [S.FpsCap]);
      TW := SmallFont.MeasureText(Txt);
      Paint.Color := $FFE6ECF5;
      ACanvas.DrawSimpleText(Txt, Btn.Rect.Left, Btn.Rect.Top - 2, SmallFont, Paint);
    end;
  end;
end;

{ Creates the shared overlay Skia objects once; every overlay pass resets
  the paint to Fill and sets its own colour / stroke state before drawing. }
procedure TSkiaCatlingCommando3D.EnsureOverlayCache;
begin
  if FOverlayTypeface = nil then
    FOverlayTypeface := TSkTypeface.MakeDefault;
  if FOverlayPaint = nil then
  begin
    FOverlayPaint := TSkPaint.Create(TSkPaintStyle.Fill);
    FOverlayPaint.AntiAlias := True;
  end;
  if FOverlayFont9 = nil then
    FOverlayFont9 := TSkFont.Create(FOverlayTypeface, 9);
  if FOverlayFont9Half = nil then
    FOverlayFont9Half := TSkFont.Create(FOverlayTypeface, 9.5);
  if FOverlayFont10 = nil then
    FOverlayFont10 := TSkFont.Create(FOverlayTypeface, 10);
  if FOverlayFont10Half = nil then
    FOverlayFont10Half := TSkFont.Create(FOverlayTypeface, 10.5);
  if FOverlayFont12 = nil then
    FOverlayFont12 := TSkFont.Create(FOverlayTypeface, 12);
  if FOverlayFont12Half = nil then
    FOverlayFont12Half := TSkFont.Create(FOverlayTypeface, 12.5);
  if FOverlayFont13 = nil then
    FOverlayFont13 := TSkFont.Create(FOverlayTypeface, 13);
  if FOverlayFont30 = nil then
    FOverlayFont30 := TSkFont.Create(FOverlayTypeface, 30);
end;

procedure TSkiaCatlingCommando3D.DrawHUD(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);
var
  TB: TPowderToolbar;
  I, HoverID: Integer;
  Btn: TPowderButton;
  Paint: ISkPaint;
  Font, SmallFont, MatFont: ISkFont;
  SelMat: TMaterialType;
  BR: Integer;
  MX, MY: Single;
  Txt, DockLabel: string;
  TW: Single;
  SideRight: Boolean;
  ModeL: TSandboxMode;
  GP: Integer;
  InfoRect, SwatchRect, CaptionRect: TRectF;
  BrushMinusRect, BrushPlusRect: TRectF;
  IcoR: TRectF;
  SwatchColor: TAlphaColor;
  SelTool: Boolean;
  ChargeL: Integer;
  DigActive: Boolean;   // Dig button highlight state
  LastPathText: string;
  CU: TSbxUnit;
  { Selected player HP stack of the bottom viewport corner opposite the
    docked sidebar: the anchor column of the stack plus the loop vars, the
    running stack geometry and the normalized health fraction of a row. }
  U2: TSbxUnit;
  HPShown: Integer;
  { True selection total of the game layer (the stack itself draws at most
    12 bars - the header reports the real count and the "+N more" line the
    difference). }
  SelTotal: Integer;
  HPCornerLeft: Single;
  HPTop, HPBottom, HPFrac: Single;
  HPRect: TRectF;
  { Operational state of the own ROCKET SILO - greys the Mortar button + the
      sbmMortar mode button out and feeds the status hint "SILO LOST" while
      the silo is destroyed. }
  SiloOK: Boolean;
  { Bottom-centre unit command bar: the layout, the armed pick-mode button
    id and the selected-kind bitmask published for the main thread. }
  CmdL: TCmdBarLayout;
  CmdPick: Integer;
  CmdSelKinds: Integer;
  CmdBtn: TCmdBarButton;
  { Placed-prop selection summary of this frame (published mirrors). }
  PropSel: Integer;
  PropDamaged: Boolean;
  PropLabel: string;
begin
  FParamLock.Acquire;
  try
    SelMat := FSelectedMaterial;
    BR := FBrushRadius;
    MX := FMousePos.X;
    MY := FMousePos.Y;
    SideRight := FSidebarRight;
    ModeL := FMode;
    GP := FGridPreset;
    SelTool := FSelectTool;
    ChargeL := FMortarCharge;
    CmdPick := FCmdBarPick;
    { The selected-kind bitmask (1 catling, 2 tank, 4 heli) mirrors the
      live selection for the main-thread hit test of the command bar. }
    CmdSelKinds := FGame.SelectedKinds;
    FSharedSelKinds := CmdSelKinds;
    { Prop selection summary for the main-thread command bar: the caption
      names the single selected prop with its HP or counts the selection,
      the repair flag lights when any selected entry is damaged. }
    PropSel := 0;
    PropDamaged := False;
    PropLabel := '';
    for I := 0 to High(FPlacedProps) do
      if FPlacedProps[I].Alive and FPlacedProps[I].Selected then
      begin
        Inc(PropSel);
        if FPlacedProps[I].HP < FPlacedProps[I].MaxHP then
          PropDamaged := True;
        if PropSel = 1 then
          PropLabel := format('%s  HP %d/%d', [FPlacedProps[I].LabelName, Round(FPlacedProps[I].HP), Round(FPlacedProps[I].MaxHP)]);
      end;
    if PropSel > 1 then
      PropLabel := format('%d props', [PropSel]);
    FSharedPropSelCount := PropSel;
    FSharedPropSelLabel := PropLabel;
    FSharedPropSelRepair := PropDamaged;
    { The Dig button glows while the dig TOOL target mode is the active mode
      (waiting for the click / drag) or while any selected catling is
      actively digging right now. }
    DigActive := (ModeL = sbmDig) or FGame.AnySelectedCatlingDigging;
  finally
    FParamLock.Release;
  end;
  // Status feedback: was the last move order routed or not?
  if FGame.LastPathFound then
    LastPathText := format('last path %d wp', [FGame.LastPathLen])
  else
    LastPathText := 'no path';
  { Own rocket silo state (worker thread - the HUD and the pending mode gate
      share it; DrawGameOverlay is drawn on this thread, the mouse-side
      clicks only set pending flags that the worker checks inside
      ApplyPendingGameActions). }
  SiloOK := FGame.SiloIntact(0);
  HoverID := HitTestToolbar(MX, MY, ViewW, ViewH);

  EnsureOverlayCache;
  Font := FOverlayFont12;
  SmallFont := FOverlayFont9;
  MatFont := FOverlayFont12Half;
  Paint := FOverlayPaint;
  Paint.Style := TSkPaintStyle.Fill;

  // ---- Info panel (shifts right when sidebar is docked left) -----------------
  { The banner is hidden unless the Settings toggle turned it on: nothing
    of it is drawn, and the control lines below keep writing into a local
    Txt that is simply never shown. }
  InfoRect := ComputeInfoRect(ViewW, ViewH, SideRight);
  if FShowInfoPanel then
  begin
    Paint.Color := $C0101420;
    ACanvas.DrawRoundRect(InfoRect, 6, 6, Paint);
    Paint.Color := TAlphaColors.White;
    ACanvas.DrawSimpleText(format('Catling Command | Skia + OpenGL 4.3 | 3D Falling Sand %dx%dx%d | %d FPS', [FGridX, FGridY, FGridZ, GetRealFPS]), InfoRect.Left + 8, 24, Font, Paint);
  end;
  Paint.Color := $FFB8C4D8;
  case ModeL of
    sbmBuild:
      begin
      // The status line also reports how many units are selected and
      // whether the last move order found an A* path (and its length).
        if SelTool then
        begin
          if FGame.AnySelectedCatlingDigging then
            Txt := format('SELECT/SHOOT | DIGGING | sel %d | %s | You %d / AI %d', [FGame.SelectedCount, LastPathText, FGame.PlayerUnitCount, FGame.EnemyUnitCount])
          else
            Txt := format('SELECT/SHOOT | sel %d | %s | You %d / AI %d', [FGame.SelectedCount, LastPathText, FGame.PlayerUnitCount, FGame.EnemyUnitCount]);
        end
        else
          Txt := format('%s brush %d | sel %d | %s | Shift+LMB select | RMB order | You %d / AI %d', [GetMaterialName(SelMat), BR, FGame.SelectedCount, LastPathText, FGame.PlayerUnitCount, FGame.EnemyUnitCount]);
      end;
    sbmMortar:
      begin
      { The ROCKET SILO gates the mortar - the mortar button / mode stay locked
        (greyed out, see the button painters) and the status line clearly
        says "SILO LOST" while the own silo is destroyed; a Reset / new
        arena rebuilds it. }
        if SiloOK then
          Txt := format('MORTAR | charge: %s | LMB fire | silo OK | You %d / AI %d', [CHARGE_CAPTIONS[ChargeL], FGame.PlayerUnitCount, FGame.EnemyUnitCount])
        else
          Txt := format('MORTAR | charge: %s | SILO LOST - rebuild the silo! | You %d / AI %d', [CHARGE_CAPTIONS[ChargeL], FGame.PlayerUnitCount, FGame.EnemyUnitCount]);
      end;
    sbmHeli:
      begin
      // the heli is always available - the respawn does not depend on
      // a standing heli pad module.
        if FGame.Heli.Alive then
          Txt := format('HELI | WASD fly Q/E up-down P/O throttle R rockets | HP %d/%d', [FGame.Heli.HP, FGame.Heli.MaxHP])
        else
          Txt := 'HELI DOWN - respawning at base...';
      end;
    sbmDig:
      begin
      { The DIG TOOL target mode - a short left click orders a hide hole, a left
        drag orders a tunnel from start to end; Esc or a right click
        cancels the mode without an order. }
        Txt := format('DIG TOOL | LMB click = hide hole | LMB drag = tunnel | sel %d catlings | Esc / RMB cancel', [FGame.SelectedCount]);
      end;
  else
    begin
    // Only Build: enemy AI, spawns and fire are completely off
      Txt := 'ONLY BUILD | no AI, no spawns, no shelling | build + physics | F1-F4 mode';
    end;
  end;
  { Direct-control status line replaces the mode line while a unit is taken
      over - the player sees WHICH unit they steer plus the BURIED warning
      of a stuck tank. }
  if FGame.ControlledUnitIdx >= 0 then
  begin
    CU := FGame.ControlledUnit;
    if CU <> nil then
    begin
      if (CU.Kind = sukTank) and CU.Buried then
        Txt := format('CONTROL %s | BURIED - catlings must dig it free! | HP %d/%d', [TSbxUnit.KindName(CU.Kind), Round(CU.HP), Round(CU.MaxHP)])
      else if CU.Kind = sukSoldier then
        Txt := format('CONTROL Catling | WASD walk | LMB laser | RMB/E/G dig | V freak-out/vomit', [])
      else if CU.Kind = sukTank then
        Txt := 'CONTROL Tank | WASD drive | mouse = turret | LMB cannon'
      else
        Txt := 'CONTROL Heli | WASD fly | Q/E down-up | LMB laser';
      if FShowInfoPanel then
      begin
        Paint.Color := $FF7FE0FF;
        ACanvas.DrawSimpleText(Txt, InfoRect.Left + 8, 45, SmallFont, Paint);
        Paint.Color := $FFB8C4D8;
      end
    end
    else if FShowInfoPanel then
      ACanvas.DrawSimpleText(Txt, InfoRect.Left + 8, 45, SmallFont, Paint);
  end
  else if FShowInfoPanel then
    ACanvas.DrawSimpleText(Txt, InfoRect.Left + 8, 45, SmallFont, Paint);
  { Brief OpenRA import status (shown for a few seconds after a click or
    the worker load): a small centred card near the top of the viewport. }
  Txt := '';
  FParamLock.Acquire;
  try
    if (FOpenRAStatusFrames > 0) and (FOpenRAStatus <> '') then
    begin
      Txt := FOpenRAStatus;
      Dec(FOpenRAStatusFrames);
    end;
  finally
    FParamLock.Release;
  end;
  if Txt <> '' then
  begin
    TW := Font.MeasureText(Txt);
    Paint.Style := TSkPaintStyle.Fill;
    Paint.Color := $D8101420;
    ACanvas.DrawRoundRect(RectF((ViewW - TW) * 0.5 - 12, 52, (ViewW + TW) * 0.5 + 12, 74), 5, 5, Paint);
    Paint.Color := $FFE6C87A;
    ACanvas.DrawSimpleText(Txt, (ViewW - TW) * 0.5, 68, SmallFont, Paint);
  end;

  // ---- Vertical sidebar -------------------------------------------------------
  TB := ComputeToolbar(ViewW, ViewH);
  if TB.Count = 0 then
    Exit;

  Paint.Color := $E80B0E18;
  ACanvas.DrawRoundRect(TB.BarRect, 8, 8, Paint);
  { PageControl: the shared tab strip, then the active page content. The
    Play rows below are the existing controls; the Settings rows draw
    their own toggles / values. }
  DrawPageTabs(ACanvas, ViewW, ViewH);
  if TB.Page = 2 then
  begin
    DrawBuildPage(ACanvas, ViewW, ViewH);
    Exit;
  end;
  if TB.Page = 1 then
  begin
    DrawSettingsPage(ACanvas, ViewW, ViewH);
    Exit;   // the Play controls stay hidden on the Settings page
  end;

  { The shared frame around the mortar button + the charge row marks them as
    ONE group; the frame takes the warm tone of the selected charge
    (slightly dimmed so the buttons stay dominant). }
  if TB.GroupRect.Width > 0 then
  begin
    Paint.Style := TSkPaintStyle.Stroke;
    Paint.StrokeWidth := 1.4;
    Paint.Color := $A06A5030;
    ACanvas.DrawRoundRect(TB.GroupRect, 5, 5, Paint);
    Paint.Style := TSkPaintStyle.Fill;
  end;

  { ---- SELECTED PLAYER HP STACK (bottom corner opposite the sidebar) -----
    Compact semi-transparent health bars of the CURRENTLY SELECTED PLAYER
    units only (U2.Selected and not U2.IsEnemy), stacked in the bottom
    viewport corner on the side AWAY from the docked sidebar - never over
    the sidebar controls and never over the top-corner minimap. Enemy
    units never appear (their state stays readable through the diegetic
    damage wear of the SDF hulls). Every bar shows the kind tag, the
    live / spawn voxel counts and a green -> amber -> red fill. }
  if SideRight then
    HPCornerLeft := 10.0
  else
    HPCornerLeft := ViewW - 154.0;
  if HPCornerLeft < 10.0 then
    HPCornerLeft := 10.0;
  HPBottom := ViewH - 10.0;
  HPTop := HPBottom;
  HPShown := 0;
  SelTotal := FGame.SelectedCount;
  for I := 0 to FGame.UnitCount - 1 do
  begin
    U2 := FGame.Units[I];
    if U2.Dying or U2.IsEnemy or (not U2.Selected) then
      Continue;
    { the stack never grows past the first 12 bars - the header reports the
      TRUE selection total and the "+N more" line the difference }
    if HPShown >= 12 then
      Break;
    Inc(HPShown);
    HPTop := HPTop - 15.0;
    HPRect := RectF(HPCornerLeft, HPTop, HPCornerLeft + 144.0, HPTop + 12.0);
    { semi-transparent card background of one stack row - the 3D field
      stays faintly visible through the stack }
    Paint.Style := TSkPaintStyle.Fill;
    Paint.Color := $78101622;
    ACanvas.DrawRoundRect(HPRect, 3, 3, Paint);
    { fill: green while healthy, amber past half, red near death (the
      $B8 alpha keeps the bar readable yet translucent). The fraction
      rides the continuous health pool - the bar drains smoothly with
      every single hit. }
    if U2.MaxHP > 0 then
      HPFrac := U2.HP / U2.MaxHP
    else
      HPFrac := 0;
    if HPFrac > 0.999 then
      HPFrac := 0.999;
    if HPFrac > 0.55 then
      Paint.Color := $B83CD96A
    else if HPFrac > 0.25 then
      Paint.Color := $B8E8C860
    else
      Paint.Color := $B8FF5040;
    ACanvas.DrawRect(RectF(HPRect.Left + 1, HPRect.Top + 1, HPRect.Left + 1 + (HPRect.Width - 2) * HPFrac, HPRect.Bottom - 1), Paint);
    { kind tag + health points over the fill }
    Paint.Color := $DCE6ECF5;
    Txt := format('%s %d/%d', [TSbxUnit.KindName(U2.Kind), Round(U2.HP), Round(U2.MaxHP)]);
    ACanvas.DrawSimpleText(Txt, HPRect.Left + 5, HPRect.Top + HPRect.Height - 2.0, SmallFont, Paint);
  end;
  if HPShown > 0 then
  begin
    { section header above the stack: the TRUE total of the selection (the
      stack below draws at most 12 individual bars) }
    Paint.Style := TSkPaintStyle.Fill;
    Paint.Color := $DCB8C4D8;
    ACanvas.DrawSimpleText(format('SELECTED %d', [SelTotal]), HPCornerLeft + 8, HPTop - 4.0, SmallFont, Paint);
    { compact overflow line: everything beyond the 12 drawn bars }
    if SelTotal > 12 then
      ACanvas.DrawSimpleText(format('+%d more', [SelTotal - 12]), HPCornerLeft + 8, HPTop - 16.0, SmallFont, Paint);
  end;
  Paint.Style := TSkPaintStyle.Fill;

  BrushMinusRect := RectF(0, 0, 0, 0);
  BrushPlusRect := RectF(0, 0, 0, 0);

  for I := 0 to TB.Count - 1 do
  begin
    Btn := TB.Buttons[I];
    case Btn.Kind of
      TPowderButtonKind.bkDock:
        begin
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FF232C3C;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          if Btn.ID = HoverID then
          begin
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.5;
            Paint.Color := $A0FFFFFF;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          end;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FFE6ECF5;
          if SideRight then
            DockLabel := '<< Dock Left'
          else
            DockLabel := 'Dock Right >>';
          TW := SmallFont.MeasureText(DockLabel);
          ACanvas.DrawSimpleText(DockLabel, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
        end;

      TPowderButtonKind.bkMaterial:
        begin
        // Card background
          if MATERIAL_BUTTONS[Btn.ID].Mat = SelMat then
          begin
            Paint.Style := TSkPaintStyle.Fill;
            Paint.Color := $FF26334A;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.5;
            Paint.Color := $FFE0E8F5;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          end
          else
          begin
            Paint.Style := TSkPaintStyle.Fill;
            Paint.Color := $FF18202E;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            if Btn.ID = HoverID then
            begin
              Paint.Style := TSkPaintStyle.Stroke;
              Paint.StrokeWidth := 1.2;
              Paint.Color := $80FFFFFF;
              ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            end;
          end;

        // Swatch (14x14 rounded square, left side of card)
          SwatchRect := RectF(Btn.Rect.Left + 6, Btn.Rect.Top + (Btn.Rect.Height - 14) / 2, Btn.Rect.Left + 20, Btn.Rect.Top + (Btn.Rect.Height + 14) / 2);
          SwatchColor := MATERIAL_BUTTONS[Btn.ID].Swatch;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := SwatchColor;
          ACanvas.DrawRoundRect(SwatchRect, 3, 3, Paint);
        // 1px border: darker for light swatches, subtle white for dark
          Paint.Style := TSkPaintStyle.Stroke;
          Paint.StrokeWidth := 1;
          if IsLightColor(SwatchColor) then
            Paint.Color := $C0202830
          else
            Paint.Color := $60FFFFFF;
          ACanvas.DrawRoundRect(SwatchRect, 3, 3, Paint);

        // Full material name, right of swatch
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FFF2F6FC;
          CaptionRect := RectF(SwatchRect.Right + 6, Btn.Rect.Top, Btn.Rect.Right - 4, Btn.Rect.Bottom);
          Txt := GetMaterialName(MATERIAL_BUTTONS[Btn.ID].Mat);
          ACanvas.DrawSimpleText(Txt, CaptionRect.Left, CaptionRect.Top + (CaptionRect.Height + 11) * 0.5 - 1, MatFont, Paint);
        end;

      TPowderButtonKind.bkBrushMinus:
        begin
          BrushMinusRect := Btn.Rect;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FF232C3C;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          if Btn.ID = HoverID then
          begin
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.5;
            Paint.Color := $A0FFFFFF;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          end;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FFE6ECF5;
          TW := MatFont.MeasureText('-');
          ACanvas.DrawSimpleText('-', Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 11) * 0.5, MatFont, Paint);
        end;

      TPowderButtonKind.bkBrushPlus:
        begin
          BrushPlusRect := Btn.Rect;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FF232C3C;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          if Btn.ID = HoverID then
          begin
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.5;
            Paint.Color := $A0FFFFFF;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          end;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FFE6ECF5;
          TW := MatFont.MeasureText('+');
          ACanvas.DrawSimpleText('+', Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 11) * 0.5, MatFont, Paint);
        end;

      TPowderButtonKind.bkReset:
        begin
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FF232C3C;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          if Btn.ID = HoverID then
          begin
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.5;
            Paint.Color := $A0FFFFFF;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          end;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FFE6ECF5;
          TW := MatFont.MeasureText('Reset Level');
          ACanvas.DrawSimpleText('Reset Level', Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 11) * 0.5, MatFont, Paint);
        end;

      TPowderButtonKind.bkWorld:
        begin
        // world combo row: [-] / active size label / [+], all in the
        // same dark card style as the brush row. The middle field opens the
        // dropdown list (DrawWorldCombo renders it over the play field).
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FF232C3C;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          if Btn.ID = HoverID then
          begin
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.5;
            Paint.Color := $A0FFFFFF;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          end;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FFE6ECF5;
          if Btn.ID = BTN_WORLD_FIRST then
            Txt := '-'
          else if Btn.ID = BTN_WORLD_FIRST + 1 then
            Txt := '+'
          else
          begin
          // closed combo: active size + a small dropdown arrow
            Txt := WORLD_CAPTIONS[GP];
            TW := SmallFont.MeasureText(Txt);
            ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW - 10) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.2;
            Paint.Color := $FFE6ECF5;
          // small triangle pointing down
            ACanvas.DrawLine(PointF(Btn.Rect.Right - 14, Btn.Rect.Top + Btn.Rect.Height * 0.4), PointF(Btn.Rect.Right - 10, Btn.Rect.Top + Btn.Rect.Height * 0.4), Paint);
            ACanvas.DrawLine(PointF(Btn.Rect.Right - 10, Btn.Rect.Top + Btn.Rect.Height * 0.4), PointF(Btn.Rect.Right - 12, Btn.Rect.Top + Btn.Rect.Height * 0.6), Paint);
            ACanvas.DrawLine(PointF(Btn.Rect.Right - 12, Btn.Rect.Top + Btn.Rect.Height * 0.6), PointF(Btn.Rect.Right - 14, Btn.Rect.Top + Btn.Rect.Height * 0.4), Paint);
            Paint.Style := TSkPaintStyle.Fill;
            Txt := ''; // drawn the label already - skip the shared text output
          end;
          if Txt <> '' then
          begin
            TW := MatFont.MeasureText(Txt);
            ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 11) * 0.5, MatFont, Paint);
          end;
        end;

      TPowderButtonKind.bkSelect:
        begin
        // combined Select / Shoot command tool (toggle). Active = highlighted
        // like the selected material.
          Paint.Style := TSkPaintStyle.Fill;
          if SelTool then
          begin
            Paint.Color := $FF26334A;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.5;
            Paint.Color := $FFE0E8F5;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          end
          else
          begin
            Paint.Color := $FF232C3C;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            if Btn.ID = HoverID then
            begin
              Paint.Style := TSkPaintStyle.Stroke;
              Paint.StrokeWidth := 1.5;
              Paint.Color := $A0FFFFFF;
              ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            end;
          end;
        // drawn icon: small selection square with a crosshair inside
          IcoR := RectF(Btn.Rect.Left + 7, Btn.Rect.Top + (Btn.Rect.Height - 13) * 0.5, Btn.Rect.Left + 20, Btn.Rect.Top + (Btn.Rect.Height + 13) * 0.5);
          Paint.Style := TSkPaintStyle.Stroke;
          Paint.StrokeWidth := 1.5;
          Paint.Color := $FF7FE0FF;
          ACanvas.DrawRect(IcoR, Paint);
        // crosshair through the icon centre (gaps around the centre dot)
          ACanvas.DrawLine(PointF(IcoR.Left, IcoR.CenterPoint.Y), PointF(IcoR.Left + 4, IcoR.CenterPoint.Y), Paint);
          ACanvas.DrawLine(PointF(IcoR.Right - 4, IcoR.CenterPoint.Y), PointF(IcoR.Right, IcoR.CenterPoint.Y), Paint);
          ACanvas.DrawLine(PointF(IcoR.CenterPoint.X, IcoR.Top), PointF(IcoR.CenterPoint.X, IcoR.Top + 4), Paint);
          ACanvas.DrawLine(PointF(IcoR.CenterPoint.X, IcoR.Bottom - 4), PointF(IcoR.CenterPoint.X, IcoR.Bottom), Paint);
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FF7FE0FF;
          ACanvas.DrawCircle(IcoR.CenterPoint, 1.6, Paint);
        // label
          Paint.Color := $FFE6ECF5;
          Txt := 'Select';
          TW := MatFont.MeasureText(Txt);
          ACanvas.DrawSimpleText(Txt, IcoR.Right + 8, Btn.Rect.Top + (Btn.Rect.Height + 11) * 0.5, MatFont, Paint);
        end;

      TPowderButtonKind.bkDig:
        begin
        { The compact "Dig" button beside Select - a small shovel glyph plus the
          label. Highlighted while the dig order is armed (waiting for the
          field click) or while selected catlings are actively digging. Same
          dark card style, just narrower. }
          Paint.Style := TSkPaintStyle.Fill;
          if DigActive then
          begin
            Paint.Color := $FF26334A;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.5;
            Paint.Color := $FFE0E8F5;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          end
          else
          begin
            Paint.Color := $FF232C3C;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            if Btn.ID = HoverID then
            begin
              Paint.Style := TSkPaintStyle.Stroke;
              Paint.StrokeWidth := 1.5;
              Paint.Color := $A0FFFFFF;
              ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            end;
          end;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FFE8B050;
        { small shovel glyph: handle line + blade triangle }
          IcoR := RectF(Btn.Rect.Left + 4, Btn.Rect.Top + (Btn.Rect.Height - 11) * 0.5, Btn.Rect.Left + 14, Btn.Rect.Top + (Btn.Rect.Height + 11) * 0.5);
          Paint.Style := TSkPaintStyle.Stroke;
          Paint.StrokeWidth := 1.4;
          ACanvas.DrawLine(PointF(IcoR.Left + 2, IcoR.Bottom - 2), PointF(IcoR.Right - 2, IcoR.Top + 2), Paint);
          Paint.Style := TSkPaintStyle.Fill;
          ACanvas.DrawCircle(PointF(IcoR.Right - 2, IcoR.Top + 2), 2.0, Paint);
          Paint.Color := $FFE6ECF5;
          Txt := 'Dig';
          TW := SmallFont.MeasureText(Txt);
          ACanvas.DrawSimpleText(Txt, IcoR.Right + 3, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
          Paint.Style := TSkPaintStyle.Fill;
        end;

      TPowderButtonKind.bkCharge:
        begin
        // mortar charge cell; the selected charge is highlighted
          Paint.Style := TSkPaintStyle.Fill;
          if Btn.ID - BTN_CHARGE_FIRST = ChargeL then
          begin
            Paint.Color := $FF26334A;
            ACanvas.DrawRoundRect(Btn.Rect, 3, 3, Paint);
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.4;
            Paint.Color := $FFE0E8F5;
            ACanvas.DrawRoundRect(Btn.Rect, 3, 3, Paint);
          end
          else
          begin
            Paint.Color := $FF232C3C;
            ACanvas.DrawRoundRect(Btn.Rect, 3, 3, Paint);
            if Btn.ID = HoverID then
            begin
              Paint.Style := TSkPaintStyle.Stroke;
              Paint.StrokeWidth := 1.2;
              Paint.Color := $80FFFFFF;
              ACanvas.DrawRoundRect(Btn.Rect, 3, 3, Paint);
            end;
          end;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FFE6ECF5;
          Txt := CHARGE_CAPTIONS[Btn.ID - BTN_CHARGE_FIRST];
          TW := SmallFont.MeasureText(Txt);
          ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
        end;

      TPowderButtonKind.bkMode:
        begin
        { The MORTAR mode button is LOCKED while the own rocket silo is destroyed -
          it is greyed out (dimmed card, no hover highlight) and
          ApplyPendingGameActions rejects entering sbmMortar anyway; the
          status line shows "SILO LOST". }
          if (Btn.ID - BTN_MODE_FIRST = Ord(sbmMortar)) and (not SiloOK) then
          begin
            Paint.Style := TSkPaintStyle.Fill;
            Paint.Color := $FF161A22;   // dimmed "locked" card
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            Paint.Color := $FF5A6270;   // dimmed text
            Txt := MODE_CAPTIONS[Btn.ID - BTN_MODE_FIRST];
            TW := SmallFont.MeasureText(Txt);
            ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
          end
          else
          begin
            Paint.Style := TSkPaintStyle.Fill;
            if Btn.ID - BTN_MODE_FIRST = Ord(ModeL) then
            begin
            // active mode: highlighted like the selected material
              Paint.Color := $FF26334A;
              ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
              Paint.Style := TSkPaintStyle.Stroke;
              Paint.StrokeWidth := 1.5;
              Paint.Color := $FFE0E8F5;
              ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            end
            else
            begin
              Paint.Color := $FF232C3C;
              ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
              if Btn.ID = HoverID then
              begin
                Paint.Style := TSkPaintStyle.Stroke;
                Paint.StrokeWidth := 1.5;
                Paint.Color := $A0FFFFFF;
                ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
              end;
            end;
            Paint.Style := TSkPaintStyle.Fill;
            Paint.Color := $FFE6ECF5;
            Txt := MODE_CAPTIONS[Btn.ID - BTN_MODE_FIRST];
            TW := SmallFont.MeasureText(Txt);
            ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
          end;
        end;

      TPowderButtonKind.bkSpawn:
        begin
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FF232C3C;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          if Btn.ID = HoverID then
          begin
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.5;
            Paint.Color := $A0FFFFFF;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          end;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FFE6ECF5;
          if Btn.ID = BTN_SPAWN_TANK then
            Txt := 'Tank +'
          else if Btn.ID = BTN_SPAWN_HELI then
            Txt := 'Heli +'       // the heli spawn button
          else
            Txt := 'Catling +';   // the infantry (catling) spawn button
          TW := SmallFont.MeasureText(Txt);
          ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
        end;

      TPowderButtonKind.bkUnitControl:
        begin
        { "Unit Control" - the group header above the spawn row. The warm
          cyan fill marks the unit cluster; a bright frame shows while the
          selection tool is active. }
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FF2A6B7A;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          if FSelectTool or (Btn.ID = HoverID) then
          begin
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.6;
            if FSelectTool then
              Paint.Color := $FFE0F0FF   // selection tool active: bright frame
            else
              Paint.Color := $A0FFFFFF;  // hover: soft white
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          end;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FFF2F6FC;      // light text reads on the dark cyan fill
          Txt := 'Unit Control';
          TW := SmallFont.MeasureText(Txt);
          ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
        end;

      TPowderButtonKind.bkMortarGroup:
        begin
        { The mortar cap of the charge group - it carries the warm, ~18%
          brightened colour of the SELECTED charge so both visibly belong
          together, with a bright border while Mortar mode is the active
          mode. While the own ROCKET SILO is destroyed the button is LOCKED
          - greyed out with the status hint "SILO LOST" instead of the
          caption, and the click cannot arm the mortar mode (the pending
          mode is rejected by ApplyPendingGameActions). A Reset / new arena
          rebuilds the silo and re-enables it. }
          if not SiloOK then
          begin
            Paint.Style := TSkPaintStyle.Fill;
            Paint.Color := $FF161A22;   // dimmed "locked" card
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            Paint.Color := $FF5A6270;   // dimmed hint text
            Txt := 'SILO LOST';
            TW := SmallFont.MeasureText(Txt);
            ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
          end
          else
          begin
            Paint.Style := TSkPaintStyle.Fill;
            Paint.Color := ChargeBaseColor;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            if (ModeL = sbmMortar) or (Btn.ID = HoverID) then
            begin
              Paint.Style := TSkPaintStyle.Stroke;
              Paint.StrokeWidth := 1.6;
              if ModeL = sbmMortar then
                Paint.Color := $FFE0E8F5   // active mortar mode: bright frame
              else
                Paint.Color := $A0FFFFFF;  // hover: soft white
              ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            end;
            Paint.Style := TSkPaintStyle.Fill;
            Paint.Color := $FF10141C;      // dark text stays readable on it
            Txt := 'Mortar';
            TW := SmallFont.MeasureText(Txt);
            ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
          end;
        end;

      TPowderButtonKind.bkControl:
        begin
        { "Control" - takes over the selected unit (hotkey F). Highlighted while a
          unit is directly controlled. }
          Paint.Style := TSkPaintStyle.Fill;
          if FGame.ControlledUnitIdx >= 0 then
          begin
            Paint.Color := $FF26334A;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.5;
            Paint.Color := $FFE0E8F5;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          end
          else
          begin
            Paint.Color := $FF232C3C;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            if Btn.ID = HoverID then
            begin
              Paint.Style := TSkPaintStyle.Stroke;
              Paint.StrokeWidth := 1.5;
              Paint.Color := $A0FFFFFF;
              ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
            end;
          end;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FFE6ECF5;
          Txt := 'Control (F)';
          TW := SmallFont.MeasureText(Txt);
          ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
        end;

      TPowderButtonKind.bkOpenRA:
        begin
        { "Load OpenRA Map" - the dark button card with light centred
          text; the rect width already fits the measured caption (see
          ComputeToolbar). }
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FF232C3C;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          if Btn.ID = HoverID then
          begin
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.5;
            Paint.Color := $A0FFFFFF;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          end;
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FFE6ECF5;
          Txt := 'Load OpenRA Map';
          TW := SmallFont.MeasureText(Txt);
          ACanvas.DrawSimpleText(Txt, Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5, Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5, SmallFont, Paint);
        end;
    end;
  end;

  // Brush label centered between - and +
  if (BrushMinusRect.Width > 0) and (BrushPlusRect.Width > 0) then
  begin
    Txt := format('Brush: %d', [BR]);
    TW := MatFont.MeasureText(Txt);
    Paint.Style := TSkPaintStyle.Fill;
    Paint.Color := TAlphaColors.White;
    ACanvas.DrawSimpleText(Txt, BrushMinusRect.Right + (BrushPlusRect.Left - BrushMinusRect.Right - TW) * 0.5, BrushMinusRect.Top + (BrushMinusRect.Height + 11) * 0.5, MatFont, Paint);
  end;

  // ---- bottom-centre unit command bar --------------------------------------
  // Visible while at least one own unit is selected, while a Build-tab
  // prop placement is armed, or while placed props are selected; hidden
  // completely otherwise.
  { RenderFrame computed this frame's layout under the param lock; the
    main-thread hit test derives the identical rects from FSharedSelKinds. }
  CmdL := FFrameCmdBar;
  if CmdL.Count > 0 then
  begin
    { rounded dark background (alpha ~208 keeps the 3D field faintly
      visible) with a subtle light border, matching the sidebar theme }
    Paint.Style := TSkPaintStyle.Fill;
    Paint.Color := $D01A2030;
    ACanvas.DrawRoundRect(CmdL.BarRect, 8, 8, Paint);
    Paint.Style := TSkPaintStyle.Stroke;
    Paint.StrokeWidth := 1.2;
    Paint.Color := $60FFFFFF;
    ACanvas.DrawRoundRect(CmdL.BarRect, 8, 8, Paint);
    Paint.Style := TSkPaintStyle.Fill;
    { prop bar caption above the buttons: the active placement label or the
      selected-prop summary (the plain unit bar carries no caption) }
    if CmdL.LabelTxt <> '' then
    begin
      Paint.Color := $FFE6C87A;
      TW := SmallFont.MeasureText(CmdL.LabelTxt);
      ACanvas.DrawSimpleText(CmdL.LabelTxt, CmdL.BarRect.Left + (CmdL.BarRect.Width - TW) * 0.5, CmdL.BarRect.Top - 3.0, SmallFont, Paint);
    end;
    for I := 0 to CmdL.Count - 1 do
    begin
      CmdBtn := CmdL.Buttons[I];
      { rounded button card }
      Paint.Style := TSkPaintStyle.Fill;
      Paint.Color := $C8232C3C;
      ACanvas.DrawRoundRect(CmdBtn.Rect, 4, 4, Paint);
      Paint.Style := TSkPaintStyle.Stroke;
      Paint.StrokeWidth := 1.2;
      { hover frame while the cursor rests on the button }
      if CmdBtn.Rect.Contains(PointF(MX, MY)) then
      begin
        Paint.Color := $80FFFFFF;
        ACanvas.DrawRoundRect(CmdBtn.Rect, 4, 4, Paint);
      end;
      { armed pick-mode button: the accent border + accent caption mark
        the active pick (Move / Dig / Tunnel / Trap / Mortar / Attack /
        Acid) until the next field click issues it }
      if CmdBtn.ID = CmdPick then
      begin
        Paint.StrokeWidth := 1.6;
        Paint.Color := $FF7FE0FF;
        ACanvas.DrawRoundRect(CmdBtn.Rect, 4, 4, Paint);
      end;
      { crisp centred caption (the small font fits the shrunk button width
        of narrow viewports); a dimmed action greys out }
      Paint.Style := TSkPaintStyle.Fill;
      if CmdBtn.ID = CmdPick then
        Paint.Color := $FF7FE0FF
      else if CmdBtn.Dim then
        Paint.Color := $FF7A8698
      else
        Paint.Color := $FFE6ECF5;
      TW := SmallFont.MeasureText(CmdBtn.Caption);
      ACanvas.DrawSimpleText(CmdBtn.Caption, CmdBtn.Rect.Left + (CmdBtn.Rect.Width - TW) * 0.5, CmdBtn.Rect.Top + (CmdBtn.Rect.Height + 9) * 0.5, SmallFont, Paint);
    end;
  end;
end;
{ =============================================================================
  RENDER EFFECT (worker thread)
============================================================================= }

procedure TSkiaCatlingCommando3D.RenderEffect(const ACanvas: ISkCanvas; const ADest: TRectF; const ATime: Double);
var
  ViewW, ViewH, SimW, SimH: Integer;
  ImgInfo: TSkImageInfo;
  GPUImg: ISkImage;
  Typeface: ISkTypeface;
  Font: ISkFont;
  Paint: ISkPaint;
  Delta: Double;
  Ticks: Integer;
  CapLocal: Integer;
  Throttled: Boolean;
  ResIdx: Integer;
  ResScale: Single;
begin
  ViewW := Round(ADest.Width);
  ViewH := Round(ADest.Height);
  if (ViewW <= 0) or (ViewH <= 0) then
    Exit;
  if not Active then
  begin
    inherited RenderEffect(ACanvas, ADest, ATime);
    Exit;
  end;
  { FPS cap of the Settings tab: while the next slot of the selected rate
    (30/45/60/90/120/240) has not opened yet only the GPU dispatch is
    throttled - the LAST valid frame is still composited onto the canvas
    together with the HUD. Returning early without blitting would leave
    the swap surface uninitialized and flash white / black at 30/45 FPS. }
  FParamLock.Acquire;
  CapLocal := FSettings.FpsCap;
  FParamLock.Release;
  Throttled := False;
  if CapLocal > 0 then
  begin
    if FRenderLastTime <= 0 then
      FRenderLastTime := ATime;
    if (ATime - FRenderLastTime) < (1.0 / CapLocal) - 0.0005 then
      Throttled := True
    else
      FRenderLastTime := ATime;
  end
  else
    FRenderLastTime := ATime;
  if Throttled and (FPixelBuffer <> nil) and (FViewW > 0) and (FViewH > 0) and InitOffscreenGL then
  begin
    { Throttled slot: re-composite the cached frame so the canvas always
      holds a complete image (the sizes of the last rendered frame are
      kept in FSimLastW / FSimLastH). }
    ACanvas.Clear(TAlphaColors.Black);
    ImgInfo := TSkImageInfo.Create(FSimLastW, FSimLastH, TSkColorType.BGRA8888, TSkAlphaType.Premul);
    GPUImg := TSkImage.MakeFromRaster(ImgInfo, Pointer(FPixelBuffer), FSimLastW * 4);
    if Assigned(GPUImg) then
      ACanvas.DrawImageRect(GPUImg, RectF(0, 0, FSimLastW, FSimLastH), RectF(0, 0, ViewW, ViewH), TSkSamplingOptions.Medium);
    DrawHUD(ACanvas, ViewW, ViewH);
    DrawGameOverlay(ACanvas, ViewW, ViewH);
    Exit;
  end;
  if not InitOffscreenGL then
  begin
    // GL 4.3 not available: draw the error instead of a black box
    ACanvas.Clear($FF1A0000);
    Typeface := TSkTypeface.MakeDefault;
    Font := TSkFont.Create(Typeface, 16);
    Paint := TSkPaint.Create;
    Paint.Color := TAlphaColors.White;
    ACanvas.DrawSimpleText('GL 4.3 Error: ' + FErrorMsg, 20, 40, Font, Paint);
    Exit;
  end;

  { Internal render resolution of the Settings tab: the raymarch, shadow and
    model passes run at the chosen preset (clamped against GL_MAX_TEXTURE_SIZE
    of the offscreen context) instead of the widget size, and the finished
    frame is scaled into the viewport on composite. The camera tan-FOV pair
    follows the target size, and the GPU pick pixel maps the mouse through
    the same Sim/View ratio, so picks stay exact at any preset. The dynamic
    camera-motion scale (0.75x per axis strictly) multiplies on top while the
    orbit / pan / zoom is actively moving, returning to the preset at stand. }
  FParamLock.Acquire;
  ResIdx := FRenderResIndex;
  FParamLock.Release;
  SimW := RENDER_RES_PRESETS[ResIdx][0];
  SimH := RENDER_RES_PRESETS[ResIdx][1];
  if (FGLMaxTexSize > 0) and ((SimW > FGLMaxTexSize) or (SimH > FGLMaxTexSize)) then
  begin
    ResScale := Min(FGLMaxTexSize / SimW, FGLMaxTexSize / SimH);
    SimW := Max(160, Round(SimW * ResScale));
    SimH := Max(120, Round(SimH * ResScale));
  end;
  if FCameraMoving then
  begin
    SimW := Max(160, Round(SimW * CAMERA_MOVE_SCALE));
    SimH := Max(120, Round(SimH * CAMERA_MOVE_SCALE));
  end;
  FSimLastW := SimW;
  FSimLastH := SimH;

  FViewW := ViewW;
  FViewH := ViewH;

  // ---- Fixed-tick accumulator: the cell simulation runs at TICK_HZ, the
  // camera/render rate stays free. Falling behind drops the backlog instead
  // of spiralling into catch-up ticks.
  if FLastFrameTime <= 0 then
    FLastFrameTime := ATime;
  Delta := ATime - FLastFrameTime;
  FLastFrameTime := ATime;
  if Delta < 0 then
    Delta := 0;
  if Delta > 0.5 then
    Delta := 0.5;
  FTickAccum := FTickAccum + Delta;
  Ticks := 0;
  while (FTickAccum >= TICK_INTERVAL) and (Ticks < MAX_TICKS_PER_FRAME) do
  begin
    RunSimulationTick(ATime);
    FTickAccum := FTickAccum - TICK_INTERVAL;
    Inc(Ticks);
  end;
  if Ticks = MAX_TICKS_PER_FRAME then
    FTickAccum := 0;

  RenderFrame(ATime, ViewW, ViewH, SimW, SimH);

  // Compute-thread FPS measurement (like uSkiaGPULiquid)
  if FGPULastTime <= 0 then
    FGPULastTime := ATime;
  Inc(FGPUFrameCount);
  if (ATime - FGPULastTime) >= 1.0 then
  begin
    FGPURealFPS := Round(FGPUFrameCount / (ATime - FGPULastTime));
    FGPUFrameCount := 0;
    FGPULastTime := ATime;
  end;

  // Composite the raymarched frame (zero-copy raster wrap, BGRA8888)
  ACanvas.Clear(TAlphaColors.Black);
  ImgInfo := TSkImageInfo.Create(SimW, SimH, TSkColorType.BGRA8888, TSkAlphaType.Premul);
  GPUImg := TSkImage.MakeFromRaster(ImgInfo, Pointer(FPixelBuffer), SimW * 4);
  if Assigned(GPUImg) then
    ACanvas.DrawImageRect(GPUImg, RectF(0, 0, SimW, SimH), RectF(0, 0, ViewW, ViewH), TSkSamplingOptions.Medium);

  // Built-in Skia HUD: material toolbar, brush + info panel
  DrawHUD(ACanvas, ViewW, ViewH);
  // Sandbox battle overlay: minimap, selection, units, cockpit + radar
  DrawGameOverlay(ACanvas, ViewW, ViewH);
end;
{ =============================================================================
  MOUSE INPUT (main thread; shared state is guarded by FParamLock)
============================================================================= }

procedure TSkiaCatlingCommando3D.MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Single);
var
  ID: Integer;
  TB: TPowderToolbar;
  InfoRect: TRectF;
  Side: Boolean;
  OverUI, ShouldFocus: Boolean;
  MM: TRectF;
  ModeL: TSandboxMode;
  MX, MZ: Integer;
  CmdL: TCmdBarLayout;
begin
  inherited;
  ShouldFocus := False;
  FParamLock.Acquire;
  try
    FMousePos := PointF(X, Y);
    ModeL := FMode;
    if Button = TMouseButton.mbLeft then
    begin
      Side := FSidebarRight;
      TB := ComputeToolbar(Width, Height);
      InfoRect := ComputeInfoRect(Width, Height, Side);
      if (ModeL = sbmHeli) or (FSharedControlCam = 2) then
        MM := RectF(0, 0, 0, 0)
      else
        MM := MinimapRect(Width, Height);
      if FWorldComboOpen then
      begin
        ID := HitTestWorldCombo(X, Y, Width, Height, -1);
        if ID <> -1 then
        begin
          ToolbarClicked(ID);
          Exit;
        end;
      end;

      { COMMAND BAR: the bar consumes the press before anything field-side
        can react (unit picking, box selection, painting, move orders) - a
        button click never issues a stray order or clears the selection.
        Clicks on the bare bar background are swallowed quietly. }
      CmdL := ComputeCmdBar(Width, Height, FSharedSelKinds);
      if CmdL.Count > 0 then
      begin
        ID := HitTestCmdBar(CmdL, X, Y);
        if (ID = BTN_CMD_MOVE) or (ID = BTN_CMD_DIG) or (ID = BTN_CMD_TUNNEL) or (ID = BTN_CMD_TRAP) or (ID = BTN_CMD_ACID) or (ID = BTN_CMD_MORTAR) or (ID = BTN_CMD_ATTACK) then
        begin
          { pick-mode buttons arm / disarm the pick mode (toggling the same
            button cancels it again) }
          if FCmdBarPick = ID then
            FCmdBarPick := 0
          else
            FCmdBarPick := ID;
          ShouldFocus := True;
        end
        else if ID >= 0 then
        begin
          { immediate-action buttons fire once on the next worker tick }
          FPendingCmdAction := ID;
          ShouldFocus := True;
        end;
        if CmdL.BarRect.Contains(PointF(X, Y)) then
          Exit;   // the whole bar rect swallows the press, button or not
      end;

      OverUI := TB.BarRect.Contains(PointF(X, Y)) or (FShowInfoPanel and InfoRect.Contains(PointF(X, Y))) or ((MM.Width > 0) and MM.Contains(PointF(X, Y)));
      if OverUI then
      begin
        ID := HitTestToolbar(X, Y, Width, Height);
        // world size dropdown open? its rows are hit-tested FIRST
        if FWorldComboOpen then
          ID := HitTestWorldCombo(X, Y, Width, Height, ID);
        if ID >= 0 then
          ToolbarClicked(ID)
        else if (MM.Width > 0) and MM.Contains(PointF(X, Y)) then
        begin
          // Minimap click: move order for the selected units, or pan the
          // camera there when nothing is selected.
          MX := ClampI(Trunc((X - MM.Left) / MM.Width * FGridX), 0, FGridX - 1);
          MZ := ClampI(Trunc((Y - MM.Top) / MM.Height * FGridZ), 0, FGridZ - 1);
          if FSharedSelCount > 0 then
          begin
            FPendingMoveOrder := True;
            FPendingMoveX := MX;
            FPendingMoveZ := MZ;
          end
          else
          begin
            FTargetX := ClampF(FBoxMinX + (MX + 0.5) * VOXEL_WORLD, FBoxMinX + 0.05, FBoxMaxX - 0.05);
            FTargetZ := ClampF(FBoxMinZ + (MZ + 0.5) * VOXEL_WORLD, FBoxMinZ + 0.05, FBoxMaxZ - 0.05);
          end;
        end;
      end
      else
      begin
        // a DIRECTLY CONTROLLED unit consumes the buttons
        // first - LMB fires its weapon, and nothing selects / paints while
        // the chase camera is active. The flags are drained per tick by
        // ControlInputFromKeys.
        if FControlledActive then
        begin
          FPendingControlFire := True;
          ShouldFocus := True;
        end
        else if (FPage = 2) and (FSelectedPropPath <> '') then
        begin
          { PROP PLACEMENT owns the field press while a Build-tab browser
            entry is picked: the worker resolves the current pick into the
            terrain anchor and drops the ghost there. No box select, paint
            or mode dispatch runs while the preview is armed. }
          FPendingPropPlace := True;
          ShouldFocus := True;
        end
        else if FCmdBarPick <> 0 then
        begin
          { A COMMAND-BAR PICK MODE owns the field press: the regular tool
            dispatch (box select / paint / mortar / dig) stays off, the
            release issues the order at the 3D pick. The tunnel pick
            captures the pressed point as the bore start exactly like the
            dig tool does. }
          FCmdFieldPress := True;
          if FCmdBarPick = BTN_CMD_TUNNEL then
          begin
            FCmdTunStartMode := FSharedPickMode;
            FCmdTunStartPX := FSharedPickX;
            FCmdTunStartPY := FSharedPickY;
            FCmdTunStartPZ := FSharedPickZ;
            FCmdTunStartGX := FSharedPickGX;
            FCmdTunStartGZ := FSharedPickGZ;
          end;
          ShouldFocus := True;
        end
        else
          case ModeL of
            sbmBuild, sbmOnlyBuild:
              begin
                if FSelectTool or (ssShift in Shift) then
                begin
              // Select tool armed (or Shift held): LMB drag = RTS box select.
              // A short click is resolved by the worker via the 3D pick
              // (own unit -> select, ground -> A* move, enemy unit / base ->
              // attack) - no material is ever painted while armed.
                  FSelectDrag := True;
                  FSelectMoved := 0;
                  FSelectX0 := X;
                  FSelectY0 := Y;
                  FSelectX1 := X;
                  FSelectY1 := Y;
                  ShouldFocus := True;
                end
                else
                begin
                  FPainting := True;
                  ShouldFocus := True;
                end;
              end;
            sbmMortar:
              begin
            // while the Shoot/Sand/Blast mortar mode is armed, a
            // plain left click on the play field FIRES the selected charge
            // at the crosshair - independently of the Select tool state,
            // never swallowed by the selection logic above.
                FPendingMortar := True;
                ShouldFocus := True;
              end;
            sbmHeli:
              begin
                FPendingRocket := True;
                ShouldFocus := True;
              end;
            sbmDig:
              begin
            { DIG TOOL - the press captures the current 3D pick as the START point
              (the worker publishes it every frame into FSharedPick*); the
              release in MouseUp decides through the 3D distance between
              start and end whether this was a short click (hide hole,
              dist < 3.0) or a drag (tunnel order, dist >= 3.0). The cyan
              preview line is drawn by the worker overlay while FDigDragUI
              is held. }
                FDigDragUI := True;
                FDigStartMode := FSharedPickMode;
                FDigStartPX := FSharedPickX;
                FDigStartPY := FSharedPickY;
                FDigStartPZ := FSharedPickZ;
                FDigStartGX := FSharedPickGX;
                FDigStartGZ := FSharedPickGZ;
                ShouldFocus := True;
              end;
          end;
      end;
    end
    else if (Button = TMouseButton.mbRight) or (Button = TMouseButton.mbMiddle) then
    begin
      // RMB of a directly controlled catling = DIG (the
      // 1:1 shovel); in the interior cockpit view it exits the direct
      // control at once. Any other case keeps the orbit / order behaviour.
      if FControlledActive then
      begin
        if FSharedControlCam = 2 then
          FPendingControlExit := True
        else
          FPendingControlDig := True;
      end
      else
      begin
        FOrbiting := True;
        FOrbitLast := PointF(X, Y);
        FOrbitMoved := 0;
      end;
    end;
  finally
    FParamLock.Release;
  end;
  if ShouldFocus then
    SetFocus;
end;

procedure TSkiaCatlingCommando3D.MouseMove(Shift: TShiftState; X, Y: Single);
var
  D: TPointF;
  TB: TPowderToolbar;
  InfoRect: TRectF;
  Side: Boolean;
  CX, CY: Single;
  CmdL: TCmdBarLayout;
begin
  inherited;
  FParamLock.Acquire;
  try
    CX := ClampF(X, 0, Width);
    CY := ClampF(Y, 0, Height);
    FMousePos := PointF(CX, CY);
    if FSelectDrag then
    begin
      FSelectMoved := FSelectMoved + Abs(CX - FSelectX1) + Abs(CY - FSelectY1);
      FSelectX1 := CX;
      FSelectY1 := CY;
      if not (ssLeft in Shift) then
      begin
        FSelectDrag := False;
        if FSelectMoved < 6 then
        begin
          FPendingSelectClick := True;
          FPendingSelectShift := (ssShift in Shift);
        end;
      end;
    end;
    if FOrbiting and (FMode <> sbmHeli) then
    begin
      D := PointF(X - FOrbitLast.X, Y - FOrbitLast.Y);
      FOrbitMoved := FOrbitMoved + Abs(D.X) + Abs(D.Y);
      FOrbitLast := PointF(X, Y);
      // fine orbit: the eased camera follows the target values (the
      // inversion flags of the Settings tab flip the drag axes)
      if FSettings.InvertMouseX then
        FYawTgt := FYawTgt - D.X * 0.0032 * FSettings.CameraSpeed
      else
        FYawTgt := FYawTgt + D.X * 0.0032 * FSettings.CameraSpeed;
      if FSettings.InvertMouseY then
        FPitchTgt := ClampF(FPitchTgt - D.Y * 0.0032 * FSettings.CameraSpeed, -1.50, 1.50)
      else
        FPitchTgt := ClampF(FPitchTgt + D.Y * 0.0032 * FSettings.CameraSpeed, -1.50, 1.50);
      FCameraLastMove := Now * 86400.0;   // mark the camera as moving
    end;
    // Moving over UI stops painting immediately (drag out of viewport)
    if FPainting then
    begin
      Side := FSidebarRight;
      TB := ComputeToolbar(Width, Height);
      InfoRect := ComputeInfoRect(Width, Height, Side);
      CmdL := ComputeCmdBar(Width, Height, FSharedSelKinds);
      if TB.BarRect.Contains(PointF(X, Y)) or (FShowInfoPanel and InfoRect.Contains(PointF(X, Y))) or ((CmdL.Count > 0) and CmdL.BarRect.Contains(PointF(X, Y))) then
        FPainting := False;
    end;
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaCatlingCommando3D.MouseUp(Button: TMouseButton; Shift: TShiftState; X, Y: Single);
var
  CX, CY: Single;
  CmdL: TCmdBarLayout;
  PropPlacing: Boolean;
begin
  inherited;
  FParamLock.Acquire;
  try
    CX := ClampF(X, 0, Width);
    CY := ClampF(Y, 0, Height);
    FMousePos := PointF(CX, CY);
    if Button = TMouseButton.mbLeft then
    begin
      FPainting := False;
      { COMMAND-BAR PICK RELEASE: a press that began on the field while a
        pick mode was armed issues the order at the 3D pick (the tunnel
        order pairs the press-captured start with this release pick). A
        release over the bar itself cancels quietly instead - the worker
        pick is not valid there. }
      if FCmdFieldPress then
      begin
        FCmdFieldPress := False;
        CmdL := ComputeCmdBar(Width, Height, FSharedSelKinds);
        if (CmdL.Count > 0) and CmdL.BarRect.Contains(PointF(CX, CY)) then
          FCmdBarPick := 0   // released over the bar - cancel the pick mode
        else
        begin
          FPendingCmdPick := FCmdBarPick;
          FCmdBarPick := 0;
        end;
      end;
      if FSelectDrag then
      begin
        FSelectX1 := CX;
        FSelectY1 := CY;
        FSelectDrag := False;
        if FSelectMoved < 6 then
        begin
          { Short click (drag distance < 6.0 px): the worker's unit hit
            test decides between selecting a friendly unit and the ground
            move / deselect fallback; a drag >= 6 px keeps the box select. }
          FPendingSelectClick := True;
          FPendingSelectShift := (ssShift in Shift);
        end;
      end;
      if FDigDragUI then
      begin
        FDigDragUI := False;
        FPendingDigRelease := True;
      end;
    end
    else if (Button = TMouseButton.mbRight) or (Button = TMouseButton.mbMiddle) then
    begin
      // Right CLICK (no orbit drag) = quick order for the selected units:
      // move to the ground pick, or attack when the pick is an enemy unit /
      // inside the enemy base zone (the worker resolves the 3D pick).
      PropPlacing := (FPage = 2) and (FSelectedPropPath <> '');
      if (Button = TMouseButton.mbRight) and PropPlacing and (FOrbitMoved < 6) then
      begin
        { a clean right click during the prop placement rotates the ghost
          by one 15 degree step and consumes the click - the quick order /
          deselect / mode handlers below stay off. A right DRAG keeps the
          camera orbit. }
        FPropPlaceYaw := FPropPlaceYaw + 15.0;
        if FPropPlaceYaw >= 360.0 then
          FPropPlaceYaw := FPropPlaceYaw - 360.0;
      end
      else if (FMode in [sbmBuild, sbmOnlyBuild]) and (FOrbitMoved < 6) then
      begin
        { an armed command-bar pick mode is cancelled by the right click
          BEFORE a quick order can fire - back to normal selection }
        if FCmdBarPick <> 0 then
          FCmdBarPick := 0
        else
        begin
          FPendingMoveOrder := True;
          FPendingMoveX := -1; // use the current 3D pick
          FPendingMoveZ := -1;
        end;
      end;
      if (FMode = sbmDig) and (FOrbitMoved < 6) and (not PropPlacing) then
      begin
        FPendingGameMode := 0;   // back to sbmBuild
        FDigDragUI := False;
        FPendingDigRelease := False;
      end;
      FOrbiting := False;
    end;
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaCatlingCommando3D.MouseWheel(Shift: TShiftState; WheelDelta: Integer; var Handled: Boolean);
var
  WheelDir: Integer;
  OldDist, NewDist, AnchorShift: Single;
  NowSec, NdcX, NdcY, RayLen, PlaneT, CenterK: Single;
  Anchor, RayDir: TVec3;
  RayOk: Boolean;
begin
  FParamLock.Acquire;
  try
    if FPage = 2 then
    begin
      if WheelDelta > 0 then
        Dec(FPropScroll, 3)
      else if WheelDelta < 0 then
        Inc(FPropScroll, 3);
      { the two persistence rows above shrink the browser by two rows }
      FPropScroll := ClampI(FPropScroll, 0, Max(0, Length(FPropLabel) - (BUILD_VISIBLE_ROWS - 2)));
      Handled := True;
      Exit;
    end;

    if FWorldComboOpen then
    begin
      if WheelDelta > 0 then
        FWorldComboScroll := FWorldComboScroll - 1
      else if WheelDelta < 0 then
        FWorldComboScroll := FWorldComboScroll + 1;
      if FWorldComboScroll < 0 then
        FWorldComboScroll := 0;
      if FWorldComboScroll > WORLD_PRESET_COUNT - WORLD_COMBO_ROWS then
        FWorldComboScroll := WORLD_PRESET_COUNT - WORLD_COMBO_ROWS;
      Handled := True;
      Exit;
    end;

    NowSec := Now * 86400.0;
    if (NowSec - FCameraLastMove) > 0.35 then
    begin
      if FSharedPickMode = 1 then
        FWheelPlaneY := FBoxMinY + (FSharedPickY + 0.5) * VOXEL_WORLD
      else
        FWheelPlaneY := FTargetY;
    end;

    WheelDir := 1;
    if FSettings.InvertWheelZoom then
      WheelDir := -1;
    OldDist := FDistTgt;
    if WheelDelta > 0 then
      FDistTgt := ClampF(FDistTgt / Power(1.046, WheelDir), 0.12, 24.0)
    else if WheelDelta < 0 then
      FDistTgt := ClampF(FDistTgt * Power(1.046, WheelDir), 0.12, 24.0);
    NewDist := FDistTgt;

    if NewDist < OldDist - 1e-6 then
    begin
      RayOk := (not FOverUI) and (FViewW > 0) and (FViewH > 0) and (Abs(FCamTanX) > 1e-4) and (Abs(FCamTanY) > 1e-4);
      if RayOk then
      begin
        NdcX := ClampF(FMousePos.X / FViewW, 0.0, 1.0) * 2.0 - 1.0;
        NdcY := 1.0 - ClampF(FMousePos.Y / FViewH, 0.0, 1.0) * 2.0;
        RayDir.X := FCamFwd.X + FCamRight.X * (NdcX * FCamTanX) + FCamUp.X * (NdcY * FCamTanY);
        RayDir.Y := FCamFwd.Y + FCamRight.Y * (NdcX * FCamTanX) + FCamUp.Y * (NdcY * FCamTanY);
        RayDir.Z := FCamFwd.Z + FCamRight.Z * (NdcX * FCamTanX) + FCamUp.Z * (NdcY * FCamTanY);
        RayLen := Sqrt(RayDir.X * RayDir.X + RayDir.Y * RayDir.Y + RayDir.Z * RayDir.Z);
        if (RayLen > 1e-6) and (Abs(RayDir.Y / RayLen) > 1e-4) then
        begin
          RayDir.X := RayDir.X / RayLen;
          RayDir.Y := RayDir.Y / RayLen;
          RayDir.Z := RayDir.Z / RayLen;
          PlaneT := (FWheelPlaneY - FCamEye.Y) / RayDir.Y;
          if PlaneT > 0.02 then
          begin
            Anchor.X := FCamEye.X + RayDir.X * PlaneT;
            Anchor.Y := FWheelPlaneY;
            Anchor.Z := FCamEye.Z + RayDir.Z * PlaneT;
            AnchorShift := 1.0 - (NewDist / OldDist);
            FTargetX := ClampF(FTargetX + AnchorShift * (Anchor.X - FTargetX), FBoxMinX + 0.05, FBoxMaxX - 0.05);
            FTargetY := ClampF(FTargetY + AnchorShift * (Anchor.Y - FTargetY), FBoxMinY + 0.05, FBoxMaxY - 0.05);
            FTargetZ := ClampF(FTargetZ + AnchorShift * (Anchor.Z - FTargetZ), FBoxMinZ + 0.05, FBoxMaxZ - 0.05);
          end;
        end;
      end;
    end
    else if NewDist > OldDist + 1e-6 then
    begin
      if NewDist > 18.0 then
      begin
        CenterK := 0.12 * ClampF((NewDist - 18.0) / 6.0, 0.0, 1.0);
        FTargetX := FTargetX * (1.0 - CenterK);
        FTargetZ := FTargetZ * (1.0 - CenterK);
      end;
    end;
    FCameraLastMove := NowSec;
  finally
    FParamLock.Release;
  end;
  Handled := True;
end;
{ -----------------------------------------------------------------------------
  KEYBOARD (main thread; state guarded by FParamLock)
  Build / Mortar mode: WASD / arrows pan the camera target, Q/E change the
  look-at height, Home resets the view. Heli mode: the same keys fly the
  helicopter directly (SkiaVoxelComanche controls: W/S thrust, A/D turn,
  Q/E altitude, P/O throttle, R / Space rockets). F1..F3 switch the game
  mode, ESC clears the unit selection. KeyDown auto-repeats while held.
----------------------------------------------------------------------------- }

procedure TSkiaCatlingCommando3D.KeyDown(var Key: Word; var KeyChar: Char; Shift: TShiftState);
var
  FwdX, FwdZ, RgtX, RgtZ, Step: Single;
  Handled: Boolean;
  ModeL: TSandboxMode;
  VK: Word;
begin
  Handled := False;
  // WASD reliability: FMX often delivers letter keys with Key = 0 and the
  // real key ONLY in KeyChar (UpCase(KeyChar) = 'W' etc.). Map the char onto
  // the matching virtual-key slot FIRST so both FKeys and the camera switch
  // see a real vk code; the arrow keys keep their native vk codes.
  VK := Key;
  case UpCase(KeyChar) of
    'W':
      VK := vkW;
    'A':
      VK := vkA;
    'S':
      VK := vkS;
    'D':
      VK := vkD;
    'Q':
      VK := vkQ;
    'E':
      VK := vkE;
    'P':
      VK := vkP;
    'O':
      VK := vkO;
    'R':
      VK := vkR;
    'F':
      VK := vkF;   // take over / release the selected unit
    'V':
      VK := vkV;   // catling vomit / special of the direct mode
    'G':
      VK := vkG;   // catling dig key of the direct mode
  end;
  if VK = 0 then
    VK := Key;
  FParamLock.Acquire;
  try
    if VK <= 255 then
      FKeys[VK] := True;
    ModeL := FMode;
    // F advances the direct control camera cycle of the selected unit
    // (off -> exterior -> interior -> off); the worker applies the step
    // on the next tick.
    if VK = vkF then
    begin
      FPendingControlToggle := True;
      Handled := True;
    end
    else if (VK = vkA) and (ssCtrl in Shift) then
    begin
      // Ctrl+A = Select All - tanks, catlings AND helis of
      // the player side share one selection (identical orders for all);
      // the worker also drops the placed-prop selection so the two never
      // share the bottom bar.
      FGame.SelectAllOwn;
      FPendingPropDeselect := True;
      Handled := True;
    end
    else if Key = vkF1 then
    begin
      FPendingGameMode := 0;
      Handled := True;
    end
    else if Key = vkF2 then
    begin
      FPendingGameMode := 1;
      Handled := True;
    end
    else if Key = vkF3 then
    begin
      FPendingGameMode := 2;
      Handled := True;
    end
    else if Key = vkF4 then
    begin
      FPendingGameMode := 3; // Only Build
      Handled := True;
    end
    else if Key = vkEscape then
    begin
      { the prop placement aborts FIRST: the picked browser entry drops and
        the field clicks return to the regular tools, nothing deselects }
      if (FPage = 2) and (FSelectedPropPath <> '') then
      begin
        FSelectedPropPath := '';
        FSelectedPropLabel := '';
        FSelectedPropPts := nil;
      end
      else
      begin
        { an armed command-bar pick mode is cancelled FIRST - back to the
          normal selection without deselecting anything }
        if FCmdBarPick <> 0 then
          FCmdBarPick := 0
        else
          FPendingDeselect := True;
      end;
      // Esc leaves the direct control at once from any cycle state (the
      // selection stays)
      if FControlledActive then
        FPendingControlExit := True;
      // Esc also leaves the dig tool target mode (no order)
      if ModeL = sbmDig then
      begin
        FPendingGameMode := 0;   // back to sbmBuild
        FDigDragUI := False;
        FPendingDigRelease := False;
      end;
      Handled := True;
    end
    else if ((VK = vkR) or (VK = vkDelete)) and (ModeL <> sbmHeli) and (not FControlledActive) then
    begin
      { R rotates the placement ghost (placement mode) or every selected
        placed prop by one 15 degree step; Delete destroys the selected
        props like the Destroy button of the prop bar. The worker applies
        the action on the next tick; outside the prop bar states and in
        the heli / direct-control modes the keys pass through untouched. }
      if ((FPage = 2) and (FSelectedPropPath <> '')) or (FSharedPropSelCount > 0) then
      begin
        if VK = vkR then
          FPendingPropRotate := True
        else
          FPendingPropDestroy := True;
        Handled := True;
      end;
    end
    else if FControlledActive then
    begin
      // the DIRECTLY CONTROLLED unit consumes the movement
      // keys - the RTS camera stays put while the catling walks / the tank
      // drives / the heli flies (the worker reads FKeys every tick).
      case VK of
        vkW, vkUp, vkS, vkDown, vkA, vkLeft, vkD, vkRight, vkQ, vkE, vkSpace, vkV, vkG:
          Handled := True;
      end;
    end
    else if ModeL = sbmHeli then
    begin
      // The heli consumes the movement keys (worker reads FKeys each tick);
      // the KeyChar mapping above feeds exactly those slots.
      case VK of
        vkW, vkUp, vkS, vkDown, vkA, vkLeft, vkD, vkRight, vkQ, vkE, vkR, vkSpace:
          Handled := True;
      end;
    end
    else
    begin
      // Camera looks toward (-Sin(yaw), -Cos(yaw)) in the world XZ plane.
      // Camera right vector is (Cos(yaw), -Sin(yaw)).
      // -> W/Up moves the target forward (into the scene), S/Down moves it
      //    backward, A/Left strafes left, D/Right strafes right. The step
      //    follows the camera speed of the Settings tab (the lock is held).
      Step := 0.036 * EnsureRange(FSettings.CameraSpeed, 0.4, 1.6);
      FCameraLastMove := Now * 86400.0;   // mark the camera as moving
      FwdX := -Sin(FYaw);
      FwdZ := -Cos(FYaw);
      RgtX := Cos(FYaw);
      RgtZ := -Sin(FYaw);
      case VK of
        vkW, vkUp:
          begin
            FTargetX := FTargetX + FwdX * Step;
            FTargetZ := FTargetZ + FwdZ * Step;
            Handled := True;
          end;
        vkS, vkDown:
          begin
            FTargetX := FTargetX - FwdX * Step;
            FTargetZ := FTargetZ - FwdZ * Step;
            Handled := True;
          end;
        vkA, vkLeft:
          begin
            FTargetX := FTargetX - RgtX * Step;
            FTargetZ := FTargetZ - RgtZ * Step;
            Handled := True;
          end;
        vkD, vkRight:
          begin
            FTargetX := FTargetX + RgtX * Step;
            FTargetZ := FTargetZ + RgtZ * Step;
            Handled := True;
          end;
        vkQ:
          begin
            FTargetY := ClampF(FTargetY - Step, FBoxMinY + 0.05, FBoxMaxY - 0.05);
            Handled := True;
          end;
        vkE:
          begin
            FTargetY := ClampF(FTargetY + Step, FBoxMinY + 0.05, FBoxMaxY - 0.05);
            Handled := True;
          end;
        vkHome:
          begin
            FTargetX := 0;
            FTargetY := 0;
            FTargetZ := 0;
            FYawTgt := -0.62;
            FPitchTgt := 0.42;
          { Home resets to the distance that frames the active world size. }
            FDistTgt := DefaultOrbitDist(FGridX, FGridZ);
            Handled := True;
          end;
      end;
      if Handled then
      begin
        FTargetX := ClampF(FTargetX, FBoxMinX + 0.05, FBoxMaxX - 0.05);
        FTargetZ := ClampF(FTargetZ, FBoxMinZ + 0.05, FBoxMaxZ - 0.05);
      end;
    end;
  finally
    FParamLock.Release;
  end;
  if Handled then
    Key := 0
  else
    inherited;
end;

procedure TSkiaCatlingCommando3D.KeyUp(var Key: Word; var KeyChar: Char; Shift: TShiftState);
var
  VK: Word;
begin
  inherited;
  // Same KeyChar -> vk slot mapping as KeyDown, so a key released with
  // Key = 0 really clears the FKeys slot it was pressed into.
  VK := Key;
  case UpCase(KeyChar) of
    'W':
      VK := vkW;
    'A':
      VK := vkA;
    'S':
      VK := vkS;
    'D':
      VK := vkD;
    'Q':
      VK := vkQ;
    'E':
      VK := vkE;
    'P':
      VK := vkP;
    'O':
      VK := vkO;
    'R':
      VK := vkR;
    'F':
      VK := vkF;
    'V':
      VK := vkV;
    'G':
      VK := vkG;
  end;
  if VK = 0 then
    VK := Key;
  FParamLock.Acquire;
  try
    if VK <= 255 then
      FKeys[VK] := False;
  finally
    FParamLock.Release;
  end;
end;
{ =============================================================================
  SANDBOX BATTLE (worker thread)
============================================================================= }

{ -----------------------------------------------------------------------------
  Pending UI intents: swap the shared flags under the lock, then apply them
  with the worker-owned pick/camera state. The pick resolution for orders
  is shared by the Select tool clicks and the quick right-click commands.
----------------------------------------------------------------------------- }
{ Resolves the current pick into a nearby friendly buried tank: the pick
  voxel (or the ground column) is matched against every own sukTank with
  Buried set inside a ~4 voxel radius around its hull centre - a dig click
  on the sand pile covering a stuck tank then targets exactly that tank. }

function TSkiaCatlingCommando3D.FindBuriedTankAtPick: TSbxUnit;
var
  I: Integer;
  U: TSbxUnit;
  PX, PY, PZ: Integer;
begin
  Result := nil;
  if (FPickMode <> 1) and (FPickMode <> 2) then
    Exit;
  if FPickMode = 1 then
  begin
    PX := FPickX;
    PY := FPickY;
    PZ := FPickZ;
  end
  else
  begin
    PX := FPickGX;
    PY := FGame.TerrainY(FPickGX, FPickGZ);
    PZ := FPickGZ;
  end;
  for I := 0 to FGame.UnitCount - 1 do
  begin
    U := FGame.Units[I];
    if U.Dying or U.IsEnemy or (U.Kind <> sukTank) or (not U.Buried) then
      Continue;
    if (Abs(U.CX - PX) <= 4.0) and (Abs(U.CZ - PZ) <= 4.0) and (PY >= U.BaseY - 4) and (PY <= U.BaseY + U.FH + 6) then
      Exit(U);
  end;
end;

procedure TSkiaCatlingCommando3D.ApplyPendingGameActions;
var
  WorldSize, GameMode, SpawnUnit, MortarCharge: Integer;
  MoveOrder, Mortar, Deselect, SelectClick: Boolean;
  SelectShift: Boolean;             // Shift held at the short click?
  DigRelease: Boolean;              // dig tool release
  MoveX, MoveZ: Integer;
  SX, SZ: Integer;
  ClickUnit: TSbxUnit;
  { Screen release point + hit-test result of the short Select click. }
  ClickPt: TPointF;
  HitU: TSbxUnit;
  { Resolved dig start / end voxel points }
  DSX, DSY, DSZ, DEX, DEY, DEZ: Integer;
  DValid: Boolean;
  { Friendly buried tank under the dig tool pick (dig-to-free order). }
  BT: TSbxUnit;
  { OpenRA import request drained from the pending flags. }
  OpenRALoad: Boolean;
  OpenRAPath, OpenRAErr: string;
  { OpenRAMaps folder prefix of the exe path (relative path export). }
  OraPrefix: string;
  { Symmetric per-side unit cap snapshot (Settings tab) gating the player
    spawn buttons - both sides share the exact same live limit. }
  UnitsCap: Integer;
  { Command bar: immediate button action + pick-mode order drained from
    the pending flags and forwarded to the game layer. }
  CmdAction, CmdPick: Integer;
  { Build tab prop intents drained from the pending flags: placement /
    rotation / destruction requests, the JSON export / import paths and
    the prop-side deselect of Ctrl+A. }
  PropPlace, PropRotate, PropDestroy: Boolean;
  PropSave, PropLoad, PropDeselect: Boolean;
  PropSavePath, PropLoadPath: string;
  { Closest placed prop under the short Select click. }
  HitProp: Integer;
  { Resolves the current 3D pick into a unit order: clicking an enemy unit
    (or the enemy base zone) becomes an attack order, anything else is a
    plain A* move. Returns True when an order was issued. }

  function ResolvePickOrder: Boolean;
  var
    U: TSbxUnit;
    OX, OZ: Integer;
  begin
    Result := False;
    if FPickMode = 1 then
    begin
      // exact voxel hit: an enemy armor voxel = attack THIS unit
      U := FGame.UnitAt(FPickX, FPickY, FPickZ);
      if (U <> nil) and U.IsEnemy then
      begin
        FGame.OrderSelectedAttackUnit(U);
        Exit(True);
      end;
      OX := FPickX;
      OZ := FPickZ;
    end
    else if FPickMode = 2 then
    begin
      OX := FPickGX;
      OZ := FPickGZ;
    end
    else
      Exit;
    if FGame.InEnemyBase(OX, OZ) then
    begin
      // ground inside the enemy base zone: attack-move towards the base
      FGame.OrderSelectedAttackPoint(OX, OZ);
      Result := True;
    end
    else
    begin
      FGame.OrderSelected(OX, OZ);
      Result := True;
    end;
  end;
  { Applies the single-click selection of a friendly unit: without Shift the
    previous selection is cleared and the clicked unit marked selected;
    with Shift held the clicked unit toggles in / out of the selection (all
    other selected units stay). Any unit selection drops the whole placed
    prop selection - the two never share a bar. }

  procedure ApplyClickSelect(U: TSbxUnit);
  begin
    if (U = nil) or U.IsEnemy or U.Dying then
      Exit;
    if SelectShift then
      U.Selected := not U.Selected
    else
      FGame.SelectSingle(U);
    ClearPropSelection;
  end;
  { Ground / miss fallback of the short click: a placed prop under the
    cursor selects next, a plain click onto open ground clears an active
    prop selection (no move order fires - no unit is selected), anything
    else resolves the regular ground order of the selected units. }

  procedure PropAwareFallback;
  var
    PI: Integer;
    AnyProp: Boolean;
  begin
    HitProp := PickClickableProp(ClickPt);
    if HitProp >= 0 then
    begin
      ApplyPropClickSelect(HitProp, SelectShift);
      Exit;
    end;
    AnyProp := False;
    for PI := 0 to High(FPlacedProps) do
      if FPlacedProps[PI].Alive and FPlacedProps[PI].Selected then
      begin
        AnyProp := True;
        Break;
      end;
    if AnyProp then
    begin
      { props are selected and nothing else was hit: a plain click drops
        the prop selection, Shift keeps it }
      if not SelectShift then
        ClearPropSelection;
      Exit;
    end;
    ResolvePickOrder;
  end;

begin
  FParamLock.Acquire;
  try
    WorldSize := FPendingWorldSize;
    GameMode := FPendingGameMode;
    SpawnUnit := FPendingSpawnUnit;
    MoveOrder := FPendingMoveOrder;
    MoveX := FPendingMoveX;
    MoveZ := FPendingMoveZ;
    Mortar := FPendingMortar;
    Deselect := FPendingDeselect;
    SelectClick := FPendingSelectClick;
    SelectShift := FPendingSelectShift;
    MortarCharge := FPendingMortarCharge;
    DigRelease := FPendingDigRelease;
    CmdAction := FPendingCmdAction;
    CmdPick := FPendingCmdPick;
    UnitsCap := FSettings.MaxUnitsPerSide;
    PropPlace := FPendingPropPlace;
    PropRotate := FPendingPropRotate;
    PropDestroy := FPendingPropDestroy;
    PropDeselect := FPendingPropDeselect;
    PropSave := FPendingPropSave;
    PropLoad := FPendingPropLoad;
    PropSavePath := FPendingPropSavePath;
    PropLoadPath := FPendingPropLoadPath;
    FPendingPropPlace := False;
    FPendingPropRotate := False;
    FPendingPropDestroy := False;
    FPendingPropDeselect := False;
    FPendingPropSave := False;
    FPendingPropLoad := False;
    FPendingPropSavePath := '';
    FPendingPropLoadPath := '';
    FPendingWorldSize := -1;
    FPendingGameMode := -1;
    FPendingSpawnUnit := 0;
    FPendingMoveOrder := False;
    FPendingMoveX := -1;
    FPendingMoveZ := -1;
    FPendingMortar := False;
    FPendingDeselect := False;
    FPendingSelectClick := False;
    FPendingSelectShift := False;
    FPendingMortarCharge := -1;
    FPendingDigRelease := False;
    FPendingCmdAction := 0;
    FPendingCmdPick := 0;
    if GameMode >= 0 then
    begin
      { MORTAR MODE LOCK - entering sbmMortar requires the own rocket silo to
        stand (SiloIntact). The button / F2 request is simply not applied
        while the silo is destroyed (the Mortar button is greyed out with
        the status hint "SILO LOST" - see DrawHUD). }
      if (TSandboxMode(GameMode) = sbmMortar) and (not FGame.SiloIntact(0)) then
        GameMode := -1;   // rejected - the current mode simply stays
      if GameMode >= 0 then
      begin
        FMode := TSandboxMode(GameMode);
        FPainting := False;
        // Only Build silences the enemy side completely (AI timers, enemy
        // spawns and all enemy fire); every other mode brings it back
        FGame.SetOnlyBuild(FMode = sbmOnlyBuild);
        { switching to Only Build ends an active direct control - the
          calm sandbox returns to the free camera and the cycle resets }
        if (FMode = sbmOnlyBuild) and (FGame.ControlledUnitIdx >= 0) then
        begin
          FGame.ReleaseControl;
          FControlCam := 0;
        end;
      end;
    end;
    { An ACTIVE mortar mode falls back to Build/RTS the moment the own silo is
      destroyed - neither F2 nor the Mortar button can re-arm it until the
      silo is rebuilt (Reset / new arena). }
    if (FMode = sbmMortar) and (not FGame.SiloIntact(0)) then
    begin
      FMode := sbmBuild;
      FPainting := False;
    end;
  finally
    FParamLock.Release;
  end;

  if WorldSize >= 0 then
    ApplyWorldSize(WorldSize);

  if MortarCharge >= 0 then
    FGame.MortarPayload := CHARGE_MATS[MortarCharge]; // 0 = real blast

  if Deselect then
    FGame.ClearSelection;

  { COMMAND BAR: an immediate button action and a field-click pick order
    both resolve against the live selection on this worker thread. }
  if CmdAction <> 0 then
    ExecuteCmdBar(CmdAction);
  if CmdPick <> 0 then
    ExecuteCmdBar(CmdPick);

  if SpawnUnit <> 0 then
  begin
    { The tank ramp core does not gate "Tank +" - catlings, tanks and helis
      can be spawned freely at any time; the army caps at the SYMMETRIC
      per-side limit of the Settings tab (100..1000, default 256), the same
      live cap the enemy AI reinforcements measure against. }
    { The spawn ALWAYS anchors at the static side-0 base coordinates - the
      cursor pick is NEVER used for spawn coordinates: clicking a sidebar
      button leaves the last field hover pick pointing into the middle of
      the map, and neither the currently selected unit's position nor its
      last move target may leak into the spawn site. Ground units drop on
      the first FREE, FLAT, DRY column IN FRONT of the own base exit (the
      game layer's SpawnUnitAtBase spiral search skips walls, towers,
      steep slopes, flooded columns and other units); helis always spawn
      over the base centre at the real terrain height + 10.0. }
    SX := FGame.PlayerBaseX + 6;   // in front of the own base exit
    SZ := FGame.SideBaseZ(0);
    SX := ClampI(SX, 2, FGridX - 3);
    SZ := ClampI(SZ, 2, FGridZ - 3);
    if FGame.PlayerUnitCount < UnitsCap then
    begin
      if SpawnUnit = 1 then
        FGame.SpawnUnitAtBase(sukTank, False, SX, SZ)
      else if SpawnUnit = 2 then
        FGame.SpawnUnitAtBase(sukSoldier, False, SX, SZ)
      else if SpawnUnit = 3 then
        // "Heli +" - a fresh player heli over the base
        FGame.SpawnHeliUnit(False, FGame.PlayerBaseX, FGame.SideBaseZ(0));
    end;
  end;

  if MoveOrder then
  begin
    // quick right-click command: attack the picked enemy / base, else move
    if MoveX >= 0 then
      FGame.OrderSelected(MoveX, MoveZ)
    else
      ResolvePickOrder;
  end;

  if SelectClick then
  begin
    { Short click of the Select/Shoot tool (no box was dragged, drag distance
      stayed below 6.0 px - a longer drag keeps the rubber-band box select).
      A generous UNIT HIT TEST runs before the ground-move / deselect
      fallback: the release point of the click is read from the select
      rect, and PickClickableUnit returns the closest friendly unit within
      the clickable radius (screen projection + the picked world cell's XZ
      distance). Selecting a small catling no longer demands pixel-perfect
      aim - a click near the unit grabs it. }
    FParamLock.Acquire;
    try
      ClickPt := PointF(FSelectX1, FSelectY1);   // release point of the click
    finally
      FParamLock.Release;
    end;
    if FPickMode = 1 then
    begin
      // exact voxel hit: an enemy armor voxel = attack THIS unit
      ClickUnit := FGame.UnitAt(FPickX, FPickY, FPickZ);
      if (ClickUnit <> nil) and ClickUnit.IsEnemy then
        FGame.OrderSelectedAttackUnit(ClickUnit)
      else
      begin
        { friendly hit test (generous radius) before the ground fallback;
          an exact own-voxel hit always selects even if the projection test
          missed (extremely zoomed-out views) }
        HitU := PickClickableUnit(ClickPt);
        if (HitU = nil) and (ClickUnit <> nil) and (not ClickUnit.IsEnemy) then
          HitU := ClickUnit;
        if HitU <> nil then
          ApplyClickSelect(HitU)
        else
          PropAwareFallback // terrain / prop hit: select / clear / order
      end;
    end
    else
    begin
      { ground pick (or a total miss): the unit hit test still runs first -
        a click next to a friendly unit selects it instead of ordering the
        already selected units across the map }
      HitU := PickClickableUnit(ClickPt);
      if HitU <> nil then
        ApplyClickSelect(HitU)
      else
        // ground (or miss): prop select / clear, else A* / attack order
        PropAwareFallback;
    end;
  end;

  if Mortar and FGame.Ready then
  begin
    if FPickMode = 1 then
      FGame.FireMortar(FPickX, FPickY, FPickZ)
    else if FPickMode = 2 then
      { ground-plane pick: the aimed surface height comes from the terrain
        query, so the arc lands on the picked column instead of the floor
        box }
      FGame.FireMortar(FPickGX, FGame.TerrainY(FPickGX, FPickGZ), FPickGZ);
  end;

  { DIG TOOL release - the worker resolves the pressed START point (captured
    on MouseDown from the published pick) plus its own CURRENT pick into the
    END point. A 3D distance below 3.0 voxels is a short click -> HIDE HOLE
    order; anything larger is a drag -> TUNNEL order along the drawn line.
    Once an order is actually set the highlighted target mode returns to
    Build/RTS; a miss (no pick) keeps the mode armed for the next try. }
  if DigRelease and FGame.Ready then
  begin
    { BURIED TANK CHECK FIRST: the pick hit (or lies within ~4 voxels of) a
      friendly buried tank -> issue a dig order to the selected catlings
      targeting that tank's coordinates, so TryCatlingDigStep clears the
      covering bulk matter off its hull instead of digging a hole. }
    BT := FindBuriedTankAtPick;
    if BT <> nil then
    begin
      FGame.OrderSelectedDigHole(Round(BT.CX), BT.BaseY + 1, Round(BT.CZ));
      FPendingGameMode := 0;   // sbmBuild - order set, the tool ends
      Exit;
    end;
    DValid := False;
    FParamLock.Acquire;
    try
      // resolve the captured start point into voxel coordinates
      if FDigStartMode = 1 then
      begin
        DSX := FDigStartPX;
        DSY := FDigStartPY;
        DSZ := FDigStartPZ;
        DValid := True;
      end
      else if FDigStartMode = 2 then
      begin
        DSX := FDigStartGX;
        DSZ := FDigStartGZ;
        DSY := FGame.TerrainY(DSX, DSZ);
        DValid := True;
      end;
    finally
      FParamLock.Release;
    end;
    if DValid then
    begin
      // resolve the CURRENT worker pick into the end point
      if FPickMode = 1 then
      begin
        DEX := FPickX;
        DEY := FPickY;
        DEZ := FPickZ;
      end
      else if FPickMode = 2 then
      begin
        DEX := FPickGX;
        DEZ := FPickGZ;
        DEY := FGame.TerrainY(DEX, DEZ);
      end
      else
        DValid := False;
    end;
    if DValid then
    begin
      if Sqrt(Sqr(DEX - DSX) + Sqr(DEY - DSY) + Sqr(DEZ - DSZ)) < 3.0 then
        // short click: hide hole at the start point
        FGame.OrderSelectedDigHole(DSX, DSY, DSZ)
      else
        // drag: tunnel from the start to the end point
        FGame.OrderSelectedDigTunnel(DSX, DSY, DSZ, DEX, DEY, DEZ);
      { order set -> the dig tool mode ends (button un-highlights, the
        next left click selects / paints again) }
      FPendingGameMode := 0;   // sbmBuild
    end;
  end;

  { ---- OPENRA MAP IMPORT ---------------------------------------------------
    The main thread picked the next map of the OpenRAMaps folder: load it
    here (worker thread), reset the battle exactly like the next-level
    rebuild and queue the command build for BuildCommands. A broken file
    only costs the status line - the running battle keeps going. }
  FParamLock.Acquire;
  try
    OpenRALoad := FPendingOpenRALoad;
    OpenRAPath := FPendingOpenRAPath;
    FPendingOpenRALoad := False;
    FPendingOpenRAPath := '';
  finally
    FParamLock.Release;
  end;
  if OpenRALoad then
  begin
    if LoadOpenRAMap(OpenRAPath, FOpenRAMapData, OpenRAErr) then
    begin
      FOpenRABuildQueued := True;
      FParamLock.Acquire;
      try
        FPendingSpawnUnit := 0;
        FPendingMoveOrder := False;
        FPendingMortar := False;
        FPendingRocket := False;
        FPendingDigRelease := False;
        FPendingClear := True;
        FPendingPreset := 0;
      finally
        FParamLock.Release;
      end;
      FGame.SetWorld(FGridX, FGridY, FGridZ);
      FHeightValid := False;
      FMinimapImage := nil;
      FMinimapDirty := True;
      { provenance of the new terrain for the JSON export }
      OraPrefix := ExtractFilePath(ParamStr(0)) + 'OpenRAMaps\';
      FParamLock.Acquire;
      try
        FMapSource := 'oramap';
        FMapExportName := ChangeFileExt(ExtractFileName(OpenRAPath), '');
        FOpenRARelPath := '';
        if (Length(OpenRAPath) > Length(OraPrefix)) and SameText(Copy(OpenRAPath, 1, Length(OraPrefix)), OraPrefix) then
          FOpenRARelPath := StringReplace(Copy(OpenRAPath, Length(OraPrefix) + 1, MaxInt), '\', '/', [rfReplaceAll]);
      finally
        FParamLock.Release;
      end;
      { the status line names the map (its yaml title when present) }
      if FOpenRAMapData.Title <> '' then
        SetOpenRAStatus('imported: ' + FOpenRAMapData.Title)
      else
        SetOpenRAStatus('imported: ' + ExtractFileName(OpenRAPath));
    end
    else
      SetOpenRAStatus('invalid map: ' + OpenRAErr);
  end;

  { ---- BUILD TAB PROP INTENTS (worker thread) ----------------------------
    Placement / rotation / destruction requests, the JSON export / import
    and the per-tick ground re-seat of the placed instances. }
  if PropDeselect then
    ClearPropSelection;
  if PropPlace then
  begin
    FParamLock.Acquire;
    try
      PropPlace := (FPage = 2) and (FSelectedPropPath <> '');
    finally
      FParamLock.Release;
    end;
    if PropPlace then
      PlacePropAtAnchor;
  end;
  if PropRotate then
  begin
    FParamLock.Acquire;
    try
      PropRotate := (FPage = 2) and (FSelectedPropPath <> '');
    finally
      FParamLock.Release;
    end;
    if PropRotate then
    begin
      { placement mode: the preview yaw steps 15 degrees (the shared value
        the ghost reads directly); otherwise every selected prop turns }
      FParamLock.Acquire;
      try
        FPropPlaceYaw := FPropPlaceYaw + 15.0;
        if FPropPlaceYaw >= 360.0 then
          FPropPlaceYaw := FPropPlaceYaw - 360.0;
      finally
        FParamLock.Release;
      end;
    end
    else
      RotateSelectedProps(15.0);
  end;
  if PropDestroy then
    DestroySelectedProps;
  UpdatePlacedPropsGround;
  if PropSave and (PropSavePath <> '') then
  begin
    if SaveMapToFile(PropSavePath) then
      SetOpenRAStatus('saved: ' + ExtractFileName(PropSavePath))
    else
      SetOpenRAStatus('save failed');
  end;
  if PropLoad and (PropLoadPath <> '') then
    LoadMapFromFile(PropLoadPath);
end;
{ Points the orbit camera onto the ground surface of the player base: the
  base column is PBX = Max(6, FGridX div 12), PBZ = FGridZ div 2, and the
  ground surface Y is the player side's base line (SideBaseH(0)) converted
  into world height. Both the input target (FTarget*) and the eased look-at
  (FLook*) snap onto that exact ground-level point, so every startup, level
  reset and world size switch opens with the camera framing the own base. }

procedure TSkiaCatlingCommando3D.FocusCameraOnPlayerBase;
var
  PBX, PBZ: Integer;
  BaseY: Single;
  TX, TY, TZ: Single;
begin
  PBX := Min(FGridX - 7, FGame.PlayerBaseX + (FGridX div 3));

  { the base Z follows the side's site (custom on imported OpenRA maps) }
  PBZ := FGame.SideBaseZ(0);
  if FGame <> nil then
    BaseY := FGame.SideBaseH(0)
  else
    BaseY := FGridY div 3;
  TX := FBoxMinX + (PBX + 0.5) * VOXEL_WORLD;
  TY := FBoxMinY + (BaseY + 0.5) * VOXEL_WORLD;
  TZ := FBoxMinZ + (PBZ + 0.5) * VOXEL_WORLD;
  FParamLock.Acquire;
  try
    FTargetX := TX;
    FTargetY := TY;
    FTargetZ := TZ;
    FLookX := TX;
    FLookY := TY;
    FLookZ := TZ;
  finally
    FParamLock.Release;
  end;
end;
{ -----------------------------------------------------------------------------
  World size switch: the voxel / plan / claim SSBOs are DELETED and recreated
  for the new active size (Int64/NativeInt byte sizes - a 2048x48x2048 preset
  needs ~786 MB per voxel buffer, which still fits 64-bit size types but must
  never be multiplied through 32-bit intermediates), the R8UI textures and the
  ping-pong PBO heightmap/surface readback are rebuilt for the active region,
  and a fresh battle starts on the rebuilt arena (with a NEW random terrain
  variant).
  OOM safety: when one of the four SSBO allocations fails (driver limit /
  exhausted VRAM), the previous preset is fully restored instead of leaving
  half-allocated buffers behind - the whole method simply re-runs for the
  previous preset and the caller (ApplyPendingGameActions) sees the
  previous world again.
----------------------------------------------------------------------------- }

procedure TSkiaCatlingCommando3D.ApplyWorldSize(APreset: Integer);
var
  I, OldPreset, NewX, NewY, NewZ: Integer;
  ZeroVal, ClaimVal: Cardinal;
  NeedBytes, MaxSSBO: Int64;
  Ok: Boolean;
begin
  OldPreset := FGridPreset;
  if (APreset < 0) or (APreset >= WORLD_PRESET_COUNT) then
    Exit;
  NewX := WORLD_PRESETS[APreset][0];
  NewY := WORLD_PRESETS[APreset][1];
  NewZ := WORLD_PRESETS[APreset][2];
  NeedBytes := Int64(NewX) * NewY * NewZ * 4;
  if Assigned(glGetInteger64v) then
  begin
    MaxSSBO := 0;
    glGetInteger64v(GL_MAX_SHADER_STORAGE_BLOCK_SIZE, @MaxSSBO);
    if (MaxSSBO > 0) and (NeedBytes > MaxSSBO) then
      Exit;
  end;

  FParamLock.Acquire;
  try
    FGridPreset := APreset;
    FGridX := NewX;
    FGridY := NewY;
    FGridZ := NewZ;
  finally
    FParamLock.Release;
  end;
  FWorkX := FGridX div 4;
  FWorkY := FGridY div 4;
  FWorkZ := FGridZ div 4;
  FBoxMinX := -FGridX * 0.5 * VOXEL_WORLD;
  FBoxMinY := -FGridY * 0.5 * VOXEL_WORLD;
  FBoxMinZ := -FGridZ * 0.5 * VOXEL_WORLD;
  FBoxMaxX := FGridX * 0.5 * VOXEL_WORLD;
  FBoxMaxY := FGridY * 0.5 * VOXEL_WORLD;
  FBoxMaxZ := FGridZ * 0.5 * VOXEL_WORLD;
  { World size switch: reframe the orbit onto the new field - the distance
  scales with the longer horizontal axis and the eased value and target
  move together, aimed at the ground surface of the own base column (the
  fresh arena places the player base at the same PBX / PBZ). }
  FParamLock.Acquire;
  try
    FDistTgt := DefaultOrbitDist(FGridX, FGridZ);
    FDist := FDistTgt;
  finally
    FParamLock.Release;
  end;
  FocusCameraOnPlayerBase;

  if FVoxels[0] <> 0 then
    glDeleteBuffers(1, @FVoxels[0]);
  if FVoxels[1] <> 0 then
    glDeleteBuffers(1, @FVoxels[1]);
  if FPlanBuf <> 0 then
    glDeleteBuffers(1, @FPlanBuf);
  if FClaimBuf <> 0 then
    glDeleteBuffers(1, @FClaimBuf);
  FVoxels[0] := 0;
  FVoxels[1] := 0;
  FPlanBuf := 0;
  FClaimBuf := 0;
  ZeroVal := 0;
  ClaimVal := CLAIM_NONE_VALUE;
  Ok := True;
  Ok := Ok and CreateZeroSSBO(FVoxels[0], NativeInt(NeedBytes), ZeroVal);
  Ok := Ok and CreateZeroSSBO(FVoxels[1], NativeInt(NeedBytes), ZeroVal);
  Ok := Ok and CreateZeroSSBO(FPlanBuf, NativeInt(NeedBytes), ZeroVal);
  Ok := Ok and CreateZeroSSBO(FClaimBuf, NativeInt(NeedBytes), ClaimVal);
  if not Ok then
  begin
    if OldPreset <> APreset then
      ApplyWorldSize(OldPreset)
    else
      ApplyWorldSize(DEFAULT_GRID_PRESET);
    Exit;
  end;
  FGridIndex := 0;
  FBlastIndex := 0;

  if FHeightTex <> 0 then
    glDeleteTextures(1, @FHeightTex);
  if FSurfaceTex <> 0 then
    glDeleteTextures(1, @FSurfaceTex);
  if FBedTex <> 0 then
    glDeleteTextures(1, @FBedTex);
  if FOccTex <> 0 then
    glDeleteTextures(1, @FOccTex);
  FHeightTex := 0;
  FSurfaceTex := 0;
  FBedTex := 0;
  FOccTex := 0;
  glGenTextures(1, @FHeightTex);
  glBindTexture(GL_TEXTURE_2D, FHeightTex);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
  glTexStorage2D(GL_TEXTURE_2D, 1, GL_R8UI, FGridX, FGridZ);
  glBindTexture(GL_TEXTURE_2D, 0);
  glGenTextures(1, @FSurfaceTex);
  glBindTexture(GL_TEXTURE_2D, FSurfaceTex);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
  glTexStorage2D(GL_TEXTURE_2D, 1, GL_R8UI, FGridX, FGridZ);
  glBindTexture(GL_TEXTURE_2D, 0);
  glGenTextures(1, @FBedTex);
  glBindTexture(GL_TEXTURE_2D, FBedTex);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
  glTexStorage2D(GL_TEXTURE_2D, 1, GL_R8UI, FGridX, FGridZ);
  glBindTexture(GL_TEXTURE_2D, 0);
  glGenTextures(1, @FOccTex);
  glBindTexture(GL_TEXTURE_3D, FOccTex);
  glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
  glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
  glTexStorage3D(GL_TEXTURE_3D, 1, GL_R8UI, FGridX div 8, FGridY div 8, FGridZ div 8);
  glBindTexture(GL_TEXTURE_3D, 0);

  for I := 0 to 1 do
    if FHeightPBOs[I] <> 0 then
      glDeleteBuffers(1, @FHeightPBOs[I]);
  for I := 0 to 1 do
    if FSurfPBOs[I] <> 0 then
      glDeleteBuffers(1, @FSurfPBOs[I]);
  for I := 0 to 1 do
    if FBedPBOs[I] <> 0 then
      glDeleteBuffers(1, @FBedPBOs[I]);
  glGenBuffers(2, @FHeightPBOs[0]);
  for I := 0 to 1 do
  begin
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FHeightPBOs[I]);
    glBufferData(GL_PIXEL_PACK_BUFFER, NativeInt(Int64(FGridX) * FGridZ), nil, GL_STREAM_READ);
  end;
  glGenBuffers(2, @FSurfPBOs[0]);
  for I := 0 to 1 do
  begin
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FSurfPBOs[I]);
    glBufferData(GL_PIXEL_PACK_BUFFER, NativeInt(Int64(FGridX) * FGridZ), nil, GL_STREAM_READ);
  end;
  glGenBuffers(2, @FBedPBOs[0]);
  for I := 0 to 1 do
  begin
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FBedPBOs[I]);
    glBufferData(GL_PIXEL_PACK_BUFFER, NativeInt(Int64(FGridX) * FGridZ), nil, GL_STREAM_READ);
  end;
  glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
  FHeightPBOIndex := 0;
  FSurfPBOIndex := 0;
  FBedPBOIndex := 0;
  FHeightFilled := 0;
  FSurfFilled := 0;
  FBedFilled := 0;
  FHeightValid := False;
  SetLength(FHeightMap, FGridX * FGridZ);
  if Length(FHeightMap) > 0 then
    FillChar(FHeightMap[0], Length(FHeightMap), 0);
  SetLength(FSurfaceMap, FGridX * FGridZ);
  if Length(FSurfaceMap) > 0 then
    FillChar(FSurfaceMap[0], Length(FSurfaceMap), 0);
  SetLength(FBedMap, FGridX * FGridZ);
  if Length(FBedMap) > 0 then
    FillChar(FBedMap[0], Length(FBedMap), 0);
  FMinimapImage := nil;
  FMinimapDirty := True;


  // fresh world: the visibility grid starts unexplored again
  SetLength(FFogCells, 0);
  FWaterLevel := 0;
  FMapBiome := 0;

  { Brick occupancy mask: reallocated for the new active region and zeroed
    so the next PLAN / PHYSICS tick rebuilds it around the live simulation. }
  if FBrickBuf <> 0 then
  begin
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FBrickBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, NativeInt(((FGridX + 3) div 4) * ((FGridY + 3) div 4) * ((FGridZ + 3) div 4)) * 4, nil, GL_DYNAMIC_COPY);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, BRICK_OCC_BINDING, FBrickBuf);
    ResetBrickOccupancy;
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
  end;
  { Fog grid: resized for the new active region (UpdateFogGrid uploads the
    full active prefix through glBufferSubData). }
  if FFogBuf <> 0 then
  begin
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FFogBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, NativeInt(((FGridX + FOG_CELL - 1) div FOG_CELL) * ((FGridZ + FOG_CELL - 1) div FOG_CELL)) * 4, nil, GL_DYNAMIC_COPY);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
  end;
  FTreeCount := 0;   // the tree anchors of the old arena are void
  FFxDirty := True;
  FTreesDirty := True;
  FArenaSeed := ArenaRandom(1000);
  FGame.SetWorld(FGridX, FGridY, FGridZ);
  FParamLock.Acquire;
  try
    FPendingPreset := 1 + Ord(TPowder3DPreset.pdArena);
    { the fresh preset terrain becomes the provenance of the JSON export }
    FMapSource := 'preset';
    FMapExportName := WORLD_CAPTIONS[APreset];
    FOpenRARelPath := '';
  finally
    FParamLock.Release;
  end;
end;
{ Appends the AI wall requests as box stamp commands. }

procedure TSkiaCatlingCommando3D.BuildGameCommands;
var
  I: Integer;
  W: TSBXWall;
  D: TSBXDugCell;
  { Dam-breach probe: sampled wall column Z, the wall X scan and its top. }
  BZ, BX, WallH: Integer;
  Breached: Boolean;
begin
  for I := 0 to FGame.WallCount - 1 do
  begin
    W := FGame.Walls[I];
    AddBoxCmd(W.X0, W.X1, W.Y0, W.Y1, W.Z0, W.Z1, TMaterialType.mtWall);
  end;
  { The 1:1 catling dig steps and the tank crush cells free exactly the dug
    cells - each becomes one precise 1x1x1 eraser command (soil and crust
    are solids that resist a plain air paint), so the mass the game layer
    deposited behind the digger is the ONLY matter in the system. }
  for I := 0 to FGame.DugCellCount - 1 do
  begin
    D := FGame.DugCells[I];
    AddBoxCmd(D.X, D.X, D.Y, D.Y, D.Z, D.Z, TMaterialType.mtEraser);
  end;
  { DAM-BREACH REFILL: while the retaining wall stands the reservoir stays
    put. Six columns sampled along the wall line (Z spread across
    4..FGridZ - 5) read the tallest remaining solid across the wall
    footprint near FDamCX; once any sampled wall column drops below the
    waterline the wall is breached and three small water inflows pour
    into the far back edge of the reservoir every tick, so the outflow
    through the gap never runs dry. }
  if FDamMap and FHeightValid then
  begin
    Breached := False;
    for I := 0 to 5 do
    begin
      BZ := 4 + ((FGridZ - 9) * I) div 5;
      { wall column height: the tallest solid of the wall footprint (the
        bow bends the wall -1..+2 voxels around FDamCX) }
      WallH := 0;
      for BX := FDamCX - 1 to FDamCX + 2 do
        if (BX >= 0) and (BX < FGridX) and (FHeightMap[BX + FGridX * BZ] > WallH) then
          WallH := FHeightMap[BX + FGridX * BZ];
      if WallH < FDamWaterY - 1 then
      begin
        Breached := True;
        Break;
      end;
    end;
    if Breached then
      for I := 0 to 2 do
      begin
        { inflow position: the far back edge of the reservoir half }
        if FDamResSide = 0 then
          BX := 3
        else
          BX := FGridX - 4;
        AddSphereCmd(BX, FDamWaterY, 3 + ArenaRandom(Max(1, FGridZ - 6)), 1, TMaterialType.mtWater, False);
      end;
  end;
end;
{ Uploads the CPU blast queue + the unit voxel stamps into their SSBOs
  (full list, once per simulation tick).
  CpuBlast layout: [0] = count, then voxelIdx, radius*4, force triples.
  Stamp layout: [0] = clear count, [1] = write count, then records of
  x, y, z, sfield - see SRC_UNITS for the sfield bit encoding. }

procedure TSkiaCatlingCommando3D.UploadGameBuffers;
var
  I, Cnt: Integer;
  B: TSBXBlast;
  CCnt, WCnt: Integer;
begin
  { Splash the placed props with the blasts the simulation produced THIS
    tick (mortars, rockets, shells) BEFORE the upload: a destroyed prop
    appends its own collapse blast to the same queue, and the re-read
    count below carries it into this tick's GPU upload - the game layer
    clears the list at the start of the next Update, so appending after
    the upload would silently drop it. }
  Cnt := FGame.BlastCount;
  for I := 0 to Cnt - 1 do
  begin
    B := FGame.Blasts[I];
    DamagePlacedPropsInRadius(B.VX + 0.5, B.VY + 0.5, B.VZ + 0.5, B.Radius, 30.0 + B.Force * 6.0);
  end;
  Cnt := FGame.BlastCount;
  if Cnt > MAX_CPU_BLASTS then
    Cnt := MAX_CPU_BLASTS;
  FCpuBlastData[0] := Cardinal(Cnt);
  for I := 0 to Cnt - 1 do
  begin
    B := FGame.Blasts[I];
    FCpuBlastData[1 + I * 3] := Cardinal(B.VX + FGridX * (B.VY + FGridY * B.VZ));
    FCpuBlastData[2 + I * 3] := Cardinal(Round(B.Radius * 4));
    FCpuBlastData[3 + I * 3] := Cardinal(B.Force);
  end;
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FCpuBlastBuf);
  glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, NativeInt((1 + Cnt * 3) * 4), @FCpuBlastData[0]);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);

  // full stamp list: team debris cubes + wreck debris +
  // payload balls + debris clears (living units stamp no armor)
  UploadStamps(False, CCnt, WCnt);
end;
{ Packs one stamp record into the uint the shader decodes (bit layout in
  SRC_UNITS: mat | vel << 13 | payload << 20 | cluster id << 21 |
  debris-clear << 26). }

function EncodeStampField(const S: TSBXStamp): Cardinal;
begin
  Result := Cardinal(S.Mat and 31) or (Cardinal(S.Vel and 127) shl 13);
  if S.Payload then
    Result := Result or Cardinal(1 shl 20);
  if (S.ClusterID >= 1) and (S.ClusterID <= SBX_CLUSTER_MAX) then
    Result := Result or (Cardinal(S.ClusterID) shl 21);
  if S.DebrisClear then
    Result := Result or Cardinal(1 shl 26);
end;
{ Copies the game layer's stamp lists into the SSBO upload array and
  uploads them. Living units stamp no armor voxels, so the one remaining
  armor records are the one-shot debris cubes of KillUnit, applied exactly
  once per tick like the wreck debris, payload balls and debris clears.
  The ArmorOnly parameter stays False so the call sites remain stable; True
  would be a no-op misuse. }

function TSkiaCatlingCommando3D.UploadStamps(ArmorOnly: Boolean; out ClearCnt, WriteCnt: Integer): Boolean;
var
  I, Cnt, Total: Integer;
  S: TSBXStamp;
begin
  ClearCnt := 0;
  WriteCnt := 0;
  Total := 0;
  if ArmorOnly then
  begin
    { No persistent armor exists - nothing to restamp. }
    Result := False;
    Exit;
  end;

  // ---- clear records (armor clears first, then debris clears) ------------
  Cnt := FGame.StampClearCount;
  for I := 0 to Cnt - 1 do
  begin
    if Total >= MAX_UNIT_STAMPS then
      Break;
    S := FGame.StampClears[I];
    FStampData[2 + ClearCnt * 4] := Cardinal(S.X);
    FStampData[3 + ClearCnt * 4] := Cardinal(S.Y);
    FStampData[4 + ClearCnt * 4] := Cardinal(S.Z);
    FStampData[5 + ClearCnt * 4] := EncodeStampField(S);
    Inc(ClearCnt);
    Inc(Total);
  end;

  // ---- write records (debris armor cubes, wreck debris, payload balls) ----
  Cnt := FGame.StampWriteCount;
  for I := 0 to Cnt - 1 do
  begin
    if Total >= MAX_UNIT_STAMPS then
      Break;
    S := FGame.StampWrites[I];
    FStampData[2 + (ClearCnt + WriteCnt) * 4] := Cardinal(S.X);
    FStampData[3 + (ClearCnt + WriteCnt) * 4] := Cardinal(S.Y);
    FStampData[4 + (ClearCnt + WriteCnt) * 4] := Cardinal(S.Z);
    FStampData[5 + (ClearCnt + WriteCnt) * 4] := EncodeStampField(S);
    Inc(WriteCnt);
    Inc(Total);
  end;

  FStampData[0] := Cardinal(ClearCnt);
  FStampData[1] := Cardinal(WriteCnt);
  Result := (ClearCnt > 0) or (WriteCnt > 0);
  if not Result then
    Exit;
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FUnitStampBuf);
  glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, NativeInt((2 + (ClearCnt + WriteCnt) * 4) * 4), @FStampData[0]);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
end;
{ Dispatches the UNITS compute pass (clear phase, then write phase) onto the
  CURRENT voxel page. The write phase also marks the 8x8x8 occupancy cells
  of every stamped voxel, so the DDA 8^3 skip in the raymarcher can never
  skip freshly stamped unit voxels between occupancy rebuilds. }

procedure TSkiaCatlingCommando3D.RunUnitsPass(ClearCnt, WriteCnt: Integer);
begin
  if (ClearCnt <= 0) and (WriteCnt <= 0) then
    Exit;
  if FOccTex = 0 then
    Exit; // no world yet (the first tick creates the occupancy texture)
  glUseProgram(FUnitsProgram);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, FVoxels[FGridIndex]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 1, FUnitStampBuf);
  if FBrickBuf <> 0 then
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 2, FBrickBuf);
  glBindImageTexture(1, FOccTex, 0, 1, 0, GL_WRITE_ONLY, GL_R8UI);

  glUniform3i(FLocUnits_Grid, FGridX, FGridY, FGridZ);
  if ClearCnt > 0 then
  begin
    glUniform1i(FLocUnits_Start, 0);
    glUniform1i(FLocUnits_Count, ClearCnt);
    glUniform1i(FLocUnits_Phase, 0);
    glDispatchCompute((ClearCnt + 63) div 64, 1, 1);
  end;
  // Barrier between the phases: ALL clears must be visible before the first
  // write lands, otherwise a write could race ahead of the clear of the very
  // same cell (e.g. a unit that moved onto its previous footprint).
  glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);
  if WriteCnt > 0 then
  begin
    glUniform1i(FLocUnits_Start, ClearCnt);
    glUniform1i(FLocUnits_Count, WriteCnt);
    glUniform1i(FLocUnits_Phase, 1);
    glDispatchCompute((WriteCnt + 63) div 64, 1, 1);
  end;
  glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT or GL_SHADER_IMAGE_ACCESS_BARRIER_BIT);
end;
{ Held-key snapshot for the heli (SkiaVoxelComanche control scheme). }

function TSkiaCatlingCommando3D.HeliInputFromKeys: TSbxHeliInput;
begin
  FParamLock.Acquire;
  try
    Result.Fwd := FKeys[vkW] or FKeys[vkUp];
    Result.Back := FKeys[vkS] or FKeys[vkDown];
    Result.TurnLeft := FKeys[vkA] or FKeys[vkLeft];
    Result.TurnRight := FKeys[vkD] or FKeys[vkRight];
    Result.Up := FKeys[vkE];
    Result.Down := FKeys[vkQ];
    Result.ThrottleUp := FKeys[vkP];
    Result.ThrottleDown := FKeys[vkO];
    Result.FireRocket := FPendingRocket or FKeys[vkR] or FKeys[vkSpace];
    FPendingRocket := False;
  finally
    FParamLock.Release;
  end;
end;
{ =============================================================================
  CAMERA + PROJECTION HELPERS (worker thread)
============================================================================= }

{ Recomputes the ray-clip height FMaxActiveY and the raymarch distance
  FTMax once per render frame.
    - FMaxActiveY = tallest terrain column (sampled stride from the height
      map, so even a 2048-wide world stays cheap) and the highest flying
      heli, + 4 voxels of safety headroom, at least 24, clamped to GridY.
      The TREE CROWNS of the seeded scatter are real mtPlant voxels, so the
      heightmap reports them and this maximum includes them automatically
      - nothing extra to track.
    - FTMax = 320.0 on standard maps, up to 380.0 on 1024+ worlds (the fade
      band of the shader blends hits into the background over 40 voxels). }

procedure TSkiaCatlingCommando3D.UpdateMaxActiveY;
var
  I, Step, Best, H: Integer;
  U: TSbxUnit;
begin
  Best := 0;
  if FHeightValid and (FGridX > 0) and (FGridZ > 0) then
  begin
    // sample the heightmap with a stride that reads <= ~4096 columns
    Step := Max(1, (FGridX * FGridZ) div 4096);
    I := 0;
    while I < FGridX * FGridZ do
    begin
      H := FHeightMap[I];
      if H > Best then
        Best := H;
      Inc(I, Step);
    end;
  end;
  // flying helis can sit far above the tallest tower
  for I := 0 to FGame.UnitCount - 1 do
  begin
    U := FGame.Units[I];
    if (not U.Dying) and (U.Kind = sukHeli) and (Trunc(U.PosY) > Best) then
      Best := Trunc(U.PosY);
  end;
  FMaxActiveY := Best + 4;                    // safety headroom
  if FMaxActiveY < 24 then
    FMaxActiveY := 24;                        // minimum clip box height
  if FMaxActiveY > FGridY then
    FMaxActiveY := FGridY;                    // clamped to the grid
  FTMax := 320.0;
  if (FGridX >= 1024) or (FGridZ >= 1024) then
    FTMax := 380.0;
end;
{ Fills + uploads the SDF unit render buffer. CPU PREFILTER (frustum):
  a unit is dropped when
    - it sits behind the camera plane: dot(UnitPos - CamPos, CamFwd) < -4.0
    - or it is farther away than the raymarch limit + 8 voxels.
  The GPU then tests each surviving unit with a cheap ray-bounding-sphere
  distance before evaluating the full SDF (see SRC_RENDER). One record =
  15 floats: pos.x, pos.y, pos.z, heading, kindOrFlags, catState / heli
  pitch, turretYaw, shudder, laserVisTimer, laserTarget.x/y/z, terrain
  pitch, terrain roll, hpFrac. The
  positions are the UN-ROUNDED Single sub-voxel coordinates - the SDFs
  move smoothly, only the voxel stamps round. kindflags bit 4 (+16) marks
  a MOVING catling (Speed > 0.15 or dig / freak-out state - the walk
  animation gate), bit 6 (+64) marks a SELECTED player unit (the ground
  selection ring), and the two ROCKET SILOS ride along as extra records
  (bit 5 = +32, hpFrac pinned to 1.0) while they stand. }

procedure TSkiaCatlingCommando3D.UploadSdfUnits(const Eye, Fwd: TVec3; Alpha: Single);
var
  I, Cnt, S: Integer;
  U: TSbxUnit;
  MX, MY, MZ: Integer;
  DX, DY, DZ: Single;
  KindFlags: Single;
  ICX, IPY, ICZ: Single;   // interpolated transform of the current record
  IAng, ITurret: Single;   // shortest-arc blended heading / turret yaw

  { Shortest-arc angle interpolation between the previous and current tick
    angle: the blend never whips through 2*PI when a heading crosses the
    wrap boundary between two ticks. }

  function LerpAngle(A, B, T: Single): Single;
  var
    D: Single;
  begin
    D := B - A;
    while D > PI do
      D := D - 2 * PI;
    while D < -PI do
      D := D + 2 * PI;
    Result := A + D * T;
  end;

begin
  Cnt := 0;
  for I := 0 to FGame.UnitCount - 1 do
  begin
    if Cnt >= MAX_SDF_UNITS then
      Break;
    U := FGame.Units[I];
    if U.Dying then
      Continue;
    { interior cockpit view: the camera sits inside the controlled heli,
      so its own fuselage must stay out of the raymarch - the SDF hull
      would block the entire view from inside }
    if (FControlCam = 2) and (U = FGame.ControlledUnit) then
      Continue;
    // keep contact shadows of unspotted enemies hidden under fog of war
    if U.IsEnemy and EnemyHiddenByFog(U) then
      Continue;

    { Soldiers of a side with a loaded local .glb model render through the
      SRC_MODELS point-splat pass instead (UploadModels fills its own
      transform records) - their SDF record is skipped here. A missing /
      empty model file of that side keeps the procedural catling SDF. }
    if (U.Kind = sukSoldier) and FModelSide[U.Side] then
      Continue;
    // frustum prefilter in VOXEL units: behind the camera plane
    // (dot < -4.0) or farther than tMax + 8.0 -> never uploaded at all
    DX := (U.CX * VOXEL_WORLD + FBoxMinX - Eye.X) / VOXEL_WORLD;
    DY := (U.PosY * VOXEL_WORLD + FBoxMinY - Eye.Y) / VOXEL_WORLD;
    DZ := (U.CZ * VOXEL_WORLD + FBoxMinZ - Eye.Z) / VOXEL_WORLD;
    if (DX * Fwd.X + DY * Fwd.Y + DZ * Fwd.Z) < -4.0 then
      Continue;
    if Sqrt(DX * DX + DY * DY + DZ * DZ) > (FTMax + 8.0) then
      Continue;
    // kind + team + state packed into one float: 0 = player catling,
    // 1 = enemy catling, 2 = player tank, 3 = enemy tank, 4 = player heli,
    // 5 = enemy heli (+8 while the unit shudders / is buried, +16 while a
    // catling is actually MOVING, +32 = rocket silo record)
    if U.IsEnemy then
      KindFlags := 1.0
    else
      KindFlags := 0.0;
    if U.Kind = sukTank then
      KindFlags := KindFlags + 2.0
    else if U.Kind = sukHeli then
      KindFlags := KindFlags + 4.0;
    if U.Buried or (U.Shudder > 0) then
      KindFlags := KindFlags + 8.0;
    { Bit 4 tells the shader the catling is actually MOVING (measured Speed >
      0.15 voxels/s or the dig / freak-out states) - only then does
      evalCatlingSDF swing the legs; a standing catling rests its paws
      calmly on the ground (legT = 0). }
    if (U.Kind = sukSoldier) and ((U.CurSpeed > 0.15) or (U.CatState in [1, 3])) then
      KindFlags := KindFlags + 16.0;
    { Bit 6 marks a SELECTED PLAYER unit - SRC_RENDER draws the flat
      ground-hugging selection ring from this flag (enemy records and
      unselected player units keep it off). }
    if (not U.IsEnemy) and U.Selected then
      KindFlags := KindFlags + 64.0;
    { Bit 7 - TUNNEL STEALTH: an enemy unit no unit of the player side
      currently sees (covered bore, no portal line of sight) never renders.
      Player records never carry the flag - a player's own units stay
      fully visible, selectable and commandable inside tunnels. }
    if U.IsEnemy and (not FGame.IsUnitSpottedBySide(U, 0)) then
      KindFlags := KindFlags + 128.0;
    { Sub-tick interpolation: blend the record transform between the
      previous-tick snapshot and the current state with Alpha, so the SDF,
      the headlight cone and the laser origin glide smoothly between the
      fixed 25 Hz simulation states on every rendered frame. }
    ICX := U.PrevCX + (U.CX - U.PrevCX) * Alpha;
    IPY := U.PrevPosY + (U.PosY - U.PrevPosY) * Alpha;
    ICZ := U.PrevCZ + (U.CZ - U.PrevCZ) * Alpha;
    IAng := LerpAngle(U.PrevAngle, U.Angle, Alpha);
    ITurret := LerpAngle(U.PrevTurretYaw, U.TurretYaw, Alpha);
    FSdfUnitData[Cnt * 15] := ICX;
    FSdfUnitData[Cnt * 15 + 1] := IPY;
    FSdfUnitData[Cnt * 15 + 2] := ICZ;
    FSdfUnitData[Cnt * 15 + 3] := IAng;
    FSdfUnitData[Cnt * 15 + 4] := KindFlags;
    // slot 5: catlings carry their catState (SDF animation), helis carry
    // the lerped nose pitch (the shader decodes it per unit kind)
    if U.Kind = sukHeli then
      FSdfUnitData[Cnt * 15 + 5] := U.Pitch
    else
      FSdfUnitData[Cnt * 15 + 5] := U.CatState;
    FSdfUnitData[Cnt * 15 + 6] := ITurret;
    FSdfUnitData[Cnt * 15 + 7] := U.Shudder;
    { Slots 8..11 - the two-stage laser beam stays visible while
      LaserVisTimer > 0 (0.18 s after the shot), the target slots name the
      beam end point of the last shot. }
    FSdfUnitData[Cnt * 15 + 8] := U.LaserVisTimer;
    FSdfUnitData[Cnt * 15 + 9] := U.LaserTX;
    FSdfUnitData[Cnt * 15 + 10] := U.LaserTY;
    FSdfUnitData[Cnt * 15 + 11] := U.LaserTZ;
    { Slots 12..13 - terrain slope alignment (clamped pitch / roll of the
      ground under the hull; flying helis keep 0 = level). }
    if U.Kind = sukHeli then
    begin
      FSdfUnitData[Cnt * 15 + 12] := 0;
      FSdfUnitData[Cnt * 15 + 13] := 0;
    end
    else
    begin
      FSdfUnitData[Cnt * 15 + 12] := U.Pitch2;
      FSdfUnitData[Cnt * 15 + 13] := U.Roll2;
    end;
    { Slot 14 - normalized hull HP: live voxels / voxels at spawn, clamped
      to 0..1. SRC_RENDER drives the diegetic damage look (dirt speckles,
      crack seams, dimming eyes, the tank spine bar, the rotor warning
      tint) from this fraction. }
    { hpFrac rides the continuous health pool, so every hit lowers the
      diegetic wear / spine bar smoothly instead of stepping per voxel }
    FSdfUnitData[Cnt * 15 + 14] := ClampF(U.HP / Max(1.0, U.MaxHP), 0.0, 1.0);
    Inc(Cnt);
  end;
  { The two ROCKET SILOS ride the same buffer as SDF records (kindflags
    bit 5) while they are intact - the render pass draws the flat ring +
    open hatch + team glow rim at exactly this position (the single anchor
    voxel alone would be almost invisible). The record Y seats the ring
    base flush on top of the SUPPORTING terrain column: while intact the
    anchor voxel is the topmost solid cell, so TerrainY (= its cell
    index) is exactly the continuous height of its bottom face - the
    surface the anchor rests on. The ring wraps the anchor's lower half
    and never sinks into the sand / soil beneath it; without heightmap
    data yet the silo ground line + 1 is the fallback. FOG OF WAR: the
    ENEMY silo never uploads while its cell is outside active sight (the
    same EnemyPosHiddenByFog rule the enemy units filter through), so its
    ring / hatch / glow disappear like any hidden unit; the friendly silo
    always stays visible. }
  for S := 0 to 1 do
  begin
    if Cnt >= MAX_SDF_UNITS then
      Break;
    if FGame.SiloIntact(S) and FGame.SiloPos(S, MX, MY, MZ) then
    begin
      if (S = 1) and EnemyPosHiddenByFog(MX + 0.5, MZ + 0.5) then
        Continue;
      FSdfUnitData[Cnt * 15] := MX + 0.5;
      if FGame.HeightValid then
        FSdfUnitData[Cnt * 15 + 1] := FGame.TerrainY(MX, MZ)
      else
        FSdfUnitData[Cnt * 15 + 1] := MY + 1.0;
      FSdfUnitData[Cnt * 15 + 2] := MZ + 0.5;
      FSdfUnitData[Cnt * 15 + 3] := 0;              // heading unused
      FSdfUnitData[Cnt * 15 + 4] := 32.0 + S;      // bit5 silo, bit0 enemy
      FSdfUnitData[Cnt * 15 + 5] := 0;
      FSdfUnitData[Cnt * 15 + 6] := 0;
      FSdfUnitData[Cnt * 15 + 7] := 0;
      FSdfUnitData[Cnt * 15 + 8] := 0;
      FSdfUnitData[Cnt * 15 + 9] := 0;
      FSdfUnitData[Cnt * 15 + 10] := 0;
      FSdfUnitData[Cnt * 15 + 11] := 0;
      FSdfUnitData[Cnt * 15 + 12] := 0;             // silos sit level
      FSdfUnitData[Cnt * 15 + 13] := 0;
      FSdfUnitData[Cnt * 15 + 14] := 1.0;           // silos render undamaged
      Inc(Cnt);
    end;
  end;
  FSdfUnitCount := Cnt;
  if Cnt > 0 then
  begin
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FSdfUnitBuf);
    glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, NativeInt(Cnt * SDF_UNIT_FLOATS * 4), @FSdfUnitData[0]);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
  end;
end;
{ Uploads the TRACK MARKS (ring buffer, 96 records of X, Z, DirX, DirZ,
  Width, Age, MaxAge) and the FLAT DUST PUFFS (32 records of X, Y, Z,
  Radius, Age, MaxAge + pad) of the game layer into the FX SSBO
  (binding 11). Both live counts ride at the head of their section -
  SRC_RENDER reads them and the layout mirrors the shader constants
  (FX_DUST_BASE = 2 + 96 * 7 = 674). Pure render data: the records age in
  the game layer and never touch a single voxel. }

procedure TSkiaCatlingCommando3D.UploadFxBuffers;
var
  I, Cnt, DCnt: Integer;
  TM: TSbxTrackMark;
  DP: TSbxDustPuff;
begin
  if not FFxDirty then
    Exit;
  FFxDirty := False;
  FillChar(FFxData[0], SizeOf(FFxData), 0);
  Cnt := FGame.TrackCount;
  if Cnt > FX_TRACK_MAX then
    Cnt := FX_TRACK_MAX;
  FFxData[0] := Cnt;
  for I := 0 to Cnt - 1 do
  begin
    TM := FGame.Tracks[I];
    FFxData[1 + I * FX_REC_FLOATS] := TM.X;
    FFxData[1 + I * FX_REC_FLOATS + 1] := TM.Z;
    FFxData[1 + I * FX_REC_FLOATS + 2] := TM.DirX;
    FFxData[1 + I * FX_REC_FLOATS + 3] := TM.DirZ;
    FFxData[1 + I * FX_REC_FLOATS + 4] := TM.Width;
    FFxData[1 + I * FX_REC_FLOATS + 5] := TM.Age;
    FFxData[1 + I * FX_REC_FLOATS + 6] := TM.MaxAge;
  end;
  DCnt := FGame.DustCount;
  if DCnt > FX_DUST_MAX then
    DCnt := FX_DUST_MAX;
  FFxData[FX_DUST_BASE] := DCnt;
  for I := 0 to DCnt - 1 do
  begin
    DP := FGame.Dust[I];
    FFxData[FX_DUST_BASE + 1 + I * FX_REC_FLOATS] := DP.X;
    FFxData[FX_DUST_BASE + 1 + I * FX_REC_FLOATS + 1] := DP.Y;
    FFxData[FX_DUST_BASE + 1 + I * FX_REC_FLOATS + 2] := DP.Z;
    FFxData[FX_DUST_BASE + 1 + I * FX_REC_FLOATS + 3] := DP.Radius;
    FFxData[FX_DUST_BASE + 1 + I * FX_REC_FLOATS + 4] := DP.Age;
    FFxData[FX_DUST_BASE + 1 + I * FX_REC_FLOATS + 5] := DP.MaxAge;
    FFxData[FX_DUST_BASE + 1 + I * FX_REC_FLOATS + 6] := 0;
  end;
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FFxBuf);
  glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, SizeOf(FFxData), @FFxData[0]);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
end;
{ Uploads the live point flashes of the game layer pool into the flash
  uniforms (vec4 arrays posAndRadius / colorAndIntensity, up to 8 slots). }

procedure TSkiaCatlingCommando3D.UploadFlashes;
var
  Cnt: Integer;
begin
  Cnt := FillFlashStaging;
  glUniform1i(FLocR_FlashCount, Cnt);
  if Cnt > 0 then
  begin
    glUniform4fv(FLocR_FlashPosRad, Cnt, @FFlashPosRad[0]);
    glUniform4fv(FLocR_FlashColInt, Cnt, @FFlashColInt[0]);
  end;
end;
{ Copies the live flash slots into the shared staging arrays; returns the
  number of active slots (both the render upload and the physics snow melt
  read the same values). }

function TSkiaCatlingCommando3D.FillFlashStaging: Integer;
var
  I, Cnt: Integer;
  F: TSBXFlash;
begin
  Cnt := FGame.FlashCount;
  if Cnt > SBX_FLASH_MAX then
    Cnt := SBX_FLASH_MAX;
  for I := 0 to Cnt - 1 do
  begin
    F := FGame.Flashes[I];
    FFlashPosRad[I * 4] := F.X;
    FFlashPosRad[I * 4 + 1] := F.Y;
    FFlashPosRad[I * 4 + 2] := F.Z;
    FFlashPosRad[I * 4 + 3] := F.Radius;
    FFlashColInt[I * 4] := F.R;
    FFlashColInt[I * 4 + 1] := F.G;
    FFlashColInt[I * 4 + 2] := F.B;
    FFlashColInt[I * 4 + 3] := F.Intensity;
  end;
  Result := Cnt;
end;
{ Resolves the Settings weather mode to the shader value (0 clear, 1 rain,
  2 snow) - Auto derives the value from the active biome. }

function TSkiaCatlingCommando3D.ResolveWeather: Integer;
var
  SettingsLocal: TCommandSettings;
begin
  Result := 0;
  FParamLock.Acquire;
  try
    SettingsLocal := FSettings;
  finally
    FParamLock.Release;
  end;
  if SettingsLocal.WeatherMode = 2 then
    Result := 1
  else if SettingsLocal.WeatherMode = 3 then
    Result := 2
  else if SettingsLocal.WeatherMode = 0 then
  begin
    if FMapBiome = 1 then
      Result := 1
    else if FMapBiome = 3 then
      Result := 2;
  end;
end;
{ Publishes the brief OpenRA import status line: DrawHUD shows it for a
  few seconds (frame counter), both the click path and the worker load
  path report through the param lock. }

procedure TSkiaCatlingCommando3D.SetOpenRAStatus(const AMsg: string);
begin
  FParamLock.Acquire;
  try
    FOpenRAStatus := AMsg;
    FOpenRAStatusFrames := 240;
  finally
    FParamLock.Release;
  end;
end;
{ Copies the hybrid SDF tree anchors of the game layer into the tree SSBO
  (binding 13) - one 8-float record per tree. }

procedure TSkiaCatlingCommando3D.UploadTrees;
var
  I, Cnt: Integer;
  T: TSBXTree;
begin
  glUniform1i(FLocR_TreeCount, FTreeCount);
  if not FTreesDirty then
    Exit;
  FTreesDirty := False;
  Cnt := FGame.TreeCount;
  if Cnt > MAX_TREES then
    Cnt := MAX_TREES;
  for I := 0 to Cnt - 1 do
  begin
    T := FGame.Trees[I];
    FTreeData[I * TREE_FLOATS] := T.X;
    FTreeData[I * TREE_FLOATS + 1] := T.Y;
    FTreeData[I * TREE_FLOATS + 2] := T.Z;
    FTreeData[I * TREE_FLOATS + 3] := T.CrownR;
    FTreeData[I * TREE_FLOATS + 4] := T.TrunkH;
    FTreeData[I * TREE_FLOATS + 5] := T.Phase;
    if T.Palm then
      FTreeData[I * TREE_FLOATS + 6] := 1.0
    else
      FTreeData[I * TREE_FLOATS + 6] := 0.0;
    FTreeData[I * TREE_FLOATS + 7] := 0;
  end;
  FTreeCount := Cnt;
  glUniform1i(FLocR_TreeCount, Cnt);
  if Cnt > 0 then
  begin
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FTreeBuf);
    glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, NativeInt(Cnt * TREE_FLOATS * 4), @FTreeData[0]);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
  end;
end;
{ Fills the projectile trail SSBO (binding 15) with the ACTIVE projectiles
  of the game layer: position, velocity, kind + team (0 mortar, 1 rocket,
  2 shell, +8 while enemy), flight age and the mortar payload id. Enemy
  shots hidden by the fog of war are skipped so no tracer betrays an
  unseen attacker. SRC_RENDER shades the soft volumetric glow trail from
  these records (hot core + fiery halo along the recent flight path). }

procedure TSkiaCatlingCommando3D.UploadProjTrails;
var
  I, Cnt: Integer;
  P: TSbxProjectile;
  KindVal: Single;
begin
  Cnt := 0;
  for I := 0 to FGame.ProjCount - 1 do
  begin
    if Cnt >= MAX_PROJ_TRAILS then
      Break;
    P := FGame.Projs[I];
    if P.Enemy and EnemyProjHiddenByFog(P) then
      Continue;
    case P.Kind of
      pkMortar:
        KindVal := 0.0;
      pkRocket:
        KindVal := 1.0;
    else
      KindVal := 2.0;   // tank shell (pkShell / pkEnemyShell)
    end;
    if P.Enemy then
      KindVal := KindVal + 8.0;
    FProjTrailData[Cnt * PROJ_TRAIL_FLOATS] := P.X;
    FProjTrailData[Cnt * PROJ_TRAIL_FLOATS + 1] := P.Y;
    FProjTrailData[Cnt * PROJ_TRAIL_FLOATS + 2] := P.Z;
    FProjTrailData[Cnt * PROJ_TRAIL_FLOATS + 3] := P.VX;
    FProjTrailData[Cnt * PROJ_TRAIL_FLOATS + 4] := P.VY;
    FProjTrailData[Cnt * PROJ_TRAIL_FLOATS + 5] := P.VZ;
    FProjTrailData[Cnt * PROJ_TRAIL_FLOATS + 6] := KindVal;
    FProjTrailData[Cnt * PROJ_TRAIL_FLOATS + 7] := P.Age;
    Inc(Cnt);
  end;
  FProjTrailCount := Cnt;
  glUniform1i(FLocR_ProjCount, Cnt);
  if Cnt > 0 then
  begin
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FProjTrailBuf);
    glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, NativeInt(Cnt * PROJ_TRAIL_FLOATS * 4), @FProjTrailData[0]);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
  end;
end;
{ =============================================================================
  OPTIONAL LOCAL .GLB SOLDIER MODELS (SRC_MODELS)
  Side 0 reads models\toon_cat_free.glb (the friendly Catlings), side 1
  reads models\Rat.glb (the enemy Ratlings). Each side resolves
  independently: a missing file or an empty point set keeps the procedural
  catling SDF of that side untouched. The loader exports Z-up coordinates;
  the normalization converts them to the upright Y-up unit frame (forward
  +X, min Y at 0, XZ centred) and scales the cloud to the catling bounding
  size. Untextured near-white samples take a solid per-side base colour
  with subtle vertical shading so the silhouette reads solidly against
  bright sand; the render pass splats the points as depth-tested solid
  discs against the voxel terrain while hitboxes, voxel mask damage, HP,
  movement and firing stay driven by the regular unit state.
============================================================================= }

{ Loads one side's .glb into the flat point array and returns the point
  count plus the normalized local extents (maximum height and length;
  0 count = keep the procedural fallback for that side). The marked block
  is the ONLY place that touches Yutani.MeshLoader - it calls the static
  loader with the documented options and reads its particle point list. }

function TSkiaCatlingCommando3D.LoadSideModelPoints(const APath: string; ASide: Integer; out APtCount: Integer; out AMaxLocalY: Single; out AMaxLocalLen: Single): Boolean;
var
  Opts: TMeshLoadOptions;
  Raw: TArray<TMeshParticlePoint>;
  I, N, Base: Integer;
  MinX, MaxX, MinY, MaxY, MinZ, MaxZ, Ex, Ey, Ez, Scl, Cx, Cz: Single;
  RX, RY, RZ: Single;
  Col: Cardinal;
  CR, CG, CB, CA: Single;
  Skip: Integer;
  Shade, RelY: Single;
  { Solid base colours of the two sides: warm tabby orange for the player
    Catlings, slate grey for the enemy Ratlings - untextured near-white
    samples wear them so the models read as solid bodies. }
const
  BASE_R: array[0..1] of Single = (0.86, 0.36);
  BASE_G: array[0..1] of Single = (0.46, 0.34);
  BASE_B: array[0..1] of Single = (0.16, 0.38);
begin
  Result := False;
  APtCount := 0;
  AMaxLocalY := 0;
  AMaxLocalLen := 0;
  if (APath = '') or (not FileExists(APath)) then
    Exit;
  { ---- Yutani.MeshLoader call -------------------------------------------- }
  Opts := TMeshLoadOptions.Default;
  Opts.Step := 1;                 // keep every sampled point
  Opts.FlipY := False;            // the Z-up conversion below handles up
  Opts.ExcludeKeywords := nil;    // no keyword filtering
  Opts.DetectBodyParts := False;  // plain point cloud
  Opts.RecomputeNormals := True;  // normals only matter inside the loader
  Raw := TYutaniMeshLoader.LoadFromFile(APath, Opts).Points;
  { ------------------------------------------------------------------------ }
  N := Length(Raw);
  if N < 8 then
    Exit;   // degenerate set - keep the procedural catling of this side
  { point budget: decimate evenly when the model exceeds the SSBO share }
  Skip := (N + MAX_MODEL_PTS - 1) div MAX_MODEL_PTS;
  if Skip < 1 then
    Skip := 1;
  { Bounding box in the CONVERTED upright frame. The loader exports
    Z-up coordinates; the mapping
        x' =  y,  y' = -z,  z' = -x
    turns them into the upright Y-up unit frame with the model nose along
    +X (the direction every unit heading points). }
  MinX := 1e9;
  MaxX := -1e9;
  MinY := 1e9;
  MaxY := -1e9;
  MinZ := 1e9;
  MaxZ := -1e9;
  for I := 0 to N - 1 do
  begin
    if ASide = 0 then
    begin
      RX := Raw[I].Position.Y;      // x' = export Y (forward)
      RY := -Raw[I].Position.Z;     // y' = -export Z (upright)
      RZ := -Raw[I].Position.X;     // z' = -export X (side)
    end
    else
    begin
      RX := Raw[I].Position.Z;      // x' = export Z (forward)
      RY := Raw[I].Position.Y;      // y' = export Y (upright)
      RZ := -Raw[I].Position.X;     // z' = -export X (side)
    end;
    if RX < MinX then
      MinX := RX;
    if RX > MaxX then
      MaxX := RX;
    if RY < MinY then
      MinY := RY;
    if RY > MaxY then
      MaxY := RY;
    if RZ < MinZ then
      MinZ := RZ;
    if RZ > MaxZ then
      MaxZ := RZ;
  end;

  Ex := Max(MaxX - MinX, 0.001);
  Ey := Max(MaxY - MinY, 0.001);
  Ez := Max(MaxZ - MinZ, 0.001);
  { uniform scale to the catling bounding size: the horizontal extent maps
    to ~2.2 voxels and the height stays under ~1.7 voxels }
  Scl := Min(2.2 / Max(Ex, Ez), 1.7 / Ey);
  Cx := (MinX + MaxX) * 0.5;
  Cz := (MinZ + MaxZ) * 0.5;
  AMaxLocalY := Ey * Scl;   // max normalized local height above the paws
  AMaxLocalLen := Max(Ex, Ez) * Scl;   // max normalized horizontal length
  { fill the flat upload array (8 floats per point: x, y, z, r, g, b, a,
    spare) at the side's own offset of the shared SSBO }
  Base := ASide * MAX_MODEL_PTS * MODEL_PT_FLOATS;
  APtCount := 0;
  for I := 0 to N - 1 do
  begin
    if (I mod Skip) <> 0 then
      Continue;
    if APtCount >= MAX_MODEL_PTS then
      Break;
    if ASide = 0 then
    begin
      RX := (Raw[I].Position.Y - Cx) * Scl;      // x' = export Y (centred)
      RY := (-Raw[I].Position.Z - MinY) * Scl;   // min Y rests exactly at 0
      RZ := (-Raw[I].Position.X - Cz) * Scl;     // z' = -export X (centred)
    end
    else
    begin
      RX := (Raw[I].Position.Z - Cx) * Scl;      // x' = export Z (centred)
      RY := (Raw[I].Position.Y - MinY) * Scl;    // min Y rests exactly at 0
      RZ := (-Raw[I].Position.X - Cz) * Scl;     // z' = -export X (centred)
    end;
    Col := Raw[I].Color;
    { colour unpack ($AARRGGBB): the loader packs RGBA into one cardinal }
    CR := ((Col shr 16) and $FF) / 255.0;
    CG := ((Col shr 8) and $FF) / 255.0;
    CB := (Col and $FF) / 255.0;
    CA := ((Col shr 24) and $FF) / 255.0;
    { Untextured near-white samples wear the solid per-side base colour,
      modulated by subtle vertical shading from the local height (0.72 near
      the paws up to 1.08 along the back and ears) so the silhouette reads
      solidly against bright sand; textured samples keep their own colour
      with the same vertical shading. }
    RelY := RY / Max(AMaxLocalY, 0.001);
    Shade := 0.72 + 0.36 * EnsureRange(RelY, 0.0, 1.0);
    if (CR > 0.94) and (CG > 0.94) and (CB > 0.94) then
    begin
      CR := BASE_R[ASide];
      CG := BASE_G[ASide];
      CB := BASE_B[ASide];
      CA := 1.0;
    end;
    CR := CR * Shade;
    CG := CG * Shade;
    CB := CB * Shade;
    FModelPtData[Base + APtCount * MODEL_PT_FLOATS] := RX;
    FModelPtData[Base + APtCount * MODEL_PT_FLOATS + 1] := RY;
    FModelPtData[Base + APtCount * MODEL_PT_FLOATS + 2] := RZ;
    FModelPtData[Base + APtCount * MODEL_PT_FLOATS + 3] := CR;
    FModelPtData[Base + APtCount * MODEL_PT_FLOATS + 4] := CG;
    FModelPtData[Base + APtCount * MODEL_PT_FLOATS + 5] := CB;
    FModelPtData[Base + APtCount * MODEL_PT_FLOATS + 6] := CA;
    FModelPtData[Base + APtCount * MODEL_PT_FLOATS + 7] := 0;
    Inc(APtCount);
  end;

  Result := APtCount > 0;
end;
{ Probes both side model files once during startup and resolves each side
  independently: a loaded set stores its point count, uniform scale, the
  normalized extents and the local Y of the diegetic HP collar strip
  (seated flush on the mid-back saddle of the normalized model); a missing
  file keeps FModelSide False so the procedural catling SDF of that side
  keeps rendering. }

procedure TSkiaCatlingCommando3D.LoadSideModels;
var
  S, Cnt: Integer;
  MaxLY, MaxLL: Single;
  Path: string;
begin
  for S := 0 to 1 do
  begin
    if S = 0 then
      Path := ExtractFilePath(ParamStr(0)) + 'models\toon_cat_free.glb'
    else
      Path := ExtractFilePath(ParamStr(0)) + 'models\Rat.glb';
    FModelSide[S] := False;
    FModelPtCount[S] := 0;
    FModelScale[S] := 1.0;
    FModelStripY[S] := 0.8;
    MaxLY := 0;
    MaxLL := 0;
    if LoadSideModelPoints(Path, S, Cnt, MaxLY, MaxLL) then
    begin
      FModelSide[S] := True;
      FModelPtCount[S] := Cnt;
      { the splat scale of the normalized set: the points are already in
        catling-sized local units (length ~2.2, height <= 1.7), so the
        world scale maps them straight onto the voxel grid }
      FModelScale[S] := 1.0;
      { normalized extents feed the shader coat / eye / gait thresholds
        and the per-side uniform upload }
      FModelMaxLY[S] := MaxLY;
      FModelMaxLen[S] := MaxLL;
      { HP collar strip seats flush on the MID-BACK saddle (56% of the
        local height) so the diegetic bar rests on the torso instead of
        floating above the neck; the shader shifts its local X slightly
        rearward onto the saddle }
      if S = 0 then
        FModelStripY[S] := MaxLY * 0.68
      else
        FModelStripY[S] := MaxLY * 0.64;

    end;
  end;
end;
{ Fills the per-frame transform records of every living sukSoldier of a
  modelled side (16 floats each, see SRC_MODELS) with the tick-interpolated
  position / heading, the team tint, the hp fraction, the state flags
  (enemy / hidden / selected / zoomies / moving), the strip seat, the
  deterministic serial seed and the measured speed. Modelled soldiers are
  skipped in UploadSdfUnits - this pass replaces their procedural SDF. }

procedure TSkiaCatlingCommando3D.UploadModels(const Eye, Fwd: TVec3; Alpha: Single);
var
  I, Cnt, S: Integer;
  U: TSbxUnit;
  ICX, IPY, ICZ, IAng: Single;
  DX, DY, DZ: Single;
  Flags: Single;

  function LerpAngle(A, B, T: Single): Single;
  var
    D: Single;
  begin
    D := B - A;
    while D > PI do
      D := D - 2 * PI;
    while D < -PI do
      D := D + 2 * PI;
    Result := A + D * T;
  end;

begin
  Cnt := 0;
  FModelSplatTotal := 0;
  UploadPropClouds;
  if FModelSide[0] or FModelSide[1] then
    for I := 0 to FGame.UnitCount - 1 do
    begin
      if Cnt >= MAX_MODEL_UNITS then
        Break;
      U := FGame.Units[I];
      if U.Dying or (U.Kind <> sukSoldier) then
        Continue;
      S := U.Side;
      if (not FModelSide[S]) then
        Continue;
    { fog of war: enemy Ratling models stay hidden outside active sight,
      exactly like their SDF markers and minimap dots }
      if U.IsEnemy and EnemyHiddenByFog(U) then
        Continue;
    { camera prefilter in VOXEL units (same thresholds as UploadSdfUnits) }
      DX := (U.CX * VOXEL_WORLD + FBoxMinX - Eye.X) / VOXEL_WORLD;
      DY := (U.PosY * VOXEL_WORLD + FBoxMinY - Eye.Y) / VOXEL_WORLD;
      DZ := (U.CZ * VOXEL_WORLD + FBoxMinZ - Eye.Z) / VOXEL_WORLD;
      if (DX * Fwd.X + DY * Fwd.Y + DZ * Fwd.Z) < -4.0 then
        Continue;
      if Sqrt(DX * DX + DY * DY + DZ * DZ) > (FTMax + 8.0) then
        Continue;
    { tick interpolation mirrors UploadSdfUnits }
      ICX := U.PrevCX + (U.CX - U.PrevCX) * Alpha;
      IPY := U.PrevPosY + (U.PosY - U.PrevPosY) * Alpha;
      ICZ := U.PrevCZ + (U.CZ - U.PrevCZ) * Alpha;
      IAng := LerpAngle(U.PrevAngle, U.Angle, Alpha);
    { flags: bit0 enemy, bit1 hidden from the player (tunnel stealth),
      bit2 selected (subtle brightness lift only - the ground selection
      ring already marks selection), bit3 zoomies (fast tail wag),
      bit4 moving (leg stride gate) }
      Flags := 0;
      if U.IsEnemy then
        Flags := 1;
      if U.IsEnemy and (not FGame.IsUnitSpottedBySide(U, 0)) then
        Flags := Flags + 2;
      if (not U.IsEnemy) and U.Selected then
        Flags := Flags + 4;
      if U.ZoomieTimer <> 0 then
        Flags := Flags + 8;
      if U.CurSpeed > 0.1 then
        Flags := Flags + 16;
      FModelXfData[Cnt * MODEL_XF_FLOATS] := ICX;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 1] := IPY;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 2] := ICZ;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 3] := IAng;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 4] := FModelScale[S];
      if U.IsEnemy then
      begin
      { enemy Ratlings tint red, friendly Catlings cyan - the model base
        colours stay dominant }
        FModelXfData[Cnt * MODEL_XF_FLOATS + 5] := 0.90;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 6] := 0.24;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 7] := 0.14;
      end
      else
      begin
        FModelXfData[Cnt * MODEL_XF_FLOATS + 5] := 0.20;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 6] := 0.80;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 7] := 0.95;
      end;
    { subtle tint amount - selected friendly Catlings keep their natural
      coat and only lift in brightness (the shader reads the flag) }
      FModelXfData[Cnt * MODEL_XF_FLOATS + 8] := 0.15;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 9] := S * MAX_MODEL_PTS; // pt start
      FModelXfData[Cnt * MODEL_XF_FLOATS + 10] := FModelPtCount[S];
      FModelXfData[Cnt * MODEL_XF_FLOATS + 11] := ClampF(U.HP / Max(1.0, U.MaxHP), 0.0, 1.0);
      FModelXfData[Cnt * MODEL_XF_FLOATS + 12] := Flags;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 13] := FModelStripY[S];
    { deterministic seed (serial) drives the coat / stripe / phase pick,
      the measured speed drives the gait frequency }
      FModelXfData[Cnt * MODEL_XF_FLOATS + 14] := U.Serial;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 15] := U.CurSpeed;
      FModelSplatTotal := FModelSplatTotal + FModelPtCount[S] + 10;
      Inc(Cnt);
    end;
  { placement ghost + alive placed props ride the same record buffer }
  AppendPropModelRecords(Cnt);
  FModelXfCount := Cnt;
  if Cnt > 0 then
  begin
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FModelXfBuf);
    glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, NativeInt(Cnt * MODEL_XF_FLOATS * 4), @FModelXfData[0]);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
  end;
end;
{ Dispatches the SRC_MODELS splat pass over the final image: binds the
  point / transform SSBOs, the fog grid and the heightmap image (the voxel
  terrain depth oracle), mirrors the SRC_RENDER camera uniforms, feeds
  the gait clock (ATime, same clock as uTime of SRC_RENDER) and the
  per-side normalized extents, then runs one thread per model point / HP
  collar segment. The pass blends into imgOut in place, so a full image
  barrier follows before the readback. }

procedure TSkiaCatlingCommando3D.RunModelSplatPass(const Eye, Fwd, Right, Up: TVec3; SimW, SimH: Integer; FogOn: Integer; ATime: Double);
begin
  if (FModelProgram = 0) or (FModelSplatTotal <= 0) then
    Exit;
  glUseProgram(FModelProgram);
  { the splats blend into the image SRC_RENDER just wrote (read + write) }
  glBindImageTexture(0, FOutputTex, 0, 0, 0, GL_READ_WRITE, GL_RGBA8);
  { heightmap image: topmost solid voxel Y per column - the occlusion
    oracle of every splat (hills, walls, tree debris) }
  glBindImageTexture(2, FHeightTex, 0, 0, 0, GL_READ_ONLY, GL_R8UI);
  if FFogBuf <> 0 then
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, FFogBuf);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 1, FModelPtBuf);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 2, FModelXfBuf);

  glUniform2f(FLocM_Res, SimW, SimH);
  glUniform3f(FLocM_CamPos, Eye.X, Eye.Y, Eye.Z);
  glUniform3f(FLocM_CamFwd, Fwd.X, Fwd.Y, Fwd.Z);
  glUniform3f(FLocM_CamRight, Right.X, Right.Y, Right.Z);
  glUniform3f(FLocM_CamUp, Up.X, Up.Y, Up.Z);
  glUniform2f(FLocM_TanFov, FCamTanX, FCamTanY);
  glUniform3i(FLocM_Grid, FGridX, FGridY, FGridZ);
  glUniform1i(FLocM_UnitCount, FModelXfCount);
  glUniform1i(FLocM_FogActive, FogOn);
  { gait clock of the tail wag / leg stride / body bob (matches uTime of
    SRC_RENDER so the animation clocks stay in step) }
  glUniform1f(FLocM_Time, ATime);
  { normalized extents of each side's cloud (max local Y, max local len) }
  glUniform2f(FLocM_Dim0, FModelMaxLY[0], FModelMaxLen[0]);
  glUniform2f(FLocM_Dim1, FModelMaxLY[1], FModelMaxLen[1]);
  glDispatchCompute((FModelSplatTotal + 63) div 64, 1, 1);
  glMemoryBarrier(GL_SHADER_IMAGE_ACCESS_BARRIER_BIT);
  glUseProgram(0);
end;
{ =============================================================================
  BUILD TAB PROPS - placement preview, placed instances, cloud cache
  The ghost and every alive placed instance ride the regular SRC_MODELS
  record buffer (bit5 of the flags marks a prop record so the shader
  skips the catling coat / eyes / tail blocks). Point clouds live in the
  shared ModelPts SSBO behind the two side models; one cache slot per
  unique .glb, round-robin replaced past PROP_CLOUD_SLOTS.
============================================================================= }

function TSkiaCatlingCommando3D.LoadPropCloudPoints(const APath: string; Slot: Integer; out APtCount: Integer; out ARadius: Single): Boolean;
var
  Opts: TMeshLoadOptions;
  Raw: TArray<TMeshParticlePoint>;
  I, N, Base, SrcIdx: Integer;
  MinX, MaxX, MinY, MaxY, MinZ, MaxZ, Ex, Ey, Ez, Scl, Cx, Cz: Single;
  RX, RY, RZ: Single;
  Col: Cardinal;
  CR, CG, CB, CA, RelY, Shade: Single;
begin
  Result := False;
  APtCount := 0;
  ARadius := 0;
  if (APath = '') or (not FileExists(APath)) then
    Exit;
  { ---- Yutani.MeshLoader call -------------------------------------------- }
  Opts := TMeshLoadOptions.Default;
  Opts.Step := 1;                 // keep every sampled point
  Opts.FlipY := False;            // glTF assets are already Y-up
  Opts.ExcludeKeywords := nil;    // no keyword filtering
  Opts.DetectBodyParts := False;  // plain point cloud
  Opts.RecomputeNormals := True;  // normals only matter inside the loader
  Opts.SurfaceSamples := MAX_MODEL_PTS;
  Raw := TYutaniMeshLoader.LoadFromFile(APath, Opts).Points;
  { ------------------------------------------------------------------------ }
  N := Length(Raw);
  if N < 8 then
    Exit;   // degenerate set - the entry keeps out of the cache
  { glTF props use standard Y-up coordinates: centre XZ and rest min Y at 0. }
  MinX := 1e9;
  MaxX := -1e9;
  MinY := 1e9;
  MaxY := -1e9;
  MinZ := 1e9;
  MaxZ := -1e9;
  for I := 0 to N - 1 do
  begin
    RX := Raw[I].Position.X;
    RY := Raw[I].Position.Y;
    RZ := Raw[I].Position.Z;
    if RX < MinX then
      MinX := RX;
    if RX > MaxX then
      MaxX := RX;
    if RY < MinY then
      MinY := RY;
    if RY > MaxY then
      MaxY := RY;
    if RZ < MinZ then
      MinZ := RZ;
    if RZ > MaxZ then
      MaxZ := RZ;
  end;
  Ex := Max(MaxX - MinX, 0.001);
  Ey := Max(MaxY - MinY, 0.001);
  Ez := Max(MaxZ - MinZ, 0.001);
  { uniform scale: the largest horizontal extent maps to the prop target
    footprint, the proportional height caps at PROP_MAX_HEIGHT so tall
    towers still fit under the grid ceiling }
  Scl := Min(PROP_TARGET_EXTENT / Max(Ex, Ez), PROP_MAX_HEIGHT / Ey);
  Cx := (MinX + MaxX) * 0.5;
  Cz := (MinZ + MaxZ) * 0.5;
  ARadius := Max(Ex, Ez) * Scl * 0.5 + 0.25;
  Base := Slot * MAX_MODEL_PTS * MODEL_PT_FLOATS;
  APtCount := 0;
  for I := 0 to Min(N, MAX_MODEL_PTS) - 1 do
  begin
    { Proportional index mapping avoids periodic modulo gaps on ordered meshes. }
    if N <= MAX_MODEL_PTS then
      SrcIdx := I
    else
      SrcIdx := (Int64(I) * N) div MAX_MODEL_PTS;
    RX := (Raw[SrcIdx].Position.X - Cx) * Scl;
    RY := (Raw[SrcIdx].Position.Y - MinY) * Scl + 1.05;
    RZ := (Raw[SrcIdx].Position.Z - Cz) * Scl;
    { colour unpack ($AARRGGBB): the loader packs RGBA into one cardinal;
      near-white untextured samples receive a height-shaded stone tone }
    Col := Raw[SrcIdx].Color;
    CR := ((Col shr 16) and $FF) / 255.0;
    CG := ((Col shr 8) and $FF) / 255.0;
    CB := (Col and $FF) / 255.0;
    CA := 1.0;
    if (CR > 0.94) and (CG > 0.94) and (CB > 0.94) then
    begin
      RelY := EnsureRange((Raw[SrcIdx].Position.Y - MinY) / Ey, 0.0, 1.0);
      Shade := 0.65 + 0.42 * RelY;
      CR := 0.74 * Shade;
      CG := 0.71 * Shade;
      CB := 0.66 * Shade;
    end;
    FPropCloudData[Base + APtCount * MODEL_PT_FLOATS] := RX;
    FPropCloudData[Base + APtCount * MODEL_PT_FLOATS + 1] := RY;
    FPropCloudData[Base + APtCount * MODEL_PT_FLOATS + 2] := RZ;
    FPropCloudData[Base + APtCount * MODEL_PT_FLOATS + 3] := CR;
    FPropCloudData[Base + APtCount * MODEL_PT_FLOATS + 4] := CG;
    FPropCloudData[Base + APtCount * MODEL_PT_FLOATS + 5] := CB;
    FPropCloudData[Base + APtCount * MODEL_PT_FLOATS + 6] := CA;
    FPropCloudData[Base + APtCount * MODEL_PT_FLOATS + 7] := 0;
    Inc(APtCount);
  end;
  Result := APtCount > 0;
end;

function TSkiaCatlingCommando3D.FindPropCloudSlot(const APath: string): Integer;
var
  I: Integer;
begin
  Result := -1;
  for I := 0 to PROP_CLOUD_SLOTS - 1 do
    if (FPropCloudPath[I] <> '') and SameText(FPropCloudPath[I], APath) then
      Exit(I);
end;

function TSkiaCatlingCommando3D.PropCloudSlotFor(const APath: string): Integer;
var
  I, Cnt: Integer;
  Rad: Single;
begin
  { self-locking (the critical section re-enters the owning thread, so a
    caller that already holds the lock is safe): the registry is written
    from the main-thread browser pick and from the worker placement /
    import alike }
  FParamLock.Acquire;
  try
    Result := FindPropCloudSlot(APath);
    if Result >= 0 then
      Exit;
    if (APath = '') or (not FileExists(APath)) then
      Exit(-1);
    Result := FPropCloudNext;
    FPropCloudNext := (FPropCloudNext + 1) mod PROP_CLOUD_SLOTS;
    Cnt := 0;
    Rad := 0;
    if not LoadPropCloudPoints(APath, Result, Cnt, Rad) then
    begin
      { a failed load leaves the slot empty so the next model reuses it }
      FPropCloudPath[Result] := '';
      FPropCloudPts[Result] := 0;
      FPropCloudRadius[Result] := 0;
      Exit(-1);
    end;
    FPropCloudPath[Result] := APath;
    FPropCloudPts[Result] := Cnt;
    FPropCloudRadius[Result] := Rad;
    FPropCloudDirty := True;
    { Re-point every alive prop that still matches the registered path and
      drop the ones whose cached slot now serves a different model
      (round-robin eviction); AppendPropModelRecords then resolves each
      slot in O(1). }
    for I := 0 to High(FPlacedProps) do
      if FPlacedProps[I].Alive then
      begin
        if SameText(FPlacedProps[I].ModelPath, APath) then
          FPlacedProps[I].CloudSlot := Result
        else if FPlacedProps[I].CloudSlot = Result then
          FPlacedProps[I].CloudSlot := -1;
      end;
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaCatlingCommando3D.UploadPropClouds;
begin
  FParamLock.Acquire;
  try
    if (not FPropCloudDirty) or (FModelPtBuf = 0) then
      Exit;
    FPropCloudDirty := False;
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FModelPtBuf);
    glBufferSubData(GL_SHADER_STORAGE_BUFFER, 2 * MAX_MODEL_PTS * MODEL_PT_FLOATS * 4, PROP_CLOUD_SLOTS * MAX_MODEL_PTS * MODEL_PT_FLOATS * 4, @FPropCloudData[0]);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
  finally
    FParamLock.Release;
  end;
end;

function TSkiaCatlingCommando3D.ResolvePropAnchor(out AX, AY, AZ: Single): Boolean;
var
  CX, CZ: Integer;
begin
  Result := False;
  { without a pick or live heightmap data there is no anchor - the preview
    and the placement simply idle instead of snapping to the origin }
  if (FPickMode <> 1) and (FPickMode <> 2) then
    Exit;
  if not FHeightValid then
    Exit;
  if FPickMode = 1 then
  begin
    CX := FPickX;
    CZ := FPickZ;
  end
  else
  begin
    CX := FPickGX;
    CZ := FPickGZ;
  end;
  { keep the whole cloud footprint inside the writable field }
  if (CX < 1) or (CX > FGridX - 2) or (CZ < 1) or (CZ > FGridZ - 2) then
    Exit;
  AX := CX + 0.5;
  AZ := CZ + 0.5;
  AY := FGame.TerrainY(CX, CZ);
  Result := True;
end;

procedure TSkiaCatlingCommando3D.PlacePropAtAnchor;
var
  N, Slot: Integer;
  AX, AY, AZ, YawDeg: Single;
  SelPath, SelLabel: string;
begin
  FParamLock.Acquire;
  try
    SelPath := FSelectedPropPath;
    SelLabel := FSelectedPropLabel;
    YawDeg := FPropPlaceYaw;
  finally
    FParamLock.Release;
  end;
  if (SelPath = '') or (Length(FPlacedProps) >= MAX_PLACED_PROPS) then
    Exit;
  if not ResolvePropAnchor(AX, AY, AZ) then
    Exit;
  Slot := PropCloudSlotFor(SelPath);
  if Slot < 0 then
    Exit;
  N := Length(FPlacedProps);
  SetLength(FPlacedProps, N + 1);
  FPlacedProps[N].ID := FNextPropID;
  Inc(FNextPropID);
  FPlacedProps[N].ModelPath := SelPath;
  FPlacedProps[N].LabelName := SelLabel;
  FPlacedProps[N].X := AX;
  FPlacedProps[N].Y := AY;
  FPlacedProps[N].Z := AZ;
  FPlacedProps[N].Yaw := YawDeg;
  FParamLock.Acquire;
  try
    FPlacedProps[N].Radius := FPropCloudRadius[Slot];
  finally
    FParamLock.Release;
  end;
  { bigger props soak more damage before they burst }
  FPlacedProps[N].MaxHP := 80.0 + FPlacedProps[N].Radius * 24.0;
  FPlacedProps[N].HP := FPlacedProps[N].MaxHP;
  FPlacedProps[N].Selected := False;
  FPlacedProps[N].Alive := True;
  FPlacedProps[N].CloudSlot := Slot;
end;

procedure TSkiaCatlingCommando3D.AppendPropModelRecords(var Cnt: Integer);
var
  I, Slot: Integer;
  Placing: Boolean;
  SelPath: string;
  AX, AY, AZ: Single;
  Flags, HPFrac: Single;
begin
  if Cnt >= MAX_MODEL_UNITS then
    Exit;
  FParamLock.Acquire;
  try
    { placement ghost: the picked entry renders as a cyan-tinted cloud at
      the live pick anchor, rotated by the current placement yaw }
    Placing := (FPage = 2) and (FSelectedPropPath <> '');
    if Placing then
    begin
      SelPath := FSelectedPropPath;
      Slot := -1;
      for I := 0 to PROP_CLOUD_SLOTS - 1 do
        if (FPropCloudPath[I] <> '') and SameText(FPropCloudPath[I], SelPath) then
        begin
          Slot := I;
          Break;
        end;
      if (Slot >= 0) and (Cnt < MAX_MODEL_UNITS) and ResolvePropAnchor(AX, AY, AZ) then
      begin
        FModelXfData[Cnt * MODEL_XF_FLOATS] := AX;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 1] := AY;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 2] := AZ;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 3] := DegToRad(FPropPlaceYaw);
        FModelXfData[Cnt * MODEL_XF_FLOATS + 4] := 1.0;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 5] := 0.30;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 6] := 0.85;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 7] := 1.00;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 8] := 0.55;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 9] := (2 + Slot) * MAX_MODEL_PTS;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 10] := FPropCloudPts[Slot];
        FModelXfData[Cnt * MODEL_XF_FLOATS + 11] := 1.0;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 12] := 32.0;   // bit5 prop record
        FModelXfData[Cnt * MODEL_XF_FLOATS + 13] := 0;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 14] := 0;
        FModelXfData[Cnt * MODEL_XF_FLOATS + 15] := 0;
        FModelSplatTotal := FModelSplatTotal + FPropCloudPts[Slot] + 10;
        Inc(Cnt);
      end;
    end;
    { alive placed instances: their cached cloud rotated by the saved yaw;
      a selected entry lifts in brightness exactly like a selected unit }
    for I := 0 to High(FPlacedProps) do
    begin
      if Cnt >= MAX_MODEL_UNITS then
        Break;
      if not FPlacedProps[I].Alive then
        Continue;
      Slot := FPlacedProps[I].CloudSlot;
      if (Slot < 0) or (Slot >= PROP_CLOUD_SLOTS) or (FPropCloudPts[Slot] <= 0) then
        Continue;   // cache slot not registered - placement / import fills it
      if FPlacedProps[I].MaxHP > 0 then
        HPFrac := ClampF(FPlacedProps[I].HP / FPlacedProps[I].MaxHP, 0.0, 1.0)
      else
        HPFrac := 1.0;
      Flags := 32.0;   // bit5 prop record
      if FPlacedProps[I].Selected then
        Flags := Flags + 4.0;
      FModelXfData[Cnt * MODEL_XF_FLOATS] := FPlacedProps[I].X;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 1] := FPlacedProps[I].Y;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 2] := FPlacedProps[I].Z;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 3] := DegToRad(FPlacedProps[I].Yaw);
      FModelXfData[Cnt * MODEL_XF_FLOATS + 4] := 1.0;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 5] := 0.30;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 6] := 0.85;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 7] := 1.00;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 8] := 0.0;   // natural colours
      FModelXfData[Cnt * MODEL_XF_FLOATS + 9] := (2 + Slot) * MAX_MODEL_PTS;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 10] := FPropCloudPts[Slot];
      FModelXfData[Cnt * MODEL_XF_FLOATS + 11] := HPFrac;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 12] := Flags;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 13] := 0;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 14] := FPlacedProps[I].ID;
      FModelXfData[Cnt * MODEL_XF_FLOATS + 15] := 0;
      FModelSplatTotal := FModelSplatTotal + FPropCloudPts[Slot] + 10;
      Inc(Cnt);
    end;
  finally
    FParamLock.Release;
  end;
end;


{ Fills one contact-shadow record per living unit the player side can
  currently see (soldiers, tanks and helis alike): the record carries the
  ground contact point (X, Z and the terrain surface Y under the unit),
  the height above that surface, the per-kind footprint radius and the
  kind id. Units under a covered bore (a terrain roof more than 3 voxels
  above their head) and enemy units the player cannot currently see get
  no record at all - a hidden unit never casts a telltale shadow on the
  hill above it or inside unsighted fog. }
procedure TSkiaCatlingCommando3D.UploadShadows(const Eye, Fwd: TVec3);
var
  I, Cnt: Integer;
  U: TSbxUnit;
  DX, DY, DZ, AGL, BaseR: Single;
  GroundY: Integer;
begin
  Cnt := 0;
  FShadowCount := 0;
  if not FGame.HeightValid then
    Exit;   // no terrain data - no grounded shadows
  for I := 0 to FGame.UnitCount - 1 do
  begin
    if Cnt >= MAX_SHADOW_RECS then
      Break;
    U := FGame.Units[I];
    if U.Dying or (U.Kind = sukTank) then
      Continue;

    { interior cockpit view: the controlled heli casts no contact shadow -
      the dark ellipse directly beneath the cockpit camera would sit in
      the middle of the forward view }
    if (FControlCam = 2) and (U = FGame.ControlledUnit) then
      Continue;
    { enemy shadows only while the player side actually sees the unit -
      an unspotted enemy must not betray its position through its shadow }
    if U.IsEnemy and EnemyHiddenByFog(U) then
      Continue;
    { camera prefilter in VOXEL units (same thresholds as the model pass) }
    DX := (U.CX * VOXEL_WORLD + FBoxMinX - Eye.X) / VOXEL_WORLD;
    DY := (U.PosY * VOXEL_WORLD + FBoxMinY - Eye.Y) / VOXEL_WORLD;
    DZ := (U.CZ * VOXEL_WORLD + FBoxMinZ - Eye.Z) / VOXEL_WORLD;
    if (DX * Fwd.X + DY * Fwd.Y + DZ * Fwd.Z) < -4.0 then
      Continue;
    if Sqrt(DX * DX + DY * DY + DZ * DZ) > (FTMax + 8.0) then
      Continue;
    { terrain surface under the unit. A column top far above the unit's
    head means the unit stands inside a covered bore / tunnel - the
    HeightAt value would be the ROOF, and a shadow drawn at that height
    on the hill above would betray the hidden unit, so no record. }
    GroundY := FGame.TerrainY(Round(U.CX), Round(U.CZ));
    if GroundY > U.PosY + 2.0 then
      Continue;
    AGL := Max(0.0, U.PosY - GroundY - 1.0);

    { footprint radius matched to the kind }
    if U.Kind = sukTank then
      BaseR := 1.9
    else if U.Kind = sukHeli then
      BaseR := 1.6
    else
      BaseR := 1.1;
    FShadowData[Cnt * SHADOW_REC_FLOATS] := U.CX;
    FShadowData[Cnt * SHADOW_REC_FLOATS + 1] := U.CZ;
    FShadowData[Cnt * SHADOW_REC_FLOATS + 2] := GroundY + 1.0;
    FShadowData[Cnt * SHADOW_REC_FLOATS + 3] := AGL;
    FShadowData[Cnt * SHADOW_REC_FLOATS + 4] := BaseR;
    FShadowData[Cnt * SHADOW_REC_FLOATS + 5] := Ord(U.Kind);
    FShadowData[Cnt * SHADOW_REC_FLOATS + 6] := 0;
    FShadowData[Cnt * SHADOW_REC_FLOATS + 7] := 0;
    Inc(Cnt);
  end;
  FShadowCount := Cnt;
  if Cnt > 0 then
  begin
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FShadowBuf);
    glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, NativeInt(Cnt * SHADOW_REC_FLOATS * 4), @FShadowData[0]);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
  end;
end;
{ Dispatches the SRC_SHADOWS ellipse pass over the final image: binds the
  shadow record SSBO (binding 18) and the heightmap image (occlusion
  oracle), mirrors the render camera and feeds the time-of-day sun
  direction, then runs one thread per shadow record. Runs after
  SRC_RENDER wrote the image and before the model splats, so models draw
  over their own contact shadow. }

procedure TSkiaCatlingCommando3D.RunShadowPass(const Eye, Fwd, Right, Up: TVec3; SimW, SimH: Integer; TimeOfDay: Single);
begin
  if (FShadowProgram = 0) or (FShadowCount <= 0) then
    Exit;
  glUseProgram(FShadowProgram);
  { the shadow ellipse darkens the image SRC_RENDER just wrote in place }
  glBindImageTexture(0, FOutputTex, 0, 0, 0, GL_READ_WRITE, GL_RGBA8);
  { heightmap image: topmost solid voxel Y per column - the occlusion
    oracle of every shadow (hills, walls, debris between eye and ground) }
  glBindImageTexture(2, FHeightTex, 0, 0, 0, GL_READ_ONLY, GL_R8UI);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, FShadowBuf);

  glUniform2f(FLocS_Res, SimW, SimH);
  glUniform3f(FLocS_CamPos, Eye.X, Eye.Y, Eye.Z);
  glUniform3f(FLocS_CamFwd, Fwd.X, Fwd.Y, Fwd.Z);
  glUniform3f(FLocS_CamRight, Right.X, Right.Y, Right.Z);
  glUniform3f(FLocS_CamUp, Up.X, Up.Y, Up.Z);
  glUniform2f(FLocS_TanFov, FCamTanX, FCamTanY);
  glUniform3i(FLocS_Grid, FGridX, FGridY, FGridZ);
  glUniform1i(FLocS_Count, FShadowCount);
  glUniform1f(FLocS_TimeOfDay, TimeOfDay);
  glDispatchCompute((FShadowCount + 63) div 64, 1, 1);
  glMemoryBarrier(GL_SHADER_IMAGE_ACCESS_BARRIER_BIT);
  glUseProgram(0);
end;
{ Clears the brick occupancy mask on the GPU (one zero uint per brick). }

procedure TSkiaCatlingCommando3D.ResetBrickOccupancy;
var
  ZeroVal: Cardinal;
begin
  if FBrickBuf = 0 then
    Exit;
  ZeroVal := 0;
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FBrickBuf);
  glClearBufferData(GL_SHADER_STORAGE_BUFFER, GL_R32UI, GL_RED_INTEGER, GL_UNSIGNED_INT, @ZeroVal);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
end;

{ Refreshes the coarse fog-of-war grid (one FOG_CELL x FOG_CELL cell per
  entry): every friendly unit sights a circular area of per-kind radius;
  visible cells hold 2, previously sighted cells keep 1 (explored shroud)
  and untouched cells stay 0. While the battle has not started yet the
  whole map stays visible. The grid rides binding 12 into SRC_RENDER,
  which dims terrain / water / clouds in shroud and hides enemy units
  outside actively sighted cells. }
procedure TSkiaCatlingCommando3D.UpdateFogGrid;
var
  FW, FD, I, CX, CZ, DX, DZ, RR: Integer;
  R: Integer;
  U: TSbxUnit;
begin
  FW := (FGridX + FOG_CELL - 1) div FOG_CELL;
  FD := (FGridZ + FOG_CELL - 1) div FOG_CELL;
  if (FW < 1) or (FD < 1) then
    Exit;
  if Length(FFogCells) <> FW * FD then
  begin
    SetLength(FFogCells, FW * FD);
    if Length(FFogCells) > 0 then
      FillChar(FFogCells[0], Length(FFogCells), 0);
  end;
  if not FGame.Ready then
  begin
    // pre-battle: everything visible so the arena build stays observable
    if Length(FFogCells) > 0 then
      FillChar(FFogCells[0], Length(FFogCells), 2);
  end
  else
  begin
    if Length(FFogVis) <> FW * FD then
      SetLength(FFogVis, FW * FD);
    if Length(FFogVis) > 0 then
      FillChar(FFogVis[0], Length(FFogVis), 0);
    for I := 0 to FGame.UnitCount - 1 do
    begin
      U := FGame.Units[I];
      if U.Dying or U.IsEnemy then
        Continue;
      if U.Kind = sukTank then
        R := SIGHT_TANK
      else if U.Kind = sukHeli then
        R := SIGHT_HELI
      else
        R := SIGHT_SOLDIER;
      RR := (R + FOG_CELL - 1) div FOG_CELL;
      CX := ClampI(Trunc(U.CX) div FOG_CELL, 0, FW - 1);
      CZ := ClampI(Trunc(U.CZ) div FOG_CELL, 0, FD - 1);
      for DZ := -RR to RR do
        for DX := -RR to RR do
          if DX * DX + DZ * DZ <= RR * RR then
          begin
            if (CX + DX >= 0) and (CX + DX < FW) and (CZ + DZ >= 0) and (CZ + DZ < FD) then
              FFogVis[CX + DX + FW * (CZ + DZ)] := 1;
          end;
    end;
    for I := 0 to FW * FD - 1 do
      if FFogVis[I] <> 0 then
        FFogCells[I] := 2
      else if FFogCells[I] <> 0 then
        FFogCells[I] := 1;
  end;
  // pack every cell into one uint for the SSBO upload
  if Length(FFogUpload) <> FW * FD * 4 then
    SetLength(FFogUpload, FW * FD * 4);
  if FFogBuf = 0 then
    Exit;
  for I := 0 to FW * FD - 1 do
  begin
    FFogUpload[I * 4] := FFogCells[I];
    FFogUpload[I * 4 + 1] := 0;
    FFogUpload[I * 4 + 2] := 0;
    FFogUpload[I * 4 + 3] := 0;
  end;
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FFogBuf);
  glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, NativeInt(FW * FD * 4), @FFogUpload[0]);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
end;
{ Chase camera of the directly controlled unit. Returns False while
  FGame.ControlledUnitIdx < 0 (the RTS / heli camera takes over then). The
  camera trails Pos + Heading of the unit: it sits behind and above the
  hull and looks at a point ahead of the nose. The eye and the look-at
  stay inside the world box; the sidebar (drawn AFTER the 3D frame, on
  top) therefore never gets overdrawn by the chase view - the play field
  rectangle keeps its full extent for the unit. The yaw eases behind the
  unit heading so quick turns swing the camera smoothly. }

function TSkiaCatlingCommando3D.ComputeChaseCamera(out Eye, Fwd, Right, Up: TVec3): Boolean;
const
  WORLD_UP: TVec3 = (
    X: 0.0;
    Y: 1.0;
    Z: 0.0
  );
var
  U: TSbxUnit;
  Diff, BackDist, SideOff, CamX, CamZ, CamY, LookX, LookY, LookZ: Single;
  GX, GZ: Integer;
begin
  Result := False;
  U := FGame.ControlledUnit;
  if U = nil then
    Exit;
  Result := True;

  // Shortest-arc wrap so crossing 0 / 2*PI never whips the camera around.
  Diff := U.Angle - FChaseYaw;
  while Diff > PI do
    Diff := Diff - 2.0 * PI;
  while Diff < -PI do
    Diff := Diff + 2.0 * PI;
  FChaseYaw := FChaseYaw + Diff * 0.18;

  if U.Kind = sukHeli then
  begin
    BackDist := 18.0;
    SideOff := 3.5;
    CamY := U.PosY + 9.0;
    LookY := U.PosY + 0.5;
  end
  else if U.Kind = sukTank then
  begin
    BackDist := 15.0;
    SideOff := 3.0;
    CamY := U.BaseY + U.FH + 8.5;
    LookY := U.BaseY + U.FH * 0.5;
  end
  else
  begin
    BackDist := 13.0;
    SideOff := 2.5;
    CamY := U.BaseY + U.FH + 7.5;
    LookY := U.BaseY + U.FH * 0.5;
  end;

  // Elevated over-the-shoulder angle behind the unit.
  CamX := EnsureRange(U.CX - Cos(FChaseYaw) * BackDist - Sin(FChaseYaw) * SideOff, 1.5, FGridX - 2.5);
  CamZ := EnsureRange(U.CZ - Sin(FChaseYaw) * BackDist + Cos(FChaseYaw) * SideOff, 1.5, FGridZ - 2.5);

  // Keep the camera above the terrain column it sits over.
  if FHeightValid then
  begin
    GX := ClampI(Round(CamX), 0, FGridX - 1);
    GZ := ClampI(Round(CamZ), 0, FGridZ - 1);
    if CamY < FHeightMap[GX + FGridX * GZ] + 3.0 then
      CamY := FHeightMap[GX + FGridX * GZ] + 3.0;
  end;
  CamY := EnsureRange(CamY, 2.0, FGridY - 1.5);

  Eye.X := FBoxMinX + CamX * VOXEL_WORLD;
  Eye.Y := FBoxMinY + CamY * VOXEL_WORLD;
  Eye.Z := FBoxMinZ + CamZ * VOXEL_WORLD;

  LookX := EnsureRange(U.CX + Cos(U.Angle) * 6.0, 0.0, FGridX - 1.0);
  LookZ := EnsureRange(U.CZ + Sin(U.Angle) * 6.0, 0.0, FGridZ - 1.0);
  Fwd.X := FBoxMinX + LookX * VOXEL_WORLD - Eye.X;
  Fwd.Y := FBoxMinY + LookY * VOXEL_WORLD - Eye.Y;
  Fwd.Z := FBoxMinZ + LookZ * VOXEL_WORLD - Eye.Z;
  Fwd := VecNormalize(Fwd);
  Right := VecNormalize(VecCross(Fwd, WORLD_UP));
  Up := VecCross(Right, Fwd);
end;
{ Builds the unified per-tick control input of the directly controlled unit
  from the held keys and the pending fire/dig flags. The mouse-side intents
  (LMB fire, RMB / E / G dig, the aim point from the pick) are fed through
  the pending flags below and merged in here. }

function TSkiaCatlingCommando3D.ControlInputFromKeys: TSbxControlInput;
var
  U: TSbxUnit;
  FX, FZ, FY: Single;
begin
  FillChar(Result, SizeOf(Result), 0);
  U := FGame.ControlledUnit;
  if U = nil then
  begin
    // nothing controlled: still drain the pending one-shot flags
    FParamLock.Acquire;
    try
      FPendingControlFire := False;
      FPendingControlDig := False;
    finally
      FParamLock.Release;
    end;
    Exit;
  end;
  FParamLock.Acquire;
  try
    Result.MoveFwd := FKeys[vkW] or FKeys[vkUp];
    Result.MoveBack := FKeys[vkS] or FKeys[vkDown];
    Result.MoveLeft := FKeys[vkA] or FKeys[vkLeft];
    Result.MoveRight := FKeys[vkD] or FKeys[vkRight];
    Result.Up := FKeys[vkE];
    Result.Down := FKeys[vkQ];
    { Per-kind meaning of Q/E: a HELI uses Q/E for descend/climb, a CATLING
      uses Q for freak-out / vomit and E (or RMB) for the 1:1 dig - the keys
      never clash because exactly one unit is controlled. }
    if U.Kind = sukSoldier then
    begin
      Result.Special := FKeys[vkQ] or FKeys[vkV];
      Result.Up := False;
      Result.Down := False;
      { Dig = RMB, E or G - three aliases of the same 1:1 shovel input. }
      Result.Dig := FPendingControlDig or FKeys[vkE] or FKeys[vkG];
    end
    else
    begin
      Result.Special := False;
      Result.Dig := FPendingControlDig;
    end;
    Result.Fire := FPendingControlFire or FKeys[vkSpace];
    FPendingControlFire := False;
    FPendingControlDig := False;
  finally
    FParamLock.Release;
  end;
  { Aim point of the direct mode from the current 3D mouse pick: the tank
    converts it into its absolute turret yaw, and the catling / heli fire
    their laser beam and shells straight at the picked voxel / ground
    point (the aim Y follows the pick: the hit voxel height, or the
    terrain top of the ground column). }
  if FPickMode = 1 then
  begin
    FX := FPickX + 0.5;
    FZ := FPickZ + 0.5;
    FY := FPickY + 0.5;
    Result.AimValid := True;
  end
  else if FPickMode = 2 then
  begin
    FX := FPickGX + 0.5;
    FZ := FPickGZ + 0.5;
    FY := FGame.TerrainY(FPickGX, FPickGZ) + 0.5;
    Result.AimValid := True;
  end
  else
  begin
    FX := U.CX + Cos(U.Angle) * 10.0;
    FZ := U.CZ + Sin(U.Angle) * 10.0;
    FY := U.PosY;
    Result.AimValid := False;
  end;
  Result.AimX := FX;
  Result.AimY := FY;
  Result.AimZ := FZ;
  Result.TurretYaw := ArcTan2(FZ - U.CZ, FX - U.CX);
end;
{ First-person cockpit camera of the helicopter (Heli mode only). }

procedure TSkiaCatlingCommando3D.ComputeHeliCamera(out Eye, Fwd, Right, Up: TVec3);
const
  WORLD_UP: TVec3 = (
    X: 0.0;
    Y: 1.0;
    Z: 0.0
  );
var
  H: TSbxHeli;
  U: TSbxUnit;
  CP, SP: Single;
begin
  { Interior cycle state: the cockpit camera sits inside the DIRECTLY
    CONTROLLED heli unit (its position, heading and nose pitch); every
    other caller keeps the plain Heli mode start heli below. }
  U := FGame.ControlledUnit;
  if (FControlCam = 2) and (U <> nil) and (U.Kind = sukHeli) then
  begin
    Eye.X := FBoxMinX + U.CX * VOXEL_WORLD;
    Eye.Y := FBoxMinY + (U.PosY + 1.2) * VOXEL_WORLD;
    Eye.Z := FBoxMinZ + U.CZ * VOXEL_WORLD;
    CP := Cos(U.Pitch);
    SP := Sin(U.Pitch);
    Fwd.X := Cos(U.Angle) * CP;
    Fwd.Y := SP;
    Fwd.Z := Sin(U.Angle) * CP;
  end
  else
  begin
    H := FGame.Heli;
    Eye.X := FBoxMinX + H.X * VOXEL_WORLD;
    Eye.Y := FBoxMinY + (H.Y + 1.2) * VOXEL_WORLD;
    Eye.Z := FBoxMinZ + H.Z * VOXEL_WORLD;
    CP := Cos(H.Pitch);
    SP := Sin(H.Pitch);
    Fwd.X := Cos(H.Yaw) * CP;
    Fwd.Y := SP;
    Fwd.Z := Sin(H.Yaw) * CP;
  end;
  Right := VecNormalize(VecCross(Fwd, WORLD_UP));
  Up := VecCross(Right, Fwd);
end;

function TSkiaCatlingCommando3D.VoxelToWorld(X, Y, Z: Integer): TVec3;
begin
  Result.X := FBoxMinX + (X + 0.5) * VOXEL_WORLD;
  Result.Y := FBoxMinY + (Y + 0.5) * VOXEL_WORLD;
  Result.Z := FBoxMinZ + (Z + 0.5) * VOXEL_WORLD;
end;
{ Projects a world point onto the view (uses the camera of the last rendered
  frame). Returns (-1, -1) when the point is behind the camera. }

function TSkiaCatlingCommando3D.WorldToView(const P: TVec3): TPointF;
var
  D: TVec3;
  F, Sx, Sy: Single;
begin
  Result := PointF(-1, -1);
  D.X := P.X - FCamEye.X;
  D.Y := P.Y - FCamEye.Y;
  D.Z := P.Z - FCamEye.Z;
  F := VecDot(D, FCamFwd);
  if F <= 0.02 then
    Exit;
  if (Abs(FCamTanX) < 0.0001) or (Abs(FCamTanY) < 0.0001) then
    Exit;
  Sx := VecDot(D, FCamRight) / (F * FCamTanX);
  Sy := VecDot(D, FCamUp) / (F * FCamTanY);
  Result := PointF(FViewW * 0.5 + Sx * FViewW * 0.5, FViewH * 0.5 - Sy * FViewH * 0.5);
end;
{ SINGLE-CLICK UNIT HIT TEST of the Select/Shoot tool. Runs on the worker
  thread with the camera of the last rendered frame: every alive FRIENDLY
  unit's world centre (U.CX, U.PosY + U.FH * 0.5, U.CZ) is projected to the
  view, and the picked world ray / cell of the click anchors a second,
  projection-free distance test. A unit is clickable when its projected
  centre lies within CLICK_PX screen pixels of the click point OR when it
  stands within CLICK_VOX voxels of the picked cell in XZ (with a vertical
  allowance of U.FH + 2.0 - airborne helis get extra vertical slack so the
  flying machine stays clickable from above). The closest match (screen
  distance wins, XZ matches rank behind) is returned; nil when nothing is
  clickable - the caller then falls back to the ground move / deselect. }

function TSkiaCatlingCommando3D.PickClickableUnit(const Click: TPointF): TSbxUnit;
const
  CLICK_PX = 22.0;    // generous screen-space clickable radius (pixels)
  CLICK_VOX = 2.4;    // generous XZ clickable radius (voxels)
var
  I: Integer;
  U, Best: TSbxUnit;
  W3: TVec3;
  Pt: TPointF;
  D, BestD: Single;
  GX, GZ, GY: Integer;
  VertAllow: Single;
  Matched: Boolean;
begin
  Best := nil;
  BestD := 1e9;
  { The picked world cell of the click: the exact voxel hit (mode 1) or the
    ground-plane column (mode 2); without any pick the screen projection
    alone decides. }
  GX := -1;
  GZ := -1;
  GY := 0;
  if FPickMode = 1 then
  begin
    GX := FPickX;
    GZ := FPickZ;
    GY := FPickY;
  end
  else if FPickMode = 2 then
  begin
    GX := FPickGX;
    GZ := FPickGZ;
    GY := FGame.TerrainY(FPickGX, FPickGZ);
  end;
  for I := 0 to FGame.UnitCount - 1 do
  begin
    U := FGame.Units[I];
    if U.Dying or U.IsEnemy then
      Continue;   // friendly units only (enemies keep the attack orders)
    { world centre of the unit in voxel coords -> world units }
    W3.X := FBoxMinX + U.CX * VOXEL_WORLD;
    W3.Y := FBoxMinY + (U.PosY + U.FH * 0.5) * VOXEL_WORLD;
    W3.Z := FBoxMinZ + U.CZ * VOXEL_WORLD;
    Matched := False;
    D := 1e9;
    Pt := WorldToView(W3);
    if (Pt.X >= 0) and (Pt.Y >= 0) then
    begin
      D := Hypot(Pt.X - Click.X, Pt.Y - Click.Y);
      if D <= CLICK_PX then
        Matched := True;
    end;
    if (not Matched) and (GX >= 0) then
    begin
      { horizontal distance against the picked world cell: XZ within
        CLICK_VOX voxels and the vertical gap within the unit's height
        plus slack (helis get the extra vertical allowance of a flyer) }
      VertAllow := U.FH + 2.0;
      if U.Kind = sukHeli then
        VertAllow := VertAllow + 2.0;
      if (Hypot(U.CX - (GX + 0.5), U.CZ - (GZ + 0.5)) <= CLICK_VOX) and (Abs(U.PosY - GY) <= VertAllow) then
      begin
        Matched := True;
        { XZ-only matches rank behind every screen-space match }
        D := CLICK_PX + 1.0 + Hypot(U.CX - (GX + 0.5), U.CZ - (GZ + 0.5));
      end;
    end;
    if Matched and (D < BestD) then
    begin
      BestD := D;
      Best := U;
    end;
  end;
  Result := Best;
end;
{ Closest alive placed prop under a click: the prop's world mid-height
  point projects onto the view and the match radius is the larger of the
  fixed pixel radius and the projected XZ bounding radius, so clicking a
  big building needs no pixel-perfect aim. Returns the array index or -1. }

function TSkiaCatlingCommando3D.PickClickableProp(const Click: TPointF): Integer;
const
  CLICK_PX = 22.0;    // minimum clickable radius (pixels)
var
  I: Integer;
  W3: TVec3;
  Pt: TPointF;
  D, BestD, Dep, Ppxu, Rad, DX, DY, DZ: Single;
begin
  Result := -1;
  BestD := 1e9;
  if (FViewW <= 0) or (Abs(FCamTanX) < 1e-4) then
    Exit;
  for I := 0 to High(FPlacedProps) do
  begin
    if not FPlacedProps[I].Alive then
      Continue;
    { clickable centre: the anchor lifted to roughly half the cloud height
      (the bounding radius doubles as the height estimate of the
      normalized footprint) }
    W3 := VoxelToWorld(Trunc(FPlacedProps[I].X), Trunc(FPlacedProps[I].Y + FPlacedProps[I].Radius * 0.6), Trunc(FPlacedProps[I].Z));
    Pt := WorldToView(W3);
    if (Pt.X < 0) or (Pt.Y < 0) then
      Continue;
    D := Hypot(Pt.X - Click.X, Pt.Y - Click.Y);
    { projected bounding radius: pixels-per-voxel at the prop distance }
    DX := W3.X - FCamEye.X;
    DY := W3.Y - FCamEye.Y;
    DZ := W3.Z - FCamEye.Z;
    Dep := Max(DX * FCamFwd.X + DY * FCamFwd.Y + DZ * FCamFwd.Z, 0.02);
    Ppxu := (FViewW * 0.5 * VOXEL_WORLD) / Max(Dep * FCamTanX, 1e-4);
    Rad := Max(CLICK_PX, FPlacedProps[I].Radius * Ppxu);
    if (D <= Rad) and (D < BestD) then
    begin
      BestD := D;
      Result := I;
    end;
  end;
end;

procedure TSkiaCatlingCommando3D.ApplyPropClickSelect(Idx: Integer; ShiftHeld: Boolean);
var
  I: Integer;
begin
  if (Idx < 0) or (Idx > High(FPlacedProps)) or (not FPlacedProps[Idx].Alive) then
    Exit;
  if ShiftHeld then
    FPlacedProps[Idx].Selected := not FPlacedProps[Idx].Selected
  else
  begin
    { plain click: the clicked prop becomes the whole selection - every
      unit and every other prop drops out (units and props never share a
      selection) }
    FGame.ClearSelection;
    for I := 0 to High(FPlacedProps) do
      FPlacedProps[I].Selected := (I = Idx);
  end;
end;

procedure TSkiaCatlingCommando3D.ClearPropSelection;
var
  I: Integer;
begin
  for I := 0 to High(FPlacedProps) do
    FPlacedProps[I].Selected := False;
end;

procedure TSkiaCatlingCommando3D.RotateSelectedProps(Deg: Single);
var
  I: Integer;
begin
  for I := 0 to High(FPlacedProps) do
    if FPlacedProps[I].Alive and FPlacedProps[I].Selected then
    begin
      FPlacedProps[I].Yaw := FPlacedProps[I].Yaw + Deg;
      while FPlacedProps[I].Yaw >= 360.0 do
        FPlacedProps[I].Yaw := FPlacedProps[I].Yaw - 360.0;
      while FPlacedProps[I].Yaw < 0.0 do
        FPlacedProps[I].Yaw := FPlacedProps[I].Yaw + 360.0;
    end;
end;

procedure TSkiaCatlingCommando3D.RepairSelectedProps;
var
  I: Integer;
begin
  for I := 0 to High(FPlacedProps) do
    if FPlacedProps[I].Alive and FPlacedProps[I].Selected and (FPlacedProps[I].HP < FPlacedProps[I].MaxHP) then
      FPlacedProps[I].HP := FPlacedProps[I].MaxHP;
end;

{ Dust burst + crater impulse of ONE entry: the puffs spawn from the
  rotated cloud points (up to 24 samples spread over the set), a small
  blast carves the ground under the anchor. No array mutation happens
  here - the caller flags the entry dead and packs afterwards. }
procedure TSkiaCatlingCommando3D.DestroyPropAt(I: Integer);
var
  K, Slot, Step, Puffs, Src: Integer;
  H, C, S, LX, LY, LZ, WX, WY, WZ: Single;
begin
  if (I < 0) or (I > High(FPlacedProps)) or (not FPlacedProps[I].Alive) then
    Exit;
  FParamLock.Acquire;
  try
    Slot := FindPropCloudSlot(FPlacedProps[I].ModelPath);
    if (Slot >= 0) and (FPropCloudPts[Slot] > 0) then
    begin
      { the world point of a cloud sample: pos + fwd*lx + up*ly + rgt*lz
        (the same basis the splat shader applies) }
      H := DegToRad(FPlacedProps[I].Yaw);
      C := Cos(H);
      S := Sin(H);
      Src := Slot * MAX_MODEL_PTS * MODEL_PT_FLOATS;
      Step := Max(1, FPropCloudPts[Slot] div 24);
      Puffs := 0;
      K := 0;
      while (K < FPropCloudPts[Slot]) and (Puffs < 24) do
      begin
        LX := FPropCloudData[Src + K * MODEL_PT_FLOATS];
        LY := FPropCloudData[Src + K * MODEL_PT_FLOATS + 1];
        LZ := FPropCloudData[Src + K * MODEL_PT_FLOATS + 2];
        WX := FPlacedProps[I].X + C * LX - S * LZ;
        WY := FPlacedProps[I].Y + LY;
        WZ := FPlacedProps[I].Z + S * LX + C * LZ;
        FGame.SpawnDustPuff(WX, WY, WZ, 1.0 + ArenaRandom(10) * 0.12, 0.7 + ArenaRandom(10) * 0.08);
        Inc(Puffs);
        Inc(K, Step);
      end;
    end
    else
    begin
      { cache slot evicted: a plain ring of puffs around the anchor }
      for K := 0 to 5 do
        FGame.SpawnDustPuff(FPlacedProps[I].X + Cos(K * 1.047) * FPlacedProps[I].Radius * 0.6, FPlacedProps[I].Y + 0.5, FPlacedProps[I].Z + Sin(K * 1.047) * FPlacedProps[I].Radius * 0.6, 1.4, 0.9);
    end;
  finally
    FParamLock.Release;
  end;
  { small crater impulse through the regular CPU blast queue - the next
    tick's drain feeds it back through DamagePlacedPropsInRadius with a
    small force, so collapsed neighbours can chain but never loop }
  FGame.TriggerBlast(Trunc(FPlacedProps[I].X), Trunc(FPlacedProps[I].Y), Trunc(FPlacedProps[I].Z), 2, 2);
end;

procedure TSkiaCatlingCommando3D.PackDeadProps;
var
  I, K: Integer;
begin
  K := 0;
  for I := 0 to High(FPlacedProps) do
    if FPlacedProps[I].Alive then
    begin
      if K <> I then
        FPlacedProps[K] := FPlacedProps[I];
      Inc(K);
    end;
  SetLength(FPlacedProps, K);
end;

procedure TSkiaCatlingCommando3D.DestroySelectedProps;
var
  I: Integer;
begin
  for I := High(FPlacedProps) downto 0 do
    if FPlacedProps[I].Alive and FPlacedProps[I].Selected then
    begin
      DestroyPropAt(I);
      FPlacedProps[I].Alive := False;
      FPlacedProps[I].Selected := False;
    end;
  PackDeadProps;
end;

procedure TSkiaCatlingCommando3D.UpdatePlacedPropsGround;
var
  I: Integer;
  TY, D: Single;
begin
  if not FHeightValid then
    Exit;
  for I := 0 to High(FPlacedProps) do
  begin
    if not FPlacedProps[I].Alive then
      Continue;
    TY := FGame.TerrainY(ClampI(Trunc(FPlacedProps[I].X), 0, FGridX - 1), ClampI(Trunc(FPlacedProps[I].Z), 0, FGridZ - 1));
    D := TY - FPlacedProps[I].Y;
    { a column that shifted by more than one voxel (crater, dig, collapse)
      eases the prop onto the new surface over a few ticks, so nothing
      ever floats over a hole or sinks into a pile }
    if Abs(D) > 1.0 then
      FPlacedProps[I].Y := FPlacedProps[I].Y + D * 0.35;
  end;
end;

procedure TSkiaCatlingCommando3D.DamagePlacedPropsInRadius(X, Y, Z, Radius, Damage: Single);
var
  I: Integer;
  D, Reach, Fall: Single;
begin
  if Length(FPlacedProps) = 0 then
    Exit;
  for I := 0 to High(FPlacedProps) do
  begin
    if not FPlacedProps[I].Alive then
      Continue;
    { splash reach includes the prop's own bounding radius; the damage
      falls off linearly from the centre with a small floor so a rim hit
      still chips the paint }
    Reach := Max(Radius + FPlacedProps[I].Radius, 0.001);
    D := Sqrt(Sqr(FPlacedProps[I].X - X) + Sqr(FPlacedProps[I].Y - Y) + Sqr(FPlacedProps[I].Z - Z));
    if D > Reach then
      Continue;
    Fall := 1.0 - D / Reach;
    FPlacedProps[I].HP := FPlacedProps[I].HP - Damage * Max(Fall, 0.15);
    if FPlacedProps[I].HP <= 0 then
    begin
      DestroyPropAt(I);
      FPlacedProps[I].Alive := False;
      FPlacedProps[I].Selected := False;
    end;
  end;
  PackDeadProps;
end;
{ =============================================================================
  MINIMAP (top right; Build/Mortar only - the Heli mode shows the radar)
============================================================================= }

function TSkiaCatlingCommando3D.MinimapRect(W, H: Single): TRectF;
const
  MMW = 132.0;
var
  Side: Boolean;
begin
  Result := RectF(0, 0, 0, 0);
  if (W < 460) or (H < 320) then
    Exit;
  FParamLock.Acquire;
  try
    Side := FSidebarRight;
  finally
    FParamLock.Release;
  end;
  if Side then
    Result := RectF(W - MMW - SIDEBAR_WIDTH - 20, 10, W - SIDEBAR_WIDTH - 20, 10 + MMW)
  else
    Result := RectF(W - MMW - 10, 10, W - 10, 10 + MMW);
end;
{ Free play-field rectangle: the viewport WITHOUT the sidebar strip (the
  sidebar docks left or right and is SIDEBAR_WIDTH wide). Everything drawn
  by the cockpit / radar is aligned and clipped to this rect so the
  instruments never slide under the sidebar. }

function TSkiaCatlingCommando3D.PlayRect(W, H: Single): TRectF;
var
  Side: Boolean;
begin
  FParamLock.Acquire;
  try
    Side := FSidebarRight;
  finally
    FParamLock.Release;
  end;
  if Side then
    Result := RectF(0, 0, W - SIDEBAR_WIDTH - 16, H)
  else
    Result := RectF(SIDEBAR_WIDTH + 16, 0, W, H);
end;

procedure TSkiaCatlingCommando3D.RebuildMinimapImage;
var
  Info: TSkImageInfo;
  X, Z, H, M, Idx: Integer;
  T: Single;
  BR_, BG, BB: Integer;
begin
  if not FHeightValid then
    Exit;
  FMinimapImage := nil;
  SetLength(FMinimapBits, FGridX * FGridZ * 4);
  if Length(FMinimapBits) = 0 then
    Exit;
  for Z := 0 to FGridZ - 1 do
    for X := 0 to FGridX - 1 do
    begin
      H := FHeightMap[X + FGridX * Z];
      M := FSurfaceMap[X + FGridX * Z];
      Idx := (X + FGridX * Z) * 4;
      // the REAL surface material colours each column (sand ochre,
      // water blue, wall grey, wood brown, lava orange), lightly shaded by
      // height so ridges stay readable. BGRA8888 byte order: [B, G, R, A].
      T := H / Max(1, FGridY * 0.75);
      if T > 1 then
        T := 1;
      case M of
        Ord(TMaterialType.mtWater):
          begin
            BB := 130;
            BG := 60;
            BR_ := 30;   // deep water blue
          end;
        Ord(TMaterialType.mtWall):
          begin
            BB := 96;
            BG := 96;
            BR_ := 104;   // grey stone
          end;
        Ord(TMaterialType.mtWood):
          begin
            BB := 30;
            BG := 82;
            BR_ := 138;   // brown wood
          end;
        Ord(TMaterialType.mtLava):
          begin
            BB := 8;
            BG := 80;
            BR_ := 235;    // glowing orange
          end;
        Ord(TMaterialType.mtPlant):
          begin
            BB := 34;
            BG := 128;
            BR_ := 44;   // green plants
          end;
        Ord(TMaterialType.mtIce):
          begin
            BB := 235;
            BG := 195;
            BR_ := 150; // pale ice
          end;
        Ord(TMaterialType.mtSoil):
          begin
            BB := 45;
            BG := 78;
            BR_ := 122;   // brown subsoil
          end;
        Ord(TMaterialType.mtSnow):
          begin
            BB := 240;
            BG := 242;
            BR_ := 250;  // bright snow field
          end;
      else
        begin
          // default: sand ochre, brighter towards ridges
          BB := 90;
          BG := 150;
          BR_ := 215;
        end;
      end;
      // height shading: brighter on top, darker in the valleys (never below
      // 55% so the material hue always stays recognizable)
      if H <= 1 then
      begin
        FMinimapBits[Idx] := 110;     // B
        FMinimapBits[Idx + 1] := 45;  // G
        FMinimapBits[Idx + 2] := 30;  // R  (trench water)
      end
      else
      begin
        FMinimapBits[Idx] := Trunc(BB * (0.55 + 0.45 * T));
        FMinimapBits[Idx + 1] := Trunc(BG * (0.55 + 0.45 * T));
        FMinimapBits[Idx + 2] := Trunc(BR_ * (0.55 + 0.45 * T));
      end;
      // image alpha ~0.44: the 3D terrain shows clearly underneath
      FMinimapBits[Idx + 3] := 112;
    end;
  Info := TSkImageInfo.Create(FGridX, FGridZ, TSkColorType.BGRA8888, TSkAlphaType.Premul);
  FMinimapImage := TSkImage.MakeFromRaster(Info, Pointer(FMinimapBits), FGridX * 4);
  FMinimapDirty := False;
end;
{ Fog of war hides enemy units outside actively sighted cells from every
  overlay marker and the minimap dots; with the fog off (or in the calm
  Only Build sandbox) every unit stays visible. }

function TSkiaCatlingCommando3D.EnemyHiddenByFog(const U: TSbxUnit): Boolean;
begin
  { Tunnel stealth applies regardless of the fog setting: an enemy no
    player unit currently sees (covered bore, no portal line of sight)
    hides its markers exactly like a fog-hidden one. }
  if not FGame.IsUnitSpottedBySide(U, 0) then
    Exit(True);
  Result := EnemyPosHiddenByFog(U.CX, U.CZ);
end;
{ Position-based core of the same sight test: the cell under the voxel X /
  Z position must be actively sighted (visibility value >= 2). The enemy
  rocket silo filters through this exact rule - with the fog off (or in
  the calm Only Build sandbox) nothing hides. }

function TSkiaCatlingCommando3D.EnemyPosHiddenByFog(X, Z: Single): Boolean;
var
  FW, FD, CX, CZ: Integer;
begin
  Result := False;
  if FGame.OnlyBuild or (not FSettings.EnableFogOfWar) then
    Exit;
  FW := (FGridX + FOG_CELL - 1) div FOG_CELL;
  FD := (FGridZ + FOG_CELL - 1) div FOG_CELL;
  CX := Trunc(X) div FOG_CELL;
  CZ := Trunc(Z) div FOG_CELL;
  if (CX < 0) or (CX >= FW) or (CZ < 0) or (CZ >= FD) then
    Exit(False);
  Result := FFogCells[CX + FW * CZ] < 2;
end;
{ Sight test of the fog cell under an enemy projectile tracer position. }

function TSkiaCatlingCommando3D.EnemyProjHiddenByFog(const P: TSbxProjectile): Boolean;
var
  FW, FD, CX, CZ: Integer;
begin
  Result := False;
  if FGame.OnlyBuild or (not FSettings.EnableFogOfWar) then
    Exit;
  FW := (FGridX + FOG_CELL - 1) div FOG_CELL;
  FD := (FGridZ + FOG_CELL - 1) div FOG_CELL;
  CX := Trunc(Max(0.0, Min(P.X, FGridX - 1.0))) div FOG_CELL;
  CZ := Trunc(Max(0.0, Min(P.Z, FGridZ - 1.0))) div FOG_CELL;
  if (CX < 0) or (CX >= FW) or (CZ < 0) or (CZ >= FD) then
    Exit(False);
  Result := FFogCells[CX + FW * CZ] < 2;
end;

procedure TSkiaCatlingCommando3D.DrawMinimap(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);
var
  MM: TRectF;
  Paint: ISkPaint;
  I: Integer;
  U: TSbxUnit;
  P: TSbxProjectile;
  Pt: TPointF;
begin
  if not FHeightValid then
    Exit;
  MM := MinimapRect(ViewW, ViewH);
  if MM.Width <= 0 then
    Exit;
  if FMinimapDirty then
    RebuildMinimapImage;
  Paint := TSkPaint.Create(TSkPaintStyle.Fill);
  Paint.AntiAlias := True;
  // soft transparent backing panel so the 3D terrain stays visible
  Paint.Color := $550B0E18;
  ACanvas.DrawRoundRect(RectF(MM.Left - 4, MM.Top - 4, MM.Right + 4, MM.Bottom + 4), 6, 6, Paint);
  if FMinimapImage <> nil then
    ACanvas.DrawImageRect(FMinimapImage, RectF(0, 0, FGridX, FGridZ), MM, TSkSamplingOptions.Medium);
  // frame
  Paint.Style := TSkPaintStyle.Stroke;
  Paint.StrokeWidth := 1.5;
  Paint.Color := $C0E6ECF5;
  ACanvas.DrawRect(MM, Paint);
  Paint.Style := TSkPaintStyle.Fill;
  // units
  for I := 0 to FGame.UnitCount - 1 do
  begin
    U := FGame.Units[I];
    if U.Dying then
      Continue;
    // enemy dots outside active sight stay hidden while the fog is on
    if U.IsEnemy and EnemyHiddenByFog(U) then
      Continue;
    if U.IsEnemy then
      Paint.Color := $FF6A74FF
    else
      Paint.Color := $FF3CD96A;
    if U.Selected then
      Paint.Color := TAlphaColors.White;
    Pt.X := MM.Left + (U.CX / FGridX) * MM.Width;
    Pt.Y := MM.Top + (U.CZ / FGridZ) * MM.Height;
    ACanvas.DrawCircle(Pt, 2.2, Paint);
  end;
  { The heli is a regular unit - every live sukHeli of the shared list is
  drawn with the cyan heli dot (the FHeli mirror stays at the base
  position). Enemy heli dots outside active sight stay hidden with the
  fog of war on. }
  for I := 0 to FGame.UnitCount - 1 do
  begin
    U := FGame.Units[I];
    if U.Dying or (U.Kind <> sukHeli) then
      Continue;
    if U.IsEnemy and EnemyHiddenByFog(U) then
      Continue;
    Paint.Color := $FF66E0FF;
    Pt.X := MM.Left + (U.CX / FGridX) * MM.Width;
    Pt.Y := MM.Top + (U.CZ / FGridZ) * MM.Height;
    ACanvas.DrawCircle(Pt, 2.6, Paint);
  end;
  // projectiles
  for I := 0 to FGame.ProjCount - 1 do
  begin
    P := FGame.Projs[I];
    if P.Enemy then
    begin
      { Enemy tracers only show on sighted ground while the fog is on. }
      if EnemyProjHiddenByFog(P) then
        Continue;
      Paint.Color := $FFFFA040;
    end
    else
      Paint.Color := $FFFFF060;
    Pt.X := MM.Left + (Max(0.0, Min(P.X, FGridX - 1.0)) / FGridX) * MM.Width;
    Pt.Y := MM.Top + (Max(0.0, Min(P.Z, FGridZ - 1.0)) / FGridZ) * MM.Height;
    ACanvas.DrawCircle(Pt, 1.6, Paint);
  end;
end;
{ =============================================================================
  WORLD SIZE COMBOBOX
  The closed row lives in the sidebar ([-] label [+], see ComputeToolbar);
  clicking the label (BTN_WORLD_COMBO) opens this dropdown list ON TOP of
  the sidebar strip below that row. The list shows WORLD_COMBO_ROWS of the
  sixteen presets (scrollable with the mouse wheel while open, hit rows
  carry ids 1000 + preset index, see HitTestWorldCombo in MouseDown).
============================================================================= }

procedure TSkiaCatlingCommando3D.DrawWorldCombo(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);
const
  ROW_H = 22.0;
  LIST_W = 150.0;
var
  Paint: ISkPaint;
  Typeface: ISkTypeface;
  SmallFont: ISkFont;
  TB: TPowderToolbar;
  ComboRect, ListRect, RowRect: TRectF;
  I, Row, First: Integer;
  Txt: string;
begin
  if not FWorldComboOpen then
    Exit;
  TB := ComputeToolbar(ViewW, ViewH);
  if TB.Count = 0 then
    Exit;
  // locate the closed combo row inside the sidebar
  ComboRect := RectF(0, 0, 0, 0);
  for I := 0 to TB.Count - 1 do
    if TB.Buttons[I].ID = BTN_WORLD_COMBO then
    begin
      ComboRect := TB.Buttons[I].Rect;
      Break;
    end;
  if ComboRect.Width <= 0 then
    Exit;
  // the list opens right below the closed row, inside the sidebar strip
  ListRect := RectF(TB.BarRect.Left + 6, ComboRect.Bottom + 4, TB.BarRect.Left + 6 + LIST_W, ComboRect.Bottom + 4 + ROW_H * WORLD_COMBO_ROWS);
  Typeface := TSkTypeface.MakeDefault;
  SmallFont := TSkFont.Create(Typeface, 9);
  Paint := TSkPaint.Create(TSkPaintStyle.Fill);
  Paint.AntiAlias := True;
  Paint.Color := $F60B0E18;
  ACanvas.DrawRoundRect(ListRect, 6, 6, Paint);
  // visible window: scroll offset FWorldComboScroll
  First := FWorldComboScroll;
  if First < 0 then
    First := 0;
  if First > WORLD_PRESET_COUNT - WORLD_COMBO_ROWS then
    First := WORLD_PRESET_COUNT - WORLD_COMBO_ROWS;
  for Row := 0 to WORLD_COMBO_ROWS - 1 do
  begin
    I := First + Row;
    if I >= WORLD_PRESET_COUNT then
      Break;
    RowRect := RectF(ListRect.Left + 4, ListRect.Top + Row * ROW_H, ListRect.Right - 4, ListRect.Top + (Row + 1) * ROW_H);
    if I = FGridPreset then
    begin
      Paint.Style := TSkPaintStyle.Fill;
      Paint.Color := $FF26334A;
      ACanvas.DrawRoundRect(RowRect, 3, 3, Paint);
    end;
    Paint.Style := TSkPaintStyle.Fill;
    if I = FGridPreset then
      Paint.Color := $FFE0E8F5
    else
      Paint.Color := $FFE6ECF5;
    Txt := WORLD_CAPTIONS[I];
    ACanvas.DrawSimpleText(Txt, RowRect.Left + 8, RowRect.Top + 15, SmallFont, Paint);
  end;
  Paint.Style := TSkPaintStyle.Stroke;
  Paint.StrokeWidth := 1.2;
  Paint.Color := $80FFFFFF;
  ACanvas.DrawRoundRect(ListRect, 6, 6, Paint);
end;

procedure TSkiaCatlingCommando3D.DrawCockpit(const ACanvas: ISkCanvas; const APlay: TRectF);
var
  Paint: ISkPaint;
  Typeface: ISkTypeface;
  Font: ISkFont;
  H: TSbxHeli;
  CU: TSbxUnit;
  CX, BY, PW, PitchOff, Rad, Scale: Single;
  I: Integer;
  U: TSbxUnit;
  RX, RY, DX, DZ: Single;
  Pt: TPointF;
  Txt: string;
  { Cockpit anchor values: position, heading, hull and instruments. The
    interior cycle state reads them from the DIRECTLY CONTROLLED heli
    unit, every other caller from the plain Heli mode start heli. }
  AX, AY, AZ, AYaw, APitch, AHP, AMaxHP, AThr, ARocketSide: Single;
  AAlive: Boolean;
begin
  CU := FGame.ControlledUnit;
  if (FControlCam = 2) and (CU <> nil) and (CU.Kind = sukHeli) then
  begin
    { cockpit of the controlled heli unit: position, heading and hull of
      the machine; a unit has no throttle or rocket pylons, so the
      throttle pins full and the lamp pylon stays on the left }
    AAlive := True;
    AX := CU.CX;
    AY := CU.PosY;
    AZ := CU.CZ;
    AYaw := CU.Angle;
    APitch := CU.Pitch;
    AHP := CU.HP;
    AMaxHP := CU.MaxHP;
    AThr := 1.0;
    ARocketSide := -1;
  end
  else
  begin
    H := FGame.Heli;
    AAlive := H.Alive;
    AX := H.X;
    AY := H.Y;
    AZ := H.Z;
    AYaw := H.Yaw;
    APitch := H.Pitch;
    AHP := H.HP;
    AMaxHP := H.MaxHP;
    AThr := H.Throttle;
    ARocketSide := H.RocketSide;
  end;
  Typeface := TSkTypeface.MakeDefault;
  Font := TSkFont.Create(Typeface, 10);
  Paint := TSkPaint.Create(TSkPaintStyle.Stroke);
  Paint.AntiAlias := True;
  Paint.StrokeCap := TSkStrokeCap.Round;

  // everything below is drawn RELATIVE to the play field (APlay) and
  // clipped to it - the cockpit (including the radar) never slides under
  // the sidebar, whatever side it is docked to.
  ACanvas.Save;
  ACanvas.ClipRect(APlay);
  PW := APlay.Width;

  if not AAlive then
  begin
    Paint.Style := TSkPaintStyle.Fill;
    Paint.Color := $D8201005;
    ACanvas.DrawRoundRect(RectF(APlay.Left + PW * 0.3, APlay.Top + APlay.Height * 0.4, APlay.Left + PW * 0.7, APlay.Top + APlay.Height * 0.4 + 40), 8, 8, Paint);
    Paint.Color := $FFFF8060;
    ACanvas.DrawSimpleText('HELI DOWN - RESPAWNING', APlay.Left + PW * 0.34, APlay.Top + APlay.Height * 0.4 + 25, Font, Paint);
    ACanvas.Restore; // release the clip before leaving
    Exit;
  end;

  CX := APlay.Left + PW * 0.5;
  BY := APlay.Bottom;
  PitchOff := -APitch * 80.0;

  // ---- top frame + artificial horizon (Comanche cockpit lines) ----------
  Paint.Color := $FF2A2A2A;
  Paint.StrokeWidth := 8.0;
  ACanvas.DrawLine(PointF(APlay.Left, APlay.Top + 20 + PitchOff), PointF(APlay.Left + PW * 0.2, APlay.Top + 45 + PitchOff), Paint);
  ACanvas.DrawLine(PointF(APlay.Left + PW * 0.2, APlay.Top + 45 + PitchOff), PointF(CX, APlay.Top + 35 + PitchOff), Paint);
  ACanvas.DrawLine(PointF(CX, APlay.Top + 35 + PitchOff), PointF(APlay.Left + PW * 0.8, APlay.Top + 45 + PitchOff), Paint);
  ACanvas.DrawLine(PointF(APlay.Left + PW * 0.8, APlay.Top + 45 + PitchOff), PointF(APlay.Right, APlay.Top + 20 + PitchOff), Paint);
  ACanvas.DrawLine(PointF(APlay.Left + PW * 0.15, APlay.Top + 40 + PitchOff), PointF(APlay.Left + PW * 0.85, APlay.Top + 40 + PitchOff), Paint);

  // ---- bottom console trapezoid ------------------------------------------
  Paint.StrokeWidth := 24.0;
  ACanvas.DrawLine(PointF(APlay.Left, BY - 100), PointF(APlay.Left + PW * 0.15, BY - 110), Paint);
  ACanvas.DrawLine(PointF(APlay.Left + PW * 0.15, BY - 110), PointF(CX - 120, BY - 60), Paint);
  ACanvas.DrawLine(PointF(CX - 120, BY - 60), PointF(CX + 120, BY - 60), Paint);
  ACanvas.DrawLine(PointF(CX + 120, BY - 60), PointF(APlay.Left + PW * 0.85, BY - 110), Paint);
  ACanvas.DrawLine(PointF(APlay.Left + PW * 0.85, BY - 110), PointF(APlay.Right, BY - 100), Paint);

  // ---- radar (units of both teams, rotated so heli-forward is up) -------
  // anchored at the RIGHT edge of the play field, clear of the sidebar
  Rad := 46.0;
  Pt := PointF(APlay.Right - 96, BY - 74);
  Paint.Style := TSkPaintStyle.Fill;
  Paint.Color := $A6002010;
  ACanvas.DrawCircle(Pt, Rad, Paint);
  Paint.Style := TSkPaintStyle.Stroke;
  Paint.StrokeWidth := 2.0;
  Paint.Color := $FF3CA96A;
  ACanvas.DrawCircle(Pt, Rad, Paint);
  Paint.StrokeWidth := 1.0;
  Paint.Color := $603CA96A;
  ACanvas.DrawCircle(Pt, Rad * 0.66, Paint);
  ACanvas.DrawCircle(Pt, Rad * 0.33, Paint);
  Scale := Rad / 64.0; // radar range: 64 voxels
  // sweep line
  ACanvas.DrawLine(Pt, PointF(Pt.X + Cos(FGame.GameTime * 3.0) * Rad, Pt.Y + Sin(FGame.GameTime * 3.0) * Rad), Paint);
  Paint.Style := TSkPaintStyle.Fill;
  for I := 0 to FGame.UnitCount - 1 do
  begin
    U := FGame.Units[I];
    if U.Dying then
      Continue;
    DX := U.CX - AX;
    DZ := U.CZ - AZ;
    if (DX * DX + DZ * DZ) > (64.0 * 64.0) then
      Continue;
    // right vector = (-sin(yaw), cos(yaw)), forward = (cos(yaw), sin(yaw))
    RX := DX * (-Sin(AYaw)) + DZ * Cos(AYaw);
    RY := DX * Cos(AYaw) + DZ * Sin(AYaw);
    if U.IsEnemy then
      Paint.Color := $FFFF6A5A
    else
      Paint.Color := $FF3CD96A;
    ACanvas.DrawCircle(PointF(Pt.X + RX * Scale, Pt.Y - RY * Scale), 2.0, Paint);
  end;
  Paint.Color := $FF66E0FF;
  ACanvas.DrawCircle(Pt, 2.6, Paint);

  // ---- instruments: HP bar, throttle bar, altitude, rocket lamps ---------
  Paint.Style := TSkPaintStyle.Fill;
  // HP (anchored at the left edge of the play field)
  Paint.Color := $FF30343C;
  ACanvas.DrawRect(RectF(APlay.Left + 20, BY - 44, APlay.Left + 124, BY - 36), Paint);
  Paint.Color := $FFB03A2E;
  if AMaxHP > 0 then
    ACanvas.DrawRect(RectF(APlay.Left + 20, BY - 44, APlay.Left + 20 + 104 * (AHP / AMaxHP), BY - 36), Paint);
  Paint.Color := $FFE6ECF5;
  ACanvas.DrawSimpleText(format('HP %d/%d', [Round(AHP), Round(AMaxHP)]), APlay.Left + 20, BY - 50, Font, Paint);
  // throttle
  Paint.Color := $FF30343C;
  ACanvas.DrawRect(RectF(APlay.Left + 20, BY - 24, APlay.Left + 124, BY - 16), Paint);
  Paint.Color := $FF2E9ACD;
  ACanvas.DrawRect(RectF(APlay.Left + 20, BY - 24, APlay.Left + 20 + 104 * AThr, BY - 16), Paint);
  Paint.Color := $FFE6ECF5;
  ACanvas.DrawSimpleText(format('THR %d%%', [Round(AThr * 100)]), APlay.Left + 20, BY - 30, Font, Paint);
  // altitude + heading
  Txt := format('ALT %d', [Round(AY)]);
  ACanvas.DrawSimpleText(Txt, CX - 140, BY - 70, Font, Paint);
  Txt := format('HDG %d', [Round(AYaw * 180 / PI) mod 360]);
  ACanvas.DrawSimpleText(Txt, CX + 90, BY - 70, Font, Paint);
  // rocket lamps: the next pylon to fire glows, the other one is dim
  if ARocketSide < 0 then
  begin
    Paint.Color := $FF3CD96A;
    ACanvas.DrawCircle(PointF(CX - 60, BY - 76), 4, Paint);
    Paint.Color := $FF23343A;
    ACanvas.DrawCircle(PointF(CX + 60, BY - 76), 4, Paint);
  end
  else
  begin
    Paint.Color := $FF23343A;
    ACanvas.DrawCircle(PointF(CX - 60, BY - 76), 4, Paint);
    Paint.Color := $FF3CD96A;
    ACanvas.DrawCircle(PointF(CX + 60, BY - 76), 4, Paint);
  end;

  ACanvas.Restore; // end of the play-field clip
end;
{ The chase-camera HUD of the directly controlled unit - a compact bottom
  strip with the unit name, its voxel HP and the control hints (WASD /
  mouse / LMB / RMB / F-Esc), clipped to the play field. }

procedure TSkiaCatlingCommando3D.DrawChaseHints(const ACanvas: ISkCanvas; const APlay: TRectF);
var
  Paint: ISkPaint;
  Font: ISkFont;
  U: TSbxUnit;
  Txt: string;
  BY: Single;
begin
  U := FGame.ControlledUnit;
  if U = nil then
    Exit;
  Paint := TSkPaint.Create(TSkPaintStyle.Fill);
  Paint.AntiAlias := True;
  Font := TSkFont.Create(TSkTypeface.MakeDefault, 10);
  BY := APlay.Bottom;
  // backing strip
  Paint.Color := $D8101420;
  ACanvas.DrawRoundRect(RectF(APlay.Left + 12, BY - 34, APlay.Left + 360, BY - 8), 6, 6, Paint);
  // HP bar of the unit (continuous health pool fraction)
  Paint.Color := $FF30343C;
  ACanvas.DrawRect(RectF(APlay.Left + 20, BY - 24, APlay.Left + 124, BY - 16), Paint);
  if U.MaxHP > 0 then
  begin
    Paint.Color := $FF3CD96A;
    ACanvas.DrawRect(RectF(APlay.Left + 20, BY - 24, APlay.Left + 20 + 104 * (U.HP / U.MaxHP), BY - 16), Paint);
  end;
  Paint.Color := $FFE6ECF5;
  case U.Kind of
    sukSoldier:
      Txt := 'Catling: WASD walk, LMB laser, RMB/E/G dig, V freak-out';
    sukTank:
      Txt := 'Tank: WASD drive, mouse turret, LMB cannon';
  else
    Txt := 'Heli: WASD fly, Q/E altitude, LMB laser';
  end;
  ACanvas.DrawSimpleText(Txt, APlay.Left + 20, BY - 30, Font, Paint);
  Txt := format('%s  %d/%d  (F / Esc = RTS)', [TSbxUnit.KindName(U.Kind), Round(U.HP), Round(U.MaxHP)]);
  ACanvas.DrawSimpleText(Txt, APlay.Left + 132, BY - 30, Font, Paint);
end;
{ =============================================================================
  GAME OVERLAY (worker thread, drawn after the HUD)
============================================================================= }

procedure TSkiaCatlingCommando3D.DrawGameOverlay(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);
var
  Paint: ISkPaint;
  I, SelCount: Integer;
  U, T: TSbxUnit;
  P: TSbxProjectile;
  { leading dot colour of a projectile (the glow trail lives in SRC_RENDER) }
  CoreCol: TAlphaColor;
  W3, W3E: TVec3;
  Pt, Pt2, SelStart, SelEnd: TPointF;
  SelRect: TRectF;
  Selecting: Boolean;
  Play: TRectF;
  SmallFont2: ISkFont;
  { victory banner }
  BigFont, MidFont: ISkFont;
  Banner: TRectF;
  Txt: string;
  TW: Single;
  { dig tool preview state }
  DigUI: Boolean;
  DMode: Integer;
  DPX, DPY, DPZ, DGX, DGZ: Integer;
  { hover target crosshair state: picked cell, enemy-under-pick verdict
    and the armed command-bar pick mode }
  OX, OY, OZ: Integer;
  EnemyUnder: Boolean;
  CmdBarPick: Integer;
  { live prop box selection + selection / placement rings: any friendly
    unit inside the rubber band owns the box, prop state and projected
    screen radius helpers }
  AnyUnitSel: Boolean;
  PropPlacing: Boolean;
  PAX, PAY, PAZ, Dep, Ppxu, RR, DX, DY, DZ: Single;
begin
  EnsureOverlayCache;
  Paint := FOverlayPaint;
  Paint.Style := TSkPaintStyle.Fill;
  // small font of the BURIED status tags
  SmallFont2 := FOverlayFont9;

  // open world size dropdown: drawn on top of the play field
  DrawWorldCombo(ACanvas, ViewW, ViewH);

  { the interior cockpit view hides the minimap exactly like Heli mode }
  if (FMode <> sbmHeli) and (FControlCam <> 2) then
    DrawMinimap(ACanvas, ViewW, ViewH);

  if not FGame.Ready then
    Exit;

  // ---- VICTORY banner over the completed level ------------------------------
  if FGame.VictoryTimer > 0 then
  begin
    BigFont := FOverlayFont30;
    MidFont := FOverlayFont13;
    Banner := RectF(ViewW * 0.5 - 150, ViewH * 0.5 - 52, ViewW * 0.5 + 150, ViewH * 0.5 + 52);
    Paint.Style := TSkPaintStyle.Fill;
    Paint.Color := $B8101418;
    ACanvas.DrawRoundRect(Banner, 10, 10, Paint);
    Paint.Style := TSkPaintStyle.Stroke;
    Paint.StrokeWidth := 2.0;
    Paint.Color := $FFE0B050;
    ACanvas.DrawRoundRect(Banner, 10, 10, Paint);
    Paint.Style := TSkPaintStyle.Fill;
    Txt := 'VICTORY';
    TW := BigFont.MeasureText(Txt);
    Paint.Color := $FFE8C860;
    ACanvas.DrawSimpleText(Txt, ViewW * 0.5 - TW * 0.5, ViewH * 0.5 - 8, BigFont, Paint);
    Txt := format('Level %d cleared', [FGame.Level]);
    TW := MidFont.MeasureText(Txt);
    Paint.Color := $FFB8C4D8;
    ACanvas.DrawSimpleText(Txt, ViewW * 0.5 - TW * 0.5, ViewH * 0.5 + 22, MidFont, Paint);
  end;

  // ---- YOU LOST banner over the failed level --------------------------------
  if FGame.LostTimer > 0 then
  begin
    BigFont := FOverlayFont30;
    MidFont := FOverlayFont13;
    Banner := RectF(ViewW * 0.5 - 150, ViewH * 0.5 - 52, ViewW * 0.5 + 150, ViewH * 0.5 + 52);
    Paint.Style := TSkPaintStyle.Fill;
    Paint.Color := $B8101418;
    ACanvas.DrawRoundRect(Banner, 10, 10, Paint);
    Paint.Style := TSkPaintStyle.Stroke;
    Paint.StrokeWidth := 2.0;
    Paint.Color := $FFE05050;
    ACanvas.DrawRoundRect(Banner, 10, 10, Paint);
    Paint.Style := TSkPaintStyle.Fill;
    Txt := 'YOU LOST';
    TW := BigFont.MeasureText(Txt);
    Paint.Color := $FFFF6868;
    ACanvas.DrawSimpleText(Txt, ViewW * 0.5 - TW * 0.5, ViewH * 0.5 - 8, BigFont, Paint);
    Txt := format('Level %d failed', [FGame.Level]);
    TW := MidFont.MeasureText(Txt);
    Paint.Color := $FFB8C4D8;
    ACanvas.DrawSimpleText(Txt, ViewW * 0.5 - TW * 0.5, ViewH * 0.5 + 22, MidFont, Paint);
  end;

  // ---- projectile tracers (all modes) --------------------------------------
  // The visible flight ribbon is the SOFT VOLUMETRIC GLOW TRAIL SRC_RENDER
  // composites from the trail SSBO (binding 15: position, velocity, kind,
  // age). This 2D pass keeps only the compact leading dot at the exact
  // projectile position, so mortar / rocket / shell shots stay precisely
  // readable on the field without jagged polyline segments.
  for I := 0 to FGame.ProjCount - 1 do
  begin
    P := FGame.Projs[I];
    { Enemy tracers outside active sight stay hidden with the fog on. }
    if P.Enemy and EnemyProjHiddenByFog(P) then
      Continue;
    Pt := WorldToView(VoxelToWorld(Trunc(P.X), Trunc(P.Y), Trunc(P.Z)));
    if (Pt.X < 0) or (Pt.Y < 0) then
      Continue;
    { leading dot colour follows the payload of the shot: warm orange for
      blast, sand for sand charges, blue for water, dark amber for oil,
      ember for lava, toxic green for nitro }
    case P.Payload of
      Ord(TMaterialType.mtSand):
        CoreCol := $FFE8D44E;
      Ord(TMaterialType.mtWater):
        CoreCol := $FF50B0FF;
      Ord(TMaterialType.mtOil):
        CoreCol := $FFB07828;
      Ord(TMaterialType.mtLava):
        CoreCol := $FFFF6020;
      Ord(TMaterialType.mtNitro):
        CoreCol := $FF40E858;
    else
      CoreCol := $FFFFE060;
    end;
    if P.Kind = pkRocket then
      CoreCol := $FFFF6A30
    else if (P.Kind = pkShell) and P.Enemy then
      CoreCol := $FFFF5040
    else if (P.Kind = pkShell) and (not P.Enemy) then
      CoreCol := $FF50FFE0;
    Paint.Style := TSkPaintStyle.Fill;
    Paint.Color := CoreCol;
    ACanvas.DrawCircle(Pt, 2.2, Paint);
  end;

  { DIG TOOL preview - while the left button is held in the dig mode, a thin
    cyan line runs from the pressed START pick to the CURRENT cursor pick
    (the future tunnel line; without the drag it just marks the hide-hole
    spot). }
  if FMode = sbmDig then
  begin
    FParamLock.Acquire;
    try
      DigUI := FDigDragUI;
      DMode := FDigStartMode;
      DPX := FDigStartPX;
      DPY := FDigStartPY;
      DPZ := FDigStartPZ;
      DGX := FDigStartGX;
      DGZ := FDigStartGZ;
    finally
      FParamLock.Release;
    end;
    if DigUI and (DMode > 0) and (FPickMode > 0) then
    begin
      // start world point of the pressed pick
      if DMode = 1 then
        W3 := VoxelToWorld(DPX, DPY, DPZ)
      else
        W3 := VoxelToWorld(DGX, FGame.TerrainY(DGX, DGZ), DGZ);
      Pt := WorldToView(W3);
      if (Pt.X >= 0) and (Pt.Y >= 0) then
      begin
        // end world point = the current cursor pick (worker side)
        if FPickMode = 1 then
          W3E := VoxelToWorld(FPickX, FPickY, FPickZ)
        else
          W3E := VoxelToWorld(FPickGX, FGame.TerrainY(FPickGX, FPickGZ), FPickGZ);
        Pt2 := WorldToView(W3E);
        if (Pt2.X >= 0) and (Pt2.Y >= 0) then
        begin
          Paint.Style := TSkPaintStyle.Stroke;
          Paint.StrokeWidth := 1.6;
          Paint.Color := $FF40E0FF;   // thin cyan preview line
          ACanvas.DrawLine(Pt, Pt2, Paint);
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $CC40E0FF;
          ACanvas.DrawCircle(Pt, 3.0, Paint);   // start spot marker
          Paint.Color := $FFB8C4D8;
        end;
      end;
    end;
  end;

  { Heli mode and the interior cycle state share the cockpit screen: the
    minimap and the field markers stay off, the cockpit of the controlled
    heli (cycle state 2) or of the start heli fills the view. }
  if (FMode = sbmHeli) or (FControlCam = 2) then
  begin
    // a directly controlled unit in the EXTERIOR cycle state keeps the
    // chase camera hints - the cockpit stays for the interior views.
    if (FGame.ControlledUnitIdx >= 0) and (FControlCam <> 2) then
    begin
      Play := PlayRect(ViewW, ViewH);
      DrawChaseHints(ACanvas, Play);
      Exit;
    end;
    // cockpit + radar clipped inside the free play field
    Play := PlayRect(ViewW, ViewH);
    DrawCockpit(ACanvas, Play);
    Exit;
  end;

  { the interior cockpit view replaces the mortar aim crosshair }
  if (FMode = sbmMortar) and (FControlCam <> 2) then
  begin
    // aim crosshair at the 3D cursor pick
    if (FPickMode = 1) or (FPickMode = 2) then
    begin
      if FPickMode = 1 then
        W3 := VoxelToWorld(FPickX, FPickY, FPickZ)
      else
        W3 := VoxelToWorld(FPickGX, 0, FPickGZ);
      Pt := WorldToView(W3);
      if (Pt.X >= 0) and (Pt.Y >= 0) then
      begin
        Paint.Style := TSkPaintStyle.Stroke;
        Paint.StrokeWidth := 1.6;
        Paint.Color := $D8FFE060;
        ACanvas.DrawCircle(Pt, 14, Paint);
        ACanvas.DrawLine(PointF(Pt.X - 20, Pt.Y), PointF(Pt.X - 6, Pt.Y), Paint);
        ACanvas.DrawLine(PointF(Pt.X + 6, Pt.Y), PointF(Pt.X + 20, Pt.Y), Paint);
        ACanvas.DrawLine(PointF(Pt.X, Pt.Y - 20), PointF(Pt.X, Pt.Y - 6), Paint);
        ACanvas.DrawLine(PointF(Pt.X, Pt.Y + 6), PointF(Pt.X, Pt.Y + 20), Paint);
        Paint.Style := TSkPaintStyle.Fill;
      end;
    end;
    Exit;
  end;

  // ---- Build/RTS: selection box + unit markers ------------------------------
  SelRect := RectF(0, 0, 0, 0);
  FParamLock.Acquire;
  try
    Selecting := FSelectDrag;
    SelStart := PointF(FSelectX0, FSelectY0);
    SelEnd := PointF(FSelectX1, FSelectY1);
  finally
    FParamLock.Release;
  end;
  if Selecting then
  begin
    SelRect := TRectF.Create(SelStart, SelEnd);
    SelRect.NormalizeRect;
    Paint.Color := $5000FF00;
    Paint.Style := TSkPaintStyle.Fill;
    ACanvas.DrawRect(SelRect, Paint);
    Paint.Style := TSkPaintStyle.Stroke;
    Paint.StrokeWidth := 1.5;
    Paint.Color := $FF00FF00;
    ACanvas.DrawRect(SelRect, Paint);
    Paint.Style := TSkPaintStyle.Fill;
  end;

  SelCount := 0;
  AnyUnitSel := False;
  for I := 0 to FGame.UnitCount - 1 do
  begin
    U := FGame.Units[I];
    if U.Dying then
      Continue;
    { The marker anchors at the sub-voxel PosY (a flying heli unit marks its
      real altitude; ground units keep PosY in sync with BaseY). }
    W3 := VoxelToWorld(Trunc(U.CX), Trunc(U.PosY) + U.FH, Trunc(U.CZ));
    Pt := WorldToView(W3);
    if (Pt.X < 0) or (Pt.Y < 0) then
      Continue;
    // live box select: mark everything inside the rubber band
    if Selecting and (not U.IsEnemy) then
      U.Selected := SelRect.Contains(Pt);
    { The selected units are counted here for the status line; their visual
      marker is the flat ground-hugging ring SRC_RENDER draws from the
      selection flag of the SDF unit record - selection markers and unit
      HP live on the ground plane / in the sidebar (selected player HP
      shows in the stack of DrawHUD), never as floating 2D overlays. }
    if U.Selected then
    begin
      Inc(SelCount);
      if not U.IsEnemy then
        AnyUnitSel := True;
    end;
    { BURIED status tag over a stuck tank - the player sees immediately why
      it does not drive and that catlings must dig it out. }
    if (not U.IsEnemy) or (not EnemyHiddenByFog(U)) then
    begin
      if U.Buried then
      begin
        Paint.Color := $FFE8B050;
        ACanvas.DrawSimpleText('BURIED', Pt.X - 20, Pt.Y + 12, SmallFont2, Paint);
      end;
    end;
  end;

  { live prop box select: props only own the rubber band while NO friendly
    unit is inside it (the two selections stay mutually exclusive); each
    alive prop projects its mid-height point and takes / loses the flag
    with the box }
  if Selecting then
    for I := 0 to High(FPlacedProps) do
    begin
      if not FPlacedProps[I].Alive then
        Continue;
      if AnyUnitSel then
      begin
        FPlacedProps[I].Selected := False;
        Continue;
      end;
      W3 := VoxelToWorld(Trunc(FPlacedProps[I].X), Trunc(FPlacedProps[I].Y + FPlacedProps[I].Radius * 0.5), Trunc(FPlacedProps[I].Z));
      Pt := WorldToView(W3);
      FPlacedProps[I].Selected := (Pt.X >= 0) and (Pt.Y >= 0) and SelRect.Contains(Pt);
    end;

  { ---- prop markers: ground ring around every selected instance and the
    placement ghost anchor ring (the same flat ring look the units carry
    through SRC_RENDER - a screen-space circle sized from the prop's
    projected bounding radius, plus a short heading tick at the yaw) ---- }
  FParamLock.Acquire;
  try
    PropPlacing := (FPage = 2) and (FSelectedPropPath <> '');
  finally
    FParamLock.Release;
  end;
  for I := 0 to High(FPlacedProps) do
  begin
    if not FPlacedProps[I].Alive then
      Continue;
    if not FPlacedProps[I].Selected then
      Continue;
    W3 := VoxelToWorld(Trunc(FPlacedProps[I].X), Trunc(FPlacedProps[I].Y), Trunc(FPlacedProps[I].Z));
    Pt := WorldToView(W3);
    if (Pt.X < 0) or (Pt.Y < 0) then
      Continue;
    { screen radius of the bounding circle: pixels-per-voxel at the prop
      distance through the last render camera }
    DX := W3.X - FCamEye.X;
    DY := W3.Y - FCamEye.Y;
    DZ := W3.Z - FCamEye.Z;
    Dep := Max(DX * FCamFwd.X + DY * FCamFwd.Y + DZ * FCamFwd.Z, 0.02);
    Ppxu := (ViewW * 0.5 * VOXEL_WORLD) / Max(Dep * FCamTanX, 1e-4);
    RR := Max(8.0, FPlacedProps[I].Radius * Ppxu);
    Paint.Style := TSkPaintStyle.Stroke;
    Paint.StrokeWidth := 1.6;
    Paint.Color := $E040E0FF;
    ACanvas.DrawCircle(Pt, RR, Paint);
    { heading tick from the ring centre along the yaw }
    ACanvas.DrawLine(Pt, PointF(Pt.X + Cos(DegToRad(FPlacedProps[I].Yaw)) * RR, Pt.Y + Sin(DegToRad(FPlacedProps[I].Yaw)) * RR * 0.5), Paint);
    Paint.Style := TSkPaintStyle.Fill;
  end;
  if PropPlacing and ResolvePropAnchor(PAX, PAY, PAZ) then
  begin
    { ghost anchor: the cyan ring follows the cursor pick; the heading tick
      mirrors the live placement yaw }
    W3 := VoxelToWorld(Trunc(PAX), Trunc(PAY), Trunc(PAZ));
    Pt := WorldToView(W3);
    if (Pt.X >= 0) and (Pt.Y >= 0) then
    begin
      FParamLock.Acquire;
      try
        RR := DegToRad(FPropPlaceYaw);
      finally
        FParamLock.Release;
      end;
      Paint.Style := TSkPaintStyle.Stroke;
      Paint.StrokeWidth := 1.8;
      Paint.Color := $FF40E0FF;
      ACanvas.DrawCircle(Pt, 14, Paint);
      ACanvas.DrawLine(Pt, PointF(Pt.X + Cos(RR) * 14, Pt.Y + Sin(RR) * 7), Paint);
      Paint.Style := TSkPaintStyle.Fill;
    end;
  end;

  // ---- attack target markers of the selected units (Shoot orders) -------
  // A red crosshair is drawn on every unit an own unit is explicitly
  // hunting, so the attack order stays visible after the click.
  for I := 0 to FGame.UnitCount - 1 do
  begin
    U := FGame.Units[I];
    if U.Dying or U.IsEnemy or (U.TargetID = 0) then
      Continue;
    T := FGame.UnitBySerial(U.TargetID);
    if T = nil then
      Continue;
    { The crosshair of an enemy target outside active sight stays hidden
      with the fog of war on. }
    if T.IsEnemy and EnemyHiddenByFog(T) then
      Continue;
    W3 := VoxelToWorld(Trunc(T.CX), T.BaseY + T.FH, Trunc(T.CZ));
    Pt := WorldToView(W3);
    if (Pt.X < 0) or (Pt.Y < 0) then
      Continue;
    Paint.Style := TSkPaintStyle.Stroke;
    Paint.StrokeWidth := 1.6;
    Paint.Color := $FFFF4040;
    ACanvas.DrawCircle(Pt, 13, Paint);
    ACanvas.DrawLine(PointF(Pt.X - 18, Pt.Y), PointF(Pt.X - 8, Pt.Y), Paint);
    ACanvas.DrawLine(PointF(Pt.X + 8, Pt.Y), PointF(Pt.X + 18, Pt.Y), Paint);
    ACanvas.DrawLine(PointF(Pt.X, Pt.Y - 18), PointF(Pt.X, Pt.Y - 8), Paint);
    ACanvas.DrawLine(PointF(Pt.X, Pt.Y + 8), PointF(Pt.X, Pt.Y + 18), Paint);
    Paint.Style := TSkPaintStyle.Fill;
  end;

  { A live selection or an armed acid volley pick plus a hover over an
    attack target: the red target crosshair follows the mouse cursor
    whenever the picked cell sits on a visible enemy unit (within 2.5
    voxels horizontally of the pick and within the unit's own height +
    2.5 voxels vertically) or inside the enemy base zone. }
  FParamLock.Acquire;
  try
    CmdBarPick := FCmdBarPick;
  finally
    FParamLock.Release;
  end;
  if ((FGame.SelectedCount > 0) or (CmdBarPick = BTN_CMD_ACID)) and ((FPickMode = 1) or (FPickMode = 2)) then
  begin
    if FPickMode = 1 then
    begin
      OX := FPickX;
      OY := FPickY;
      OZ := FPickZ;
    end
    else
    begin
      OX := FPickGX;
      OY := FGame.TerrainY(FPickGX, FPickGZ);
      OZ := FPickGZ;
    end;
    EnemyUnder := FGame.InEnemyBase(OX, OZ);
    if not EnemyUnder then
      for I := 0 to FGame.UnitCount - 1 do
      begin
        U := FGame.Units[I];
        if U.Dying or (not U.IsEnemy) or EnemyHiddenByFog(U) then
          Continue;
        if (Hypot(U.CX - (OX + 0.5), U.CZ - (OZ + 0.5)) <= 2.5) and (Abs(U.PosY - OY) <= U.FH + 2.5) then
        begin
          EnemyUnder := True;
          Break;
        end;
      end;
    if EnemyUnder then
    begin
      FParamLock.Acquire;
      try
        Pt := PointF(FMousePos.X, FMousePos.Y);
      finally
        FParamLock.Release;
      end;
      Paint.Style := TSkPaintStyle.Stroke;
      Paint.StrokeWidth := 1.6;
      Paint.Color := $FFFF4040;
      ACanvas.DrawCircle(Pt, 13, Paint);
      ACanvas.DrawLine(PointF(Pt.X - 18, Pt.Y), PointF(Pt.X - 8, Pt.Y), Paint);
      ACanvas.DrawLine(PointF(Pt.X + 8, Pt.Y), PointF(Pt.X + 18, Pt.Y), Paint);
      ACanvas.DrawLine(PointF(Pt.X, Pt.Y - 18), PointF(Pt.X, Pt.Y - 8), Paint);
      ACanvas.DrawLine(PointF(Pt.X, Pt.Y + 8), PointF(Pt.X, Pt.Y + 18), Paint);
      Paint.Style := TSkPaintStyle.Fill;
    end;
  end;

  FParamLock.Acquire;
  try
    FSharedSelCount := SelCount;
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaCatlingCommando3D.SetMasterVolume(Value: Single);
begin
  FParamLock.Acquire;
  try
    if FGame <> nil then
      FGame.SetMasterVolume(Value);
  finally
    FParamLock.Release;
  end;
end;
{ =============================================================================
  MAP + PROP PERSISTENCE (zlib + base64 voxels inside one JSON file)
  The voxel payload rides the map as voxelsZlibB64; props list their model
  path relative to Models\ with forward slashes so files stay portable
  across machines. Version 1 files carry props only, version 2 the full
  map (terrain, silos, dug cells, trees) plus props.
============================================================================= }

function VoxelsToZlibBase64(const Data; ByteCount: NativeInt): string;
var
  Compressed: TMemoryStream;
  ZStream: TCompressionStream;
  B64: TBase64Encoding;
begin
  Result := '';
  if ByteCount <= 0 then
    Exit;

  Compressed := TMemoryStream.Create;
  try
    ZStream := TCompressionStream.Create(clFastest, Compressed);
    try
      ZStream.WriteBuffer(Data, ByteCount);
    finally
      // Free flushes the zlib trailer into Compressed.
      ZStream.Free;
    end;

    B64 := TBase64Encoding.Create(0);
    try
      Result := B64.EncodeBytesToString(Compressed.Memory, Compressed.Size);
    finally
      B64.Free;
    end;
  finally
    Compressed.Free;
  end;
end;

function ZlibBase64ToVoxels(const Encoded: string; var Dest; ExpectedBytes: NativeInt; out ErrMsg: string): Boolean;
var
  B64: TBase64Encoding;
  RawBytes: TBytes;
  Compressed: TMemoryStream;
  ZStream: TDecompressionStream;
  Chunk: array[0..65535] of Byte;
  OutPtr: PByte;
  TotalRead, Got: NativeInt;
begin
  Result := False;
  ErrMsg := '';
  if ExpectedBytes <= 0 then
  begin
    ErrMsg := 'Invalid expected voxel buffer size.';
    Exit;
  end;

  B64 := TBase64Encoding.Create(0);
  try
    try
      RawBytes := B64.DecodeStringToBytes(Encoded);
    except
      on E: Exception do
      begin
        ErrMsg := 'Base64 decode failed: ' + E.Message;
        Exit;
      end;
    end;
  finally
    B64.Free;
  end;

  if Length(RawBytes) = 0 then
  begin
    ErrMsg := 'Empty compressed voxel payload.';
    Exit;
  end;

  Compressed := TMemoryStream.Create;
  try
    Compressed.WriteBuffer(RawBytes[0], Length(RawBytes));
    Compressed.Position := 0;

    TotalRead := 0;
    OutPtr := @Dest;
    try
      ZStream := TDecompressionStream.Create(Compressed);
      try
        repeat
          Got := ZStream.Read(Chunk[0], SizeOf(Chunk));
          if Got > 0 then
          begin
            if TotalRead + Got > ExpectedBytes then
            begin
              ErrMsg := 'Decompressed voxel data exceeds expected grid size.';
              Exit;
            end;
            Move(Chunk[0], OutPtr[TotalRead], Got);
            Inc(TotalRead, Got);
          end;
        until Got = 0;
      finally
        ZStream.Free;
      end;
    except
      on E: Exception do
      begin
        ErrMsg := 'Zlib decompress failed: ' + E.Message;
        Exit;
      end;
    end;
    if TotalRead <> ExpectedBytes then
    begin
      ErrMsg := format('Voxel byte count mismatch (got %d, expected %d).', [TotalRead, ExpectedBytes]);
      Exit;
    end;
    Result := True;
  finally
    Compressed.Free;
  end;
end;

{ JSON string escape: backslash, double quote and the line breaks - model
  paths and map names stay valid whatever they contain. }
function JsonEscape(const S: string): string;
var
  I: Integer;
  SB: TStringBuilder;
begin
  SB := TStringBuilder.Create(Length(S) + 8);
  try
    for I := 1 to Length(S) do
      case S[I] of
        '\':
          SB.Append('\\');
        '"':
          SB.Append('\"');
        #10:
          SB.Append('\n');
        #13:
          SB.Append('\r');
      else
        SB.Append(S[I]);
      end;
    Result := SB.ToString;
  finally
    SB.Free;
  end;
end;

{ Invariant '.' decimal formatting of the exported floats. }
function InvF(V: Single): string;
begin
  Result := FloatToStr(V, GInvFS);
end;

{ Model path relative to Models\ with forward slashes ('Buildings/house'),
  or the plain file name when the path does not run through Models\. }
function PropModelRelPath(const APath: string): string;
var
  U: string;
  P: Integer;
begin
  Result := APath;
  U := AnsiUpperCase(APath);
  P := Pos('MODELS\', U);
  if P > 0 then
    Result := Copy(APath, P + 7, MaxInt);
  Result := StringReplace(Result, '\', '/', [rfReplaceAll]);
end;

procedure TSkiaCatlingCommando3D.ReadActiveVoxels(out Raw: TBytes);
var
  Bytes: NativeInt;
  Mapped: Pointer;
begin
  SetLength(Raw, 0);
  Bytes := NativeInt(Int64(FGridX) * FGridY * FGridZ * VOXEL_ELEM_SIZE);
  if (Bytes <= 0) or (FVoxels[FGridIndex] = 0) then
    Exit;
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FVoxels[FGridIndex]);
  Mapped := glMapBufferRange(GL_SHADER_STORAGE_BUFFER, 0, Bytes, GL_MAP_READ_BIT);
  if Mapped = nil then
  begin
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
    Exit;
  end;
  SetLength(Raw, Bytes);
  System.Move(Mapped^, Raw[0], Bytes);
  glUnmapBuffer(GL_SHADER_STORAGE_BUFFER);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
end;

procedure TSkiaCatlingCommando3D.UploadRestoredVoxels(const Raw: TBytes);
var
  Bytes: NativeInt;
begin
  Bytes := NativeInt(Int64(FGridX) * FGridY * FGridZ * VOXEL_ELEM_SIZE);
  if (Bytes <= 0) or (Length(Raw) < Bytes) then
    Exit;
  { both ping-pong buffers receive the same payload: the next PLAN /
    PHYSICS pair reads the current and writes the next, so the restored
    state survives the tick boundary from either side }
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FVoxels[0]);
  glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, Bytes, @Raw[0]);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FVoxels[1]);
  glBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, Bytes, @Raw[0]);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
  FGridIndex := 0;
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, FVoxels[0]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 1, FVoxels[1]);
  { wake the bricks (the next PLAN / PHYSICS pair rebuilds them around the
    restored cells), then re-run the heightmap / surface / bed and
    occupancy passes and queue their readbacks exactly like a tick - the
    next tick's map step turns the textures into the CPU-side maps }
  ResetBrickOccupancy;
  glUseProgram(FHeightProgram);
  glUniform3i(FLocHeight_Grid, FGridX, FGridY, FGridZ);
  glBindImageTexture(2, FHeightTex, 0, 0, 0, GL_WRITE_ONLY, GL_R8UI);
  glBindImageTexture(3, FSurfaceTex, 0, 0, 0, GL_WRITE_ONLY, GL_R8UI);
  glBindImageTexture(4, FBedTex, 0, 0, 0, GL_WRITE_ONLY, GL_R8UI);
  glDispatchCompute(FGridX div 8, FGridZ div 8, 1);
  glMemoryBarrier(GL_SHADER_IMAGE_ACCESS_BARRIER_BIT);
  glUseProgram(FOccProgram);
  glUniform3i(FLocOcc_Grid, FGridX, FGridY, FGridZ);
  glBindImageTexture(1, FOccTex, 0, 1, 0, GL_WRITE_ONLY, GL_R8UI);
  glDispatchCompute((FGridX div 8 + 3) div 4, (FGridY div 8 + 3) div 4, (FGridZ div 8 + 3) div 4);
  glMemoryBarrier(GL_SHADER_IMAGE_ACCESS_BARRIER_BIT);
  glUseProgram(0);
  glBindTexture(GL_TEXTURE_2D, FHeightTex);
  glBindBuffer(GL_PIXEL_PACK_BUFFER, FHeightPBOs[FHeightPBOIndex]);
  glGetTexImage(GL_TEXTURE_2D, 0, GL_RED_INTEGER, GL_UNSIGNED_BYTE, nil);
  glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
  glBindTexture(GL_TEXTURE_2D, 0);
  FHeightPBOIndex := FHeightPBOIndex xor 1;
  FHeightPBOIndex := (FHeightPBOIndex + 1) mod 3;
  if FHeightFilled < 2 then
    Inc(FHeightFilled);
  glBindTexture(GL_TEXTURE_2D, FSurfaceTex);
  glBindBuffer(GL_PIXEL_PACK_BUFFER, FSurfPBOs[FSurfPBOIndex]);
  glGetTexImage(GL_TEXTURE_2D, 0, GL_RED_INTEGER, GL_UNSIGNED_BYTE, nil);
  glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
  glBindTexture(GL_TEXTURE_2D, 0);
  FSurfPBOIndex := (FSurfPBOIndex + 1) mod 3;
  if FSurfFilled < 2 then
    Inc(FSurfFilled);
  glBindTexture(GL_TEXTURE_2D, FBedTex);
  glBindBuffer(GL_PIXEL_PACK_BUFFER, FBedPBOs[FBedPBOIndex]);
  glGetTexImage(GL_TEXTURE_2D, 0, GL_RED_INTEGER, GL_UNSIGNED_BYTE, nil);
  glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
  glBindTexture(GL_TEXTURE_2D, 0);
  FBedPBOIndex := (FBedPBOIndex + 1) mod 3;
  if FBedFilled < 2 then
    Inc(FBedFilled);
  FHeightValid := False;   // the next tick's readback re-validates it
  FMinimapImage := nil;
  FMinimapDirty := True;

end;

function TSkiaCatlingCommando3D.SaveMapToFile(const APath: string): Boolean;
var
  Raw: TBytes;
  SB: TStringBuilder;
  I, S, SX, SY, SZ: Integer;
  B64, MapName: string;
  D: TSBXDugCell;
  TR: TSBXTree;
  First: Boolean;
begin
  Result := False;
  try
    ReadActiveVoxels(Raw);
    if Length(Raw) = 0 then
      Exit;
    B64 := VoxelsToZlibBase64(Raw[0], Length(Raw));
    FParamLock.Acquire;
    try
      if FMapExportName <> '' then
        MapName := FMapExportName
      else
        MapName := WORLD_CAPTIONS[FGridPreset];
    finally
      FParamLock.Release;
    end;
    SB := TStringBuilder.Create(Length(B64) + 8192);
    try
      SB.Append('{'#10);
      SB.Append('  "version": 2,'#10);
      SB.Append('  "mapName": "').Append(JsonEscape(MapName)).Append('",'#10);
      SB.Append('  "map": {'#10);
      SB.Append('    "source": "').Append(JsonEscape(FMapSource)).Append('",'#10);
      if FOpenRARelPath <> '' then
        SB.Append('    "oraMapPath": "').Append(JsonEscape(FOpenRARelPath)).Append('",'#10);
      SB.Append('    "biome": ').Append(FMapBiome).Append(','#10);
      SB.Append('    "gridX": ').Append(FGridX).Append(','#10);
      SB.Append('    "gridY": ').Append(FGridY).Append(','#10);
      SB.Append('    "gridZ": ').Append(FGridZ).Append(','#10);
      { silo anchors of both sides: the ground line + base site restore
        through SetSideGround / SetSideBasePos so SiloPos resolves to the
        same anchor columns again }
      SB.Append('    "silos": [');
      for S := 0 to 1 do
        if FGame.SiloPos(S, SX, SY, SZ) then
        begin
          if S > 0 then
            SB.Append(', ');
          SB.Append('{"x": ').Append(SX).Append(', "y": ').Append(SY).Append(', "z": ').Append(SZ).Append('}');
        end;
      SB.Append('],'#10);
      SB.Append('    "voxelsZlibB64": "').Append(B64).Append('",'#10);
      { the carved cells of the current tick re-apply as eraser commands
        on load, exactly like a live dig step }
      SB.Append('    "dugCells": [');
      First := True;
      for I := 0 to FGame.DugCellCount - 1 do
      begin
        D := FGame.DugCells[I];
        if not First then
          SB.Append(', ');
        First := False;
        SB.Append('{"x": ').Append(D.X).Append(', "y": ').Append(D.Y).Append(', "z": ').Append(D.Z).Append('}');
      end;
      SB.Append('],'#10);
      SB.Append('    "trees": [');
      First := True;
      for I := 0 to FGame.TreeCount - 1 do
      begin
        TR := FGame.Trees[I];
        if not First then
          SB.Append(', ');
        First := False;
        SB.Append('{"x": ').Append(InvF(TR.X)).Append(', "y": ').Append(InvF(TR.Y)).Append(', "z": ').Append(InvF(TR.Z)).Append(', "crownR": ').Append(InvF(TR.CrownR)).Append(', "trunkH": ').Append(InvF(TR.TrunkH)).Append(', "phase": ').Append(InvF(TR.Phase)).Append(', "palm": ').Append(TR.Palm).Append('}');
      end;
      SB.Append(']'#10);
      SB.Append('  },'#10);
      SB.Append('  "props": [');
      First := True;
      for I := 0 to High(FPlacedProps) do
        if FPlacedProps[I].Alive then
        begin
          if not First then
            SB.Append(', '#10'    ');
          First := False;
          SB.Append('{"model": "').Append(JsonEscape(PropModelRelPath(FPlacedProps[I].ModelPath))).Append('", "x": ').Append(InvF(FPlacedProps[I].X)).Append(', "y": ').Append(InvF(FPlacedProps[I].Y)).Append(', "z": ').Append(InvF(FPlacedProps[I].Z)).Append(', "yaw": ').Append(InvF(FPlacedProps[I].Yaw)).Append(', "hp": ').Append(InvF(FPlacedProps[I].HP)).Append(', "maxHp": ').Append(InvF(FPlacedProps[I].MaxHP)).Append('}');
        end;
      SB.Append(']'#10);
      SB.Append('}');
      TFile.WriteAllText(APath, SB.ToString, TEncoding.UTF8);
    finally
      SB.Free;
    end;
    Result := True;
  except
    on E: Exception do
      SetOpenRAStatus('save failed: ' + E.Message);
  end;
end;

procedure TSkiaCatlingCommando3D.LoadMapFromFile(const APath: string);
var
  Json, B64: string;
  JV: TJSONValue;
  JO, JM, JP: TJSONObject;
  JA: TJSONArray;
  Version, I, S, N, Preset, Missing, Loaded, Slot: Integer;
  GX, GY, GZ, IX, IY, IZ: Integer;
  X, Y, Z, Yaw, HP, MaxHP, Rad: Double;
  TX, TY, TZ, TC, TT, TP: Double;
  Rel, AbsP: string;
  Raw: TBytes;
  ExpectedBytes: NativeInt;
  ErrMsg: string;
  TR: TSBXTree;
begin
  try
    Json := TFile.ReadAllText(APath, TEncoding.UTF8);
  except
    on E: Exception do
    begin
      SetOpenRAStatus('load failed: ' + E.Message);
      Exit;
    end;
  end;
  JV := TJSONObject.ParseJSONValue(Json);
  if JV = nil then
  begin
    SetOpenRAStatus('load failed: invalid JSON');
    Exit;
  end;
  try
    if not (JV is TJSONObject) then
    begin
      SetOpenRAStatus('load failed: not a map object');
      Exit;
    end;
    JO := TJSONObject(JV);
    Version := 0;
    JO.TryGetValue<Integer>('version', Version);
    if (Version <> 1) and (Version <> 2) then
    begin
      SetOpenRAStatus('load failed: unsupported version ' + IntToStr(Version));
      Exit;
    end;

    if Version = 2 then
    begin
      if not JO.TryGetValue<TJSONObject>('map', JM) then
      begin
        SetOpenRAStatus('load failed: map section missing');
        Exit;
      end;
      GX := 0;
      GY := 0;
      GZ := 0;
      JM.TryGetValue<Integer>('gridX', GX);
      JM.TryGetValue<Integer>('gridY', GY);
      JM.TryGetValue<Integer>('gridZ', GZ);
      if (GX <= 0) or (GY <= 0) or (GZ <= 0) then
      begin
        SetOpenRAStatus('load failed: invalid grid size');
        Exit;
      end;
      { the live grid always matches one of the world presets - the saved
        dimensions must resolve to the same preset or the file is foreign }
      Preset := -1;
      for I := 0 to WORLD_PRESET_COUNT - 1 do
        if (WORLD_PRESETS[I][0] = GX) and (WORLD_PRESETS[I][1] = GY) and (WORLD_PRESETS[I][2] = GZ) then
        begin
          Preset := I;
          Break;
        end;
      if Preset < 0 then
      begin
        SetOpenRAStatus('load failed: grid does not match a world preset');
        Exit;
      end;
      { decode BEFORE touching the live world so a broken payload leaves
        the running battle untouched }
      ExpectedBytes := NativeInt(Int64(GX) * GY * GZ * VOXEL_ELEM_SIZE);
      SetLength(Raw, ExpectedBytes);
      B64 := '';
      if (not JM.TryGetValue<string>('voxelsZlibB64', B64)) or (B64 = '') then
      begin
        SetOpenRAStatus('load failed: voxel payload missing');
        Exit;
      end;
      if not ZlibBase64ToVoxels(B64, Raw[0], ExpectedBytes, ErrMsg) then
      begin
        SetOpenRAStatus('load failed: ' + ErrMsg);
        Exit;
      end;
      { resize when the preset differs; the queued arena rebuild is
        dropped right after so the restored voxels survive }
      if Preset <> FGridPreset then
        ApplyWorldSize(Preset);
      FParamLock.Acquire;
      try
        FPendingClear := False;
        FPendingPreset := 0;
        FOpenRABuildQueued := False;
      finally
        FParamLock.Release;
      end;
      FGame.SetWorld(GX, GY, GZ);
      { silo anchors: the saved ground line + base site restore the same
        anchor columns (SiloPos derives from them) }
      if JM.TryGetValue<TJSONArray>('silos', JA) then
        for S := 0 to Min(1, JA.Count - 1) do
          if JA.Items[S] is TJSONObject then
          begin
            JP := TJSONObject(JA.Items[S]);
            IX := 0;
            IY := 0;
            IZ := 0;
            JP.TryGetValue<Integer>('x', IX);
            JP.TryGetValue<Integer>('y', IY);
            JP.TryGetValue<Integer>('z', IZ);
            if (IX > 0) and (IZ > 0) and (IY >= 1) then
            begin
              FGame.SetSideGround(S, IY);
              FGame.SetSideBasePos(S, IX, IZ);
            end;
          end;
      { biome + dug cells + tree anchors }
      I := FMapBiome;
      JM.TryGetValue<Integer>('biome', I);
      FMapBiome := I;
      FGame.ClearDugCells;
      if JM.TryGetValue<TJSONArray>('dugCells', JA) then
        for I := 0 to JA.Count - 1 do
          if JA.Items[I] is TJSONObject then
          begin
            JP := TJSONObject(JA.Items[I]);
            IX := 0;
            IY := 0;
            IZ := 0;
            JP.TryGetValue<Integer>('x', IX);
            JP.TryGetValue<Integer>('y', IY);
            JP.TryGetValue<Integer>('z', IZ);
            FGame.AddDugCell(IX, IY, IZ);
          end;
      FGame.ClearTrees;
      if JM.TryGetValue<TJSONArray>('trees', JA) then
        for I := 0 to JA.Count - 1 do
          if JA.Items[I] is TJSONObject then
          begin
            JP := TJSONObject(JA.Items[I]);
            TX := 0;
            TY := 0;
            TZ := 0;
            TC := 1.6;
            TT := 2;
            TP := 0;
            JP.TryGetValue<Double>('x', TX);
            JP.TryGetValue<Double>('y', TY);
            JP.TryGetValue<Double>('z', TZ);
            JP.TryGetValue<Double>('crownR', TC);
            JP.TryGetValue<Double>('trunkH', TT);
            JP.TryGetValue<Double>('phase', TP);
            TR.X := TX;
            TR.Y := TY;
            TR.Z := TZ;
            TR.CrownR := TC;
            TR.TrunkH := TT;
            TR.Phase := TP;
            TR.Palm := False;
            JP.TryGetValue<Boolean>('palm', TR.Palm);
            FGame.AddTree(TR);
          end;
      UploadRestoredVoxels(Raw);
      { the restored terrain is its own provenance from here on }
      FParamLock.Acquire;
      try
        FMapSource := 'custom';
        FMapExportName := ChangeFileExt(ExtractFileName(APath), '');
      finally
        FParamLock.Release;
      end;
    end;

    { props (both versions): a load replaces the placed set; missing model
      files skip with a status count instead of raising }
    FGame.ClearSelection;
    SetLength(FPlacedProps, 0);
    Loaded := 0;
    Missing := 0;
    if JO.TryGetValue<TJSONArray>('props', JA) then
      for I := 0 to JA.Count - 1 do
        if JA.Items[I] is TJSONObject then
        begin
          JP := TJSONObject(JA.Items[I]);
          Rel := '';
          X := 0;
          Y := 0;
          Z := 0;
          Yaw := 0;
          HP := 0;
          MaxHP := 0;
          JP.TryGetValue<string>('model', Rel);
          JP.TryGetValue<Double>('x', X);
          JP.TryGetValue<Double>('y', Y);
          JP.TryGetValue<Double>('z', Z);
          JP.TryGetValue<Double>('yaw', Yaw);
          JP.TryGetValue<Double>('hp', HP);
          JP.TryGetValue<Double>('maxHp', MaxHP);
          AbsP := ExtractFilePath(ParamStr(0)) + 'Models\' + StringReplace(Rel, '/', '\', [rfReplaceAll]);
          Slot := PropCloudSlotFor(AbsP);
          if Slot < 0 then
          begin
            Inc(Missing);
            Continue;
          end;
          if Length(FPlacedProps) >= MAX_PLACED_PROPS then
            Break;
          FParamLock.Acquire;
          try
            Rad := FPropCloudRadius[Slot];
          finally
            FParamLock.Release;
          end;
          N := Length(FPlacedProps);
          SetLength(FPlacedProps, N + 1);
          FPlacedProps[N].ID := FNextPropID;
          Inc(FNextPropID);
          FPlacedProps[N].ModelPath := AbsP;
          FPlacedProps[N].LabelName := ChangeFileExt(ExtractFileName(Rel), '');
          FPlacedProps[N].X := X;
          FPlacedProps[N].Z := Z;
          { version 1 rides on the CURRENT terrain, so its props re-seat
            onto the live surface; version 2 keeps the saved height (the
            restored terrain matches it by construction, the per-tick
            re-seat eases any drift) }
          if (Version = 1) and FHeightValid then
            FPlacedProps[N].Y := FGame.TerrainY(ClampI(Trunc(X), 0, FGridX - 1), ClampI(Trunc(Z), 0, FGridZ - 1))
          else
            FPlacedProps[N].Y := Y;
          FPlacedProps[N].Yaw := Yaw;
          while FPlacedProps[N].Yaw >= 360.0 do
            FPlacedProps[N].Yaw := FPlacedProps[N].Yaw - 360.0;
          while FPlacedProps[N].Yaw < 0.0 do
            FPlacedProps[N].Yaw := FPlacedProps[N].Yaw + 360.0;
          FPlacedProps[N].Radius := Rad;
          if MaxHP > 0 then
            FPlacedProps[N].MaxHP := MaxHP
          else
            FPlacedProps[N].MaxHP := 80.0 + Rad * 24.0;
          if (HP > 0) and (HP <= FPlacedProps[N].MaxHP) then
            FPlacedProps[N].HP := HP
          else
            FPlacedProps[N].HP := FPlacedProps[N].MaxHP;
          FPlacedProps[N].Selected := False;
          FPlacedProps[N].Alive := True;
          FPlacedProps[N].CloudSlot := Slot;
          Inc(Loaded);
        end;
    if Missing > 0 then
      SetOpenRAStatus(format('loaded: %d props (%d model files missing)', [Loaded, Missing]))
    else
      SetOpenRAStatus(format('loaded: %d props', [Loaded]));
  finally
    JV.Free;
  end;
end;

initialization
  GInvFS := TFormatSettings.Create;
  GInvFS.DecimalSeparator := '.';
  GInvFS.ThousandSeparator := #0;

end.

