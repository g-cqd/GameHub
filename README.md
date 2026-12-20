# GameHub

Run Windows games on Apple Silicon Macs through one Wine prefix, one runtime and the stores' own launchers (Steam, EA app,
Ubisoft Connect, Epic Games Launcher). The runtime is a Wine fork with Metal renderers (DXMT for Direct3D 10/11, mtld3d for
Direct3D 8/9) and an x87 sidecar for 32-bit games under Rosetta.

This is an experimental project. Game installations, Wine prefixes, saves, store accounts and Apple runtime binaries are
external inputs and are not in this repository. Game data and the runtime live on an external volume (`HUB_ROOT`, default
`/Volumes/ExT2/GameHub`).

## Use it

```sh
launcher/hub list                       # discovered games, their launcher, and whether each is known to work
launcher/hub play <game>                # e.g. aoa, bf3, gtaiv, gtav, rdr2: starts the launcher, then the game
launcher/hub quickstart gtav            # GTA V vanilla (bypasses ScriptHookV / GTBikeV cleanly)
launcher/hub quickstart gtav-bike       # GTA V + GTBikeV smart-trainer mod (enables native dinput8 + BLE bridge)
launcher/hub start steam|ea|ubisoft|epic|rockstar
launcher/hub status | stop | doctor | trim <provider>
launcher/hub play <game> --metalfx 1.5  # DXMT MetalFX spatial upscaling (factor above 1.0, at most 2.0)
launcher/hub play rdr2 --upscaler fsr4-full-rg --trim   # OmniScale FSR 4 + auto-trim launcher RAM
scripts/build_hub5.sh [wine|dxmt|mtld3d|rules|all]      # rebuild/update hub-5 in-place from gamehub-stack/
```

See [`launcher/README.md`](launcher/README.md) for the layout of the volume, the options and why each fix is there, and
[`docs/hub/rdr2-hub5.md`](docs/hub/rdr2-hub5.md) for the `hub-5` architecture (Wine 12.0-rc2 + DXMT v0.81 + mtld3d v0.19.1 + D3DMetal 4.0b2).

## Ecosystem layout (`g-cqd`)

| Path | What it is |
|---|---|
| `~/Developer/g-cqd/GameHub` | This repo: `launcher/hub`, `runtime/hub-rules.txt`, `scripts/build_hub5.sh`, `winekit/`, `apps/bundler/`, `tools/`, `docs/` |
| `~/Developer/g-cqd/gamehub-stack/wine` | `g-cqd/wine` — Wine 12.0-rc2 fork (D3DMetal/GFXT, `hubrules`, Rosetta & Highball macOS patches) |
| `~/Developer/g-cqd/gamehub-stack/dxmt` | `g-cqd/dxmt` — DXMT v0.81 fork (D3D10/11/12 → Metal) |
| `~/Developer/g-cqd/gamehub-stack/mtld3d` | `g-cqd/mtld3d` — mtld3d v0.19.1 fork (D3D8/9 → Metal) |
| `~/Developer/g-cqd/gamehub-stack/x87sidecar` | `g-cqd/x87sidecar` — x87 AArch64 JIT sidecar for 32-bit games under Rosetta |
| `~/Developer/g-cqd/gamehub-stack/rosetta3` | `g-cqd/rosetta3` — clean-room x86/x86-64 → AArch64 translator research |
| `~/Developer/g-cqd/GTBikeVSwift` | Native Swift GTBikeV smart-trainer daemon & shim |
| `/Volumes/ExT2/GameHub` | External volume (`HUB_ROOT`): `Runtimes/hub-5`, `Prefix`, `Library/`, `EA Games/`, `Tools/OmniScale`, `build/`, `sdk/`, `toolchains/` |

## Layout

| Path | What it is |
|---|---|
| `launcher/` | `hub`, the single command (Python, standard library only), and the known-good game settings in `settings/` |
| `runtime/` | `hub-rules.txt`: per-program rules (renderer backend, environment, arguments) shipped inside the runtime |
| `scripts/` | Runtime assembly (`assemble_runtime.sh`), media bundling, mtld3d install, `check_links.py` for the docs, and the static-analysis checkers in `static-analysis/` |
| `toolchains/` | `provision.sh`: the build toolchains (Rust, MSVC headers, llvm-mingw, Wine SDK) on the external volume |
| `winekit/` | Swift package: parts of Wine rewritten in Swift, one boundary at a time ([ADR-0020](development/adr/0020-wine-is-rewritten-in-swift-one-boundary-at-a-time.md)), with its quality gates (`swift package quality`); see [`winekit/README.md`](winekit/README.md) |
| `apps/bundler/` | Swift package: native starters and signed, notarized bundles for Need for Speed, Call of Duty 4, Far Cry 2 and Battlefield 3, plus the GameHub app and `gamehub-cli` |
| `docs/` | Documentation of how things work today; start at [`docs/README.md`](docs/README.md) |
| `development/` | The project's rules ([`WHITE-PAPER.md`](development/WHITE-PAPER.md)), decisions (`adr/`), work items (`roadmap/`) and the day-by-day `diary/` |
| `research/` | Scripts from the EA anti-cheat investigation |
| `archive/` | Finished work kept for reference |

## Documentation entry points

- Rules, decisions, open work and history: [`development/`](development/WHITE-PAPER.md)
- How the hub works and how to restart it: [`docs/hub/`](docs/hub/)
- Renderer, x87 sidecar and Wine SDK knowledge: [`docs/knowledge/`](docs/knowledge/)
- Bundler, per-game notes, licensing and source offer: [`apps/bundler/docs/`](apps/bundler/docs/)
- Reverse-engineering policy for this repository: [`REVERSE-ENGINEERING.md`](REVERSE-ENGINEERING.md)

## Licenses

Each component keeps its own license; see [`apps/bundler/NOTICE`](apps/bundler/NOTICE),
[`apps/bundler/THIRD_PARTY.md`](apps/bundler/THIRD_PARTY.md) and [`apps/bundler/Licenses/`](apps/bundler/Licenses/).
The bundler's source offer for the Wine builds it ships is in [`apps/bundler/docs/SOURCE-OFFER.md`](apps/bundler/docs/SOURCE-OFFER.md).
