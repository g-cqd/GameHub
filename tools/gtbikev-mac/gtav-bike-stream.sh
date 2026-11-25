#!/usr/bin/env bash
# Launch GTA V with the GTBikeV smart-trainer mod at an optimized 1600×900 @ 60 Hz resolution
# (1:1 native match for mm18.local's panel, DX11 + MSAA off for GTBikeV waypoints) and switch
# Loom's live UI to the 1600×900 VSync streaming preset pointing at mm18.local.
#
# Usage:
#   gtav-bike-stream.sh [options]
#
# Options:
#   --host <host>                  Remote Loom receiver host (default: mm18.local)
#   --preset <id>                  Loom preset id (default: nearInstant1600pVSync)
#   --width <px>                   GTA V ScreenWidth (default: auto from viewer match, fallback 1600)
#   --height <px>                  GTA V ScreenHeight (default: auto from viewer match, fallback 900)
#   --refresh <hz>                 GTA V RefreshRate (default: auto from viewer match, fallback 60)
#   --windowed <0|1|2>             GTA V Windowed mode: 0=fullscreen, 1=windowed, 2=borderless (default: 0)
#   --vsync <0|1>                  GTA V in-game VSync (default: 1; smooth frame pacing to 60 Hz stream)
#   --virtual-primary <on|off>     Use a viewer-matched virtual primary display mirrored onto the local screen (default: on)
#   --host-interp <mode>           Host ML frame interpolation: off|adaptive2x|always2x (default: keep current)
#   --host-interp-fps <fps>        Adaptive host interpolation trigger FPS (default: keep current)
#   --viewer-fg <mode>             Receiver Metal frame gen: off|opticalFlowMetal (default: keep current)
#   --flow-scale <0..1>            Receiver Metal optical-flow warp strength (default: keep current)
#   --cut-threshold <0.05..0.5>    Receiver Metal scene-cut threshold (default: keep current)
#   --grace <sec>                  Receiver reconnect grace seconds (0 = infinite; default: keep current)
#   --wired <auto|on|off>          Require wired Ethernet on receiver (default: auto-detect remote en0)
#   --no-loom                      Skip switching Loom / launching remote viewer (only prep GTA V + launch)
#   --no-restore                   Keep the 1600×900 settings.xml after launch (do not record backup)
#   --restore                      Restore the backed-up normal GTA V settings.xml and exit
#   --check                        Dry-run: verify GTA V mod stack, settings.xml, Loom control API, and print plan
#   -h, --help                     Show this help
set -euo pipefail

HUB="/Users/gc/Developer/GameHub/launcher/hub"
LOOMCTL="${LOOMCTL:-/Users/gc/Developer/g-cqd/Loom/Scripts/loomctl.sh}"
SETTINGS_XML="${GTAV_SETTINGS_XML:-/Volumes/ExT2/GameHub/Prefix/drive_c/users/crossover/Documents/Rockstar Games/GTA V/settings.xml}"
BACKUP_XML="${GTAV_SETTINGS_BACKUP:-${SETTINGS_XML}.pre-stream.bak}"

REMOTE_HOST="mm18.local"
LOOM_PRESET="nearInstant1600pVSync"
WIDTH="1600"
HEIGHT="900"
REFRESH="60"
EXPLICIT_WIDTH=0
EXPLICIT_HEIGHT=0
EXPLICIT_REFRESH=0
WINDOWED="0"
VSYNC="1"
VIRTUAL_PRIMARY="on"
HOST_INTERP=""
HOST_INTERP_FPS=""
VIEWER_FG=""
FLOW_SCALE=""
CUT_THRESHOLD=""
GRACE_SECONDS=""
WIRED_POLICY="auto"
USE_LOOM=1
RESTORE_ON_FLAG=0
KEEP_BACKUP=1
CHECK_ONLY=0
EXTRA_HUB_ARGS=()

