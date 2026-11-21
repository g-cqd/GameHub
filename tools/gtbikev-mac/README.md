# GTBikeV on the Mac (GTA V cycling mod, smart trainer over Bluetooth)

[GTBikeV](https://www.gtbikev.com/) turns a smart trainer into GTA V's controller. Under the hub it needs four things the
Windows install does not give it here:

| Piece | Why | Where |
|---|---|---|
| Script Hook V for the installed game build (v3889 for 1.0.3889.0), `dinput8` loaded native | the ASI loader is `dinput8.dll`; Wine prefers its builtin one | `HKCU\Software\Wine\AppDefaults\GTA5.exe\DllOverrides` `dinput8=native,builtin` in the prefix |
| Microsoft .NET Framework 4.8 in the prefix (winetricks `dotnet48`, then `winecfg /v win10` again) | ScriptHookVDotNet's script domain dies at start-up under Wine Mono (`ObjectDisposedException` in `InitTlsStuffForTlsContextSwitch`) | prefix; backup of the registry before the change in `Backups/prefix-before-dotnet48-*` |
| ScriptHookVDotNet **Enhanced** (API 3.9) | GTBikeV 0.8.0.4 and RageCoop are built against ScriptHookVDotNet3 3.8.2, newer than the official 3.6.x and nightly 3.7 | game folder |
| `BLE_Receiver.dll` rebuilt over `ble-bridge`, `ANT_Receiver.dll` replaced by a stub | GTBikeV's Bluetooth uses WinRT (`Windows.Devices.Bluetooth`), which Wine lacks; the native ANT+ receiver crashed the game and there is no ANT+ USB passthrough | this folder |

`GTA5.exe.config` in the game folder turns off .NET's concurrent GC: with GTBikeV's verbose logging the game froze on a Rosetta
assertion (`expected saved LR to be in translated code`) during GC thread suspension.

## How the Bluetooth path works

- `ble-bridge.swift`: a CoreBluetooth central serving a line protocol on `127.0.0.1:47110` (scan, connect, services,
  characteristics, read, write, notify; protocol at the top of the file). It runs as `Hub/State/bin/BLE Bridge.app`
  (background-only) so that macOS asks for and remembers the Bluetooth permission for the bridge. `launcher/hub play gtav`
  starts it when the rebuilt receiver is installed; `launcher/hub ble-bridge [start|stop|status]` by hand. Log:
  `Hub/Logs/ble-bridge.log` (one line per command, and every 10 s the notification counts and the last Cycling Power value).
- `managed/`: the replacement for GTBikeV's `Ble.Win10` layer (same type names, so the rest of the decompiled receiver compiles).
- `build.py [--install]`: decompiles the original `BLE_Receiver.dll` (kept as `Scripts/BLE_Receiver.dll.winrt`) with ilspycmd,
  swaps in `managed/`, rebuilds the two methods ILSpy cannot decompile, builds for .NET Framework 4.8, and builds
  `ant-stub.c` (original kept as `Scripts/ANT_Receiver.dll.orig`). Needs the .NET SDK and ilspycmd under
  `$HUB_ROOT/toolchains/dotnet` (`dotnet-install.sh --channel 10.0`, `dotnet tool install --tool-path tools ilspycmd`) and
  llvm-mingw under `toolchains/`. Run it again after a GTBikeV update.

The ANT stub must return GTBikeV's "no data" values (-1 W, 255 rpm): GTBikeV prefers ANT readings over Bluetooth ones, so
zeros there hide the trainer.

Verified on 2026-11-21 with a Tacx Neo 2T: detected as an FE-C trainer, power/cadence/speed in game, FE-C resistance commands
sent. Addresses are not MAC addresses: CoreBluetooth hides them, so the bridge derives a stable 48-bit address from its
peripheral identifier.

## Notes from the first rides (2026-11-21)

- Course waypoints (GTA checkpoints in `WayPointDefaultColor`) drew as solid lime blocks under DirectX 10.1, whatever their
  alpha; with DirectX 11 (MSAA off) they draw correctly. GTA now runs with `DX_Version` 2.
- The Tacx "Road feel" option (`RoadFeel` in `GTBikeVConfig.ini`, also in the mod's Device settings) sends surface vibration
  pages (0xFC) between the slope pages; on a Neo it feels like resistance spikes. The slope pages themselves arrive smoothly.
