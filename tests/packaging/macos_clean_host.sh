#!/usr/bin/env bash
# Install the packaged counter from its .dmg and prove it runs without any
# Homebrew, /usr/local or developer-tool libraries.
#
#   tests/packaging/macos_clean_host.sh <dmg> <dagda-client> <adhoc|test-signed> [test-signing.pem]
#
# Safe on a personal Mac: it changes nothing outside its own temp
# directory. The app is copied out of the .dmg into that directory and
# launched under sandbox-exec with reads of /opt/homebrew, /usr/local,
# /Library/Developer and Xcode denied, so it cannot load anything from
# them even where they are installed. The smoke then proves from the
# running process's mapped files that SDL3 and FreeType come from the
# bundle's Frameworks and nothing comes from those locations.
#
# Only on a GitHub-hosted runner (GITHUB_ACTIONS=true and
# RUNNER_ENVIRONMENT=github-hosted) does it also do what a user does:
# install into /Applications (refusing if that path already exists) and
# register the bundle with LaunchServices. Both are undone at exit.
#
# Signing evidence, by kind:
#   adhoc        codesign --verify passes; signature is ad hoc; no
#                disable-library-validation entitlement.
#   test-signed  codesign --verify passes; the leaf certificate equals the
#                throwaway test certificate made by macos_test_identity.sh;
#                hardened runtime, no Team ID, and the
#                disable-library-validation entitlement (#378).
# Both: Gatekeeper (spctl) REJECTS the app, which is expected and recorded.
# Only a Developer ID signature plus Apple notarization passes Gatekeeper;
# that needs the publisher's credentials and is not exercised here.
set -euo pipefail
dmg=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
client=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
kind=$3
pem=${4:-}
here=$(cd "$(dirname "$0")" && pwd)
python=/usr/bin/python3
app_name="Dagda Counter.app"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

hosted_ci=""
if [ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ]; then
  hosted_ci=1
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/dagda-mac-clean.XXXXXX")
# The real path: TMPDIR ends in a slash and /var links to /private/var,
# while the app reports where it really runs from.
work=$(cd "$work" && pwd -P)
dest=""
installed_system=""
registered=""
mounted=""
cleanup() {
  if [ -n "$mounted" ]; then hdiutil detach -quiet "$work/mnt" || true; fi
  if [ -n "$registered" ]; then "$lsregister" -u "$dest" >/dev/null 2>&1 || true; fi
  if [ -n "$installed_system" ]; then rm -rf -- "$dest"; fi
  rm -rf -- "$work"
}
trap cleanup EXIT

echo "== host"
sw_vers
for p in /opt/homebrew /usr/local/lib/libSDL3.0.dylib /usr/local/lib/libfreetype.6.dylib /Applications/Xcode.app; do
  if [ -e "$p" ]; then echo "present on this host (denied to the app): $p"; fi
done

if [ -n "$hosted_ci" ]; then
  dest="/Applications/$app_name"
  if [ -e "$dest" ]; then echo "$dest already exists; refusing to replace it"; exit 1; fi
else
  mkdir "$work/Applications"
  dest="$work/Applications/$app_name"
  echo "not a GitHub-hosted runner: installing into $dest only, changing nothing else"
fi

echo "== install from the .dmg"
mkdir "$work/mnt"
hdiutil attach -nobrowse -readonly -mountpoint "$work/mnt" "$dmg" >/dev/null
mounted=1
test -L "$work/mnt/Applications"
ditto "$work/mnt/$app_name" "$dest"
if [ -n "$hosted_ci" ]; then installed_system=1; fi
hdiutil detach -quiet "$work/mnt"
mounted=""
echo "installed $dest"

echo "== bundle metadata"
plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist"
plutil -extract CFBundleShortVersionString raw "$dest/Contents/Info.plist"
plutil -extract UTExportedTypeDeclarations.0.UTTypeIdentifier raw "$dest/Contents/Info.plist"
# The open_with_only type: imported, ranked Alternate, so this app is never its default.
[ "$(plutil -extract UTImportedTypeDeclarations.0.UTTypeIdentifier raw "$dest/Contents/Info.plist")" = dev.dagda.shared-document ]
[ "$(plutil -extract CFBundleDocumentTypes.1.LSHandlerRank raw "$dest/Contents/Info.plist")" = Alternate ]
[ "$(plutil -extract CFBundleDocumentTypes.0.LSHandlerRank raw "$dest/Contents/Info.plist")" = Owner ]
if [ -n "$hosted_ci" ]; then
  "$lsregister" -f "$dest"
  registered=1
  "$lsregister" -dump | grep -q "dev.dagda.counter-document" \
    || { echo "LaunchServices did not register dev.dagda.counter-document"; exit 1; }
  echo "LaunchServices knows the dev.dagda.counter-document type"
