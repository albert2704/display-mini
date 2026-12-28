#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
export PATH="$HOME/.local/bin:$PATH"
if ! command -v blood >/dev/null 2>&1; then
  export PATH="$HOME/.local/bin:$PATH"
fi
blood test
blood check
blood lint
blood build --release -o app
APP="$ROOT/dist/Display Mini.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp "$ROOT/app" "$APP/Contents/MacOS/DisplayMini"
cp "$ROOT/vendor/m1ddc" "$APP/Contents/Helpers/m1ddc"
chmod +x "$APP/Contents/MacOS/DisplayMini" "$APP/Contents/Helpers/m1ddc"
cp "$ROOT/resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/THIRD_PARTY_NOTICES.md" "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md"
cp "$ROOT/vendor/m1ddc-LICENSE.txt" "$APP/Contents/Resources/m1ddc-LICENSE.txt"
cp "$ROOT/vendor/m1ddc-SOURCE.txt" "$APP/Contents/Resources/m1ddc-SOURCE.txt"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/Display-Mini-LICENSE.txt"
printf 'APPL????' > "$APP/Contents/PkgInfo"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
echo "Packaged: $APP"
