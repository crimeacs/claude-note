#!/usr/bin/env bash
# Builds Personal Assistant, signs it with a stable self-signed identity (macOS ties the
# Microphone and Screen Recording permissions to it, so they survive rebuilds), installs it in
# /Applications, links the `personal-assistant` command into ~/.local/bin, and opens it.
#
#   bash Install.sh             build, install, open
#   bash Install.sh --no-open   build and install only
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Personal Assistant"
DEST="/Applications/$APP_NAME.app"
SIGN_IDENTITY="Personal Assistant Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
OPEN=1; [[ "${1:-}" == "--no-open" ]] && OPEN=0

ensure_identity() {
  security find-identity "$KEYCHAIN" 2>/dev/null | grep -q "$SIGN_IDENTITY" && return 0
  echo "==> creating the code-signing identity '$SIGN_IDENTITY' (once)"
  local tmp; tmp="$(mktemp -d)"
  cat > "$tmp/cs.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = $SIGN_IDENTITY
[v3]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
CNF
  openssl req -x509 -newkey rsa:2048 -keyout "$tmp/k.key" -out "$tmp/c.crt" -days 3650 -nodes -config "$tmp/cs.cnf" >/dev/null 2>&1
  openssl pkcs12 -export -inkey "$tmp/k.key" -in "$tmp/c.crt" -out "$tmp/i.p12" -passout pass:pa -name "$SIGN_IDENTITY" >/dev/null 2>&1 \
    || openssl pkcs12 -legacy -export -inkey "$tmp/k.key" -in "$tmp/c.crt" -out "$tmp/i.p12" -passout pass:pa -name "$SIGN_IDENTITY" >/dev/null 2>&1
  security import "$tmp/i.p12" -k "$KEYCHAIN" -P pa -T /usr/bin/codesign -A >/dev/null
  rm -rf "$tmp"
  security find-identity "$KEYCHAIN" 2>/dev/null | grep -q "$SIGN_IDENTITY"
}

echo "==> swift build -c release"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/PersonalAssistant"

STAGE="$(mktemp -d)/$APP_NAME.app"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
cp "$BIN" "$STAGE/Contents/MacOS/$APP_NAME"
cp Info.plist "$STAGE/Contents/Info.plist"
cp Resources/AppIcon.icns "$STAGE/Contents/Resources/AppIcon.icns"
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" -c "Set :CFBundleShortVersionString 0.1.$BUILD" "$STAGE/Contents/Info.plist"

if ensure_identity; then SIGN="$SIGN_IDENTITY"; else
  echo "!! could not create a signing identity; signing ad hoc (permissions must be re-granted after each build)"; SIGN="-"
fi
codesign --force --deep --sign "$SIGN" "$STAGE"

if pgrep -x "$APP_NAME" >/dev/null; then
  echo "==> quitting the running app (a recording in progress is finished first)"
  osascript -e "tell application \"$APP_NAME\" to quit" >/dev/null 2>&1 || true
  for _ in $(seq 1 20); do pgrep -x "$APP_NAME" >/dev/null || break; sleep 0.5; done
fi
rm -rf "$DEST"
mv "$STAGE" "$DEST"
mkdir -p "$HOME/.local/bin"
ln -sf "$DEST/Contents/MacOS/$APP_NAME" "$HOME/.local/bin/personal-assistant"
echo "==> installed $DEST"
echo "    command: personal-assistant (in ~/.local/bin)"
[[ "$OPEN" == 1 ]] && open "$DEST"
exit 0
