# Red Dead Redemption 2 on `hub-5` (Wine 12.0-rc2 + DXMT v0.81 + mtld3d v0.19.1 + D3DMetal 4.0b2)

Date: 2026-12-20  
Hardware: Apple M2 Pro (10-core CPU, 16-core GPU / `Apple8`, 16 GB unified memory), macOS 27.3 (`26E161`), external 4K/120Hz TV (`display 2`, mirrored with MacBook `display 1`)  
Runtime: `/Volumes/ExT2/GameHub/Runtimes/hub-5`  
Prefix: `/Volumes/ExT2/GameHub/Prefix` (`USER=crossover`)

---

## 1. Final Working Stack (`hub-5`)

All four in-house forks were backed up (`backup/pre-rebase-20261220`), rebased onto latest upstream while preserving all GameHub patches, rebuilt from source, and assembled into `/Volumes/ExT2/GameHub/Runtimes/hub-5`:

| Component | Repo | Upstream Base | Updated Local HEAD | Notable Changes |
| :--- | :--- | :--- | :--- | :--- |
| **Wine** | `/Users/gc/Developer/g-cqd/gamehub-stack/wine` | `athei/arm64-patched` (**Wine 12.0-rc2**) | `3e60cf98119` (`main`) | Rebased all 33 GameHub fixes (`hubrules`, D3DMetal/GFXT 24-entry `macdrv_functions` + `macos_shared_gs`, OpenGL D3D10.1 CW HACK 23019, Rosetta `rewind_syscall_return`, font cache, F13–F20 mouse buttons, WineKit) onto Wine 12.0-rc2; added `vodka-macos` bounded `ntdll` `spin_lock` backoff (`aaa2d87fe76`), `WINE_COMPUTERNAME` override (`052c56b8515`), Wine 12 `macdrv_send_mouse_input` (`db9b1d470de`), Highball `0015` CoreAudio half-period I/O buffer (`6592396528b`), Highball `0018` macOS `phys_footprint` commit charge (`8adc7fc00c5`), Highball `0034` dual-stack IPv4-on-IPv6 socket options (`2d8b16d360d`), and macOS versioned `/zoneinfo/` auto-resolution (`3e60cf98119`). |
| **DXMT** | `/Users/gc/Developer/g-cqd/gamehub-stack/dxmt` | `upstream/main` (**v0.81**, `f9bff57`) | `afd2afd` (`main`) | Rebased `airconv` GS mesh varying fix onto DXMT v0.81; rebuilt `x64`, `x32`, `winemetal.so`, and `d3d12.dll`. |
| **mtld3d** | `/Users/gc/Developer/g-cqd/gamehub-stack/mtld3d` | `upstream/main` (**v0.19.1**, `19efe9ce`) | `daf8f332` (`main`) | Rebased 12 GameHub commits, adapted `FarCry2` `AppProfile` to v0.19 `identities` pin API (`4b817c98`), added `d3d8` to `windows-x64`/`windows-x86` targets (`daf8f332`); rebuilt production `windows-x86`, `windows-x64`, `unix-x64`. |
| **x87sidecar** | `/Users/gc/Developer/g-cqd/gamehub-stack/x87sidecar` | `upstream/master` | `a4c4f86` (`main`) | Already at latest upstream commit & binary. |
| **D3DMetal** | CrossOver 26.3 **4.0b2** | `libd3dshared.dylib` (241,888 B) + `D3DMetal.framework` (7,578,032 B) | Clean ABI-matched | Installed cleanly in `hub-5/lib/wine/dxgi/d3dmetal/` and `hub-5/lib/external/`. |

Verification: `./launcher/hub doctor` passes all checks on `hub-5`; `codesign -v` passes (`CS_VALID=1`) on `hub-5/bin/wine` and `hub-5/bin/wineserver`.

---

## 2. Session Forensics: How Every Failure Was Diagnosed and Solved

