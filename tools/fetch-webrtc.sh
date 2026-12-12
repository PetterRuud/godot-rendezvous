#!/usr/bin/env bash
# Puts Godot's webrtc-native extension (1.2.2, MIT) in addons/webrtc_native, checked against the SHA-256 GitHub
# keeps for the release file. Desktop builds of a game need it; this repository's tests do too. Not kept in git.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=1.2.2-stable
SHA256=98e9446921740d995bd9ca1be48798dc3c2ceed51e044a25ce18b3cff11f56e5
zip=$(mktemp -t webrtc.XXXXXX)
trap 'rm -f "$zip"' EXIT
curl -fsSL -o "$zip" "https://github.com/godotengine/webrtc-native/releases/download/$VERSION/godot-extension-webrtc_native.zip"
if command -v sha256sum > /dev/null; then got=$(sha256sum "$zip" | cut -d' ' -f1); else got=$(shasum -a 256 "$zip" | cut -d' ' -f1); fi
[ "$got" = "$SHA256" ] || { echo "webrtc-native: checksum mismatch ($got)" >&2; exit 1; }
rm -rf addons/webrtc_native
unzip -q -o "$zip" "addons/webrtc_native/*" -d .
echo "webrtc-native $VERSION in addons/webrtc_native"
