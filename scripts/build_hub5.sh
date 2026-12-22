#!/usr/bin/env bash
# Build and install GameHub's unified hub-5 runtime components in-place.
# Usage:
#   scripts/build_hub5.sh [wine|dxmt|mtld3d|rules|all]
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
STACK="${GAMEHUB_STACK:-/Users/gc/Developer/g-cqd/gamehub-stack}"
HUB_ROOT="${HUB_ROOT:-/Volumes/ExT2/GameHub}"
RT="$HUB_ROOT/Runtimes/hub-5"
WINE_BUILD="$HUB_ROOT/build/wine-12.0"
WINE_SDK="$HUB_ROOT/sdk/wine-12.0"
WINEKIT_DIR="$HUB_ROOT/build/winekit"
DXMT_BUILD="$HUB_ROOT/build/dxmt"
JOBS="${WINE_BUILD_JOBS:-10}"
TARGET="${1:-rules}"

build_wine() {
  echo "==> Building Wine 12.0-rc2 ($STACK/wine -> $WINE_BUILD)"
  CC="clang -arch x86_64" CXX="clang++ -arch x86_64" \
  LDFLAGS="-L/usr/local/lib" \
  PKG_CONFIG_PATH="/usr/local/lib/pkgconfig:/usr/local/opt/krb5/lib/pkgconfig" \
  PATH="/opt/homebrew/opt/llvm/bin:$PATH" \
    make -C "$WINE_BUILD" -j"$JOBS" WINEKIT_DIR="$WINEKIT_DIR"
  make -C "$WINE_BUILD" install -j"$JOBS" WINEKIT_DIR="$WINEKIT_DIR" >/dev/null
  WINEPREFIX="$HUB_ROOT/Prefix" "$RT/bin/wineserver" -k 2>/dev/null || true
  sleep 1
  for bin in wine wineserver; do
    /bin/cp -f -c "$WINE_SDK/bin/$bin" "$RT/bin/$bin"
  done
  /bin/cp -f -c -R "$WINE_SDK/lib/wine/x86_64-unix/." "$RT/lib/wine/x86_64-unix/"
  /bin/cp -f -c -R "$WINE_SDK/lib/wine/x86_64-windows/." "$RT/lib/wine/x86_64-windows/"
  /bin/cp -f -c -R "$WINE_SDK/lib/wine/i386-windows/." "$RT/lib/wine/i386-windows/"
  python3 - "$RT" <<'PY'
import os, subprocess, sys
rt = sys.argv[1]
ext = os.path.join(rt, "lib/external/media")
for name in ("winegstreamer.so", "winedmo.so"):
    f = os.path.join(rt, "lib/wine/x86_64-unix", name)
    if not os.path.isfile(f):
        continue
    out = subprocess.run(["otool", "-L", f], capture_output=True, text=True, check=True).stdout.splitlines()[1:]
    for line in out:
        dep = line.strip().split(" (")[0]
        if dep.startswith("/usr/local/") or dep.startswith("/opt/homebrew/"):
            base = os.path.basename(dep)
            if os.path.isfile(os.path.join(ext, base)):
                subprocess.run(["install_name_tool", "-change", dep, f"@loader_path/../../external/media/{base}", f], check=True)
    rpaths = subprocess.run(["otool", "-l", f], capture_output=True, text=True, check=True).stdout
    for b in rpaths.split("cmd LC_RPATH")[1:]:
        for bl in b.splitlines():
            s = bl.strip()
            if s.startswith("path "):
                rp = s[5:].split(" (offset")[0]
                if rp.startswith("/usr/local/") or rp.startswith("/opt/homebrew/"):
                    subprocess.run(["install_name_tool", "-delete_rpath", rp, f], check=True)
                break
    subprocess.run(["codesign", "-f", "-s", "-", f], check=True, capture_output=True)
PY
  codesign -f -s - --entitlements "$STACK/wine/wine-entitlements.plist" "$RT/bin/wine" "$RT/bin/wineserver"
  echo "    Wine updated: $("$RT/bin/wine" --version)"
}

build_dxmt() {
  echo "==> Building DXMT ($STACK/dxmt -> $DXMT_BUILD)"
  ninja -C "$DXMT_BUILD/x64"
  ninja -C "$DXMT_BUILD/x32"
  for dll in d3d10core d3d11 d3d12 dxgi winemetal; do
    [ -f "$DXMT_BUILD/x64/src/$dll/$dll.dll" ] && /bin/cp -f -c "$DXMT_BUILD/x64/src/$dll/$dll.dll" "$RT/lib/wine/dxgi/dxmt/x86_64-windows/"
    [ -f "$DXMT_BUILD/x32/src/$dll/$dll.dll" ] && /bin/cp -f -c "$DXMT_BUILD/x32/src/$dll/$dll.dll" "$RT/lib/wine/dxgi/dxmt/i386-windows/"
  done
  /bin/cp -f -c "$DXMT_BUILD/x64/src/winemetal/unix/winemetal.so" "$RT/lib/wine/dxgi/dxmt/x86_64-unix/"
  codesign -f -s - "$RT/lib/wine/dxgi/dxmt/x86_64-unix/winemetal.so"
  echo "    DXMT installed into $RT"
}

build_mtld3d() {
  echo "==> Building mtld3d ($STACK/mtld3d)"
  "$REPO/toolchains/mt-env" make -C "$STACK/mtld3d" PROD=1 windows-x86 windows-x64 unix-x64
  MTLD3D="$STACK/mtld3d" "$REPO/scripts/install_mtld3d.sh" "$RT" "$STACK/mtld3d"
  for arch_out in "x86_64-windows:out/x64" "i386-windows:out/x86"; do
    pe=${arch_out%%:*}; od=${arch_out##*:}
    [ -f "$STACK/mtld3d/$od/d3d8.dll" ] && /bin/cp -f -c "$STACK/mtld3d/$od/d3d8.dll" "$RT/lib/wine/d3d9/mtld3d/$pe/d3d8.dll"
  done
  echo "    mtld3d installed into $RT"
}

sync_rules() {
  /bin/cp -f "$REPO/runtime/hub-rules.txt" "$RT/share/wine/hub-rules.txt"
  echo "==> Synced runtime/hub-rules.txt -> $RT/share/wine/hub-rules.txt"
}

case "$TARGET" in
  wine)    build_wine ;;
  dxmt)    build_dxmt ;;
  mtld3d)  build_mtld3d ;;
  rules)   sync_rules ;;
  all)     build_wine; build_dxmt; build_mtld3d; sync_rules ;;
  *)       echo "usage: $0 [wine|dxmt|mtld3d|rules|all]" >&2; exit 2 ;;
esac
