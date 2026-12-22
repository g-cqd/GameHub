# Steam, Act of Aggression, and Runtime Optimizations on `hub-5`

Status: 2026-12-22. Runtime: `hub-5` (Wine 12.0-rc2 + DXMT) on Apple M2 Pro (16 GB UMA, macOS 27.2).

Companion docs: [`steam-light-aoa.md`](steam-light-aoa.md) (initial Steam merge & AoA notes), [`rdr2-hub5.md`](rdr2-hub5.md) (RDR2 on `hub-5` & Phase 2 ecosystem notes).

---

## 1. Fork Commits Installed in `hub-5` & `sdk/wine-12.0`

| Repo | Branch | Commit | Summary |
|---|---|---|---|
| `g-cqd/wine` | `main` | `55f5264dac1` | Packed `msync` waiter counts (skip idle `__ulock_wake`/`mach_msg2`), bounded spin + `pause`/`yield` backoff, 60 s `get_timezone_info()` cache, `registry.c` `save_period` 30 s → 300 s |
| `g-cqd/wine` | `main` | `d884967a4a7` | Notch-aware borderless fullscreen detection in `winemac.drv`, `HideDock \| HideMenuBar` presentation options |
| `g-cqd/dxmt` | `main` | `a64bd27` | `WMTStoreActionDontCare` for cleared attachments on `Render → Clear` (color) and `Render → Render` (depth/stencil/color); env-gated `DXMT_LOG_STATS=1` & `DXMT_LOG_PASSES=1` |

---

## 2. Dual-GStreamer Crash Fix (`hub-5` + `scripts/build_hub5.sh`)

- **Cause:** `hub-5/lib/wine/x86_64-unix/winegstreamer.so` and `winedmo.so` still referenced Homebrew `/usr/local/opt/{gstreamer,glib,gettext,ffmpeg}/...` and `LC_RPATH /usr/local/Cellar/gstreamer/1.28.6_2/lib`, while `hub-5/lib/external/media/plugins/*.dylib` used `@loader_path/../libgstreamer-1.0.0.dylib`. Loading two `libgstreamer-1.0.0.dylib` copies corrupted GLib `GType`, crashing `steamwebhelper.exe` (SIGSEGV in `gst_value_deserialize_with_pspec`) and making `ActOfAggressionRE.exe` fail with `winegstreamer: failed to create decodebin`.
- **Fix:** Relinked both `.so` files in live `hub-5` to `@loader_path/../../external/media/<lib>`, deleted Homebrew `LC_RPATH` entries, ad-hoc signed them, and cleared the stale `/Volumes/ExT2/GameHub/Hub/Temp/gst-registry.bin`.
- **Build persistence:** `scripts/build_hub5.sh` `build_wine()` now runs the same relink + rpath cleanup + ad-hoc sign automatically after copying from `sdk/wine-12.0` (`bash -n` verified; full rebuild script not re-run end-to-end).

---

## 3. Automatic Launcher Trimming & Detection (`launcher/hub`)

- Sending `SIGTERM` to `steamwebhelper.exe` briefly freed ~1.9 GB compressed RAM, but `steam.exe` respawned it within ~2 s (`-startcount=1`).
- Sending `SIGSTOP` (`17`) to `steamwebhelper.exe` stopped respawn cleanly:
  - `steamwebhelper.exe` CPU: `209.2% → 0.0%`
  - `wineserver` CPU: `24.9% → 7.8%`
  - `ActOfAggressionRE.exe` CPU: `321.9% → 380.5%`
  - Wired memory: `3.1 → 2.8 GB`
- Configuration in `launcher/hub`:
  - `AUTO_TRIM_PROVIDERS = {"epic", "rockstar", "steam"}`
  - `TRIM_MODE`: `steam = "suspend"` (`SIGSTOP`/`SIGCONT`), `rockstar = "kill"`, `epic = "kill"` (`SIGTERM`).
  - `trim_later` waits `TRIM_DELAY = 90` s, verifies a game for that provider is still running, applies the trim, and (in `suspend` mode) polls until the game exits before sending `SIGCONT`.
  - `quit_steam` resumes suspended `steamwebhelper.exe` before invoking `steam.exe -shutdown`.
  - CLI: `hub trim <provider> [--suspend | --kill | --resume]`.
  - `hub status` reports `trimmed: <provider> (N helper(s) suspended, M active)` or `hint: <provider> has N active helper(s)...`.