while [ $# -gt 0 ]; do
    case "$1" in
        --host) shift; REMOTE_HOST="${1:-}" ;;
        --preset) shift; LOOM_PRESET="${1:-}" ;;
        --width) shift; WIDTH="${1:-}"; EXPLICIT_WIDTH=1 ;;
        --height) shift; HEIGHT="${1:-}"; EXPLICIT_HEIGHT=1 ;;
        --refresh) shift; REFRESH="${1:-}"; EXPLICIT_REFRESH=1 ;;
        --windowed) shift; WINDOWED="${1:-}" ;;
        --vsync) shift; VSYNC="${1:-}" ;;
        --virtual-primary) shift; VIRTUAL_PRIMARY="${1:-on}" ;;
        --no-virtual-primary) VIRTUAL_PRIMARY="off" ;;
        --host-interp) shift; HOST_INTERP="${1:-}" ;;
        --host-interp-fps) shift; HOST_INTERP_FPS="${1:-}" ;;
        --viewer-fg) shift; VIEWER_FG="${1:-}" ;;
        --flow-scale) shift; FLOW_SCALE="${1:-}" ;;
        --cut-threshold) shift; CUT_THRESHOLD="${1:-}" ;;
        --grace) shift; GRACE_SECONDS="${1:-}" ;;
        --wired) shift; WIRED_POLICY="${1:-auto}" ;;
        --no-loom) USE_LOOM=0 ;;
        --no-restore) KEEP_BACKUP=0 ;;
        --restore) RESTORE_ON_FLAG=1 ;;
        --check) CHECK_ONLY=1 ;;
        -h|--help)
            sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            EXTRA_HUB_ARGS+=("$1")
            ;;
    esac
    shift
done

if [ "$RESTORE_ON_FLAG" -eq 1 ]; then
    if [ -x "$LOOMCTL" ]; then
        "$LOOMCTL" viewer stop "$REMOTE_HOST" >/dev/null 2>&1 || true
        "$LOOMCTL" stop >/dev/null 2>&1 || true
    fi
    if [ ! -f "$BACKUP_XML" ]; then
        echo "gtav-bike-stream: Loom stopped; no GTA V settings backup found at $BACKUP_XML"
        exit 0
    fi
    cp "$BACKUP_XML" "$SETTINGS_XML"
    rm -f "$BACKUP_XML"
    echo "gtav-bike-stream: restored original GTA V settings.xml and hardware primary display."
    exit 0
fi

patch_gtav_settings() {
    local dry_run="$1"
    python3 - "$SETTINGS_XML" "$BACKUP_XML" "$WIDTH" "$HEIGHT" "$REFRESH" "$WINDOWED" "$VSYNC" "$KEEP_BACKUP" "$dry_run" <<'PY'
import os, re, shutil, sys

settings_path, backup_path, width, height, refresh, windowed, vsync, keep_backup, dry_run = sys.argv[1:10]
keep_backup = (keep_backup == "1")
dry_run = (dry_run == "1")

if not os.path.isfile(settings_path):
    print(f"ERROR: GTA V settings.xml not found at {settings_path}", file=sys.stderr)
    sys.exit(1)

with open(settings_path, "r", encoding="utf-8", errors="replace") as f:
    xml = f.read()

desired = {
    "ScreenWidth": width,
    "ScreenHeight": height,
    "RefreshRate": refresh,
    "Windowed": windowed,
    "VSync": vsync,
    "DX_Version": "2",        # DX11 required by GTBikeV
    "MSAA": "0",              # MSAA off required for GTBikeV waypoints
    "PauseOnFocusLoss": "0",  # Keep rendering when streaming / switching focus
}

current = {}
updated = xml
for tag, val in desired.items():
    m = re.search(rf'<{tag}\s+value="([^"]*)"\s*/>', updated)
    current[tag] = m.group(1) if m else "<missing>"
    if m:
        updated = re.sub(
            rf'<{tag}\s+value="[^"]*"\s*/>',
            f'<{tag} value="{val}" />',
            updated,
            count=1,
        )
    else:
        updated = re.sub(
            r'(</video>)',
            f'    <{tag} value="{val}" />\n  \\1',
            updated,
            count=1,
        )

mode_names = {"0": "fullscreen", "1": "windowed", "2": "borderless"}
print(
    f"GTA V settings.xml: {current['ScreenWidth']}x{current['ScreenHeight']}@{current['RefreshRate']}Hz "
    f"(Windowed={current['Windowed']}, VSync={current['VSync']}, DX={current['DX_Version']}, MSAA={current['MSAA']}) "
    f"-> {width}x{height}@{refresh}Hz ({mode_names.get(windowed, windowed)}, VSync={vsync}, DX11, MSAA=0)"
)

if dry_run:
    sys.exit(0)

if keep_backup and not os.path.exists(backup_path):
    shutil.copy2(settings_path, backup_path)
    print(f"Backed up original settings.xml -> {backup_path}")

tmp_path = settings_path + ".tmp"
with open(tmp_path, "w", encoding="utf-8") as f:
    f.write(updated)
os.replace(tmp_path, settings_path)
print(f"Updated {settings_path}")
PY
}

