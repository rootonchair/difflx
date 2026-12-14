#!/usr/bin/env bash
# Build dist/diffLX.app: Swift app + a relocatable Python with the engine installed inside it.
#
#   tools/bundle_app.sh            # build the .app
#   tools/bundle_app.sh --dmg      # also produce dist/diffLX-<version>-macos-arm64.dmg (the website's download)
#   tools/bundle_app.sh --zip      # also produce dist/diffLX-<version>-macos-arm64.zip
#   tools/bundle_app.sh --dmg --zip
#   tools/bundle_app.sh --dmg --notarize   # Developer ID signed, notarized and stapled (see below)
#
# Requirements: Xcode command line tools, uv.
#
# Signing: ad-hoc by default, which macOS blocks when the app is downloaded. For a release, set
#   DIFFLX_SIGN_IDENTITY="Developer ID Application: <name> (<team id>)"   (security find-identity -v -p codesigning)
# to sign with the hardened runtime, and add --notarize with a notarytool profile made once with
#   xcrun notarytool store-credentials difflx-notary --apple-id <apple id> --team-id <team id>
# (DIFFLX_NOTARY_PROFILE picks another profile name).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
APP="$DIST/diffLX.app"
PY_VERSION="3.13"
IDENTITY="${DIFFLX_SIGN_IDENTITY:--}"
NOTARY_PROFILE="${DIFFLX_NOTARY_PROFILE:-difflx-notary}"
NOTARIZE=0
for arg in "$@"; do [ "$arg" = "--notarize" ] && NOTARIZE=1; done
if [ "$NOTARIZE" = 1 ] && [ "$IDENTITY" = "-" ]; then
  echo "--notarize needs DIFFLX_SIGN_IDENTITY set to a Developer ID Application identity" >&2; exit 1
fi
VERSION="$(grep -m1 '^version' "$ROOT/engine/pyproject.toml" | sed -E 's/version = "(.*)"/\1/')"
# Packages the engine never imports at runtime (mflux pulls them in for PyTorch-format checkpoints).
EXCLUDE='^(torch|sympy|networkx|mpmath|opencv-python|matplotlib|contourpy|cycler|kiwisolver|pyparsing|fonttools)=='

echo "==> Building Swift app (release)"
(cd "$ROOT/app" && swift build -c release --product diffLX)
BIN="$(cd "$ROOT/app" && swift build -c release --product diffLX --show-bin-path)/diffLX"

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/engine"
cp "$BIN" "$APP/Contents/MacOS/diffLX"
sed "s/__VERSION__/$VERSION/g" "$ROOT/app/Resources/Info.plist" > "$APP/Contents/Info.plist"
if [ -f "$ROOT/app/Resources/AppIcon.icns" ]; then
  cp "$ROOT/app/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