### 2.1 Corrupted `hub-4` D3DMetal Installation (4.0b4 ABI Mismatch)
- **Symptom:** `hub-4` failed to initialize D3D12/D3DMetal games after a Dec 18 GTA VI test.
- **Evidence:** `/Volumes/ExT2/GameHub/Runtimes/hub-4/lib/external/D3DMetal.framework` (11.6 MB) and `libd3dshared.dylib` had been overwritten with **GPTK 4.0b4**, which requires CrossOver Preview's newer `WineEventCallbacks2_0` / `GFXT_Initialize` ABI (`0x1c`–`0x24` callback slots) absent from Wine 11.23 / Wine 12.0-rc2 `winemac.so`.
- **Fix:** Restored clean ABI-matched **D3DMetal 4.0b2** into both `hub-4` (from `D3DMetal.framework.b2` + `hub-3/lib/external/libd3dshared.dylib.4.0b2`) and `hub-5`.

### 2.2 DHCP Hostname Drift Breaking Wine DPAPI (`Failed to import profile`)
- **Symptom:** `socialclub_launcher.log` logged `Failed to import profile` when attempting to load `Documents/Rockstar Games/Social Club/Profiles/DFCFE973/profile.dat`.
- **Evidence:** Diffing `Prefix/system.reg` against `Backups/prefix-before-hub4-20261206-000026/system.reg` revealed `ComputerName` had changed from `"MBP23"` to `"MacBook-Pro"` after Wi-Fi DHCP changed macOS's `hostname`. `wineboot` overwrote `HKLM\System\CurrentControlSet\Control\ComputerName` on every boot, invalidating DPAPI-encrypted Rockstar profile files.
- **Fix:**
  1. Added `WINE_COMPUTERNAME` environment variable support to `programs/wineboot/wineboot.c` (`052c56b8515`).
  2. Exported `"WINE_COMPUTERNAME": os.environ.get("HUB_COMPUTERNAME", "MBP23")` in `launcher/hub`'s `wine_env()`.
  3. Verified `Failed to import profile` disappeared immediately (`COMPUTERNAME=MBP23`).

### 2.3 Rockstar Games Launcher Sign-In `#1.000.7` (Root Cause & Verified Fix)
- **Symptom:** Signing in inside `Launcher.exe` (self-updated to `1.0.111.3202` / `socialclub.dll 2.4.0.319` / CEF Chromium `143.0.7499.193`) failed every time with:
  ```json
  HTTP 400
  {"message":"Sorry, we are unable to handle your request at this time.","data":{"errorUrl":null,"errorCode":"1.000.7","logId":"..."}}
  ```
  even on a fresh IP and while the exact same account signed in cleanly in a macOS browser.
- **Evidence (captured live via temporary `--remote-debugging-port=9222` on `SocialClubHelper.exe`):**
  1. `POST https://signin.rockstargames.com/api/launcher/login/launcher` enforces **both Google reCAPTCHA Enterprise (`SCORE` mode) and Castle.io (`X-Castle-Request-Token` via `cw.js`/`csw.js`)**.
  2. **Timezone mismatch:** `Intl.DateTimeFormat().resolvedOptions().timeZone` reported **`"Europe/Budapest"`** while the Mac and IP geolocation were **`"Europe/Paris"`** (`FR;IDF`). Wine's `dlls/ntdll/unix/system.c` failed to match macOS's `/var/db/timezone/zoneinfo/Europe/Paris` against `/usr/share/zoneinfo`, found no `HKLM\Software\Wine\TimeZoneMap` in the older prefix, and picked the first alphabetical UTC+1 zone (`Central Europe Standard Time` → Budapest) ahead of `Romance Standard Time` (Paris).
  3. **Impossible screen geometry:** `Prefix/user.reg` had `"LogPixels"=dword:000000c0` (192 DPI) alongside `"RetinaMode"="n"`, causing Chromium to report `screen = 960×540` (`dpr=2`) — smaller than the launcher's own `700×547` window (`window.innerHeight > screen.height`).
  4. **Impossible GPU fingerprint on Windows NT:** DXMT defaults to `VendorId=0x106B`, `DeviceId=0x0000`, so WebGL reported `ANGLE (Apple, Apple M2 Pro (0x00000000) Direct3D11 vs_5_0 ps_5_0, D3D11)` alongside `Windows NT 10.0; Win64; x64`, and DXMT lacked `DXMT_ALLOW_CROSS_PROCESS_SWAPCHAIN=1` for Chromium's out-of-process GPU swapchain.
  5. **Prior workaround broke CEF:** Removing the earlier `SocialClubHelper.exe` `wined3d --disable-gpu` override restored clean hardware WebGL/ANGLE.
