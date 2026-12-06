#!/usr/bin/env bash
# Install the packaged counter from its .dmg on a macOS runner that did not
# build it, and prove it runs with no Homebrew libraries available.
#
#   tests/packaging/macos_clean_host.sh <dmg> <dagda-client> <adhoc|test-signed> [test-signing.pem]
#
# What "clean" means here: GitHub's macOS image ships Xcode, which cannot
# be removed, so this script (1) renames /opt/homebrew out of the way for
# the duration (restored on exit; nothing is deleted), (2) checks no SDL3 or
# FreeType is left in /usr/local, and (3) has the smoke assert that every
# file the running app maps is either the OS (/System, /usr/lib) or inside
# the .app - nothing from Homebrew, /usr/local, Xcode or the CLT.
#
# Signing evidence, by kind:
#   adhoc        codesign --verify passes; signature is ad hoc.
#   test-signed  codesign --verify passes; the leaf certificate equals the
#                throwaway test certificate made by macos_test_identity.sh.
# Both: Gatekeeper (spctl) REJECTS the app, which is expected and recorded.
# Only a Developer ID signature plus Apple notarization passes Gatekeeper;
# that needs the publisher's credentials and is not exercised here.
set -euo pipefail
dmg=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
client=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
kind=$3
pem=${4:-}
here=$(cd "$(dirname "$0")" && pwd)
python=/usr/bin/python3            # the OS's, so hiding Homebrew cannot remove it
app_name="Dagda Counter.app"
dest="/Applications/$app_name"

work=$(mktemp -d "${TMPDIR:-/tmp}/dagda-mac-clean.XXXXXX")
hidden=""
installed=""
mounted=""
cleanup() {
  [ -n "$mounted" ] && hdiutil detach -quiet "$work/mnt" || true
  [ -n "$installed" ] && rm -rf -- "$dest"
  [ -n "$hidden" ] && sudo mv /opt/homebrew.dagda-hidden /opt/homebrew
  rm -rf -- "$work"
}
trap cleanup EXIT

echo "== clean host checks"
sw_vers
if [ -e "$dest" ]; then echo "$dest already exists; refusing to replace it"; exit 1; fi
if [ -d /opt/homebrew ]; then
  sudo mv /opt/homebrew /opt/homebrew.dagda-hidden
  hidden=1
  echo "Homebrew hidden for this run (/opt/homebrew renamed; restored on exit)"
fi
if ls /usr/local/lib/libSDL3* /usr/local/lib/libfreetype* 2>/dev/null; then
  echo "SDL3/FreeType present in /usr/local/lib"; exit 1
fi
echo "no Homebrew prefix, no SDL3/FreeType in /usr/local"

echo "== install from the .dmg"
mkdir "$work/mnt"
hdiutil attach -nobrowse -readonly -mountpoint "$work/mnt" "$dmg" >/dev/null
mounted=1
test -L "$work/mnt/Applications"
ditto "$work/mnt/$app_name" "$dest"
installed=1
hdiutil detach -quiet "$work/mnt"
mounted=""

echo "== bundle metadata"
plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist"
plutil -extract CFBundleShortVersionString raw "$dest/Contents/Info.plist"
plutil -extract UTExportedTypeDeclarations.0.UTTypeIdentifier raw "$dest/Contents/Info.plist"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$lsregister" -f "$dest"
"$lsregister" -dump | grep -q "dev.dagda.counter-document" \
  && echo "LaunchServices knows the dev.dagda.counter-document type"

echo "== signature ($kind)"
codesign --verify --deep --strict --verbose=2 "$dest"
details=$(codesign -dvvv "$dest" 2>&1)
echo "$details" | grep -E "^(Identifier|Format|Signature|Authority|TeamIdentifier|Runtime|CodeDirectory)" || true
case "$kind" in
  adhoc)
    echo "$details" | grep -q "^Signature=adhoc" || { echo "expected an ad hoc signature"; exit 1; } ;;
  test-signed)
    [ -n "$pem" ] || { echo "test-signed needs the test certificate"; exit 1; }
    (cd "$work" && codesign -d --extract-certificates "$dest" 2>/dev/null)
    leaf=$(/usr/bin/openssl x509 -inform DER -in "$work/codesign0" -noout -fingerprint -sha1 | sed 's/.*=//')
    want=$(/usr/bin/openssl x509 -in "$pem" -noout -fingerprint -sha1 | sed 's/.*=//')
    [ "$leaf" = "$want" ] || { echo "signed by $leaf, expected the test certificate $want"; exit 1; }
    echo "leaf certificate is the throwaway test certificate ($want)"
    echo "$details" | grep -q "flags=.*runtime" && echo "hardened runtime is on" ;;
  *) echo "unknown kind $kind"; exit 2 ;;
esac
if spctl --assess --type execute --verbose=4 "$dest" 2>"$work/spctl.txt"; then
  echo "Gatekeeper ACCEPTED an app without a notarized Developer ID signature - unexpected"; cat "$work/spctl.txt"; exit 1
fi
echo "Gatekeeper rejects it, as expected without Developer ID + notarization: $(tr '\n' ' ' < "$work/spctl.txt")"

echo "== run the installed app"
mkdir "$work/capture"
"$python" "$here/packaged_counter_smoke.py" \
  --client "$client" --socket "$work/counter.sock" --capture-dir "$work/capture" \
  --loaded-libs "lsof -p {pid} -Fn" \
  --lib-dir ../Frameworks --expect-lib-root "$dest/" \
  --forbid-prefix /opt/homebrew --forbid-prefix /usr/local \
  --forbid-prefix /Applications/Xcode --forbid-prefix /Library/Developer \
  -- "$dest/Contents/MacOS/counter"
echo "MACOS CLEAN HOST ($kind): PASS"
