#!/usr/bin/env bash
# Development run: wraps the debug binary in a minimal .app (engine runs from ../engine via uv).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
(cd "$ROOT/app" && swift build --product diffLX)
BIN="$(cd "$ROOT/app" && swift build --product diffLX --show-bin-path)/diffLX"
APP="$ROOT/app/.build/diffLX-dev.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/diffLX"
sed "s/__VERSION__/dev/g; s/io.github.difflx.app/io.github.difflx.app.dev/" "$ROOT/app/Resources/Info.plist" > "$APP/Contents/Info.plist"
[ -f "$ROOT/app/Resources/AppIcon.icns" ] && cp "$ROOT/app/Resources/AppIcon.icns" "$APP/Contents/Resources/"
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
if [ -n "${DIFFLX_HARNESS:-}" ]; then "$APP/Contents/MacOS/diffLX"; else open -n "$APP"; fi