- **Fixes applied & persisted:**
  1. **Timezone:** Deleted `Central Europe Standard Time` and `Central European Standard Time` from `HKLM\Software\Microsoft\Windows NT\CurrentVersion\Time Zones`, populated `HKLM\Software\Wine\TimeZoneMap` (`"Europe/Paris"="Romance Standard Time"`), populated full `HKLM\System\CurrentControlSet\Control\TimeZoneInformation` (`Bias=-60`, `ActiveTimeBias=-60`, `StandardName`/`TimeZoneKeyName="Romance Standard Time"`, `DaylightName="Romance Daylight Time"`), and exported host `TZ` in `launcher/hub`. Verified with `WINEDEBUG=+ntdll` and CDP (`Intl.DateTimeFormat().resolvedOptions().timeZone === "Europe/Paris"`).
  2. **DPI / Screen size:** Set `LogPixels=96` (`0x60`) in `HKCU\Control Panel\Desktop`, `HKCU\Software\Wine\Fonts`, and `HKLM\System\CurrentControlSet\Hardware Profiles\Current\Software\Fonts`.
  3. **GPU Spoof + Cross-Process Swapchain:** Installed `launcher/settings/Rockstar/dxmt.conf` → `C:\Program Files\Rockstar Games\Social Club\dxmt.conf`:
     ```ini
     dxgi.customDeviceDesc = NVIDIA GeForce RTX 3070
     dxgi.customVendorId = 10de
     dxgi.customDeviceId = 2484
     ```
     and added to `runtime/hub-rules.txt` (synced to `hub-5/share/wine/hub-rules.txt`):
     ```
     name=rockstar-social-club-ui;exe=SocialClubHelper.exe;dxgi=dxmt;env=DXMT_ALLOW_CROSS_PROCESS_SWAPCHAIN=1;env=DXMT_CONFIG_FILE=C:\Program Files\Rockstar Games\Social Club\dxmt.conf
     ```
  4. **Result:** `#1.000.7` cleared immediately on the next clean launch (without `--remote-debugging-port`); Rockstar accepted the login (`200` on all services), verified `1456/1456` RDR2 chunks, and auto-signed in cleanly on subsequent restarts. Signed-in session backed up to `/Volumes/ExT2/GameHub/Backups/rockstar-signed-in-hub5-20261220-025020`.

### 2.4 `launcher/hub` Timeout Waiting for Rockstar `1.0.111.3202` MainWindow
- **Symptom:** Even after signing in, `./launcher/hub play rdr2` timed out waiting 120s for the Rockstar main window.
- **Evidence:** Rockstar `1.0.111.3202` changed its log format from `UiWindowController::SetContext: Auth -> MainWindow` / `UiWindowController::SetState:` to `UiWindowController SetContext: Auth -> MainWindow` / `UiWindowController SetState:` (space instead of `::`).
- **Fix:** Updated `rockstar_ui_active()` in `launcher/hub` to match both formats. `./launcher/hub play rdr2` immediately launched `RDR2.exe` cleanly.

### 2.5 Native 2560×1440 @ 120 Hz on Mirrored TV (No MetalFX Upscaling)
- **Symptom:** With the 4K TV in HiDPI `1920×1080` (`pixel=3840×2160`) and `RetinaMode="n"`, RDR2 clamped back to `1920×1080` (`resolutionIndex=15`) because Wine only exposed modes up to the logical desktop resolution. Calling `CGDisplaySetDisplayMode` alone also broke display mirroring.
- **Fix:**
  1. Created `scripts/set-tv-1440p.py` using an atomic CoreGraphics transaction (`CGBeginDisplayConfiguration` → `CGConfigureDisplayOrigin` → `CGConfigureDisplayMirrorOfDisplay(builtin, tv)` → `CGConfigureDisplayWithDisplayMode(tv, 2560×1440@120Hz)` → `CGCompleteDisplayConfiguration(..., kCGConfigurePermanently)`).
  2. Verified: `main=2 tv=2 mode=2560x1440 (px=2560x1440) @120.0Hz builtin_mirrors=2`.
  3. Set `GAME_DISPLAY_ADAPTERS["Red Dead Redemption 2"]` `high_dpi=True` (capped at `1440` by `GAME_RENDER_HEIGHT_CAP`) in `launcher/hub`.
  4. Verified live `RDR2.exe` CGWindow bounds: `["X": 0, "Y": 0, "Width": 2560, "Height": 1440]`.

