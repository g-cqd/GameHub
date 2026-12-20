# Red Dead Redemption 2 on `hub-4` (Wine 11.23 + D3DMetal 4.0b2)

Date: 2026-12-06  
Hardware: Apple M2 Pro (16-core GPU, 16 GB unified memory), macOS 27.2, 5K display (logical 2560×1440 @ 60 Hz)  
Runtime: `/Volumes/ExT2/GameHub/Runtimes/hub-4`

## Runtime stack (`hub-4`)

Assembled via `scripts/assemble_runtime.sh` (ADR-0008, replacement runtime; `hub-2` kept as fallback):

- **Wine:** fork `restore-20261205` (Wine 11.23 `756eab544ef` + restored GameHub fixes from `backup/pre-rebase-20261204` + Wine 11.23 Rockstar/D3DMetal fixes below)
- **D3DMetal:** 4.0b2 CrossOver SDK glue (`lib/wine/dxgi/d3dmetal/*` + `lib/external/libd3dshared.dylib` + `D3DMetal.framework`), chosen per-exe via `runtime/hub-rules.txt` (ADR-0019)
- **mtld3d:** 0.16.0 rebuilt in `production` profile (fat LTO, `rustc 1.100.1`)
- **DXMT / compatdb / media:** DXMT from `build/dxmt`, `compatdb.so` (12-04), GStreamer/DMO media bundle relinked via `scripts/bundle_media.py`
- **Prefix:** `/Volumes/ExT2/GameHub/Prefix` backed up as an APFS clone to `Backups/prefix-before-hub4-20261206-000026` (excluding 121 GB Rockstar game data) and updated via `wineboot -u` with `USER=crossover`.

## Wine 11.23 fixes required for Rockstar Launcher & D3DMetal 4.0b2

1. **Prefix user (`launcher/hub`):** Wine 11.23 honors `USER` directly when populating `ProfileImagePath` instead of CrossOver's `crossover` default. Setting `USER=crossover` in `session_env()` keeps existing Rockstar saves/settings/launcher auth under `drive_c/users/crossover/`.
2. **Rockstar Games Launcher OpenGL D3D10.1 (`dlls/wined3d/adapter_gl.c`, `glsl_shader.c`):** Upstream Wine 11.23 requires `ARB_polygon_offset_clamp` and `EXT_shader_integer_mix` for SM4 / D3D10.1, neither of which macOS OpenGL 4.1 exposes. That dropped Apple GPUs to FL 9.3 and broke `Launcher.exe`. Relaxing both checks (restoring CW HACK 23019) restores FL 10.1 and Rockstar Launcher startup.
3. **D3DMetal `winemac.drv` ABI (`dlls/winemac.drv/`):** Expanded `macdrv_functions` from Wine 11.23's 10-entry DXMT table to CrossOver's 24-entry (192-byte) table, 120-byte `dxmt_win_data` layout, and user-mode registry callbacks (`RegCreateKeyExA`, `RegOpenKeyExA`, `RegQueryValueExA`, `RegSetValueExA`, `RegCloseKey`).
4. **D3DMetal shared-GSBASE mode (`dlls/ntdll/`):** Upstream Wine 11.23 swaps `GSBASE` to the Windows TEB in guest PE code and only restores macOS `pthread_teb` inside syscalls/unixcalls. D3DMetal 4.0b2 calls directly from PE code into `libd3dshared.dylib` / `D3DMetal.framework` (and Apple compiled out `getenv("D3DM_WINE_UNIX_CALL")` in release builds), which crashes `libpthread` in `Thunk_Thread`. Adding `macos_shared_gs` (auto-enabled when `hub_rules_dll_dir()` contains `d3dmetal`, or via `WINE_MACOS_SHARED_GS=1`) keeps `GSBASE == pthread_teb` with `Tib.Self`, `ThreadLocalStoragePointer`, and `Peb` mirrored there, plus CrossOver's `localtime()` → `localtime_r()` hook so macOS libc never clobbers `%gs:0x60` (TSD slot 12 / PEB) and zeroes `%gs:0x60` on thread exit.
5. **MetalFX Temporal (`runtime/hub-rules.txt`):** `RDR2.exe` gets `env=D3DM_ENABLE_METALFX=1`, exposing Apple MetalFX Temporal through D3DMetal's `nvngx.dll` / DLSS path.

## Fullscreen & DualShock 4