echo "=== 1. Check GTBikeV mod stack ==="
"$HUB" quickstart gtav-bike --check

if [ "$CHECK_ONLY" -eq 0 ]; then
    # Start BLE Bridge and pre-flight Screen Recording access BEFORE GTA V launches so
    # GTBikeV screenshots work via ScreenCaptureKit without mid-game permission prompts.
    "$HUB" ble-bridge start >/dev/null 2>&1 || true
    python3 - <<'PY' >/dev/null 2>&1 || true
import socket
s = socket.create_connection(("127.0.0.1", 47110), timeout=2.0)
f = s.makefile("rwb", buffering=0)
_ = f.readline()
f.write(b"SCREENCAP_REQUEST 1\n")
_ = f.readline()
s.close()
PY
fi

resolve_prefer_wired() {
    case "$WIRED_POLICY" in
        off|false|0) echo "false"; return ;;
        # In both `auto` and `on`, enable LoomViewer's `--prefer-wired` mode: it actively uses
        # wired Ethernet whenever available on the receiver/host, fails over seamlessly to Wi-Fi
        # if Ethernet is unplugged, and promotes back to Ethernet as soon as a cable returns.
        *) echo "true"; return ;;
    esac
}

if [ "$USE_LOOM" -eq 1 ]; then
    echo ""
    echo "=== 2. Loom live UI control (${LOOM_PRESET} -> ${REMOTE_HOST}, virtualPrimary=${VIRTUAL_PRIMARY}) ==="
    PREFER_WIRED="$(resolve_prefer_wired)"
    echo "Receiver link policy: wired=${WIRED_POLICY} -> preferWiredEthernet=${PREFER_WIRED}"
    if [ "$CHECK_ONLY" -eq 1 ]; then
        if [ -x "$LOOMCTL" ]; then
            echo "loomctl: $LOOMCTL (present)"
            if state_json="$("$LOOMCTL" state 2>/dev/null)"; then
                python3 - "$state_json" "$LOOM_PRESET" "$REMOTE_HOST" "$VIRTUAL_PRIMARY" <<'PY'
import json, sys
st = json.loads(sys.argv[1])
s = st['settings']
print(
    f"Loom UI online: lifecycle={st['lifecycle']} backend={s.get('captureBackend')} "
    f"current={st['resolvedWidth']}x{st['resolvedHeight']} pacing={s['viewerPacing']} "
    f"hostInterp={s.get('hostFrameInterpolation','off')} viewerFG={s.get('viewerFrameGeneration','off')} "
    f"grace={s.get('viewerReconnectGraceSeconds',60)}s "
    f"(would apply preset={sys.argv[2]}, virtualPrimary={sys.argv[4]}, match display & launch viewer on {sys.argv[3]})"
)
PY
            else
                echo "Loom UI not currently running (would auto-open /Applications/Loom.app, match ${REMOTE_HOST}, and launch viewer)"
            fi
        else
            echo "WARN: loomctl not found at $LOOMCTL" >&2
        fi
    else
        if [ -x "$LOOMCTL" ]; then
            "$LOOMCTL" preset "$LOOM_PRESET" --no-restart >/dev/null
            if [ "$VIRTUAL_PRIMARY" = "on" ] || [ "$VIRTUAL_PRIMARY" = "true" ] || [ "$VIRTUAL_PRIMARY" = "1" ]; then
                if match_json="$("$LOOMCTL" viewer match "$REMOTE_HOST" --backend virtualDisplayPrimaryMirror 2>/dev/null)"; then
                    matched_dims="$(python3 - "$match_json" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