fi

echo "== signature ($kind)"
codesign --verify --deep --strict --verbose=2 "$dest"
details=$(codesign -dvvv "$dest" 2>&1)
echo "$details" | grep -E "^(Identifier|Format|Signature|Authority|TeamIdentifier|Runtime|CodeDirectory)" || true
# Library validation may be turned off only for the throwaway test identity
# (#378); an ad hoc build, like a publisher's, must never carry it.
codesign -d --entitlements - --xml "$dest" > "$work/entitlements.plist" 2>/dev/null || true
dlv=$(/usr/bin/python3 -c 'import plistlib,sys
d=sys.stdin.buffer.read()
print(plistlib.loads(d).get("com.apple.security.cs.disable-library-validation") is True if d.strip() else False)' \
  < "$work/entitlements.plist")
echo "disable-library-validation entitlement: $dlv"
case "$kind" in
  adhoc)
    echo "$details" | grep -q "^Signature=adhoc" || { echo "expected an ad hoc signature"; exit 1; }
    [ "$dlv" = False ] || { echo "an ad hoc build must not disable library validation"; exit 1; } ;;
  test-signed)
    [ -n "$pem" ] || { echo "test-signed needs the test certificate"; exit 1; }
    (cd "$work" && codesign -d --extract-certificates "$dest" 2>/dev/null)
    leaf=$(/usr/bin/openssl x509 -inform DER -in "$work/codesign0" -noout -fingerprint -sha1 | sed 's/.*=//')
    want=$(/usr/bin/openssl x509 -in "$pem" -noout -fingerprint -sha1 | sed 's/.*=//')
    [ "$leaf" = "$want" ] || { echo "signed by $leaf, expected the test certificate $want"; exit 1; }
    echo "leaf certificate is the throwaway test certificate ($want)"
    echo "$details" | grep -q "flags=.*runtime" || { echo "expected the hardened runtime"; exit 1; }
    echo "hardened runtime is on"
    echo "$details" | grep -q "^TeamIdentifier=not set" || { echo "the test identity should have no Team ID"; exit 1; }
    # No Team ID: under the hardened runtime, library validation on macOS 26
    # refuses the bundled dylibs, so the test build carries this
    # entitlement and nothing else does.
    [ "$dlv" = True ] || { echo "the test-signed build needs disable-library-validation (#378)"; exit 1; } ;;
  *) echo "unknown kind $kind"; exit 2 ;;
esac
if spctl --assess --type execute --verbose=4 "$dest" 2>"$work/spctl.txt"; then
  echo "Gatekeeper ACCEPTED an app without a notarized Developer ID signature - unexpected"; cat "$work/spctl.txt"; exit 1
fi
echo "Gatekeeper rejects it, as expected without Developer ID + notarization: $(tr '\n' ' ' < "$work/spctl.txt")"

echo "== run the installed app, isolated from developer libraries"
cat > "$work/isolate.sb" <<'EOF'
(version 1)
(allow default)
(deny file-read* file-map-executable
  (subpath "/opt/homebrew")
  (subpath "/usr/local")
  (subpath "/Library/Developer")
  (subpath "/Applications/Xcode.app"))
EOF
mkdir "$work/capture"
"$python" "$here/packaged_counter_smoke.py" \
  --client "$client" --socket "$work/counter.sock" --capture-dir "$work/capture" \
  --loaded-libs "lsof -p {pid} -Fn" \
  --lib-dir ../Frameworks --expect-lib-root "$dest/" \
  --forbid-prefix /opt/homebrew --forbid-prefix /usr/local \
  --forbid-prefix /Applications/Xcode.app --forbid-prefix /Library/Developer \
  -- /usr/bin/sandbox-exec -f "$work/isolate.sb" "$dest/Contents/MacOS/counter"
echo "MACOS CLEAN HOST ($kind): PASS"