- **Fullscreen at 2560×1440 on a 5K display:** With `RetinaMode="y"`, a 2560×1440 swapchain occupies the top-left quarter of a 5120×2880 panel. Setting `"RetinaMode"="n"` under `[Software\\Wine\\Mac Driver]` in `Prefix/user.reg` makes 2560×1440 fill the entire display in **Direct** presentation mode (no compositor overhead).
- **DualShock 4 (Bluetooth `054C:05C4`):** `launcher/hub` already sets `Hidraw=1` for `RAW_PAD_PROVIDERS = {"rockstar"}` (`docs/hub/rdr2-dualshock.md`). Verified live in-world on `hub-4`: PlayStation prompts (Triangle/Square/Cross/Circle) appear cleanly with no Xbox flicker.

## Measured performance (in-world, Saint Denis / swamp area, `hub-4`)

| Resolution & Scaling | Graphics Preset | Presentation | Metal / App RAM | GPU Time | Measured FPS |
|---|---|---|---|---|---|
| 3840×2160 native (1:1) | All Ultra | Direct | 6.23 / 11.46 GB (7.5 GB swap) | 122.4 ms | **8.2 FPS** |
| 3840×2160 + MetalFX Temporal Perf (1920→3840) | All Ultra | Direct | 6.23 / 11.29 GB | 88.5 ms | **9.4 FPS** |
| 3840×2160 + MetalFX Temporal Ultra Perf (1280→3840) | All Ultra | Direct | 6.23 / 12.48 GB (Metal 3: 6.31 / 10.48 GB) | 72.4–73.9 ms | **13.4–13.8 FPS** |
| 2560×1440 + MetalFX Temporal Perf (1280→2560) | High + Ultra textures | Direct (Retina `y`) | 3.57 / 9.51 GB | 20.16 ms | **46.2 FPS** |
| 2560×1440 + MetalFX Temporal Perf (1280→2560) | Ultra textures + tuned High/Med | Direct fullscreen (`RetinaMode=n`) | 3.70 / 8.70 GB | 16.65 ms | **59.4 FPS** |
| **2560×1440 native (1:1, no scaling)** *(chosen)* | **Ultra textures + tuned High/Med** | **Direct fullscreen (`RetinaMode=n`)** | **3.76 / 9.57 GB** | **26.38 ms** | **37.5 FPS** |

Key takeaways:
- Note on RDR2 `system.xml`: RDR2 uses `<dlssQuality>` (`0`=Perf, `1`=Balanced, `2`=Quality, `3`=UltraPerf, `5`=Off) to actually activate DLSS/MetalFX; setting `<dlssIndex value="0" />` alone while leaving `<dlssQuality value="0" />` keeps MetalFX Performance active.
- Native 4K Ultra is bottlenecked by both GPU ALU (Ultra shadows, unclamped volumetric raymarch, water physics 4, tree tessellation) and 16 GB unified memory pressure (7.5 GB swap).
- Keeping **Textures Ultra** + **16× AF** + **High tessellation / ambient lighting / particles / decals / POM / deepsurface** with **Medium shadows / volumetrics / SSAO / trees** and **Low water reflection/refraction & reflections** at **native 2560×1440** (`dlssIndex=0`, `dlssQuality=5`, `fsr2Index=0`, `TAA Medium`, `vSync=0`) delivers crisp native 1440p image quality at ~37.5 FPS with 3.76 GB Metal memory and comfortable RAM headroom; enabling MetalFX Performance (`dlssIndex=3, dlssQuality=0`) on the same preset reaches **59.4 FPS** (16.65 ms GPU).

## Rockstar launcher hanging at start-up (fixed 2026-12-06)

In about a quarter of `hub-4` sessions the launcher never showed its window ("no connection", or nothing loads) and the game launch was dropped. Every such session's log has the same `wine-crash` in `SocialClubHelper.exe` (`libcef.dll`): Chromium's stack sampler copied a suspended thread's stack from its `Rsp` up to its stack base and hit the stack's no-access bottom page. `hub-2` never showed it in 15 sessions.

Cause: Wine 11.23 on macOS returns from a syscall in two steps, first moving `%rsp` past the syscall frame, then making the Mach call that points GSBASE back at the TEB. A suspend signal delivered at the exit of that call made `GetThreadContext` report `%rip` in `ntdll.so` and `%rsp` on the kernel stack, just below the thread's Windows stack. A test program (`SuspendThread` + `GetThreadContext` on a looping thread) got such a context 4 times in 900; CrossOver's Wine 11.0 does not switch GSBASE, so it has no such window.

Fix: Wine fork `restore-20261205` commit `b915aae6b8f` moves a thread caught in that window back to the start of the return sequence, inside the syscall, before suspending it (0 bad contexts in 1800). The hub also restarts the launcher once if its main window does not open within 120 s.

Clearing the Social Club renderer caches (done at every launcher start) is harmless but was not the cause.