---

## 4. Wine 12.0-rc2 Runtime Optimizations (`g-cqd/wine` `55f5264dac1`)

- `dlls/ntdll/unix/msync.c` & `server/msync.c`:
  - Packed `single_waiters` (high 16 bits) and `multiple_waiters` (low 16 bits) into the existing 32-bit `multiple_waiters` shm word.
  - `signal_all()` skips `__ulock_wake()` and `mach_msg2()` when no waiters exist.
  - `waiters_inc_single` / `waiters_dec_single` use `fetch_add` / `fetch_sub` (`__ATOMIC_RELEASE` on decrements); `__ATOMIC_SEQ_CST` on `abandon_mutex`.
  - Bounded `MSYNC_SPIN_ITERS = 128` spin with `pause`/`yield` and zero-timeout guard in `msync_wait_single()`; `pause`/`yield` backoff in `msync_wait_multiple()`.
- `dlls/ntdll/unix/system.c`: 60 s cache in `get_timezone_info()`.
- `server/registry.c`: `save_period` changed from `30 * -TICKS_PER_SEC` to `(timeout_t)300 * -TICKS_PER_SEC` (eliminated `224/319` = 70% of active `wineserver` CPU samples writing 15 MB `system.reg` to ExT2).

### Measured ABAB Benchmarks (`WINEMSYNC=1`)

| Benchmark | Before | After | Delta |
|---|---|---|---|
| `ReleaseSemaphore` (500k uncontended) | `527.4 / 539.7 ms` | `217.3 / 226.3 ms` | **2.38–2.43× faster** |
| `SetEvent + ResetEvent` (500k uncontended) | `752.1 / 780.9 ms` | `435.8 / 468.8 ms` | **1.67–1.73× faster** |
| `GetTimeZoneInformation` (100k) | `348.1 / 354.7 ms` | `105.6 / 111.7 ms` | **3.18–3.30× faster** (`6/310 → 0/321` live samples) |
| `bench_spin.exe` (8 workers × 30k, 5 rounds, `herd_ms` median) | `178.26 ms` (A1), `159.78 ms` (A2) | `165.39 ms` (B1), `153.36 ms` (B2) | **−7.2% / −4.0%** |
| Live `signal_all` samples | `244` | `8` | **−96.7%** |
| Live `periodic_save` / `save_branch` samples | `224` | `0` | **−100%** |

- **Tested & reverted:** `wake_one` on `ReleaseSemaphore(1)` regressed ~18% (`135.4 → 159.9 ms`, A1/B1) in the 8-worker burst benchmark and was reverted.

---

## 5. DXMT Optimizations & Instrumentation (`g-cqd/dxmt` `a64bd27`)

- `src/dxmt/dxmt_context.cpp`:
  - `Render → Clear`: marks color attachments `WMTStoreActionDontCare` (previously depth/stencil only).
  - `Render → Render`: marks depth, stencil, and color attachments `WMTStoreActionDontCare` when `r1` immediately overwrites with `WMTLoadActionClear` (verified in pass dump: `[102] dsv=3:L1/S1 → S0` before `[103] dsv=3:L2/S1`).
  - Env-gated `DXMT_LOG_PASSES=1` one-shot pass anatomy dump.
- `src/d3d11/d3d11_swapchain.cpp`:
  - Env-gated `DXMT_LOG_STATS=1` log every 60 frames (`cmd`, `sync`, `commit`, `enc`, `drawWait`, `presWait`, `RP`, `CLR`, `RES`, `CS`, `BLT`, `stall`).
  - `launcher/hub` sets both `DXMT_LOG_STATS=1` and `DXMT_LOG_PASSES=1` when `HUB_DXMT_STATS=1` is exported.
  - Confirmed AoA is GPU-bound (`enc=0.6+2.9ms`, `cmd=1`, `sync=0`, `stall=0`, `RP=73+1`, `BLT=12`, `CS=2`).
- Rebuilt `x32` + `x64` and installed into `hub-5`.

---

