# GTA V (Legacy, Epic) graphics: black outlines, dark textures, texture reloading

Status (2026-11-21): **GTA V runs on DirectX 11 with MSAA off** (DirectX 10.1 drew GTA checkpoints as solid blocks, see
`tools/gtbikev-mac/README.md`). Earlier status: **GTA V runs cleanly on DirectX 10.1. The DirectX 11 failure (`itrproj`) is still open; MSAA 8x is a known crash.** Symptoms reported on this Mac (MacBook Pro, M2 Pro, 16 GB): black
strokes around shapes and polygons, textures that load, unload and load again, and effects and textures that look very dark
or black.

## What the game runs on

| Item | Value | Source |
|---|---|---|
| Renderer | `GTA5.exe` uses DXMT (Direct3D 11 on Metal), feature level 11_0 | compatdb line in `Hub/Logs/epic-*.log`; `DX_Version=2` in `settings.xml` |
| Display mode | 1920x1200, fullscreen, VSync on, Wine Retina mode on | `Documents/Rockstar Games/GTA V/settings.xml` |
| Anti-aliasing | MSAA 4x **and** FXAA on, reflection MSAA 2x, TXAA off | same file |
| Heavy settings | Tessellation very high, SSAO high, shadows high with soft shadows 2, textures High | same file |
| Memory the game sees | `DedicatedVideoMemory` = half of Metal's recommended working set = **6.36 GB**, `SharedSystemMemory` = 0, budget 12.7 GB | DXMT `src/dxgi/dxgi_adapter.cpp` (`FIXME: use a more appropriate value`); working set 12.71 GB measured on this Mac with `MTLDevice.recommendedMaxWorkingSetSize` |
| Anti-cheat | `GTA5.exe` is started by the Rockstar Launcher with `-nobattleye -noBE` | `Library/Epic/GTAV/args.txt` |

## Workaround that works: DirectX 10.1

Set the game's DirectX version to **10.1** (`DX_Version` = `1` in `settings.xml`, or Graphics > DirectX Version in game). The owner
played about 28 minutes that way (watch log 20:58-21:27, game pid 85332) with no black effects, no black foliage and no texture
reloading, and `watch_game.py` recorded no error in that run. The DX11 path is what hits the `itrproj` compile failures and the
emulated tessellation; DirectX 10.1 has no tessellation (the game then stores `Tessellation` = 0). The cost is the DirectX 11 only
features: tessellation and a few effects.

Keep `DX_Version` = `1` until the DX11 failures below are fixed. The DX11 failures are **not** fixed yet; the changes installed in
`hub-1` since (shader dump, shader-flags log line, `dxgi.maxDeviceMemory`) are tools for finding the cause, not fixes.

## Found on 2026-10-24 (second session): the settings file was never read, and what the failing shaders are

