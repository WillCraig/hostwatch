#!/usr/bin/env bash
# Verifies build-app/HostwatchBar.app: Info.plist is valid and correct, the signature is ad-hoc and intact.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${1:-build-app/HostwatchBar.app}"
PLIST="$APP/Contents/Info.plist"
fail() { echo "verify-app: $*" >&2; exit 1; }

[[ -d "$APP" ]] || fail "missing $APP"
plutil -lint "$PLIST" >/dev/null || fail "Info.plist is not a valid plist"
pb() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST"; }

[[ "$(pb LSUIElement)" == "true" ]] || fail "LSUIElement must be true (no Dock icon)"
[[ "$(pb CFBundleExecutable)" == "HostwatchBar" ]] || fail "CFBundleExecutable mismatch"
[[ "$(pb CFBundleIdentifier)" == "com.willcraig.hostwatch.bar" ]] || fail "CFBundleIdentifier mismatch"
[[ "$(pb CFBundlePackageType)" == "APPL" ]] || fail "CFBundlePackageType must be APPL"
[[ -n "$(pb CFBundleShortVersionString)" ]] || fail "missing version"
[[ "$(pb LSMinimumSystemVersion)" == "14.0" ]] || fail "LSMinimumSystemVersion must be 14.0"
[[ -x "$APP/Contents/MacOS/HostwatchBar" ]] || fail "app executable missing"
[[ -x "$APP/Contents/Resources/hostwatch" ]] || fail "bundled CLI missing"

codesign --verify --deep --strict "$APP" || fail "code signature is invalid"
sig="$(codesign -dv "$APP" 2>&1 || true)"
case "$sig" in *"Signature=adhoc"*) ;; *) fail "expected an ad-hoc signature" ;; esac
"$APP/Contents/Resources/hostwatch" --version >/dev/null || fail "bundled CLI does not run"

echo "verify-app: OK ($(pb CFBundleShortVersionString), ad-hoc signed, LSUIElement)"
