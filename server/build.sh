#!/usr/bin/env bash
# Builds the headless Uncensored Local AI server for this Linux machine.
#
#   ./server/build.sh
#
# Output: server/dist/uncensored-local-ai-server/      (ready-to-run folder)
#         server/dist/uncensored-local-ai-server-linux-<arch>.tar.gz
#
# Needs: bash, curl, unzip, tar. A Dart SDK is downloaded into server/.dart-sdk
# if a recent one (3.9+) is not already on PATH. No Flutter needed.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
cd "$HERE"

case "$(uname -m)" in
  x86_64 | amd64) ARCH=x64 ;;
  aarch64 | arm64) ARCH=arm64 ;;
  *) echo "Unsupported CPU architecture: $(uname -m) (need x86_64 or aarch64)" >&2; exit 1 ;;
esac

# ── Dart SDK ────────────────────────────────────────────────────────────────
dart_ok() {
  command -v dart >/dev/null 2>&1 || return 1
  local v; v="$(dart --version 2>&1 | sed -n 's/.*version: \([0-9]*\)\.\([0-9]*\).*/\1 \2/p')"
  set -- $v
  [ "${1:-0}" -gt 3 ] || { [ "${1:-0}" -eq 3 ] && [ "${2:-0}" -ge 9 ]; }
}
if [ -x "$HERE/.dart-sdk/bin/dart" ]; then export PATH="$HERE/.dart-sdk/bin:$PATH"; fi
if ! dart_ok; then
  echo "==> Downloading Dart SDK (linux-$ARCH)…"
  tmp="$(mktemp -d)"
  curl -fsSL -o "$tmp/dart.zip" \
    "https://storage.googleapis.com/dart-archive/channels/stable/release/latest/sdk/dartsdk-linux-$ARCH-release.zip"
  rm -rf "$HERE/.dart-sdk"
  unzip -q "$tmp/dart.zip" -d "$tmp" && mv "$tmp/dart-sdk" "$HERE/.dart-sdk" && rm -rf "$tmp"
  export PATH="$HERE/.dart-sdk/bin:$PATH"
fi
echo "==> $(dart --version 2>&1)"

# ── Build ───────────────────────────────────────────────────────────────────
echo "==> Fetching packages…"
dart pub get
echo "==> Compiling (downloads prebuilt llama.cpp libraries on first run)…"
dart build cli -o "build/cli/linux_$ARCH"

# ── Assemble ────────────────────────────────────────────────────────────────
NAME=uncensored-local-ai-server
OUT="$HERE/dist/$NAME"
rm -rf "$OUT" && mkdir -p "$OUT/assets"
cp -r "build/cli/linux_$ARCH/bundle/bin" "build/cli/linux_$ARCH/bundle/lib" "$OUT/"
cp -r "$ROOT/webui" "$OUT/webui" && rm -f "$OUT/webui/mock_server.mjs"
cp "$ROOT/assets/models_catalog.json" "$OUT/assets/"
cp "$HERE/install.sh" "$HERE/README.md" "$OUT/"
cat > "$OUT/local-ai-server" <<'EOF'
#!/usr/bin/env bash
exec "$(dirname "$(readlink -f "$0")")/bin/server" "$@"
EOF
chmod +x "$OUT/local-ai-server" "$OUT/install.sh"

tar -C "$HERE/dist" -czf "$HERE/dist/$NAME-linux-$ARCH.tar.gz" "$NAME"
echo
echo "Built: $OUT"
echo "       $HERE/dist/$NAME-linux-$ARCH.tar.gz ($(du -h "$HERE/dist/$NAME-linux-$ARCH.tar.gz" | cut -f1))"
echo
echo "Try it:   $OUT/local-ai-server --list-models"
echo "Install:  sudo $OUT/install.sh   (systemd service)"