## 6. Act of Aggression: Editions, Settings, Crash & MetalFX Benchmarks

### Reboot Edition vs Classic
- `ActOfAggressionRE.exe` (`38,711,000` bytes, Steam AppID `318020`): aliases `aoa`, `aoare`, `aoa-re`.
- `ActOfAggression.exe` (`37,795,032` bytes): Classic edition, discovered as `Act of Aggression Classic` (`318020-classic`), aliases `aoaclassic`, `aoa-classic`, launched directly with `steam_appid.txt = 318020`.
- `launcher/hub` filters `game_procs()` by `match_exe` so running RE and Classic are distinguished cleanly, and tracks `ActOfAggressionRE.exe` / `ActOfAggression.exe` in `GAME_PROCS["steam"]`, `SETTINGS`, and `GAME_DISPLAY_ADAPTERS`.

### `ShadowRTSize = 8192` Cold-Boot Crash
- `ACCESS VIOLATION (Reading 0x00002ec5)` (`0xc0000005` at `ntdll.dll - 0x1eecb`, caller `msvcr110.dll + 0x2b2ef`, dump `780095353_ActOfRuse Final_29.dmp`) reproduced identically on untouched baseline `ntdll.so` + `wineserver` when `Option.ini` had `ShadowRTSize = 8192`.
- Keep `ShadowRTSize = 4096`.

### Live Prefix `Option.ini` Quality Settings (ultra kept intact)
Located at `/Volumes/ExT2/GameHub/Prefix/drive_c/users/crossover/Saved Games/EugenSystems/ActOfAggression/Option.ini` (note: repo copy `launcher/settings/ActOfAggression/Option.ini` is still the older 2026-12-07 preset with `3600×2338`, `WindowFormStyle=1`, `ShadowRTSize=1024`, `MainRTAA=4`, `FxPreset=4`, `TextureAnisotropy=4`, `SSAO/SSGI/SSG=1`, `SSR=2`, `Tesselation=2`):

- Resolution / mode: `DefaultResolutionX = 2704`, `DefaultResolutionY = 1756`, `WindowFormStyle = 2`, `DesktopWidth = 3600`, `DesktopHeight = 2338`
- Quality: `ShadowRTSize = 4096`, `ShadowSmoothing = 3`, `FxPreset = 5`, `TextureQuality = 1`, `TextureAnisotropy = 8`, `MainRTAA = 2`, `SSAOQuality = 2`, `SSGIQuality = 2`, `SSGQuality = 2`, `SSRQuality = 3`, `Tesselation = 8`, `WaterQuality = 0`, `ShaderQuality = 0`, `GroundPreset = 2`, `ModelQuality = 2`, `ImpostorQuality = 0`

### MetalFX Benchmarks (M2 Pro, macOS 27.2, same map, ultra quality)

| Mode | Internal → Output | FPS | GPU | Frame Interval | Metal / App RAM |
|---|---|---|---|---|---|
| `1.0×` native (Direct) | `3600×2338` | `19.63–19.90` | `76.94 ms` | `50.24–50.94 ms` | `2.23 / 3.48 GB` |
| `1.0×` + DontCare + Wine fixes | `3600×2338` | `19.93` | `77.36 ms` | `50.17 ms` | — |
| `0.75×` windowed (Composited) | `2704×1756 → 3600×2337` | `25.53` | `56.99 ms` | `39.17 ms` | `1.87 / 3.06 GB` |
| `0.75×` fullscreen (`WindowFormStyle=2`, Direct, `--metalfx 1.3314`) | `2704×1756 → 3600×2337` | `30.70` | `47.45 ms` | `32.57 ms` | `1.83 / 3.07 GB` |
| `0.5×` fullscreen (`RetinaMode=n`, Direct, `--metalfx 2.0`) | `1800×1169 → 3600×2338` | `51.34–52.84` | `27.21–28.91 ms` | `18.92–19.48 ms` | `1.51 / 2.69 GB` |