---

## 3. Persisted Native 1440p RDR2 Graphics Profile (`launcher/settings/RDR2/system.xml`)

Saved identically to both the live prefix and `launcher/settings/RDR2/system.xml`:

- **Display & Upscaling:** `2560×1440 @ 120 Hz` (`windowed=2`, `refreshRateNumerator=120000`, `vSync=1`, `tripleBuffered=true`), **native 1:1 — NO MetalFX / DLSS / FSR2** (`dlssIndex=0`, `dlssQuality=5`, `fsr2Index=0`, `scalingMode=kSettingScale_Mode1o1`, `taa=Medium`, `sharpenIntensity=0.35`).
- **Memory & Queue Hygiene (16 GB UMA):** `asyncComputeEnabled=false`, `transferQueuesEnabled=false` (avoids +2.4 GB AGX per-queue scratch allocation); manual `./launcher/hub trim rockstar` available once in-world to reclaim ~900 MB of CEF/Launcher RAM (inspired by `playportdev/playport` decision `0125`).
- **Quality / FPS Balance (M2 Pro 16-core GPU):**
  - **Ultra / Maxed:** `textureQuality=Ultra`, `anisotropicFiltering=4` *(RDR2 index 4 = **16× AF**)*, `decalQuality=Ultra`.
  - **High:** `tessellation`, `mirrorQuality`, `particleQuality`, `ambientLightingQuality`, `furDisplayQuality`, `POMQuality`, `deepsurfaceQuality`, `waterReflectionSSR=true`, `shadowParticleShadows=true`, `shadowLongShadows=true`, `snowGlints=true`.
  - **Medium (biggest FPS wins without hurting look):** `shadowQuality`, `farShadowQuality`, `shadowSoftShadows`, `shadowGrassShadows`, `terrainShadowQuality`, `ssao`, `lightingQuality`, `particleLightingQuality`, `waterRefractionQuality`, `waterLightingQuality`, `volumetricsRaymarchQuality`, `volumetricsLightingQuality`, `treeQuality`.
  - **Low / Off (heavy GPU hogs):** `reflectionQuality=Low`, `reflectionMSAA=0`, `waterReflectionQuality=Low`, `waterSimulationQuality=1`, `scatteringVolumeQuality=Low`, `volumetricsRaymarchResolutionUnclamped=false`, `treeTessellationEnabled=false`, `motionBlur=false`, `fxaaEnabled=false`, `msaa=0`, `lodScale=0.80`, `grassLod=0.50`.

---

## 4. Phase 2 Research & Ecosystem Notes (GTA VI / LARP / Series S / iPhone 18 Pro Max)

1. **Technologies adopted into `hub-5` & `launcher/hub` from GTA VI / Apple Silicon projects:**
   - `vodka-macos` bounded `ntdll` `spin_lock` backoff (`aaa2d87fe76`) — prevents Rosetta thread starvation on contended Wine address queues.
   - `highball-engine` patches `0015` (CoreAudio 48 kHz half-period I/O buffer), `0018` (real `phys_footprint` commit charge), `0034` (macOS dual-stack IPv4-on-IPv6 UDP options), plus native macOS `/zoneinfo/` auto-resolution (`3e60cf98119`).
   - `playportdev/playport` decisions `0111` & `0125` — Playport CEF process-slimming (`NetworkServiceInProcess2,RunVideoCaptureServiceInBrowserProcess`) for Steam/EA/Epic web helpers in `runtime/hub-rules.txt`, plus multi-launcher post-launch trimming (`hub trim {epic,rockstar,steam,ea,ubisoft}` and `hub play --trim`).
   - `mfxswitch/omniscale` (`v5.1.3` bundled runtime installed at `/Volumes/ExT2/GameHub/Tools/OmniScale/MFXSwitchRuntimeBundled`) — wired via `hub play --upscaler {default,metalfx,fsr4-full,fsr4-full-rg,system}` for drop-in FSR 4.1.1 INT8 / MetalFX switching on D3DMetal games.
   - `WinMac` / `BareMetalVI` UMA hygiene — live macOS UMA memory telemetry (`total / wired / compressed / swap / wine RSS` + <=16 GB pressure warning) in `hub status`, `asyncComputeEnabled=false` (single `MTLCommandQueue`), `CS_VALID=1` ad-hoc signatures, and automatic Rockstar `dxmt.conf` self-healing before launch.
   - **Next milestones for `hub-5`:** Completing `hub-5` in-place with CrossArch / ARM64EC Wine (native ARM64 `wineserver`/`ntdll`/`winemac.drv` + x86_64 PE via `athei/wine` `--enable-archs=arm64ec,i386,x86_64`), D3DMetal 4.0b4+ `WineEventCallbacks2_0` (via `metalsharp/MetalSharp-Wine` `0357`), and tracking `3Shain/dxmt` `feat/d3d12-11` for open-source DX12→Metal.