echo "==> Bundling Python $PY_VERSION"
uv python install "$PY_VERSION" >/dev/null
PY_SRC="$(uv python find "$PY_VERSION" --managed-python)"
# uv's versioned folders are symlinks; resolve to the real install and copy its *contents*.
PY_HOME="$(cd -P "$(dirname "$PY_SRC")/.." && pwd -P)"
mkdir -p "$APP/Contents/Resources/engine/python"
cp -R "$PY_HOME/." "$APP/Contents/Resources/engine/python/"
PY="$APP/Contents/Resources/engine/python/bin/python3"
# Safety: everything below modifies the bundled copy only. Refuse if it is not a real directory
# inside dist/ (a symlink here would point back at the user's own Python).
BUNDLED_PY_HOME="$(cd -P "$APP/Contents/Resources/engine/python" && pwd -P)"
case "$BUNDLED_PY_HOME" in
  "$DIST"/*) ;;
  *) echo "refusing: bundled Python resolves outside dist/ ($BUNDLED_PY_HOME)" >&2; exit 1 ;;
esac
PY_REAL="$(cd -P "$(dirname "$PY")" && pwd -P)/$(basename "$(readlink "$PY" || basename "$PY")")"
case "$PY_REAL" in
  "$BUNDLED_PY_HOME"/*) ;;
  *) echo "refusing: bundled interpreter resolves outside the bundle ($PY_REAL)" >&2; exit 1 ;;
esac
# Drop pieces a GUI-launched interpreter never needs.
rm -rf "$APP/Contents/Resources/engine/python/lib/python$PY_VERSION/test" \
       "$APP/Contents/Resources/engine/python/lib/python$PY_VERSION/idlelib" \
       "$APP/Contents/Resources/engine/python/lib/python$PY_VERSION/tkinter" \
       "$APP/Contents/Resources/engine/python/share"

echo "==> Installing engine dependencies (locked)"
REQ="$(mktemp)"
(cd "$ROOT/engine" && uv export --frozen --no-dev --no-hashes --no-emit-project --extra local-llm --format requirements-txt) \
  | grep -v -E "$EXCLUDE" | grep -v '^\s*#' | grep -v '^-e' > "$REQ"
# local-llm brings mlx-vlm, the planning agent's runtime.
# mflux and mlx-vlm declare torch/opencv/matplotlib as hard deps; install exactly the lock without them
# (the export already lists every dependency), then mflux without deps.
grep -v -E '^mflux ?(==|@)' "$REQ" > "$REQ.rest"
uv pip install --python "$PY" --no-cache --break-system-packages --no-deps -r "$REQ.rest" >/dev/null
uv pip install --python "$PY" --no-cache --break-system-packages --no-deps "$(grep -E '^mflux ?(==|@)' "$REQ")" >/dev/null
uv pip install --python "$PY" --no-cache --break-system-packages --no-deps "$ROOT/engine" >/dev/null
rm -f "$REQ" "$REQ.rest"

echo "==> Adding the MCP launcher for other agents"
# What Claude Code, Codex or Antigravity run to use diffLX (Settings → Other Apps adds it for them). It runs
# the bundled Python with its caches outside the app, like the engine, so the app's signature stays valid.
cat > "$APP/Contents/Resources/difflx-mcp" <<'LAUNCHER'
#!/bin/sh
# diffLX's MCP server for other agents. It uses the running diffLX app, and opens it when needed.
here="$(cd "$(dirname "$0")" && pwd -P)"
exec "$here/engine/python/bin/python3" -I -X "pycache_prefix=$HOME/Library/Caches/io.github.difflx.app/pycache" -m difflx.cli mcp "$@"
LAUNCHER
chmod 755 "$APP/Contents/Resources/difflx-mcp"

echo "==> Smoke-testing the bundled engine"
"$PY" -I -c "import difflx, difflx.api, difflx.adapters.mflux_adapter, mflux.models.flux2.variants, mflux.models.z_image.variants.z_image, mlx_lm, mlx_vlm; print('engine import ok', difflx.__version__)"

echo "==> Cleaning bytecode caches and static libraries"
find "$APP/Contents/Resources/engine" -name "__pycache__" -type d -prune -exec rm -rf {} +
# Static libraries are only for compiling extensions; nothing loads them at runtime.
find "$APP/Contents/Resources/engine" -name "*.a" -type f -delete

# Signs inside out: every Mach-O file in the engine, then the interpreters, then the app. With a real
# identity, the hardened runtime and a secure timestamp, both required for notarization.
sign() {
  if [ "$IDENTITY" = "-" ]; then
    codesign --force --sign - --timestamp=none "$@"
  else
    codesign --force --sign "$IDENTITY" --timestamp --options runtime "$@"
  fi
}
echo "==> Signing ($([ "$IDENTITY" = "-" ] && echo ad-hoc || echo "$IDENTITY"))"
ENGINE="$APP/Contents/Resources/engine"
PY_BIN="$(cd -P "$ENGINE/python/bin" && pwd -P)"
MACHO="$(mktemp)"
find "$ENGINE" -type f ! -path "$PY_BIN/*" -print0 | xargs -0 file --no-pad -F '|||' | grep -E '\|\|\| Mach-O' | sed 's/|||.*//' | sort -u > "$MACHO"
FILES=()
while IFS= read -r f; do FILES+=("$f"); done < "$MACHO"
for ((i = 0; i < ${#FILES[@]}; i += 50)); do
  sign "${FILES[@]:i:50}" 2>/dev/null || for f in "${FILES[@]:i:50}"; do
    sign "$f" || { echo "cannot sign $f" >&2; exit 1; }
  done
done
echo "    $(wc -l < "$MACHO" | tr -d ' ') libraries"
rm -f "$MACHO"
find "$PY_BIN" -type f -perm +111 -print0 | xargs -0 file --no-pad -F '|||' | grep -E '\|\|\| Mach-O' | sed 's/|||.*//' | sort -u |
  while IFS= read -r f; do sign --entitlements "$ROOT/tools/engine.entitlements" "$f"; done
sign "$APP/Contents/MacOS/diffLX"
sign "$APP"
codesign --verify --deep --strict --verbose=1 "$APP" 2>&1 | tail -1
if [ "$IDENTITY" != "-" ]; then
  echo "==> Smoke-testing the engine under the hardened runtime"
  # -B: writing bytecode into the signed bundle would break its seal.
  "$PY" -I -B -c "import difflx.api, mlx.core as mx, mlx_vlm; print('signed engine ok', mx.array([1, 2]).sum().item())"
fi
# The MCP launcher starts and lists its tools (it needs no running app for that).
python3 - "$APP/Contents/Resources/difflx-mcp" <<'CHECK'
import json, subprocess, sys
p = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
send = lambda m: (p.stdin.write(json.dumps(m) + "\n"), p.stdin.flush())
send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "build", "version": "1"}}})
p.stdout.readline()
send({"jsonrpc": "2.0", "method": "notifications/initialized"})
send({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
tools = [t["name"] for t in json.loads(p.stdout.readline())["result"]["tools"]]
p.kill()
assert "generate_image" in tools, tools
print("MCP launcher ok:", ", ".join(tools))
CHECK
# Nothing may change inside the app after signing (notarization rejects it and macOS calls it damaged).
codesign --verify --deep --strict "$APP" || { echo "the app changed after signing" >&2; exit 1; }

notarize() {  # notarize <file to submit>; the caller staples
  echo "==> Notarizing $(basename "$1") (usually a few minutes)"
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --timeout 1h | tee "$DIST/notary.log"
  grep -q "status: Accepted" "$DIST/notary.log" || {
    id="$(sed -n 's/^ *id: //p' "$DIST/notary.log" | head -1)"
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
    exit 1
  }
}
if [ "$NOTARIZE" = 1 ]; then
  SUBMIT="$DIST/notarize-app.zip"
  rm -f "$SUBMIT"
  (cd "$DIST" && ditto -c -k --sequesterRsrc --keepParent diffLX.app "$SUBMIT")
  notarize "$SUBMIT"
  rm -f "$SUBMIT"
  xcrun stapler staple "$APP"
fi

du -sh "$APP"

for arg in "$@"; do
  case "$arg" in
    --notarize) ;;
    --zip)
      ZIP="$DIST/diffLX-$VERSION-macos-arm64.zip"
      rm -f "$ZIP"
      (cd "$DIST" && ditto -c -k --sequesterRsrc --keepParent diffLX.app "$ZIP")
      (cd "$DIST" && shasum -a 256 "$(basename "$ZIP")" | tee "$(basename "$ZIP").sha256")
      ;;
    --dmg)
      DMG="$DIST/diffLX-$VERSION-macos-arm64.dmg"
      DIFFLX_SIGN_IDENTITY="$IDENTITY" "$ROOT/tools/make_dmg.sh" "$APP" "$DMG"
      if [ "$NOTARIZE" = 1 ]; then
        notarize "$DMG"
        xcrun stapler staple "$DMG"
        (cd "$DIST" && shasum -a 256 "$(basename "$DMG")" | tee "$(basename "$DMG").sha256")
      fi
      ;;
  esac
done
echo "==> Done: $APP"