### Double-Scaling Fix in `launcher/hub` `adapt_game_display()`
- `--metalfx 2.0`: sets `RetinaMode=n` (`1800×1169 → 3600×2338`).
- Intermediate `--metalfx` (e.g. `1.3314`): keeps `RetinaMode=y`, sets `DefaultResolutionX/Y` to `backing / f` (`2704×1756`), preserves `DesktopWidth/DesktopHeight` at actual desktop backing (`3600×2338`), and sets `WindowFormStyle = 2` for AoA (`WindowFormStyle = 1` overrode back to `3600×2338`, which DXMT then scaled to `4800×3117`).
- `adapt_profile_file()` uses `newline=""` to preserve CRLF.

Recommended launch:

```bash
./launcher/hub play aoa-re --runtime hub-5 --metalfx 1.3314
```

---

## 7. macOS Dock Hiding (`g-cqd/wine` `d884967a4a7` + Prefix Setting)

- **`winemac.drv` fixes (`cocoa_window.m`, `cocoa_app.m`):**
  - Added `screen_covered_for_fullscreen()` matching `[screen frame]` minus `safeAreaInsets.top` (2 pt tolerance) for borderless windows only.
  - `setWindowFeatures:` calls `[self updateFullscreen]` and `updateFullscreenPresentation:` when `styleMask` changes.
  - `coversMenuBarScreen` no longer relies solely on stale `fullscreen` for borderless windows.
  - `window:willUseFullScreenPresentationOptions:` and `updateFullscreenPresentation:` native-Space branch apply `HideDock | HideMenuBar` for borderless windows.
  - Temporary `/tmp/hub-dock.log` logging was removed before installing the final clean `winemac.so` into `sdk/wine-12.0` and `Runtimes/hub-5`.
- **Root cause proven by diagnostic log:** with `FullscreenMode="native"` (`style=0x4000`, `autoFS=1`), `pres` was set to `0x140a` (`FullScreen | DisableCursorLocationAssistance | HideDock | HideMenuBar`), and macOS 27 repeatedly flipped it back to `0x1404` (`AutoHideMenuBar`, dropping `HideDock`).
- **Live prefix fix:** `HKCU\Software\Wine\Mac Driver\FullscreenMode` switched from `"native"` → `"borderless"` (verified in `Prefix/user.reg`). Applies prefix-wide; revert with `FullscreenMode=native` if another game needs native Spaces.

---

## 8. Backups Cleaned Up

- Deleted `/Volumes/ExT2/GameHub/Backups/{hub5-pre-msync-opt-20261221,hub5-pre-dxmt-opt-20261221,hub5-pre-dock-fix-20261221}` and temporary AoA `Option.ini` crash/temp backups (`8192-crash-backup`, `3600x2338-backup`, `bak-20261221-*`).
- Kept `/Volumes/ExT2/GameHub/Backups/rockstar-signed-in-hub5-20261220-025020` and AoA `Option.ini` / `LastKnowGoodOptions.ini`.

---

## 9. Open & Unverified Items

- **Steam cold-start reinstall (~90–120 s):** `disable_steam_overlay()` moves 7 overlay files into `_overlay-disabled/`, causing Steam to verify and re-extract the ~238 MB client on every cold start. Switching to `dll_overrides` in `runtime/hub-rules.txt` would avoid this (not yet implemented/tested).
- **Apple Game Mode:** currently off / uninvestigated.
- **AoA GPU pass graph:** `BLT=12`, `RP=73+1` pass optimization opportunities not yet addressed; `d3d11.maxTessFactor` override not yet tested.
- **ARM64EC Wine:** planned next milestone for `hub-5`.
- **Unverified after the latest changes:**
  - `Option.ini` at `2704×1756` / `WindowFormStyle=2` with `HUB_DXMT_HUD=1` (one run logged `Setting display mode: 3600x2338@120` in `ActOfAggressionRE_d3d11.log` without HUD active).
  - Live mouse-to-edge Dock hiding confirmation with `FullscreenMode=borderless` (PID `98300` has since exited cleanly; replay saved at `2026-12-22 02:48`).
  - Full `aoa-classic` run (an older crash dump exists at `actofaggression_1461122_crash_2026_10_17T14_47_47C0.mdmp`).
  - `SIGCONT` auto-resume on natural game exit.
  - Regression checks for RDR2 and GTA V on the updated `hub-5` Wine/DXMT/borderless config.
  - End-to-end execution of updated `scripts/build_hub5.sh`.