2. **LARP-based macOS projects (as of Dec 2026):**
   - Pure Wine + D3DMetal forks: `mathiash98/vodka-macos` (68.1), `DevisArjun/vodka-macos` (explicit `<= 18 GiB` RAM-aware profile), `zzoko/larp-macos` (requires M3+ / 24 GB+).
   - Hybrid Direct-Metal forks (bypassing D3DMetal): `sahib453/WinMac` (71.0, `WINMAC_SET=16gb` + FSR 4 Lite), `srt54558/macbox-gdk` (70.5, fixes `mprotect` write-fault storms).
3. **Why Xbox Series S GTA VI does not run smoothly on this Mac (`Apple M2 Pro` / `Apple8` / 16 GB):**
   - `Apple8` lacks hardware ray tracing and hardware mesh shaders (`Apple9+` / M3+ only).
   - 16 GB UMA hits the macOS IOGPU wired limit (~10.7–12.1 GB) against a ~15–18 GB Wine/D3DMetal or `macbox-gdk` working set, causing swap thrashing and `mprotect` fault storms (measured locally: `vodka-hub5` 11.0–14.7 FPS before frame-604 D3DMetal 4.0b4 fence stall; `macbox-opt40/opt41` 5.5–6.1 FPS / 1.7 FPS with depth fix).
4. **iPhone 18 Pro Max GTA VI claims:**
   - No publicly verified native GTA VI gameplay exists on iOS (`u/Zapre_` is on `metalwatch-vi`'s unverified watchlist with 0 repo/SHA; `Dgiego38/gta6-ios-port` is a UI/asset viewer shell; `playportdev/playport` runs Windows PC games like RDR2 natively on iOS via Wine+FEX single-process `Madeira`, not Xbox Series GTA VI; `ibuhs/GTAViOS` & `kencalx/NX18` are static ARM64 recomps of GTA V / Switch games; `FaZeBuns/Pocket-iOS-GTA6` runs virtual iOS inside GTA VI's smartphone).

---

## 5. Reproduction & Recovery Commands

```bash
# 1. Set mirrored TV = Main Display at 2560x1440 @ 120 Hz
python3 /Users/gc/Developer/g-cqd/GameHub/scripts/set-tv-1440p.py

# 2. Launch RDR2 on hub-5 (auto-signs in & launches at native 2560x1440)
cd /Users/gc/Developer/g-cqd/GameHub
./launcher/hub play rdr2

# 3. Optional: once loaded in-world, free ~900 MB of Rockstar Launcher/CEF RAM
./launcher/hub trim rockstar

# 4. Revert TV back to 4K HiDPI (1920x1080 logical @ 60 Hz), keeping mirroring
python3 /Users/gc/Developer/g-cqd/GameHub/scripts/set-tv-1440p.py 1920 1080 60 hidpi
```

### Backups Saved on `/Volumes/ExT2/GameHub/Backups/`
- `rockstar-signed-in-hub5-20261220-025020` — clean signed-in Rockstar `Profiles`, `Cookies`, and `Local State` on `hub-5`.
- Obsolete pre-`hub-5` runtimes (`hub-1`–`hub-4`), build trees (`wine-ours`, `wine-11.23`, `wine-restore`, `wp-audio`), SDKs, old Oct–Dec 19 logs (~23 GB), and expired backups (~14 GB) were purged to keep only `hub-5` and its active build trees.
- Git backup branches in forks: `backup/pre-rebase-20261220` in `wine`, `dxmt`, and `mtld3d` (plus `backup/restore-20261205-20261220` in `wine`).