- **`dxmt.conf` was not applied.** The log line `global shader flags: 0` appeared although the file turns on three options, and
  `Found config file` never appeared. DXMT cannot open a file named with a Windows path (`Z:\Users\...`); the same file given
  as a unix path (`/Users/gc/...`) is found (checked with a small test program under the hub's Wine). `launcher/hub` now passes
  the unix path. So the earlier "`preciseDivide` does not help" result is void, and the NaN and FMA options were never tested.
- **The three failing pixel shaders** (`ps_dc953feb`, `ps_636d2c37`, `ps_673de1c7`; DXBC dumped with `HUB_DXMT_DUMP=1` and
  converted with the build's `airconv -S`) are the deferred lighting passes: each reads the multisampled G-buffer
  (`read_texture_2d_ms`) and samples one texture at `fragment_input.xy / fragment_input.w`, where the input is interpolated
  per sample (`air.sample`). That divide-then-sample pattern is the projective lookup the AGX compiler cannot link
  (`llvm.agx2.sample.itrproj`). The divide carries the fast-math `arcp` flag.
- **Test now:** `d3d11.preciseDivide = True` is on again in `launcher/settings/GTAV/dxmt.conf`. A run should log
  `global shader flags: 7` and no `Failed to create PSO`.

## Result of the first run with the settings file loaded (DirectX 11, 21:41-21:46)

`global shader flags: 3` (NaN-to-zero and FMA split on; `preciseDivide` was off because the run started before it was turned
on). The DXMT and Epic logs of that run have **no `Failed to create PSO` line**, where every earlier DirectX 11 run had two or three.
So those two options remove the compile failures. Swap still grew to 11.3 GB in the same run, so the memory problem is not
solved; `dxgi.maxDeviceMemory = 4096` is on for the next run.

## Second report: white flashes, and textures that arrive late

After the run with flags 3 the owner reported: no black textures, no magenta or white artifacts, **but the whole screen flashed
white now and then**, and **textures struggle to load**: driving along a road, the map is visible through buildings before their
textures arrive. The system log has no GPU error for that run (`IOGPU`/AGX search, 21:41-21:47).

- **White flashes.** Suspects are the two options that were on. `sampleNaNToZero` is the likelier fix for the compile failures
  (it changes the sample coordinate, so the projective pattern disappears); `defuseFma` changes the arithmetic of the lighting and
  exposure passes and could produce a very bright value. Test: flags 1 (NaN only) and see whether the flashes stop and the
  compile failures stay away.
- **Late textures.** The disk is not the limit: measured on the external NVMe (Kingston SNV2S1000G, 97 % full) with the OS cache
  bypassed, sequential reads of a game archive ran at 1.46 GB/s, random 64 KiB reads at 310 MB/s with a 0.25 ms median
  latency. Remaining suspects: the memory budget (swap reached 11 GB; `dxgi.maxDeviceMemory` lowers the budget the game
  streams to, so it is off for this test), the CPU cost of streaming and decompression under Rosetta (the game process used
  about 330 % of a 10-core CPU), and DXMT's upload path. The watcher now logs the volume's disk MB/s and page-in, swap-in and
  swap-out MB/s every 30 s; a `sample` of the game process while driving shows where its threads spend time.

## Run of 2026-10-21:58 (NaN-to-zero only, flags 1, no memory cap)

- **Artifacts:** no black textures, no magenta or white artifacts, no `Failed to create PSO`; one white flash in about five minutes
  (with both options on it was frequent). `defuseFma` is off for good; `sampleNaNToZero` stays on.
- **Late textures: it is memory, not the disk.** Every 30 s the watcher logged: the external volume with the game read only 8-45 MB/s
  (the drive can do 1.46 GB/s), while the internal disk moved 100-600 MB/s: that is paging. Page-ins ran at 50-400 MB/s, swap grew to
  11 GB, and the game's resident size stayed at 100-670 MB. The streaming is waiting for memory.
- **Where the memory goes** (`top`, after the game had stopped): the Epic launcher stack about 5.4 GB (Epic launcher, six web helper
  and overlay processes; about 4 GB of it compressed), the eight pi sessions about 2.9 GB, two swift builds about 1.5 GB,
  WindowServer 1 GB. The game's own Metal memory is wired, about 6 GB. A 16 GB Mac has no room for all of it.
- **Test in progress:** `launcher/hub trim epic` stops the Epic stack after the game has started; check that the game survives
  and that the page-in rate falls.

## Run of 2026-10-24 22:19 (flags 1): magenta and white lattices, and the Epic trim

- **New artifact.** Screenshots 22:21:43 and 22:22:16 show thin axis-aligned lines forming a lattice, magenta on the exhaust smoke
  behind a car and white on the driver's hands (a similar magenta lattice was in the 20:56 DirectX 11 run). They are the pixels that
  were black outlines before the NaN option: a lighting or particle pass computes garbage there. DirectX 10.1 never showed them,
  so the cause is in a DirectX 11-only (probably compute or MSAA) path. DXMT sets the fast-math flags `contract`, `reassoc` and
  `arcp` on pixel and compute shaders; the new option `d3d11.strictMath` removes all three. It is on for the next run.
- **Trim.** `launcher/hub trim epic` stopped 17 Epic processes 360 s into the run; the game kept running and swap fell from
  12.4 GB to 9.4 GB within a minute. Swap rose again later (14.8 GB at 22:28); the late-texture symptom has not been rechecked.

## Run of 2026-10-24 22:37 (flags 9: NaN-to-zero and strict math)

`d3d11.strictMath` did **not** remove the lattices: screenshots 22:40:08 (magenta on exhaust smoke) and 22:40:55 (white on the
driver's hands and forearms) look the same as before. It is off again. The run lasted 5.5 minutes, so the Epic trim (360 s) fired
after the game had stopped and tested nothing. The owner could not turn MSAA off from the in-game menu, so `settings.xml` was edited
with the game closed: `MSAA` and `ReflectionMSAA` are 0 (FXAA stays on); the previous file is `settings.xml.msaa4-lattice-20261024`.
Test: do the lattices disappear without MSAA? If they stay, the next suspects are the particle quality setting and DXMT's handling of
compute-shader output that a later pass reads (a missing barrier would give tile-shaped garbage).

If the DirectX 11 artifacts cannot be fixed, DirectX 10.1 remains the clean way to play (see above).

## Result: MSAA off removes the lattices (run of 2026-10-24 22:51, DirectX 11)

With `MSAA=0` and `ReflectionMSAA=0` (FXAA on), NaN-to-zero on and strict math off, the owner saw **no more magenta or white
artifacts**. So the lattices come from DXMT's handling of GTA V's multisampled deferred path, not from fast-math. The working
combination is saved as `launcher/settings/GTAV/settings.xml` (a reference copy; the game owns the live file, edit it only with
the game closed). Fixing 4x MSAA itself is not done; it is not needed to play.

The Epic trim fired at 22:57:43 (6 min 15 s into the run, 17 processes) and the game kept running to its end at 23:00. Before the
trim swap was 10.9 GB and page-ins 25-80 MB/s; after it swap was 7.4 GB and page-ins 4-18 MB/s. `launcher/hub play gtav` now stops the
launcher 90 s after the game process appears (`--keep-launcher` to prevent that); when starting from the Epic window yourself, run
`launcher/hub trim epic` once the game is on screen.

## Fixing MSAA: where the lattices come from (work in progress)

Facts from the dumped shaders (5,047 converted with `airconv -S`): 330 pixel shaders run per sample (`air.sample_id`), 243 of them read
the multisampled stencil, and the lighting shaders that first failed to compile (`dc953feb`, `636d2c37`, `673de1c7`) are per-sample light-volume
passes: they read the multisampled G-buffer with the sample index, read stencil bit `0x08` as a material flag, and take the screen
position from a sample-rate interpolant. The lattices appear on skin and exhaust smoke only, and only with MSAA.

Bisect: `debug.skipPixelShaders` (new DXMT option) drops all draws of the three shaders above for the next run with MSAA 4. If the
lattices disappear, they come from those passes; if not, the cause is elsewhere in the multisampled path (stencil view of the
multisampled depth, a missing barrier, or the resolve). Other tests to run one at a time: MSAA 2, and the stencil channel
(`.y` in the shader against Metal's stencil view returning red).

## What the first DXMT log showed (2026-10-24, `Hub/Logs/dxmt-gtav/GTA5_d3d11.log`)

| Log line | Meaning | Likely effect |
|---|---|---|
| `Failed to create PSO ... Undefined symbols: llvm.agx2.sample.itrproj.1xf` for pixel shaders `ps_636d2c37...` and `ps_dc953feb...`, then `Skipping draws whose render pipeline failed to compile` | Apple's GPU compiler (AGX, M2 Pro) turned a divide of two interpolants into a projective texture sample it cannot link. DXMT sets the fast-math `arcp` (allow reciprocal) flag on pixel and compute shaders, which permits that rewrite. Every draw with those shaders is dropped | **Missing effects and surfaces that stay black or very dark.** This is the strongest lead |
| `maxtessfactor(15) is too large for a mesh pipeline. Clamping to 8` (25 times) | DXMT emulates tessellation with mesh shaders and caps the factor at 8, the game asks for 15 | Less tessellated terrain and props; not a source of black pixels |
| `Unsupported border color (1, 0, 0, 0)` | Metal has three border colors; DXMT falls back to opaque white, so a single-channel depth lookup still reads 1 | Probably harmless for shadow maps; wrong for a colour texture |
| `Unknown interface query ...`, `MakeWindowAssociation: Ignoring flags 1` | Queries for interfaces DXMT does not implement | None seen |

No line mentions the texture reloading, so that stays a memory-budget hypothesis (below).

**Result of the first fix attempt (same day, from the `Hub/Logs/epic-*.log` of the session, which also holds DXMT's output):** with
`d3d11.preciseDivide` on, the same two shaders failed again and a third one (`ps_673de1c7`) joined them. So the `arcp` theory is
wrong or incomplete; the option is off again in `dxmt.conf`. The failing pattern is probably Apple's compiler rewriting a
projective texture lookup (it is an AGX backend error on macOS 27.2 beta 26B5112a), not something DXMT's fast-math flags
cause. Next step: dump the DXBC of those three shaders and see which sample they use.

**MSAA 8x crashes the game.** After the in-game graphics settings were raised, `settings.xml` had `MSAA=8` and `ReflectionMSAA=8`;
the log then shows `CreateMTLTextureDescriptorInternal: sample count 8 is not supported` and the game dies with an access
violation in `GTA5.exe` (mtld3d log: `fault outside d3d9.dll: code=0xc0000005`). Metal on this GPU has no 8-sample textures, and the
game offers 8x anyway. Keep both at 4 or lower. The file was reset to 4 and the broken one is saved next to it as
`settings.xml.msaa8-crash-20261024`.

DXMT's own log file (`Hub/Logs/dxmt-gtav/GTA5_*.log`) was truncated at every launch and written only at exit; it now appends and
flushes each line (DXMT branch `gtav-precise-divide`).

The fix for the first row was a new DXMT option, `d3d11.preciseDivide` (branch `gtav-precise-divide` in the DXMT fork, installed
in `hub-1`; the previous `d3d11.dll` and `winemetal.so` are in `Backups/hub-1-dxmt-before-precise-divide-20261024/`). It is on for
`GTA5.exe` in `launcher/settings/GTAV/dxmt.conf`. Check after a restart of the game that `GTA5_d3d11.log` no longer has the
`Failed to create PSO` lines. If it still has them, send the new log.

## Hypotheses, in the order to test them

1. **Black outlines and black effects (also after the fix above): NaN or infinity in a shader.** On Apple GPUs a NaN in a texture coordinate or a fused
   multiply-add gives black pixels, typically at geometry edges and in post-processing. DXMT has two switches for it,
   `d3d11.sampleNaNToZero` and `d3d11.defuseFma`; the BF3 tuning in this project turns both on. They are now on for
   `GTA5.exe` in `launcher/settings/GTAV/dxmt.conf`. Test: play with them on, then set both to `False` and compare.
2. **Black outlines: the MSAA resolve.** The game uses MSAA 4x and FXAA together. Test: set MSAA to Off in the game (FXAA
   stays) and look at the same scene.
3. **Texture reloading: the memory budget.** The game sizes its texture streaming from the 6.36 GB it is told it has, and the
   same unified memory also holds the frame buffers (MSAA 4x multiplies them), the shadow maps and the game's own
   RAM. With other heavy processes running, macOS also compresses and swaps (swap was 2 GB used of 3 GB). Test: lower the
   texture quality one step or turn MSAA off, close other heavy processes, and watch whether textures still reload.
4. **Dark picture: the HDR path of the XDR display.** DXMT can report an HDR output on this panel. Test:
   `dxgi.forceSDR = True` in the same file.
5. **MetalFX.** Not involved in the reports above (they predate it). Judge it separately: start with `hub play gtav --metalfx
   1.875` and compare; MetalFX is applied to `GTA5.exe` only and the factor multiplies the game's 1920x1200.

## How to test one change at a time

1. Edit `launcher/settings/GTAV/dxmt.conf` (DXMT reads it when the game starts) or the in-game graphics settings.
2. Start the game from the Epic launcher, or with `launcher/hub play gtav`. Do not change the launcher session in between.
3. Look at the same place each time. Note the three symptoms separately.
4. DXMT writes its warnings to `Hub/Logs/dxmt-gtav/GTA5_d3d11.log` and `GTA5_dxgi.log` (level `warn`); an unsupported format or
   feature would show there. Send those files with the result.

## Not tried yet

- Changing what DXMT reports as video memory (the 6.36 GB is a fixed fraction in DXMT's source, not a setting).
- Comparing with `dxgi=wined3d` for `GTA5.exe`; the Rockstar Launcher needs wined3d on OpenGL already, GTA V itself has not been
  run on it.
