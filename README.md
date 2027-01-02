# Skia GPU Catling Command v0.71

<img height="250" alt="CatlingCommand_Icon" src="https://github.com/user-attachments/assets/a1ac82a8-1318-4f69-b340-e91df3c2b3e8" />


A 3D falling-sand sandbox and real-time strategy game built with Delphi (FMX), Skia4Delphi, and OpenGL 4.3 compute shaders. Command **Catlings**, **Tanks**, and **Helicopters** across a destructible voxel battlefield, jump straight into any unit with direct control, or just mess around with sand, water, lava, acid, oil, wood, and explosives.  
   
**Min requirements:** Intel Core m3 (ASUS UX305CA 8gb(but not needed for cc), dual-core, fanless) :D yea hes doing it still too. (no, not the big maps)      
               
[![Ask DeepWiki](https://deepwiki.com/badge.svg)](https://deepwiki.com/LaMitaOne/Skia-GPU-CatlingCommando)    

<img height="400" alt="Unbenannt" src="https://github.com/user-attachments/assets/b2661cc3-d98c-438b-a290-50afa3124a8d" />
     

Sample Videos:  
v0.65: https://youtu.be/wTthjL_Swos  
v0.6: https://youtu.be/9XfNDzpTM_0  
v0.4: https://youtu.be/YC0kA5TJYKI     
   
### Under the Hood
* **Pure Delphi + Skia4Delphi + OpenGL 4.3 Compute**: No external game engine runtime; simulation, raymarching, lighting, and UI run natively in Win64 Delphi with `Skia4Delphi` compositing.
* **GPU cellular-automata & 3D DDA raymarching**: Falling sand, liquids, fire, lava, acid, explosions, and crater carving run directly in OpenGL 4.3 compute shaders using ping-pong `std430` SSBOs and race-free `atomicCompSwap` updates, rendered via real-time 3D DDA raymarching with async PBO readback.
* **Depth-occluded point-splat pipeline**: Units, helicopters, rocket silos, and dynamically scanned `Models\` `.glb` props render from cached point clouds with per-unit animation, slope alignment, and pre-sized GPU buffers supporting up to `1000` units per side (`2000` total, default `256`).
* **Decoupled background simulation**: Heavy GPU compute and physics stay off the UI thread behind explicit locks, keeping input, camera control, and the Skia HUD responsive even on integrated graphics (tested on a Ryzen 4500U).
* **Lightweight audio & portable data**: SFX and optional ambience loops stream via `MiniAudio4Delphi`, while placed Build props serialize to compact UTF-8 JSON with relative `Models/` paths. (work in progress)

<img height="250" alt="download" src="https://github.com/user-attachments/assets/6cdccda7-e808-44f3-9dab-179c70079e27" />

512 × 64 × 288 (9,437,184 live 3D falling-sand voxels) running at 40 FPS on integrated graphics — AMD Ryzen 5 4500U.   


## Features

### Destructible 3D Falling-Sand Battlefield
* **Live GPU voxel physics**: Sand, salt, gunpowder, and collapsed rubble slide into natural 3D piles; liquids flow and displace each other; fire, lava, and acid react with wood, plants, and oil; explosions carve real craters into the terrain.
* **Seeded arenas, biomes & dam breach**: Random terrain layouts with flat bases, sand-castle walls, dunes, hills, sealed lake basins, river trenches, sand fords, oasis trees seated on locally flat ground, a **Snow** biome (bright compacted surface crust over dark subsoil), and an optional curved destructible retaining dam holding back an elevated reservoir with a dry upper-bank terrace and connecting ramp.
* **OpenRA map import**: Load and cycle maps from `OpenRAMaps\` via **Load OpenRA Map** in the HUD toolbar (with a **Download OpenRA** link in **Settings**), mapping `DESERT`, `TEMPERAT`, and `SNOW` / `WINTER` tilesets, water, clear ground, road lanes, cliff plateaus, `mpspawn` base/silo sites, destructible voxel trees, low `mtWall` fences, and `mtNitro` / `mtOil` barrel clusters onto the active grid.
* **Scalable world sizes**: Presets starting at `64`-wide compact worlds up to `2048x48x2048`—including tall cubic compact arenas (`96x96x96` and `128x128x128`)—with bottom-up `FGridY`-anchored terrain heights and a transparent, material-colored minimap.
* **Build tab props & symmetric army caps**: Dynamic subfolder scanning under `Models\` with live 3D ghost preview, middle-click rotation (`15°` steps), left-click placement on `TerrainY`, multiselect with bottom-bar `Destroy` / blast damage, and portable JSON export/import; **Settings** exposes a symmetric `Units/Side` cap (`100`, `200`, `256`, `500`, `750`, `1000`, default `256`) shared equally by player and enemy. (work in progress)
* **Level progression & sandbox mode**: Clearing all enemy ground units, helicopters, and structures triggers a `VICTORY` banner and advances to a fresh seeded arena; **Only Build** turns off enemy AI, spawns, and incoming fire so you can experiment freely.


<img height="300" alt="Wallpaper" src="https://github.com/user-attachments/assets/2ab00b3c-430d-423b-ab35-1633903c926e" />


### Units & Direct Control
* **Shared RTS roster & symmetric caps**: Select, Shift-select, or box-select any number of **Catlings**, **Tanks**, and **Helicopters** without a selection cap (the HUD header shows the true `SELECTED` total, displaying up to `12` individual HP bars plus a `+%d more` summary), spawn more anytime with **Catling +**, **Tank +**, and **Heli +**, and fight enemy forces with **Ratlings** plus patrolling and reinforcing helicopters with 3D separation under the shared `Units/Side` limit (`100`, `200`, `256`, `500`, `750`, or `1000`; default `256`).
* **Catlings & Ratlings**: Loaded from `models\toon_cat_free.glb` and `models\Rat.glb` as solid shaded, depth-occluded splats with per-unit Catling coat colours (ginger, brown, slate grey, warm cream), tabby stripes, front eyes, procedural diagonal leg stride, subtle body bob, speed-scaled tail wag, diegetic glowing tail HP bars driven by `hpRamp(hpf)`, **Tactical Zoomies** speed bursts, and combat **Acid Hairballs**.
* **Tanks**: Muted dark camo, chamfered side skirts, rear engine louvers, team-colored side shield plates, rotating turrets, rear spine health bars, terrain slope alignment (`pitch` and `roll`), dual track marks on sand, and a buried state—pile enough bulk material over a tank and it gets stuck until Catlings dig it free and tow it back onto level ground.
* **Helicopters**: Fly straight over trenches, water, and sand piles without pathfinding detours, tilting forward in flight, casting angled searchlights at dusk and night, spinning a side-mounted vertical tail rotor, and showing damage on their rotor tint.
* **Direct unit takeover**: Press **F** (or click **Control**) to steer the selected Catling, Tank, or Helicopter directly with `WASD` and 3D mouse aiming (tracked by unit serial so losing a unit never hands control to an enemy); press **F** or **Esc** to hand it right back to RTS command.
* **Team debris**: Destroyed units scatter loose team-colored armor cubes that fall and settle on the sand.

### Digging, Rocket Silos & Mortars
* **Dig & 3x3 sloped tunnels**: Short-click or dig close to a buried tank to send Catlings to excavate a rounded bowl pit, free trapped vehicles, and tow them onto open dry ground; click and drag to carve a clean `3x3` sloped bore (`TargetDepth = 5.0` voxels with smooth entry/exit ramps) so Catlings and Tanks travel along the tunnel floor beneath intact overhead roofs.

<img height="150" alt="Unbenannt" src="https://github.com/user-attachments/assets/274e1b06-30d0-40d0-8601-bd36079437e5" />   
<br>    
<em>Rare picture of a flooded hidden Catling attack tunnel (most who saw it never came back).</em>    

<br><br>
    
* **Destructible rocket silos**: Each base has a rocket silo anchor on the ground rendered cleanly from oblique to overhead views. While your silo stands, **Mortar** launches sky-clamped parabolic arcs of **Blast**, **Sand**, **Water**, **Oil**, **Lava**, or **Nitro** with volumetric fire-and-smoke trails across the map at your crosshair (damaging and destroying units as well as placed Build-tab props within the blast radius); lose the silo and mortar fire locks (`SILO LOST`) until reset.


<img height="300" alt="Unbenannt" src="https://github.com/user-attachments/assets/2ac5bad0-303e-4be8-ba61-64262c5c1515" />

### Lighting, Weather, Audio & Visual Styles
* **Dynamic time of day**: Adjustable `TimeOfDay` (`Morning`, `Day`, `Evening`, `Night`) drives world-anchored sun angle, sky gradient, horizon tint, directional vehicle headlights, angled helicopter searchlights, and balanced radial blast and muzzle flashes on voxels and units.
* **Clouds, weather & Fog of War**: Multi-altitude drifting cloud decks visible from both top-down and upward views, `WeatherMode` (`Auto`, `Clear`, `Rain`, `Snow`), and Fog of War with dark mist banks that hide enemy overlays and minimap dots outside active sight.
* **Sound effects & ambience**: Randomized explosion and payload-specific mortar impact sounds (`sfx\impact\`), looping unit movement sounds (`sfx\move\`) that stop on arrival or destruction, optional `rain.wav` and `farm.wav` ambience loops (`sfx\ambience\`), and match outcome cues (`sfx\menu\`).
* **Selectable render styles**: Switch live between **Voxel** (crisp edges with rock strata on steep cliffs and softer neighborhood normals on natural ground), **Brick** (top-face studs and subtle plastic specular), and **Toon** (three-band cel shading with ink outlines).
* **Context command bar, ground feedback & tabbed sidebar**: A semi-transparent dark rounded bottom-center command bar appears whenever friendly units or placed Build-tab props are selected (showing `Move`, `Stop`, `Control`, `Clear` plus unit-specific `Dig`, `Tunnel`, `Trap`, `Acid`, `Mortar`, `Hold`, `Attack`, and `Hover` buttons for units, or batch actions starting with `Destroy` for selected props), alongside flat ground selection rings tinted by health (green to amber to red), hull wear and cracks, fading track marks and dust puffs, a compact semi-transparent HP stack opposite the dockable sidebar (showing the true `SELECTED` count, up to `12` individual bars, and `+%d more`), and **Play** / **Settings** / **Build** tabs whose options persist across resets and new seeds (with the info/FPS overlay toggleable in **Settings**).


<img height="300" alt="1" src="https://github.com/user-attachments/assets/31119409-ef60-4ee8-b413-42f2464ad4bf" />


## Controls

* **Left click / drag**: Paint the active material, fire the mortar in **Mortar** mode, place the active **Build** prop preview on `TerrainY`, click-, Shift-, or box-select units and placed props in **Select** mode, or click near a spot or buried tank (hole / rescue dig) or drag (tunnel) in **Dig** mode.
* **Right click**: Quick move or attack order in RTS mode; cancels **Dig** mode or active **Build** prop placement preview.
* **Middle click**: Rotate the active **Build** prop ghost preview by `+15°` (drag to orbit camera).
* **Right / middle mouse drag**: Orbit camera.
* **Mouse wheel**: Cursor-anchored zoom toward the point under the pointer (or scroll the world-size and **Build** prop lists).
* **WASD / Arrow keys**: Pan camera, or steer the controlled unit.
* **G**: Dig ahead while in direct control.
* **Q / E**: Adjust camera height, helicopter altitude, or catling actions in direct control.
* **Delete**: Destroy currently selected **Build** props (also available via `Destroy` in the bottom-center action bar).
* **F / Esc**: Enter or exit direct control on the selected unit (or cancel an active pick or **Build** placement mode).
* **F1 – F4**: Build/RTS, Mortar, Heli, and Only Build modes.
* **Home**: Reset camera view.


## Running

Open the included project files in Delphi (Win64, FMX with Skia4Delphi) or launch the bundled executable on a system with OpenGL 4.3 support.

## License

Apache 2.0


**latest Updates:**  

## v0.71

### Gameplay, Units & Physics

- **Mortar flak, payload damage & dam crest hits (`uSkiaCatlingCommandGame.pas`):**
  - Sampled all four surrounding height cells (`Floor`..`Ceil`) per projectile substep so arcing mortar rounds catch narrow dam crests instead of sinking inside.
  - Applied scaled splash damage to all units on material mortar impacts (`Nitro 1.0`, `Lava 0.65`, `Oil 0.35`, `Sand 0.20`, `Water 0.10`), regardless of Fog of War.
  - Added direct mid-air mortar flak hits on helicopter hulls and upward flame/blast plume reach (`14.0` voxels for Nitro, `7.0` for standard and lava mortar blasts) against low-hovering helicopters.
- **Catling mid-air mortar interception (`uSkiaCatlingCommandGame.pas`):**
  - Descending mortar rounds roll once per shell for a `22%` jump-catch by nearby Catlings (`4.5 s` cooldown, short vertical hop, crater cancelled, and scaled self-damage of `12%` standard, `25%` lava, or `35%` Nitro).
- **One-way tank separation & deeper crater rescue (`uSkiaCatlingCommandGame.pas`):**
  - Prevented lighter units from pushing tanks during idle separation, pathing, approach, or digging, and pinned buried or actively excavated tanks in place.
  - Increased `TryCatlingDigStep` clearing from `3` to `6` cells per step while keeping `BT.BaseY` intact so rescued tanks never sink deeper.
- **Heli flight collision, tree cleanup, unit limits & match states (`uSkiaCatlingCommandGame.pas`):**
  - Added a 4-step terrain ridge sweep along direct-control helicopter movement so fast flight stops ahead of steep mountains.
  - Removed `FTrees` records when lower trunks are hit by blasts or surrounding slope columns erode away.
  - Raised `SBX_MAX_PLAYER_UNITS` to `112` and `SBX_MAX_ENEMY_UNITS` to `16`.
  - Respawned enemy forces and cleared outcome timers when exiting `Only Build`, and added a `3.0 s` defeat countdown (`FLostTimer`) when the player silo and all player units are lost.

### Controls, UI, Maps & Fog of War

- **Skia intro, mode switching & helicopter direct control (`uSkiaCatlingCommand3D.pas`):**
  - Integrated the Skia intro splash (`Yutani.SkiaIntro.pas`) on startup.
  - Clicking a mortar charge activates Mortar mode directly, and clicking a material returns to Build mode while leaving `Only Build` active.
  - Removed the separate helicopter interior button: pressing Direct Control once enters normal exterior view on the helicopter, pressing a second time switches to cockpit view (hiding the controlled helicopter hull and shadow), and pressing a third time exits Direct Control.
- **Fog of War, targeting & maps (`uSkiaCatlingCommand3D.pas`):**
  - Filtered unspotted enemy Ratling `.glb` models in `UploadModels` and enemy contact shadows in `UploadShadows` through `EnemyHiddenByFog`.
  - Added a target crosshair over visible enemy units and bases when units are selected or Acid is armed, a `YOU LOST` banner matching `VICTORY`, compact and rectangular OpenRA-style map presets sorted by size (starting at `64x48x64` and `16:9`-like ratios, with `-` / `+` stopping at the smallest and largest entries without wrapping), and steady reservoir inflow after a dam breach.

### Shaders, Audio & Performance

- **Rotors, silos, shadows & atmosphere (`uSkiaCatlingCommand3DShaders.pas`, `uSkiaCatlingCommand3D.pas`):**
  - Replaced filled rotor discs with slim two-blade spinning rotors (`17.3` main, `27.7` tail) featuring dark outer borders and full-span HP colour fills.
  - Removed the floating Fog of War mist plane at `75%` grid height, dark silo smoke puffs, and the inner `dcap` disc inside `evalSiloSDF`.
  - Anchored contact shadows directly under `(X, Z, groundSurfaceY)` so ellipses never jump across elevation changes.
  - Reduced clear-weather cloud coverage (`covK = 0.14`), soft-compressed stacked beam/trail glow (`fxGlow`), gated headlights behind `gDusk > 0.15`, switched ground normals to `NEIGH6`, capped unit SDF traces at `56` steps, and lowered `MAX_MODEL_PTS` from `4000` to `2000`.
- **Tank movement audio (`uSkiaCatlingCommandGame.pas`):**
  - Raised the tank displacement threshold in `UpdateMovementSfx` from `0.0004` to `0.0225`, ignored buried tanks, shortened `FTankMoveHold` to `0.22 s`, and cached `FLastTankGain` / `FLastTankPan` (and heli equivalents) during hold decay.



## v0.7

<img width="273" height="206" alt="Unbenannt" src="https://github.com/user-attachments/assets/e759f695-8795-4d3f-8c9f-681554ccde73" />

## New Features & Gameplay
- **OpenRA Map Import (`uOpenRAMapLoader.pas`, `uSkiaCatlingCommandoGame.pas`, `uSkiaCatlingCommando3D.pas`):**
  - Hardened `map.yaml` indentation parsing (spaces and tabs) and clamped `Bounds` cleanly inside map dimensions.
  - Mapped `TOpenRAMapData` onto the active voxel grid (`DESERT`, `TEMPERAT`, `SNOW` / `WINTER`), converting water, clear ground, road lanes, and raised cliff plateaus.
  - Placed actors relative to map bounds (`mpspawn` base/silo sites, destructible voxel trees on flat dry ground, low `mtWall` fences, and `mtNitro` / `mtOil` barrel clusters).
  - Added `'Load OpenRA Map'` cycling button in the HUD toolbar and `'Download OpenRA'` (`https://openra.net`) in Settings.
- **3x3 Sloped Tunnels & Floor Navigation (`uSkiaCatlingCommandoGame.pas`):**
  - Replaced self-blocking wall/spoil writes in `TryCatlingDigStep` and `TryCatlingTunnelStep` with a clean `3x3` sloped bore carved strictly via `FDugCells` (`TargetDepth = 5.0` voxels, smooth entry/exit ramps).
  - Added `FloorAt(X, Z, RefY)` so Catlings and Tanks stay on the carved tunnel floor beneath intact overhead roofs instead of popping up to the surface.
  - Updated crater rescue towing so freed friendly Tanks are pulled smoothly onto open dry ground while relaxing `Pitch`, `Roll`, and heading back to level.
- **Context-Sensitive Bottom-Center Unit Command Bar (`uSkiaCatlingCommando3D.pas`, `uSkiaCatlingCommandoGame.pas`):**
  - Added a semi-transparent dark rounded command strip centered inside the usable 3D viewport (never overlapping the sidebar), shown only while friendly units (`Side = 0`) are selected.
  - Dynamically populates shared actions (`Move`, `Stop`, `Control`, `Clear`) plus unit-specific controls (`Dig`, `Tunnel`, `Acid` for Catlings; `Mortar`, `Hold` for Tanks; `Attack`, `Hover` for Helis).
- **Catling Zoomies & Combat Tuning (`uSkiaCatlingCommandoGame.pas`):**
  - Added Catling Zoomies bursts with faster movement and tail wagging.
  - Toned down combat acid hairball frequency and splash impact.

## Visuals, Models & Shaders
- **`.glb` Catlings & Ratlings (`models\toon_cat_free.glb`, `models\Rat.glb`):**
  - Switched loader to `TMeshParticlePoint` from the `models\` directory, removed debug `mesh_names.txt` dumping, and aligned upright orientation separately for Catlings (`ASide = 0`) and Ratlings (`ASide = 1`).
  - Replaced thin white point dots with solid shaded splats, per-unit coat colours (ginger, brown, slate grey, warm cream), tabby stripes, and front eyes.
  - Added procedural leg stride, subtle body bob, and speed-scaled tail wag without skeletal rigs.
  - Replaced the floating back HP bar with a diegetic glowing tail HP gauge driven directly by `hpRamp(hpf)`.
- **Scene Depth Occlusion (`uSkiaCatlingCommando3DShaders.pas`):**
  - Stored raymarched scene depth (`min` of voxel terrain and SDF hits) so `.glb` unit splats occlude behind tanks, helis, silos, trees, and blocks.
- **Silo & Heli Fixes (`uSkiaCatlingCommando3DShaders.pas`):**
  - Fixed `evalSiloSDF` ring/bevel overlaps and corrected `UNIT_SCALE` distance scaling so the Silo stays intact across oblique and overhead camera angles without hiding Tanks or Helis.
  - Repositioned the Heli tail rotor to the side of the vertical tail fin spinning in the vertical `XY` plane.


## v0.65

## Graphics, Shaders & Camera
- **Volumetric mortar fire trail:** Replaced jagged Skia polylines with soft GPU glow trails (`projTrailGlow` in `SRC_RENDER`) using forward ray projection, proper backward ballistic arc (`- 0.5 * g * t^2`), hot white-yellow core, orange-to-ember fade, warm smoke, and smooth turbulence.
- **Tamed laser and impact brightness:** Lowered laser core, halo, spark, and `flashLightAt` intensities without altering daytime lighting or overall scene contrast.
- **Slope-safe tree placement:** Tree placement checks neighboring column flatness (`<= 1` voxel) and seats trunks cleanly above the highest neighbor column so trees never spawn inside mountain slopes.
- **Ground selection rings & diegetic HP/wear:** Removed floating 2D rings and bars above units; added flat ground rings tinted by health (green -> amber -> red), extended `SDF_UNIT_FLOATS` to `15`, added hull grime/cracks, health-dimmed catling eyes (`SM_EYE`), rear tank spine bars (`evalTankSDFPR`), damage-tinted heli rotors (`SM_ROTOR`), and muted dark camo.
- **Semi-transparent HP stack:** Placed compact HP bars strictly for selected player units (`U.Selected and not U.IsEnemy`) along the bottom corner opposite the docked sidebar.
- **Heli SDF & world visibility:** Fixed heli sphere-trace coverage and axial normal offsets, guarded `skyBlend` against overwriting hit SDF units, and improved close-up silo visibility plus the dam plateau and connecting ramp.
- **Clouds, lighting & edge smoothing:** Blended multi-layer cloud decks smoothly, anchored time-of-day sun lighting and cloud shadows to world space instead of camera angle, fixed far-distance and 30/45 FPS white-screen flicker, and smoothed oblique voxel edges via higher idle resolution plus 4-tap edge-aware AA.
- **Cursor-anchored zoom (Supreme Commander style):** Zoom-in glides smoothly toward a stable horizontal plane beneath the cursor without snapback; initial, reset, and resize camera views frame the friendly base at ground height.

## Gameplay & Controls
- **Unit balance & responsiveness:** Quadrupled unit durability again (`SBX_UNIT_VOXEL_HP = 16`), raised catling speed (`SBX_SOLDIER_SPEED = 8.0`), added sub-tick transform interpolation (`PrevCX`/`PrevPosY`/`PrevCZ`), and enabled 3D mouse aiming in direct control for catlings and helicopters.
- **Heli behavior & direct-control safety:** Added 3D separation between helicopters, stabilized altitude under direct control, and tracked controlled units by `FControlledSerial` so losing a unit never transfers control to an enemy.
- **Projectile & mortar physics:** `Detonate` reads the payload stored at launch (`P.Payload`), and projectiles plus line-of-sight checks test more finely against ridges and slopes.
- **Digging & UI:** Removed spoil piles behind digging catlings, bound `G` to dig in direct control, and hid the info/FPS overlay by default (toggleable in Settings).

## Audio (Sonniss WAVs)
- **Impacts & mortars:** Wired randomized `explode 1.wav` through `explode 4.wav` (avoiding back-to-back repeats) plus payload-specific `mortar nitro.wav`, `mortar water.wav`, and `mortar others.wav` under `sfx\impact\`.
- **Movement loops with immediate stop:** Added `SetLoopSound` / `FreeLoopSound` in `Yutani.Audio` and wired `tank.wav`, `heli.wav`, and randomized `cat 1.wav` / `cat 2.wav` under `sfx\move\` in `TSandboxGame` (stopping immediately on waypoint arrival or destruction).
- **Ambience & match outcome:** Added optional `FileExists`-guarded `rain.wav` and `farm.wav` under `sfx\ambience\` (kept out of the repository) plus one-shot `won.wav` / `lost.wav` under `sfx\menu\`, alongside per-sound cooldowns to prevent overlapping spam.

<img height="300" alt="2" src="https://github.com/user-attachments/assets/8283ed16-29cf-4d33-9263-8b4775773f0b" />


## v0.6

### Gameplay & Units
- Units automatically target and fire on the opposing rocket silo when in weapon range.
- All units (tanks, Catlings, helicopters) now have 4x higher durability.
- Tanks route around deep water and prefer dry ground, roads, and bridges over shallow crossings; Catlings swim across water when needed.
- Tanks navigate slopes and ramps more smoothly and slide along steep edges instead of getting caught.
- Building overhead structures such as wood roofs no longer teleports ground units onto the roof.
- Walls and dams take lasting damage from artillery, tank shells, and rockets while remaining tougher than wood and soil.
- Unsupported wood and wall overhangs collapse as debris after explosions.
- Enemy Catlings are styled as Mouselings with rounded ears, a tapered snout, and a long trailing tail.

### World, Weather & Visuals
- Terrain generation blends calm plains, lakes, meandering rivers, distinct hills, and wider base-to-base roads.
- Added physical snow (`mtSnow`) that settles on terrain and roofs and melts near fire, lava, blasts, or warm midday sun.
- Replaced the 2D rain and snow overlay with physical open-sky precipitation rendered as visible falling droplets and snow powder.
- Clouds remain at a fixed world altitude independent of terrain changes below.
- Trees support local hit damage: canopy hits shed and ignite foliage, while trunk hits sever the upper tree into falling wood.
- Varied unclipped SDF tree silhouettes (broadleaf, conifer, umbrella) with leafy bump detail and natural foliage palettes.
- Tank shells and mortar rounds leave colored flight trails matching the selected payload type.
- Unit headlights cast clearer forward beams in daylight and weather.
- Water surfaces retain blue color and reflections across distance without washing into the sky gradient.

### UI & Audio
- Select tool is active on startup.
- Added a `Unit Control` group header above the spawn buttons that switches directly to the Select tool.
- Renamed the `Reset` button to `Reset Level`.
- Added an FPS cap selector (`30`, `45`, `60`, `90`, `120`, `240`) in the `Settings` tab.
- Added basic sound-effect playback for unit spawns and tree/Catling crushes.

<img height="500" alt="download" src="https://github.com/user-attachments/assets/b7370e72-9136-4e64-80a5-a8062f64877d" />

## v0.5

### World, Terrain & Biomes
- Re-anchored terrain baseline to `FGridY div 3` (bottom-up) with sealed lakebed floors (`Y = 0..2`) and clamped column peaks (`[3, FGridY - 6]`) so `192+` maps keep open sky headroom
- Added tall cubic compact world presets (`96x96x96` and `128x128x128`)
- Added optional dam-breach arena layout with a curved destructible retaining wall (`mtWall` / `mtSoil`), elevated `DamWaterY` reservoir, and dry upper-bank terrace for enemy base and ground spawns
- Added snow biome (`Biome = 3`) with a cool white surface crust over dark subsoil so blasts and digging expose dark craters
- Added softer `3x3x3` neighborhood normals on natural ground and horizontal sedimentary rock strata on steep cliffs (faded by `dAA`)
- Scaled initial camera orbit distance to map size (`~0.72 * Max(FGridX, FGridZ)`)

### Lighting, Sky & Weather
- Added adjustable `TimeOfDay` (`0.0 .. 24.0 h` with `Morning 8.0`, `Day 13.0`, `Evening 18.5`, `Night 23.0` presets) driving sun angle, sky gradient, horizon tint, and smooth dusk/night transition
- Replaced omni-directional unit ground glow with directional forward headlight cones for ground vehicles and angled downward searchlights for helicopters (with exponential roll-off)
- Added short-lived radial blast and muzzle flash point lights (up to 8 concurrent flashes) on voxels and SDF units
- Added two-sided, multi-altitude drifting cloud clusters visible from both top-down RTS angles and upward valley/tunnel views
- Added Fog of War with interpolated visibility, dark rolling mist banks across day and night, and hidden enemy overlays/minimap markers outside active sight
- Added `WeatherMode` (`Auto`, `Clear`, `Rain`, `Snow`) with fine parallaxed rain streaks and small drifting snowflakes

### Units, Gameplay & Digging
- Added enemy helicopters with patrols, combat AI, searchlights, reinforcement production, Fog of War filtering, and Victory tracking
- Added terrain slope alignment (`pitch` and `roll` clamped to `+-0.55 rad`) for ground units plus uphill speed scaling and steep cliff blocking
- Added `VICTORY` banner and automatic next-level progression (`3.0 s` countdown once all enemy air, ground, and structure targets are cleared)
- Clamped ballistic missile arcs inside sky headroom without detonating airborne shots at `FGridY - 1`
- Shaped Catling `Dig` into rounded bowl pits with scattered rear spoil mounds, and lined Catling tunnels (`TryCatlingTunnelStep`) with destructible `mtWall` ceiling and side shoring
- Added hybrid SDF tree canopies with gentle wind sway, plus extra bevels, rear engine louvers, and team-colored side shield plates on SDF tanks

### UI, Settings & Performance
- Added two-tab right-hand panel (`Play` and `Settings`) backed by `TCommandSettings` (`TimeOfDay`, `RenderStyle`, `WeatherMode`, `ShowClouds`, `EnableFogOfWar`, `CameraSpeed`, and mouse/wheel invert flags), preserved across resets and new seeds
- Added `RenderStyle` selector (`Voxel`, `Brick` with top-face studs and plastic specular, and `Toon` cel-shading with ink outlines)
- Lowered minimap opacity so terrain reads clearly underneath
- Added `4x4x4` brick occupancy skipping, dirty-brick wake tracking, compact local AO taps, and `0.75x` dynamic render scaling strictly during active camera movement

<img height="500" alt="Unbenannt" src="https://github.com/user-attachments/assets/1c745e46-eeed-4611-8dba-b7f71110c4c4" />


### Built From / Evolution
*Catling Command* is the direct result and convergence of my previous Delphi / Skia / GPU experiments:

- **[Skia-RTS-Game](https://github.com/LaMitaOne/Skia-RTS-Game)** (C&C-style RTS controls, A* pathfinding, AI skirmish combat, destructible environments & thread-safe particle physics)
- **[Skia-Voxel-Comanche](https://github.com/LaMitaOne/Skia-Voxel-Comanche)** (dynamic terrain destruction, permanent bomb craters, helicopter flight physics & transparent water layer)
- **[Skia-GPU-Powder-3D](https://github.com/LaMitaOne/Skia-GPU-Powder-3D)** (OpenGL 4.3 compute cellular-automata pipeline, race-free `atomicCompSwap` planning, 3D DDA raymarching & async PBO readback)


----

Includes:
- **Royalty free audios from** ( https://pavsmusic.com )
- **3D Models by**  https://kenney.nl/  
- **Some Audios from Sonniss #GameAudioGDC Bundle (2026)** ( https://sonniss.com ) — royalty-free game audio   
- **[Skia CustomThreadedBase](https://github.com/LaMitaOne/SkiaCustomThreadedBase)**  
- **[MiniAudio for Delphi (3D Spatial Audio, MP3/WAV/FLAC & DSP)](https://github.com/LaMitaOne/MiniAudio4Delphi)**       
- **[TinySoundFont for Delphi](https://github.com/LaMitaOne/TinySoundFont4Delphi)**     
- **[Yutani.Audio out of Yutani Engine repo](https://github.com/LaMitaOne/Yutani-Building-better-worlds)**     
- **[OpenRA-Map-Loader](https://github.com/LaMitaOne/OpenRA-Map-Loader)**
- **[Yutani-Skia-Holographic-Splash](https://github.com/LaMitaOne/Yutani-Skia-Holographic-Splash)**     

----

more Catlings:

- [SkiaDesktopPetBase](https://github.com/LaMitaOne/SkiaDesktopPetBase) — Skia Desktop Pet
- [Skia-MegaCatling](https://github.com/LaMitaOne/Skia-MegaCatling) — 2D MegaCatling (Megaman platformer/shooter)
- [SkiaLemmings](https://github.com/LaMitaOne/SkiaLemmings) — 2D Lemmings/Worms/Portal/Touch hybrid
- [Skia-A-Cats-Life](https://github.com/LaMitaOne/Skia-A-Cats-Life) — 2.5D Isometric cat game
- [Skia-GPU-Catlings](https://github.com/LaMitaOne/Skia-GPU-Catlings) — 2D Lemmings(Catlings)/Worms/Portal/Touch hybrid GPU Version
    
Catling Command Itch.io:    
https://lamitaone.itch.io/catling-command   
