{*******************************************************************************
  uSkiaCatlingCommandGame v0.72 (Sandbox Battle Logic - pure simulation, no GL / Skia)
********************************************************************************
  Gameplay layer for the uSkiaCatlingCommando3D voxel sandbox
  ("Catling Command"):
    - TSbxUnit: standard unit types (Catling / sukSoldier, Tank / sukTank,
      Heli / sukHeli) stored in ONE shared unit list. Ground units keep
      compact destructible footprints: a catling is 2x1x1, a tank 10 voxels
      (a 2x3 tub plus a 2x2 turret). Every unit owns a local footprint mask
      carved by explosions; a tank survives down to 5 of 10 voxels, a catling
      dies when it loses a voxel. Living units are rendered by procedural
      3D SDFs and stamp NO MAT_ARMOR_P/E placeholder cubes into the grid.
    - T-1000 wreck reflow & real team debris: destroyed units scatter loose
      MAT_ARMOR_P / MAT_ARMOR_E voxels that carry the cluster lineage id,
      fall under powder physics and rest on the sand; leftover voxels can
      reform an emergency tank, be picked up by a damaged tank, or merge
      two damaged units of the same type.
    - Rocket silo: each base owns ONE destructible mtWall anchor voxel at
      (SiloX, BaseH + 1, SiloZ); mortars launch fixed at (SiloX, BaseH + 5.0,
      SiloZ) and lock ("SILO LOST") once the anchor is destroyed.
    - A* pathfinding over XZ with bounded memory: preallocated arrays,
      MAX_ASTAR_EXPANSIONS = 1024 caps the worst case (closest reached node
      on failure), 8-neighbour search (1.414 diagonal cost, corner guards,
      slope / deep-water penalties) prefers gentle sand ramps. Water depth
      is measured against the supporting solid cell: tanks wade shallow
      water at +8.0 and never enter depth >= 2, catlings swim every depth
      (+4.0 shallow / +8.0 deeper), helicopters ignore water (no A* path).
    - Mortar shells: parabolic throw carrying either a powder blast or a
      compact material ball (Sand / Water / Oil / Lava / Nitro) with a small
      forward impulse on impact.
    - Helicopter as a full RTS unit: sukHeli lives in the shared unit list,
      flies straight over any terrain at HeightAt(x, z) + SBX_HELI_HOVER;
      SpawnHeliUnit staggers additional helis around the spawn column.
    - Unified direct control: FControlledUnitIdx (-1 = RTS camera, >= 0 =
      direct control of that unit index) with per-kind WASD controls (see
      TSbxControlInput).
    - Digging: OrderSelectedDigHole (click) digs a hide hollow and rests
      in cover; OrderSelectedDigTunnel (drag) carves a 3-wide standing
      lane along the drag line. Dug voxels are simply removed (no spoil
      heap lands behind the digger). Tanks buried under loose bulk matter
      freeze (Buried) until catlings dig them free.
    - Battlefield visuals (pure render markers): a 0.18 s LaserVisTimer
      after firing (two-stage beam glow in SRC_RENDER), measured CurSpeed,
      bounded ring buffers for tracks (96 entries) and flat dust puffs
      (32 entries) that never touch the heightmap, pathfinding or weights.
    - Minimal enemy AI: reinforces its side up to the shared MaxUnitsPerSide
      cap on free sand via spiral search, sends units across and fires
      occasional mortar shells ("Only Build" disables AI and enemy fire
      completely). MAT_STEAM (id 12) never counts as ground: tanks ignore it
      completely and catlings feel at most <= 0.05 voxels/tick lateral drift.
  The host (uSkiaCatlingCommando3D) calls, once per fixed tick (25 Hz):
  SetWorld / SetHeightmap / SetSurfaceMap / Update(Dt, HeliInput,
  ControlInput) and drains the produced Blasts, Walls, DugCells and
  StampClears/StampWrites into the GPU command pipeline. All simulation
  state is owned by the worker thread; the host submits user intents via
  locked pending flags.
  Author:  Lara Miriam Tamy Reschke
  License: Apache 2.0
  SPDX-License-Identifier: Apache-2.0
*******************************************************************************}


unit uSkiaCatlingCommandGame;
{$Q-}
{$R-}

interface

uses
  System.SysUtils, System.Math, System.Types, System.Generics.Collections,
  Yutani.Audio;

const
  { Material ids - mirror TMaterialType in uSkiaCatlingCommando3D.pas / MAT_* in GLSL.
    Keep this list, the Delphi enum and the MAT_* constants of the GLSL
    COMMON block in sync. }
  SBX_MAT_SAND = 1;
  SBX_MAT_WATER = 2;
  SBX_MAT_WALL = 3;
  SBX_MAT_WOOD = 4;
  SBX_MAT_FIRE = 5;       // matches MAT_FIRE (blast-ignited leaf / wood cells)
  SBX_MAT_POWDER = 6;
  SBX_MAT_NITRO = 7;
  SBX_MAT_OIL = 10;
  SBX_MAT_LAVA = 11;
  SBX_MAT_STEAM = 12;     // short-lived puff: never ground, never a lift
  SBX_MAT_ACID_ID = 13;   // matches MAT_ACID (vomit bursts of catlings)
  SBX_MAT_SALT = 14;
  SBX_MAT_PLANT = 15;
  SBX_MAT_ICE = 16;
  SBX_MAT_ARMOR_P = 17;   // player team armor (cyan)  - matches MAT_ARMOR_P
  SBX_MAT_ARMOR_E = 18;   // enemy team armor (red)   - matches MAT_ARMOR_E
  SBX_MAT_SOIL = 19;     // cohesive subsoil        - matches MAT_SOIL
  SBX_MAT_SNOW = 20;     // slow-settling snow      - matches MAT_SNOW

  { Combat tuning }
  SBX_MAX_STEP = 3;        // max walkable height difference between columns
  { Base damage of one projectile hit at the blast centre (before the
    radial falloff of DamageAt). The shell damage follows the TARGET kind:
    tank shells hurt armor, catling back-lasers barely scratch it. }
  SBX_DMG_SHELL_TANK = 36;
  SBX_DMG_SHELL_HELI = 22;
  SBX_DMG_SHELL_CAT = 14;
  SBX_DMG_MORTAR = 65;
  SBX_DMG_ROCKET = 42;
  SBX_DMG_ENEMYSHELL = 55;
  SBX_TANK_RANGE = 26.0;
  SBX_SOLDIER_RANGE = 15.0;
  SBX_TANK_CD = 3.2;
  SBX_SOLDIER_CD = 2.0;
  SBX_TANK_SPEED = 6.0;
  SBX_SOLDIER_SPEED = 8.0;
  { Per-side army limit: catlings, tanks and helis can be spawned freely at
    any time, but BOTH sides share the same live cap MaxUnitsPerSide
    (100..1000, default 256, Settings tab "Units/Side") - the player spawn
    buttons of the host and the enemy AI reinforcement gates measure against
    it. The two legacy constants below only keep their ids reserved. }
  SBX_MAX_PLAYER_UNITS = 112;
  SBX_MAX_ENEMY_UNITS = 16;
  { Bounds and default of the symmetric per-side unit cap (SetMaxUnitsPerSide
    clamps into this range). Lowering the cap at runtime never removes
    existing alive units - only new spawns wait until the side drops below
    the limit again. }
  SBX_UNIT_CAP_MIN = 100;
  SBX_UNIT_CAP_MAX = 1000;
  SBX_UNIT_CAP_DEFAULT = 256;
  { Compact unit clusters: a tank is exactly 10 voxels (a FULL 2x3 bottom
    tub of 6 voxels + the 2x2 turret centred on top), a catling exactly
    2 voxels (a flat 2x1x1 silhouette lying lengthwise at ground level).
    The combat thresholds below scale with these small counts. }
  SBX_TANK_DRIVE_MIN = 5;     // tank needs >= 5 of 10 voxels to keep driving
  SBX_SOLDIER_DIE_AT = 1;     // catling dies once it has fewer than 1 voxel

  { A* search limits (RAM / freeze protection, see FindPath) }
  MAX_ASTAR_EXPANSIONS = 1024;  // hard cap on expanded nodes per search
  ASTAR_DIAG_COST = 1.414;      // diagonal step cost (8-neighbour movement)

  { Heli tuning (SkiaVoxelComanche values scaled to voxel units).
    HELI_HOVER is the extra height a heli keeps above the terrain while
    flying orders in RTS mode (HeightAt(x, z) + HELI_HOVER), and it is also
    the spawn height above the arena ground line (BaseH + HELI_HOVER).
    HELI_MIN_TERRAIN is the minimum clearance (>= 2 voxels) a directly
    controlled heli keeps over the ground. }
  SBX_HELI_ROT = 1.6;          // rad/s yaw rate
  SBX_HELI_MAXSPEED = 26.0;   // voxels/s at full throttle
  SBX_HELI_VERT = 14.0;       // voxels/s climb rate
  SBX_HELI_ROCKET_CD = 0.45;
  SBX_HELI_MAXHP = 100;
  SBX_HELI_HOVER = 10.0;      // hover height above terrain / base line
  SBX_HELI_MIN_TERRAIN = 2.0; // crash floor clearance of the legacy mirror
  SBX_HELI_ALT_SLEW = 3.0;    // max RTS vertical slew (voxels/s)
  SBX_HELI_LASER_CD = 0.28;   // board laser / rocket salvo cooldown (s)
  SBX_HELI_VOXELS = 6;        // armor voxel count of the heli cluster
  { Sub-voxel movement: soft angle interpolation limit per tick }
  SBX_TURN_RATE = 12.0;       // rad/s max heading change (DeltaAngle lerp)
  { Catling dig step tuning (1:1 mass conservation, see TryCatlingDigStep) }
  SBX_DIG_INTERVAL_MIN = 4;   // dig every 4..6 ticks ...
  SBX_DIG_INTERVAL_MAX = 6;  // ... while the dig state is held
  { A dig order ends ON ITS OWN after this many successful grab steps -
    8 shovelled voxels make a small hollow / pit, then the catling stops
    digging (DigOrder := False, CatState = csIdle) and rests calmly in its
    hole. }
  SBX_DIG_MAX_STEPS = 8;
  { Team debris: loose armor voxels a destroyed unit scatters }
  SBX_TANK_VOXELS = 10;       // a tank owns exactly 10 voxels
  SBX_SOLDIER_VOXELS = 2;     // a catling owns exactly 2 voxels

  { T-1000 wreck reflow }
  SBX_CLUSTER_MAX = 31;       // cluster ids ride in the 5 unused spawn bits
  SBX_REFORM_MIN = 0.55;      // reform threshold: "half the hull plus a chain"
  SBX_REFORM_DELAY = 8.0;     // settling pause after the explosion before the
                              // wreck field sweeps the site and reforms (s)
  SBX_PICKUP_RADIUS = 5.0;    // part pickup radius around a damaged tank
  SBX_PICKUP_PER_TICK = 4;    // loose parts pulled back per tick
  SBX_MERGE_RADIUS = 3.0;     // wreck merge distance between two units
  SBX_MERGE_PER_TICK = 5;      // mask voxels transferred per tick
  SBX_WRECK_SWEEP = 5;         // half extent of the reform debris sweep (voxels)

  { Mortar material ball (payload charges) - compact radius: -2..2 offsets
    with r^2 <= 5, so a lava charge stays a tight blob instead of flooding. }
  SBX_BALL_R2 = 5;              // squared ball radius limit (~2.2 voxels)
  SBX_BALL_PUSH = 2.5;         // forward impulse offset along the flight dir

  { Unit separation: soft avoidance radius of the path-follow steering
    below; the per-kind lateral minimum distances live underneath. }
  SBX_UNIT_SEP = 1.7;
  { 3D line-of-sight sampling stride of the heightmap ray test (voxels):
    small enough that a thin ridge between two samples cannot hide a
    blocked shot. }
  SBX_LOS_STEP = 1.0;
  { Direct-fire projectile sweep: the integration of a shell steps at most
    this many voxels per substep sample, so a fast shell always impacts a
    mountain ridge crest instead of tunnelling through it (the per-tick
    substep count derives from the actual velocity, capped hard). }
  SBX_PROJ_MAX_SUBSTEPS = 16;
  SBX_PROJ_SAMPLE_DIST = 0.5;
  { 3D separation of flying helis: the lateral XZ distance every RTS heli
    keeps from every other heli (soft push, applied inside
    UpdateHeliUnits), plus the gentle vertical offset that staggers two
    helis sharing one order target into different altitude bands. The
    directly controlled heli is exempt - manual flight is never fought. }
  SBX_SEP_HELI = 5.5;
  { Lateral minimum distance in XZ a ground unit keeps from every other
    unit - a catling holds ~2.2 voxels, a tank ~3.8 voxels (the larger
    distance of a pair wins). Enforced by a soft push both while driving
    (path steering) and while standing (UpdateUnitSeparation), so units
    NEVER climb onto or stack over each other. Helis fly above the
    battlefield and keep no lateral box. }
  SBX_SEP_CATLING = 2.2;
  SBX_SEP_TANK = 3.8;
  { Mortar launch grace - ground collisions are ignored for this many
    seconds after the shot, so the shell cleanly leaves the launcher area
    (it starts clearly above the terrain, see FireArc). }
  SBX_MORTAR_GRACE = 0.15;
  { The ROCKET SILO is a single destructible ANCHOR voxel (mtWall, built by
    the host in BuildPresetCommands) sitting directly on the flat floor at
    (SiloX, BaseH + SBX_SILO_ANCHOR_DY, SiloZ). The silo stays operational
    while EXACTLY this cell is still wall (SiloIntact reads the column
    height + surface material); once it is blasted / shovelled away the
    mortar of that side is locked ("SILO LOST") until a Reset / new arena
    rebuilds the anchor. The visible silo look (flat ring, open hatch,
    team glow rim) is a pure render SDF - see
    uSkiaCatlingCommando3DShaders.pas. }
  SBX_SILO_ANCHOR_DY = 1;      // anchor cell sits one voxel above BaseH

  { LASER AFTERGLOW - every catling / heli shot keeps the two-stage beam
    visible for this long (seconds, counted down with the frame Dt by the
    game layer and uploaded to the render pass). }
  SBX_LASER_TIME = 0.18;
  { Minimum gap between two plays of the IDENTICAL sound effect: the game
    layer calls FAudio.PlaySoundEffect from nested per-cell loops (tree
    crunch, unit spawn), so without this cooldown dozens of overlapping
    voices would start within a single second. }
  SBX_SFX_MIN_GAP = 0.18;
  { TRACK MARKS. Ground units moving faster than SBX_TRACK_MIN_SPEED drop
    an oriented streak every ~SBX_TRACK_DROP_DIST voxels; the records live
    in a ring buffer of SBX_TRACK_MAX entries and age out after
    SBX_TRACK_MAX_AGE seconds. They are PURE render markers - no voxel of
    the grid is modified. }
  SBX_TRACK_MAX = 96;
  SBX_TRACK_MAX_AGE = 18.0;
  SBX_TRACK_MIN_SPEED = 0.25;
  SBX_TRACK_DROP_DIST = 1.4;
  { FLAT GROUND DUST PUFFS - short warm sand veils (ring buffer,
    SBX_DUST_MAX entries) behind rolling tanks, at catling dig steps and at
    mortar impacts. Visual only: they never affect the heightmap,
    pathfinding or unit weights. }
  SBX_DUST_MAX = 32;
  { Steam weight principle (see header): tanks ignore steam completely, a
    catling feels at most this tiny sideways breath per tick - never a
    permanent lift off the ground. The heightmap never reports steam as
    ground anyway (the shader excludes gases), so this is pure flavour. }
  SBX_STEAM_CATLING_NUDGE = 0.05;
  { SHORT-LIVED RADIAL FLASHES - a fixed pool of up to 8 active point
    flashes (explosions, shots, burning wrecks) rendered by SRC_RENDER as
    quadratic-attenuated light. Intensity decays by this factor per 25 Hz
    tick; a flash leaves the pool once it drops below SBX_FLASH_MIN. }
  SBX_FLASH_MAX = 8;
  SBX_FLASH_DECAY = 0.78;
  SBX_FLASH_MIN = 0.02;
  { TERRAIN SLOPE ALIGNMENT - ground units sample the heights this far
    ahead / behind / left / right along the heading, clamp the derived
    pitch / roll to this bound (radians) and ease toward the target. }
  SBX_SLOPE_AHEAD = 1.5;
  SBX_SLOPE_MAX_ANG = 0.55;
  SBX_SLOPE_SMOOTH = 0.25;
  { Uphill drives cost speed: the slowdown grows linearly with the climb
    angle up to this factor; a step higher than SBX_MAX_STEP is a cliff
    and blocks the move outright. }
  SBX_SLOPE_SPEED_MIN = 0.72;
  { HYBRID SDF TREE CANOPIES - the host mirrors every planted trunk anchor
    into the tree record list; soft crowns render above intact trunks. A
    tank driving over the anchor clears the record. }
  SBX_TREES_MAX = 64;

type
  { sukHeli = the player helicopter as a FULL RTS unit: it lives in the same
    FUnits list as tanks and catlings, receives move / attack orders like
    they do and flies straight to its target at HeightAt(x, z) +
    SBX_HELI_HOVER - no A* path, no burying. }
  TSbxUnitKind = (sukTank, sukSoldier, sukHeli);

  TSbxProjKind = (pkMortar, pkRocket, pkShell, pkEnemyShell);
  { Catling animation state for the 3D SDF renderer (evalCatlingSDF reads
    this via the unit render buffer; the pure game layer only owns the
    value). 0 = idle/move, 1 = dig, 2 = shoot, 3 = freak-out, 4 = vomit. }

  TSbxCatState = (csIdle = 0, csDig = 1, csShoot = 2, csFreakOut = 3, csVomit = 4);
  { Castle core module kinds (one of each per field half, see SetArenaGround). }

  TSbxModuleKind = (smkMortar, smkRamp, smkPad);
  { CPU-side explosion request handed to the DETONATE pass of the shader. }

  TSBXBlast = record
    VX, VY, VZ: Integer;   // blast centre (voxel coords)
    Radius, Force: Integer;
  end;
  { One unit-voxel stamp, written by the SRC_UNITS compute pass. The flags
    are encoded by the host into a single uint (bit layout in SRC_UNITS):
      Mat        - SBX_MAT_* id (clear records: 0 = plain armor clear)
      Vel        - optional knockback velocity 0..127 (payload / debris)
      Payload    - material balls also displace liquids and gases
      ClusterID  - T-1000 wreck lineage id 0..31 (armor + debris)
      DebrisClear- clear mode: remove ID-tagged wreck debris at this cell }

  TSBXStamp = record
    X, Y, Z: Integer;      // absolute grid cell
    Mat: Integer;           // SBX_MAT_* id
    Vel: Integer;           // knockback velocity for the PLAN flight
    Payload: Boolean;       // material ball (overwrites liquids/gases)
    ClusterID: Integer;     // wreck cluster lineage id 0..31
    DebrisClear: Boolean;   // clear phase: remove wreck debris of ClusterID
  end;
    { Estimated resting place of one far-flung wreck voxel (loose part). The
      voxel itself lives in the GPU grid; this record only marks the pickup
      target for a damaged tank driving back into the collection radius. }

  TSbxLoosePart = record
    X, Z: Single;          // estimated resting position (voxel coords)
    Y: Integer;            // estimated resting height (voxel coords)
  end;
  { One short-lived CPU-side steam puff marker (weight principle). Puffs are
    registered when OUR OWN water charge flashes on hot ground (the only
    steam event the pure game layer can know about - the shader creates the
    real voxels). A live puff never carries a unit: it only applies the tiny
    catling breath of SBX_STEAM_CATLING_NUDGE; tanks ignore it completely.
    Life mirrors the shader tuning (24u at -2u per tick = 12 ticks). }

  TSbxSteamPuff = record
    X, Z: Single;          // puff centre (voxel coords)
    Life: Single;          // seconds left on the marker
  end;
  { Wreck field of one exploded tank: the reform site of a T-1000 cluster.
    While ReformT counts down the debris settles; then either enough
    same-id voxels are left near the site to form an emergency tank, or the
    field disbands and the scattered parts stay as inert voxels. }

  TSbxWreckField = class
  public
    ID: Integer;           // cluster lineage id 1..31
    Kind: TSbxUnitKind;
    IsEnemy: Boolean;
    CX, CZ: Single;        // wreck site (voxel coords)
    ReformT: Single;       // > 0: settling countdown, 0: reform consumed
    DebrisNear: Integer;   // debris voxels estimated to rest near the site
    Total: Integer;        // blueprint voxel count of the unit kind
    Loose: TList<TSBxLoosePart>;  // scattered parts (pickup targets)
    constructor Create;
    destructor Destroy; override;
  end;
  { Enemy AI wall request -> host AddBoxCmd(mtWall). }

  TSBXWall = record
    X0, X1, Y0, Y1, Z0, Z1: Integer;
  end;
  { One dug-out cell of a catling 1:1 dig step. The host drains this list
    after Update and frees exactly these cells with an air paint command, so
    the game layer never needs grid read access. }

  TSBXDugCell = record
    X, Y, Z: Integer;
  end;
  { One oriented TRACK streak on the ground. XZ centre, heading (DirX /
    DirZ), streak width, age and lifetime - the host uploads the ring
    buffer into the FX SSBO and SRC_RENDER darkens MAT_SAND softly under
    the streaks. Pure render marker: no voxel of the grid is ever changed
    by it. }

  TSbxTrackMark = record
    X, Z, DirX, DirZ, Width, Age, MaxAge: Single;
  end;
  { One FLAT GROUND DUST PUFF (visual only) - a short warm sand veil behind
    a rolling tank, at a catling dig step or a mortar impact. Never affects
    the heightmap, pathfinding or unit weights. }

  TSbxDustPuff = record
    X, Y, Z, Radius, Age, MaxAge: Single;
  end;
  { One active point flash of the fixed 8-slot pool: position + radius
    (voxel units) and colour + intensity. The host uploads the live slots
    into uFlashPosRad / uFlashColInt every render frame. }

  TSBXFlash = record
    X, Y, Z, Radius: Single;      // posAndRadius (vec4)
    R, G, B, Intensity: Single;   // colorAndIntensity (vec4)
  end;
  { One hybrid SDF tree anchor: the trunk / anchor cells stay real voxels;
    the record feeds the soft SDF crown (radius, trunk height, sway phase,
    palm flag) while the anchor column still stands. }

  TSBXTree = record
    X, Y, Z: Single;              // anchor base (voxel units)
    CrownR: Single;               // crown radius (voxels)
    TrunkH: Single;               // trunk height (voxels)
    Phase: Single;                // wind sway phase offset
    Palm: Boolean;                // leaning palm crown
  end;
  { Live settings of the Settings tab (page 2 of the right-hand
    PageControl). The host owns the UI copy and applies the values to the
    camera input and the shader uniforms every frame. }

  TCommandSettings = record
    InvertMouseX: Boolean;        // flip the orbit drag X axis
    InvertMouseY: Boolean;        // flip the orbit drag Y axis
    InvertWheelZoom: Boolean;     // flip the wheel zoom direction
    CameraSpeed: Single;          // pan / orbit multiplier, 0.4 .. 1.6
    ShowClouds: Boolean;           // drifting cloud puffs render
    EnableFogOfWar: Boolean;      // fog of war dims the field
    TimeOfDay: Single;            // 0.0 .. 24.0 hours
    RenderStyle: Integer;         // 0 voxel, 1 brick, 2 clay
    WeatherMode: Integer;         // 0 auto, 1 clear, 2 rain, 3 snow
    FpsCap: Integer;              // render rate limit: 30/45/60/90/120/240
    MaxUnitsPerSide: Integer;     // symmetric army cap, 100..1000 (default 256)
  end;

  TSbxProjectile = record
    Kind: TSbxProjKind;
    X, Y, Z: Single;        // position (voxel coords)
    VX, VY, VZ: Single;    // velocity (voxels/s)
    Enemy: Boolean;        // fired by the AI side?
    Life: Single;          // fuse / self destruct
    { Seconds since the launch (counts up). While it is below
    SBX_MORTAR_GRACE, ground collisions right at the launch point are
    ignored so an arcing mortar never detonates in its own launcher bed. }
    Age: Single;
    { Mortar charge of the shot (0 = blast, else SBX_MAT_*): colours the
      tracer core and trail of the flight. }
    Payload: Integer;
    { Ensures each falling mortar shell rolls once for catling interception. }
    CatchRolled: Boolean;
  end;
  { heli record kept for the cockpit / minimap / respawn mirror. }

  TSbxHeli = record
    Alive: Boolean;
    HP, MaxHP: Integer;
    X, Y, Z: Single;
    VelX, VelY, VelZ: Single;
    Yaw, Pitch: Single;
    Throttle: Single;
    FireCd, Respawn: Single;
    RocketSide: Integer;
  end;
  { Heli input state, filled by the host from the keyboard (worker thread);
    drives the FHeli respawn mirror (the unified direct control uses
    TSbxControlInput below). }

  TSbxHeliInput = record
    Fwd, Back, TurnLeft, TurnRight, Up, Down: Boolean;
    ThrottleUp, ThrottleDown, FireRocket: Boolean;
  end;
  { Unified direct-control input: the host fills ONE of these per tick for
    whichever unit FControlledUnitIdx points at - catling, tank or heli.
    The per-kind meaning:
      Catling: MoveFwd/Back/Left/Right = WASD walk, Fire = back laser,
               Dig = RMB or E (1:1 sand shovel), Special = Q = freak-out,
               a second press during the freak-out vomits MAT_ACID.
      Tank:    MoveFwd/Back = hull drive, MoveLeft/Right = hull turn,
               TurretYaw = absolute turret angle, Fire = cannon (blocked
               while Buried - the tank only shudders shortly).
      Heli:    MoveFwd/Back/Left/Right = WASD fly, Up/Down = Q/E climb /
               descend (the altitude stays exactly as set - no terrain
               follow), Fire = board laser / rocket salvo. }

  TSbxControlInput = record
    MoveFwd, MoveBack, MoveLeft, MoveRight: Boolean;
    Up, Down: Boolean;          // heli climb / descend, catling nudge
    TurretYaw: Single;          // tank: absolute turret angle (radians)
    Fire, Dig, Special: Boolean; // LMB / RMB-or-E / Q of the direct mode
    { 3D mouse aim point of the direct mode: AimValid + the absolute voxel
      coordinates the host resolved from its current pick. Catlings and
      helis aim their laser / shells there (the tank also keeps its
      TurretYaw from the same point); without a valid pick the shooter
      falls back to firing straight ahead. }
    AimValid: Boolean;
    AimX, AimY, AimZ: Single;
  end;
  { A Tank, Catling or Heli as a destructible voxel cluster (the heli is a
    regular member of this class - kind sukHeli - and flies instead of
    walking A* paths). }

  TSbxUnit = class
  public
    Kind: TSbxUnitKind;
    IsEnemy: Boolean;
    CX, CZ: Single;          // centre on the ground plane (voxel coords)
    { Continuous sub-voxel position: CX/CZ and PosY are real Singles
    integrated with the frame Dt; Round() is applied ONLY when occupancy /
    dig cells are read or written in the voxel grid. PosY is the flight
    altitude of a heli (ground units keep it in sync with BaseY so the
    field can be used uniformly by the renderer). }
    PosY: Single;
    BaseY: Integer;          // lowest armor layer (topmost solid voxel + 1)
    Angle: Single;           // continuous heading (atan2(dz, dx))
    DesiredAngle: Single;    // heading the unit steers TOWARDS (lerp)
    TurretYaw: Single;       // tank: turret angle, independent of the hull
    Rot: Integer;            // quantized heading 0..3 for the voxel stamp
    Path: TList<TPoint>;     // A* waypoints (X = grid X, Y = grid Z)
    PathIdx: Integer;
    { Heli flight state (SkiaVoxelComanche): continuous target point for RTS
      orders (HTX/HTZ = -1 = none), lerped velocity + nose pitch, throttle. }
    HTX, HTZ: Single;        // heli move target (-1 = hover in place)
    VelX, VelY, VelZ: Single;  // current velocity (inertia via lerp)
    Pitch: Single;           // lerped nose pitch
    Throttle: Single;        // 0..1 (kept for the cockpit instrument)
    RocketSide: Integer;     // -1 / +1, alternating rocket pylon
    Speed: Single;
    FireCd: Single;
    FW, FH, FD: Integer;     // local footprint dims (x/y/z)
    Mask: TBytes;            // FW*FH*FD, 1 = voxel still alive
    { Continuous health pool of the whole cluster: every blast drains it by
      a radially faded share of the projectile's base damage, and the voxel
      count U.Alive mirrors it smoothly (see SyncAliveFromHP). The per-voxel
      HP cliff is gone - one shared pool per unit keeps the HUD bar and the
      diegetic damage wear moving with every single hit. }
    HP, MaxHP: Single;
    Blueprint: TBytes;       // original footprint (holes can heal back into it)
    Alive, Total: Integer;   // live voxels / voxels at spawn
    Selected: Boolean;
    Dying: Boolean;          // wreck already stamped, remove at cleanup
    LastOX, LastOY, LastOZ: Integer;  // last stamped origin (-1 = none)
    LastRot: Integer;
    StampDirty: Boolean;     // moved -> restamp this tick
    Refresh: Integer;        // restamp counter for stationary units
    { ---- direct control + states ---------------------------------------- }
    { Buried tank: >= 4 bulk-matter cells over/at the hull freeze the tank
    until catlings shovel the sand away. While Buried the tank cannot drive
    and only shudders shortly when trying to fire. }
    Buried: Boolean;
    BuriedCnt: Integer;      // covered cells counted this tick (status info)
    Shudder: Single;         // > 0: short rumble animation of a buried tank
    { Catling animation state + timer, drives evalCatlingSDF. }
    CatState: Integer;       // 0 idle, 1 dig, 2 shoot, 3 freak-out, 4 vomit
    CatT: Single;            // seconds left in the current state
    DigTimer: Integer;       // ticks until the next 1:1 dig step
    { Standing DIG ORDER of the RTS layer - True keeps the catling shovelling
    (csDig re-arms every tick, the dug cells are simply removed) until a new
    move / attack order or the Dig button clears it. The controlled catling
    does not use this flag (its RMB/E dig runs directly through
    TryCatlingDigStep). }
    DigOrder: Boolean;
    { Successful 1:1 grab steps of the CURRENT dig command. Every NEW dig
    command (RTS dig order / fresh dig press) resets the counter to 0; once
    it reaches SBX_DIG_MAX_STEPS the catling ends the digging on its own
    (DigOrder := False, CatState = csIdle) and rests calmly in its hollow. }
    DigStepsDone: Integer;
    { Edge mirror of the direct-control dig input (True while the RMB / E dig
    key was held in the previous tick) - only a NEW press counts as a new
    dig command and restarts the dig burst; simply keeping the key held
    never resets the step counter. }
    DigHeldLast: Boolean;
    { Dig job of the current dig order: 0 = plain dig, 1 = HIDE HOLE (sets
    InCover once the SBX_DIG_MAX_STEPS hollow is done), 2 = TUNNEL (carves
    the clean 3x3 sloped bore along the drag line towards DigEndX/Z and
    ends on its own at the line end). }
    DigJob: Integer;
    { TUNNEL parameters - the drag line runs from (DigStartX/Z at surface
    height DigStartY) to (DigEndX/Z at surface height DigEndY). The bore
    profile parameterizes the line by t in 0..1: it ramps down from the
    start surface to the floor level, holds the floor along the middle and
    ramps back up to the end surface (see TryCatlingTunnelStep). DigTunY
    keeps the computed floor level of the current order. }
    DigTunY: Integer;
    DigStartX, DigStartZ: Single;
    DigStartY, DigEndY: Single;
    DigEndX, DigEndZ: Integer;
    { True while the catling rests INSIDE its dug hide hole - it holds fire,
    stays hidden from enemy auto-acquisition and never moves until any new
    order releases it. }
    InCover: Boolean;
    { Laser beam of a catling / heli salvo: straight beam WITHOUT projectile
    physics, rendered as an sdCapsule from the back nozzle to the target.
    LaserVisTimer keeps the beam visible for SBX_LASER_TIME seconds after
    the shot (two-stage render beam). }
    LaserTX, LaserTY, LaserTZ: Single;
    LaserVisTimer: Single;
    { Measured CURRENT speed (voxels/s, updated every tick from the position
      delta) - gates the walk animation and the track drops. }
    CurSpeed: Single;
    LastCX, LastCZ: Single;
    { Previous-tick transform snapshot, taken at the start of every
      simulation tick. The renderer blends PrevCX/PrevPosY/PrevCZ/Angle/
      TurretYaw towards the current values with the tick interpolation
      factor, so SDF units, headlight cones and laser origins move smoothly
      between the fixed 25 Hz states at the free render frame rate. }
    PrevCX, PrevPosY, PrevCZ: Single;
    PrevAngle: Single;
    PrevTurretYaw: Single;
    { Terrain slope alignment: clamped pitch / roll angles (radians) of the
    ground under the hull, eased toward the sampled target every tick and
    uploaded to the SDF unit buffer (flying helis keep them at 0). }
    Pitch2, Roll2: Single;
    { Position of the last track-mark drop (-1000 = none). }
    LastTrackX, LastTrackZ: Single;
    { T-1000 + RTS command state }
    Serial: Integer;         // unique serial (attack target references)
    ClusterID: Integer;      // wreck lineage id 1..31 (0 = none yet)
    WreckID: Integer;        // wreck field this unit picks parts from
    TargetID: Integer;       // explicit attack target serial (0 = auto-acquire)
    AtkX, AtkZ: Integer;     // attack-move point (-1 = none)
    ChaseT: Single;          // attack chase path refresh timer
    { ---- feline zoomies + acid hairball (player catlings only) ------------ }
    { ZoomieTimer: 0 = calm, > 0 = seconds left of the sprint, < 0 = walking
      home from the finished sprint. ZoomieCooldown counts down to the next
      burst; the home spot and sprint direction ride ZoomieHome*/Dir*.
      AcidCooldown gates the combat hairball, HairballT is its wind-up. }
    ZoomieTimer: Single;
    ZoomieCooldown: Single;
    ZoomieHomeX, ZoomieHomeZ: Single;
    ZoomieDirX, ZoomieDirZ: Single;
    AcidCooldown: Single;    // seconds until the next acid hairball
    HairballT: Single;       // > 0: wind-up before the acid spit
    CatchCooldown: Single;   // seconds until the next mid-air mortar catch
    constructor Create(AKind: TSbxUnitKind; AIsEnemy: Boolean);
    destructor Destroy; override;
    procedure BuildShape;
    function LocalAt(LX, LY, LZ: Integer): Integer; inline;
    function CenterY: Single;
    { Team index of the unit: 0 = player side, 1 = enemy side. }
    function Side: Integer;
    class function KindName(AKind: TSbxUnitKind): string; static;
  end;

  TSandboxGame = class
  private
    FGridW, FGridH, FGridZ: Integer;
    FHeight: TBytes;         // W*Z, topmost solid voxel per column (0 = none)
    FHeightValid: Boolean;
    { Surface MATERIAL map of the topmost solid voxel (fed by the host from
    the GPU heightmap pass) - the bulk-matter classification of the
    buried-tank check and the catling dig step read it. Same layout as
    FHeight. }
    FSurface: TBytes;
    FSurfaceValid: Boolean;
    { Water BED map: Y of the supporting solid cell below the water top of
      a flooded column (same layout as FHeight; equals the column top on
      dry ground). The A* water rules read the depth as top - bed. }
    FBed: TBytes;
    FBedValid: Boolean;
    { A* scratch buffers of FindPath, sized once per world in SetWorld and
      shared by every search. FAStarGen is the stamp of the running search:
      FAStarSeenGen[Idx] = FAStarGen makes G[Idx] / Parent[Idx] valid (any
      other stamp reads as G = MaxInt / Parent = -1), FAStarClosedGen[Idx]
      = FAStarGen marks Idx as expanded. Stamps of finished searches always
      sit below the running FAStarGen, so a re-size needs no wipe; only the
      2^32 wraparound back to 0 clears both stamp arrays. }
    FAStarG: TArray<Integer>;
    FAStarParent: TArray<Integer>;
    FAStarHeap: TArray<Integer>;
    FAStarHeapF: TArray<Integer>;
    FAStarSeenGen: TArray<Cardinal>;
    FAStarClosedGen: TArray<Cardinal>;
    FAStarGen: Cardinal;
    FAwaitingTerrain: Boolean;
    FGameStarted: Boolean;
    FGameTime: Single;
    FTick: Cardinal;

    //Sound
    FAudio: TYutaniAudioEngine;
    FSfxDir: string;
    { Hold tails of the movement loops (seconds): a brief pause between two
      path segments or a slow turn tick must not chop the loop off - every
      kind keeps its sound alive for this long after the last real move. }
    FTankMoveHold: Single;
    FHeliMoveHold: Single;
    FCatMoveHold: Single;
    FAudioMuted: Boolean;

    FUnits: TObjectList<TSbxUnit>;
    FProjectiles: TList<TSBXProjectile>;
    FBlasts: TList<TSBXBlast>;
    FWalls: TList<TSBXWall>;
    FClears: TList<TSBXStamp>;
    FWrites: TList<TSBXStamp>;
    FWrecks: TObjectList<TSBxWreckField>;
    { Dug-out cells of the catling 1:1 dig steps - drained by the host every
    tick and freed with air paint commands. }
    FDugCells: TList<TSBXDugCell>;
    { Consumption head of FDugCells: entries below it are already drained.
      PopDugCell advances the head instead of shifting the list; the list
      clears itself once the head reaches Count. }
    FDugHead: Integer;
    { Short-lived CPU-side steam puff markers (weight principle: catlings
      feel a tiny breath inside one, tanks ignore them completely). }
    FSteamPuffs: TList<TSbxSteamPuff>;
    { Track marks + flat dust puffs (ring buffers, PURE render markers - the
      host uploads them into the FX SSBO every render frame; they never touch
      the heightmap or any unit state). }
    FTracks: TList<TSbxTrackMark>;
    FDust: TList<TSbxDustPuff>;
    { Fixed pool of up to SBX_FLASH_MAX active point flashes. New flashes
      reuse the weakest slot; intensity decays per tick inside UpdateFlashes. }
    FFlashes: array[0..SBX_FLASH_MAX - 1] of TSBXFlash;
    FFlashCount: Integer;
    { Hybrid SDF tree anchors of the arena scatter (mirrored by the host on
      every build; a crushed / collapsed anchor leaves the list). }
    FTrees: TList<TSBXTree>;

    { Resolved weather of the Settings tab (0 clear, 1 rain, 2 snow) - the
      sparse precipitation seeding of Update reads it. Set by the host. }
      FWeather: Integer;

    FHeli: TSbxHeli;
    { Heli record kept for the cockpit / minimap (respawn state and
    instruments). The FLIGHT MODEL of the active player heli is a sukHeli
    unit in FUnits; UpdateHeliLegacy only mirrors Respawn. }

    { ---- unified direct control ------------------------------------------ }
    { -1 = normal RTS camera; >= 0 = index into FUnits of the directly
      controlled unit (catling, tank or heli alike). Set via ControlUnit /
      ReleaseControl; the host reads ControlledUnit for the chase camera.
      The authoritative identity is FControlledSerial (FControlledUnitIdx
      only mirrors the current list slot and is recomputed from the serial
      every tick, so list deletions can never silently hand control to a
      different or enemy unit). }
    FControlledUnitIdx: Integer;
    { Serial of the directly controlled unit (0 = nobody).
      ControlledUnitBySerial resolves it to the live entry and also
      enforces not IsEnemy, so a stale index or serial can never transfer
      control to another unit or an enemy. }
    FControlledSerial: Integer;

    { ---- per-sound effect rate limiting ----------------------------------- }
    { Last FGameTime stamps of the frequently repeated effects; a replay of
      the identical sound waits at least SBX_SFX_MIN_GAP seconds so nested
      loops (crushed cells, mass spawns) cannot stack dozens of overlapping
      voices in a single second. }
      FLastCrunchTime: Single;
    FLastSpawnSfxTime: Single;
    FLastExplodeIdx: Integer;
    FLastImpactSfxTime: Double;
    FAmbiencePath: string;
    FOutcomeSfxPlayed: Boolean;
    FTankMoveSnd: Pointer;
    FHeliMoveSnd: Pointer;
    FCatMoveSnd: Pointer;
    { Resolved wav paths of the movement loops and the ambience beds: these
      sounds are (re)started on the audio engine every tick, so the paths
      are resolved once in the constructor - the tick loops never touch
      the disk. }
    FTankMovePath: string;
    FHeliMovePath: string;
    FCatMove1Path: string;
    FCatMove2Path: string;
    FRainSfxPath: string;
    FFarmSfxPath: string;

    { sandbox flow }
    FOnlyBuild: Boolean;      // AI / enemy spawns / enemy fire disabled
    FOnlyBuildCleanup: Boolean; // pending enemy removal (run inside Update)
    FMortarPayload: Integer;  // 0 = blast, else SBX_MAT_* ball charge
    FBaseH: Integer;          // arena ground line (module cores sit on it)
    { Symmetric per-side unit cap (SBX_UNIT_CAP_MIN..SBX_UNIT_CAP_MAX,
      default SBX_UNIT_CAP_DEFAULT): the enemy AI spawn / reinforcement gates
      measure against it and the host forwards the Settings tab value every
      tick via SetMaxUnitsPerSide, so both sides always share the exact same
      active limit. Lowering the cap at runtime keeps the alive units
      untouched - only new spawns wait until the side drops below it again. }
    FMaxUnitsPerSide: Integer;
    { Per-side ground line: the dam arena raises the reservoir-side base
    onto a dry shoreline terrace, so that half's modules and spawns use
    their own ground height instead of the global arena line. }
    FSideBaseH: array[0..1] of Integer;
    { Custom base / silo site per half (OpenRA import): FSideBaseCustom
      flags the halves whose base X / Z come from the imported mpspawn
      actors instead of the default formula positions. }
    FSideBaseX: array[0..1] of Integer;
    FSideBaseZ: array[0..1] of Integer;
    FSideBaseCustom: array[0..1] of Boolean;
    { Levelled spawn pads of an imported OpenRA map (per side): the anchor
      cell that centres the pad plus PadY = the STANDING LEVEL on the levelled
      pad surface (the first air voxel above it). The host registers them
      while building the imported world (the pad itself is flattened with
      soil fills / cliff carves before any unit exists); BeginBattle clamps
      the start armies inside the pad radius and rests them exactly at
      PadY, so no tank or catling ever spawns inside a cliff face or
      overhanging an edge. }
    FSpawnPadX, FSpawnPadZ: array[0..1] of Integer;
    FSpawnPadY: array[0..1] of Integer;
    FSpawnPadValid: array[0..1] of Boolean;
    FModuleOK: array[0..1, 0..2] of Boolean;  // [side, module kind]
    FSiloHP: array[0..1] of Single;

    { serial / cluster id allocators }
    FNextSerial: Integer;

    { RTS command feedback (shown in the status line by the host) }
    FSelectedCount: Integer;   // units currently selected (box / click)
    FLastPathFound: Boolean;  // last move order produced a path?
    FLastPathLen: Integer;    // waypoints of that path (0 = none)

    { Level progression: the level counter starts at 1 and advances each
      time the whole enemy force of an arena is eliminated. VictoryTimer
      counts the banner seconds down; FNextLevelPending tells the host to
      rebuild the arena with a fresh seed once it reaches zero. }
    FLevel: Integer;
    FVictoryTimer: Single;
    FNextLevelPending: Boolean;

    { enemy AI - spawn / attack / fire timers (no wall building) }
    FAISpawnT, FAIAttackT, FAIFireT: Single;
    FAITankNext: Boolean;

    { Defeat countdown: seconds left after losing the whole player force
      (and the player silo) until the arena rebuild is requested. }
      FLostTimer: Single;
    { Cached stereo mix (gain + pan) of the last live tank / heli movement
      loop sample - the hold tails keep playing at these values instead of
      jumping back to a fixed centre mix. }
    FLastTankGain, FLastTankPan: Single;
    FLastHeliGain, FLastHeliPan: Single;

    //audio
    { Audio listener mirror of the active camera (VOXEL coordinates): every
      spatial mix of a one-shot / loop sound measures its distance and
      stereo pan against this position. The host refreshes it every frame
      from the render camera. }
      FAudioCamX, FAudioCamY, FAudioCamZ: Single;
    { Normalized horizontal RIGHT vector of the listener (pan projection). }
    FAudioRightX, FAudioRightZ: Single;
    procedure UpdateMovementSfx(Dt: Single);
    function ResolveSfxPath(const SubDir, FileName: string): string;
    { Plays a one-shot at a voxel position: CalcSpatialMix turns the
      distance into a gain and the camera-relative side into a pan, then
      the effect plays with both. Assumes the audio engine exposes
      PlaySoundEffect(Path, Volume, Pan). }
    procedure PlaySfx3D(const Path: string; WX, WY, WZ: Single; BaseVol: Single);
    procedure PlayImpactSfx(WX, WY, WZ: Single; IsMortar: Boolean; Payload: Integer; Vol: Single = 1.0);
    procedure PlayMenuOutcomeSfx(Won: Boolean; Vol: Single = 1.0);
    procedure StopAllMovementSfx;

    function HeightAt(X, Z: Integer): Integer;
    { Depth of the water standing on a column: the distance between the
      water surface (topmost solid voxel of a flooded column) and the
      supporting solid cell below it. Dry columns report 0. }
    function WaterDepth(X, Z: Integer): Integer;
    { Underground floor tracking. The heightmap only reports the TOPMOST
      solid voxel of a column, so a covered dug bore is invisible to it.
      FloorAt scans downward from Min(FGridH - 2, Round(RefY) + 1): while
      the column top lies within step reach of the reference level it is
      the highest solid voxel below the scan start and the standing level
      sits on top of it; a column that towers above the reference (cliff
      face or the roof over a dug lane) reports the reference level
      itself, so a unit inside a tunnel keeps its tracked floor instead
      of snapping onto the roof. }
    function FloorAt(X, Z: Integer; RefY: Single): Integer;
    { Mirrors the continuous health pool into the voxel count:
      Alive = Ceil(Total * HP / MaxHP) while HP > 0, so every hit lowers
      the diegetic wear and the debris scatter smoothly with the pool. }
    procedure SyncAliveFromHP(U: TSbxUnit);
    function Walkable(X, Z: Integer): Boolean;
    { Seeds 1 to 2 random open-sky cells near the grid ceiling with the
      precipitation material of the resolved weather (rain = water, snow =
      snow) so puddles gather in craters and drifts pile on exposed surfaces
      without flooding the map. }
    procedure SeedPrecipitation;
    function FindPath(SX, SZ, TX, TZ: Integer; AKind: TSbxUnitKind): TList<TPoint>;
    procedure EmitBlast(VX, VY, VZ, Radius, Force: Integer);
    { Applies ONE radially faded share of the projectile's base damage to
      every unit near the blast - no per-cell multiplication spikes. The
      kind picks the base damage (shells follow the target kind); DmgScale
      multiplies the whole damage (material payload charges use it to weigh
      their splash). }
    procedure DamageAt(VX, VY, VZ, Radius, Force: Integer; AKind: TSbxProjKind; DmgScale: Single = 1.0; PlumeHeight: Single = 0.0);
    procedure FireShell(U: TSbxUnit; TX, TY, TZ: Single);
    procedure FireArc(OX, OY, OZ, TX, TY, TZ: Single; AKind: TSbxProjKind; Enemy: Boolean);
    procedure OrderUnit(U: TSbxUnit; TX, TZ: Integer);
    procedure UpdateUnits(Dt: Single);
    procedure UpdateProjectiles(Dt: Single);
    procedure UpdateHeli(Dt: Single; const Input: TSbxHeliInput);
    { Direct control of ONE unit (catling / tank / heli). Consumes the
    unified TSbxControlInput every tick while FControlledUnitIdx >= 0. }
    procedure UpdateControlledUnit(Dt: Single; const Input: TSbxControlInput);
    { Heli flight of the sukHeli units (RTS orders + hover altitude). }
    procedure UpdateHeliUnits(Dt: Single);
    { Buried tanks - count bulk matter over the hull, set / clear U.Buried
    so it drives on the moment the catlings free it. }
    procedure UpdateBuriedTanks;
    { Lateral XZ separation of ALL ground units - runs every tick for STANDING
    units too (not only while path-following), so two units ordered to the
    same spot or spawned onto each other softly drift apart and never climb
    / stack onto one another. The Y of every ground unit comes ONLY from
    the real terrain heightmap, never from another unit - a tank can
    therefore never "stand" on a catling. }
    procedure UpdateUnitSeparation;
    { Any live unit within R voxels of the column? (spawn search) }
    function OccupiedByUnit(X, Z: Integer; R: Single): Boolean;
    { Lateral minimum distance a unit keeps from every other unit - catling
    ~2.2, tank ~3.8 voxels (the larger distance of a pair wins; helis are
    skipped, they fly above the battlefield). }
    function SeparationOf(U: TSbxUnit): Single;
    { 3D heightmap line-of-sight between a shooter muzzle and a target
    point: samples the terrain height along the straight ray (at most
    SBX_LOS_STEP voxels per sample) and reports False when a mountain /
    ridge column stands higher than the ray at its position - direct-fire
    weapons then never acquire or shoot targets hidden behind terrain. }
    function LineOfSightClear(SX, SY, SZ, TX, TY, TZ: Single): Boolean;
    { Terrain line of sight for DIRECT-FIRE weapons (tanks / catlings /
    heli guns): walks the muzzle-to-target-centre segment in 1.0-voxel
    steps, skips the first / last 1.5 voxels around both combatants and
    reports False as soon as a column's terrain top stands above the ray.
    Indirect high-arc mortar fire never uses this gate. }
    function HasTerrainLineOfSight(SX, SY, SZ, TX, TY, TZ: Single): Boolean;
    { Feline zoomies + combat acid hairball of the PLAYER catlings - see
      UpdateCatlingZoomies / UpdateCatlingHairballs. }
    procedure UpdateCatlingZoomies(Dt: Single);
    procedure UpdateCatlingHairballs(Dt: Single);
    { Spits one short-range acid arc (a pkShell projectile carrying the
      SBX_MAT_ACID_ID payload) from the catling towards the target cell. }
    procedure SpitAcidHairball(U: TSbxUnit; TX, TY, TZ: Single);
    { Impact of the acid hairball: stamps a small MAT_ACID blob, deals
      18.0 splash damage inside radius 2.2 and flashes a green acid burst. }
    procedure AcidSplashDamage(VX, VY, VZ: Integer);
    { Mass-conserving dig step of a catling: carves a rounded bowl-shaped
    pit (circular radial footprint with a gently sloped stepped rim) in
    front, or frees a covering cell over a nearby friendly buried tank.
    Every freed cell deposits the EXACT same material 7..12 voxels behind
    with a wide lateral scatter onto the lowest column of the drop zone.
    Returns True when a voxel was actually grabbed, and every success
    increments U.DigStepsDone so the callers end the dig on their own
    after SBX_DIG_MAX_STEPS steps. }
    function TryCatlingDigStep(U: TSbxUnit): Boolean;
    { Towing pass of a rescuing catling: once the covering bulk matter of a
      friendly tank is shoveled off, the catling keeps pulling the freed
      hull outward toward the nearest open dry cell within 4..6 voxels,
      re-levels its pitch / roll onto the local floor slope and shovels
      single stray rim voxels aside through FDugCells. }
    function TowFreedTank(Cat, Tank: TSbxUnit): Boolean;
    { One mass-conserving TUNNEL dig step - carves the 3-wide standing lane
    towards DigEnd at the fixed tunnel height, lines the bore ceiling and
    side walls with wall shoring, deposits the grabbed voxel 1:1 behind /
    on the rims and ends the order at DigEnd. }
    function TryCatlingTunnelStep(U: TSbxUnit): Boolean;
    { A driving tank clears wood / plant cells in its hull band (walls
    hold) and spawns dust puffs, so small trees are run over. }
    procedure CrushTreesUnderTank(U: TSbxUnit);
    { Drops one oriented track streak into the ring buffer. }
    procedure DropTrackMark(X, Z, DirX, DirZ, Width: Single);
    { Drops one flat ground dust puff marker (visual only). }
    procedure DropDustPuff(X, Y, Z, Radius, MaxAge: Single);
    { Ages the track marks + dust puffs of the ring buffers (record updates
      always through a LOCAL variable copy). }
    procedure UpdateFx(Dt: Single);
    { Flash pool: spawns a short-lived radial light into the weakest slot
      and decays every live intensity by SBX_FLASH_DECAY per tick. }
    procedure SpawnFlash(X, Y, Z, Radius, R, G, B, Intensity: Single);
    procedure UpdateFlashes;
    { Scatters MAT_FIRE cells into the leaf cluster around a hit crown so
      explosion heat visibly ignites parts of the shattered foliage. }
    procedure SpawnTreeFires(CX, CY, CZ, Radius, Force: Integer);
    { Terrain slope alignment: samples the ground heights ahead / behind /
      left / right of the unit along its heading, clamps the derived pitch /
      roll to SBX_SLOPE_MAX_ANG and eases the unit's angles toward them.
      Returns the uphill speed factor (1.0 flat .. SBX_SLOPE_SPEED_MIN steep)
      and reports a blocking cliff in Cliff. }
    procedure UpdateUnitSlope(U: TSbxUnit; out SpeedFactor: Single; out Cliff: Boolean);
    { The controlled catling vomits a short MAT_ACID burst in front. }
    procedure VomitAcidAt(U: TSbxUnit);
    { Steam puff markers: registered when our water charge flashes on hot
      ground, aged out here; SteamBreathAt applies the catling-only nudge. }
    procedure UpdateSteamPuffs(Dt: Single);
    function SteamBreathAt(X, Z: Single): Single;
    procedure UpdateAI(Dt: Single);
    procedure StampUnit(U: TSbxUnit);
    procedure KillUnit(U: TSbxUnit; BlastForce: Integer);
    procedure RemoveUnitClean(U: TSbxUnit);
    procedure BeginBattle;
    { Victory watch: starts the banner countdown once every enemy unit
      (ground and air alike) plus every enemy structure is gone while at
      least one enemy existed during the match. }
    procedure UpdateVictory(Dt: Single);
    function CountTeam(Enemy: Boolean): Integer;
    function GetUnit(Index: Integer): TSbxUnit;
    function GetUnitCount: Integer;
    function GetProj(Index: Integer): TSbxProjectile;
    function GetProjCount: Integer;
    function GetBlast(Index: Integer): TSBXBlast;
    function GetBlastCount: Integer;
    function GetWall(Index: Integer): TSBXWall;
    function GetWallCount: Integer;
    { Dug-out catling cells drained by the host each tick. }
    function GetDugCell(Index: Integer): TSBXDugCell;
    function GetDugCellCount: Integer;
    function PopDugCell: TSBXDugCell;
    { Track marks + dust puffs read by the host per frame. }
    function GetTrack(Index: Integer): TSbxTrackMark;
    function GetTrackCount: Integer;
    function GetDust(Index: Integer): TSbxDustPuff;
    function GetDustCount: Integer;
    { Flash pool + tree anchors, read by the host per frame. }
    function GetFlash(Index: Integer): TSBXFlash;
    function GetFlashCount: Integer;
    function GetTree(Index: Integer): TSBXTree;
    function GetTreeCount: Integer;
    function GetStampClear(Index: Integer): TSBXStamp;
    function GetStampClearCount: Integer;
    function GetStampWrite(Index: Integer): TSBXStamp;
    function GetStampWriteCount: Integer;

    { T-1000 wreck reflow }
    function AllocClusterID: Integer;
    function FindWreckField(ID: Integer): TSbxWreckField;
    function FillMaskHole(U: TSbxUnit): Boolean;
    function TakeMaskVoxel(U: TSbxUnit): Boolean;
    procedure UpdateWrecks(Dt: Single);
    procedure UpdatePickup;
    procedure UpdateMerging;

    { mortar payload charges }
    procedure SpawnMaterialBall(PX, PY, PZ, VX, VZ: Single; AMat: Integer);
  public
    constructor Create;
    destructor Destroy; override;

    { castle core modules }
    procedure UpdateModules;
    function ModulePos(Side: Integer; Kind: TSbxModuleKind; out CX, CZ: Integer): Boolean;

    { Registers / removes hybrid SDF tree anchors (host mirrors the list). }
    procedure AddTree(const T: TSBXTree);
    procedure ClearTrees;
    function TreeAt(X, Z: Integer): Integer;

    procedure SetAudioMuted(Value: Boolean);

    { World / terrain plumbing }
    procedure SetWorld(W, H, D: Integer);
    procedure SetHeightmap(const Data: TBytes; Valid: Boolean);
    { Surface material map of the topmost voxel (bulk-matter checks) }
    procedure SetSurfaceMap(const Data: TBytes; Valid: Boolean);
    { Water bed map: Y of the supporting solid cell below the water top }
    procedure SetBedMap(const Data: TBytes; Valid: Boolean);
    procedure SetArenaGround(ABaseH: Integer);
    { Per-half ground line of the dam arena shoreline terrace. }
    procedure SetSideGround(ASide: Integer; ABaseH: Integer);
    function SideBaseH(ASide: Integer): Integer;
    { Custom base / silo site of one half (OpenRA import: the two farthest
      mpspawn actors). AX <= 0 resets the half to the default formula
      position; the silo anchor, module rows, start army and reinforcement
      spawns of that side all follow the custom site. }
    procedure SetSideBasePos(ASide, AX, AZ: Integer);
    { Levelled spawn pad of one half (OpenRA import): the host registers the
      pad centre (the chosen spawn anchor) plus PadY, the standing level on
      the levelled pad surface. BeginBattle clamps the start spawns of that
      side to <= 4 voxels around the centre and rests them exactly at PadY. }
    procedure SetSpawnPad(ASide, AX, AZ, AY: Integer);
    function SideBaseZ(ASide: Integer): Integer;
    { Base centre column of a half (custom site on imported maps). }
    function PlayerBaseX: Integer;
    function EnemyBaseX: Integer;
    procedure SetOnlyBuild(Value: Boolean);
    { Stores the symmetric per-side unit cap (clamped to
      SBX_UNIT_CAP_MIN..SBX_UNIT_CAP_MAX). The enemy AI reinforcement gates
      of UpdateAI and the host's player spawn buttons both measure against
      this single live limit; existing alive units stay untouched when the
      cap is lowered at runtime. }
    procedure SetMaxUnitsPerSide(Value: Integer);
    procedure RemoveEnemyArmy;
    { Resolved weather of the Settings tab (0 clear, 1 rain, 2 snow) - drives
      the sparse precipitation seeding inside Update. }
    procedure SetWeather(AWeather: Integer);
    { Public burst helpers for the host's Build-tab prop destruction: one
      flat dust veil at a voxel position (render ring buffer, never touches
      the grid) and one CPU blast request that carves a small crater through
      the regular FBlasts queue of the next tick. }
    procedure SpawnDustPuff(X, Y, Z, Radius, MaxAge: Single);
    procedure TriggerBlast(VX, VY, VZ, Radius, Force: Integer);
    { Dug-cell list access for the map save / load of the host: Clear empties
      the pending list, Add enqueues one carved cell that the host's command
      build frees with an eraser command exactly like a live dig step. }
    procedure ClearDugCells;
    procedure AddDugCell(X, Y, Z: Integer);

    { Fixed-tick simulation step (host passes TICK dt + the unified direct
    control input; HeliInput stays for the sbmHeli special case, which only
    drives the respawn mirror). }
    procedure Update(Dt: Single; const HeliInput: TSbxHeliInput; const ControlInput: TSbxControlInput);

    { Host intents (called on the worker thread) }
    procedure SpawnUnit(AKind: TSbxUnitKind; AIsEnemy: Boolean; AX, AZ: Integer);
    { Spawn ground units on the first FREE, OPEN column around the requested
    spot (small spiral search - skips walls and other units), Y = HeightAt
    + 0.5 sub-voxel rest; used by the spawn buttons so a new unit is
    instantly visible (StampUnit runs immediately). }
    procedure SpawnUnitAtBase(AKind: TSbxUnitKind; AIsEnemy: Boolean; AX, AZ: Integer);
    { Start army spawn of BeginBattle: every spawn runs through
      SpawnUnitAtBase's flat / dry / unit-free spiral search; on an imported
      OpenRA map the requested spot first clamps inside the levelled spawn
      pad (<= 4 voxels from the pad centre; the spiral's separation check
      keeps >= 2 voxels spacing between the units) and the unit rests
      exactly at the pad standing level PadY (PosY = BaseY = PadY). }
    procedure SpawnStartUnit(AKind: TSbxUnitKind; AIsEnemy: Boolean; DX, DZ: Integer);
    { Spawn a heli unit hovering over the base at Y = BaseH + 10. }
    procedure SpawnHeliUnit(AIsEnemy: Boolean; AX, AZ: Integer);
    procedure OrderSelected(TX, TZ: Integer);
    { DIG TOOL orders for the selected catlings.
    OrderSelectedDigHole (short click): walk to the clicked start point and
    dig a small hollow there (the regular 1:1 TryCatlingDigStep loop,
    SBX_DIG_MAX_STEPS = 8 voxels, simply removed from the grid); once
    the hollow is done every catling sets InCover := True and rests calmly
    inside. TY is the picked surface height (informational - the hole is
    dug relative to the catling's own standing level).
    OrderSelectedDigTunnel (drag): walk to DigStart first, then carve the
    3-wide standing lane along the line to DigEnd at the fixed tunnel
    height DigStartY - 4 (the dug voxels are simply removed); the
    order ends ON ITS OWN at DigEnd (DigOrder := False, csIdle). EY is the
    picked end surface height (informational - the stop is XZ based).
    AnySelectedCatlingDigging reports the state for the HUD highlight. }
    procedure OrderSelectedDigHole(TX, TY, TZ: Integer);
    procedure OrderSelectedDigTunnel(SX, SY, SZ, EX, EY, EZ: Integer);
    { ---- bottom command bar orders -----------------------------------------
      Each order forwards only to the matching units of the selection. }
    { Plain dig order (DigJob = 0): selected catlings walk to the point and
      shovel a shallow pit there without the cover rest. }
    procedure OrderSelectedDigPlain(TX, TY, TZ: Integer);
    { Full stop: every selected unit drops its path, flight target, attack
      target and dig order and releases its cover. }
    procedure OrderSelectedStop;
    { Hold position (tanks): the hull stops driving but keeps its explicit
      attack target and the auto-acquisition fire. }
    procedure OrderSelectedHold;
    { Hover in place (helis): the flight target clears so the machines
      hover at their current spot. }
    procedure OrderSelectedHover;
    { Combat acid hairball at a point: every selected catling whose acid
      cooldown has expired spits one arc at the target cell. }
    procedure OrderSelectedAcid(TX, TY, TZ: Single);
    { Kind bitmask of the current selection (1 catling, 2 tank, 4 heli) -
      the host derives the command bar button set from it. }
    function SelectedKinds: Integer;
    function AnySelectedCatlingDigging: Boolean;
    { Public terrain height query (HeightAt wrapper) - the host uses it to
    resolve the picked start / end points of the dig tool into voxel
    coordinates. }
    function TerrainY(X, Z: Integer): Integer;
    procedure OrderSelectedAttackUnit(T: TSbxUnit);
    procedure OrderSelectedAttackPoint(TX, TZ: Integer);
    procedure SelectSingle(U: TSbxUnit);
    procedure ClearSelection;
    { Select All - every own unit of ANY kind (tank, catling and heli alike)
    enters the selection, so the shared list behaves the same for all three
    unit types. }
    procedure SelectAllOwn;
    { Direct control: take over the (first) selected unit / release. }
    function ControlSelectedUnit: TSbxUnit;
    procedure ReleaseControl;
    procedure FireMortar(TX, TY, TZ: Single);
    function GetPlayerUnitCount: Integer;
    function GetEnemyUnitCount: Integer;
    { Is X an own unit that can be taken over (heli/tank/catling)? }
    function ControlledUnit: TSbxUnit;

    { Picking / queries for the Select-Shoot tool }
    function UnitAt(X, Y, Z: Integer): TSbxUnit;
    function UnitBySerial(ID: Integer): TSbxUnit;
    { Direct-control variant of UnitBySerial: an enemy unit never
      qualifies, so control can never pass to the enemy side. }
    function ControlledUnitBySerial(ID: Integer): TSbxUnit;
    function InEnemyBase(X, Z: Integer): Boolean;
    function ModuleIntact(Side: Integer; Kind: TSbxModuleKind): Boolean;
    function ModuleCore(Side: Integer; Kind: TSbxModuleKind; out CX, CY, CZ: Integer): Boolean;
    { ROCKET SILO of a base - the single anchor column (the destructible
    mtWall voxel sits at CX, BaseH + 1, CZ); CY is the ground line BaseH.
    Every mortar launches fixed at (CX, CY + 5.0, CZ). The visible ring /
    hatch look is a pure render SDF over this position (see
    uSkiaCatlingCommando3DShaders.pas). }
    function SiloPos(Side: Integer; out CX, CY, CZ: Integer): Boolean;
    { True while EXACTLY the one anchor voxel (SiloX, BaseH + 1, SiloZ) is
    still wall (column top >= BaseH + 1 AND surface material wall); once it
    is blasted / shovelled away the mortar of that side is locked ("SILO
    LOST") until a Reset / new arena rebuilds the anchor. }
    function SiloIntact(Side: Integer): Boolean;

    { ---- tunnel stealth ---------------------------------------------------
      A unit inside a covered dug bore (the heightmap reports a solid roof
      more than 3 voxels above its head) is invisible to the OPPOSING side
      unless one of its units stands close and low enough for a direct
      portal line of sight; its OWN side always sees, selects and commands
      it. The host reads IsUnitSpottedBySide to gate the enemy records of
      the render upload and the fog-of-war reveal. }
    { True while an intact solid roof stands above the unit (its column's
      terrain top rises more than 3 voxels over the unit's head). }
    function IsUnitUnderTunnelRoof(const U: TSbxUnit): Boolean;
    { Face-to-face portal sight: both units stand within 3.5 voxels and
      2.5 height of each other and the three midpoint samples between them
      (at Target.PosY + 1.0) pass through open air. }
    function HasDirectPortalLineOfSight(const Observer, Target: TSbxUnit): Boolean;
    { Can ViewerSide see Target? Own units always; surface units always;
      tunnelled units only through a direct portal line of sight. }
    function IsUnitSpottedBySide(const Target: TSbxUnit; ViewerSide: Integer): Boolean;

    //audio
    procedure UpdateAmbienceSfx(Biome: Integer; Muted: Boolean; Vol: Single = 0.30);
    { Audio listener mirror of the render camera (VOXEL coordinates) plus
      the normalized horizontal right vector - the host refreshes it every
      frame before the game tick. }
    procedure SetAudioListener(CamX, CamY, CamZ, RightX, RightZ: Single);
    { Camera-relative stereo mix of a voxel-space sound position: Gain falls
      linearly from full at 18 voxels distance to 0.08 at 113 voxels, Pan
      is the projection of the horizontal offset onto the right vector
      clamped to +/-0.85. }
    procedure CalcSpatialMix(WX, WY, WZ: Single; out Gain, Pan: Single);
    procedure SetMasterVolume(Value: Single);

    { Read by the host after Update to feed the GPU }
    property Units[Index: Integer]: TSbxUnit read GetUnit;
    property UnitCount: Integer read GetUnitCount;
    property Projs[Index: Integer]: TSbxProjectile read GetProj;
    property ProjCount: Integer read GetProjCount;
    property Blasts[Index: Integer]: TSBXBlast read GetBlast;
    property BlastCount: Integer read GetBlastCount;
    property Walls[Index: Integer]: TSBXWall read GetWall;
    property WallCount: Integer read GetWallCount;
    { Pending 1:1 dig holes (host frees them with air commands) }
    property DugCells[Index: Integer]: TSBXDugCell read GetDugCell;
    property DugCellCount: Integer read GetDugCellCount;
    { Track marks + flat dust puffs - uploaded by the host into the FX render
    SSBO every frame (pure visual, ring buffers). }
    property Tracks[Index: Integer]: TSbxTrackMark read GetTrack;
    property TrackCount: Integer read GetTrackCount;
    property Dust[Index: Integer]: TSbxDustPuff read GetDust;
    property DustCount: Integer read GetDustCount;
    { Active point flashes + tree anchors (uploaded by the host into the
      flash uniforms / tree SSBO of SRC_RENDER every frame). }
    property Flashes[Index: Integer]: TSBXFlash read GetFlash;
    property FlashCount: Integer read GetFlashCount;
    property Trees[Index: Integer]: TSBXTree read GetTree;
    property TreeCount: Integer read GetTreeCount;
    property StampClears[Index: Integer]: TSBXStamp read GetStampClear;
    property StampClearCount: Integer read GetStampClearCount;
    property StampWrites[Index: Integer]: TSBXStamp read GetStampWrite;
    property StampWriteCount: Integer read GetStampWriteCount;

    property Heli: TSbxHeli read FHeli;
    { Index of the directly controlled unit (-1 = RTS camera), plus read
    access for the host's chase camera and its Control button. }
    property ControlledUnitIdx: Integer read FControlledUnitIdx;
    property Ready: Boolean read FGameStarted;
    property HeightValid: Boolean read FHeightValid;
    property GridW: Integer read FGridW;
    property GridH: Integer read FGridH;
    property GridZ: Integer read FGridZ;
    property GameTime: Single read FGameTime;
    property PlayerUnitCount: Integer read GetPlayerUnitCount;
    property EnemyUnitCount: Integer read GetEnemyUnitCount;
    { RTS command feedback for the status line: how many units are selected
      and whether the last move order found an A* path (and how long it is). }
    property SelectedCount: Integer read FSelectedCount;
    property LastPathFound: Boolean read FLastPathFound;
    property LastPathLen: Integer read FLastPathLen;
    { 0 = real powder explosion, else SBX_MAT_* material ball charge }
    property MortarPayload: Integer read FMortarPayload write FMortarPayload;
    property OnlyBuild: Boolean read FOnlyBuild;
    { Symmetric per-side unit cap both armies share (see SetMaxUnitsPerSide). }
    property MaxUnitsPerSide: Integer read FMaxUnitsPerSide;
    { Ground line of the arena (module cores are placed on top of it) }
    property ArenaGround: Integer read FBaseH;
    { Level progression: the completed level counter (banner text), the
      remaining banner seconds and the arena rebuild request flag. }
    property Level: Integer read FLevel;
    property VictoryTimer: Single read FVictoryTimer;
    { Remaining defeat countdown seconds (0 = no loss pending). }
    property LostTimer: Single read FLostTimer;
    property NextLevelPending: Boolean read FNextLevelPending;
  end;

implementation

const
  SBX_GRAV_MORTAR = 30.0;   // parabola gravity (voxels/s^2)
  SBX_GRAV_ROCKET = 18.0;
  SBX_GRAV_SHELL = 6.0;

var
  { Deterministic LCG - the game logic runs exclusively on the worker
    thread, so no locking is required (System.Random is not thread-safe). }
  SBXSeed: Cardinal = $2F6E2B1;

function SBXRnd: Single;
begin
  SBXSeed := SBXSeed * 1664525 + 1013904223;
  Result := (SBXSeed shr 8) and $FFFFFF / 16777216.0;
end;
{ =============================================================================
  TSbxUnit
============================================================================= }

constructor TSbxUnit.Create(AKind: TSbxUnitKind; AIsEnemy: Boolean);
begin
  inherited Create;
  Kind := AKind;
  IsEnemy := AIsEnemy;
  Path := TList<TPoint>.Create;
  PathIdx := 0;
  FireCd := 1.0;            // SpawnUnit randomizes the first volley
  Angle := 0;
  DesiredAngle := 0;       // smoothed steering target
  Rot := 0;
  CX := 0;
  CZ := 0;
  BaseY := 1;
  Selected := False;
  Dying := False;
  LastOX := -1;
  LastOY := -1;
  LastOZ := -1;
  LastRot := 0;
  StampDirty := True;      // stamp immediately after spawn
  Refresh := 12;
  Serial := 0;              // the game assigns a unique serial on spawn
  ClusterID := 0;          // ... and the wreck lineage id
  WreckID := 0;
  TargetID := 0;
  AtkX := -1;
  AtkZ := -1;
  ChaseT := 0;
  { feline zoomies + acid hairball start calm (player catlings only) }
  ZoomieTimer := 0;
  ZoomieCooldown := 22.0 + SBXRnd * 23.0;   // first burst 22..45 s in
  ZoomieHomeX := 0;
  ZoomieHomeZ := 0;
  ZoomieDirX := 1.0;
  ZoomieDirZ := 0;
  AcidCooldown := 24.0 + SBXRnd * 12.0;
      // first hairball 14..22 s in
  HairballT := 0;
  CatchCooldown := 0;
  { ---- sub-voxel position, heli flight, states ---- }
  PosY := 1;
  TurretYaw := 0;
  HTX := -1;
  HTZ := -1;
  VelX := 0;
  VelY := 0;
  VelZ := 0;
  Pitch := 0;
  Throttle := 0.5;
  RocketSide := 1;
  Buried := False;
  BuriedCnt := 0;
  Shudder := 0;
  CatState := 0;            // csIdle
  CatT := 0;
  DigTimer := 0;
  DigOrder := False;        // no standing dig order at spawn
  DigStepsDone := 0;        // no grab step of any dig command yet
  DigHeldLast := False;     // dig input edge starts released
  DigJob := 0;              // no dig job / plain dig
  DigTunY := 0;
  DigStartX := 0;
  DigStartZ := 0;
  DigStartY := 0;
  DigEndY := 0;
  DigEndX := 0;
  DigEndZ := 0;
  InCover := False;         // not hiding at spawn
  LaserTX := 0;
  LaserTY := 0;
  LaserTZ := 0;
  LaserVisTimer := 0;       // no laser afterglow yet
  CurSpeed := 0;            // measured speed starts at rest
  LastCX := 0;
  LastCZ := 0;
  PrevCX := 0;              // prev-tick snapshot starts at the spawn spot
  PrevPosY := PosY;
  PrevCZ := 0;
  PrevAngle := 0;
  PrevTurretYaw := 0;
  Pitch2 := 0;              // slope alignment starts level
  Roll2 := 0;
  LastTrackX := -1000;      // no track mark dropped yet
  LastTrackZ := -1000;
  if Kind = sukTank then
    Speed := SBX_TANK_SPEED
  else if Kind = sukHeli then
    Speed := SBX_HELI_MAXSPEED * 0.5   // RTS cruise speed of the heli
  else
    Speed := SBX_SOLDIER_SPEED;
  BuildShape;
end;

destructor TSbxUnit.Destroy;
begin
  Path.Free;
  inherited;
end;

function TSbxUnit.LocalAt(LX, LY, LZ: Integer): Integer;
begin
  Result := LX + FW * (LY + FH * LZ);
end;
{ Builds the destructible voxel footprint mask (1 = alive).
  COMPACT CLUSTERS ("Catling Command" tuning):
    - Tank: exactly 10 voxels - a 2(x) x 2(y) x 3(z) box whose BOTTOM layer
      (LY = 0) is a full 2x3 tub (6 voxels) and whose top layer carries a
      2x2 turret centred in LZ = 0..1 (4 voxels). Alive = 10 exactly.
    - Catling (sukSoldier): a FLAT, elongated 2 x 1 x 1 silhouette - FW = 2,
      FH = 1, FD = 1: two voxels lying lengthwise on the ground.
  Small masks also keep the stamp lists short (2 / 10 records per restamp). }

procedure TSbxUnit.BuildShape;
var
  LX, LY, LZ: Integer;
begin
  if Kind = sukTank then
  begin
    // 2(x) x 2(y) x 3(z): bottom tub + centred turret, total 10 voxels
    FW := 2;
    FH := 2;
    FD := 3;
  end
  else if Kind = sukHeli then
  begin
    // HELI: a compact 2(x) x 2(y) x 2(z) cluster of 6 voxels - the
    // flat skid/keel layer (LY = 0, 4 voxels) plus the cabin centre row on
    // top (LY = 1, 2 voxels). It flies well above the terrain, so the exact
    // silhouette only matters for hit tests and the SDF bounding sphere.
    FW := 2;
    FH := 2;
    FD := 2;
  end
  else
  begin
    // CATLING: flat / elongated 2(x) x 1(y) x 1(z) - 2 voxels long at
    // ground level instead of 2 voxels high (low profile, harder to hit)
    FW := 2;
    FH := 1;
    FD := 1;
  end;
  Total := FW * FH * FD;
  SetLength(Mask, Total);
  FillChar(Mask[0], Total, 0);
  for LZ := 0 to FD - 1 do
    for LY := 0 to FH - 1 do
      for LX := 0 to FW - 1 do
      begin
        if Kind = sukTank then
        begin
          // bottom layer (LY = 0): the FULL 2x3 tub -> 6 voxels
          if LY = 0 then
            Mask[LocalAt(LX, LY, LZ)] := 1
          // top layer (LY = 1): the 2x2 turret centred in LZ = 0..1 -> 4
          // voxels (LZ = 2 stays empty as the open engine deck)
          else if (LY = 1) and (LZ >= 0) and (LZ <= 1) then
            Mask[LocalAt(LX, LY, LZ)] := 1;
        end
        else if Kind = sukHeli then
        begin
          // heli: full 2x2 keel + the 2 centre cabin voxels above
          if (LY = 0) or ((LY = 1) and (LX >= 0) and (LX <= 1) and (LZ = 0)) then
            Mask[LocalAt(LX, LY, LZ)] := 1;
        end
        else
        begin
          // catling: every cell of the flat 2x1x1 row is alive (2 voxels)
          Mask[LocalAt(LX, LY, LZ)] := 1;
        end;
      end;
  Alive := 0;
  for LX := 0 to Total - 1 do
    if Mask[LX] <> 0 then
      Inc(Alive);
  Total := Alive;   // Total = voxels at spawn (mask zeros never count)
  // Keep the pristine blueprint: blast holes are mask cells that were 1
  // here, and ONLY those may heal again (T-1000 pickup / wreck merging).
  Blueprint := Copy(Mask);
  { Continuous per-kind health pool: the catling is the fragile scout /
    digger, the heli the mobile gunship and the tank the frontline armor
    that endures sustained duels. }
  if Kind = sukTank then
    MaxHP := 320.0
  else if Kind = sukHeli then
    MaxHP := 180.0
  else
    MaxHP := 100.0;
  HP := MaxHP;
end;

function TSbxUnit.CenterY: Single;
begin
  // Ground units keep PosY in sync with BaseY, a flying heli reports
  // its real sub-voxel altitude - one uniform centre height for all kinds.
  Result := PosY + FH * 0.5;
end;

function TSbxUnit.Side: Integer;
begin
  // 0 = player half, 1 = enemy half (mirror of IsEnemy)
  Result := Ord(IsEnemy);
end;

class function TSbxUnit.KindName(AKind: TSbxUnitKind): string;
begin
  // UI name of the unit kind (the infantry unit is called a
  // Catling everywhere in the UI, info panel and comments)
  if AKind = sukTank then
    Result := 'Tank'
  else if AKind = sukHeli then
    Result := 'Heli'
  else
    Result := 'Catling';
end;
{ =============================================================================
  TSbxWreckField
============================================================================= }

constructor TSbxWreckField.Create;
begin
  inherited Create;
  Loose := TList<TSBxLoosePart>.Create;
  ReformT := 0;
  DebrisNear := 0;
  Total := 0;
  ID := 0;
  CX := 0;
  CZ := 0;
  IsEnemy := False;
  Kind := sukTank;
end;

destructor TSbxWreckField.Destroy;
begin
  Loose.Free;
  inherited;
end;
{ =============================================================================
  TSandboxGame
============================================================================= }

constructor TSandboxGame.Create;
begin
  inherited Create;
  FUnits := TObjectList<TSbxUnit>.Create(True);
  FProjectiles := TList<TSBXProjectile>.Create;
  FBlasts := TList<TSBXBlast>.Create;
  FWalls := TList<TSBXWall>.Create;
  FClears := TList<TSBXStamp>.Create;
  FWrites := TList<TSBXStamp>.Create;
  FWrecks := TObjectList<TSBXWreckField>.Create(True);
  FSteamPuffs := TList<TSbxSteamPuff>.Create;
  FDugCells := TList<TSBXDugCell>.Create;
  { track marks + dust puffs (pure render ring buffers) }
  FTracks := TList<TSbxTrackMark>.Create;
  FDust := TList<TSbxDustPuff>.Create;
  { hybrid SDF tree anchors of the current arena }
  FTrees := TList<TSBXTree>.Create;
  FFlashCount := 0;
  FTankMoveSnd := nil;
  FHeliMoveSnd := nil;
  FCatMoveSnd := nil;
  StopAllMovementSfx;
  FSiloHP[0] := 500.0;
  FSiloHP[1] := 500.0;

  FLastExplodeIdx := -1;
  FLastImpactSfxTime := -10.0;
  FAmbiencePath := '';
  FOutcomeSfxPlayed := False;
  FSfxDir := ExtractFilePath(ParamStr(0)) + 'Game Design Sound Effects - Pavs Music\';
  FAudio := TYutaniAudioEngine.Create;
  FAudio.InitAudio;
  if FileExists(ExtractFilePath(ParamStr(0)) + '8bitsf.SF2') then
    FAudio.LoadSoundfont(ExtractFilePath(ParamStr(0)) + '8bitsf.SF2');
  FAudio.SetMasterVolume(0.0);
  { movement loops + ambience beds replay through the audio engine every
    tick - resolve their paths once here, the per-tick mixes must stay off
    the disk }
  FTankMovePath := ResolveSfxPath('move', 'tank.wav');
  FHeliMovePath := ResolveSfxPath('move', 'heli.wav');
  FCatMove1Path := ResolveSfxPath('move', 'cat 1.wav');
  FCatMove2Path := ResolveSfxPath('move', 'cat 2.wav');
  FRainSfxPath := ResolveSfxPath('ambience', 'rain.wav');
  FFarmSfxPath := ResolveSfxPath('ambience', 'farm.wav');

  FOnlyBuild := False;
  FMaxUnitsPerSide := SBX_UNIT_CAP_DEFAULT;  // symmetric army cap (Settings tab)
  FMortarPayload := 0;      // Blast is the default mortar charge
  FNextSerial := 1;
  FControlledUnitIdx := -1; // start in the normal RTS camera mode
  FControlledSerial := 0;  // no unit is taken over (serial identity)
  FLastCrunchTime := -1.0;  // no effect played yet
  FLastSpawnSfxTime := -1.0;
  FLevel := 1;              // level counter starts at the first arena
  FVictoryTimer := 0;
  FNextLevelPending := False;
  FLostTimer := 0;
  FLastTankGain := 0;
  FLastTankPan := 0;
  FLastHeliGain := 0;
  FLastHeliPan := 0;
  SetWorld(96, 64, 96);
end;

destructor TSandboxGame.Destroy;
begin
  StopAllMovementSfx;
  FTrees.Free;
  FDust.Free;
  FTracks.Free;
  FDugCells.Free;
  FSteamPuffs.Free;
  FreeAndNil(FAudio);
  FWrecks.Free;
  FClears.Free;
  FWrites.Free;
  FWalls.Free;
  FBlasts.Free;
  FProjectiles.Free;
  FUnits.Free;
  inherited;
end;

procedure TSandboxGame.SetWorld(W, H, D: Integer);
var
  S, K: Integer;
begin
  FGridW := W;
  FGridH := H;
  FGridZ := D;
  FWeather := 0;   // a fresh world starts under a clear sky
  SetLength(FHeight, W * D);
  if Length(FHeight) > 0 then
    FillChar(FHeight[0], Length(FHeight), 0);
  FHeightValid := False;
  FSurfaceValid := False;
  SetLength(FSurface, 0);
  FBedValid := False;
  SetLength(FBed, 0);
  { A* scratch buffers follow the world size; stamps of finished searches
    always sit below the running FAStarGen, so no wipe is needed here. }
  SetLength(FAStarG, W * D);
  SetLength(FAStarParent, W * D);
  SetLength(FAStarHeap, W * D + 1);
  SetLength(FAStarHeapF, W * D + 1);
  SetLength(FAStarSeenGen, W * D);
  SetLength(FAStarClosedGen, W * D);
  FAwaitingTerrain := True;
  FGameStarted := False;
  FOutcomeSfxPlayed := False;
  FGameTime := 0;
  FTick := 0;
  StopAllMovementSfx;
  FSiloHP[0] := 500.0;
  FSiloHP[1] := 500.0;

  FOnlyBuildCleanup := False;
  FSelectedCount := 0;
  FLastPathFound := False;
  FLastPathLen := 0;
  FVictoryTimer := 0;       // a rebuilt arena starts without a banner
  FNextLevelPending := False;
  FLostTimer := 0;          // ... and without a defeat countdown
  FLastTankGain := 0;       // movement loop mixes start silent
  FLastTankPan := 0;
  FLastHeliGain := 0;
  FLastHeliPan := 0;
  FUnits.Clear;
  FProjectiles.Clear;
  FBlasts.Clear;
  FWalls.Clear;
  FClears.Clear;
  FWrites.Clear;
  FWrecks.Clear;
  FSteamPuffs.Clear;   // weight principle: no puff survives a world reset
  FDugCells.Clear;    // pending dig holes of the previous world are void
  FDugHead := 0;
  FTracks.Clear;       // no track mark survives a world reset
  FDust.Clear;         // no dust puff survives a world reset
  FTrees.Clear;        // the tree anchors of the old arena are void
  FFlashCount := 0;    // no flash survives a world reset
  FControlledUnitIdx := -1; // the reset removed the controlled unit too
  FControlledSerial := 0;  // ... and the serial identity follows suit
  // Ground line of the arena until the host reports the real value
  // (SetArenaGround); tall worlds keep room for trenches and tunnels below.
  if FGridH >= 96 then
    FBaseH := 56
  else
    FBaseH := Max(8, FGridH div 5);
  // both halves start on the shared ground line (SetSideGround lifts one
  // half again on dam arenas) and on the default formula base sites
  // (SetSideBasePos overrides them for an imported OpenRA map)
  FSideBaseH[0] := FBaseH;
  FSideBaseH[1] := FBaseH;
  for S := 0 to 1 do
  begin
    FSideBaseCustom[S] := False;
    FSideBaseX[S] := 0;
    FSideBaseZ[S] := FGridZ div 2;
    { no levelled spawn pad survives a world reset - only an OpenRA import
      seats one again (host: BuildOpenRAMapCommands / SeatSide) }
    FSpawnPadValid[S] := False;
    FSpawnPadX[S] := 0;
    FSpawnPadZ[S] := 0;
    FSpawnPadY[S] := 0;
    for K := 0 to 2 do
      FModuleOK[S][K] := False;
  end;
  FillChar(FHeli, SizeOf(FHeli), 0);
  FHeli.MaxHP := SBX_HELI_MAXHP;
  FHeli.HP := SBX_HELI_MAXHP;
  FHeli.RocketSide := 1;
  FHeli.Respawn := 0;
  FHeli.Throttle := 0.5;
  { AI timers - first actions staggered so the start stays calm }
  FAISpawnT := 12.0;
  FAIAttackT := 18.0;
  FAIFireT := 9.0;
  FAITankNext := True;
end;

procedure TSandboxGame.SetHeightmap(const Data: TBytes; Valid: Boolean);
begin
  FHeightValid := Valid and (Length(Data) = FGridW * FGridZ);
  if FHeightValid then
    System.Move(Data[0], FHeight[0], Length(FHeight));
end;
{ The host feeds the surface material id of every column's topmost solid
    voxel (the GPU writes it in SRC_HEIGHTMAP). The buried-tank check and
    the catling dig step classify bulk matter (sand / salt / gunpowder /
    wood) through it - the pure game layer has no direct grid read
    access. }

procedure TSandboxGame.SetSurfaceMap(const Data: TBytes; Valid: Boolean);
begin
  FSurfaceValid := Valid and (Length(Data) = FGridW * FGridZ);
  if FSurfaceValid then
  begin
    if Length(FSurface) <> FGridW * FGridZ then
      SetLength(FSurface, FGridW * FGridZ);
    System.Move(Data[0], FSurface[0], Length(FSurface));
  end;
end;
{ Water bed map of every column: Y of the supporting solid cell below the
  water top (the GPU heightmap writes it in SRC_HEIGHTMAP). Feeds the A*
  water-depth rules of the ground units. Same layout as FHeight. }

procedure TSandboxGame.SetBedMap(const Data: TBytes; Valid: Boolean);
begin
  FBedValid := Valid and (Length(Data) = FGridW * FGridZ);
  if FBedValid then
  begin
    if Length(FBed) <> FGridW * FGridZ then
      SetLength(FBed, FGridW * FGridZ);
    System.Move(Data[0], FBed[0], Length(FBed));
  end;
end;
{ =============================================================================
  CASTLE CORE MODULES (mortar tower / tank ramp / heli pad per field half)
  The host builds the module SHAPES into the arena around the core positions
  computed here (ModuleCore is the single source of truth - both sides must
  agree on the exact core cell). A module stays functional while something
  solid still stands at or above its core voxel, which the GPU heightmap
  reports: blast the core block away and the function drops out for that
  side until the structure is rebuilt with the Wall brush.
============================================================================= }

procedure TSandboxGame.SetArenaGround(ABaseH: Integer);
begin
  // The host knows the real ground line of the arena preset it is about to
  // build; 0 makes the game fall back onto the default formula.
  if ABaseH > 0 then
    FBaseH := Min(ABaseH, FGridH - 12)
  else if FGridH >= 96 then
    FBaseH := 56
  else
    FBaseH := Max(8, FGridH div 5);
  // both halves start on the shared arena ground line
  FSideBaseH[0] := FBaseH;
  FSideBaseH[1] := FBaseH;
end;
{ Ground line of ONE half of the field. The dam arena raises the
  reservoir-side half onto its dry shoreline terrace (DamWaterY + 2), so
  that side's modules, silo and spawn gates follow the terrace top while
  the other half keeps the global arena line. }

procedure TSandboxGame.SetSideGround(ASide: Integer; ABaseH: Integer);
begin
  if (ASide < 0) or (ASide > 1) then
    Exit;
  if ABaseH > 0 then
    FSideBaseH[ASide] := Min(ABaseH, FGridH - 6);
end;

function TSandboxGame.SideBaseH(ASide: Integer): Integer;
begin
  if (ASide < 0) or (ASide > 1) then
    Result := FBaseH
  else
    Result := FSideBaseH[ASide];
end;
{ Custom base / silo site of a half (OpenRA import). AX <= 0 resets the
  half onto the default formula site; the silo anchor, module rows, start
  army, reinforcements and the enemy-base zone all read the override. }

procedure TSandboxGame.SetSideBasePos(ASide, AX, AZ: Integer);
begin
  if (ASide < 0) or (ASide > 1) then
    Exit;
  if AX <= 0 then
  begin
    FSideBaseCustom[ASide] := False;
    FSideBaseX[ASide] := 0;
    FSideBaseZ[ASide] := FGridZ div 2;
  end
  else
  begin
    FSideBaseCustom[ASide] := True;
    FSideBaseX[ASide] := EnsureRange(AX, 3, FGridW - 4);
    FSideBaseZ[ASide] := EnsureRange(AZ, 3, FGridZ - 4);
  end;
end;

function TSandboxGame.SideBaseZ(ASide: Integer): Integer;
begin
  if (ASide < 0) or (ASide > 1) or (not FSideBaseCustom[ASide]) then
    Result := FGridZ div 2
  else
    Result := FSideBaseZ[ASide];
end;
{ Registers the levelled spawn pad of one half (OpenRA import). The host
  calls this while building the imported world - after flattening the
  circular pad around the chosen spawn anchor (soil fills below the pad
  level, cliff carves above it), so every spawn of that side can clamp
  inside the pad and rest exactly on its surface. AY is the STANDING LEVEL
  PadY (the first air voxel above the pad surface). }

procedure TSandboxGame.SetSpawnPad(ASide, AX, AZ, AY: Integer);
begin
  if (ASide < 0) or (ASide > 1) then
    Exit;
  FSpawnPadValid[ASide] := True;
  FSpawnPadX[ASide] := EnsureRange(AX, 4, FGridW - 5);
  FSpawnPadZ[ASide] := EnsureRange(AZ, 4, FGridZ - 5);
  FSpawnPadY[ASide] := EnsureRange(AY, 2, FGridH - 3);
end;

function TSandboxGame.ModulePos(Side: Integer; Kind: TSbxModuleKind; out CX, CZ: Integer): Boolean;
begin
  // Side 0 = player half, Side 1 = enemy half. The three modules spread
  // along Z so they never collide with the base platforms (Z = D/2) or the
  // bridge lanes (Z = D/4 and 3D/4). An imported OpenRA map keeps the same
  // mortar / ramp / base / pad ordering but centers the rows around the
  // custom mpspawn site instead of the map middle.
  Result := (FGridW >= 24) and (FGridZ >= 24);
  if not Result then
    Exit;
  if Side = 0 then
    CX := PlayerBaseX
  else
    CX := EnemyBaseX;
  if FSideBaseCustom[Side] then
  begin
    case Kind of
      smkMortar:
        CZ := EnsureRange(SideBaseZ(Side) - 32, 2, FGridZ - 3);
      smkRamp:
        CZ := EnsureRange(SideBaseZ(Side) - 16, 2, FGridZ - 3);
    else
      CZ := EnsureRange(SideBaseZ(Side) + 32, 2, FGridZ - 3);
    end;
  end
  else
  begin
    case Kind of
      smkMortar:
        CZ := FGridZ div 6;
      smkRamp:
        CZ := FGridZ div 3;
    else
      CZ := (5 * FGridZ) div 6;
    end;
  end;
end;

function TSandboxGame.ModuleCore(Side: Integer; Kind: TSbxModuleKind; out CX, CY, CZ: Integer): Boolean;
begin
  // Core voxel of the module: the block whose survival gates the function.
  Result := ModulePos(Side, Kind, CX, CZ);
  if not Result then
    Exit;
  // module cores sit on their own half's ground line (the dam arena raises
  // the reservoir-side half onto the shoreline terrace)
  case Kind of
    smkMortar:
      { The mortar function lives in the ROCKET SILO (see SiloPos /
    SiloIntact, a single mtWall anchor voxel). The core level reports the
    anchor cell height (side ground + 1); ModuleIntact(smkMortar) itself IS
    SiloIntact. }
      CY := SideBaseH(Side) + SBX_SILO_ANCHOR_DY;
    smkRamp:
      begin
      // centre of the highest ramp step, rising towards the battlefield
        if Side = 0 then
          CX := CX + 4
        else
          CX := CX - 4;
        CY := SideBaseH(Side) + 3;
      end;
  else
    CY := SideBaseH(Side) + 3;     // top of the pad beacon pillar
  end;
end;
{ Centre column of the ROCKET SILO of a side. The silo is a SINGLE
    destructible anchor voxel standing directly on the flat arena floor
    (ModulePos of smkMortar = base X, Z = D/6 - the single agreed position
    both sides and the host share); CY is the ground line BaseH, the anchor
    cell sits at CY + 1. Every mortar launches fixed at (CX, CY + 5.0, CZ) -
    see FireMortar / UpdateAI. The HOST stamps the mtWall anchor voxel at
    this position in BuildPresetCommands, the visible ring / hatch look is a
    pure render SDF (evalSiloSDF in uSkiaCatlingCommando3DShaders.pas). }

function TSandboxGame.SiloPos(Side: Integer; out CX, CY, CZ: Integer): Boolean;
begin
  Result := ModulePos(Side, smkMortar, CX, CZ) and (SideBaseH(Side) >= 1);
  if not Result then
    Exit;
  CY := SideBaseH(Side);
end;
{ Operational state of the rocket silo. The WHOLE silo is one anchor
    voxel (mtWall at SiloX, BaseH + 1, SiloZ) - intact means exactly this
    cell is still wall: the column still reaches BaseH + 1 AND its surface
    material is wall (the heightmap reports the topmost solid voxel of the
    column, so blasting / shovelling the anchor away drops the column back
    to the sand floor). A destroyed silo locks the mortar of that side
    ("SILO LOST") until a Reset / new arena rebuilds the anchor. }

function TSandboxGame.SiloIntact(Side: Integer): Boolean;
var
  CX, CY, CZ: Integer;
begin
  if (Side < 0) or (Side > 1) or (FSiloHP[Side] <= 0.0) then
    Exit(False);
  if not SiloPos(Side, CX, CY, CZ) then
    Exit(False);
  if not FHeightValid then
    Exit(True);
  Result := HeightAt(CX, CZ) >= CY + SBX_SILO_ANCHOR_DY;
  if Result and FSurfaceValid then
    Result := (FSurface[CX + FGridW * CZ] = SBX_MAT_WALL);
end;


function TSandboxGame.ModuleIntact(Side: Integer; Kind: TSbxModuleKind): Boolean;
var
  CX, CY, CZ: Integer;
begin
  { The mortar module gate IS the rocket silo. Ramp and pad keep their
    core-voxel rule: something solid still stands at or above the core
    voxel (armor is excluded by the heightmap itself, units never fake a
    core). }
  if Kind = smkMortar then
    Result := SiloIntact(Side)
  else
  begin
    Result := ModuleCore(Side, Kind, CX, CY, CZ) and (HeightAt(CX, CZ) >= CY);
    if Result and FSurfaceValid then
      Result := (FSurface[CX + FGridW * CZ] = SBX_MAT_WALL);
  end;
end;

procedure TSandboxGame.UpdateModules;
var
  S, K: Integer;
begin
  for S := 0 to 1 do
    for K := 0 to 2 do
      FModuleOK[S][K] := ModuleIntact(S, TSbxModuleKind(K));
end;

function TSandboxGame.InEnemyBase(X, Z: Integer): Boolean;
begin
  // Generous box around the enemy base platform - clicks in here count as
  // "attack the base" instead of a plain ground move. The Z band follows
  // the enemy base site (custom on imported OpenRA maps).
  Result := (X >= EnemyBaseX - FGridW div 10) and (X < FGridW) and (Z >= SideBaseZ(1) - (FGridZ div 5)) and (Z <= SideBaseZ(1) + (FGridZ div 5));
end;
{ "Only Build": a calm physics sandbox - the enemy army disappears without a
  wreck, every enemy projectile is stopped and the AI stays silent until the
  mode is switched off again. The player keeps all building tools.
  The actual removal runs inside the next Update: this method is called by
  the host right before Update, which clears the stamp lists first - a
  cleanup queued here directly would be thrown away unseen. }

procedure TSandboxGame.SetOnlyBuild(Value: Boolean);
begin
  if FOnlyBuild = Value then
    Exit;
  FOnlyBuild := Value;
  if Value then
    FOnlyBuildCleanup := True; // executed at the top of the next Update
  if not Value then
  begin
    { Leaving Only Build: drop every outcome state of the build session so
      the resumed match can win or lose again. }
    FVictoryTimer := 0;
    FLostTimer := 0;
    FNextLevelPending := False;
    FOutcomeSfxPlayed := False;
    { A running game whose enemy army was wiped (or never existed) gets a
      fresh enemy garrison at the enemy base. }
    if FGameStarted and (CountTeam(True) = 0) then
    begin
      SpawnStartUnit(sukTank, True, 0, -4);
      SpawnStartUnit(sukTank, True, 0, 4);
      SpawnStartUnit(sukSoldier, True, -3, 0);
      SpawnStartUnit(sukSoldier, True, -3, -4);
      SpawnStartUnit(sukSoldier, True, -3, 4);
      SpawnUnit(sukHeli, True, EnemyBaseX, SideBaseZ(1) - 3);
      FUnits[FUnits.Count - 1].PosY := EnsureRange(SideBaseH(1) + SBX_HELI_HOVER, 4, FGridH - 6);
    end;
  end;
end;
{ Stores the symmetric per-side unit cap (clamped to SBX_UNIT_CAP_MIN..
  SBX_UNIT_CAP_MAX): the enemy reinforcement gates of UpdateAI and the
  host's player spawn buttons share this single live limit. Alive units are
  never removed when the value drops - only new spawns wait until their
  side falls below the cap again. }

procedure TSandboxGame.SetMaxUnitsPerSide(Value: Integer);
begin
  FMaxUnitsPerSide := EnsureRange(Value, SBX_UNIT_CAP_MIN, SBX_UNIT_CAP_MAX);
end;

procedure TSandboxGame.SpawnDustPuff(X, Y, Z, Radius, MaxAge: Single);
begin
  DropDustPuff(X, Y, Z, Radius, MaxAge);
end;

procedure TSandboxGame.TriggerBlast(VX, VY, VZ, Radius, Force: Integer);
begin
  EmitBlast(VX, VY, VZ, Radius, Force);
end;

procedure TSandboxGame.ClearDugCells;
begin
  FDugCells.Clear;
  FDugHead := 0;
end;

procedure TSandboxGame.AddDugCell(X, Y, Z: Integer);
var
  D: TSBXDugCell;
begin
  D.X := X;
  D.Y := Y;
  D.Z := Z;
  FDugCells.Add(D);
end;
{ Stores the resolved weather (0 clear, 1 rain, 2 snow) for the precipitation
  seeding of Update. }

procedure TSandboxGame.SetWeather(AWeather: Integer);
begin
  FWeather := EnsureRange(AWeather, 0, 2);
end;

{ SPARSE PRECIPITATION. Rain (FWeather = 1) seeds 1 to 2 random open-sky
  cells per tick with water, snow (FWeather = 2) with SBX_MAT_SNOW, both near
  the ceiling row FGridH - 2. The cells only land where the column below is
  open sky (HeightAt < the seeded Y - 1), so the drops fall freely and gather
  as puddles in craters, dig bowls and open tunnels while dry ridges shed
  them sideways - the map never floods at this drip rate. }

procedure TSandboxGame.SeedPrecipitation;
var
  Drops, K, X, Z, Y: Integer;
  S: TSBXStamp;
begin
  if (FWeather <> 1) and (FWeather <> 2) then
    Exit;
  if (FGridW < 8) or (FGridH < 8) or (FGridZ < 8) then
    Exit;   // tiny test worlds collect nothing
  Drops := 1 + Trunc(SBXRnd * 2.0);   // 1..2 cells per tick
  for K := 0 to Drops - 1 do
  begin
    X := 1 + Trunc(SBXRnd * (FGridW - 2));
    Z := 1 + Trunc(SBXRnd * (FGridZ - 2));
    Y := FGridH - 2 - Trunc(SBXRnd * 3.0);   // ceiling band of 3 rows
    { Open sky only: the column below the seeded cell holds no terrain this
      high up, so the drop falls freely instead of sealing a vault. }
    if HeightAt(X, Z) >= Y - 1 then
      Continue;
    S.X := X;
    S.Y := Y;
    S.Z := Z;
    if FWeather = 1 then
      S.Mat := SBX_MAT_WATER
    else
      S.Mat := SBX_MAT_SNOW;
    S.Vel := 0;
    S.Payload := False;
    S.ClusterID := 0;
    S.DebrisClear := False;
    FWrites.Add(S);
  end;
end;
{ Removes the whole enemy army without wreck debris, stops every enemy
  projectile and disbands the enemy wreck fields (called by Update when
  "Only Build" was just switched on). }

procedure TSandboxGame.RemoveEnemyArmy;
var
  I: Integer;
  U: TSbxUnit;
begin
  // direct control always targets an OWN unit, but removing the
  // enemy entries shifts the list indices - release to the RTS camera so
  // the index can never dangle (the own unit stays selected, take over
  // again with F at any time). The serial identity goes with it.
  FControlledUnitIdx := -1;
  FControlledSerial := 0;
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if (not U.Dying) and U.IsEnemy then
    begin
      RemoveUnitClean(U);
      U.Dying := True;
      U.Selected := False;
    end;
  end;
  for I := FProjectiles.Count - 1 downto 0 do
    if FProjectiles[I].Enemy then
      FProjectiles.Delete(I);
  // enemy wreck fields have nobody left to reform them
  for I := FWrecks.Count - 1 downto 0 do
    if FWrecks[I].IsEnemy then
      FWrecks.Delete(I);
end;
{ Height of the topmost SOLID voxel per column. The GPU heightmap pass
  excludes every gas (fire / steam) and both unit armor ids, so this value
  is always real terrain: STEAM NEVER COUNTS AS GROUND HERE, and no unit
  voxel ever fakes a ground height (see SRC_HEIGHTMAP). }

function TSandboxGame.HeightAt(X, Z: Integer): Integer;
begin
  if (X < 0) or (X >= FGridW) or (Z < 0) or (Z >= FGridZ) or (not FHeightValid) then
    Exit(0);
  Result := FHeight[X + FGridW * Z];
end;
{ Depth of the water standing on a column. The heightmap reports the water
  surface as the topmost solid voxel of a flooded column, so the depth is
  the distance down to the supporting solid cell in FBed. Columns without
  a water top (or before the bed map arrives) report 0 - dry ground. }

function TSandboxGame.WaterDepth(X, Z: Integer): Integer;
var
  Top, Bed: Integer;
begin
  Result := 0;
  if (X < 0) or (X >= FGridW) or (Z < 0) or (Z >= FGridZ) then
    Exit;
  if (not FHeightValid) or (not FBedValid) or (not FSurfaceValid) then
    Exit;
  if FSurface[X + FGridW * Z] <> SBX_MAT_WATER then
    Exit;
  Top := FHeight[X + FGridW * Z];
  Bed := FBed[X + FGridW * Z];
  if Bed < Top then
    Result := Top - Bed;
end;
{ Underground floor tracking of a column around a reference height. The
  heightmap only reports the TOPMOST solid voxel of a column, so the scan
  works from the scan start downward: while the column top lies within
  step reach of the reference level it is the highest solid voxel below
  the start and the standing level sits on top of it; a column towering
  above the reference (cliff face or the roof over a dug lane) reports
  the reference level itself, so a unit inside a tunnel keeps its tracked
  floor instead of snapping onto the roof above. }

function TSandboxGame.FloorAt(X, Z: Integer; RefY: Single): Integer;
var
  H, ScanTop, RefI: Integer;
begin
  RefI := Max(2, Floor(RefY));
  if (X < 0) or (X >= FGridW) or (Z < 0) or (Z >= FGridZ) or (not FHeightValid) then
    Exit(RefI);
  H := HeightAt(X, Z);
  ScanTop := Min(FGridH - 2, RefI + 1);
  { open sky or lowered ground below the reference level: follow it down }
  if H < ScanTop then
    Exit(Max(1, H + 1));
  { only step up when the surrounding 3x3 columns are open sky too; a low
    tunnel portal lip has a taller roof right beside it and must not pull
    the unit upward onto the ceiling }
  if (H + 1 <= RefI + SBX_MAX_STEP) and (HeightAt(X - 1, Z) <= RefI + SBX_MAX_STEP) and (HeightAt(X + 1, Z) <= RefI + SBX_MAX_STEP) and (HeightAt(X, Z - 1) <= RefI + SBX_MAX_STEP) and (HeightAt(X, Z + 1) <= RefI + SBX_MAX_STEP) then
    Exit(H + 1);
  Result := RefI;
end;



{ Smooth alive mirror of the continuous health pool: the voxel count is
  the ceiling of the pool fraction while any health is left, so damage
  wear, HUD counts and the debris scatter all move with every hit. }

procedure TSandboxGame.SyncAliveFromHP(U: TSbxUnit);
begin
  if (U = nil) or (U.MaxHP <= 0.0) or (U.HP <= 0.0) then
    Exit;
  U.Alive := EnsureRange(Ceil(U.Total * (U.HP / U.MaxHP)), 0, U.Total);
end;
{ Walkable = inside the field with a solid ground column. Steam and fire are
  invisible here by construction (the heightmap never reports gases), so
  FindPath and UpdateUnits can never route a unit over a steam puff. }

function TSandboxGame.Walkable(X, Z: Integer): Boolean;
begin
  Result := (X >= 1) and (X < FGridW - 1) and (Z >= 1) and (Z < FGridZ - 1) and FHeightValid and (FHeight[X + FGridW * Z] >= 2);
end;

function TSandboxGame.PlayerBaseX: Integer;
begin
  // an imported OpenRA map seats the player base at its mpspawn site
  if FSideBaseCustom[0] then
    Result := FSideBaseX[0]
  else
    Result := Max(6, FGridW div 12);
end;

function TSandboxGame.EnemyBaseX: Integer;
begin
  if FSideBaseCustom[1] then
    Result := FSideBaseX[1]
  else
    Result := FGridW - 1 - Max(6, FGridW div 12);
end;

function TSandboxGame.GetPlayerUnitCount: Integer;
begin
  Result := CountTeam(False);
end;

function TSandboxGame.GetEnemyUnitCount: Integer;
begin
  Result := CountTeam(True);
end;

function TSandboxGame.CountTeam(Enemy: Boolean): Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to FUnits.Count - 1 do
    if (not FUnits[I].Dying) and (FUnits[I].IsEnemy = Enemy) then
      Inc(Result);
end;

function TSandboxGame.GetUnit(Index: Integer): TSbxUnit;
begin
  Result := FUnits[Index];
end;

function TSandboxGame.GetUnitCount: Integer;
begin
  Result := FUnits.Count;
end;

function TSandboxGame.GetProj(Index: Integer): TSbxProjectile;
begin
  Result := FProjectiles[Index];
end;

function TSandboxGame.GetProjCount: Integer;
begin
  Result := FProjectiles.Count;
end;

function TSandboxGame.GetBlast(Index: Integer): TSBXBlast;
begin
  Result := FBlasts[Index];
end;

function TSandboxGame.GetBlastCount: Integer;
begin
  Result := FBlasts.Count;
end;

function TSandboxGame.GetWall(Index: Integer): TSBXWall;
begin
  Result := FWalls[Index];
end;

function TSandboxGame.GetWallCount: Integer;
begin
  Result := FWalls.Count;
end;
{ Dug-out catling cells - read once by the host per tick. }

function TSandboxGame.GetDugCell(Index: Integer): TSBXDugCell;
begin
  Result := FDugCells[FDugHead + Index];
end;

function TSandboxGame.GetDugCellCount: Integer;
begin
  Result := FDugCells.Count - FDugHead;
end;
{ Drains ONE dug cell (oldest first): the consumption head advances and the
  list clears itself once the head reaches its end, so draining never
  shifts the remaining entries. The host turns every drained cell into an
  exact air paint command. }

function TSandboxGame.PopDugCell: TSBXDugCell;
begin
  Result := FDugCells[FDugHead];
  Inc(FDugHead);
  if FDugHead >= FDugCells.Count then
  begin
    FDugCells.Clear;
    FDugHead := 0;
  end;
end;

function TSandboxGame.GetStampClear(Index: Integer): TSBXStamp;
begin
  Result := FClears[Index];
end;

function TSandboxGame.GetStampClearCount: Integer;
begin
  Result := FClears.Count;
end;

function TSandboxGame.GetStampWrite(Index: Integer): TSBXStamp;
begin
  Result := FWrites[Index];
end;

function TSandboxGame.GetStampWriteCount: Integer;
begin
  Result := FWrites.Count;
end;
{ ---- track marks + dust puffs (pure render ring buffers) ------------- }

function TSandboxGame.GetTrack(Index: Integer): TSbxTrackMark;
begin
  Result := FTracks[Index];
end;

function TSandboxGame.GetTrackCount: Integer;
begin
  Result := FTracks.Count;
end;

function TSandboxGame.GetDust(Index: Integer): TSbxDustPuff;
begin
  Result := FDust[Index];
end;

function TSandboxGame.GetDustCount: Integer;
begin
  Result := FDust.Count;
end;
{ Public terrain height query (HeightAt wrapper) - the host resolves the
    picked start / end points of the dig tool with it. }

function TSandboxGame.TerrainY(X, Z: Integer): Integer;
begin
  Result := HeightAt(X, Z);
end;
{ Local unit footprint cell -> absolute grid cell (Rot = 90-degree steps). }

procedure SBXLocalToWorld(Rot, OX, OY, OZ, LX, LY, LZ, FW, FD: Integer; out WX, WY, WZ: Integer);
begin
  case Rot and 3 of
    1:
      begin
        WX := OX + LZ;
        WY := OY + LY;
        WZ := OZ + FW - 1 - LX;
      end;
    2:
      begin
        WX := OX + FW - 1 - LX;
        WY := OY + LY;
        WZ := OZ + FD - 1 - LZ;
      end;
    3:
      begin
        WX := OX + FD - 1 - LZ;
        WY := OY + LY;
        WZ := OZ + LX;
      end;
  else
    WX := OX + LX;
    WY := OY + LY;
    WZ := OZ + LZ;
  end;
end;

function SBXQuantRot(Angle: Single): Integer;
begin
  Result := ((Round(Angle / (PI * 0.5)) mod 4) + 4) mod 4;
end;
{ Smooth angle interpolation on the shortest arc. DeltaAngle moves Cur
    towardsDst by at most Step radians per tick - units turn with a real,
    continuous rotation rate instead of snapping between the 4 quantized
    stamp directions, and the result stays normalized to [0, 2Pi). }

function SBXDeltaAngle(Cur, Dst, Step: Single): Single;
var
  D: Single;
begin
  D := Dst - Cur;
  while D > PI do
    D := D - 2 * PI;
  while D < -PI do
    D := D + 2 * PI;
  if D > Step then
    D := Step;
  if D < -Step then
    D := -Step;
  Result := Cur + D;
  while Result < 0 do
    Result := Result + 2 * PI;
  while Result >= 2 * PI do
    Result := Result - 2 * PI;
end;
{ =============================================================================
  A* PATHFINDING (8-neighbour grid search over the XZ ground plane)
  RAM / freeze safety:
    - G / Parent / the closed stamps and the open heap live in game-owned
      buffers that SetWorld sizes once per world (FGridW * FGridZ cells,
      the heaps N + 1) and every search reuses: the per-search generation
      stamp FAStarGen makes a cell's G / Parent entries valid (any other
      stamp reads as G = MaxInt / Parent = -1) and marks a cell as closed,
      so nothing is ever grown with SetLength or wiped inside the A* loop.
    - Every cell is expanded at most once (closed stamp on pop).
    - The search stops hard at MAX_ASTAR_EXPANSIONS (1024) nodes; when the
      limit is hit or the target is unreachable, the visited node with the
      smallest remaining distance to the target is returned instead, so the
      unit still walks usefully towards the goal instead of freezing.
    - Path reconstruction walks Parent[] with a strict step cap and cycle
      guards (Parent[Cur] = Cur or an already emitted node aborts), so a
      corrupted parent chain can never inflate the result array.
  Movement model:
    - 8 neighbours: 4 cardinals cost 1.0, 4 diagonals cost 1.414; diagonals
      are only entered when BOTH adjacent cardinals are walkable with an
      acceptable height delta (corner cutting against steep crater walls is
      forbidden).
    - Extra cost for height differences makes tanks prefer gentle sand ramps
      over steep crater edges; deep water columns (height below the ground
      line minus 4) carry an extra penalty as well.
    - Water depth rules per unit kind, measured between the water surface
      and the supporting solid cell of the neighbour column: tanks pay
      +8.0 step costs on shallow water (depth 1) and never enter depth >= 2;
      catlings swim every depth and pay +4.0 on shallow and +8.0 on deeper
      water, so dry routes win first. Helicopters never run A* (they fly
      straight to the order point) and stay unaffected by water depth.
============================================================================= }

function TSandboxGame.FindPath(SX, SZ, TX, TZ: Integer; AKind: TSbxUnitKind): TList<TPoint>;
var
  N, StartIdx, TargetIdx, Cur, IdxN, NX, NZ, CX2, CZ2, I, K: Integer;
  { reference aliases of the game-owned scratch buffers - assigning a
    dynamic array field copies the reference, the search never allocates }
  G, Parent, Heap, HeapF: TArray<Integer>;
  HeapCount, Expansions, NewG, H, BestH, BestIdx: Integer;
  Found, Adj, Diag: Boolean;
  DXs, DZs: array[0..7] of Integer;
  StepCost: array[0..7] of Single;
  DH, WCur, WNext: Integer;
  WDepth: Integer;    // water depth of the neighbour column
  WaterCost: Integer; // soft step surcharge of the water depth (0 = dry)

  { Pushes (Node, F) onto the binary heap. The heap arrays are pre-allocated
    for N + 1 slots, so no SetLength can ever run inside the search loop. }

  procedure HeapPush(Node, F: Integer);
  var
    J, P, TN, TF: Integer;
  begin
    if HeapCount >= Length(Heap) then
      Exit; // cannot happen: heap is sized for N pushes + 1 start entry
    J := HeapCount;
    Inc(HeapCount);
    Heap[J] := Node;
    HeapF[J] := F;
    while J > 0 do
    begin
      P := (J - 1) div 2;
      if HeapF[P] <= HeapF[J] then
        Break;
      TN := Heap[P];
      Heap[P] := Heap[J];
      Heap[J] := TN;
      TF := HeapF[P];
      HeapF[P] := HeapF[J];
      HeapF[J] := TF;
      J := P;
    end;
  end;
  { Pops the node with the smallest F value. }

  function HeapPop: Integer;
  var
    J, C, TN, TF: Integer;
  begin
    Result := Heap[0];
    Dec(HeapCount);
    if HeapCount > 0 then
    begin
      Heap[0] := Heap[HeapCount];
      HeapF[0] := HeapF[HeapCount];
      J := 0;
      while (2 * J + 1) < HeapCount do
      begin
        C := 2 * J + 1;
        if (C + 1 < HeapCount) and (HeapF[C + 1] < HeapF[C]) then
          Inc(C);
        if HeapF[J] <= HeapF[C] then
          Break;
        TN := Heap[J];
        Heap[J] := Heap[C];
        Heap[C] := TN;
        TF := HeapF[J];
        HeapF[J] := HeapF[C];
        HeapF[C] := TF;
        J := C;
      end;
    end;
  end;

begin
  Result := TList<TPoint>.Create;

  { Generation stamp of this call: FAStarSeenGen / FAStarClosedGen entries
    carrying it belong to this search (any other stamp reads as unvisited).
    The 2^32 wraparound lands on 0 - the state of a fresh array - so both
    stamp arrays clear and the counter restarts at 1. }
  Inc(FAStarGen);
  if FAStarGen = 0 then
  begin
    FillChar(FAStarSeenGen[0], Length(FAStarSeenGen) * SizeOf(Cardinal), 0);
    FillChar(FAStarClosedGen[0], Length(FAStarClosedGen) * SizeOf(Cardinal), 0);
    FAStarGen := 1;
  end;

  // If the target itself is not walkable, spiral out to the nearest walkable
  // column (max radius 6) - keeps "order into the trench/wall" usable.
  if not Walkable(TX, TZ) then
  begin
    Adj := False;
    for I := 1 to 6 do
    begin
      if Walkable(TX + I, TZ) then
      begin
        TX := TX + I;
        Adj := True;
        Break;
      end;
      if Walkable(TX - I, TZ) then
      begin
        TX := TX - I;
        Adj := True;
        Break;
      end;
      if Walkable(TX, TZ + I) then
      begin
        TZ := TZ + I;
        Adj := True;
        Break;
      end;
      if Walkable(TX, TZ - I) then
      begin
        TZ := TZ - I;
        Adj := True;
        Break;
      end;
    end;
    if not Adj then
      Exit;
  end;
  // Same courtesy for the START: a unit standing on a crater rim or an edge
  // column would otherwise abort the whole search immediately.
  if not Walkable(SX, SZ) then
  begin
    Adj := False;
    for I := 1 to 6 do
    begin
      if Walkable(SX + I, SZ) then
      begin
        SX := SX + I;
        Adj := True;
        Break;
      end;
      if Walkable(SX - I, SZ) then
      begin
        SX := SX - I;
        Adj := True;
        Break;
      end;
      if Walkable(SX, SZ + I) then
      begin
        SZ := SZ + I;
        Adj := True;
        Break;
      end;
      if Walkable(SX, SZ - I) then
      begin
        SZ := SZ - I;
        Adj := True;
        Break;
      end;
    end;
    if not Adj then
      Exit;
  end;
  if (SX = TX) and (SZ = TZ) then
    Exit;

  N := FGridW * FGridZ;
  // ---- shared scratch buffers: SetWorld owns the arrays, the generation
  // stamp of this call makes every cell read as G = MaxInt / Parent = -1 /
  // open without a single wipe loop -----------------------------------------
  G := FAStarG;
  Parent := FAStarParent;
  Heap := FAStarHeap;
  HeapF := FAStarHeapF;
  HeapCount := 0;
  Expansions := 0;
  Found := False;
  BestIdx := -1;
  BestH := MaxInt;

  StartIdx := SX + FGridW * SZ;
  TargetIdx := TX + FGridW * TZ;
  G[StartIdx] := 0;
  Parent[StartIdx] := StartIdx; // root parent points at itself (cycle guard)
  FAStarSeenGen[StartIdx] := FAStarGen;
  HeapPush(StartIdx, Abs(SX - TX) + Abs(SZ - TZ));

  // ---- 8-neighbour offsets: cardinals first, then the 4 diagonals ---------
  DXs[0] := 1;
  DZs[0] := 0;
  StepCost[0] := 1.0;
  DXs[1] := -1;
  DZs[1] := 0;
  StepCost[1] := 1.0;
  DXs[2] := 0;
  DZs[2] := 1;
  StepCost[2] := 1.0;
  DXs[3] := 0;
  DZs[3] := -1;
  StepCost[3] := 1.0;
  DXs[4] := 1;
  DZs[4] := 1;
  StepCost[4] := ASTAR_DIAG_COST;
  DXs[5] := 1;
  DZs[5] := -1;
  StepCost[5] := ASTAR_DIAG_COST;
  DXs[6] := -1;
  DZs[6] := 1;
  StepCost[6] := ASTAR_DIAG_COST;
  DXs[7] := -1;
  DZs[7] := -1;
  StepCost[7] := ASTAR_DIAG_COST;

  while HeapCount > 0 do
  begin
    Cur := HeapPop;
    if FAStarClosedGen[Cur] = FAStarGen then
      Continue; // stale duplicate - every cell expands at most once
    FAStarClosedGen[Cur] := FAStarGen;
    Inc(Expansions);
    // Hard iteration cap: 1024 expansions keep worst-case search time tiny
    // even on 2048x2048 worlds (RAM and frame budget stay untouched).
    if Expansions > MAX_ASTAR_EXPANSIONS then
      Break;
    if Cur = TargetIdx then
    begin
      Found := True;
      BestIdx := Cur;
      Break;
    end;
    CX2 := Cur mod FGridW;
    CZ2 := Cur div FGridW;
    WCur := HeightAt(CX2, CZ2);
    for I := 0 to 7 do
    begin
      NX := CX2 + DXs[I];
      NZ := CZ2 + DZs[I];
      if not Walkable(NX, NZ) then
        Continue;
      Diag := I >= 4;
      if Diag then
      begin
        // corner guard: BOTH shared cardinal columns must be passable with
        // an acceptable step, otherwise the diagonal cuts into a steep wall
        if (not Walkable(CX2 + DXs[I], CZ2)) or (not Walkable(CX2, CZ2 + DZs[I])) then
          Continue;
      end;
      WNext := HeightAt(NX, NZ);
      DH := Abs(WNext - WCur);
      if DH > SBX_MAX_STEP then
        Continue;
      // water depth of the neighbour column decides per unit kind
      WDepth := WaterDepth(NX, NZ);
      WaterCost := 0;
      if WDepth >= 1 then
      begin
        if AKind = sukTank then
        begin
          if WDepth >= 2 then
            Continue;   // deep water: tanks never enter
          WaterCost := 8000;   // shallow water: tanks pay +8.0
        end
        else
        begin
          if WDepth = 1 then
            WaterCost := 4000   // shallow water: swimming catlings pay +4.0
          else
            WaterCost := 8000;  // deeper water: catlings swim at +8.0
        end;
      end;
      IdxN := NX + FGridW * NZ;
      if FAStarClosedGen[IdxN] = FAStarGen then
        Continue;
      // Gentle sand ramps beat steep crater edges: height deltas cost extra,
      // and columns deep below the arena ground line (deep water / trench
      // floors) carry an additional penalty so tanks keep to dry land.
      NewG := G[Cur] + Trunc(StepCost[I] * 1000) + DH * DH * 400 + WaterCost;
      if WNext < FBaseH - 4 then
        NewG := NewG + 800; // deep water / trench floor surcharge
      // unseen cells read as G = MaxInt, so the stamp check relaxes them too
      if (FAStarSeenGen[IdxN] <> FAStarGen) or (NewG < G[IdxN]) then
      begin
        G[IdxN] := NewG;
        Parent[IdxN] := Cur;
        FAStarSeenGen[IdxN] := FAStarGen;
        H := Abs(NX - TX) + Abs(NZ - TZ);
        HeapPush(IdxN, NewG + H * 1000);
        // Track the visited node closest to the target (fallback result)
        if H < BestH then
        begin
          BestH := H;
          BestIdx := IdxN;
        end;
      end;
    end;
  end;

  // ---- Reconstruction with a hard step cap and cycle guards -------------
  if Found or (BestIdx >= 0) then
  begin
    if Found then
      Cur := TargetIdx
    else
      Cur := BestIdx; // unreachable / capped: walk towards the best node
    K := 0;
    while (Cur >= 0) and (Cur < N) and (K < N) do
    begin
      Result.Add(Point(Cur mod FGridW, Cur div FGridW));
      if Parent[Cur] = Cur then
        Break; // start root reached
      // cycle guard: a parent must always be strictly closer to the start
      if (Parent[Cur] < 0) or (G[Parent[Cur]] >= G[Cur]) then
        Break;
      Cur := Parent[Cur];
      Inc(K);
    end;
    // backtrack produced target..start -> reverse into start..target
    for I := 0 to Result.Count div 2 - 1 do
    begin
      CX2 := Result[I].X;
      CZ2 := Result[I].Y;
      Result[I] := Result[Result.Count - 1 - I];
      Result[Result.Count - 1 - I] := Point(CX2, CZ2);
    end;
  end;
end;
{ =============================================================================
  COMBAT
============================================================================= }

procedure TSandboxGame.EmitBlast(VX, VY, VZ, Radius, Force: Integer);
var
  B: TSBXBlast;
begin
  if FBlasts.Count >= 64 then
    Exit;
  B.VX := EnsureRange(VX, 1, FGridW - 2);
  B.VY := EnsureRange(VY, 1, FGridH - 2);
  B.VZ := EnsureRange(VZ, 1, FGridZ - 2);
  B.Radius := Radius;
  B.Force := Force;
  FBlasts.Add(B);
  { Radial explosion flash: warm orange core, intensity scales with force. }
  SpawnFlash(B.VX, B.VY, B.VZ, 3.0 + Radius * 0.8, 1.0, 0.62, 0.24, Min(2.0, 0.8 + Force * 0.12));
 // if Assigned(FAudio) then
 //   FAudio.PlayLiveNote(36, 0.9);
end;
{ Applies the blast damage of one projectile to every unit around the
  centre: each unit takes EXACTLY ONE hit per blast, its size scaled by
  the radial falloff between the blast centre and the unit centre (no
  per-cell multiplication spikes). The base damage follows the projectile
  kind - a shell reads the target kind - and only a fully drained pool
  (HP <= 0) destroys the unit. The GPU carves the very same voxels out of
  the grid (applyBlast of SRC_DETONATE), both sides stay in sync. }

procedure TSandboxGame.DamageAt(VX, VY, VZ, Radius, Force: Integer; AKind: TSbxProjKind; DmgScale: Single; PlumeHeight: Single);
var
  I: Integer;
  U: TSbxUnit;
  T: TSBXTree;  // tree record of a trunk / crown blast
  DX, DY, DZ, DXZ, PlumeT: Single;
  CenterDist, Falloff, Dmg, BaseDmg: Single;
  TrunkY: Integer;   // trunk voxel row of the trunk-hit test
  TrunkHit: Boolean;  // blast sphere reaches a trunk voxel
  SX, SY, SZ: Integer;
begin
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or (U.LastOX < 0) then
      Continue;
    DX := U.CX - VX;
    DY := U.PosY + U.FH * 0.5 - VY;
    DZ := U.CZ - VZ;
    DXZ := Hypot(DX, DZ);
    CenterDist := Sqrt(Sqr(DX) + Sqr(DY) + Sqr(DZ));
    { base damage of the projectile: shells follow the TARGET kind (tank
      armor soaks the full hit, a catling barely notices the tracer) }
    case AKind of
      pkMortar:
        BaseDmg := SBX_DMG_MORTAR;
      pkRocket:
        BaseDmg := SBX_DMG_ROCKET;
      pkEnemyShell:
        BaseDmg := SBX_DMG_ENEMYSHELL;
    else
      begin
        if U.Kind = sukTank then
          BaseDmg := SBX_DMG_SHELL_TANK
        else if U.Kind = sukHeli then
          BaseDmg := SBX_DMG_SHELL_HELI
        else
          BaseDmg := SBX_DMG_SHELL_CAT;
      end;
    end;
    if (U.Kind = sukHeli) and (PlumeHeight > 0.0) and (DXZ <= Radius + 2.0) and (U.PosY >= VY - 1.0) and (U.PosY <= VY + PlumeHeight) then
    begin
      // rising flame column reaches low-hovering helicopters above the blast
      PlumeT := EnsureRange((U.PosY - VY) / PlumeHeight, 0.0, 1.0);
      if PlumeHeight >= 12.0 then
        Falloff := 0.85 - 0.60 * PlumeT
      else
        Falloff := 0.45 - 0.30 * PlumeT;
      Dmg := BaseDmg * Falloff;
    end
    else
    begin
      if CenterDist > Radius + 5.5 then
        Continue;
      { one smooth radial falloff per unit: full damage at the centre,
        fading linearly to zero at the blast edge, scaled by DmgScale }
      Falloff := EnsureRange(1.0 - CenterDist / (Radius + 1.5), 0.0, 1.0);
      Dmg := BaseDmg * Falloff * DmgScale;
    end;

    if Dmg <= 0.01 then
      Continue;
    U.HP := U.HP - Dmg;
    if U.HP < 0.0 then
      U.HP := 0.0;
    SyncAliveFromHP(U);
    U.StampDirty := True;
    { Taking a hit winds up the combat acid hairball of a player catling
      (the spit fires once the wind-up expires - see UpdateCatlingHairballs;
      the cooldown keeps the rate at one hairball per 14..22 s). }
    if (U.Kind = sukSoldier) and (not U.IsEnemy) and (U.HP > 0.0) and (U.AcidCooldown <= 0.0) and (U.HairballT <= 0.0) then
      U.HairballT := 0.35;
    if (U.HP <= 0.0) and (not U.Dying) then
      KillUnit(U, Force);
  end;
  { Trees: a blast overlapping the trunk or crown volume tears the local
    cells (the GPU pass shatters wood / leaves into falling debris and
    partly sets them on fire); the soft SDF crown goes with the damaged
    anchor at once so it never keeps floating over broken voxel cells.
    A blast that merely undercuts the trunk base (the anchor column
    dropped below the recorded root level, or the wood support is gone)
    drops the record as well - severed crowns never hover in mid-air. }
  for I := FTrees.Count - 1 downto 0 do
  begin
    T := FTrees[I];
    if (HeightAt(Round(T.X), Round(T.Z)) < Round(T.Y) - 1) or (FSurfaceValid and (FSurface[Round(T.X) + FGridW * Round(T.Z)] <> SBX_MAT_PLANT) and (FSurface[Round(T.X) + FGridW * Round(T.Z)] <> SBX_MAT_WOOD)) then
    begin
      FTrees.Delete(I);
      Continue;
    end;
    { Trunk-hit test: a blast sphere reaching any trunk voxel severs the
      trunk, so the whole record drops and the crown never keeps floating
      over the destroyed lower wood cells. }
    TrunkHit := False;
    for TrunkY := Round(T.Y) to Round(T.Y + T.TrunkH - 1) do
      if Sqr(T.X - VX) + Sqr(TrunkY - VY) + Sqr(T.Z - VZ) <= Sqr(Radius + 1.5) then
      begin
        TrunkHit := True;
        Break;
      end;
    if not TrunkHit then
    begin
      if Sqr(T.X - VX) + Sqr(T.Z - VZ) > Sqr(Radius + 2.5) then
        Continue;
      if (VY < T.Y - 2.0 - Radius) or (VY > T.Y + T.TrunkH + T.CrownR + 2.0 + Radius) then
        Continue;   // blast far below the roots or above the crown
    end;
    FTrees.Delete(I);
    { a fire-hot blast ignites some neighbouring leaf cells }
    if Force >= 6 then
      SpawnTreeFires(Round(T.X), Round(T.Y + T.TrunkH), Round(T.Z), Radius, Force);
  end;
  for I := 0 to 1 do
    if (FSiloHP[I] > 0.0) and SiloPos(I, SX, SY, SZ) then
    begin
      CenterDist := Sqrt(Sqr(SX + 0.5 - VX) + Sqr(SY + 1.0 - VY) + Sqr(SZ + 0.5 - VZ));
      if CenterDist <= Radius + 3.0 then
      begin
        Falloff := EnsureRange(1.0 - CenterDist / (Radius + 3.0), 0.15, 1.0);
        FSiloHP[I] := Max(0.0, FSiloHP[I] - 25.0 * Falloff * DmgScale);
        if FSiloHP[I] <= 0.0 then
          AddDugCell(SX, SY + SBX_SILO_ANCHOR_DY, SZ);
      end;
    end;

end;

procedure TSandboxGame.FireShell(U: TSbxUnit; TX, TY, TZ: Single);
var
  P: TSbxProjectile;
  DX, DY, DZ, Len, Spd: Single;
begin
  P.Kind := pkShell;
  P.Enemy := U.IsEnemy;
  P.X := U.CX + Cos(U.Angle) * 2.2;
  P.Y := U.BaseY + U.FH - 0.5;
  P.Z := U.CZ + Sin(U.Angle) * 2.2;
  DX := TX - P.X;
  DY := TY - P.Y;
  DZ := TZ - P.Z;
  Len := Max(Sqrt(DX * DX + DY * DY + DZ * DZ), 0.001);
  if U.Kind = sukTank then
    Spd := 52.0
  else if U.Kind = sukHeli then
    Spd := 58.0   // heli shells fly a little faster (strafing runs)
  else
    Spd := 44.0;
  P.VX := DX / Len * Spd;
  P.VY := DY / Len * Spd + 1.0;
  P.VZ := DZ / Len * Spd;
  P.Life := 2.5;
  P.Age := 0;   // freshly launched (grace clock starts at 0)
  P.Payload := 0;   // cannon shells always carry the blast palette
  FProjectiles.Add(P);
  { Muzzle flash at the barrel mouth: short bright white-yellow pop. }
  SpawnFlash(P.X, P.Y, P.Z, 1.6, 1.0, 0.92, 0.70, 0.9);
//  if Assigned(FAudio) then
//    FAudio.PlayLiveNote(38, 0.85);

end;
{ Mortar / AI shell with a clean throw parabola to the target (fixed
  flight time, gravity solved backwards - lands exactly on the target
  column). The launch point is lifted CLEARLY above the terrain - at least
  max(StartGroundY + 4, StartY) - so the shell can never spawn inside the
  launcher bed / a sand pile and stick there. The parabola still solves for
  the exact target, and the first SBX_MORTAR_GRACE seconds ignore ground
  collisions at the launch point (see UpdateProjectiles). }

procedure TSandboxGame.FireArc(OX, OY, OZ, TX, TY, TZ: Single; AKind: TSbxProjKind; Enemy: Boolean);
var
  P: TSbxProjectile;
  T, GroundY, LiftY, VY0, VY1: Single;
begin
  if AKind = pkEnemyShell then
    T := 3.0
  else
    T := 2.4;
  // start well above the terrain at the launch column;
  // max(GroundY + 4, requested Y) guarantees clear air.
  GroundY := HeightAt(Round(EnsureRange(OX, 1, FGridW - 2)), Round(EnsureRange(OZ, 1, FGridZ - 2)));
  LiftY := Max(GroundY + 4.0, OY);
  { Arc ceiling: the apex of the free parabola stays at or below
    FGridH - 3 so shots stay inside the visible sky volume. When the free
    vertical velocity would crest above that line it is capped to the
    value whose parabola touches the line exactly; the horizontal motion
    and the flight time stay untouched, so long-range arcs flatten
    proportionally. }
  VY0 := (TY - LiftY) / T + 0.5 * SBX_GRAV_MORTAR * T;
  VY1 := Min(VY0, Sqrt(2.0 * SBX_GRAV_MORTAR * Max(FGridH - 3.0 - LiftY, 0.0)));
  P.Kind := AKind;
  P.Enemy := Enemy;
  P.X := OX;
  P.Y := LiftY;
  P.Z := OZ;
  { clean arc exactly onto the target: the vertical velocity solves the
    lifted start point, so the shell rises first, crests, and lands exactly
    on the aimed crosshair column (TY / the target surface); a capped arc
    flies flatter and reaches the ground later on the same column line. }
  P.VX := (TX - OX) / T;
  P.VZ := (TZ - OZ) / T;
  P.VY := VY1;
  P.Life := T + 1.5;
  P.Age := 0;
  { the tracer trail colours itself after the mortar charge of the shot }
  if AKind = pkMortar then
    P.Payload := FMortarPayload
  else
    P.Payload := 0;
  P.CatchRolled := False;
  FProjectiles.Add(P);
  { muzzle flash at the launch: short bright pop tinted after the payload }
  case P.Payload of
    SBX_MAT_SAND:
      SpawnFlash(P.X, P.Y, P.Z, 1.8, 0.90, 0.80, 0.45, 0.9);
    SBX_MAT_WATER:
      SpawnFlash(P.X, P.Y, P.Z, 1.8, 0.35, 0.70, 1.00, 0.9);
    SBX_MAT_OIL:
      SpawnFlash(P.X, P.Y, P.Z, 1.8, 0.75, 0.50, 0.20, 0.9);
    SBX_MAT_LAVA:
      SpawnFlash(P.X, P.Y, P.Z, 1.8, 1.00, 0.42, 0.12, 0.9);
    SBX_MAT_NITRO:
      SpawnFlash(P.X, P.Y, P.Z, 1.8, 0.30, 0.95, 0.40, 0.9);
  else
    SpawnFlash(P.X, P.Y, P.Z, 1.8, 1.00, 0.85, 0.45, 0.9);
  end;
end;

procedure TSandboxGame.FireMortar(TX, TY, TZ: Single);
var
  SX, SY, SZ: Integer;
  LaunchY: Single;
begin
  { The ROCKET SILO gates the mortar (SiloIntact) - a REAL, destructible
  structure on the field, so the player can see WHY shots are locked. }
  if (not FGameStarted) or (not SiloIntact(0)) then
    Exit;
  if not SiloPos(0, SX, SY, SZ) then
    Exit;
  { Every player mortar starts VISIBLY out of the silo - clearly above the
  render ring of the anchor voxel, right over the open hatch. The launch
  height seats itself on the side ground line (the dam arena raises the
  reservoir-side silo onto the shoreline terrace) AND on the real terrain
  of the silo column: max(silo ground + 6, terrain + 5) keeps the shell
  clear of the elevated terrace bank, so it never sinks into the terrace
  shoulder on the way up. FireArc itself lifts the start further to at
  least max(GroundY + 4, StartY) and the SBX_MORTAR_GRACE of 0.15 s
  ignores ground collisions right at the launch point, so the shell never
  detonates inside its own silo - it flies a clean arc exactly onto the
  aimed crosshair column. }
  LaunchY := Max(SY + 6.0, HeightAt(SX, SZ) + 5.0);
  FireArc(SX + 0.5, LaunchY, SZ + 0.5, TX, TY, TZ, pkMortar, False);
end;
{ =============================================================================
  UNIT COLLISION BOOKKEEPING (no placeholder cubes)
  Living units (catlings, tanks, helis) are rendered FLUIDLY by their
  procedural 3D SDFs (evalCatlingSDF / evalTankSDF / the heli SDF in
  SRC_RENDER). UpdateUnitOccupancy only refreshes the unit's internal
  collision bookkeeping (LastO*/Rot footprint + mask, used by UnitAt,
  DamageAt and the dig/pickup logic). MAT_ARMOR_P (17) / MAT_ARMOR_E (18)
  live EXCLUSIVELY as loose team debris cubes scattered by KillUnit, which
  tumble freely through the powder physics and rest on the sand.
============================================================================= }

procedure TSandboxGame.StampUnit(U: TSbxUnit);
var
  ExtX, ExtZ, OX, OY, OZ: Integer;
begin
  if U.Dying then
    Exit;
  { The SDF renderer draws the unit itself; this method ONLY updates the
    internal collision footprint (LastOX/OY/OZ/Rot) that UnitAt / DamageAt /
    TryCatlingDigStep use to map between local mask cells and absolute grid
    cells. No FClears / FWrites armor records are produced for a living
    unit. }
  ExtX := U.FW;
  ExtZ := U.FD;
  if (U.Rot and 1) = 1 then
  begin
    ExtX := U.FD;
    ExtZ := U.FW;
  end;
  OX := Round(U.CX) - ExtX div 2;
  OZ := Round(U.CZ) - ExtZ div 2;
  OY := U.BaseY;
  OX := EnsureRange(OX, 0, FGridW - ExtX);
  OZ := EnsureRange(OZ, 0, FGridZ - ExtZ);
  OY := EnsureRange(OY, 0, FGridH - U.FH);
  U.LastOX := OX;
  U.LastOY := OY;
  U.LastOZ := OZ;
  U.LastRot := U.Rot;
  U.StampDirty := False;
end;
{ A unit that lost too many voxels dies and scatters.
  REAL TEAM DEBRIS: every destroyed unit scatters EXACTLY as many loose
  TEAM ARMOR voxels (MAT_ARMOR_P = 17 player / MAT_ARMOR_E = 18 enemy) as
  it still owned voxels (tank = 10, catling = 2, heli = 6). The armor
  cubes land with a small offset and a light impulse around the death
  position in free cells only; the PLAN pass lets them TRICKLE DOWN freely
  (falling-armor rule) until they come to rest, so the wreckage stays
  visible on the sand as blue (player) / red (enemy) cubes. This is the
  ONLY use of the armor materials - living units are rendered by their
  SDFs and stamp nothing.
  TANKS (T-1000 reflow): every surviving voxel becomes id-tagged
  Wood/team-armor debris that carries the unit's cluster id and a knockback
  velocity - voxels with a small velocity stay near the site, the rest
  flies off and is tracked as loose parts. After the settling pause the
  wreck field reforms an emergency tank from the near pile (UpdateWrecks). }

procedure TSandboxGame.KillUnit(U: TSbxUnit; BlastForce: Integer);
var
  LX, LY, LZ, WX, WY, WZ, I, Vel, K, TeamArmor: Integer;
  S: TSBXStamp;
  W: TSbxWreckField;
  LP: TSbxLoosePart;
  PendingLoose: TList<TSBxLoosePart>;
  NearCnt: Integer;
  DebrisLeft: Integer;
  DX, DZ: Integer;
begin
  if U.Dying then
    Exit;
  if U.IsEnemy then
    TeamArmor := SBX_MAT_ARMOR_E
  else
    TeamArmor := SBX_MAT_ARMOR_P;
  { Exactly U.Alive loose armor cubes are scattered (the unit owned U.Alive
    voxels at the moment of death; for intact units that equals the
    blueprint count: tank 10, catling 2, heli 6). }
  DebrisLeft := U.Alive;
  NearCnt := 0;
  PendingLoose := TList<TSBxLoosePart>.Create;
  try
    if U.LastOX >= 0 then
      for LZ := 0 to U.FD - 1 do
        for LY := 0 to U.FH - 1 do
          for LX := 0 to U.FW - 1 do
          begin
            if U.Mask[U.LocalAt(LX, LY, LZ)] = 0 then
              Continue;
            SBXLocalToWorld(U.LastRot, U.LastOX, U.LastOY, U.LastOZ, LX, LY, LZ, U.FW, U.FD, WX, WY, WZ);
            { No armor footprint to free - living units never stamp armor voxels into
    the grid, so there is no ghost-write race and no clear pass here. }
            S.X := WX;
            S.Y := WY;
            S.Z := WZ;
            I := U.LocalAt(LX, LY, LZ);
            if U.Kind = sukTank then
            begin
              // every tank voxel becomes id-tagged debris with a knockback
              // impulse; the armor / wood mix keeps the wreck inert and
              // visible on the ground
              if (I mod 3) = 0 then
                S.Mat := SBX_MAT_WOOD
              else
                S.Mat := TeamArmor;
              Vel := 1 + Trunc(SBXRnd * Max(3, Min(10, BlastForce + 2)));
              S.Vel := Vel;
              S.Payload := False;
              S.ClusterID := U.ClusterID;
              S.DebrisClear := False;
              FWrites.Add(S);
              if Vel <= 3 then
                Inc(NearCnt)
              else
              begin
                // rough landing estimate of the far-flown part (the PLAN
                // pass flies it sideways in a random direction, so the
                // estimate only has to be plausible, not exact)
                LP.X := U.CX + (SBXRnd * 2.0 - 1.0) * Vel * 1.8;
                LP.Z := U.CZ + (SBXRnd * 2.0 - 1.0) * Vel * 1.8;
                LP.Y := 0;
                PendingLoose.Add(LP);
              end;
            end
            else
            begin
              // catling: classic scatter (~45% debris, the rest vanishes)
              if (I * 61) mod 100 < 45 then
              begin
                if (I mod 3) = 0 then
                  S.Mat := SBX_MAT_WOOD
                else
                  S.Mat := SBX_MAT_POWDER;
                S.Vel := 0;
                S.Payload := False;
                S.ClusterID := U.ClusterID;
                S.DebrisClear := False;
                FWrites.Add(S);
              end;
            end;
            // ---- one loose TEAM ARMOR cube per owned voxel -----------------------
            // A small ring offset around the death position plus a light
            // impulse (vel 1..3); the SRC_UNITS pass only drops it into
            // free / liquid cells, and the PLAN falling-armor rule lets it
            // trickle down until it rests on the sand around the wreck.
            // The cube carries the unit's cluster lineage, so the reform
            // sweep gathers the armor fragments back into the tank.
            if DebrisLeft > 0 then
            begin
              Dec(DebrisLeft);
              DX := Trunc(SBXRnd * 7.0) - 3;
              DZ := Trunc(SBXRnd * 7.0) - 3;
              S.X := EnsureRange(WX + DX, 1, FGridW - 2);
              S.Y := EnsureRange(WY + 1, 1, FGridH - 2);
              S.Z := EnsureRange(WZ + DZ, 1, FGridZ - 2);
              S.Mat := TeamArmor;
              S.Vel := 1 + Trunc(SBXRnd * 3);
              S.Payload := False;
              S.ClusterID := U.ClusterID;
              S.DebrisClear := False;
              FWrites.Add(S);
            end;
          end;
    { Safety net: if the loop above found fewer mask cells than U.Alive
      (partial stamp), top the armor scatter up to U.Alive cubes so the
      debris count ALWAYS matches the owned voxel count. }
    while DebrisLeft > 0 do
    begin
      Dec(DebrisLeft);
      S.X := EnsureRange(Round(U.CX) + Trunc(SBXRnd * 9.0) - 4, 1, FGridW - 2);
      S.Y := EnsureRange(Max(1, U.BaseY + 1), 1, FGridH - 2);
      S.Z := EnsureRange(Round(U.CZ) + Trunc(SBXRnd * 9.0) - 4, 1, FGridZ - 2);
      S.Mat := TeamArmor;
      S.Vel := 1 + Trunc(SBXRnd * 3);
      S.Payload := False;
      S.ClusterID := U.ClusterID;
      S.DebrisClear := False;
      FWrites.Add(S);
    end;
    if (U.Kind = sukTank) and (U.ClusterID > 0) then
    begin
      // (re)open the wreck field of this cluster lineage
      W := FindWreckField(U.ClusterID);
      if W = nil then
      begin
        W := TSbxWreckField.Create;
        W.ID := U.ClusterID;
        W.Kind := sukTank;
        W.IsEnemy := U.IsEnemy;
        W.Total := U.Total;
        FWrecks.Add(W);
      end;
      W.CX := U.CX;
      W.CZ := U.CZ;
      W.ReformT := SBX_REFORM_DELAY;
      W.DebrisNear := W.DebrisNear + NearCnt;
      for K := 0 to PendingLoose.Count - 1 do
        W.Loose.Add(PendingLoose[K]);
    end;
  finally
    PendingLoose.Free;
  end;
  U.Dying := True;
  U.Selected := False;
  { Burning wreck glow: a longer warm fire flash over the wreck site. }
  SpawnFlash(U.CX, U.BaseY + 1.0, U.CZ, 4.0, 1.0, 0.45, 0.12, 1.4);
  { The directly controlled unit died - hand control back to the RTS camera
    at once (the serial identity would never resolve again). }
  if (FControlledSerial <> 0) and (U.Serial = FControlledSerial) then
  begin
    FControlledUnitIdx := -1;
    FControlledSerial := 0;
  end;
end;

procedure TSandboxGame.SpawnUnit(AKind: TSbxUnitKind; AIsEnemy: Boolean; AX, AZ: Integer);
var
  U: TSbxUnit;
  SideH: Integer;
begin
  U := TSbxUnit.Create(AKind, AIsEnemy);
  U.Serial := FNextSerial;
  Inc(FNextSerial);
  U.ClusterID := AllocClusterID;
  U.CX := AX + 0.5;
  U.CZ := AZ + 0.5;
  U.LastCX := U.CX;   // speed measurement starts at the spawn spot
  U.LastCZ := U.CZ;
  if AKind = sukHeli then
  begin
    // heli unit: hover at the half's ground line + 10 over the spawn
    // column (never derived from the live heightmap - calm start). The
    // dam arena's shoreline terrace lifts the reservoir-side hover with
    // its ground, so the heli never spawns inside the terrace bank.
    SideH := SideBaseH(Ord(AIsEnemy));
    U.BaseY := EnsureRange(SideH, 1, FGridH - 10);
    U.PosY := EnsureRange(SideH + SBX_HELI_HOVER, 4, FGridH - 6);
  end
  else
  begin
    SideH := SideBaseH(Ord(AIsEnemy));
    U.BaseY := Max(HeightAt(AX, AZ) + 1, SideH);
    U.PosY := U.BaseY;   // ground units: sub-voxel Y follows BaseY exactly
  end;
  if AIsEnemy then
    U.Angle := PI
  else
    U.Angle := 0;
  U.DesiredAngle := U.Angle;   // steer target starts aligned
  U.Rot := SBXQuantRot(U.Angle);
  U.TurretYaw := U.Angle;
  U.FireCd := 1.0 + SBXRnd * 2.0;
  FUnits.Add(U);
  StampUnit(U);
  { Rate limit: BeginBattle and reinforcement waves spawn several units in
    a burst, so the spawn effect replays at most once per SBX_SFX_MIN_GAP
    seconds. }
  if FGameStarted and Assigned(FAudio) and (FGameTime - FLastSpawnSfxTime >= SBX_SFX_MIN_GAP) then
  begin
    FLastSpawnSfxTime := FGameTime;
    { spawn one-shot at the new unit's position (distance + pan follow the
      camera listener) }
    PlaySfx3D(FSfxDir + '43 - Useful Sound 23.wav', U.CX, U.PosY + 0.5, U.CZ, 0.75);
  end;

end;
{ Spawn button path for ground units. A small SPIRAL SEARCH (rings 1..10)
  around the requested column finds the first FREE, OPEN, FLAT, DRY spot in
  front of the base exit - the column must be walkable real terrain (no
  wall, no roof: its surface material must not be WALL and its height must
  sit within +/- 6 of the arena ground line so the unit never appears on a
  tower or inside a wall), it must be neither FLOODED (water surface) nor
  STEEP (the 3x3 neighbourhood may not rise or fall more than one voxel),
  and no other unit may occupy the lateral separation distance of the
  kind. "Tank +" / "Catling +" therefore never drop a unit into a wall,
  onto a module tower, into water, onto a slope edge or onto another unit.
  The unit rests at Y = HeightAt + 0.5 (sub-voxel Single, never BELOW the
  terrain), and the bookkeeping update makes it visible at once. }

procedure TSandboxGame.SpawnUnitAtBase(AKind: TSbxUnitKind; AIsEnemy: Boolean; AX, AZ: Integer);
var
  Ring, K, DX, DZ, SX, SZ: Integer;
  Found: Boolean;
  U: TSbxUnit;
  Sep: Single;
  MinH, MaxH, H: Integer;
  { A spawn column is FREE when it is walkable real ground, carries no wall
    / roof (surface not WALL and height close to the arena ground line),
    is flat and dry, and no other unit stands within the lateral
    separation distance. }

  function SpawnColumnFree(X, Z: Integer): Boolean;
  var
    DDX, DDZ: Integer;
  begin
    { The height band follows the half's own ground line: on dam arenas the
    reservoir-side terrace accepts its own spawn height. }
    Result := Walkable(X, Z) and (Abs(HeightAt(X, Z) - SideBaseH(Ord(AIsEnemy))) <= 6) and ((not FSurfaceValid) or (FSurface[X + FGridW * Z] <> SBX_MAT_WALL)) and (not OccupiedByUnit(X, Z, Sep));
    if not Result then
      Exit;
    { FLOODED columns are rejected outright: spawns need dry ground (the
    heightmap reports the water surface of a flooded column as its top, so
    the water test rides the surface material map). }
    if FSurfaceValid and (FSurface[X + FGridW * Z] = SBX_MAT_WATER) then
      Exit(False);
    { STEEP columns are rejected: the 3x3 neighbourhood around the column
    may not rise or fall more than one voxel, so the unit never appears on
    a slope edge or a cliff rim (HeightAt reports 0 off the field, which
    makes the border band fail the test too - a wanted side effect). }
    MinH := HeightAt(X, Z);
    MaxH := MinH;
    for DDZ := -1 to 1 do
      for DDX := -1 to 1 do
      begin
        H := HeightAt(X + DDX, Z + DDZ);
        if H < MinH then
          MinH := H;
        if H > MaxH then
          MaxH := H;
      end;
    Result := (MaxH - MinH) <= 1;
  end;

begin
  // lateral minimum distance of the new unit's kind
  if AKind = sukTank then
    Sep := SBX_SEP_TANK
  else
    Sep := SBX_SEP_CATLING;
  // spiral search: first the requested column itself, then rings 1..10
  Found := False;
  SX := EnsureRange(AX, 2, FGridW - 3);
  SZ := EnsureRange(AZ, 2, FGridZ - 3);
  if SpawnColumnFree(SX, SZ) then
    Found := True;
  if (not Found) and (not FHeightValid) then
    Found := True; // no heightmap yet (world still building): accept as-is
  if not Found then
    for Ring := 1 to 10 do
    begin
      for K := 0 to Ring * 8 - 1 do
      begin
        // walk the ring cells in order (cheap square spiral)
        if K < Ring * 2 then
        begin
          DX := -Ring + K;
          DZ := -Ring;
        end
        else if K < Ring * 4 then
        begin
          DX := Ring;
          DZ := -Ring + (K - Ring * 2);
        end
        else if K < Ring * 6 then
        begin
          DX := Ring - (K - Ring * 4);
          DZ := Ring;
        end
        else
        begin
          DX := -Ring;
          DZ := Ring - (K - Ring * 6);
        end;
        if (K mod 2) = 1 then
          Continue; // sample every second cell - the spiral stays cheap
        SX := EnsureRange(AX + DX, 2, FGridW - 3);
        SZ := EnsureRange(AZ + DZ, 2, FGridZ - 3);
        if SpawnColumnFree(SX, SZ) then
        begin
          Found := True;
          Break;
        end;
      end;
      if Found then
        Break;
    end;
  // nothing free nearby: spawn at the requested spot anyway (the unit
  // separation pushes it out on the next ticks)
  SpawnUnit(AKind, AIsEnemy, SX, SZ);
  if AKind <> sukHeli then
  begin
    U := FUnits[FUnits.Count - 1];
    { The rest height comes from the REAL terrain of the (possibly spiralled)
    spawn column - Y = HeightAt + 0.5, never below the ground and never
    inside a wall (the spiral only accepts open, wall-free columns; the
    fallback column accepts the requested spot as-is). }
    U.PosY := HeightAt(SX, SZ) + 0.5;
    U.BaseY := Max(1, HeightAt(SX, SZ) + 1);
  end;
end;
{ START ARMY spawn of BeginBattle (one unit per call): the requested spot is
  the side's base site plus the formation offset (DX / DZ, kept within
  SideBaseZ +/- 4 so the units stay inside the flattened base pad on every
  map). On an imported OpenRA map the spot first clamps inside the side's
  LEVELLED SPAWN PAD - at most 4 voxels from the pad centre, and the
  SpawnUnitAtBase spiral's separation check keeps at least 2 voxels spacing
  between the start units - and the ground unit then rests EXACTLY on the
  pad surface: PosY = BaseY = PadY, the standing level the host levelled
  the pad to (so no tank or catling ever starts inside a cliff face or
  overhanging an edge). }

procedure TSandboxGame.SpawnStartUnit(AKind: TSbxUnitKind; AIsEnemy: Boolean; DX, DZ: Integer);
var
  S, SX, SZ: Integer;
  U: TSbxUnit;
begin
  S := Ord(AIsEnemy);
  if S = 0 then
    SX := PlayerBaseX
  else
    SX := EnemyBaseX;
  SZ := SideBaseZ(S);
  if FSpawnPadValid[S] then
  begin
    { imported OpenRA map: the base site IS the pad centre, so the
      formation offset clamps inside the levelled pad radius }
    SX := EnsureRange(SX + DX, FSpawnPadX[S] - 4, FSpawnPadX[S] + 4);
    SZ := EnsureRange(SZ + DZ, FSpawnPadZ[S] - 4, FSpawnPadZ[S] + 4);
  end
  else
  begin
    SX := SX + DX;
    SZ := SZ + DZ;
  end;
  { the flat / dry / unit-free spiral search seats the unit (its Sep check
    guarantees the >= 2 voxel spacing to every other unit) }
  SpawnUnitAtBase(AKind, AIsEnemy, SX, SZ);
  if (AKind <> sukHeli) and FSpawnPadValid[S] then
  begin
    { rest exactly on the levelled pad surface }
    U := FUnits[FUnits.Count - 1];
    U.PosY := FSpawnPadY[S];
    U.BaseY := FSpawnPadY[S];
    U.PrevPosY := U.PosY;   // the tick blend starts from the pad level too
  end;
end;
{ "Heli +" spawns a new player heli unit hovering over the own base at
  Y = REAL TERRAIN HEIGHT + 10.0 - the heightmap value of the actual spawn
  column (when valid), falling back to the arena ground line BaseH while
  the terrain data is still on its way. The heli is deliberately NOT bound
  to any module; several helis can therefore be in the air at once, each a
  fully selectable RTS unit. Every NEW heli is staggered around the spawn
  column on a small ring (the angle steps depend on the number of already
  LIVING helis of the same team, the radius grows slowly with the count),
  so several helis never share exactly the same coordinate. }

procedure TSandboxGame.SpawnHeliUnit(AIsEnemy: Boolean; AX, AZ: Integer);
var
  U: TSbxUnit;
  HoverY: Single;
  I, N: Integer;
  Ang, R: Single;
  SX, SZ: Integer;
begin
  // count the already living helis of this team -> the ring offset below
  N := 0;
  for I := 0 to FUnits.Count - 1 do
    if (not FUnits[I].Dying) and (FUnits[I].Kind = sukHeli) and (FUnits[I].IsEnemy = AIsEnemy) then
      Inc(N);
  Ang := N * 2.4;                    // ~137 degree steps: well spread ring
  R := 2.6 + 0.9 * (N mod 5);        // 2.6..6.2 voxels, slowly widening
  SX := EnsureRange(Round(AX + Cos(Ang) * R), 2, FGridW - 3);
  SZ := EnsureRange(Round(AZ + Sin(Ang) * R), 2, FGridZ - 3);
  SpawnUnit(sukHeli, AIsEnemy, SX, SZ);
  U := FUnits[FUnits.Count - 1];
  { terrain + 10.0: HeightAt reports the REAL ground of the (offset) spawn
    column once the heightmap is valid; the clamp keeps the hover inside
    the box even over tall dunes near the ceiling. }
  if FHeightValid then
    HoverY := HeightAt(SX, SZ) + SBX_HELI_HOVER
  else
    HoverY := FBaseH + SBX_HELI_HOVER;   // no terrain data yet
  U.PosY := EnsureRange(HoverY, 4, FGridH - 6);
  U.BaseY := Max(1, Round(U.PosY) - 1);
end;
{ Is any live unit's centre within R voxels of the column? (spawn search
  helper - keeps new units from stacking on an existing one). }

function TSandboxGame.OccupiedByUnit(X, Z: Integer; R: Single): Boolean;
var
  I: Integer;
  U: TSbxUnit;
begin
  Result := False;
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying then
      Continue;
    // one axis offset alone reaching R already proves the pair distance
    if (Abs(U.CX - X) >= R) or (Abs(U.CZ - Z) >= R) then
      Continue;
    if Hypot(U.CX - X, U.CZ - Z) < R then
      Exit(True);
  end;
end;
{ Lateral minimum distance of a unit kind - a catling keeps ~2.2 voxels to
  every neighbour, a tank ~3.8; helis hold no lateral box (they fly well
  above the ground traffic). Pairs always use the LARGER of the two
  distances so a tank never squeezes onto a catling. }

function TSandboxGame.SeparationOf(U: TSbxUnit): Single;
begin
  if U = nil then
    Exit(SBX_SEP_CATLING);
  if U.Kind = sukTank then
    Result := SBX_SEP_TANK
  else if U.Kind = sukHeli then
    Result := 0.0   // no lateral box for flyers
  else
    Result := SBX_SEP_CATLING;
end;
{ 3D heightmap line-of-sight: walk the straight ray from the shooter muzzle
  to the target centre in SBX_LOS_STEP-voxel samples; any column whose
  terrain top reaches above the ray's interpolated height there blocks the
  shot. The start and end points themselves are sampled too (the shooter
  standing in a trench or the target behind a crest lip both count as
  blocked terrain). Trees / walls ride the heightmap, so shots into a
  forest edge hold as well. }

function TSandboxGame.LineOfSightClear(SX, SY, SZ, TX, TY, TZ: Single): Boolean;
var
  DX, DY, DZ: Single;
  Len, T, Step: Single;
  RX, RY, RZ: Single;
  CX, CZ: Integer;
begin
  Result := False;
  if not FHeightValid then
    Exit(True);   // no terrain data yet - do not block on unknown ground
  DX := TX - SX;
  DY := TY - SY;
  DZ := TZ - SZ;
  Len := Sqrt(DX * DX + DY * DY + DZ * DZ);
  if Len < 0.001 then
    Exit(True);
  { Sample the ray on the horizontal XZ plane (vertical shots cannot hide
    behind terrain anyway): walk in steps of at most SBX_LOS_STEP voxels of
    the XZ length so a thin crest between two samples cannot be skipped. }
  Step := SBX_LOS_STEP;
  T := 0;
  while T <= Len do
  begin
    RX := SX + DX * (T / Len);
    RY := SY + DY * (T / Len);
    RZ := SZ + DZ * (T / Len);
    CX := Round(RX);
    CZ := Round(RZ);
    if (CX >= 0) and (CX < FGridW) and (CZ >= 0) and (CZ < FGridZ) then
    begin
      if HeightAt(CX, CZ) + 0.5 > RY then
        Exit(False);   // terrain stands higher than the ray here
    end
    else if (RX < 0) or (RX > FGridW) or (RZ < 0) or (RZ > FGridZ) then
      Exit(False);     // ray leaves the field - treat as blocked
    T := T + Step;
  end;
  Result := True;
end;
{ TERRAIN LINE OF SIGHT for direct-fire weapons. The segment runs from the
  shooter muzzle to the target centre in 1.0-voxel steps; the first and
  last 1.5 voxels around both combatants are skipped (a muzzle inside a
  trench lip or a target hugging a crest must not block the shot itself),
  and any column whose terrain top rises above the ray (HeightAt >
  sample Y + 0.5) blocks the fire. Indirect high-arc mortar fire never
  runs through this gate. }

function TSandboxGame.HasTerrainLineOfSight(SX, SY, SZ, TX, TY, TZ: Single): Boolean;
var
  DX, DY, DZ, Len, T, Step, RX, RY, RZ: Single;
  CX, CZ: Integer;
begin
  Result := False;
  if not FHeightValid then
    Exit(True);   // no terrain data yet - do not block on unknown ground
  DX := TX - SX;
  DY := TY - SY;
  DZ := TZ - SZ;
  Len := Sqrt(DX * DX + DY * DY + DZ * DZ);
  if Len < 3.0 then
    Exit(True);   // shorter than the skipped end zones - always clear
  { Walk the segment between 1.5 voxels off the shooter and 1.5 voxels
    before the target; a sample 0.5 below the terrain top counts blocked. }
  Step := 1.0;
  T := 1.5;
  while T < Len - 1.5 do
  begin
    RX := SX + DX * (T / Len);
    RY := SY + DY * (T / Len);
    RZ := SZ + DZ * (T / Len);
    CX := Round(RX);
    CZ := Round(RZ);
    if (CX >= 0) and (CX < FGridW) and (CZ >= 0) and (CZ < FGridZ) then
    begin
      if HeightAt(CX, CZ) > RY + 0.5 then
        Exit(False);   // a ridge column stands higher than the ray here
    end
    else if (RX < 0) or (RX > FGridW) or (RZ < 0) or (RZ > FGridZ) then
      Exit(False);     // the fire line leaves the field
    T := T + Step;
  end;
  Result := True;
end;
{ True while an intact solid roof stands above the unit: the heightmap
  (topmost solid voxel of its column, armour and gases excluded) rises
  more than 3 voxels over the unit's standing level. Units inside a
  covered dug bore are hidden from the opposing side. }

function TSandboxGame.IsUnitUnderTunnelRoof(const U: TSbxUnit): Boolean;
begin
  Result := False;
  if (U = nil) or (not FHeightValid) then
    Exit;
  Result := HeightAt(Round(U.CX), Round(U.CZ)) > U.PosY + 3.0;
end;
{ Face-to-face portal sight: the observer stands within 3.5 voxels and
  2.5 height of the target, and the three midpoint samples between the
  two (at Target.PosY + 1.0, i.e. eye height inside the bore) pass
  through open air - the heightmap's topmost solid voxel of every sampled
  column lies below the sample, so no roof / wall stands between them. }

function TSandboxGame.HasDirectPortalLineOfSight(const Observer, Target: TSbxUnit): Boolean;
const
  PORTAL_DIST = 3.5;
  PORTAL_DY = 2.5;
var
  K: Integer;
  PX, PY, PZ, T: Single;
  CX, CZ: Integer;
begin
  Result := False;
  if (Observer = nil) or (Target = nil) or Observer.Dying or Target.Dying then
    Exit;
  if Hypot(Observer.CX - Target.CX, Observer.CZ - Target.CZ) > PORTAL_DIST then
    Exit;
  if Abs(Observer.PosY - Target.PosY) > PORTAL_DY then
    Exit;
  if not FHeightValid then
    Exit(True);   // no terrain data yet - do not hide on unknown ground
  { Three midpoint samples between the two units at the bore eye height:
    any solid column top above the sample breaks the portal sight. }
  for K := 1 to 3 do
  begin
    T := K / 4.0;
    PX := Observer.CX + (Target.CX - Observer.CX) * T;
    PY := Target.PosY + 1.0;
    PZ := Observer.CZ + (Target.CZ - Observer.CZ) * T;
    CX := Round(PX);
    CZ := Round(PZ);
    if (CX < 0) or (CX >= FGridW) or (CZ < 0) or (CZ >= FGridZ) then
      Exit(False);
    if HeightAt(CX, CZ) >= PY then
      Exit(False);   // roof / wall of the bore between the two units
  end;
  Result := True;
end;
{ Can ViewerSide see Target? Own-side units are always fully visible,
  selectable and commandable (tunnels never hide a unit from its owner).
  A target on the open surface is always visible. A unit inside a covered
  bore is only visible to the opposing side through a DIRECT portal line
  of sight - an observer of that side standing close and level with the
  entrance. }

function TSandboxGame.IsUnitSpottedBySide(const Target: TSbxUnit; ViewerSide: Integer): Boolean;
var
  I: Integer;
  Obs: TSbxUnit;
begin
  Result := False;
  if (Target = nil) or Target.Dying then
    Exit;
  if Target.Side = ViewerSide then
    Exit(True);   // a player's own units stay 100% visible inside tunnels
  if not IsUnitUnderTunnelRoof(Target) then
    Exit(True);   // open surface - nothing to hide behind
  { Tunnelled target: only a living observer of the viewing side at the
    portal (close, level, open air between) keeps it visible. }
  for I := 0 to FUnits.Count - 1 do
  begin
    Obs := FUnits[I];
    if Obs.Dying or (Obs.Side <> ViewerSide) then
      Continue;
    if HasDirectPortalLineOfSight(Obs, Target) then
      Exit(True);
  end;
end;
{ Quietly retires a unit of the enemy army (Only Build switch). Living
  units stamp NO armor voxels into the grid, so there is no footprint left
  to clear - the unit simply disappears from the list. }

procedure TSandboxGame.RemoveUnitClean(U: TSbxUnit);
begin
  if U = nil then
    Exit;
  // no grid action required: the SDF renderer stops drawing the unit the
  // moment it leaves FUnits.
end;
{ =============================================================================
  PER-TICK UPDATES
============================================================================= }

procedure TSandboxGame.OrderUnit(U: TSbxUnit; TX, TZ: Integer);
var
  P: TList<TPoint>;
begin
  { A fresh order ends any running zoomie burst at once - the catling
    drops the silliness and follows the command; the cooldown re-arms so
    the next burst stays a good while away. }
  if (U.Kind = sukSoldier) and (not U.IsEnemy) and (U.ZoomieTimer <> 0) then
  begin
    U.ZoomieTimer := 0;
    if U.ZoomieCooldown < 12.0 then
      U.ZoomieCooldown := 12.0;
    U.CatState := Ord(csIdle);
    U.CatT := 0;
  end;
  if U.Kind = sukHeli then
  begin
    // a heli receives NO A* path - it flies STRAIGHT to the
    // order point over trenches, water and sand piles (UpdateHeliUnits),
    // so Select / Select All / box select / move orders behave identically
    // for all three unit kinds while the heli simply ignores the terrain.
    U.HTX := TX + 0.5;
    U.HTZ := TZ + 0.5;
    U.Path.Clear;
    U.PathIdx := 0;
    FLastPathFound := True;
    FLastPathLen := 1;
    Exit;
  end;
  P := FindPath(Round(U.CX), Round(U.CZ), TX, TZ, U.Kind);
  if P = nil then
    Exit;
  // remember the outcome for the status line (host reads LastPathFound /
  // LastPathLen after Update; an empty path means "no route found").
  FLastPathFound := P.Count > 0;
  FLastPathLen := P.Count;
  U.Path.Free;
  U.Path := P;
  U.PathIdx := 0;
end;

procedure TSandboxGame.UpdateUnits(Dt: Single);
var
  I, J: Integer;
  U, E, Best, T: TSbxUnit;
  WP: TPoint;
  DX, DZ, Len, Rng, CD, BestD, D: Single;
  Sep: Single;   // per-kind lateral separation distance
  AX, AZ, MVX, MVZ, MVLen: Single;
  NY: Integer;
  SlopeF: Single;    // uphill speed factor of the slope alignment
  CliffBlk: Boolean; // cliff ahead blocks the move
  TngX, TngZ: Single; // contour-tangent slide at a blocking cliff
  SiloX, SiloY, SiloZ: Integer; // enemy silo anchor of the auto-target
  SlopeF2: Single;   // slope factor of the controlled unit
  Cliff2: Boolean;   // cliff flag of the controlled unit
  { Covered-bore passage helpers: front column of the hull and its dug
    cell while a tank drives through a dug lane. }
  BoreFX, BoreFY, BoreFZ: Integer;
  BoreDug: TSBXDugCell;
begin
  SlopeF2 := 1.0;
  Cliff2 := False;
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying then
      Continue;
    if U.FireCd > 0 then
      U.FireCd := U.FireCd - Dt;
    if U.ChaseT > 0 then
      U.ChaseT := U.ChaseT - Dt;
    if not FHeightValid then
      Continue;

    { A driving tank runs over small trees: wood / plant cells in the hull
      band give way with dust puffs, walls always hold. }
    if (U.Kind = sukTank) and (U.CurSpeed > SBX_TRACK_MIN_SPEED) then
      CrushTreesUnderTank(U);

    // ---- the DIRECTLY CONTROLLED unit only does terrain follow ------------
    // (WASD owns its movement; targeting and path walking stay off so the
    // RTS layer never drags it somewhere while the player steers)
    if I = FControlledUnitIdx then
    begin
      if U.Shudder > 0 then
        U.Shudder := U.Shudder - Dt;
      if U.Kind = sukSoldier then
      begin
        // catling state timers keep running under direct control
        if U.CatT > 0 then
        begin
          U.CatT := U.CatT - Dt;
          if U.CatT <= 0 then
          begin
            U.CatState := Ord(csIdle);
            U.CatT := 0;
          end;
        end;
      end;
      if U.Kind = sukHeli then
      begin
        // heli: no terrain snap - keep the flight altitude of the input
        U.BaseY := Max(1, Round(U.PosY) - 1);
      end
      else
      begin
        U.Rot := SBXQuantRot(U.Angle);
        { FloorAt keeps the tracked floor of a covered dug bore while the
          player steers a controlled unit through it (an active tunnel
          order owns the elevation outright - see the regular branch). }
        if (U.Kind = sukSoldier) and U.DigOrder and (U.DigJob = 2) and (U.PathIdx >= U.Path.Count) then
        begin
          // bore profile owns PosY / BaseY - nothing to follow here
        end
        else
        begin
          NY := FloorAt(Round(U.CX), Round(U.CZ), U.BaseY);
          if NY <> U.BaseY then
          begin
            U.BaseY := NY;
            U.StampDirty := True;
          end;
          U.PosY := U.BaseY;
        end;
        // controlled ground units hug the slope too
        UpdateUnitSlope(U, SlopeF2, Cliff2);
      end;
      Dec(U.Refresh);
      if U.Refresh <= 0 then
      begin
        U.StampDirty := True;
        U.Refresh := 12;
      end;
      if U.StampDirty then
        StampUnit(U);
      Continue;
    end;

    { A catling resting IN COVER (finished hide hole) stays put - it holds
      fire, is never auto-acquired by enemies and does not follow stale
      paths; any NEW order (move / attack / dig) releases it again (the
      Order* methods clear the flag). }
    if U.InCover and (U.Kind = sukSoldier) then
    begin
      U.Rot := SBXQuantRot(U.Angle);
      if U.Shudder > 0 then
        U.Shudder := U.Shudder - Dt;
      if U.StampDirty then
        StampUnit(U);
      Continue;
    end;

    // ---- acquire target + fire --------------------------------------------
    if U.Kind = sukTank then
    begin
      Rng := SBX_TANK_RANGE;
      CD := SBX_TANK_CD;
    end
    else if U.Kind = sukHeli then
    begin
      Rng := SBX_TANK_RANGE + 6.0;  // heli: long-range laser / shells
      CD := SBX_HELI_LASER_CD;
    end
    else
    begin
      Rng := SBX_SOLDIER_RANGE;
      CD := SBX_SOLDIER_CD;
    end;
    Best := nil;
    BestD := 1e9;
    // explicit attack target (Select/Shoot click or right-click order):
    // it always outranks the nearest auto-acquired enemy
    if U.TargetID <> 0 then
    begin
      T := UnitBySerial(U.TargetID);
      if T = nil then
        U.TargetID := 0  // target is gone - back to auto-acquire
      else
      begin
        D := Hypot(T.CX - U.CX, T.CZ - U.CZ);
        if D <= Rng then
        begin
          { Same terrain LOS gate for the explicit attack target: a hunted
            unit behind a ridge is chased (the order stands) but not fired
            at until the terrain clears the ray. Tunnel stealth applies
            too - a hidden target is chased but never fired at until one
            of the shooter's units sees it at a portal. }
          if IsUnitSpottedBySide(T, U.Side) and HasTerrainLineOfSight(U.CX, U.PosY + U.FH * 0.75, U.CZ, T.CX, T.PosY + T.FH * 0.5, T.CZ) then
            Best := T;
          BestD := D;
        end
        else if U.ChaseT <= 0 then
        begin
          // out of range: chase the target and refresh the A* path on the way
          OrderUnit(U, Round(T.CX), Round(T.CZ));
          U.ChaseT := 1.0;
        end;
      end;
    end;
    if Best = nil then
      for J := 0 to FUnits.Count - 1 do
      begin
        E := FUnits[J];
        // covered catlings stay hidden - no auto-acquisition
        if E.Dying or (E.IsEnemy = U.IsEnemy) or E.InCover then
          Continue;
        D := Hypot(E.CX - U.CX, E.CZ - U.CZ);
        if (D < BestD) and (D <= Rng) then
        begin
          { TERRAIN LINE-OF-SIGHT GATE: any column higher than the
            muzzle-to-target ray (ridges, hills, tall walls) rejects the
            acquisition, so a direct-fire unit only ever shoots at targets
            it can actually see - the muzzle sits at PosY + FH * 0.75 and
            the ray ends at the target centre PosY + FH * 0.5, which also
            covers the low-flying helis behind a crest. }
          { TUNNEL STEALTH: a target hidden inside a covered bore is only
            acquired when the shooter's side actually sees it - at a
            portal, face to face. Covered (hide-hole) catlings were never
            auto-acquired; tunnelled ones now follow the same rule. }
          if not IsUnitSpottedBySide(E, U.Side) then
            Continue;
          if HasTerrainLineOfSight(U.CX, U.PosY + U.FH * 0.75, U.CZ, E.CX, E.PosY + E.FH * 0.5, E.CZ) then
          begin
            Best := E;
            BestD := D;
          end;
        end;
      end;
    { Enemy rocket silo: an intact enemy silo inside weapon range draws
      fire like a unit - turret and body turn onto it and the weapon
      shoots at its anchor. }
    if (Best = nil) and SiloIntact(Ord(not U.IsEnemy)) then
    begin
      if SiloPos(Ord(not U.IsEnemy), SiloX, SiloY, SiloZ) then
      begin
        D := Hypot(SiloX + 0.5 - U.CX, SiloZ + 0.5 - U.CZ);
        if D <= Rng then
        begin
          if U.Kind = sukTank then
            U.TurretYaw := ArcTan2(SiloZ + 0.5 - U.CZ, SiloX + 0.5 - U.CX)
          else
            U.DesiredAngle := ArcTan2(SiloZ + 0.5 - U.CZ, SiloX + 0.5 - U.CX);
          if U.FireCd <= 0 then
          begin
            if U.Kind = sukHeli then
            begin
              FireShell(U, SiloX + 0.5, SiloY + 1.0, SiloZ + 0.5);
              U.LaserTX := SiloX + 0.5;
              U.LaserTY := SiloY + 1.0;
              U.LaserTZ := SiloZ + 0.5;
              U.LaserVisTimer := SBX_LASER_TIME;
            end
            else if U.Kind = sukSoldier then
            begin
              U.LaserTX := SiloX + 0.5;
              U.LaserTY := SiloY;
              U.LaserTZ := SiloZ + 0.5;
              U.LaserVisTimer := SBX_LASER_TIME;
              FireShell(U, SiloX + 0.5, SiloY, SiloZ + 0.5);
              U.CatState := Ord(csShoot);
              U.CatT := 0.30;
            end
            else
              FireShell(U, SiloX + 0.5, SiloY, SiloZ + 0.5);
            U.FireCd := CD;
          end;
        end;
      end;
    end;
    if Assigned(Best) then
    begin
      if U.Kind = sukTank then
      begin
        // tank: the HULL keeps its heading, only the TURRET tracks (the
        // renderer reads TurretYaw separately)
        U.TurretYaw := ArcTan2(Best.CZ - U.CZ, Best.CX - U.CX);
        if U.Buried then
        begin
          // BURIED: the tank sits tight - no firing, no driving.
          // It only shudders shortly so the player SEES it is stuck, and
          // catlings digging the sand away free it on the following ticks.
          U.Shudder := 0.35;
          Best := nil;
        end;
      end
      else
      begin
        // catling / heli: steer the whole body towards the target (the
        // smoothed turn runs in the terrain-follow block below)
        U.DesiredAngle := ArcTan2(Best.CZ - U.CZ, Best.CX - U.CX);
      end;
      if U.Kind = sukHeli then
      begin
        // heli: fire the board laser/shell along the nose; RTS mode keeps
        // the nose on the target and the chase input handles the rest
        if U.FireCd <= 0 then
        begin
          FireShell(U, Best.CX, Best.BaseY + Best.FH * 0.5 + 1.0, Best.CZ);
          { The heli board laser keeps a short afterglow - the beam target +
            LaserVisTimer feed the two-stage beam. }
          U.LaserTX := Best.CX;
          U.LaserTY := Best.BaseY + Best.FH * 0.5 + 1.0;
          U.LaserTZ := Best.CZ;
          U.LaserVisTimer := SBX_LASER_TIME;
          U.FireCd := CD;
        end;
      end
      else if (U.Kind = sukSoldier) and (U.FireCd <= 0) then
      begin
        // catling: back-laser shot - a straight beam WITHOUT projectile
        // physics. The beam target feeds the CatState = csShoot animation
        // and the two-stage render beam (afterglow timer).
        U.LaserTX := Best.CX;
        U.LaserTY := Best.BaseY + Best.FH * 0.5;
        U.LaserTZ := Best.CZ;
        U.LaserVisTimer := SBX_LASER_TIME;
        FireShell(U, Best.CX, U.LaserTY, Best.CZ);
        U.CatState := Ord(csShoot);
        U.CatT := 0.30;
        U.FireCd := CD;
      end
      else if (U.Kind = sukTank) and Assigned(Best) and (U.FireCd <= 0) then
      begin
        FireShell(U, Best.CX, Best.BaseY + Best.FH * 0.5, Best.CZ);
        U.FireCd := CD;
      end;
    end;

    // ---- follow the A* path (ground units only) ---------------------------
    // HELI UNITS: they never walk an A* path. UpdateHeliUnits flies
    // them STRAIGHT over trenches, water and sand piles at
    // HeightAt(x, z) + SBX_HELI_HOVER, so the whole path/walk block and the
    // buried check below are skipped for sukHeli.
    // A catling in the acid-hairball WIND-UP holds still for the pose (the
    // 0.35 s pause of UpdateCatlingHairballs) before it spits.
    if (U.Kind <> sukHeli) and (not U.Buried) and (U.PathIdx < U.Path.Count) and not ((U.Kind = sukSoldier) and (U.HairballT > 0)) then
    begin
      WP := U.Path[U.PathIdx];
      DX := WP.X + 0.5 - U.CX;
      DZ := WP.Y + 0.5 - U.CZ;
      Len := Hypot(DX, DZ);
      if Len < 0.7 then
        Inc(U.PathIdx)
      else
      begin
        if not Assigned(Best) then
          U.DesiredAngle := ArcTan2(DZ, DX); // smoothed below
        // ---- soft separation instead of a hard Blocked stop -----------------
        // Each unit keeps moving along its path and only
        // takes a sideways avoidance step away from the nearest neighbour, so
        // crowded columns flow around each other and never deadlock.
        // The avoidance radius is the PER-KIND lateral minimum
        // distance (catling ~2.2 / tank ~3.8 voxels, the larger distance
        // of the pair wins - helis are skipped entirely): units never climb
        // onto or over each other while driving, and no tank ever drives
        // over a catling standing in its path.
        AX := 0;
        AZ := 0;
        for J := 0 to FUnits.Count - 1 do
        begin
          E := FUnits[J];
          if (E = U) or E.Dying or (E.Kind = sukHeli) then
            Continue;
          // lighter units never steer a tank off its position
          if (U.Kind = sukTank) and (E.Kind <> sukTank) then
            Continue;
          Sep := Max(SeparationOf(U), SeparationOf(E));
          if Sep <= 0.01 then
            Continue;
          // one axis offset alone reaching Sep already proves the pair
          // distance does - skip the square root
          if (Abs(E.CX - U.CX) >= Sep) or (Abs(E.CZ - U.CZ) >= Sep) then
            Continue;
          D := Hypot(E.CX - U.CX, E.CZ - U.CZ);
          if D >= Sep then
            Continue;
          if D < 0.001 then
          begin
            // exactly on top of each other: pick a deterministic nudge
            AX := AX + 0.7;
            AZ := AZ + 0.5;
          end
          else
          begin
            // push away from the neighbour, weaker the further apart
            AX := AX + (U.CX - E.CX) / D * (1.0 - D / Sep);
            AZ := AZ + (U.CZ - E.CZ) / D * (1.0 - D / Sep);
          end;
        end;

        // desired step = path direction + avoidance, then move
        MVX := DX / Len + AX * 0.9;
        MVZ := DZ / Len + AZ * 0.9;
        // WEIGHT PRINCIPLE: only catlings (sukSoldier) feel a puff at all -
        // SteamBreathAt is NEVER called for a tank, so tanks keep zero
        // buoyancy / push from steam. The breath is a tiny lateral nudge
        // (<= 0.05 voxels / tick, fading with distance) that can never lift
        // the unit off the ground or hold it in the air.
        if U.Kind = sukSoldier then
        begin
          AX := SteamBreathAt(U.CX, U.CZ);
          if AX > 0.001 then
          begin
            MVX := MVX + (SBXRnd * 2.0 - 1.0) * AX;
            MVZ := MVZ + (SBXRnd * 2.0 - 1.0) * AX;
          end;
        end;
        MVLen := Hypot(MVX, MVZ);
        if MVLen > 0.001 then
        begin
          { Terrain slope alignment: ease the hull onto the sampled ground
            angles, slow the uphill drive and block cliff steps. }
          UpdateUnitSlope(U, SlopeF, CliffBlk);
          { COVERED-BORE PASSAGE: a tank driving inside a dug lane reads
            the terrain ABOVE itself as a cliff (the heightmap only sees
            the surface roof over a covered bore). While the hull sits
            well under the column top the bore profile owns the floor, so
            the cliff block lifts and the tank drives on - a single stray
            diagonal corner voxel one above the floor in front of the hull
            is shovelled aside through FDugCells, keeping the bore
            drivable without wedging the hull. }
          if CliffBlk and (HeightAt(Round(U.CX), Round(U.CZ)) > U.BaseY + SBX_MAX_STEP) then
          begin
            CliffBlk := False;
            BoreFX := Round(U.CX + (MVX / MVLen));
            BoreFZ := Round(U.CZ + (MVZ / MVLen));
            BoreFY := HeightAt(BoreFX, BoreFZ);
            if BoreFY = U.BaseY then
            begin
              BoreDug.X := BoreFX;
              BoreDug.Y := BoreFY;
              BoreDug.Z := BoreFZ;
              FDugCells.Add(BoreDug);
            end;
          end;
          if CliffBlk then
          begin
            { Vertical cliff above the step height: slide sideways along
              the hill contour. The tangent keeps the unit moving at full
              speed along the blocking ridge line, so a ramp crest or a
              terraced slope never pins the tank. }
            TngX := -MVZ / MVLen;
            TngZ := MVX / MVLen;
            { pick the tangent direction that still follows the intended
              travel (positive dot with the desired move vector) }
            if (TngX * MVX + TngZ * MVZ) < 0.0 then
            begin
              TngX := -TngX;
              TngZ := -TngZ;
            end;
            U.CX := U.CX + TngX * U.Speed * SlopeF * Dt;
            U.CZ := U.CZ + TngZ * U.Speed * SlopeF * Dt;
            U.CX := EnsureRange(U.CX, 1.5, FGridW - 2.5);
            U.CZ := EnsureRange(U.CZ, 1.5, FGridZ - 2.5);
          end
          else
          begin
            U.CX := U.CX + (MVX / MVLen) * U.Speed * SlopeF * Dt;
            U.CZ := U.CZ + (MVZ / MVLen) * U.Speed * SlopeF * Dt;
            U.CX := EnsureRange(U.CX, 1.5, FGridW - 2.5);
            U.CZ := EnsureRange(U.CZ, 1.5, FGridZ - 2.5);
          end;
        end
        else
          UpdateUnitSlope(U, SlopeF, CliffBlk);
      end;
    end;

    // ---- terrain follow + restamp -----------------------------------------
    // STEAM IS NEVER GROUND (weight principle): the GPU heightmap excludes
    // every gas voxel (fire / steam), so HeightAt / Walkable / FindPath and
    // this terrain-follow can NEVER report a steam puff as support. Units
    // never stand on steam, never ride it upwards, and BaseY only ever
    // follows real terrain. On top of that:
    //   - Tanks (sukTank) ignore steam COMPLETELY: no buoyancy, no damage,
    //     no push - nothing in the combat code reads steam at all.
    //   - Catlings (sukSoldier) feel at most the tiny sideways breath of
    //     SBX_STEAM_CATLING_NUDGE (<= 0.05 voxels / tick) applied by
    //     SteamBreathAt when our own water charge flashes on hot ground -
    //     never a permanent lift off the ground.
    if U.Kind = sukHeli then
    begin
      // heli: no terrain snap, no burying - UpdateHeliUnits owns the flight
      U.Rot := SBXQuantRot(U.Angle);
      if U.StampDirty then
        StampUnit(U);
      Continue;
    end;
    // BURIED tanks: a buried tank never drives and never follows the
    // terrain - it sits tight until UpdateBuriedTanks clears the flag.
    if U.Buried then
    begin
      if U.Shudder > 0 then
        U.Shudder := U.Shudder - Dt;
      U.Rot := SBXQuantRot(U.Angle);
      if U.StampDirty then
        StampUnit(U);
      Continue;
    end;
    { Catling state timers: dig / shoot / freak-out / vomit animations
      return to idle when their time is up; the dig step itself runs from
      UpdateControlledUnit through TryCatlingDigStep. A STANDING DIG ORDER
      (DigOrder, set by the dig tool orders) re-arms the csDig state every
      tick - while the catling still walks its path the order stays dormant,
      and once the path is exhausted (arrival) the shovel work starts:
      DigJob = 2 runs TryCatlingTunnelStep (lane along the line), everything
      else the regular TryCatlingDigStep hollow (DigJob = 1 sets InCover
      once the SBX_DIG_MAX_STEPS hollow is done). }
    if U.Kind = sukSoldier then
    begin
      if U.CatT > 0 then
      begin
        U.CatT := U.CatT - Dt;
        if U.CatT <= 0 then
        begin
          U.CatState := Ord(csIdle);
          U.CatT := 0;
        end;
      end;
      if U.DigOrder and (U.PathIdx >= U.Path.Count) then
      begin
        if U.DigJob = 2 then
        begin
          { TUNNEL order - carve the clean 3x3 sloped bore along the drag
            line; TryCatlingTunnelStep ends the order ON ITS OWN at the line
            end (DigOrder := False, CatState = csIdle). }
          if U.CatState <> Ord(csDig) then
          begin
            U.CatState := Ord(csDig);
            U.CatT := 0.45;
          end
          else if U.CatT <= 0 then
            U.CatT := 0.45;   // re-arm the dig paws animation
          TryCatlingTunnelStep(U);
        end
        else
        begin
          // arrived (or never had a path): keep shovelling at the spot
          if U.CatState <> Ord(csDig) then
          begin
            U.CatState := Ord(csDig);
            U.CatT := 0.45;
          end
          else if U.CatT <= 0 then
            U.CatT := 0.45;   // re-arm the animation for the next dig step
          { The dig order ends ON ITS OWN after SBX_DIG_MAX_STEPS successful grab
            steps (8 voxels = a small hollow / pit) - the catling stops
            shovelling, returns to idle and rests calmly in its hole. }
          if TryCatlingDigStep(U) and (U.DigStepsDone >= SBX_DIG_MAX_STEPS) then
          begin
            U.DigOrder := False;
            U.CatState := Ord(csIdle);
            U.CatT := 0;
            { A finished HIDE HOLE puts the catling IN COVER - it rests calmly inside
              its hollow (holds fire, hidden from enemy auto-acquisition)
              until a new order. }
            if U.DigJob = 1 then
              U.InCover := True;
          end;
        end;
      end;
    end;
    if U.Shudder > 0 then
      U.Shudder := U.Shudder - Dt;
    { Sub-voxel movement: smooth heading interpolation via SBXDeltaAngle
      instead of jumping between the 4 quantized directions - Rot is only
      refreshed from the smoothed angle for the voxel stamp. Tanks steer
      slower than the nimble catlings. }
    if U.Kind <> sukTank then
      U.Angle := SBXDeltaAngle(U.Angle, U.DesiredAngle, SBX_TURN_RATE * Dt)
    else
      U.Angle := SBXDeltaAngle(U.Angle, U.DesiredAngle, SBX_TURN_RATE * 0.6 * Dt);
    U.Rot := SBXQuantRot(U.Angle);
    { Terrain follow runs through FloorAt (underground floor tracking): a
      unit inside a covered dug bore keeps its tracked floor level instead
      of snapping onto the roof the heightmap reports above it. An ACTIVE
      TUNNEL ORDER suspends the follow entirely - the bore profile owns
      the elevation (TryCatlingTunnelStep rides the catling along the
      bore centre). }
    if (U.Kind = sukSoldier) and U.DigOrder and (U.DigJob = 2) and (U.PathIdx >= U.Path.Count) then
    begin
      // bore profile owns PosY / BaseY - nothing to follow here
    end
    else
    begin
      NY := FloorAt(Round(U.CX), Round(U.CZ), U.BaseY);
      if NY <> U.BaseY then
      begin
        U.BaseY := NY;
        U.StampDirty := True;
      end;
      // sub-voxel rest height: the renderer reads the un-rounded PosY
      U.PosY := U.BaseY;
    end;
    Dec(U.Refresh);
    if U.Refresh <= 0 then
    begin
      U.StampDirty := True;
      U.Refresh := 12;
    end;
    if U.StampDirty then
      StampUnit(U);
  end;
end;

procedure TSandboxGame.UpdateProjectiles(Dt: Single);
var
  I, J, K, GY: Integer;
  GX, GZ: Integer;  // footprint column scan of the ground sample
  P: TSbxProjectile;
  U: TSbxUnit;
  T: TSBXTree;   // tree record of a trunk / crown collision
  Step, Grav: Single;
  Hit, Caught: Boolean;
  VLen, SelfDmg: Single;
  SubN: Integer;   // substep sample count of the sweep

  procedure Detonate;
  var
    R, F: Integer;
    VX, VY, VZ: Integer;
  begin
    case P.Kind of
      pkMortar:
        begin
          R := 4;
          F := 9;
        end;
      pkRocket:
        begin
          R := 4;
          F := 8;
        end;
      pkShell:
        begin
          R := 2;
          F := 7;
        end;
    else
      begin
        R := 3;
        F := 8;
      end; // pkEnemyShell
    end;
    VX := Trunc(EnsureRange(P.X, 1, FGridW - 2));
    VY := Trunc(EnsureRange(P.Y, 1, FGridH - 2));
    VZ := Trunc(EnsureRange(P.Z, 1, FGridZ - 2));
    { Mortar charge selection reads the Payload CAPTURED AT LAUNCH: Blast
      keeps the real powder explosion, any material payload lands as a ball
      of that material instead (with a small forward impulse along the
      flight direction). The acid HAIRBALL of a catling rides the same
      payload channel on its pkShell carrier and splashes here. Switching
      the charge never mutates shells that are already in the air. }
    if P.Payload = SBX_MAT_ACID_ID then
      AcidSplashDamage(VX, VY, VZ)
    else if (P.Kind = pkMortar) and (P.Payload <> 0) then
    begin
      { A material charge lands as its compact ball plus a payload-scaled
        share of the base mortar damage; nitro also keeps the real powder
        explosion. }
      SpawnMaterialBall(P.X, P.Y, P.Z, P.VX, P.VZ, P.Payload);
      case P.Payload of
        SBX_MAT_NITRO:
          begin
            EmitBlast(VX, VY, VZ, R, F);
            DamageAt(VX, VY, VZ, R, F, pkMortar, 1.0, 14.0);
          end;
        SBX_MAT_LAVA:
          DamageAt(VX, VY, VZ, R, F, pkMortar, 0.65, 7.0);
        SBX_MAT_OIL:
          DamageAt(VX, VY, VZ, R, F, pkMortar, 0.35);
        SBX_MAT_SAND:
          DamageAt(VX, VY, VZ, R, F, pkMortar, 0.20);
        SBX_MAT_WATER:
          DamageAt(VX, VY, VZ, R, F, pkMortar, 0.10);
      end;
    end
    else
    begin
      EmitBlast(VX, VY, VZ, R, F);
      if P.Kind = pkMortar then
        DamageAt(VX, VY, VZ, R, F, P.Kind, 1.0, 7.0)
      else
        DamageAt(VX, VY, VZ, R, F, P.Kind);
    end;

    PlayImpactSfx(P.X, P.Y, P.Z, P.Kind = pkMortar, P.Payload, 1.0);
    { A flat dust veil at every projectile impact point (visual only - never
      touches the heightmap or any unit weight). }
    DropDustPuff(P.X, VY + 0.5, P.Z, 2.0 + SBXRnd * 0.8, 1.0 + SBXRnd * 0.5);
  end;

begin
  for I := FProjectiles.Count - 1 downto 0 do
  begin
    P := FProjectiles[I];
    P.Life := P.Life - Dt;
    P.Age := P.Age + Dt;   // launch grace clock
    if P.Life <= 0 then
    begin
      FProjectiles.Delete(I);
      Continue;
    end;
    case P.Kind of
      pkRocket:
        Grav := SBX_GRAV_ROCKET;
      pkShell:
        Grav := SBX_GRAV_SHELL;
    else
      Grav := SBX_GRAV_MORTAR;
    end;
    Hit := False;
    Caught := False;
    { SUBSTEP SAMPLING: the fast shells integrate at most
      SBX_PROJ_SAMPLE_DIST voxels per sample (the substep count derives
      from the real velocity, hard-capped at SBX_PROJ_MAX_SUBSTEPS), so a
      52..58 voxels/s shell always impacts a thin mountain ridge crest
      instead of tunnelling through it between two coarse samples. }
    VLen := Sqrt(Sqr(P.VX) + Sqr(P.VY) + Sqr(P.VZ));
    SubN := Trunc(VLen * Dt / SBX_PROJ_SAMPLE_DIST) + 1;
    if SubN > SBX_PROJ_MAX_SUBSTEPS then
      SubN := SBX_PROJ_MAX_SUBSTEPS;
    Step := Dt / SubN;
    for J := 1 to SubN do
    begin
      P.X := P.X + P.VX * Step;
      P.Y := P.Y + P.VY * Step;
      P.Z := P.Z + P.VZ * Step;
      P.VY := P.VY - Grav * Step;
      { An airborne missile that rises past the grid top keeps flying along
        its ballistic arc: the ceiling is not a detonation wall, the shell
        detonates only on a solid terrain / unit impact or when it descends
        back below ground level. The side walls and the floor stay hard
        bounds - a shell that leaves them is gone for good. }
      if (P.X < 1) or (P.X > FGridW - 2) or (P.Z < 1) or (P.Z > FGridZ - 2) or (P.Y < 1) then
      begin
        { During the launch grace the box walls of the launch area do not
          detonate a mortar either - only the hard world bounds (handled
          above by the same test) end the flight: a shell that leaves the
          grid is gone for good. Ground contacts below are the
          grace-protected ones. }
        Hit := True;
        Break;
      end;
      if P.Y > FGridH - 1 then
      begin
        { Ceiling clearance: the arc apex may crest above the box on
          clamped long-range shots - the flight continues without a
          detonation until the shell descends into the box again. }
        FProjectiles[I] := P;
        Continue;
      end;
      { Ground sample: the tallest column of the Floor..Ceil footprint in
        X and Z (clamped to the grid), so an arcing mortar shell hits the
        TOP of a narrow dam wall instead of sinking inside it through the
        low column beside the crest. }
      GY := 0;
      for GX := Max(0, Floor(P.X)) to Min(FGridW - 1, Ceil(P.X)) do
        for GZ := Max(0, Floor(P.Z)) to Min(FGridZ - 1, Ceil(P.Z)) do
          if HeightAt(GX, GZ) > GY then
            GY := HeightAt(GX, GZ);
      { DIRECT-FIRE RIDGE DETONATION: a straight-flying shell or rocket
        (pkShell / pkRocket) detonates the moment its flight line meets a
        terrain ridge (HeightAt >= P.Y) - no launch grace, the muzzle sits
        above the terrain anyway - so a shot into a hill explodes against
        the crest instead of passing through to a unit behind it. The
        indirect high-arc mortar / AI shells keep the grace rule below. }
      if ((P.Kind = pkShell) or (P.Kind = pkRocket)) and (P.Y <= GY) then
      begin
        Hit := True;
        Break;
      end;
      { LAUNCH GRACE - during the first SBX_MORTAR_GRACE seconds after the
        shot the ground directly at the launch point is ignored, so the
        arcing shell cleanly climbs out of the launcher bed instead of
        detonating in it. Everything afterwards collides as usual (the arc
        still lands exactly on the aimed target). }
      if (P.Age >= SBX_MORTAR_GRACE) and (P.Y <= GY + 0.6) then
      begin
        Hit := True;
        Break;
      end;
      { UNIT HIT TEST runs at EVERY substep sample (never once per tick):
        a 50+ voxels/s shell crosses a whole unit cluster between two 25 Hz
        states, so only the swept samples guarantee the impact. The test
        itself is pure geometry on the live unit list - fog of war never
        gates it (hidden units are hit just the same). The Y band follows
        the sub-voxel PosY, so a high-flying heli is only hit by shells
        that actually reach its altitude. }
      // direct mid-air mortar flak hit on any helicopter hull
      if P.Kind = pkMortar then
        for K := 0 to FUnits.Count - 1 do
        begin
          U := FUnits[K];
          if U.Dying or (U.Kind <> sukHeli) then
            Continue;
          if (Hypot(U.CX - P.X, U.CZ - P.Z) <= 2.4) and (Abs(P.Y - (U.PosY + U.FH * 0.5)) <= 1.8) then
          begin
            Hit := True;
            Break;
          end;
        end;
      if Hit then
        Break;
      // descending mortar shells give nearby catlings a single jump-catch roll
      if (P.Kind = pkMortar) and (P.VY < 0) and (not P.CatchRolled) then
        for K := 0 to FUnits.Count - 1 do
        begin
          U := FUnits[K];
          if U.Dying or (U.Kind <> sukSoldier) or U.Buried or (U.CatchCooldown > 0) then
            Continue;
          if (Hypot(U.CX - P.X, U.CZ - P.Z) <= 3.2) and (P.Y - U.PosY >= 1.0) and (P.Y - U.PosY <= 5.5) then
          begin
            P.CatchRolled := True;
            if SBXRnd < 0.22 then
            begin
              U.CatchCooldown := 4.5;
              U.PosY := U.PosY + 1.1;
              U.CatState := Ord(csFreakOut);
              U.CatT := 0.35;
              if P.Payload = SBX_MAT_NITRO then
                SelfDmg := SBX_DMG_MORTAR * 0.35
              else if P.Payload = SBX_MAT_LAVA then
                SelfDmg := SBX_DMG_MORTAR * 0.25
              else
                SelfDmg := SBX_DMG_MORTAR * 0.12;
              U.HP := Max(0.0, U.HP - SelfDmg);
              SyncAliveFromHP(U);
              if (U.HP <= 0.0) and (not U.Dying) then
                KillUnit(U, 3);
              DropDustPuff(P.X, P.Y, P.Z, 1.5, 0.9);
              Caught := True;
            end;
            Break;
          end;
        end;
      if Caught then
        Break;
      for K := 0 to FUnits.Count - 1 do
      begin
        U := FUnits[K];
        if U.Dying or (U.IsEnemy = P.Enemy) then
          Continue;
        if (Abs(U.CX - P.X) < 3.5) and (Abs(U.CZ - P.Z) < 3.5) and (P.Y > U.PosY - 2) and (P.Y < U.PosY + U.FH + 2) and (Hypot(U.CX - P.X, U.CZ - P.Z) < 2.4) then
        begin
          Hit := True;
          Break;
        end;
      end;
      if Hit then
        Break;

    end;
    if not Hit then
    begin
      { tree voxel collision: shots strike trunk and crown cells at any
        height, so a shell fired into a canopy detonates there instead of
        flying through the leaves. }
      for J := 0 to FTrees.Count - 1 do
      begin
        T := FTrees[J];
        if (Abs(T.X - P.X) < 1.8) and (Abs(T.Z - P.Z) < 1.8) and (P.Y > T.Y - 1.0) and (P.Y < T.Y + T.TrunkH + T.CrownR + 1.5) and (Hypot(T.X - P.X, T.Z - P.Z) < 1.6) then
        begin
          Hit := True;
          Break;
        end;
      end;
    end;
    if Caught then
      FProjectiles.Delete(I)
    else if Hit then
    begin
      Detonate;
      FProjectiles.Delete(I);
    end
    else
      FProjectiles[I] := P;

  end;
end;
{ =============================================================================
  HELICOPTER (flight model lifted from SkiaVoxelComanche: throttle, lerped
  velocity = inertia, lerped nose pitch, rockets alternating left/right)
============================================================================= }

procedure TSandboxGame.UpdateHeli(Dt: Single; const Input: TSbxHeliInput);
var
  CurrentSpeed, TVX, TVZ, TVY, TPitch, NewX, NewY, NewZ, GY: Single;
  P: TSbxProjectile;
  Side: Integer;
begin
  if not FHeli.Alive then
  begin
    FHeli.Respawn := FHeli.Respawn - Dt;
    if FHeli.Respawn <= 0 then
    begin
      // The heli is ALWAYS available: the respawn does not depend on a
      // standing heli pad module - it simply reappears over the player base.
      // CALM RESPAWN: the hover height is derived from the ARENA GROUND LINE
      // (BaseH + 10), never from the live heightmap - a stale / blasted
      // heightmap value can neither destroy it on spawn nor trap it in a
      // respawn loop. BaseY of the base column is flat sand (the preset
      // builds no platforms there), so this is always clear air. The
      // player-side ground line carries the dam terrace height when the
      // player base stands on the reservoir bank.
      FHeli.Alive := True;
      FHeli.HP := FHeli.MaxHP;
      FHeli.X := PlayerBaseX;
      FHeli.Z := SideBaseZ(0);
      FHeli.Y := EnsureRange(SideBaseH(0) + 10, 4, FGridH - 6);
      FHeli.VelX := 0;
      FHeli.VelZ := 0;
      FHeli.VelY := 0;
      FHeli.Throttle := 0.5;
      FHeli.Yaw := 0;
      FHeli.Pitch := 0;
    end;
    Exit;
  end;

  if FHeli.FireCd > 0 then
    FHeli.FireCd := FHeli.FireCd - Dt;

  if Input.ThrottleUp then
    FHeli.Throttle := EnsureRange(FHeli.Throttle + 0.5 * Dt, 0, 1);
  if Input.ThrottleDown then
    FHeli.Throttle := EnsureRange(FHeli.Throttle - 0.5 * Dt, 0, 1);

  if Input.TurnLeft then
    FHeli.Yaw := FHeli.Yaw - SBX_HELI_ROT * Dt;
  if Input.TurnRight then
    FHeli.Yaw := FHeli.Yaw + SBX_HELI_ROT * Dt;
  while FHeli.Yaw < 0 do
    FHeli.Yaw := FHeli.Yaw + 2 * PI;
  while FHeli.Yaw >= 2 * PI do
    FHeli.Yaw := FHeli.Yaw - 2 * PI;

  CurrentSpeed := SBX_HELI_MAXSPEED * FHeli.Throttle;
  TVX := 0;
  TVZ := 0;
  TVY := 0;
  TPitch := 0;
  if Input.Fwd then
  begin
    TVX := Cos(FHeli.Yaw) * CurrentSpeed;
    TVZ := Sin(FHeli.Yaw) * CurrentSpeed;
    TPitch := -0.30;
  end;
  if Input.Back then
  begin
    TVX := -Cos(FHeli.Yaw) * CurrentSpeed * 0.5;
    TVZ := -Sin(FHeli.Yaw) * CurrentSpeed * 0.5;
    TPitch := 0.20;
  end;
  if Input.Up then
    TVY := SBX_HELI_VERT;
  if Input.Down then
    TVY := -SBX_HELI_VERT;

  // Inertia: velocity eases towards the target velocity (Comanche lerp).
  FHeli.VelX := FHeli.VelX + (TVX - FHeli.VelX) * 1.5 * Dt;
  FHeli.VelZ := FHeli.VelZ + (TVZ - FHeli.VelZ) * 1.5 * Dt;
  FHeli.VelY := FHeli.VelY + (TVY - FHeli.VelY) * 2.0 * Dt;
  // The nose pitch eases towards the thrust direction.
  FHeli.Pitch := FHeli.Pitch + (TPitch - FHeli.Pitch) * 3.0 * Dt;

  NewX := FHeli.X + FHeli.VelX * Dt;
  NewZ := FHeli.Z + FHeli.VelZ * Dt;
  NewY := FHeli.Y + FHeli.VelY * Dt;
  NewX := EnsureRange(NewX, 2, FGridW - 3);
  NewZ := EnsureRange(NewZ, 2, FGridZ - 3);

  GY := HeightAt(Round(NewX), Round(NewZ));
  if NewY < GY + 2.0 then
  begin
    // terrain crash: real powder explosion + damage + bounce upwards
    EmitBlast(Round(NewX), Round(Min(NewY, GY + 3)), Round(NewZ), 3, 6);
    DamageAt(Round(NewX), Round(Min(NewY, GY + 3)), Round(NewZ), 3, 6, pkShell);
    FHeli.HP := FHeli.HP - 45;
    if FHeli.HP <= 0 then
    begin
      FHeli.HP := 0;
      FHeli.Alive := False;
      FHeli.Respawn := 5.0;
      EmitBlast(Round(NewX), Round(NewY), Round(NewZ), 5, 9);
      Exit;
    end;
    NewY := GY + 6.0;
    FHeli.VelY := 0;
    FHeli.VelX := FHeli.VelX * 0.3;
    FHeli.VelZ := FHeli.VelZ * 0.3;
  end;
  if NewY > FGridH - 3 then
  begin
    NewY := FGridH - 3;
    FHeli.VelY := 0;
  end;

  FHeli.X := NewX;
  FHeli.Y := NewY;
  FHeli.Z := NewZ;

  // Rockets, alternating between the left and the right pylon.
  if Input.FireRocket and (FHeli.FireCd <= 0) then
  begin
    Side := FHeli.RocketSide;
    FHeli.RocketSide := -FHeli.RocketSide;
    P.Kind := pkRocket;
    P.Enemy := False;
    P.X := FHeli.X + Cos(FHeli.Yaw) * 3.5 + Cos(FHeli.Yaw + PI * 0.5) * Side * 1.8;
    P.Z := FHeli.Z + Sin(FHeli.Yaw) * 3.5 + Sin(FHeli.Yaw + PI * 0.5) * Side * 1.8;
    P.Y := FHeli.Y - 1.0;
    P.VX := Cos(FHeli.Yaw) * 75.0;
    P.VZ := Sin(FHeli.Yaw) * 75.0;
    P.VY := Sin(FHeli.Pitch) * 30.0;
    P.Life := 4.0;
    P.Age := 0;   // grace clock of a fresh rocket starts at 0
    P.Payload := 0;   // rockets keep the warm blast-orange palette
    FProjectiles.Add(P);
    FHeli.FireCd := SBX_HELI_ROCKET_CD;
  end;
end;
{ =============================================================================
  HELI RTS UNITS (sukHeli) - straight flight over any terrain
============================================================================= }

{ Flies every live heli unit towards its current order target (HTX/HTZ,
  set by OrderUnit - helis deliberately receive no A* path). The heli
  flies STRAIGHT over trenches, water and sand piles; its altitude eases
  towards a WIDE NEIGHBOURHOOD AVERAGE of HeightAt + SBX_HELI_HOVER (the
  5x5 columns around the flight spot, plus the current altitude) with a
  slow vertical slew, so single-column spikes (trees, thin crests) never
  snap the flight level and no hard terrain clamp ever jumps. A soft 3D
  separation (SBX_SEP_HELI in XZ + a gentle altitude band offset when two
  helis share their order target) keeps the machines away from each other;
  it can therefore never be buried and never needs a walkable column. }

procedure TSandboxGame.UpdateHeliUnits(Dt: Single);
var
  I, J: Integer;
  U, E: TSbxUnit;
  DX, DZ, Len, Spd, TgtY, NewX, NewZ, NewY: Single;
  SepX, SepZ, SepY: Single;   // accumulated separation push of this heli
  SepD: Single;               // pairwise XZ distance
  SepSameTarget: Boolean;     // pair shares the order target
  K, NX, NZ, AvgN: Integer;   // wide neighbourhood average sampling
begin
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or (U.Kind <> sukHeli) then
      Continue;
    // a DIRECTLY controlled heli flies with WASD only - the RTS
    // flight (target steering, hover ease, separation) must not fight the
    // manual input
    if I = FControlledUnitIdx then
      Continue;
    if (U.HTX >= 0) or (U.HTZ >= 0) then
    begin
      DX := U.HTX - U.CX;
      DZ := U.HTZ - U.CZ;
      Len := Hypot(DX, DZ);
      if Len < 1.2 then
      begin
        U.HTX := -1;         // target reached - hover in place
        U.HTZ := -1;
        U.VelX := 0;
        U.VelZ := 0;
      end
      else
      begin
        // steer smoothly towards the target and fly at cruise speed
        U.DesiredAngle := ArcTan2(DZ, DX);
        U.Angle := SBXDeltaAngle(U.Angle, U.DesiredAngle, SBX_HELI_ROT * 2.0 * Dt);
        Spd := U.Speed;
        U.VelX := U.VelX + (DX / Len * Spd - U.VelX) * 2.0 * Dt;
        U.VelZ := U.VelZ + (DZ / Len * Spd - U.VelZ) * 2.0 * Dt;
        U.Pitch := U.Pitch + (-0.28 - U.Pitch) * 3.0 * Dt; // nose down = speed
      end;
    end
    else
    begin
      // hover in place: ease the velocity to zero, nose levels out - and
      // the heading still steers towards DesiredAngle (attack tracking)
      U.Angle := SBXDeltaAngle(U.Angle, U.DesiredAngle, SBX_HELI_ROT * Dt);
      U.VelX := U.VelX + (0 - U.VelX) * 1.5 * Dt;
      U.VelZ := U.VelZ + (0 - U.VelZ) * 1.5 * Dt;
      U.Pitch := U.Pitch + (0 - U.Pitch) * 3.0 * Dt;
    end;
    { ---- soft 3D separation against every other living heli ----------------
      XZ: a gentle push away from any neighbour closer than SBX_SEP_HELI
      (the push fades linearly with the distance, like the ground units).
      Y: two helis sharing the same order target stagger vertically - the
      lower one descends a little, the upper one climbs a little - so a
      stacked formation slowly fans out into distinct altitude bands
      instead of fighting for one spot. }
    SepX := 0;
    SepZ := 0;
    SepY := 0;
    for J := 0 to FUnits.Count - 1 do
    begin
      if J = I then
        Continue;
      E := FUnits[J];
      if E.Dying or (E.Kind <> sukHeli) then
        Continue;
      // one axis offset alone reaching SBX_SEP_HELI already proves the pair
      // distance does - skip the square root
      if (Abs(E.CX - U.CX) >= SBX_SEP_HELI) or (Abs(E.CZ - U.CZ) >= SBX_SEP_HELI) then
        Continue;
      SepD := Hypot(E.CX - U.CX, E.CZ - U.CZ);
      if SepD >= SBX_SEP_HELI then
        Continue;
      if SepD < 0.001 then
      begin
        // exactly on top of each other: deterministic split direction
        SepX := SepX + 0.7;
        SepZ := SepZ + 0.5;
      end
      else
      begin
        // push away from the neighbour, weaker the further apart
        SepX := SepX + (U.CX - E.CX) / SepD * (1.0 - SepD / SBX_SEP_HELI);
        SepZ := SepZ + (U.CZ - E.CZ) / SepD * (1.0 - SepD / SBX_SEP_HELI);
      end;
      // shared order target (or both hovering over the same column):
      // split the altitude band, strongest while directly stacked
      SepSameTarget := (Abs(E.CX - U.CX) < 2.0) and (Abs(E.CZ - U.CZ) < 2.0);
      if SepSameTarget and (U.PosY <= E.PosY) then
        SepY := SepY - 1.2
      else if SepSameTarget then
        SepY := SepY + 1.2;
    end;
    NewX := EnsureRange(U.CX + (U.VelX + SepX * 1.5) * Dt, 2.0, FGridW - 3.0);
    NewZ := EnsureRange(U.CZ + (U.VelZ + SepZ * 1.5) * Dt, 2.0, FGridZ - 3.0);
    { target altitude: a WIDE NEIGHBOURHOOD AVERAGE of the terrain + hover
      offset over the 5x5 columns around the flight spot, blended with the
      current altitude so single-column spikes (trees, walls, thin crests)
      wash out. The vertical slew rate is deliberately slow (3 voxels/s
      max), so the flight level changes smoothly instead of snapping to a
      terrain spike. }
    AvgN := 0;
    TgtY := 0;
    for K := -2 to 2 do
      for NX := -2 to 2 do
      begin
        TgtY := TgtY + HeightAt(Round(NewX) + NX, Round(NewZ) + K);
        Inc(AvgN);
      end;
    if AvgN > 0 then
      TgtY := TgtY / AvgN + SBX_HELI_HOVER
    else
      TgtY := U.PosY;
    { include the current altitude in the average: the ease moves at most
      SBX_HELI_ALT_SLEW voxels/s towards the blended target }
    TgtY := (TgtY + U.PosY) * 0.5;
    TgtY := EnsureRange(TgtY + SepY * 0.5, 4, FGridH - 6);
    NewY := U.PosY + EnsureRange(TgtY - U.PosY, -SBX_HELI_ALT_SLEW * Dt, SBX_HELI_ALT_SLEW * Dt);
    NewY := EnsureRange(NewY, 4, FGridH - 6);
    U.PosY := NewY;
    U.CX := NewX;
    U.CZ := NewZ;
    U.BaseY := Max(1, Round(NewY) - 1);  // lowest armor layer for the stamp
    U.Rot := SBXQuantRot(U.Angle);
    // terrain never blocks a heli, but the restamp follows the sub-voxel
    // position so the voxel silhouette and the SDF stay in sync
    Dec(U.Refresh);
    if U.Refresh <= 0 then
    begin
      U.StampDirty := True;
      U.Refresh := 12;
    end;
    if U.StampDirty then
      StampUnit(U);
  end;
end;
{ =============================================================================
  BURIED TANKS
============================================================================= }

{ Counts the loose bulk-matter coverage over the tank hull: every column of
  the hull box (CX-2..CX+2 x CZ-2..CZ+2 - covers the 2x3 tub plus the 2x2
  turret in any rotation) whose SURFACE material is bulk matter (sand /
  salt / gunpowder) AND whose terrain top reaches above the hull top
  counts as one covered cell. >= 4 covered cells freeze the tank
  (Buried = True, no extra damage, status "BURIED"); catlings shoveling
  the piles away drop the count below 4 and the tank drives on at once. }

procedure TSandboxGame.UpdateBuriedTanks;
const
  BULK: array[0..2] of Integer = (SBX_MAT_SAND, SBX_MAT_SALT, SBX_MAT_POWDER);
var
  I, X, Z, Q, CXi, CZi, Cnt: Integer;
  U: TSbxUnit;
begin
  if (not FHeightValid) or (not FSurfaceValid) then
    Exit; // no terrain/surface data yet - nobody can be buried
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or (U.Kind <> sukTank) then
      Continue;
    CXi := Round(U.CX);
    CZi := Round(U.CZ);
    Cnt := 0;
    for X := CXi - 2 to CXi + 2 do
    begin
      if (X < 0) or (X >= FGridW) then
        Continue;
      for Z := CZi - 2 to CZi + 2 do
      begin
        if (Z < 0) or (Z >= FGridZ) then
          Continue;
        // covered = bulk surface AND the pile reaches over the hull top
        if HeightAt(X, Z) >= U.BaseY + U.FH - 1 then
        begin
          for Q := 0 to 2 do
            if FSurface[X + FGridW * Z] = BULK[Q] then
            begin
              Inc(Cnt);
              Break;
            end;
        end;
      end;
    end;
    U.BuriedCnt := Cnt;
    if Cnt >= 4 then
    begin
      if not U.Buried then
      begin
        U.Buried := True;
        U.Shudder := 0.35;   // one short rumble so the freeze is visible
      end;
    end
    else
    begin
      // freed: the tank drives on the moment catlings shoveled enough
      // matter off the hull
      U.Buried := False;
    end;
  end;
end;
{ A driving tank clears the tree cells in its hull band (BaseY .. BaseY+3):
  every wood / plant column over the tracks is freed through FDugCells and
  puffs dust, so tanks run over small trees. Wall columns always hold, and
  the canopy above the cleared trunk drops through the falling-plant rule. }

procedure TSandboxGame.CrushTreesUnderTank(U: TSbxUnit);
const
  CRUSH: array[0..1] of Integer = (SBX_MAT_WOOD, SBX_MAT_PLANT);
var
  X, Z, Y, Q, TopY, TI: Integer;
  Dug: TSBXDugCell;
begin
  if (U = nil) or U.Dying or (not FHeightValid) or (not FSurfaceValid) then
    Exit;
  for X := Round(U.CX) - 2 to Round(U.CX) + 2 do
    for Z := Round(U.CZ) - 2 to Round(U.CZ) + 2 do
    begin
      if (X < 1) or (X > FGridW - 2) or (Z < 1) or (Z > FGridZ - 2) then
        Continue;
      for Q := 0 to 1 do
        if FSurface[X + FGridW * Z] = CRUSH[Q] then
        begin
          TopY := HeightAt(X, Z);
          if TopY < U.BaseY then
            Continue;   // tree stands below the tracks
          for Y := U.BaseY to Min(TopY, U.BaseY + 3) do
          begin
            Dug.X := X;
            Dug.Y := Y;
            Dug.Z := Z;
            FDugCells.Add(Dug);
          end;
          { A crushed trunk anchor also removes the soft SDF crown above
            it (the falling-plant rule collapses the voxel canopy). }
          TI := TreeAt(X, Z);
          if TI >= 0 then
            FTrees.Delete(TI);
          DropDustPuff(X + 0.5, U.BaseY + 1.2, Z + 0.5, 1.6 + SBXRnd, 0.9 + SBXRnd * 0.5);
          { Rate limit: the crush loop runs over every crushed cell of every
            tank every tick, so the crunch effect replays at most once per
            SBX_SFX_MIN_GAP seconds instead of stacking overlapping voices. }
          if Assigned(FAudio) and (FGameTime - FLastCrunchTime >= SBX_SFX_MIN_GAP) then
          begin
            FLastCrunchTime := FGameTime;
            { tree-crunch one-shot at the crushed trunk (distance + pan) }
            PlaySfx3D(FSfxDir + '51 - Crunch 5.wav', X + 0.5, U.BaseY + 1.0, Z + 0.5, 0.65);
          end;

          Break;
        end;
    end;
end;
{ LATERAL XZ SEPARATION of all living ground units - the standing
  companion of the avoidance steering in UpdateUnits. Every unit that sits
  closer than the per-kind minimum distance (catling ~2.2 / tank ~3.8
  voxels, the larger of the pair wins; helis exempt - they fly) receives a
  small push DIRECTLY away from the overlapping neighbour, clamped to the
  field. Two units ordered onto the same column therefore ease apart
  instead of climbing onto each other, and a fresh spawn that slipped
  through the spiral search still slides free on the next ticks. The push
  is deliberately gentle (<= 1.2 voxels/s per neighbour pair) so parked
  formations only breathe, never jitter. The unit Y is NEVER taken from
  another unit - the terrain follow in UpdateUnits exclusively reads the
  real terrain heightmap (which excludes unit voxels), so stacking is
  structurally impossible. }

procedure TSandboxGame.UpdateUnitSeparation;
const
  SEPARATION_SPEED = 1.2;   // voxels/s push per overlapping neighbour
var
  I, J, K: Integer;
  U, E, DigU: TSbxUnit;
  Sep, D, PushX, PushZ, Len, Weight: Single;
  DigLocked: Boolean;
begin
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or (U.Kind = sukHeli) or (I = FControlledUnitIdx) then
      Continue;   // flyers hold no lateral box; WASD outranks the push
    if (U.Kind = sukTank) and U.Buried then
      Continue;   // buried tanks stay anchored in place
    if U.Kind = sukTank then
    begin
      DigLocked := False;
      for K := 0 to FUnits.Count - 1 do
      begin
        DigU := FUnits[K];
        if DigU.Dying or (DigU.Kind <> sukSoldier) then
          Continue;
        if (DigU.DigOrder or (DigU.CatState = Ord(csDig))) and (Hypot(DigU.CX - U.CX, DigU.CZ - U.CZ) <= 8.0) then
        begin
          DigLocked := True;
          Break;
        end;
      end;
      if DigLocked then
        Continue;   // keep tank pinned while a catling approaches or digs it free
    end;
    PushX := 0;
    PushZ := 0;
    for J := 0 to FUnits.Count - 1 do
    begin
      if J = I then
        Continue;
      E := FUnits[J];
      if E.Dying or (E.Kind = sukHeli) then
        Continue;
      // lighter units never shove a tank
      if (U.Kind = sukTank) and (E.Kind <> sukTank) then
        Continue;
      Sep := Max(SeparationOf(U), SeparationOf(E));
      if Sep <= 0.01 then
        Continue;
      // one axis offset alone reaching Sep already proves the pair
      // distance does - skip the square root
      if (Abs(E.CX - U.CX) >= Sep) or (Abs(E.CZ - U.CZ) >= Sep) then
        Continue;
      D := Hypot(E.CX - U.CX, E.CZ - U.CZ);
      if D >= Sep then
        Continue;
      // lighter units absorb the full push when overlapping a tank
      if (U.Kind <> sukTank) and (E.Kind = sukTank) then
        Weight := 2.0
      else
        Weight := 1.0;
      if D < 0.001 then
      begin
        // exactly on top of each other: deterministic split direction
        PushX := PushX + 0.7 * Weight;
        PushZ := PushZ + 0.5 * Weight;
      end
      else
      begin
        PushX := PushX + (U.CX - E.CX) / D * (1.0 - D / Sep) * Weight;
        PushZ := PushZ + (U.CZ - E.CZ) / D * (1.0 - D / Sep) * Weight;
      end;
    end;
    Len := Hypot(PushX, PushZ);
    if Len > 0.001 then
    begin
      U.CX := EnsureRange(U.CX + (PushX / Len) * SEPARATION_SPEED * 0.04, 1.5, FGridW - 2.5);
      U.CZ := EnsureRange(U.CZ + (PushZ / Len) * SEPARATION_SPEED * 0.04, 1.5, FGridZ - 2.5);
      U.StampDirty := True;   // the internal collision footprint follows
    end;
  end;
end;

{ =============================================================================
  CATLING 1:1 DIG
============================================================================= }

{ One dig step of a catling: a rounded bowl-shaped pit (circular radial
  footprint with a gently sloped stepped rim) is carved in front, or a
  covering cell over a nearby friendly buried tank is freed. The dug
  cells are simply REMOVED through FDugCells (the host frees them with
  air paint commands) - nothing is deposited behind the digger, so
  digging carves clean holes without piling spoil heaps. Wood digs
  slower (every 2nd step fails). Returns True when a voxel was actually
  grabbed and increments U.DigStepsDone - the dig callers end the order
  on their own once the counter reaches SBX_DIG_MAX_STEPS (small hollow,
  then rest). }

function TSandboxGame.TryCatlingDigStep(U: TSbxUnit): Boolean;
var
  FwdX, FwdZ: Single;
  FX, FY, FZ, LX, LY, LZ, K, Tries: Integer;
  Dug: TSBXDugCell;
  DigMat: Integer;
  BT, T: TSbxUnit;
  BD, BestD: Single;
  BX, BZ, BestY, BestMat: Integer;
  { Buried-tank shovel state: cells cleared this step + walk column. }
  Cleared, YY: Integer;
  { Bowl carve state: freed cell count, ring cell coordinates, rim level. }
  BowlN, RX, RY, RZ, RimY: Integer;
begin
  Result := False;   // nothing grabbed until the very last deposit succeeds
  if (U = nil) or (U.Dying) or (U.Kind <> sukSoldier) then
    Exit;
  if (not FHeightValid) or (not FSurfaceValid) then
    Exit; // no terrain data - nothing to dig
  Dec(U.DigTimer);
  if U.DigTimer > 0 then
    Exit;
  U.DigTimer := SBX_DIG_INTERVAL_MIN + Trunc(SBXRnd * (SBX_DIG_INTERVAL_MAX - SBX_DIG_INTERVAL_MIN + 1));
  FwdX := Cos(U.Angle);
  FwdZ := Sin(U.Angle);
  { A friendly buried tank within 5 voxels owns the shovel: the catling
    faces the tank and clears the covering cells of its footprint one per
    step until the tank drives again. }
  BT := nil;
  BestD := 5.0;
  for K := 0 to FUnits.Count - 1 do
  begin
    T := FUnits[K];
    if (T = U) or T.Dying or T.IsEnemy or (T.Kind <> sukTank) or (not T.Buried) then
      Continue;
    BD := Hypot(T.CX - U.CX, T.CZ - U.CZ);
    if BD < BestD then
    begin
      BestD := BD;
      BT := T;
    end;
  end;
  if BT <> nil then
  begin
    U.DesiredAngle := ArcTan2(BT.CZ - U.CZ, BT.CX - U.CX);
    // shovel the highest diggable covering column over the hull box
    LX := -1;
    BestY := 0;
    BestMat := 0;
    for BX := Round(BT.CX) - 2 to Round(BT.CX) + 2 do
      for BZ := Round(BT.CZ) - 2 to Round(BT.CZ) + 2 do
      begin
        if (BX < 1) or (BX > FGridW - 2) or (BZ < 1) or (BZ > FGridZ - 2) then
          Continue;
        LY := HeightAt(BX, BZ);
        if (LY < BT.BaseY + BT.FH - 1) or (LY >= FGridH - 1) then
          Continue;   // column does not cover the hull
        DigMat := 0;
        if FSurface[BX + FGridW * BZ] = SBX_MAT_SAND then
          DigMat := SBX_MAT_SAND
        else if FSurface[BX + FGridW * BZ] = SBX_MAT_SALT then
          DigMat := SBX_MAT_SALT
        else if FSurface[BX + FGridW * BZ] = SBX_MAT_POWDER then
          DigMat := SBX_MAT_POWDER
        else if FSurface[BX + FGridW * BZ] = SBX_MAT_SOIL then
          DigMat := SBX_MAT_SOIL
        else if FSurface[BX + FGridW * BZ] = SBX_MAT_PLANT then
          DigMat := SBX_MAT_PLANT
        else if FSurface[BX + FGridW * BZ] = SBX_MAT_WOOD then
          DigMat := SBX_MAT_WOOD;
        if (DigMat <> 0) and (LY > BestY) then
        begin
          BestY := LY;
          LX := BX;
          LZ := BZ;
          BestMat := DigMat;
        end;
      end;
    if BestMat = SBX_MAT_WOOD then
    begin
      if (FTick and 1) = 0 then
        Exit;   // wood cover resists every second dig interval
    end;
    if BestMat <> 0 then
    begin
      { Free up to SIX covering cells of the picked column in one step -
        from the column top down towards the hull - so a buried tank
        uncovers reliably and fast instead of one voxel per burst. The
        dig stops above the tank's floor cell, so the ground under the
        hull is never lowered. The host erases the voxels outright, no
        spoil is deposited anywhere. }
      Cleared := 0;
      YY := BestY;
      while (Cleared < 6) and (YY > BT.BaseY) do
      begin
        Dug.X := LX;
        Dug.Y := YY;
        Dug.Z := LZ;
        FDugCells.Add(Dug);
        Inc(Cleared);
        Dec(YY);
      end;
      { One SUCCESSFUL grab step done - the caller ends the dig order on
        its own once DigStepsDone reaches SBX_DIG_MAX_STEPS. }
      Inc(U.DigStepsDone);
      { A small flat dust veil at the dig face (visual only). }
      DropDustPuff(LX + 0.5, BestY + 0.8, LZ + 0.5, 1.2, 0.9 + SBXRnd * 0.5);
      Result := True;
      Exit;
    end;
    { cover undiggable or already shoveled away: the freed hull sits in
      its crater - the catling switches to TOWING it out toward open
      ground (TowFreedTank refreshes the dig burst budget itself) }
    if TowFreedTank(U, BT) then
    begin
      Result := True;
      Exit;
    end;
    // no exit cell in reach: the regular front dig continues
  end;
  { Only an ACTIVELY BURIED tank owns the shovel (the search above picks
    exactly those): once its covering columns are cleared the towing pass
    pulls the freed hull out of its crater. A free-standing tank never
    diverts a nearby dig - the regular front dig keeps working right
    next to it. }
  // forward dig candidates (Fwd*2, BaseY-1), (Fwd*2, BaseY-2), (Fwd*1, -2):
  // a column counts as diggable when its surface is loose bulk (sand/salt/
  // gunpowder/soil/plant; wood only every 2nd attempt) and its top sits at
  // or above the dig level - the heightmap says the matter is really there.
  Tries := 0;
  DigMat := 0;
  FX := 0;
  FY := 0;
  FZ := 0;
  while (Tries < 3) and (DigMat = 0) do
  begin
    case Tries of
      0:
        begin
          LX := Round(U.CX + FwdX * 2.0);
          LY := U.BaseY - 1;
          LZ := Round(U.CZ + FwdZ * 2.0);
        end;
      1:
        begin
          LX := Round(U.CX + FwdX * 2.0);
          LY := U.BaseY - 2;
          LZ := Round(U.CZ + FwdZ * 2.0);
        end;
    else
      begin
        LX := Round(U.CX + FwdX * 1.0);
        LY := U.BaseY - 2;
        LZ := Round(U.CZ + FwdZ * 1.0);
      end;
    end;
    Inc(Tries);
    if (LX < 1) or (LX > FGridW - 2) or (LY < 0) or (LY >= FGridH - 1) or (LZ < 1) or (LZ > FGridZ - 2) then
      Continue;
    if HeightAt(LX, LZ) < LY then
      Continue;   // nothing left to dig at this depth
    if FSurface[LX + FGridW * LZ] = SBX_MAT_SAND then
      DigMat := SBX_MAT_SAND
    else if FSurface[LX + FGridW * LZ] = SBX_MAT_SALT then
      DigMat := SBX_MAT_SALT
    else if FSurface[LX + FGridW * LZ] = SBX_MAT_POWDER then
      DigMat := SBX_MAT_POWDER
    else if FSurface[LX + FGridW * LZ] = SBX_MAT_SOIL then
      DigMat := SBX_MAT_SOIL
    else if FSurface[LX + FGridW * LZ] = SBX_MAT_PLANT then
      DigMat := SBX_MAT_PLANT
    else if FSurface[LX + FGridW * LZ] = SBX_MAT_WOOD then
      DigMat := SBX_MAT_WOOD;
    if DigMat <> 0 then
    begin
      FX := LX;
      FY := LY;
      FZ := LZ;
    end;
  end;
  if DigMat = 0 then
    Exit;
  if (DigMat = SBX_MAT_WOOD) and ((FTick and 1) = 0) then
    Exit; // wood resists: only every second dig interval bites
  { ---- carve a rounded BOWL-SHAPED PIT around the picked cell: a circular
    radial footprint where every column whose surface still stands above
    the gently stepped rim (rim level = pick depth + one step per ring
    radius) loses its top cell, so the hole widens into a sloped basin
    instead of a narrow vertical trench. The freed cells are simply
    deleted - no spoil is piled anywhere. }
  BowlN := 0;
  for BX := -2 to 2 do
    for BZ := -2 to 2 do
    begin
      if (BX * BX + BZ * BZ) > 5 then
        Continue;   // circular radial footprint, radius ~2.2
      RX := FX + BX;
      RZ := FZ + BZ;
      if (RX < 1) or (RX > FGridW - 2) or (RZ < 1) or (RZ > FGridZ - 2) then
        Continue;
      RimY := FY + Max(Abs(BX), Abs(BZ));   // stepped rim rises outwards
      RY := HeightAt(RX, RZ);
      if (RY > RimY) and (RY < FGridH - 1) then
      begin
        Dug.X := RX;
        Dug.Y := RY;
        Dug.Z := RZ;
        FDugCells.Add(Dug);
        Inc(BowlN);
      end;
    end;
  if BowlN = 0 then
    Exit;   // nothing freed - keep the mass in place
  { One SUCCESSFUL grab step done - the caller ends the dig order on its own
    once DigStepsDone reaches SBX_DIG_MAX_STEPS. }
  Inc(U.DigStepsDone);
  { A small flat dust veil at the dig face (visual only). }
  DropDustPuff(FX + 0.5, FY + 0.8, FZ + 0.5, 1.6, 0.9 + SBXRnd * 0.5);
  Result := True;
end;
{ TOWING PASS of a rescuing catling: the freed hull of a friendly tank sits
  in the blast crater it was buried in (the rim towers above its step
  height, so it can neither drive out nor re-level itself). The catling
  pulls the tank outward toward the nearest open dry cell within 4..6
  voxels, re-seats it onto FloorAt of the towed position, aligns the hull
  with the pull direction, relaxes pitch / roll onto the local floor
  slope (and back to level on flat ground) and shovels single stray rim
  voxels in front of the hull aside through FDugCells. Each successful tow
  step refreshes the dig burst budget so the rescue order runs until the
  tank stands on open ground. }

function TSandboxGame.TowFreedTank(Cat, Tank: TSbxUnit): Boolean;
var
  K, Ring: Integer;
  Ang: Single;
  BestX, BestZ: Integer;
  BestD, D, DX, DZ, Len: Single;
  NX, NZ: Single;
  RimY, FY: Integer;
  FwdX, FwdZ, RgtX, RgtZ: Single;
  HA, HB, HL, HR, TPitch, TRoll: Single;
  AX, AZ, BX, BZ, LX, LZ, RX, RZ: Integer;
  Dug: TSBXDugCell;
begin
  Result := False;
  if (Cat = nil) or (Tank = nil) or Cat.Dying or Tank.Dying then
    Exit;
  { The tow target is a friendly tank that WAS buried and whose covering
    columns are cleared: the Buried flag itself may still be set for this
    tick (UpdateBuriedTanks clears it on the next count), so only the
    kind / team gate here - the crater test below rejects every hull
    that can drive out on its own. }
  if (Tank.Kind <> sukTank) or Tank.IsEnemy then
    Exit;
  if (not FHeightValid) or (not FSurfaceValid) then
    Exit;
  { crater test: the tallest rim column around the hull towers above the
    tank's step height, so the tank cannot drive out on its own }
  RimY := 0;
  for AX := -3 to 3 do
    for AZ := -3 to 3 do
    begin
      if (Abs(AX) < 2) and (Abs(AZ) < 2) then
        Continue;   // skip the hull box itself
      FY := HeightAt(Round(Tank.CX) + AX, Round(Tank.CZ) + AZ);
      if FY > RimY then
        RimY := FY;
    end;
  if RimY - (Tank.BaseY - 1) <= SBX_MAX_STEP then
    Exit;   // no blocking rim - the tank drives out on its own
  { nearest open dry cell within 4..6 voxels of the hull: walkable real
    ground, no water surface, and a grade the tank can actually reach }
  BestD := 1e9;
  BestX := -1;
  BestZ := -1;
  for Ring := 4 to 6 do
    for K := 0 to 15 do
    begin
      Ang := K * PI / 8.0;
      NX := Tank.CX + Cos(Ang) * Ring;
      NZ := Tank.CZ + Sin(Ang) * Ring;
      BX := Round(NX);
      BZ := Round(NZ);
      if (BX < 2) or (BX > FGridW - 3) or (BZ < 2) or (BZ > FGridZ - 3) then
        Continue;
      if (not Walkable(BX, BZ)) or (FSurface[BX + FGridW * BZ] = SBX_MAT_WATER) then
        Continue;
      if Abs(HeightAt(BX, BZ) - (Tank.BaseY - 1)) > SBX_MAX_STEP + 2 then
        Continue;   // grade unreachable from the crater floor
      D := Hypot(BX + 0.5 - Tank.CX, BZ + 0.5 - Tank.CZ);
      if D < BestD then
      begin
        BestD := D;
        BestX := BX;
        BestZ := BZ;
      end;
    end;
  if BestX < 0 then
    Exit;   // no exit cell in reach - nothing to tow towards
  { pull direction towards the exit cell }
  DX := BestX + 0.5 - Tank.CX;
  DZ := BestZ + 0.5 - Tank.CZ;
  Len := Max(Hypot(DX, DZ), 0.001);
  DX := DX / Len;
  DZ := DZ / Len;
  { pull the hull a little outward and re-seat it onto the tracked floor }
  Tank.CX := EnsureRange(Tank.CX + DX * 0.6, 1.5, FGridW - 2.5);
  Tank.CZ := EnsureRange(Tank.CZ + DZ * 0.6, 1.5, FGridZ - 2.5);
  Tank.BaseY := FloorAt(Round(Tank.CX), Round(Tank.CZ), Tank.PosY);
  Tank.PosY := Tank.BaseY;
  Tank.StampDirty := True;
  { the hull faces the pull direction }
  Tank.Angle := ArcTan2(DZ, DX);
  Tank.DesiredAngle := Tank.Angle;
  Tank.Rot := SBXQuantRot(Tank.Angle);
  { relax pitch / roll onto the local floor slope; flat ground eases back
    to level (the same sampling as UpdateUnitSlope, written directly) }
  FwdX := DX;
  FwdZ := DZ;
  RgtX := FwdZ;
  RgtZ := -FwdX;
  AX := Round(Tank.CX + FwdX * SBX_SLOPE_AHEAD);
  AZ := Round(Tank.CZ + FwdZ * SBX_SLOPE_AHEAD);
  BX := Round(Tank.CX - FwdX * SBX_SLOPE_AHEAD);
  BZ := Round(Tank.CZ - FwdZ * SBX_SLOPE_AHEAD);
  LX := Round(Tank.CX - RgtX * SBX_SLOPE_AHEAD);
  LZ := Round(Tank.CZ - RgtZ * SBX_SLOPE_AHEAD);
  RX := Round(Tank.CX + RgtX * SBX_SLOPE_AHEAD);
  RZ := Round(Tank.CZ + RgtZ * SBX_SLOPE_AHEAD);
  HA := HeightAt(AX, AZ);
  HB := HeightAt(BX, BZ);
  HL := HeightAt(LX, LZ);
  HR := HeightAt(RX, RZ);
  if (HA = HB) and (HL = HR) then
  begin
    TPitch := 0.0;
    TRoll := 0.0;
  end
  else
  begin
    TPitch := EnsureRange(ArcTan(-(HA - HB) / (2.0 * SBX_SLOPE_AHEAD)), -SBX_SLOPE_MAX_ANG, SBX_SLOPE_MAX_ANG);
    TRoll := EnsureRange(ArcTan((HL - HR) / (2.0 * SBX_SLOPE_AHEAD)), -SBX_SLOPE_MAX_ANG, SBX_SLOPE_MAX_ANG);
  end;
  Tank.Pitch2 := Tank.Pitch2 + (TPitch - Tank.Pitch2) * 0.35;
  Tank.Roll2 := Tank.Roll2 + (TRoll - Tank.Roll2) * 0.35;
  { shovel single stray rim voxels in front of the hull aside }
  BX := Round(Tank.CX + DX * 2.0);
  BZ := Round(Tank.CZ + DZ * 2.0);
  FY := HeightAt(BX, BZ);
  if (FY = Tank.BaseY) or (FY = Tank.BaseY + 1) then
  begin
    Dug.X := BX;
    Dug.Y := FY;
    Dug.Z := BZ;
    FDugCells.Add(Dug);
  end;
  { the catling braces against the hull and keeps pulling }
  Cat.DesiredAngle := ArcTan2(Tank.CZ - Cat.CZ, Tank.CX - Cat.CX);
  DropDustPuff(Tank.CX, Tank.BaseY + 0.8, Tank.CZ, 1.4, 0.9 + SBXRnd * 0.5);
  { a tow step refreshes the dig burst budget so the rescue order keeps
    running until the tank stands on open ground }
  Cat.DigStepsDone := 0;
  Result := True;
end;
{ One TUNNEL dig step of a catling - the clean 3x3 sloped bore. The drag
  line from (DigStartX/Z at surface height DigStartY) to (DigEndX/Z at
  DigEndY) is parameterized by t in 0..1 over the horizontal length L:
    - the floor sits TargetDepth (5.0) below the lower of the two surface
      heights, clamped to Y >= 2.0;
    - RampFrac (clamped to 0.18..0.35) of the line blends the bore centre
      down from the start surface to the floor, the middle holds the
      floor, and the last RampFrac blends back up to the end surface;
    - every step carves the 3x3 cross-section of the bore (the three
      columns perpendicular to the drag vector, three cells tall from
      Round(CenterY) upward) strictly through FDugCells - the host frees
      exactly these cells with air paint commands, no wall shoring is
      written and no spoil lands anywhere;
    - the catling itself advances along (PathX(t), CenterY, PathZ(t)) - it
      rides the bore centre and never snaps onto the roof the heightmap
      reports above a covered section (the terrain follow is suspended
      while the order runs, see UpdateUnits);
  the order ends ON ITS OWN once t >= 1.0 (DigOrder := False, CatState =
  csIdle) or when an undiggable wall column crosses the open ramp. }

function TSandboxGame.TryCatlingTunnelStep(U: TSbxUnit): Boolean;
const
  TargetDepth = 5.0;   // bore floor depth below the lower drag surface
var
  DX, DZ, Len, FwdX, FwdZ, PerpX, PerpZ: Single;
  T, NewT, CenterY, RampFrac, FloorY, AdvT: Single;
  PathX, PathZ: Single;
  { Carve loop state: perpendicular float position, the portal / bore
    spans and the filled cell walk. }
  FX, FZ: Single;
  BX, BZ, Q, QMin, QMax, CYi, SY, YTop: Integer;
  Blocked: Boolean;
  Dug: TSBXDugCell;
  { Bore centre height at parameter T: ramp down from the start surface,
    hold the floor, ramp back up to the end surface. }

  function BoreCenterY(AT: Single): Single;
  begin
    if AT < RampFrac then
      Result := U.DigStartY + (FloorY - U.DigStartY) * (AT / RampFrac)
    else if AT > 1.0 - RampFrac then
      Result := FloorY + (U.DigEndY - FloorY) * ((AT - (1.0 - RampFrac)) / RampFrac)
    else
      Result := FloorY;
  end;

begin
  Result := False;
  if (U = nil) or U.Dying or (U.Kind <> sukSoldier) then
    Exit;
  if (not FHeightValid) or (not FSurfaceValid) then
    Exit; // no terrain data - nothing to dig
  // drag line: horizontal extent, forward and perpendicular unit vectors
  DX := U.DigEndX - U.DigStartX;
  DZ := U.DigEndZ - U.DigStartZ;
  Len := Max(Hypot(DX, DZ), 0.001);
  FwdX := DX / Len;
  FwdZ := DZ / Len;
  PerpX := -FwdZ;
  PerpZ := FwdX;
  { bore profile: floor depth and the ramp share of the line }
  FloorY := Max(2.0, Min(U.DigStartY, U.DigEndY) - TargetDepth);
  RampFrac := EnsureRange(6.0 / Max(Len, 12.0), 0.18, 0.35);
  AdvT := 1.0 / Len;   // one voxel of horizontal advance per step
  U.DesiredAngle := ArcTan2(DZ, DX);
  { current line parameter: the projection of the catling onto the drag
    line, clamped to 0..1 }
  T := EnsureRange(((U.CX - U.DigStartX) * DX + (U.CZ - U.DigStartZ) * DZ) / (Len * Len), 0.0, 1.0);
  // reached the line end -> the tunnel order ends ON ITS OWN
  if T >= 1.0 - AdvT * 0.5 then
  begin
    U.DigOrder := False;
    U.CatState := Ord(csIdle);
    U.CatT := 0;
    Exit;
  end;
  Dec(U.DigTimer);
  if U.DigTimer > 0 then
    Exit;
  U.DigTimer := SBX_DIG_INTERVAL_MIN + Trunc(SBXRnd * (SBX_DIG_INTERVAL_MAX - SBX_DIG_INTERVAL_MIN + 1));
  { Carve the bore cross-section at the current head position. The middle
    section keeps the 3-wide x 3-tall profile (perpendicular -1..+1,
    CYi .. CYi + 2); the ENTRY and EXIT ramps open a wider, taller portal
    (perpendicular -2..+2, CYi .. CYi + 3) so the mouth cuts cleanly
    through the slope instead of leaving a pinhole. Every perpendicular
    column is placed in FLOAT space and filled across its Floor..Ceil
    span in both axes, so diagonal bore angles never leave single solid
    teeth blocking the opening. A wall column whose top reaches into the
    bore band ends the order for good. }
  CenterY := BoreCenterY(T);
  CYi := Round(CenterY);
  PathX := U.DigStartX + DX * T;
  PathZ := U.DigStartZ + DZ * T;
  if (T < RampFrac) or (T > 1.0 - RampFrac) then
  begin
    QMin := -2;          // ramp portal: 5 perpendicular columns ...
    QMax := 2;
    YTop := CYi + 3;     // ... and four cells of head room
  end
  else
  begin
    QMin := -1;          // covered bore: the regular 3x3 profile
    QMax := 1;
    YTop := CYi + 2;
  end;
  Blocked := False;
  for Q := QMin to QMax do
  begin
    FX := PathX + PerpX * Q;
    FZ := PathZ + PerpZ * Q;
    for BX := Floor(FX) to Ceil(FX) do
      for BZ := Floor(FZ) to Ceil(FZ) do
      begin
        if (BX < 1) or (BX > FGridW - 2) or (BZ < 1) or (BZ > FGridZ - 2) then
          Continue;
        { undiggable wall crossing the bore band ends the order (the
          covered middle section reads the surface far above the band and
          never triggers this - only the open ramp can hit a wall) }
        if (FSurface[BX + FGridW * BZ] = SBX_MAT_WALL) and (HeightAt(BX, BZ) >= CYi) and (HeightAt(BX, BZ) <= YTop) then
        begin
          Blocked := True;
          Break;
        end;
        for SY := Max(1, CYi) to Min(FGridH - 2, YTop) do
        begin
          Dug.X := BX;
          Dug.Y := SY;
          Dug.Z := BZ;
          FDugCells.Add(Dug);
        end;
      end;
    if Blocked then
      Break;
  end;
  if Blocked then
  begin
    U.DigOrder := False;
    U.CatState := Ord(csIdle);
    U.CatT := 0;
    Exit;
  end;
  { advance the catling along the drag line - it rides the bore centre
    (never the roof): position, floor level and heading all follow the
    profile at the NEW parameter }
  NewT := Min(T + AdvT, 1.0);
  CenterY := BoreCenterY(NewT);
  U.CX := EnsureRange(U.DigStartX + DX * NewT, 1.5, FGridW - 2.5);
  U.CZ := EnsureRange(U.DigStartZ + DZ * NewT, 1.5, FGridZ - 2.5);
  U.BaseY := Max(1, Round(CenterY));
  U.PosY := CenterY;
  U.StampDirty := True;
  Inc(U.DigStepsDone);
  { A small flat dust veil at the dig face. }
  DropDustPuff(U.CX + FwdX * 1.0, CenterY + 1.2, U.CZ + FwdZ * 1.0, 1.2, 0.9 + SBXRnd * 0.5);
  Result := True;
end;
{ =============================================================================
  UNIFIED DIRECT CONTROL
============================================================================= }

{ Drives the directly controlled unit (FControlledUnitIdx) with ONE input
  record, whatever its kind is. Called every tick from Update BEFORE the
  regular UpdateUnits (so the controlled unit keeps its own handling and
  never fights the RTS layer for the same fields):
    - Catling: WASD walk with the smooth DeltaAngle turn, LMB = back laser
      (straight beam via FireShell + csShoot state), RMB / E = 1:1 dig
      (TryCatlingDigStep every few ticks, csDig paws animation), Q =
      freak-out / vomit (csFreakOut / csVomit states).
    - Tank: W/S drive the hull, A/D turn it (slower than a catling), the
      mouse feeds TurretYaw directly; LMB fires the cannon UNLESS the tank
      is Buried - then it only shudders shortly.
    - Heli: WASD fly, Q/E descend / climb - the altitude stays exactly at
      the level the player sets (no terrain-follow lift), LMB = board
      laser / rocket salvo at the 3D mouse target. The nose follows the
      steering (Pitch lerps with speed).
  The frame Dt is clamped to <= 0.05 s by the caller, so a hitch can never
  teleport the unit across the field. }

procedure TSandboxGame.UpdateControlledUnit(Dt: Single; const Input: TSbxControlInput);
var
  U: TSbxUnit;
  MVX, MVZ, MVLen, Spd, NewX, NewY, NewZ: Single;
  SlopeF3: Single;   // uphill speed factor of the controlled tank
  Cliff3: Boolean;   // cliff flag of the controlled tank
  HK, HL: Integer;   // heli footprint ground sampling indices
  LocalG: Single;    // tallest ground column under the heli footprint
  HS: Integer;       // heli cliff sweep sample index (0..3)
  SampleG: Single;   // 3x3 footprint ground maximum of one sweep sample
  TestX, TestZ: Single;      // position of the current sweep sample
  LastX, LastZ: Single;     // last sweep sample that was still clear
begin
  if (FControlledSerial = 0) then
    Exit;
  // resolve the unit from its serial every tick (dying or enemy resolves
  // to nil - Update repairs the stale state at the end of the tick)
  U := ControlledUnitBySerial(FControlledSerial);
  if U = nil then
  begin
    FControlledUnitIdx := -1;
    FControlledSerial := 0;    // identity gone - back to the RTS camera
    Exit;
  end;
  FControlledUnitIdx := FUnits.IndexOf(U);
  if U.FireCd > 0 then
    U.FireCd := U.FireCd - Dt;

  { ---- CATLING ---------------------------------------------------------- }
  if U.Kind = sukSoldier then
  begin
    { Fine steering: the turn rate follows the key input while the walk
      speed stays brisk along (Cos(U.Angle), Sin(U.Angle)). }
    if Input.MoveLeft then
      U.Angle := SBXDeltaAngle(U.Angle, U.Angle - SBX_HELI_ROT * 1.1 * Dt, 10.0);
    if Input.MoveRight then
      U.Angle := SBXDeltaAngle(U.Angle, U.Angle + SBX_HELI_ROT * 1.1 * Dt, 10.0);

    if Input.MoveFwd or Input.MoveBack then
    begin
      Spd := U.Speed * Dt;
      if Input.MoveBack then
        Spd := -Spd * 0.6;
      U.CX := EnsureRange(U.CX + Cos(U.Angle) * Spd, 1.5, FGridW - 2.5);
      U.CZ := EnsureRange(U.CZ + Sin(U.Angle) * Spd, 1.5, FGridZ - 2.5);
    end;

    // RMB / E = dig: paws at the ground, one 1:1 step every few ticks.
    { The controlled dig also ends on its own. A NEW press (edge of the RMB /
      E input, not a held key) is a fresh dig command and resets
      DigStepsDone; one burst grabs at most SBX_DIG_MAX_STEPS voxels, then
      the catling stops shovelling and rests calmly in the hollow it dug -
      release + press again for the next burst. }
    if Input.Dig then
    begin
      if not U.DigHeldLast then
        U.DigStepsDone := 0;   // fresh dig command: restart the burst
      U.DigHeldLast := True;
      if U.DigStepsDone < SBX_DIG_MAX_STEPS then
      begin
        U.CatState := Ord(csDig);
        U.CatT := 0.45;
        if TryCatlingDigStep(U) and (U.DigStepsDone >= SBX_DIG_MAX_STEPS) then
        begin
          // burst complete: stop shovelling, rest calmly in the hollow
          U.CatState := Ord(csIdle);
          U.CatT := 0;
        end;
      end;
    end
    else
      U.DigHeldLast := False;
    // Q = freak-out (double tap style); vomit follows after a short moment
    if Input.Special then
    begin
      if U.CatState <> Ord(csFreakOut) then
      begin
        U.CatState := Ord(csFreakOut);
        U.CatT := 0.9;
      end
      else if U.CatT < 0.45 then
      begin
        // second press during the freak-out: vomit a short MAT_ACID burst
        U.CatState := Ord(csVomit);
        U.CatT := 0.6;
        VomitAcidAt(U);
      end;
    end;
    // LMB = back laser at the 3D mouse target (a straight beam + the shell
    // flies at the picked point); the body turns smoothly towards the
    // cursor aim while firing instead of shooting straight ahead
    if Input.Fire and (U.FireCd <= 0) then
    begin
      if (Input.TurretYaw <> 0) or Input.AimValid then
        U.Angle := SBXDeltaAngle(U.Angle, Input.TurretYaw, SBX_TURN_RATE * Dt);
      U.LaserTX := Input.AimX;
      U.LaserTY := Input.AimY;
      U.LaserTZ := Input.AimZ;
      if not Input.AimValid then
      begin
        // no pick this tick: fall back to the fixed forward beam
        U.LaserTX := U.CX + Cos(U.Angle) * SBX_SOLDIER_RANGE;
        U.LaserTY := U.BaseY + 0.5;
        U.LaserTZ := U.CZ + Sin(U.Angle) * SBX_SOLDIER_RANGE;
      end;
      U.LaserVisTimer := SBX_LASER_TIME;   // beam afterglow
      FireShell(U, U.LaserTX, U.LaserTY, U.LaserTZ);
      U.CatState := Ord(csShoot);
      U.CatT := 0.30;
      U.FireCd := SBX_SOLDIER_CD;
    end;
    Exit;
  end;

  { ---- TANK -------------------------------------------------------------- }
  if U.Kind = sukTank then
  begin
    if U.Buried then
    begin
      U.Shudder := 0.35;   // stuck: cannot drive, cannot fire, only rumble
      Exit;
    end;
    // hull drive along / against the heading; the slope alignment slows
    // uphill drives and blocks cliff steps like the RTS steering
    if Input.MoveFwd or Input.MoveBack then
    begin
      UpdateUnitSlope(U, SlopeF3, Cliff3);
      if Cliff3 and Input.MoveFwd then
      begin
        { cliff ahead: refuse the forward drive (reverse stays free) }
        U.Shudder := 0.2;
      end
      else
      begin
        Spd := U.Speed * SlopeF3 * Dt;
        if Input.MoveBack then
          Spd := -Spd * 0.5;
        if Cliff3 and Input.MoveBack then
        begin
          { cliff behind on the reverse line: keep the turn usable }
          U.Shudder := 0.2;
        end
        else
        begin
          U.CX := EnsureRange(U.CX + Cos(U.Angle) * Spd, 1.5, FGridW - 2.5);
          U.CZ := EnsureRange(U.CZ + Sin(U.Angle) * Spd, 1.5, FGridZ - 2.5);
        end;
      end;
    end;
    // hull turn (slower than a catling's)
    if Input.MoveLeft then
      U.Angle := SBXDeltaAngle(U.Angle, U.Angle - SBX_HELI_ROT * 0.9 * Dt, 10.0);
    if Input.MoveRight then
      U.Angle := SBXDeltaAngle(U.Angle, U.Angle + SBX_HELI_ROT * 0.9 * Dt, 10.0);

    // mouse turret: absolute yaw, smoothed
    U.TurretYaw := SBXDeltaAngle(U.TurretYaw, Input.TurretYaw, SBX_TURN_RATE * 0.8 * Dt);
    // LMB = cannon (blocked while buried - see above)
    if Input.Fire and (U.FireCd <= 0) then
    begin
      FireShell(U, U.CX + Cos(U.TurretYaw) * 8.0, U.BaseY + U.FH * 0.5, U.CZ + Sin(U.TurretYaw) * 8.0);
      U.FireCd := SBX_TANK_CD;
    end;
    Exit;
  end;

  { ---- HELI -------------------------------------------------------------- }
  if U.Kind = sukHeli then
  begin
    MVX := 0;
    MVZ := 0;
    if Input.MoveFwd then
    begin
      MVX := MVX + Cos(U.Angle);
      MVZ := MVZ + Sin(U.Angle);
    end;
    if Input.MoveBack then
    begin
      MVX := MVX - Cos(U.Angle) * 0.5;
      MVZ := MVZ - Sin(U.Angle) * 0.5;
    end;
    if Input.MoveLeft then
      U.Angle := SBXDeltaAngle(U.Angle, U.Angle - SBX_HELI_ROT * Dt, 10.0);
    if Input.MoveRight then
      U.Angle := SBXDeltaAngle(U.Angle, U.Angle + SBX_HELI_ROT * Dt, 10.0);
    MVLen := Hypot(MVX, MVZ);
    if MVLen > 0.001 then
    begin
      // heli steering: A/D turn the nose, the velocity eases behind it and
      // the nose pitch leans into the flight (Comanche-style inertia)
      U.VelX := U.VelX + (MVX * U.Speed * 2.0 - U.VelX) * 1.5 * Dt;
      U.VelZ := U.VelZ + (MVZ * U.Speed * 2.0 - U.VelZ) * 1.5 * Dt;
      U.Pitch := U.Pitch + (-0.28 - U.Pitch) * 3.0 * Dt;
    end
    else
    begin
      U.VelX := U.VelX + (0 - U.VelX) * 1.2 * Dt;
      U.VelZ := U.VelZ + (0 - U.VelZ) * 1.2 * Dt;
      U.Pitch := U.Pitch + (0 - U.Pitch) * 3.0 * Dt;
    end;
    NewX := EnsureRange(U.CX + U.VelX * Dt, 2.0, FGridW - 3.0);
    NewZ := EnsureRange(U.CZ + U.VelZ * Dt, 2.0, FGridZ - 3.0);
    { Q / E descend / climb: the altitude stays EXACTLY at the level the
      player sets - no terrain-follow lift over bumps, trees or hill spikes
      (the RTS hover ease and the soft separation live in UpdateHeliUnits
      and never touch the controlled heli). Only the world bounds clamp. }
    NewY := U.PosY;
    if Input.Up then
      NewY := NewY + SBX_HELI_VERT * Dt;
    if Input.Down then
      NewY := NewY - SBX_HELI_VERT * Dt;
    NewY := EnsureRange(NewY, 2.0, FGridH - 3.0);
    { TERRAIN CLEARANCE GATE: the move from the old column to the candidate
      sweeps four intermediate samples (t = 0.25, 0.5, 0.75, 1.0). Every
      sample checks the tallest ground column of its 3x3 footprint: a
      column higher than the current altitude plus one voxel is a cliff
      wall the heli can never enter horizontally, and the move clamps to
      the last clear sample before it - so the machine still slides up to
      the wall foot instead of tunnelling through a thin ridge between
      two ticks (climbing with Q stays free, the player lifts over the
      ridge instead of flying THROUGH the mountain). The furthest clear
      sample also sets the hard minimum altitude LocalG +
      SBX_HELI_MIN_TERRAIN, so a low bump simply lifts the heli. }
    LastX := U.CX;
    LastZ := U.CZ;
    LocalG := 0.0;
    for HS := 0 to 3 do
    begin
      TestX := U.CX + (NewX - U.CX) * 0.25 * (HS + 1);
      TestZ := U.CZ + (NewZ - U.CZ) * 0.25 * (HS + 1);
      SampleG := 0.0;
      for HK := -1 to 1 do
        for HL := -1 to 1 do
        begin
          if HeightAt(Round(TestX) + HK, Round(TestZ) + HL) > SampleG then
            SampleG := HeightAt(Round(TestX) + HK, Round(TestZ) + HL);
        end;
      if SampleG > U.PosY + 1.0 then
        Break;   // cliff wall at this sample: the move ends at the last clear one
      LastX := TestX;
      LastZ := TestZ;
      LocalG := SampleG;
    end;
    NewX := LastX;
    NewZ := LastZ;
    if LocalG + SBX_HELI_MIN_TERRAIN > NewY then
      NewY := LocalG + SBX_HELI_MIN_TERRAIN;   // gentle rise: lift over it
    U.PosY := NewY;
    U.CX := NewX;
    U.CZ := NewZ;
    U.BaseY := Max(1, Round(NewY) - 1);
    // LMB = board laser / rocket salvo at the 3D mouse target; the nose
    // turns smoothly towards the cursor aim while firing
    if Input.Fire and (U.FireCd <= 0) then
    begin
      if (Input.TurretYaw <> 0) or Input.AimValid then
        U.Angle := SBXDeltaAngle(U.Angle, Input.TurretYaw, SBX_HELI_ROT * Dt);
      if Input.AimValid then
      begin
        U.LaserTX := Input.AimX;
        U.LaserTY := Input.AimY;
        U.LaserTZ := Input.AimZ;
      end
      else
      begin
        // no pick this tick: fire straight along the nose
        U.LaserTX := U.CX + Cos(U.Angle) * 10.0;
        U.LaserTY := U.PosY - 0.5;
        U.LaserTZ := U.CZ + Sin(U.Angle) * 10.0;
      end;
      U.LaserVisTimer := SBX_LASER_TIME;   // beam afterglow
      FireShell(U, U.LaserTX, U.LaserTY, U.LaserTZ);
      U.FireCd := SBX_HELI_LASER_CD;
    end;
  end;
end;
{ The controlled catling vomits a short MAT_ACID burst in front of itself
  (payload stamps, only into empty / liquid cells). }

procedure TSandboxGame.VomitAcidAt(U: TSbxUnit);
var
  DX, DY, DZ, X, Y, Z: Integer;
  S: TSBXStamp;
  FwdX, FwdZ: Single;
begin
  if (U = nil) or U.Dying then
    Exit;
  FwdX := Cos(U.Angle);
  FwdZ := Sin(U.Angle);
  for DZ := -1 to 1 do
    for DY := 0 to 1 do
      for DX := -1 to 1 do
      begin
        if DX * DX + DZ * DZ + DY * DY > 2 then
          Continue;
        X := Round(U.CX + FwdX * 2.0) + DX;
        Y := U.BaseY + DY;
        Z := Round(U.CZ + FwdZ * 2.0) + DZ;
        if (X < 1) or (X > FGridW - 2) or (Y < 1) or (Y > FGridH - 2) or (Z < 1) or (Z > FGridZ - 2) then
          Continue;
        S.X := X;
        S.Y := Y;
        S.Z := Z;
        S.Mat := SBX_MAT_ACID_ID;
        S.Vel := 1;
        S.Payload := True;
        S.ClusterID := 0;
        S.DebrisClear := False;
        FWrites.Add(S);
      end;
end;
{ =============================================================================
  FELINE ZOOMIES + COMBAT ACID HAIRBALL (player catlings only)
  ZOOMIES: an idle SURFACE catling - not digging / tunneling / towing (the
  rescue runs through dig orders), not directly controlled and not resting
  in cover - occasionally goes completely nuts: after 22..45 calm seconds
  it sprints at 2.1x speed for 1.6 s along a short erratic arc within
  5 voxels of its home spot on dry ground (FloorAt-verified), then walks
  smoothly back home and resumes its normal state. While sprinting the
  freak-out animation (csFreakOut) and dust puffs behind the paws sell the
  burst.
  HAIRBALL: during active combat - a spotted enemy within 10 voxels or a
  fresh hit on the catling (DamageAt arms HairballT) - and once the 14..22 s
  acid cooldown has expired, the catling pauses 0.35 s (csVomit wind-up)
  and spits a short-range acid arc at the target cell: a pkShell
  projectile carrying the SBX_MAT_ACID_ID payload whose impact stamps a
  MAT_ACID blob, deals 18.0 splash damage in radius 2.2 and flashes a
  green acid burst (AcidSplashDamage).
============================================================================= }

procedure TSandboxGame.UpdateCatlingZoomies(Dt: Single);
const
  ZOOMIE_SPEED = 2.1;   // sprint speed multiplier
  ZOOMIE_TIME = 1.6;    // sprint duration (s)
  ZOOMIE_RANGE = 5.0;    // max distance from the home spot (voxels)
var
  I: Integer;
  U: TSbxUnit;
  Ang, NX, NZ, Len, StepLen: Single;
  NY: Integer;
begin
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or U.IsEnemy or (U.Kind <> sukSoldier) then
      Continue;
    // the directly controlled catling is never hijacked by a zoomie burst
    if I = FControlledUnitIdx then
      Continue;
    { Cooldown runs while the catling is calm. Trigger conditions: idle
      (no path left), no standing dig order (covers digging, tunneling and
      the buried-tank rescue), not in cover, on the open surface - a
      tunnelled catling never zoomies inside the bore. }
    if U.ZoomieTimer = 0 then
    begin
      if (U.ZoomieCooldown > 0) and (not FHeightValid) then
        Continue;
      if U.ZoomieCooldown > 0 then
      begin
        U.ZoomieCooldown := U.ZoomieCooldown - Dt;
        Continue;
      end;
      if (U.PathIdx < U.Path.Count) or U.DigOrder or U.InCover or IsUnitUnderTunnelRoof(U) or (not FHeightValid) then
      begin
        { not eligible right now - retry in a few seconds }
        U.ZoomieCooldown := 3.0 + SBXRnd * 4.0;
        Continue;
      end;
      { eligible: save the home spot and dash off along a random heading }
      U.ZoomieHomeX := U.CX;
      U.ZoomieHomeZ := U.CZ;
      Ang := SBXRnd * 2.0 * PI;
      U.ZoomieDirX := Cos(Ang);
      U.ZoomieDirZ := Sin(Ang);
      U.ZoomieTimer := ZOOMIE_TIME;
      U.CatState := Ord(csFreakOut);
      U.CatT := 0.45;
    end;
    if U.ZoomieTimer > 0 then
    begin
      { ---- sprint: erratic arc on dry ground ------------------------------ }
      U.ZoomieTimer := U.ZoomieTimer - Dt;
      { erratic heading: a small random wobble every step keeps the arc
        lively; water / steep drops ahead bend the dash around them }
      Ang := (SBXRnd - 0.5) * 0.9;
      Len := Max(Hypot(U.ZoomieDirX, U.ZoomieDirZ), 0.001);
      NX := (U.ZoomieDirX - U.ZoomieDirZ * Ang) / Len;
      NZ := (U.ZoomieDirX * Ang + U.ZoomieDirZ) / Len;
      U.ZoomieDirX := NX;
      U.ZoomieDirZ := NZ;
      NX := U.CX + U.ZoomieDirX * ZOOMIE_SPEED * U.Speed * Dt;
      NZ := U.CZ + U.ZoomieDirZ * ZOOMIE_SPEED * U.Speed * Dt;
      { dry, walkable ground only: standing water or a floor drop bends the
        dash sideways instead of running into it (FloorAt keeps the tracked
        floor of a dug bore in mind) }
      NY := FloorAt(Round(NX), Round(NZ), U.BaseY);
      if (WaterDepth(Round(NX), Round(NZ)) > 0) or (NY < U.BaseY - SBX_MAX_STEP - 1) then
      begin
        { bend the dash: rotate the direction by a random 60-ish degree turn }
        if SBXRnd < 0.5 then
          Ang := -1.1
        else
          Ang := 1.1;
        NX := U.ZoomieDirX * Cos(Ang) - U.ZoomieDirZ * Sin(Ang);
        NZ := U.ZoomieDirX * Sin(Ang) + U.ZoomieDirZ * Cos(Ang);
        U.ZoomieDirX := NX;
        U.ZoomieDirZ := NZ;
      end
      else
      begin
        U.CX := EnsureRange(NX, 1.5, FGridW - 2.5);
        U.CZ := EnsureRange(NZ, 1.5, FGridZ - 2.5);
      end;
      { never further than ZOOMIE_RANGE from the home spot: the dash ends
        early once the arc reaches the edge }
      if Hypot(U.CX - U.ZoomieHomeX, U.CZ - U.ZoomieHomeZ) >= ZOOMIE_RANGE then
        U.ZoomieTimer := 0.0;
      U.DesiredAngle := ArcTan2(U.ZoomieDirZ, U.ZoomieDirX);
      U.CatState := Ord(csFreakOut);
      U.CatT := 0.45;
      { dust puffs behind the sprinting paws - pure render markers }
      if SBXRnd < 0.4 then
        DropDustPuff(U.CX - U.ZoomieDirX * 0.8, U.PosY + 0.4, U.CZ - U.ZoomieDirZ * 0.8, 0.9 + SBXRnd * 0.5, 0.6 + SBXRnd * 0.3);
      if U.ZoomieTimer <= 0 then
      begin
        U.ZoomieTimer := -1.0;   // sprint over - walk home next
        U.CatState := Ord(csIdle);
        U.CatT := 0;
      end;
    end
    else if U.ZoomieTimer < 0 then
    begin
      { ---- walk home: normal speed straight back to the home spot ------- }
      NX := U.ZoomieHomeX - U.CX;
      NZ := U.ZoomieHomeZ - U.CZ;
      Len := Hypot(NX, NZ);
      if Len < 0.7 then
      begin
        U.ZoomieTimer := 0;
        U.ZoomieCooldown := 22.0 + SBXRnd * 23.0;   // next burst 22..45 s in
      end
      else
      begin
        StepLen := U.Speed * Dt;
        if StepLen >= Len then
          StepLen := Len;
        U.CX := EnsureRange(U.CX + NX / Len * StepLen, 1.5, FGridW - 2.5);
        U.CZ := EnsureRange(U.CZ + NZ / Len * StepLen, 1.5, FGridZ - 2.5);
        U.DesiredAngle := ArcTan2(NZ, NX);
      end;
    end;
  end;
end;

procedure TSandboxGame.UpdateCatlingHairballs(Dt: Single);
var
  I, J: Integer;
  U, E, Best: TSbxUnit;
  BestD, D: Single;
begin
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or U.IsEnemy or (U.Kind <> sukSoldier) then
      Continue;
    { a catling mid-zoomie never winds up a hairball - one silliness at a
      time keeps the animation state unambiguous }
    if U.ZoomieTimer <> 0 then
      Continue;
    if U.AcidCooldown > 0 then
      U.AcidCooldown := U.AcidCooldown - Dt;
    if U.HairballT <= 0 then
    begin
      { no wind-up running: engage one whenever a spotted enemy stands
        close (the damage-taken path of DamageAt arms HairballT directly) }
      if U.AcidCooldown <= 0 then
      begin
        Best := nil;
        BestD := 10.0;
        for J := 0 to FUnits.Count - 1 do
        begin
          E := FUnits[J];
          if E.Dying or (not E.IsEnemy) then
            Continue;
          if not IsUnitSpottedBySide(E, 0) then
            Continue;   // hidden / tunnelled enemies never provoke a spit
          D := Hypot(E.CX - U.CX, E.CZ - U.CZ);
          if (D < BestD) and (D <= 10.0) then
          begin
            Best := E;
            BestD := D;
          end;
        end;
        if Best <> nil then
          U.HairballT := 0.35;   // pause, then spit at the spotted enemy
      end;
      Continue;
    end;
    { wind-up running: hold the catling still (the vomit pose), then spit }
    U.HairballT := U.HairballT - Dt;
    U.CatState := Ord(csVomit);
    U.CatT := 0.2;
    U.DesiredAngle := U.Angle;   // no steering while coughing
    if U.HairballT > 0 then
      Continue;
    { wind-up expired: find the spit target again (it may have died or
      moved); a vanished target wastes only a short retry cooldown }
    U.HairballT := 0;
    U.CatState := Ord(csIdle);
    U.CatT := 0;
    Best := nil;
    BestD := 12.0;
    for J := 0 to FUnits.Count - 1 do
    begin
      E := FUnits[J];
      if E.Dying or (not E.IsEnemy) then
        Continue;
      if not IsUnitSpottedBySide(E, 0) then
        Continue;
      D := Hypot(E.CX - U.CX, E.CZ - U.CZ);
      if (D < BestD) and (D <= 12.0) then
      begin
        Best := E;
        BestD := D;
      end;
    end;
    if Best <> nil then
    begin
      U.AcidCooldown := 14.0 + SBXRnd * 8.0;   // next hairball 14..22 s in
      SpitAcidHairball(U, Best.CX, Best.PosY + Best.FH * 0.5, Best.CZ);
    end
    else
      U.AcidCooldown := 3.0;   // nothing to spit at - retry shortly
  end;
end;
{ Spits one acid hairball: a short-range pkShell arc carrying the
  SBX_MAT_ACID_ID payload from the catling's mouth to the target cell
  (0.55 s flight, gravity solved backwards so it lands exactly there). }

procedure TSandboxGame.SpitAcidHairball(U: TSbxUnit; TX, TY, TZ: Single);
var
  P: TSbxProjectile;
  T, OX, OY, OZ: Single;
begin
  if (U = nil) or U.Dying then
    Exit;
  T := 0.55;   // short-range lob
  OX := U.CX + Cos(U.Angle) * 0.8;
  OY := U.PosY + 0.55;
  OZ := U.CZ + Sin(U.Angle) * 0.8;
  P.Kind := pkShell;
  P.Enemy := False;
  P.X := OX;
  P.Y := OY;
  P.Z := OZ;
  P.VX := (TX - OX) / T;
  P.VZ := (TZ - OZ) / T;
  P.VY := (TY - OY) / T + 0.5 * SBX_GRAV_MORTAR * T;
  P.Life := T + 0.4;
  P.Age := 0;
  P.Payload := SBX_MAT_ACID_ID;   // Detonate routes this to AcidSplashDamage
  P.CatchRolled := False;
  FProjectiles.Add(P);
  { a brief green cough flash at the mouth }
  SpawnFlash(OX, OY, OZ, 1.0, 0.35, 0.85, 0.30, 0.5);
end;
{ Impact of an acid hairball: stamps a compact MAT_ACID blob at the impact
  cell, deals 18.0 splash damage inside radius 2.2 with the usual radial
  falloff and flashes a green acid burst. }

procedure TSandboxGame.AcidSplashDamage(VX, VY, VZ: Integer);
const
  ACID_DMG = 10.0;
  ACID_R = 1.6;
var
  I: Integer;
  U: TSbxUnit;
  DX, DY, DZ, CenterDist, Falloff: Single;
begin
  { compact acid blob: the same payload stamps SpawnMaterialBall uses,
    radius stays a tight spot instead of flooding }
  SpawnMaterialBall(VX, VY, VZ, 0, 0, SBX_MAT_ACID_ID);
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or (U.LastOX < 0) or (not U.IsEnemy) then
      Continue;   // player acid only ever hurts the enemy army
    DX := U.CX - VX;
    DY := U.PosY + U.FH * 0.5 - VY;
    DZ := U.CZ - VZ;
    CenterDist := Sqrt(Sqr(DX) + Sqr(DY) + Sqr(DZ));
    if CenterDist > ACID_R + 5.5 then
      Continue;
    Falloff := EnsureRange(1.0 - CenterDist / (ACID_R + 1.5), 0.0, 1.0);
    if ACID_DMG * Falloff <= 0.01 then
      Continue;
    U.HP := U.HP - ACID_DMG * Falloff;
    if U.HP < 0.0 then
      U.HP := 0.0;
    SyncAliveFromHP(U);
    U.StampDirty := True;
    if (U.HP <= 0.0) and (not U.Dying) then
      KillUnit(U, 4);
  end;
  { green acid particle burst at the impact }
  SpawnFlash(VX, VY + 0.5, VZ, 2.6, 0.30, 0.95, 0.28, 1.2);
  DropDustPuff(VX, VY + 0.5, VZ, 1.8 + SBXRnd * 0.6, 0.8);
end;
{ =============================================================================
  STEAM PUFF MARKERS (weight principle, see header)
  The shader alone decides when real steam voxels exist (water on fire/lava,
  < 0.12, life 24u at -2u/tick, killed 3 voxels below the ceiling). The pure
  game layer never sees gas voxels - the heightmap excludes them - so no unit
  can ever stand on or be lifted by steam. These markers only mirror the ONE
  steam event the CPU causes itself (our water charge flashing on hot ground)
  to give catlings their tiny <= 0.05 voxels/tick breath. TANKS GET NOTHING:
  the breath lookup is never called for sukTank, and no damage, buoyancy or
  push exists anywhere for steam.
============================================================================= }

procedure TSandboxGame.UpdateSteamPuffs(Dt: Single);
var
  I: Integer;
  Puff: TSbxSteamPuff;
begin
  for I := FSteamPuffs.Count - 1 downto 0 do
  begin
    Puff := FSteamPuffs[I];
    Puff.Life := Puff.Life - Dt;
    if Puff.Life <= 0 then
      FSteamPuffs.Delete(I)
    else
      FSteamPuffs[I] := Puff;
  end;
  // hard cap: the field can never fill with markers, whatever happens
  while FSteamPuffs.Count > 16 do
    FSteamPuffs.Delete(0);
end;
{ Lateral breath strength a catling feels at (X, Z): the closest live puff
  contributes up to SBX_STEAM_CATLING_NUDGE (<= 0.05 voxels / tick), falling
  off quadratically over the 2-voxel puff radius. 0.0 = no puff in reach -
  and tanks never call this at all (weight principle). }

function TSandboxGame.SteamBreathAt(X, Z: Single): Single;
var
  I: Integer;
  D, F: Single;
begin
  Result := 0;
  for I := 0 to FSteamPuffs.Count - 1 do
  begin
    D := Hypot(FSteamPuffs[I].X - X, FSteamPuffs[I].Z - Z);
    if D > 2.0 then
      Continue;
    F := SBX_STEAM_CATLING_NUDGE * Sqr(1.0 - D * 0.5);
    if F > Result then
      Result := F;
  end;
end;
{ =============================================================================
  TRACK MARKS + FLAT DUST PUFFS (pure render ring buffers)
  The marks are pure VISUAL state: they never modify a single voxel, never
  affect the heightmap / pathfinding / unit weights - the host uploads them
  into the FX SSBO every render frame and SRC_RENDER draws them (streaks
  darken MAT_SAND softly, puffs blend as warm sand veils). Record updates
  always run through a LOCAL variable copy, never by direct field writes
  into the TList<record> slots.
============================================================================= }

{ Drops one oriented track streak into the ring buffer (heading gets
  normalized; the oldest streak leaves first once the cap is reached). }

procedure TSandboxGame.DropTrackMark(X, Z, DirX, DirZ, Width: Single);
var
  M: TSbxTrackMark;
  Len: Single;
begin
  Len := Max(Hypot(DirX, DirZ), 0.001);
  M.X := X;
  M.Z := Z;
  M.DirX := DirX / Len;
  M.DirZ := DirZ / Len;
  M.Width := Width;
  M.Age := 0;
  M.MaxAge := SBX_TRACK_MAX_AGE;
  FTracks.Add(M);
  while FTracks.Count > SBX_TRACK_MAX do
    FTracks.Delete(0);   // ring buffer: the oldest streak leaves first
end;
{ Drops one flat ground dust puff marker (MaxAge clamped to 0.9..1.5 s - a
  short veil, never a lasting cloud). }

procedure TSandboxGame.DropDustPuff(X, Y, Z, Radius, MaxAge: Single);
var
  D: TSbxDustPuff;
begin
  D.X := X;
  D.Y := Y;
  D.Z := Z;
  D.Radius := Radius;
  D.Age := 0;
  D.MaxAge := EnsureRange(MaxAge, 0.9, 1.5);
  FDust.Add(D);
  while FDust.Count > SBX_DUST_MAX do
    FDust.Delete(0);     // ring buffer: the oldest puff leaves first
end;
{ Ages the track marks + dust puffs and removes the expired records. }

procedure TSandboxGame.UpdateFx(Dt: Single);
var
  I: Integer;
  M: TSbxTrackMark;
  D: TSbxDustPuff;
begin
  for I := FTracks.Count - 1 downto 0 do
  begin
    M := FTracks[I];
    M.Age := M.Age + Dt;
    if M.Age >= M.MaxAge then
      FTracks.Delete(I)
    else
      FTracks[I] := M;
  end;
  for I := FDust.Count - 1 downto 0 do
  begin
    D := FDust[I];
    D.Age := D.Age + Dt;
    if D.Age >= D.MaxAge then
      FDust.Delete(I)
    else
      FDust[I] := D;
  end;
end;
{ =============================================================================
  RADIAL FLASH POOL (short-lived point lights)
============================================================================= }

{ Drops a new flash into the weakest slot of the fixed pool (the lowest
  intensity, or the first free slot). }

procedure TSandboxGame.SpawnFlash(X, Y, Z, Radius, R, G, B, Intensity: Single);
var
  I, Slot: Integer;
begin
  if Intensity < SBX_FLASH_MIN then
    Exit;
  Slot := -1;
  for I := 0 to SBX_FLASH_MAX - 1 do
    if I >= FFlashCount then
    begin
      Slot := I;             // first free slot past the live count
      Break;
    end
    else if (Slot < 0) or (FFlashes[I].Intensity < FFlashes[Slot].Intensity) then
      Slot := I;
  if Slot < 0 then
    Exit;
  FFlashes[Slot].X := X;
  FFlashes[Slot].Y := Y;
  FFlashes[Slot].Z := Z;
  FFlashes[Slot].Radius := Max(Radius, 0.5);
  FFlashes[Slot].R := R;
  FFlashes[Slot].G := G;
  FFlashes[Slot].B := B;
  FFlashes[Slot].Intensity := Intensity;
  if Slot + 1 > FFlashCount then
    FFlashCount := Slot + 1;
end;
{ Decays every live flash by SBX_FLASH_DECAY per 25 Hz tick; the pool
  compacts once the intensities drop below SBX_FLASH_MIN. }

procedure TSandboxGame.UpdateFlashes;
var
  I, Live: Integer;
begin
  Live := 0;
  for I := 0 to FFlashCount - 1 do
  begin
    FFlashes[I].Intensity := FFlashes[I].Intensity * SBX_FLASH_DECAY;
    if FFlashes[I].Intensity >= SBX_FLASH_MIN then
    begin
      FFlashes[Live] := FFlashes[I];
      Inc(Live);
    end;
  end;
  FFlashCount := Live;
end;
{ Scatters MAT_FIRE cells into the crown area around (CX, CY, CZ): a few
  open cells near the blast ignite and burn out on their own (the GPU
  fire rule spreads them onto neighbouring wood / leaf cells). }

procedure TSandboxGame.SpawnTreeFires(CX, CY, CZ, Radius, Force: Integer);
var
  DX, DY, DZ, Cnt, MaxCells: Integer;
  S: TSBXStamp;
begin
  if (FGridW < 8) or (FGridH < 8) or (FGridZ < 8) then
    Exit;
  MaxCells := Max(2, Radius div 2);
  Cnt := 0;
  for DY := 0 to 1 do
    for DX := -1 to 1 do
      for DZ := -1 to 1 do
      begin
        if Cnt >= MaxCells then
          Exit;
        if (DX = 0) and (DZ = 0) and (DY = 0) then
          Continue;
        if SBXRnd > 0.45 then
          Continue;   // sparse ignition, not a solid fire block
        S.X := EnsureRange(CX + DX, 1, FGridW - 2);
        S.Y := EnsureRange(CY + DY, 2, FGridH - 2);
        S.Z := EnsureRange(CZ + DZ, 1, FGridZ - 2);
        S.Mat := SBX_MAT_FIRE;
        S.Vel := 0;
        S.Payload := False;
        S.ClusterID := 0;
        S.DebrisClear := False;
        FWrites.Add(S);
        Inc(Cnt);
      end;
end;
{ =============================================================================
  TERRAIN SLOPE ALIGNMENT (ground units)
============================================================================= }

{ Samples the ground heights ahead / behind / left / right of the unit
  along its heading (~1.5 voxels out), derives the clamped pitch / roll
  angles and eases the unit toward them. The returned SpeedFactor slows
  uphill drives; Cliff reports a step higher than SBX_MAX_STEP ahead. }

procedure TSandboxGame.UpdateUnitSlope(U: TSbxUnit; out SpeedFactor: Single; out Cliff: Boolean);
var
  FwdX, FwdZ, RgtX, RgtZ: Single;
  HA, HB, HL, HR, Climb, DPitch, DRoll, TPitch, TRoll: Single;
  AX, AZ, BX, BZ, LX, LZ, RX, RZ: Integer;
  HA1: Integer;   // ground height exactly one column ahead
begin
  SpeedFactor := 1.0;
  Cliff := False;
  if (U = nil) or U.Dying then
    Exit;
  if U.Kind = sukHeli then
  begin
    // flying units stay level
    U.Pitch2 := 0;
    U.Roll2 := 0;
    Exit;
  end;
  if not FHeightValid then
  begin
    U.Pitch2 := 0;
    U.Roll2 := 0;
    Exit;
  end;
  FwdX := Cos(U.Angle);
  FwdZ := Sin(U.Angle);
  // right-handed horizontal basis with +Y up: right = up x fwd
  RgtX := FwdZ;
  RgtZ := -FwdX;
  AX := Round(U.CX + FwdX * SBX_SLOPE_AHEAD);
  AZ := Round(U.CZ + FwdZ * SBX_SLOPE_AHEAD);
  { cliff probe: the immediate next grid column along the heading, the
    same cell the A* neighbours evaluate }
  HA1 := HeightAt(Round(U.CX + FwdX), Round(U.CZ + FwdZ));
  BX := Round(U.CX - FwdX * SBX_SLOPE_AHEAD);
  BZ := Round(U.CZ - FwdZ * SBX_SLOPE_AHEAD);
  LX := Round(U.CX - RgtX * SBX_SLOPE_AHEAD);
  LZ := Round(U.CZ - RgtZ * SBX_SLOPE_AHEAD);
  RX := Round(U.CX + RgtX * SBX_SLOPE_AHEAD);
  RZ := Round(U.CZ + RgtZ * SBX_SLOPE_AHEAD);
  HA := HeightAt(AX, AZ);
  HB := HeightAt(BX, BZ);
  HL := HeightAt(LX, LZ);
  HR := HeightAt(RX, RZ);
  { Cliff block: the ground one grid column ahead jumps more than the
    unit step height above the current standing level (BaseY - 1 = the
    terrain top under the feet). The probe distance matches the A*
    neighbour steps so every ramp the pathfinder accepts also passes
    here. }
  if (HA1 - (U.BaseY - 1)) > SBX_MAX_STEP then
    Cliff := True;
  Climb := (HA - HB) / (2.0 * SBX_SLOPE_AHEAD);
  DPitch := -Climb;
  DRoll := (HL - HR) / (2.0 * SBX_SLOPE_AHEAD);
  TPitch := EnsureRange(ArcTan(DPitch), -SBX_SLOPE_MAX_ANG, SBX_SLOPE_MAX_ANG);
  TRoll := EnsureRange(ArcTan(DRoll), -SBX_SLOPE_MAX_ANG, SBX_SLOPE_MAX_ANG);
  U.Pitch2 := U.Pitch2 + (TPitch - U.Pitch2) * SBX_SLOPE_SMOOTH;
  U.Roll2 := U.Roll2 + (TRoll - U.Roll2) * SBX_SLOPE_SMOOTH;
  // uphill speed: climbing angles cost speed down to SBX_SLOPE_SPEED_MIN
  if Climb > 0.05 then
    SpeedFactor := 1.0 - (EnsureRange(ArcTan(Climb), 0.0, SBX_SLOPE_MAX_ANG) / SBX_SLOPE_MAX_ANG) * (1.0 - SBX_SLOPE_SPEED_MIN);
end;
{ =============================================================================
  HYBRID SDF TREE ANCHORS
============================================================================= }

procedure TSandboxGame.AddTree(const T: TSBXTree);
begin
  if FTrees.Count >= SBX_TREES_MAX then
    Exit;
  FTrees.Add(T);
end;

procedure TSandboxGame.ClearTrees;
begin
  FTrees.Clear;
end;
{ Index of the tree anchored at (X, Z), -1 when none stands there. }

function TSandboxGame.TreeAt(X, Z: Integer): Integer;
var
  I: Integer;
begin
  Result := -1;
  for I := 0 to FTrees.Count - 1 do
    if (Abs(FTrees[I].X - X) <= 1.0) and (Abs(FTrees[I].Z - Z) <= 1.0) then
      Exit(I);
end;

function TSandboxGame.GetFlash(Index: Integer): TSBXFlash;
begin
  Result := FFlashes[Index];
end;

function TSandboxGame.GetFlashCount: Integer;
begin
  Result := FFlashCount;
end;

function TSandboxGame.GetTree(Index: Integer): TSBXTree;
begin
  Result := FTrees[Index];
end;

function TSandboxGame.GetTreeCount: Integer;
begin
  Result := FTrees.Count;
end;
{ =============================================================================
  MINIMAL ENEMY AI
  The AI only SPAWNS standard units from time to time on free sand ground
  (the spawn path runs through SpawnUnitAtBase's wall/unit-free spiral
  search), sends them across and lobs the occasional mortar shell. FWalls
  stays empty; the host's BuildGameCommands wall loop finds nothing to
  stamp.
============================================================================= }

procedure TSandboxGame.UpdateAI(Dt: Single);
var
  I, EX, EY, EZ: Integer;
  U: TSbxUnit;
  Helis: Integer;
begin
  // ---- wall building disabled -------------------------------------------
  // The AI builds NOTHING - walls only ever exist where the player
  // paints them, and any wall request still lingering in FWalls from a
  // previous tick is dropped here.
  FWalls.Clear;

  // ---- reinforce lost helicopters alongside the ground units -------------
  // The enemy heli patrol starts with one or two machines (BeginBattle);
  // the production loop below rebuilds them while the enemy heli pad core
  // stands, so clearing the air force needs the pad shot down too. The
  // reinforcement counts against the SAME symmetric MaxUnitsPerSide cap the
  // player spawn buttons use.
  Helis := 0;
  for I := 0 to FUnits.Count - 1 do
    if (not FUnits[I].Dying) and FUnits[I].IsEnemy and (FUnits[I].Kind = sukHeli) then
      Inc(Helis);
  if (Helis < 2) and (CountTeam(True) < FMaxUnitsPerSide) and ModuleIntact(1, smkPad) then
    SpawnHeliUnit(True, EnemyBaseX, SideBaseZ(1));

  // ---- spawn a standard tank or catling at the AI base --------------------
  FAISpawnT := FAISpawnT - Dt;
  if FAISpawnT <= 0 then
  begin
    FAISpawnT := 16.0 + SBXRnd * 8.0;
    if CountTeam(True) < FMaxUnitsPerSide then
    begin
      // the tank ramp core must stand - without it the AI can only field
      // catlings until the ramp is rebuilt
      if FAITankNext and (not ModuleIntact(1, smkRamp)) then
        FAITankNext := False;
      { Enemy spawns run through the SAME wall/unit-free spiral search as the
        player's spawn buttons (SpawnUnitAtBase) - the new unit appears on
        free sand ground in front of the enemy base exit, never inside a
        wall and never on top of another unit. }
      if FAITankNext then
        SpawnUnitAtBase(sukTank, True, EnemyBaseX - 6, SideBaseZ(1) + Trunc(SBXRnd * 9) - 4)
      else
        SpawnUnitAtBase(sukSoldier, True, EnemyBaseX - 6, SideBaseZ(1) + Trunc(SBXRnd * 9) - 4);
      FAITankNext := not FAITankNext;
    end;
  end;

  // ---- send one unit across a bridge towards the player base --------------
  // Helis ride the same call: OrderUnit gives a sukHeli a straight flight
  // target instead of an A* path, so the patrol sweeps the map.
  FAIAttackT := FAIAttackT - Dt;
  if FAIAttackT <= 0 then
  begin
    FAIAttackT := 12.0 + SBXRnd * 8.0;
    for I := 0 to FUnits.Count - 1 do
    begin
      U := FUnits[I];
      if U.Dying or (not U.IsEnemy) then
        Continue;
      OrderUnit(U, PlayerBaseX + Trunc(SBXRnd * 7) - 3, 2 + Trunc(SBXRnd * (FGridZ - 5)));
      Break; // one unit at a time
    end;
  end;

  // ---- random mortar fire into the player half -----------------------------
  FAIFireT := FAIFireT - Dt;
  if FAIFireT <= 0 then
  begin
    FAIFireT := 10.0 + SBXRnd * 7.0;
    { The ENEMY rocket silo gates the enemy shelling (SiloIntact), and the
      shell visibly launches above the silo anchor at the same terrace-safe
      height rule as the player mortar in FireMortar: max(silo ground + 6,
      terrain + 5) keeps the arc clear of the dam terrace bank. }
    if SiloIntact(1) and SiloPos(1, EX, EY, EZ) then
      FireArc(EX + 0.5, Max(EY + 6.0, HeightAt(EX, EZ) + 5.0), EZ + 0.5, 3 + SBXRnd * (FGridW * 0.45), 0, 2 + SBXRnd * (FGridZ - 5), pkEnemyShell, True);
  end;
end;

procedure TSandboxGame.BeginBattle;
begin
  FAwaitingTerrain := False;
  FGameStarted := True;
  { START ARMIES: every spawn runs through SpawnStartUnit -> SpawnUnitAtBase
    (the flat / dry / unit-free spiral search), with the Z offsets kept
    within SideBaseZ +/- 4 - instead of the old +/- 8 - so the start units
    stay inside the flattened base pad on EVERY map; on an imported OpenRA
    map the pad clamp further seats them at <= 4 voxels around the pad
    centre with >= 2 voxels spacing, resting exactly at PadY. }
  // player start army (the base Z follows the side's site - custom on
  // imported OpenRA maps)
  SpawnStartUnit(sukTank, False, 0, -4);
  SpawnStartUnit(sukTank, False, 0, 4);
  SpawnStartUnit(sukSoldier, False, 3, 0);
  SpawnStartUnit(sukSoldier, False, 3, -4);
  SpawnStartUnit(sukSoldier, False, 3, 4);
  // AI start army
  SpawnStartUnit(sukTank, True, 0, -4);
  SpawnStartUnit(sukTank, True, 0, 4);
  SpawnStartUnit(sukSoldier, True, -3, 0);
  SpawnStartUnit(sukSoldier, True, -3, -4);
  SpawnStartUnit(sukSoldier, True, -3, 4);
  // a PLAYER HELI UNIT hovers visibly over the own
  // base at the start of every battle - a regular sukHeli member of the
  // shared unit list. CALM START: the hover height is derived from the
  // SIDE GROUND LINE (side ground + SBX_HELI_HOVER = side ground + 10),
  // never from the live heightmap, so a stale / blasted heightmap can
  // neither destroy it on spawn nor trap it in a respawn loop; the dam
  // arena's terrace lifts the reservoir-side cruise altitude with it.
  SpawnUnit(sukHeli, False, PlayerBaseX, SideBaseZ(0));
  with FUnits[FUnits.Count - 1] do
  begin
    PosY := EnsureRange(SideBaseH(0) + SBX_HELI_HOVER, 4, FGridH - 6);
    BaseY := Max(1, Round(PosY) - 1);
  end;
  // ENEMY HELICOPTERS: one or two sukHeli units (seeded by the arena tick)
  // hover near the enemy base at the same cruise altitude. They patrol and
  // engage through the regular UpdateHeliUnits / UpdateUnits combat paths -
  // the shared KindFlags make the renderer, searchlight and fog-of-war
  // filtering treat them exactly like the friendly ones.
  SpawnUnit(sukHeli, True, EnemyBaseX, SideBaseZ(1) - 3);
  with FUnits[FUnits.Count - 1] do
  begin
    PosY := EnsureRange(SideBaseH(1) + SBX_HELI_HOVER, 4, FGridH - 6);
    BaseY := Max(1, Round(PosY) - 1);
  end;
  if (FTick and 1) = 1 then
  begin
    SpawnUnit(sukHeli, True, EnemyBaseX, SideBaseZ(1) + 3);
    with FUnits[FUnits.Count - 1] do
    begin
      PosY := EnsureRange(SideBaseH(1) + SBX_HELI_HOVER, 4, FGridH - 6);
      BaseY := Max(1, Round(PosY) - 1);
    end;
  end;
  // heli record: only the respawn state is mirrored (the direct-
  // control mode reads the unit itself)
  FHeli.Alive := True;
  FHeli.HP := FHeli.MaxHP;
  FHeli.X := PlayerBaseX;
  FHeli.Z := SideBaseZ(0);
  FHeli.Y := EnsureRange(SideBaseH(0) + SBX_HELI_HOVER, 4, FGridH - 6);
  FHeli.Yaw := 0;
  FHeli.Pitch := 0;
  FHeli.Throttle := 0.5;
  FHeli.VelX := 0;
  FHeli.VelZ := 0;
  FHeli.VelY := 0;
end;
{ Victory watch of the active arena. The win condition covers the WHOLE
  enemy force: every enemy unit of any kind (tanks, catlings and the
  helicopters alike) plus every enemy structure (the rocket silo anchor,
  tank ramp and heli pad cores) must be gone while at least one enemy unit
  existed during the match. When that holds, the banner countdown runs for
  three seconds; once it expires the level counter advances and the
  next-arena rebuild is requested through FNextLevelPending (the host
  draws a fresh FArenaSeed, clears the pending debris / orders and
  triggers the new preset). }

procedure TSandboxGame.UpdateVictory(Dt: Single);
var
  I: Integer;
  EnemyLeft, StructuresLeft: Boolean;
  U: TSbxUnit;
begin
  if (not FGameStarted) or FOnlyBuild then
    Exit;
  if FVictoryTimer > 0 then
  begin
    FVictoryTimer := FVictoryTimer - Dt;
    if FVictoryTimer <= 0 then
    begin
      FVictoryTimer := 0;
      Inc(FLevel);
      FNextLevelPending := True;
    end;
    Exit;
  end;
  { Defeat countdown: after losing the whole player force plus the player
    silo, the same three seconds pass and the rebuild request fires - but
    WITHOUT advancing the level counter. }
  if FLostTimer > 0 then
  begin
    FLostTimer := FLostTimer - Dt;
    if FLostTimer <= 0 then
    begin
      FLostTimer := 0;
      FNextLevelPending := True;
    end;
    Exit;
  end;
  if FNextLevelPending then
    Exit;   // the host rebuilds the arena and resets the flag
  // any live enemy unit still stands?
  EnemyLeft := False;
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if (not U.Dying) and U.IsEnemy then
    begin
      EnemyLeft := True;
      Break;
    end;
  end;
  StructuresLeft := SiloIntact(1);
  // BeginBattle fields an enemy army, so a started match always had at
  // least one enemy unit on the field.
  if (not EnemyLeft) and (not StructuresLeft) and FGameStarted then
  begin
    FVictoryTimer := 3.0;
    PlayMenuOutcomeSfx(True, 1.0);
  end
  else if (CountTeam(False) = 0) and (not SiloIntact(0)) and FGameStarted then
  begin
    { Defeat: no player unit and no player silo left - run the three
      second countdown, then request the arena rebuild. }
    FLostTimer := 3.0;
    PlayMenuOutcomeSfx(False, 1.0);
  end;

end;
{ Plain A* move order: clears any attack target first, and also a
  standing DIG ORDER - a unit sent somewhere stops digging. }

procedure TSandboxGame.OrderSelected(TX, TZ: Integer);
var
  I: Integer;
begin
  for I := 0 to FUnits.Count - 1 do
    if (not FUnits[I].Dying) and FUnits[I].Selected and (not FUnits[I].IsEnemy) then
    begin
      FUnits[I].TargetID := 0;
      FUnits[I].AtkX := -1;
      FUnits[I].AtkZ := -1;
      FUnits[I].DigOrder := False;   // a fresh move order stops the shovel
      FUnits[I].DigJob := 0;         // ... and the dig job
      FUnits[I].InCover := False;    // moving releases the cover
      OrderUnit(FUnits[I], TX, TZ);
    end;
end;
{ HIDE HOLE order (short click of the dig tool) - every selected catling
  walks to the clicked start point and digs a small hollow there with the
  regular TryCatlingDigStep loop (the dug cells are simply removed).
  Once SBX_DIG_MAX_STEPS = 8 voxels are grabbed, each catling sets
  InCover := True and rests calmly inside its hole (no auto-fire, hidden
  from enemy auto-acquisition) until a new order releases it. TY is the
  picked surface height - informational, the hollow is dug relative to the
  catling's own standing level. }

procedure TSandboxGame.OrderSelectedDigHole(TX, TY, TZ: Integer);
var
  I: Integer;
  U: TSbxUnit;
begin
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or U.IsEnemy or (U.Kind <> sukSoldier) then
      Continue;
    if not U.Selected then
      Continue;
    U.DigOrder := True;
    U.DigJob := 1;          // hide hole: InCover when the 8 steps are done
    U.DigStepsDone := 0;    // a NEW dig command restarts the burst
    U.InCover := False;
    U.TargetID := 0;
    U.AtkX := -1;
    U.AtkZ := -1;
    U.CatState := Ord(csDig);
    U.CatT := 0.45;
    U.DesiredAngle := U.Angle;   // keep facing - the dig loop digs ahead
    OrderUnit(U, TX, TZ);   // walk there; digging starts on arrival
  end;
end;
{ TUNNEL order (drag of the dig tool) - every selected catling walks to
  DigStart first and then carves the clean 3x3 sloped bore along the line
  to DigEnd (TryCatlingTunnelStep: ramp down from the start surface to the
  floor, hold the floor, ramp back up to the end surface; the dug voxels
  are simply removed). The order ends ON ITS OWN at the line end
  (DigOrder := False, CatState = csIdle). }

procedure TSandboxGame.OrderSelectedDigTunnel(SX, SY, SZ, EX, EY, EZ: Integer);
var
  I: Integer;
  U: TSbxUnit;
begin
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or U.IsEnemy or (U.Kind <> sukSoldier) then
      Continue;
    if not U.Selected then
      Continue;
    U.DigOrder := True;
    U.DigJob := 2;          // tunnel: carve the bore along the drag line
    U.DigStepsDone := 0;
    U.InCover := False;
    { Bore profile of the drag line (see TryCatlingTunnelStep): the floor
      sits TargetDepth below the LOWER of the two picked surfaces, the
      entry / exit ramps blend between the surfaces and the floor. }
    U.DigStartX := SX + 0.5;
    U.DigStartZ := SZ + 0.5;
    U.DigStartY := SY;
    U.DigEndX := EX;
    U.DigEndZ := EZ;
    U.DigEndY := EY;
    U.DigTunY := Max(2, Round(Min(SY, EY) - 5.0));
    U.TargetID := 0;
    U.AtkX := -1;
    U.AtkZ := -1;
    U.CatState := Ord(csDig);
    U.CatT := 0.45;
    OrderUnit(U, SX, SZ);   // walk to DigStart; the lane dig starts there
  end;
end;
{ HUD query of the Dig button - True while at least one SELECTED catling
  carries the standing dig order right now. }

function TSandboxGame.AnySelectedCatlingDigging: Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 0 to FUnits.Count - 1 do
    if (not FUnits[I].Dying) and FUnits[I].Selected and (FUnits[I].Kind = sukSoldier) and (FUnits[I].DigOrder or (FUnits[I].CatState = Ord(csDig))) then
      Exit(True);
end;
{ =============================================================================
  COMMAND BAR ORDERS (bottom bar of the host; each order forwards only to
  the matching units of the current selection)
============================================================================= }

{ Plain dig order: identical to the hide-hole order except DigJob = 0 -
  the catlings shovel a shallow pit at the point without the cover rest. }

procedure TSandboxGame.OrderSelectedDigPlain(TX, TY, TZ: Integer);
var
  I: Integer;
  U: TSbxUnit;
begin
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or U.IsEnemy or (U.Kind <> sukSoldier) then
      Continue;
    if not U.Selected then
      Continue;
    U.DigOrder := True;
    U.DigJob := 0;          // plain pit: no cover rest afterwards
    U.DigStepsDone := 0;
    U.InCover := False;
    U.TargetID := 0;
    U.AtkX := -1;
    U.AtkZ := -1;
    U.CatState := Ord(csDig);
    U.CatT := 0.45;
    OrderUnit(U, TX, TZ);
  end;
end;
{ Full stop of the selection: every unit drops its path, flight target,
  attack target and dig order and releases its cover; a running zoomie
  burst of a catling ends with it. }

procedure TSandboxGame.OrderSelectedStop;
var
  I: Integer;
  U: TSbxUnit;
begin
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or U.IsEnemy or (not U.Selected) then
      Continue;
    U.Path.Clear;
    U.PathIdx := 0;
    U.HTX := -1;
    U.HTZ := -1;
    U.TargetID := 0;
    U.AtkX := -1;
    U.AtkZ := -1;
    U.DigOrder := False;
    U.DigJob := 0;
    U.InCover := False;
    if U.ZoomieTimer <> 0 then
    begin
      U.ZoomieTimer := 0;
      U.ZoomieCooldown := Max(U.ZoomieCooldown, 12.0);
    end;
    if U.Kind = sukSoldier then
    begin
      U.CatState := Ord(csIdle);
      U.CatT := 0;
    end;
  end;
end;
{ Hold position of the tanks: the hulls stop driving (path and flight
  target cleared) while the explicit attack target and the auto-acquired
  fire stay armed - a dug-in tank keeps shooting. }

procedure TSandboxGame.OrderSelectedHold;
var
  I: Integer;
  U: TSbxUnit;
begin
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or U.IsEnemy or (U.Kind <> sukTank) or (not U.Selected) then
      Continue;
    U.Path.Clear;
    U.PathIdx := 0;
    U.HTX := -1;
    U.HTZ := -1;
    U.AtkX := -1;
    U.AtkZ := -1;
  end;
end;
{ Hover in place of the helis: the flight target clears so the machines
  hold their current spot in the air. }

procedure TSandboxGame.OrderSelectedHover;
var
  I: Integer;
  U: TSbxUnit;
begin
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or U.IsEnemy or (U.Kind <> sukHeli) or (not U.Selected) then
      Continue;
    U.HTX := -1;
    U.HTZ := -1;
    U.VelX := 0;
    U.VelZ := 0;
  end;
end;
{ Combat acid hairball at a point: every selected catling whose acid
  cooldown has expired spits one arc at the target cell; not-ready
  catlings simply skip (their own cooldown keeps ticking). }

procedure TSandboxGame.OrderSelectedAcid(TX, TY, TZ: Single);
var
  I: Integer;
  U: TSbxUnit;
begin
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or U.IsEnemy or (U.Kind <> sukSoldier) or (not U.Selected) then
      Continue;
    if (U.AcidCooldown > 0) or (U.ZoomieTimer <> 0) then
      Continue;
    U.AcidCooldown := 14.0 + SBXRnd * 8.0;
    SpitAcidHairball(U, TX, TY, TZ);
  end;
end;
{ Kind bitmask of the current selection (bit 0 catling, bit 1 tank,
  bit 2 heli) - the host derives the command bar button set from it and
  the bar hides completely at zero. }

function TSandboxGame.SelectedKinds: Integer;
var
  I: Integer;
  U: TSbxUnit;
begin
  Result := 0;
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or U.IsEnemy or (not U.Selected) then
      Continue;
    if U.Kind = sukSoldier then
      Result := Result or 1
    else if U.Kind = sukTank then
      Result := Result or 2
    else if U.Kind = sukHeli then
      Result := Result or 4;
  end;
end;
{ "Shoot": every selected unit chases and engages exactly this enemy. }

procedure TSandboxGame.OrderSelectedAttackUnit(T: TSbxUnit);
var
  I: Integer;
begin
  if (T = nil) or T.Dying then
    Exit;
  for I := 0 to FUnits.Count - 1 do
    if (not FUnits[I].Dying) and FUnits[I].Selected and (not FUnits[I].IsEnemy) then
    begin
      FUnits[I].TargetID := T.Serial;
      FUnits[I].AtkX := -1;
      FUnits[I].AtkZ := -1;
      FUnits[I].DigOrder := False;   // fighting stops the shovel
      FUnits[I].DigJob := 0;         // ... and the dig job
      FUnits[I].InCover := False;    // engaging releases the cover
      OrderUnit(FUnits[I], Round(T.CX), Round(T.CZ));
    end;
end;
{ Attack-move to a point (e.g. the enemy base): the units drive there along
  A* and auto-engage everything that comes into range on the way. }

procedure TSandboxGame.OrderSelectedAttackPoint(TX, TZ: Integer);
var
  I: Integer;
begin
  for I := 0 to FUnits.Count - 1 do
    if (not FUnits[I].Dying) and FUnits[I].Selected and (not FUnits[I].IsEnemy) then
    begin
      FUnits[I].TargetID := 0;
      FUnits[I].AtkX := TX;
      FUnits[I].AtkZ := TZ;
      FUnits[I].DigOrder := False;   // attack-move stops the shovel
      FUnits[I].DigJob := 0;         // ... and the dig job
      FUnits[I].InCover := False;    // attack-move releases the cover
      OrderUnit(FUnits[I], TX, TZ);
    end;
end;
{ Short click of the Select/Shoot tool: select exactly this unit. }

procedure TSandboxGame.SelectSingle(U: TSbxUnit);
var
  I: Integer;
begin
  for I := 0 to FUnits.Count - 1 do
    FUnits[I].Selected := (FUnits[I] = U) and (not FUnits[I].Dying);
end;
{ =============================================================================
  DIRECT CONTROL TAKEOVER / RELEASE
============================================================================= }

{ Hotkey F / Control button: takes over the FIRST selected own unit (any
  kind - catling, tank or heli alike) and returns it. A dying or missing
  selection yields nil and leaves the RTS camera active. }

function TSandboxGame.ControlSelectedUnit: TSbxUnit;
var
  I: Integer;
begin
  Result := nil;
  for I := 0 to FUnits.Count - 1 do
    if (not FUnits[I].Dying) and FUnits[I].Selected and (not FUnits[I].IsEnemy) then
    begin
      { Control identity rides on the SERIAL (stable across list removals
        and index shifts); the index only mirrors the current slot and is
        recomputed from the serial after every tick's deletion pass. }
      FControlledUnitIdx := I;
      FControlledSerial := FUnits[I].Serial;
      // direct control overrides every RTS order - clear the pending
      // move / attack intents so neither the A* path nor the heli target
      // drags the unit while WASD steers it.
      FUnits[I].HTX := -1;
      FUnits[I].HTZ := -1;
      FUnits[I].TargetID := 0;
      FUnits[I].Path.Clear;
      FUnits[I].PathIdx := 0;
      Exit(FUnits[I]);
    end;
end;
{ F / Esc: hand the controlled unit back to the RTS camera. The unit keeps
  its position, heading and selection - the RTS layer simply resumes its
  regular UpdateUnits handling on the next tick without any snap. }

procedure TSandboxGame.ReleaseControl;
begin
  FControlledUnitIdx := -1;
  FControlledSerial := 0;
end;
{ The currently controlled unit (nil when the RTS camera is active or the
  identity no longer resolves to a live own unit - Update repairs that). }

function TSandboxGame.ControlledUnit: TSbxUnit;
begin
  if (FControlledSerial <> 0) then
    Exit(ControlledUnitBySerial(FControlledSerial));
  Result := nil;
end;

procedure TSandboxGame.ClearSelection;
var
  I: Integer;
begin
  for I := 0 to FUnits.Count - 1 do
    FUnits[I].Selected := False;
end;
{ SELECT ALL - tanks, catlings and helis of the player side share one
  selection; the identical orders then apply to all of them. }

procedure TSandboxGame.SelectAllOwn;
var
  I: Integer;
begin
  for I := 0 to FUnits.Count - 1 do
    FUnits[I].Selected := (not FUnits[I].Dying) and (not FUnits[I].IsEnemy);
end;
{ =============================================================================
  PICKING + QUERIES (Select/Shoot tool)
============================================================================= }

{ Finds the unit whose stamped footprint contains the given armor voxel
  (inverse of SBXLocalToWorld for the unit's current stamp rotation). }

function TSandboxGame.UnitAt(X, Y, Z: Integer): TSbxUnit;
var
  I, LX, LY, LZ: Integer;
  U: TSbxUnit;
begin
  Result := nil;
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or (U.LastOX < 0) then
      Continue;
    case U.LastRot and 3 of
      1:
        begin
          LX := U.FW - 1 - (Z - U.LastOZ);
          LZ := X - U.LastOX;
        end;
      2:
        begin
          LX := U.FW - 1 - (X - U.LastOX);
          LZ := U.FD - 1 - (Z - U.LastOZ);
        end;
      3:
        begin
          LX := Z - U.LastOZ;
          LZ := U.FD - 1 - (X - U.LastOX);
        end;
    else
      LX := X - U.LastOX;
      LZ := Z - U.LastOZ;
    end;
    LY := Y - U.LastOY;
    if (LX < 0) or (LX >= U.FW) or (LY < 0) or (LY >= U.FH) or (LZ < 0) or (LZ >= U.FD) then
      Continue;
    if U.Mask[U.LocalAt(LX, LY, LZ)] <> 0 then
      Exit(U);
  end;
end;

function TSandboxGame.UnitBySerial(ID: Integer): TSbxUnit;
var
  I: Integer;
begin
  Result := nil;
  if ID <= 0 then
    Exit;
  { Attack-target lookup (TargetID) resolves any team's unit; the
    direct-control resolution must never land on an enemy, so it goes
    through ControlledUnitBySerial below. }
  for I := 0 to FUnits.Count - 1 do
    if (not FUnits[I].Dying) and (FUnits[I].Serial = ID) then
      Exit(FUnits[I]);
end;
{ Direct-control resolution of the controlled serial: like UnitBySerial,
  but an ENEMY unit can never qualify - deleting or reordering entries of
  FUnits can therefore never transfer control to the enemy side. }

function TSandboxGame.ControlledUnitBySerial(ID: Integer): TSbxUnit;
var
  I: Integer;
begin
  Result := nil;
  if ID <= 0 then
    Exit;
  for I := 0 to FUnits.Count - 1 do
    if (not FUnits[I].Dying) and (not FUnits[I].IsEnemy) and (FUnits[I].Serial = ID) then
      Exit(FUnits[I]);
end;
{ =============================================================================
  T-1000 WRECK REFLOW (reform, pickup, merging)
============================================================================= }

{ Smallest cluster id 1..31 not used by any live unit or wreck field. The
  ids ride in the five unused spawn bits of a voxel, so 31 is the hard
  limit; 0 means "no lineage" (plain untagged behavior). }

function TSandboxGame.AllocClusterID: Integer;
var
  ID, I: Integer;
  Used: array[1..SBX_CLUSTER_MAX] of Boolean;
begin
  FillChar(Used, SizeOf(Used), 0);
  for I := 0 to FUnits.Count - 1 do
    if (FUnits[I].ClusterID >= 1) and (FUnits[I].ClusterID <= SBX_CLUSTER_MAX) then
      Used[FUnits[I].ClusterID] := True;
  for I := 0 to FWrecks.Count - 1 do
    if (FWrecks[I].ID >= 1) and (FWrecks[I].ID <= SBX_CLUSTER_MAX) then
      Used[FWrecks[I].ID] := True;
  for ID := 1 to SBX_CLUSTER_MAX do
    if not Used[ID] then
      Exit(ID);
  Result := 0;
end;

function TSandboxGame.FindWreckField(ID: Integer): TSbxWreckField;
var
  I: Integer;
begin
  Result := nil;
  for I := 0 to FWrecks.Count - 1 do
    if FWrecks[I].ID = ID then
      Exit(FWrecks[I]);
end;
{ Closes the first blueprint hole in the mask (hull cells come first in the
  local index order - exactly "half the hull plus a chain"). }

function TSandboxGame.FillMaskHole(U: TSbxUnit): Boolean;
var
  I: Integer;
begin
  Result := False;
  if (U = nil) or (Length(U.Blueprint) <> Length(U.Mask)) then
    Exit;
  for I := 0 to Length(U.Mask) - 1 do
    if (U.Blueprint[I] <> 0) and (U.Mask[I] = 0) then
    begin
      U.Mask[I] := 1;
      { the healed cell restores its proportional share of the health pool,
        so mask and pool always move together }
      if U.MaxHP > 0.0 then
        U.HP := Min(U.MaxHP, U.HP + U.MaxHP / Max(1, U.Total));
      Inc(U.Alive);
      Exit(True);
    end;
end;
{ Removes one still-filled mask voxel (donor side of the wreck merging);
  the health pool gives up its proportional share with the cell, so mask,
  pool and alive count stay in lockstep. }

function TSandboxGame.TakeMaskVoxel(U: TSbxUnit): Boolean;
var
  I: Integer;
begin
  Result := False;
  if U = nil then
    Exit;
  for I := 0 to Length(U.Mask) - 1 do
    if U.Mask[I] <> 0 then
    begin
      U.Mask[I] := 0;
      if U.MaxHP > 0.0 then
        U.HP := Max(0.0, U.HP - U.MaxHP / Max(1, U.Total));
      Dec(U.Alive);
      Exit(True);
    end;
end;
{ Settling + reform of the wreck fields. After the pause enough same-id
  voxels must have stayed near the site ("about half the hull plus a
  chain") - then the pile is consumed and an emergency tank drives on. }

procedure TSandboxGame.UpdateWrecks(Dt: Single);
var
  I, K, X, Y, Z, GX, GZ, GY, Need, Cnt: Integer;
  W: TSbxWreckField;
  U: TSbxUnit;
  S: TSBXStamp;
begin
  for I := FWrecks.Count - 1 downto 0 do
  begin
    W := FWrecks[I];
    if W.ReformT <= 0 then
      Continue; // already reformed - the field only serves part pickup
    W.ReformT := W.ReformT - Dt;
    if W.ReformT > 0 then
      Continue;
    // Tanks only: the emergency tank needs at least SBX_TANK_DRIVE_MIN of
    // the 10 blueprint voxels near the site (scaled with the small hull).
    if (W.Kind <> sukTank) then
    begin
      FWrecks.Delete(I);
      Continue;
    end;
    Need := Max(SBX_TANK_DRIVE_MIN, Round(W.Total * SBX_REFORM_MIN));
    if W.DebrisNear < Need then
    begin
      // not enough left near the site: the scattered parts stay behind as
      // real voxels (lava, acid or shelling can destroy them for good)
      FWrecks.Delete(I);
      Continue;
    end;
    // Consume the near pile: remove the ID-tagged debris over the site so
    // the reformed hull replaces it cleanly (player-built wood survives -
    // only voxels of our own cluster lineage are taken).
    GX := Round(W.CX);
    GZ := Round(W.CZ);
    GY := HeightAt(GX, GZ);
    for X := GX - SBX_WRECK_SWEEP to GX + SBX_WRECK_SWEEP do
      for Z := GZ - SBX_WRECK_SWEEP to GZ + SBX_WRECK_SWEEP do
        for Y := Max(1, GY - 9) to Min(FGridH - 2, GY + 1) do
        begin
          S.X := X;
          S.Y := Y;
          S.Z := Z;
          S.Mat := 0;
          S.Vel := 0;
          S.Payload := False;
          S.ClusterID := W.ID;
          S.DebrisClear := True;
          FClears.Add(S);
        end;
    // The provisional emergency tank: keep the first DebrisNear blueprint
    // cells (hull first, turret + barrel chain behind them).
    U := TSbxUnit.Create(W.Kind, W.IsEnemy);
    U.Serial := FNextSerial;
    Inc(FNextSerial);
    U.ClusterID := W.ID;
    U.WreckID := W.ID;
    U.CX := EnsureRange(W.CX, 2.5, FGridW - 3.5);
    U.CZ := EnsureRange(W.CZ, 2.5, FGridZ - 3.5);
    U.LastCX := U.CX;   // reform starts at rest (no speed spike)
    U.LastCZ := U.CZ;
    U.BaseY := HeightAt(Round(U.CX), Round(U.CZ)) + 1;
    if U.IsEnemy then
      U.Angle := PI
    else
      U.Angle := 0;
    U.DesiredAngle := U.Angle;   // steer target starts aligned
    U.Rot := SBXQuantRot(U.Angle);
    U.FireCd := 2.0;
    Cnt := 0;
    for K := 0 to Length(U.Mask) - 1 do
    begin
      if (U.Blueprint[K] <> 0) and (Cnt < W.DebrisNear) then
      begin
        U.Mask[K] := 1;
        Inc(Cnt);
      end
      else
        U.Mask[K] := 0;
    end;
    U.Alive := Cnt;
    { the reformed hull starts with the proportional share of the pool: a
      half wreck drives on half healthy }
    if U.Total > 0 then
      U.HP := U.MaxHP * (Cnt / U.Total)
    else
      U.HP := 0;
    U.Refresh := 12;
    U.StampDirty := True;
    FUnits.Add(U);
    StampUnit(U);
    W.DebrisNear := 0; // the pile is gone - what is left are the loose parts
  end;
end;
{ Loose-part pickup: a damaged tank driving through the collection radius
  pulls the scattered voxels of its own lineage back home (voxVel flight in
  the PLAN pass is the flavour - the clear stamp removes the debris cell,
  the filled mask hole closes the blueprint gap). }

procedure TSandboxGame.UpdatePickup;
var
  I, K, Got: Integer;
  U: TSbxUnit;
  W: TSbxWreckField;
  S: TSBXStamp;
begin
  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying or (U.Kind <> sukTank) or (U.WreckID = 0) then
      Continue;
    if U.Alive >= U.Total then
      Continue; // hull is whole - nothing to pull back
    W := FindWreckField(U.WreckID);
    if W = nil then
    begin
      U.WreckID := 0; // field disbanded
      Continue;
    end;
    Got := 0;
    for K := W.Loose.Count - 1 downto 0 do
      if Sqr(W.Loose[K].X - U.CX) + Sqr(W.Loose[K].Z - U.CZ) <= Sqr(SBX_PICKUP_RADIUS) then
      begin
        // best-effort removal of the resting debris voxel at the tracked
        // position (ID-tagged, so only our own lineage is taken)
        S.X := Round(W.Loose[K].X);
        S.Y := Max(1, HeightAt(Round(W.Loose[K].X), Round(W.Loose[K].Z)));
        S.Z := Round(W.Loose[K].Z);
        S.Mat := 0;
        S.Vel := 0;
        S.Payload := False;
        S.ClusterID := W.ID;
        S.DebrisClear := True;
        FClears.Add(S);
        if FillMaskHole(U) then
          U.StampDirty := True;
        W.Loose.Delete(K);
        Inc(Got);
        if Got >= SBX_PICKUP_PER_TICK then
          Break;
      end;
  end;
end;
{ Wreck merging: two damaged units of the same kind and team passing close
  transfer mask voxels from the weaker hull to the stronger one - two half
  wrecks can become one whole unit again. The donor always keeps at least
  the death threshold of its own blueprint. }

procedure TSandboxGame.UpdateMerging;
var
  I, J, K, Give: Integer;
  A, B, Rcv, Don: TSbxUnit;
begin
  for I := 0 to FUnits.Count - 1 do
    for J := I + 1 to FUnits.Count - 1 do
    begin
      A := FUnits[I];
      B := FUnits[J];
      if A.Dying or B.Dying then
        Continue;
      if (A.Kind <> B.Kind) or (A.IsEnemy <> B.IsEnemy) then
        Continue;
      if (A.Alive >= A.Total) or (B.Alive >= B.Total) then
        Continue; // one of them is already whole
      if Hypot(A.CX - B.CX, A.CZ - B.CZ) > SBX_MERGE_RADIUS then
        Continue;
      if A.Alive >= B.Alive then
      begin
        Rcv := A;
        Don := B;
      end
      else
      begin
        Rcv := B;
        Don := A;
      end;
      Give := Min(SBX_MERGE_PER_TICK, Min(Rcv.Total - Rcv.Alive, Don.Alive - SBX_TANK_DRIVE_MIN));

      if Give <= 0 then
        Continue;
      for K := 1 to Give do
      begin
        TakeMaskVoxel(Don);
        FillMaskHole(Rcv);
      end;
      Rcv.StampDirty := True;
      Don.StampDirty := True;
    end;
end;
{ =============================================================================
  MORTAR MATERIAL CHARGES
============================================================================= }

{ Lands a ball of the payload material one step ahead of the impact along
  the flight direction (small forward impulse); every voxel carries a little
  knockback so the ball tumbles into the trench / gate it is thrown at. }

procedure TSandboxGame.SpawnMaterialBall(PX, PY, PZ, VX, VZ: Single; AMat: Integer);
var
  Len, FX, FZ: Single;
  DX, DY, DZ, X, Y, Z: Integer;
  S: TSBXStamp;
  Puff: TSbxSteamPuff;
begin
  Len := Max(Sqrt(Sqr(VX) + Sqr(VZ)), 0.001);
  FX := PX + (VX / Len) * SBX_BALL_PUSH;
  FZ := PZ + (VZ / Len) * SBX_BALL_PUSH;
  // WEIGHT PRINCIPLE / CALM STEAM: a WATER charge hitting dry ground is the
  // one steam-capable event the CPU causes itself. We register a short,
  // harmless puff marker (the shader decides with < 0.12 whether real steam
  // voxels flash - the marker only feeds the tiny catling breath). Life
  // mirrors the shader tuning: 24u life at -2u per tick = 12 ticks = 0.48 s.
  if (AMat = SBX_MAT_WATER) and (HeightAt(Round(FX), Round(FZ)) >= FBaseH) then
  begin
    Puff.X := FX;
    Puff.Z := FZ;
    Puff.Life := 0.48;
    FSteamPuffs.Add(Puff);
  end;
  // Compact ball: offsets -2..2 with r^2 <= 5 keep a lava charge a tight
  // blob (~30 voxels), so
  // a single shot can never flood the battlefield with creeping lava.
  for DY := -2 to 2 do
    for DZ := -2 to 2 do
      for DX := -2 to 2 do
      begin
        if DX * DX + DY * DY + DZ * DZ > SBX_BALL_R2 then
          Continue;
        X := Round(FX) + DX;
        Y := Round(PY) + 2 + DY;
        Z := Round(FZ) + DZ;
        if (X < 1) or (X > FGridW - 2) or (Y < 1) or (Y > FGridH - 2) or (Z < 1) or (Z > FGridZ - 2) then
          Continue;
        S.X := X;
        S.Y := Y;
        S.Z := Z;
        S.Mat := AMat;
        S.Vel := 1 + Trunc(SBXRnd * 3);
        S.Payload := True;
        S.ClusterID := 0;
        S.DebrisClear := False;
        FWrites.Add(S);
      end;
end;
{ =============================================================================
  MAIN TICK
============================================================================= }

procedure TSandboxGame.Update(Dt: Single; const HeliInput: TSbxHeliInput; const ControlInput: TSbxControlInput);
var
  I: Integer;
  U: TSbxUnit;
  FX, FZ: Single;
  { Tree anchor cell of the per-tick trunk support check: root level,
    trunk top and the anchor column's top solid height. }
  TX, TZ, TY, TrunkTop, ColTop: Integer;
begin
  if Dt > 0.05 then
    Dt := 0.05;   // clamp the frame step - no teleports on hitches
  FBlasts.Clear;
  FWalls.Clear;
  FClears.Clear;
  FWrites.Clear;
  FDugCells.Clear;   // safety net: the host drains the list right after every Update,
                      // so anything left here is stale
  FDugHead := 0;
  Inc(FTick);

  { Per-unit MEASURED SPEED (voxels/s over the last tick) - gates the catling
    walk animation (Speed > 0.15, see UploadSdfUnits) and the track-mark
    drops (Speed > SBX_TRACK_MIN_SPEED). The laser afterglow timer counts
    down here as well, for every unit incl. the controlled. }
  if Dt > 0.001 then
    for I := 0 to FUnits.Count - 1 do
    begin
      U := FUnits[I];
      if U.Dying then
        Continue;
      { Smooth alive sync: the voxel count always mirrors the continuous
        health pool, so pickup / wreck-merge healing raises it again the
        same tick the mask holes close. }
      SyncAliveFromHP(U);
      { Previous-tick transform snapshot (start of the tick, before any
        integration): the renderer blends from these values towards the
        states the tick produces with the tick interpolation factor, so
        SDF units, headlight cones and laser origins interpolate smoothly
        at the free render rate between the fixed 25 Hz states. }
      U.PrevCX := U.CX;
      U.PrevPosY := U.PosY;
      U.PrevCZ := U.CZ;
      U.PrevAngle := U.Angle;
      U.PrevTurretYaw := U.TurretYaw;
      U.CurSpeed := Hypot(U.CX - U.LastCX, U.CZ - U.LastCZ) / Dt;
      U.LastCX := U.CX;
      U.LastCZ := U.CZ;
      if U.LaserVisTimer > 0 then
        U.LaserVisTimer := U.LaserVisTimer - Dt;
      if U.CatchCooldown > 0 then
        U.CatchCooldown := Max(0.0, U.CatchCooldown - Dt);
    end;

  // "Only Build" just switched on: remove the enemy army now - after the
  // list reset above, so its armor clears survive into this tick's upload.
  if FOnlyBuildCleanup then
  begin
    FOnlyBuildCleanup := False;
    RemoveEnemyArmy;
  end;

  // The first valid heightmap after a world rebuild starts the battle.
  if (not FGameStarted) and FHeightValid and FAwaitingTerrain then
    BeginBattle;

  { Tree anchor upkeep - runs as soon as real heightmap data exists, so a
    record whose predicted ground never matched the generated terrain
    drops on the very first tick instead of rendering a floating crown.
    A crown renders only while its anchor column still carries the
    trunk: at least the LOWER HALF of the trunk must stand, the column
    top must expose trunk WOOD or the tree's OWN foliage (plant strictly
    ABOVE the trunk span - plant at or below the trunk top is grass
    crust, never a standing trunk), the supporting surface must sit
    flush under the root level (the column top stays at the root line or
    inside the trunk span above it), and the cardinal neighbours must
    not all fall below the root level. Palms root only their lower half
    in the anchor column, so the wood rule keeps their leaning crowns
    standing while the anchor column holds. }
  if FHeightValid then
    for I := FTrees.Count - 1 downto 0 do
    begin
      TX := Round(FTrees[I].X);
      TZ := Round(FTrees[I].Z);
      TY := Round(FTrees[I].Y);
      TrunkTop := TY + Round(FTrees[I].TrunkH) - 1;
      ColTop := HeightAt(TX, TZ);
      if (ColTop < TY - 1) or (ColTop < TY + (Round(FTrees[I].TrunkH) div 2) - 1) or (FSurfaceValid and (FSurface[TX + FGridW * TZ] <> SBX_MAT_WOOD) and not ((FSurface[TX + FGridW * TZ] = SBX_MAT_PLANT) and (ColTop > TrunkTop))) or ((HeightAt(TX - 1, TZ) < TY - 1) and (HeightAt(TX + 1, TZ) < TY - 1) and (HeightAt(TX, TZ - 1) < TY - 1) and (HeightAt(TX, TZ + 1) < TY - 1)) then
        FTrees.Delete(I);
    end;

  if FGameStarted then
  begin
    FGameTime := FGameTime + Dt;
    // refresh the selection counter for the host status line
    FSelectedCount := 0;
    for I := 0 to FUnits.Count - 1 do
      if (not FUnits[I].Dying) and FUnits[I].Selected then
        Inc(FSelectedCount);
    UpdateModules;           // castle core modules follow the heightmap
    UpdateVictory(Dt);       // banner countdown + level progression
    UpdateBuriedTanks;       // freeze / free buried tanks first
    UpdateUnitSeparation;    // lateral min distance, standing too
    UpdateControlledUnit(Dt, ControlInput); // direct control of one unit
    UpdateCatlingZoomies(Dt);   // feline zoomies of the idle player catlings
    UpdateCatlingHairballs(Dt); // combat acid hairball wind-up + spit
    UpdateHeliUnits(Dt);     // sukHeli RTS flight (straight, no A*)
    UpdateUnits(Dt);
    UpdateFlashes;          // decay the radial point flash pool
    SeedPrecipitation;      // sparse rain / snow drips from the open sky
    UpdateSteamPuffs(Dt);   // age out the catling-breath puff markers
    UpdatePickup;            // T-1000 loose-part collection
    UpdateMerging;           // T-1000 wreck merging
    UpdateWrecks(Dt);        // T-1000 emergency-tank reform
    UpdateProjectiles(Dt);
    UpdateHeli(Dt, HeliInput); // only the respawn mirror lives here
    { TRACK MARKS - every ground unit that actually ROLLED (CurSpeed >
      SBX_TRACK_MIN_SPEED) drops oriented streaks about every
      SBX_TRACK_DROP_DIST voxels: a tank leaves TWO parallel chain strips
      (offset sideways +/- 1.1 voxels) plus the occasional flat dust puff
      behind it, a catling one narrow paw streak. Helis fly - no marks. }
    for I := 0 to FUnits.Count - 1 do
    begin
      U := FUnits[I];
      if U.Dying or (U.Kind = sukHeli) or (U.CurSpeed <= SBX_TRACK_MIN_SPEED) then
        Continue;
      if U.LastTrackX < -900.0 then
      begin
        U.LastTrackX := U.CX;
        U.LastTrackZ := U.CZ;
        Continue;
      end;
      if Hypot(U.CX - U.LastTrackX, U.CZ - U.LastTrackZ) < SBX_TRACK_DROP_DIST then
        Continue;
      U.LastTrackX := U.CX;
      U.LastTrackZ := U.CZ;
      FX := Cos(U.Angle);
      FZ := Sin(U.Angle);
      if U.Kind = sukTank then
      begin
        // tank: two parallel chain strips, heading-orthogonal offset
        DropTrackMark(U.CX - FZ * 1.1, U.CZ + FX * 1.1, FX, FZ, 1.05);
        DropTrackMark(U.CX + FZ * 1.1, U.CZ - FX * 1.1, FX, FZ, 1.05);
        if SBXRnd < 0.35 then
          DropDustPuff(U.CX - FX * 1.8, Max(1, HeightAt(Round(U.CX), Round(U.CZ))) + 0.6, U.CZ - FZ * 1.8, 1.6 + SBXRnd, 0.9 + SBXRnd * 0.6);
      end
      else
        DropTrackMark(U.CX, U.CZ, FX, FZ, 0.55);   // catling: narrow paws
    end;
    UpdateFx(Dt);   // age out the tracks + dust puffs
    // trigger rate-limited movement pulses while PrevCX/PrevCZ still hold tick-start positions
    UpdateMovementSfx(Dt);
    // "Only Build": no AI timers, no enemy spawns, no enemy shelling
    if (not FOnlyBuild) and (FVictoryTimer <= 0) and (not FNextLevelPending) then
      UpdateAI(Dt);
  end;

  // Retire the wrecks (their clear/debris stamps were queued this tick).
  for I := FUnits.Count - 1 downto 0 do
    if FUnits[I].Dying then
      FUnits.Delete(I);
  { Re-resolve the controlled unit from its SERIAL after any deletion (the
    FUnits indices shifted): ControlledUnitBySerial enforces not Dying and
    not IsEnemy, so removing or reordering entries can never hand control
    to another unit or to the enemy. A missing serial releases to the RTS
    camera. }
  if FControlledSerial <> 0 then
  begin
    U := ControlledUnitBySerial(FControlledSerial);
    if U <> nil then
    begin
      FControlledUnitIdx := FUnits.IndexOf(U);
      if FControlledUnitIdx < 0 then
      begin
        FControlledUnitIdx := -1;
        FControlledSerial := 0;
      end;
    end
    else
    begin
      FControlledUnitIdx := -1;
      FControlledSerial := 0;
    end;
  end
  else
  begin
    // nobody controlled: the index mirror must not dangle either
    if (FControlledUnitIdx >= FUnits.Count) then
      FControlledUnitIdx := -1;
  end;
end;
//----------------------------------------AUDIO

function TSandboxGame.ResolveSfxPath(const SubDir, FileName: string): string;
begin
  Result := ExtractFilePath(ParamStr(0)) + 'sfx\' + SubDir + '\' + FileName;
  if not FileExists(Result) then
    Result := '';
end;
{ Audio listener mirror of the render camera (voxel coordinates + the
  normalized horizontal right vector). The host refreshes it every frame;
  CalcSpatialMix reads it for every spatialized sound. }

procedure TSandboxGame.SetAudioListener(CamX, CamY, CamZ, RightX, RightZ: Single);
var
  Len: Single;
begin
  FAudioCamX := CamX;
  FAudioCamY := CamY;
  FAudioCamZ := CamZ;
  { normalize the horizontal right vector once - the pan projection then
    only costs one dot product per sound }
  Len := Max(Sqrt(Sqr(RightX) + Sqr(RightZ)), 0.001);
  FAudioRightX := RightX / Len;
  FAudioRightZ := RightZ / Len;
end;

procedure TSandboxGame.SetMasterVolume(Value: Single);
begin
  if FAudio <> nil then
    FAudio.SetMasterVolume(Value);
end;

{ Camera-relative stereo mix of a voxel-space sound position: the gain
  falls linearly from full at 18 voxels listener distance to 0.08 at 113
  voxels; the pan is the horizontal offset projected onto the listener's
  right vector, clamped to +/-0.85 so a hard side sound never fully
  vanishes from the opposite ear. }
procedure TSandboxGame.CalcSpatialMix(WX, WY, WZ: Single; out Gain, Pan: Single);
var
  D: Single;
begin
  D := Sqrt(Sqr(WX - FAudioCamX) + Sqr(WY - FAudioCamY) + Sqr(WZ - FAudioCamZ));
  Gain := EnsureRange(1.0 - (D - 18.0) / 95.0, 0.08, 1.0);
  Pan := EnsureRange((WX - FAudioCamX) * FAudioRightX + (WZ - FAudioCamZ) * FAudioRightZ, -0.85, 0.85);
end;
{ One-shot sound at a voxel position: distance gain + stereo pan follow
  the camera listener. Assumes the audio engine takes the pan as a third
  argument of PlaySoundEffect (mono / centered callers keep the plain
  two-argument call). }

procedure TSandboxGame.PlaySfx3D(const Path: string; WX, WY, WZ: Single; BaseVol: Single);
var
  Gain, Pan: Single;
begin
  if (FAudio = nil) or (Path = '') then
    Exit;
  CalcSpatialMix(WX, WY, WZ, Gain, Pan);
  FAudio.PlaySoundEffect(Path, Gain * BaseVol, Pan);
end;

procedure TSandboxGame.PlayImpactSfx(WX, WY, WZ: Single; IsMortar: Boolean; Payload: Integer; Vol: Single);
var
  Path: string;
  Idx, TryN: Integer;
begin
  if FAudio = nil then
    Exit;
  if (not IsMortar) and ((FGameTime - FLastImpactSfxTime) < 0.09) then
    Exit;

  Path := '';
  if IsMortar then
  begin
    if Payload = SBX_MAT_NITRO then
      Path := ResolveSfxPath('impact', 'mortar nitro.wav')
    else if Payload = SBX_MAT_WATER then
      Path := ResolveSfxPath('impact', 'mortar water.wav');
    if Path = '' then
      Path := ResolveSfxPath('impact', 'mortar others.wav');
  end;

  if Path = '' then
    for TryN := 0 to 7 do
    begin
      Idx := 1 + Random(4);
      if (Idx = FLastExplodeIdx) and (TryN < 5) then
        Continue;
      Path := ResolveSfxPath('impact', Format('explode %d.wav', [Idx]));
      if Path <> '' then
      begin
        FLastExplodeIdx := Idx;
        Break;
      end;
    end;

  if Path <> '' then
  begin
    FLastImpactSfxTime := FGameTime;
    { explosion / impact one-shot at the impact coordinates: distance
      attenuation + stereo pan follow the camera listener }
    PlaySfx3D(Path, WX, WY, WZ, Vol);
  end;
end;

procedure TSandboxGame.PlayMenuOutcomeSfx(Won: Boolean; Vol: Single);
var
  Path: string;
begin
  if (FAudio = nil) or FOutcomeSfxPlayed then
    Exit;
  FOutcomeSfxPlayed := True;
  if Won then
    Path := ResolveSfxPath('menu', 'won.wav')
  else
    Path := ResolveSfxPath('menu', 'lost.wav');
  if Path <> '' then
    FAudio.PlaySoundEffect(Path, Vol);
end;

procedure TSandboxGame.UpdateAmbienceSfx(Biome: Integer; Muted: Boolean; Vol: Single);
var
  WantPath: string;
begin
  if FAudio = nil then
    Exit;
  WantPath := '';
  if not Muted then
  begin
    if FWeather = 1 then
      WantPath := FRainSfxPath
    else if Biome = 1 then
      WantPath := FFarmSfxPath;
  end;
  if WantPath <> FAmbiencePath then
  begin
    FAmbiencePath := WantPath;
    if FAmbiencePath <> '' then
      FAudio.PlaySoundEffect(FAmbiencePath, Vol);
  end;
end;

procedure TSandboxGame.UpdateMovementSfx(Dt: Single);
var
  I: Integer;
  U: TSbxUnit;
  DX, DZ: Single;
  TankMoving, HeliActive, CatMoving: Boolean;
  CatFile: string;
  { Nearest moving unit of each kind (voxel coordinates) anchors the
    stereo pan + distance gain of its movement loop. }
  TankNear, HeliNear, CatNear: TSbxUnit;
  CatPan: Single;
  TG, TP: Single;
begin

  if FAudio = nil then
    Exit;

  if FAudioMuted then
  begin
    StopAllMovementSfx; // nur in UpdateMovementSfx
    Exit;
  end;

  TankMoving := False;
  HeliActive := False;
  CatMoving := False;
  TankNear := nil;
  HeliNear := nil;
  CatNear := nil;

  for I := 0 to FUnits.Count - 1 do
  begin
    U := FUnits[I];
    if U.Dying then
      Continue;
    DX := U.CX - U.PrevCX;
    DZ := U.CZ - U.PrevCZ;
    case U.Kind of
      sukHeli:
        begin
          HeliActive := True;
          if (HeliNear = nil) or (Sqr(U.CX - FAudioCamX) + Sqr(U.CZ - FAudioCamZ) < Sqr(HeliNear.CX - FAudioCamX) + Sqr(HeliNear.CZ - FAudioCamZ)) then
            HeliNear := U;
        end;
      sukTank:
        { Only a free tank that really drove counts: buried tanks stay
          silent, and the squared tick displacement must clear the range of
          the soft unit-separation nudges, so those tiny pushes never
          trigger the engine loop. }
        if (not U.Buried) and ((DX * DX + DZ * DZ) > 0.0225) then
        begin
          TankMoving := True;
          if (TankNear = nil) or (Sqr(U.CX - FAudioCamX) + Sqr(U.CZ - FAudioCamZ) < Sqr(TankNear.CX - FAudioCamX) + Sqr(TankNear.CZ - FAudioCamZ)) then
            TankNear := U;
        end;
      sukSoldier:
        if (DX * DX + DZ * DZ) > 0.0004 then
        begin
          CatMoving := True;
          if (CatNear = nil) or (Sqr(U.CX - FAudioCamX) + Sqr(U.CZ - FAudioCamZ) < Sqr(CatNear.CX - FAudioCamX) + Sqr(CatNear.CZ - FAudioCamZ)) then
            CatNear := U;
        end;
    end;
  end;

  { Hold tails: every movement loop stays alive for a moment after the
    last real move of its kind (tank 0.22 s, heli and catling 0.30 s), so
    brief path pauses and slow turn ticks do not chop the sound off. The
    heli tail follows HeliActive (a living heli keeps rotoring), the
    catling tail CatMoving. }
  if TankMoving then
    FTankMoveHold := 0.22
  else if FTankMoveHold > 0 then
    FTankMoveHold := FTankMoveHold - Dt;
  if HeliActive then
    FHeliMoveHold := 0.30
  else if FHeliMoveHold > 0 then
    FHeliMoveHold := FHeliMoveHold - Dt;
  if CatMoving then
    FCatMoveHold := 0.30
  else if FCatMoveHold > 0 then
    FCatMoveHold := FCatMoveHold - Dt;

  { Stereo pan + distance gain of every movement loop follow the NEAREST
    moving unit of its kind (CalcSpatialMix against the camera listener).
    Assumes the audio engine takes the pan as a fifth argument of
    SetLoopSound. }
  if (TankNear <> nil) and (FTankMoveHold > 0) then
  begin
    CalcSpatialMix(TankNear.CX, TankNear.PosY + TankNear.FH * 0.5, TankNear.CZ, TG, TP);
    FLastTankGain := 0.35 * TG;   // cache the live mix for the hold tail
    FLastTankPan := TP;
    FAudio.SetLoopSound(FTankMoveSnd, True, FTankMovePath, FLastTankGain, FLastTankPan);
  end
  else
    { Hold tail: the loop keeps the last live gain + pan instead of
      resetting to a fixed centre mix. }
    FAudio.SetLoopSound(FTankMoveSnd, FTankMoveHold > 0, FTankMovePath, FLastTankGain, FLastTankPan);
  if (HeliNear <> nil) and (FHeliMoveHold > 0) then
  begin
    CalcSpatialMix(HeliNear.CX, HeliNear.PosY, HeliNear.CZ, TG, TP);
    FLastHeliGain := 0.30 * TG;   // cache the live mix for the hold tail
    FLastHeliPan := TP;
    FAudio.SetLoopSound(FHeliMoveSnd, True, FHeliMovePath, FLastHeliGain, FLastHeliPan);
  end
  else
    FAudio.SetLoopSound(FHeliMoveSnd, FHeliMoveHold > 0, FHeliMovePath, FLastHeliGain, FLastHeliPan);

  // Release the catling handle only once the hold tail expired, so short
  // pauses keep the loop alive; the next fresh move picks a new random clip
  if FCatMoveHold <= 0 then
    FAudio.FreeLoopSound(FCatMoveSnd)
  else if FCatMoveSnd = nil then
  begin
    CatPan := 0.0;
    TG := 1.0;
    if CatNear <> nil then
    begin
      CalcSpatialMix(CatNear.CX, CatNear.PosY + 0.5, CatNear.CZ, TG, CatPan);
      CatPan := CatPan * 0.7;   // softer pan spread on the light paws
    end;
    if Random(2) = 0 then
      CatFile := FCatMove1Path
    else
      CatFile := FCatMove2Path;
    FAudio.SetLoopSound(FCatMoveSnd, True, CatFile, 0.22 * TG, CatPan);
  end;
end;

procedure TSandboxGame.StopAllMovementSfx;
begin
  if FAudio = nil then
    Exit;
  { the hold tails die with the loops (SetWorld resets through here too) }
  FTankMoveHold := 0;
  FHeliMoveHold := 0;
  FCatMoveHold := 0;
  FAudio.FreeLoopSound(FTankMoveSnd);
  FAudio.FreeLoopSound(FHeliMoveSnd);
  FAudio.FreeLoopSound(FCatMoveSnd);
end;

procedure TSandboxGame.SetAudioMuted(Value: Boolean);
begin
  if FAudioMuted = Value then
    Exit;
  FAudioMuted := Value;
  if FAudioMuted then
    StopAllMovementSfx;
end;

//----------------------------------------

end.

