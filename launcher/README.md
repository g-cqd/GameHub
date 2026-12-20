# launcher: one `hub` command for every game in the GameHub prefix

Scripts and settings only. All runtime data lives on the ExT2 volume (`HUB_ROOT`, default `/Volumes/ExT2/GameHub`); nothing is stored on the internal drive.
Background, decisions and troubleshooting: `docs/hub/steam-light-aoa.md`.

| What | Where |
|---|---|
| Wine runtime (fork Wine + mtld3d + DXMT + x87sidecar + GStreamer/FFmpeg + MoltenVK) | `$HUB_ROOT/Runtimes/hub-2` |
| General prefix | `$HUB_ROOT/Prefix` (`E:` = `$HUB_ROOT`, user `crossover`) |
| Steam client (the only one: current 64-bit client, updates itself; the old 32-bit client is in `Library/Steam-legacy`) and the one Steam library | `$HUB_ROOT/Library/Steam` = `E:\Library\Steam` (also `Z:\Volumes\ExT2\Steam` through the ext2 root symlink) |
| Games | `E:\Library\Steam\steamapps\common`: AoA 318020, Generals 2229870, C&C Zero Hour 2732960, Rise of Nations 287450, Watch_Dogs 243470, "Zero Hour" (Unity) 1359090, plus folders Steam does not know yet (HITMAN 3, Wolfenstein II, Crysis Remastered, Halo MCC; see docs) |
| Logs / session state | `$HUB_ROOT/Hub/Logs`, `$HUB_ROOT/Hub/State` |
| Known-good game settings (versioned) | `settings/` in this directory |

## Command
`launcher/hub` is the only script. It discovers installed games (Steam manifests, EA registrations, Ubisoft and Epic folders), picks the
runtime and launcher each needs, starts it, and starts the game.

- `hub list` games, their launcher, and whether each is known to work; `hub play <game>` (alias, Steam app id or part of the name, e.g. `hub play aoa`, `hub play bf4`).
- `hub start steam|ea|ubisoft|epic|rockstar`, `hub status`, `hub stop [game]`, `hub doctor`.
- Quick starts: `hub quickstart` (or `hub qs`) lists registered quick starts:
  - `hub quickstart gtav` (or `hub play gtav`): launches **GTA V vanilla**, switching `GTA5.exe` `dinput8=builtin` so ScriptHookV / SHVDN / GTBikeV are bypassed without moving any files on disk.
  - `hub quickstart gtav-bike` (aliases `gtbikev`, `gtabike`, `gta5-bike`; or `hub play gtav --mod gtbikev`): verifies the GTBikeV mod stack (ScriptHookV, SHVDN, GTBikeV, rebuilt `BLE_Receiver.dll`, ANT stub, `GTA5.exe.config`), sets `GTA5.exe` `dinput8=native,builtin`, starts the CoreBluetooth BLE bridge, and launches GTA V (`--check` verifies without launching).
- Rockstar: `hub start rockstar` starts the Rockstar Games Launcher, `hub play rdr2` asks it to start the game. A Rockstar session presents DualShock 4 and DualSense pads as their own HID device instead of the XInput mapping the other launchers get; see `docs/hub/rdr2-dualshock.md`.
- Options: `--restart`, `--runtime NAME`, `--metalfx [FACTOR]`, `--dxgi wined3d`, `--debug SPEC`, `--no-wait`, `--force`.
- `hub trim epic` stops the Epic launcher and its web helpers and overlay while a game started through it runs. They held about 5 GB, mostly compressed, and the Mac swapped 50-400 MB/s while GTA V played. Whether every game survives it is untested; GTA V is being tested.
- `--metalfx` turns on DXMT's MetalFX spatial upscaler (factor above 1.0, at most 2.0; the game's output is its resolution times the factor). It applies to the whole session, except for Epic, where it is scoped to `GTA5.exe` so the launcher itself keeps its normal swapchain.
- All launchers (Steam, EA, Ubisoft, Epic) run on the unified `hub-2` runtime. Switching launchers cleanly stops the other one (refused while a game runs, unless `--restart`).

## What makes it work (do not remove)
1. Steam overlay files are moved to `_overlay-disabled` (the overlay crashes AoA right after its intro). `hub start steam` re-applies this at every start; a client update puts them back while Steam runs (see `development/roadmap/0005-steam-overlay-stays-off-after-client-updates.md`).
2. Steam is the current 64-bit client (since 2026-10-31, on hub-2), started without flags and allowed to update itself; `prep_steam` removes a leftover `steam.cfg` update block. The Steam Client Service is registered in the prefix (`SteamService.exe /install`, image `C:\Program Files (x86)\Common Files\Steam\SteamService.exe`); without it Steam shows "Steam Service Error". The 2025 32-bit client it replaced (it needed `BootStrapperInhibitAll` and `-nobootstrapupdate` etc.) is in `Library/Steam-legacy`.
3. The runtime bundles the GStreamer `deinterlace` plugin (the intro video stalls without it).
4. Game exe backend via compat DB: AoA uses DXMT (`HUB_GAME_DXGI=wined3d` to override); everything else d3d9=mtld3d, dxgi=dxmt. 32-bit games get x87sidecar automatically.
5. Retina mode is prefix-wide (`HKCU\Software\Wine\Mac Driver\RetinaMode=y`) with `LogPixels=192` (HKCU `Control Panel\Desktop` and `Software\Wine\Fonts`) so Steam stays readable.
6. Registry in the prefix points at the one client: `HKCU\Software\Valve\Steam` `SteamPath`/`SteamExe`/`SourceModInstallPath`, `HKLM\Software\[Wow6432Node\]Valve\Steam\InstallPath` = `E:\Library\Steam`; both `libraryfolders.vdf` files and every `appmanifest_*.acf` `LauncherPath` use the same path.
7. AoA settings: `settings/ActOfAggression/Option.ini` (max quality, 2560x1600; in this engine 0 is the highest texture/water/shader/impostor level). `Option.autotuned.ini` is the game's auto benchmark; `Option.max-stuck.ini` hangs the Reboot Edition (3600x2338, 4096 shadows, SSR 3, tess 8, HDR, FxPreset 5), `Option.my-first-guess.ini` is wrong, do not use. `play-aoa.sh` restores the last saved copy in `$HUB_ROOT/Hub/State/ActOfAggression/` or else the file here.
