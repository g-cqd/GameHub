#!/usr/bin/env bash
# Generate AppIcon.icns, build GTBikeV Launcher.app via XcodeGen + xcodebuild,
# and install cleanly into /Applications/GTBikeV Launcher.app.
#
# Usage:
#   ./build-install.sh [release|debug] [target_dir]
set -euo pipefail

configuration="${1:-release}"
target_dir="${2:-/Applications}"
cd "$(dirname "$0")"

case "$configuration" in
    debug) scheme_configuration=Debug ;;
    *)     scheme_configuration=Release ;;
esac

# Generate native bicycle AppIcon.icns if not already present
if [ ! -f "Resources/AppIcon.icns" ]; then
    iconset="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$iconset"
    swift - "$iconset" <<'SWIFT'
import AppKit
import Foundation

let outDir = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png"),
]

for (px, name) in sizes {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let rect = NSRect(x: 0, y: 0, width: s, height: s)
    let card = rect.insetBy(dx: s * 0.08, dy: s * 0.08)
    let path = NSBezierPath(roundedRect: card, xRadius: s * 0.22, yRadius: s * 0.22)
    let grad = NSGradient(
        starting: NSColor(calibratedRed: 0.12, green: 0.62, blue: 0.42, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.06, green: 0.26, blue: 0.42, alpha: 1.0)
    )!
    grad.draw(in: path, angle: -55)

    if let sym = NSImage(systemSymbolName: "bicycle", accessibilityDescription: nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: s * 0.44, weight: .semibold)
        let configured = sym.withSymbolConfiguration(cfg) ?? sym
        let tinted = NSImage(size: configured.size, flipped: false) { r in
            configured.draw(in: r)
            NSColor.white.set()
            r.fill(using: .sourceAtop)
            return true
        }
        let imgSize = tinted.size
        tinted.draw(in: NSRect(
            x: (s - imgSize.width) / 2,
            y: (s - imgSize.height) / 2,
            width: imgSize.width,
            height: imgSize.height
        ))
    }

    NSGraphicsContext.restoreGraphicsState()
    let data = rep.representation(using: .png, properties: [:])!
    try! data.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
}
SWIFT
    iconutil -c icns "$iconset" -o "Resources/AppIcon.icns"
    rm -rf "$(dirname "$iconset")"
fi

derived=".build/xcode"
log="$(mktemp)"
trap 'rm -f "$log"' EXIT

xcodegen generate --quiet

if ! xcodebuild -project GTBikeVLauncher.xcodeproj \
    -scheme GTBikeVLauncher \
    -configuration "$scheme_configuration" \
    -derivedDataPath "$derived" \
    build >"$log" 2>&1; then
    grep -E "error:|BUILD FAILED" "$log" >&2 || tail -30 "$log" >&2
    exit 1
fi

ours="$(grep -E "^$PWD/Sources/[^:]+:[0-9]+:[0-9]+: warning:" "$log" | sort -u || true)"
if [ -n "$ours" ]; then
    printf 'build-install: warnings in sources:\n%s\n' "$ours" >&2
    exit 1
fi

built="$derived/Build/Products/$scheme_configuration/GTBikeV Launcher.app"
codesign --verify --deep --strict "$built"

target="$target_dir/GTBikeV Launcher.app"
osascript -e 'tell application "GTBikeV Launcher" to quit' >/dev/null 2>&1 || true
sleep 0.5
rm -rf "$target.new"
ditto "$built" "$target.new"
rm -rf "$target"
mv "$target.new" "$target"
codesign --verify --deep --strict "$target"

lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [ -x "$lsregister" ]; then
    "$lsregister" -u "$built" 2>/dev/null || true
    "$lsregister" -f "$target" 2>/dev/null || true
fi

details="$(codesign -dvv "$target" 2>&1 || true)"
id="$(printf '%s\n' "$details" | sed -n 's/^Identifier=//p' | head -n 1)"
team="$(printf '%s\n' "$details" | sed -n 's/^TeamIdentifier=//p' | head -n 1)"
auth="$(printf '%s\n' "$details" | sed -n 's/^Authority=//p' | head -n 1)"
echo "installed: $target (id=$id, team=$team, authority=${auth:-ad hoc})"