p = d.get("profile") or {}
print(f"{p.get('logicalWidth', '')} {p.get('logicalHeight', '')} {p.get('refreshRateHz', '')} {d.get('message', '')}")
PY
)"
                    read -r m_w m_h m_hz m_msg <<<"$matched_dims"
                    if [ "$EXPLICIT_WIDTH" -eq 0 ] && [ -n "${m_w:-}" ]; then WIDTH="$m_w"; fi
                    if [ "$EXPLICIT_HEIGHT" -eq 0 ] && [ -n "${m_h:-}" ]; then HEIGHT="$m_h"; fi
                    if [ "$EXPLICIT_REFRESH" -eq 0 ] && [ -n "${m_hz:-}" ]; then REFRESH="$m_hz"; fi
                    echo "Viewer display matched: ${m_msg:-${WIDTH}x${HEIGHT}@${REFRESH}Hz}"
                else
                    echo "WARN: could not probe ${REMOTE_HOST} display; using ${WIDTH}x${HEIGHT}@${REFRESH}Hz virtual primary mirror" >&2
                    "$LOOMCTL" settings "{\"captureBackend\":\"virtualDisplayPrimaryMirror\",\"resolutionPreset\":\"custom\",\"customWidth\":${WIDTH},\"customHeight\":${HEIGHT},\"fps\":${REFRESH}}" >/dev/null
                fi
            fi
            patch_json="$(python3 - "$PREFER_WIRED" "$HOST_INTERP" "$HOST_INTERP_FPS" "$VIEWER_FG" "$FLOW_SCALE" "$CUT_THRESHOLD" "$GRACE_SECONDS" <<'PY'
import json, sys
prefer_wired, host_interp, host_fps, viewer_fg, flow_scale, cut_thr, grace = sys.argv[1:8]
patch = {"preferWiredEthernet": (prefer_wired == "true")}
if host_interp:
    patch["hostFrameInterpolation"] = host_interp
if host_fps:
    patch["hostInterpolationTriggerFPS"] = int(host_fps)
if viewer_fg:
    patch["viewerFrameGeneration"] = viewer_fg
if flow_scale:
    patch["viewerFrameGenFlowScale"] = float(flow_scale)
if cut_thr:
    patch["viewerFrameGenCutThreshold"] = float(cut_thr)
if grace:
    patch["viewerReconnectGraceSeconds"] = int(grace)
print(json.dumps(patch))
PY
)"
            "$LOOMCTL" settings "$patch_json" >/dev/null
            "$LOOMCTL" restart >/dev/null
            # Wait briefly so macOS completes virtual primary promotion + hardware mirror before GTA V queries DXGI.
            sleep 1
            launch_json="$("$LOOMCTL" viewer launch "$REMOTE_HOST")"
            python3 - "$launch_json" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
st = d.get("state", {})
s = st.get("settings", {})
print(
    f"Loom UI synced: ok={d.get('ok')} lifecycle={st.get('lifecycle')} "
    f"backend={s.get('captureBackend')} res={st.get('resolvedWidth')}x{st.get('resolvedHeight')} "
    f"pacing={s.get('viewerPacing')} wired={s.get('preferWiredEthernet')} "
    f"hostInterp={s.get('hostFrameInterpolation')} viewerFG={s.get('viewerFrameGeneration')} "
    f"remote={st.get('remoteLaunchMessage') or d.get('message')}"
)
PY
        else
            echo "WARN: loomctl not found at $LOOMCTL; skipping Loom sync" >&2
        fi
    fi
fi

echo ""
echo "=== 3. GTA V stream resolution target (${WIDTH}x${HEIGHT} @ ${REFRESH}Hz, Windowed=${WINDOWED} for ${REMOTE_HOST}) ==="
patch_gtav_settings "$CHECK_ONLY"

if [ "$CHECK_ONLY" -eq 1 ]; then
    echo ""
    echo "gtav-bike-stream: --check OK (no settings modified, GTA V not launched)."
    echo "To restore normal settings later after streaming: $(basename "$0") --restore"
    exit 0
fi

echo ""
echo "=== 4. Launching GTA V + GTBikeV ==="
exec env HUB_NO_DISPLAY_ADAPT=1 "$HUB" quickstart gtav-bike "${EXTRA_HUB_ARGS[@]}"
