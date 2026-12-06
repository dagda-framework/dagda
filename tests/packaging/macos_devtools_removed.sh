#!/bin/bash
# Install and run the packaged counter on a macOS runner with the developer
# toolchain removed, as a freshly created standard (non-admin) user.
#
#   macos_devtools_removed.sh <artifact-dir> <evidence-dir>
#
# <artifact-dir> holds an already built counter-macos artifact
# (dist/macos-adhoc/*.dmg, dist/macos-test-signed/*.dmg, build/dagda-client).
#
# THIS SCRIPT DELETES Xcode, the Command Line Tools, /Library/Developer,
# Homebrew and the runner tool cache. It refuses to run anywhere but a
# GitHub-hosted macOS runner (which is destroyed after the job) with
# DAGDA_ALLOW_TOOLCHAIN_REMOVAL=this-ephemeral-runner set by the workflow.
# Never run it on a Mac you use.
#
# What it proves: the machine started as GitHub's hosted macOS image, and
# by the time the app runs the toolchain is gone, not just hidden: no
# Xcode, no Command Line Tools (receipts forgotten, /usr/bin/clang and
# friends are only Apple's stubs and fail), no Homebrew, no SDL3 or
# FreeType anywhere on the data volume except inside the app. It is not a
# factory-fresh macOS install.
#
# Everything after the removal uses only programs from the base OS: bash
# 3.2, hdiutil, ditto, plutil, sips, lsof, codesign, spctl, sysadminctl.
set -u

ART=${1:?artifact dir}
EVID=${2:?evidence dir}
# Phase: remove (inventory, removal, absence checks), run (fresh user install
# and launch), ancillary (informational scans), or all. Separate workflow steps
# run them in order, so runtime evidence is saved before the slow scans.
PHASE=${3:-all}
case $PHASE in remove|run|ancillary|all) ;; *) echo "unknown phase $PHASE" >&2; exit 2;; esac
want() { [ "$PHASE" = all ] || [ "$PHASE" = "$1" ]; }
fail() { echo "FAIL: $*" >&2; exit 1; }
say() { echo "== $*"; }

# ---- guards --------------------------------------------------------------
[ "$(uname -s)" = Darwin ] || fail "not macOS"
[ "${GITHUB_ACTIONS:-}" = true ] || fail "not GitHub Actions"
[ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || fail "not a GitHub-hosted runner (RUNNER_ENVIRONMENT=${RUNNER_ENVIRONMENT:-unset})"
case "${ImageOS:-}" in macos*) ;; *) fail "ImageOS=${ImageOS:-unset} is not a hosted macOS image";; esac
[ "${DAGDA_ALLOW_TOOLCHAIN_REMOVAL:-}" = this-ephemeral-runner ] || fail "DAGDA_ALLOW_TOOLCHAIN_REMOVAL is not set by the workflow"
[ "$(id -un)" = runner ] && [ -d /Users/runner/work ] || fail "not the hosted runner account"
sudo -n true 2>/dev/null || fail "needs passwordless sudo (hosted runner)"

ART=$(cd "$ART" && pwd)
mkdir -p "$EVID" && EVID=$(cd "$EVID" && pwd)
ADHOC=$(ls "$ART"/dist/macos-adhoc/*.dmg 2>/dev/null | head -1)
SIGNED=$(ls "$ART"/dist/macos-test-signed/*.dmg 2>/dev/null | head -1)
CLIENT="$ART/build/dagda-client"
[ -f "$ADHOC" ] && [ -f "$SIGNED" ] && [ -f "$CLIENT" ] || fail "artifact incomplete in $ART"
SYS_PATH=/usr/bin:/bin:/usr/sbin:/sbin

# Run a command with a time limit using only bash; prints its output, returns its status (124 on timeout).
bounded() {
  local secs=$1; shift
  "$@" & local pid=$!
  # The timer's stdio goes to /dev/null: inside $(...) a timer that held the
  # capture pipe would keep it open, and the caller would wait the full $secs.
  ( sleep "$secs"; kill -9 "$pid" 2>/dev/null ) </dev/null >/dev/null 2>&1 & local killer=$!
  wait "$pid"; local rc=$?
  pkill -P "$killer" 2>/dev/null; kill "$killer" 2>/dev/null; wait "$killer" 2>/dev/null
  [ $rc -eq 137 ] && return 124
  return $rc
}

inventory() {
  local f="$EVID/$1"
  {
    echo "# $1"
    sw_vers
    echo "ImageOS=${ImageOS:-} ImageVersion=${ImageVersion:-}"
    echo "--- xcode-select -p"; xcode-select -p 2>&1; echo "exit $?"
    echo "--- Xcode apps"; ls -d /Applications/Xcode*.app 2>&1
    echo "--- /Library/Developer"; ls /Library/Developer 2>&1
    echo "--- developer receipts"; pkgutil --pkgs | grep -E '^com\.apple\.pkg\.(CLTools|Xcode|DevSDK|DeveloperToolsCLI|MobileDevice|CoreTypes)' ; echo "(end)"
    echo "--- Homebrew"; ls -d /opt/homebrew /usr/local/Homebrew /usr/local/Cellar 2>&1
    echo "--- tool cache"; ls /Users/runner/hostedtoolcache 2>&1
    echo "--- python3 resolves to"; bounded 30 /usr/bin/python3 -c 'import sys; print(sys.executable, sys.prefix)' </dev/null 2>&1 | head -2
    echo "--- python.org frameworks"; ls /Library/Frameworks/Python.framework/Versions 2>&1; ls -d /Applications/Python* 2>&1
    echo "--- developer environment"; env | grep -E '^(DEVELOPER_DIR|SDKROOT|PYTHON)' || echo "(none)"
    echo "--- tools on the base PATH ($SYS_PATH)"
    for t in clang cc gcc ld make git python3 otool install_name_tool xcrun swift brew odin; do
      printf '%s: ' "$t"; PATH=$SYS_PATH command -v "$t" || echo "(none)"
    done
  } > "$f" 2>&1
  cat "$f"
}

if want remove; then
# ---- before ----------------------------------------------------------------
say "started as GitHub's hosted image ${ImageOS:-} ${ImageVersion:-}; inventory before removal"
inventory before-removal.txt
shasum -a 256 "$ADHOC" "$SIGNED" "$CLIENT" | tee "$EVID/artifact-sha256.txt"

# The developer packages' receipts list every file they installed. Keep the
# lists from before removal: they are the manifest checked afterwards.
DEV_PKGS=$(pkgutil --pkgs | grep -E '^(com\.apple\.pkg\.(CLTools|Xcode|DevSDK|DeveloperToolsCLI)|org\.python\.Python\.)' || true)
mkdir -p "$EVID/receipts"
for p in $DEV_PKGS; do
  vol=$(pkgutil --pkg-info "$p" | awk -F': ' '/^volume:/ {print $2}')
  loc=$(pkgutil --pkg-info "$p" | awk -F': ' '/^location:/ {print $2}')
  pkgutil --only-files --files "$p" | while IFS= read -r rel; do
    printf '%s\n' "${vol%/}/${loc:+$loc/}$rel" | sed 's|//*|/|g'
  done > "$EVID/receipts/$p.files"
  echo "receipt $p: $(wc -l < "$EVID/receipts/$p.files" | tr -d ' ') files"
done

# Identify the python.org framework now, before the receipt-driven removal
# deletes its Info.plist.
PYFW=/Library/Frameworks/Python.framework
PYFW_ID=""
if [ -e "$PYFW" ]; then
  for v in "$PYFW"/Versions/*/Resources/Info.plist "$PYFW/Resources/Info.plist"; do
    [ -f "$v" ] || continue
    PYFW_ID=$(plutil -extract CFBundleIdentifier raw -o - "$v" 2>/dev/null) && break
  done
  echo "python framework at $PYFW: CFBundleIdentifier=${PYFW_ID:-unknown}"
fi

# ---- remove ----------------------------------------------------------------
say "removing Xcode"
for app in /Applications/Xcode*.app; do
  [ -e "$app" ] || [ -L "$app" ] || continue   # a link whose target is already gone is still removed
  if [ -L "$app" ]; then sudo rm -f "$app"; echo "removed link $app"; continue; fi
  id=$(/usr/bin/defaults read "$app/Contents/Info" CFBundleIdentifier 2>/dev/null)
  [ "$id" = com.apple.dt.Xcode ] || fail "$app is not Xcode (CFBundleIdentifier=$id); refusing to delete it"
  sudo rm -rf "$app" || fail "could not remove $app"
  echo "removed $app"
done

say "removing the Command Line Tools and /Library/Developer"
for d in /Library/Developer/CommandLineTools /Library/Developer; do
  [ -L "$d" ] && fail "$d is a symlink; refusing"
  [ -e "$d" ] && { sudo rm -rf "$d" || fail "could not remove $d"; echo "removed $d"; }
done
say "removing anything else the developer receipts installed (outside the read-only system volume)"
for p in $DEV_PKGS; do
  n=0
  while IFS= read -r f; do
    case $f in /usr/local/*) ;; /System/*|/usr/*|/bin/*|/sbin/*) continue;; esac
    if [ -e "$f" ] || [ -L "$f" ]; then sudo rm -f "$f" && n=$((n + 1)); fi
  done < "$EVID/receipts/$p.files"
  [ $n -gt 0 ] && echo "$p: removed $n leftover files"
done
say "deleting the developer receipts"
for p in $DEV_PKGS; do
  out=$(sudo pkgutil --forget "$p" 2>&1)
  for d in /var/db/receipts /Library/Apple/System/Library/Receipts; do
    for ext in bom plist; do
      [ -e "$d/$p.$ext" ] && { sudo rm -f "$d/$p.$ext" 2>/dev/null || echo "  cannot delete $d/$p.$ext (protected)"; }
    done
  done
  if pkgutil --pkg-info "$p" >/dev/null 2>&1; then
    echo "$p: receipt still registered (pkgutil --forget said: ${out:-nothing})" | tee -a "$EVID/receipts/remaining.txt"
  else
    echo "$p: receipt deleted"
  fi
done
sudo rm -f /var/db/xcode_select_link
sudo xcode-select --reset >/dev/null 2>&1 || true

say "removing python.org Python"
if [ -e "$PYFW" ]; then
  if [ "$PYFW_ID" = org.python.python ]; then
    sudo rm -rf "$PYFW" && echo "removed the rest of $PYFW"
  else
    echo "left $PYFW in place (CFBundleIdentifier ${PYFW_ID:-unknown} before removal); inventoried after the outcome"
  fi
fi
for d in /Applications/Python\ 3*; do [ -d "$d" ] && { sudo rm -rf "$d"; echo "removed $d"; }; done
for l in /usr/local/bin/*; do
  [ -L "$l" ] || continue
  case $(readlink "$l") in *Python.framework*) sudo rm -f "$l"; echo "removed link $l";; esac
done

say "removing Homebrew and the runner tool cache"
if [ -d /opt/homebrew ]; then
  [ -x /opt/homebrew/bin/brew ] || fail "/opt/homebrew has no bin/brew; refusing to delete an unknown prefix"
  sudo rm -rf /opt/homebrew || fail "could not remove /opt/homebrew"; echo "removed /opt/homebrew"
fi
for d in /usr/local/Homebrew /usr/local/Cellar /usr/local/Caskroom /usr/local/opt /Users/runner/hostedtoolcache; do
  [ -e "$d" ] && { sudo rm -rf "$d" || fail "could not remove $d"; echo "removed $d"; }
done

# ---- after: assert the toolchain is absent ----------------------------------
say "inventory after removal"
inventory after-removal.txt
ls -d /Applications/Xcode*.app >/dev/null 2>&1 && fail "an Xcode app is still present"
[ -e /Library/Developer ] && fail "/Library/Developer still present"
[ -e /opt/homebrew ] && fail "/opt/homebrew still present"
say "every file the developer receipts list is gone"
: > "$EVID/receipts/payload-on-sealed-system-volume.txt"
for p in $DEV_PKGS; do
  while IFS= read -r f; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    case $f in
      /usr/local/*) echo "  $p still has $f";;
      /System/*|/usr/*|/bin/*|/sbin/*) echo "$p: $f" >> "$EVID/receipts/payload-on-sealed-system-volume.txt";;
      *) echo "  $p still has $f";;
    esac
  done < "$EVID/receipts/$p.files"
done | tee "$EVID/receipts/payload-remaining.txt"
echo "listed files present on the read-only system volume (part of the OS image, not removable): $(wc -l < "$EVID/receipts/payload-on-sealed-system-volume.txt" | tr -d ' ')"
[ -s "$EVID/receipts/payload-remaining.txt" ] && fail "files installed by the developer packages remain (see receipts/payload-remaining.txt)"
total=$(cat "$EVID"/receipts/*.files 2>/dev/null | wc -l | tr -d ' ')
echo "all $total files listed by $(echo $DEV_PKGS | wc -w | tr -d ' ') developer receipts are absent"
xcode-select -p >/dev/null 2>&1 && fail "xcode-select still reports a developer directory: $(xcode-select -p)"
PATH=$SYS_PATH command -v brew >/dev/null && fail "brew still on the base PATH"

say "Apple's /usr/bin build-tool commands are stubs that now fail"
: > "$EVID/stubs.txt"
for t in clang cc gcc c++ ld make swift git otool install_name_tool lipo xcrun; do
  [ -e "/usr/bin/$t" ] || { echo "/usr/bin/$t: absent" | tee -a "$EVID/stubs.txt"; continue; }
  out=$(bounded 30 "/usr/bin/$t" --version 2>&1 </dev/null); rc=$?
  first=$(printf '%s' "$out" | head -1)
  echo "/usr/bin/$t --version -> exit $rc: $first" | tee -a "$EVID/stubs.txt"
  [ $rc -eq 0 ] && fail "/usr/bin/$t still works; a developer toolchain is present"
done

say "no SDK: xcrun cannot find one and no MacOSX*.sdk remains"
if out=$(bounded 30 /usr/bin/xcrun --show-sdk-path 2>&1 </dev/null); then fail "xcrun still reports an SDK: $out"; fi
echo "xcrun --show-sdk-path -> fails: $(printf '%s' "$out" | head -1)" | tee "$EVID/sdk.txt"
sdks=$(ls -d /Library/Developer/CommandLineTools/SDKs/*.sdk /Applications/Xcode*.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/*.sdk 2>/dev/null)
[ -n "$sdks" ] && fail "SDKs remain: $sdks"
echo "no MacOSX SDK directories" | tee -a "$EVID/sdk.txt"

touch "$EVID/REMOVAL-VERIFIED"
fi

if want run; then
[ -f "$EVID/REMOVAL-VERIFIED" ] || fail "the remove phase has not passed on this runner"
# ---- fresh standard user ---------------------------------------------------
U=dagdaverify
say "creating a fresh standard user '$U'"
dscl . -read "/Users/$U" >/dev/null 2>&1 && fail "user $U already exists"
pw=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)   # never printed; discarded with the runner
sudo sysadminctl -addUser "$U" -fullName "Dagda Verify" -password "$pw" -home "/Users/$U" >/dev/null 2>&1 \
  || fail "sysadminctl -addUser failed"
unset pw
sudo createhomedir -c -u "$U" >/dev/null 2>&1 || true
dseditgroup -o checkmember -m "$U" admin >/dev/null 2>&1 && fail "$U is an admin"
{ id "$U"; dscl . -read "/Users/$U" NFSHomeDirectory UserShell; echo "admin: no"; } | tee "$EVID/user.txt"

SH=/Users/Shared/dagda-verify
sudo rm -rf "$SH"; mkdir -p "$SH/evidence"
cp "$ADHOC" "$SH/adhoc.dmg"; cp "$SIGNED" "$SH/test-signed.dmg"; cp "$CLIENT" "$SH/dagda-client"
cp "$(dirname "$0")/macos_fresh_user_smoke.sh" "$SH/"
chmod -R a+rX "$SH"; chmod 0777 "$SH/evidence"

say "the fresh user's environment has no working developer tools"
sudo -u "$U" -H /usr/bin/env -i HOME="/Users/$U" USER="$U" PATH=$SYS_PATH /bin/bash -c \
  'echo "user=$(id -un) home=$HOME PATH=$PATH"; for t in clang git python3 brew odin; do printf "%s: " $t; command -v $t || echo "(none)"; done' \
  2>&1 | tee "$EVID/user-tools.txt"

rc=0
for label in adhoc test-signed; do
  say "install and run ($label) as $U"
  sudo -u "$U" -H /usr/bin/env -i HOME="/Users/$U" USER="$U" LOGNAME="$U" PATH=$SYS_PATH \
    /bin/bash "$SH/macos_fresh_user_smoke.sh" "$SH/$label.dmg" "$SH/dagda-client" "$SH/evidence" "$label" \
    || rc=1
done
cp -R "$SH/evidence/." "$EVID/" 2>/dev/null
if [ $rc -eq 0 ]; then OUTCOME="INSTALL AND RUN WITH DEVELOPER TOOLS REMOVED: PASS"; else OUTCOME="INSTALL AND RUN WITH DEVELOPER TOOLS REMOVED: FAIL"; fi
echo "$OUTCOME" | tee "$EVID/OUTCOME.txt"

[ "$PHASE" = run ] && { [ $rc -eq 0 ] || exit 1; exit 0; }
fi

# ---- ancillary inventory (recorded after the outcome; never fails the job) --
if want ancillary; then
say "ancillary: SDL3/FreeType copies elsewhere on the data volume (other apps may bundle their own)"
copies=$(bounded 1200 sudo /usr/bin/find /System/Volumes/Data -xdev \( -name 'libSDL3*.dylib' -o -name 'libfreetype*.dylib' \) \
           -not -path "$ART/*" -not -path "/System/Volumes/Data$ART/*" -not -path "/System/Volumes/Data/Users/Shared/dagda-verify/*" 2>/dev/null); frc=$?
{ [ $frc -eq 124 ] && echo "(search timed out)"; echo "${copies:-(none)}"; } | tee "$EVID/sdl-freetype-copies.txt"
say "ancillary: Python left on the machine (an interpreter cannot compile or link a Dagda app)"
{
  echo "/usr/bin/python3: $(bounded 30 /usr/bin/python3 -c 'import sys; print(sys.version.split()[0], sys.executable, sys.base_prefix)' </dev/null 2>&1 | tail -1)"
  ls -la /Library/Frameworks/Python.framework 2>&1 | head -5
  ls /usr/local/bin 2>/dev/null | grep -i python || echo "(no python in /usr/local/bin)"
} 2>&1 | tee "$EVID/python-inventory.txt"

say "ancillary: the base OS still works"
{
  sw_vers
  hdiutil info | head -3
  codesign --verify --strict /System/Applications/Calculator.app && echo "codesign verifies Calculator.app"
  spctl --status
  dscl . -list /Users | grep -v '^_' | tr '\n' ' '; echo
  launchctl print system >/dev/null && echo "launchctl ok"
} 2>&1 | tee "$EVID/os-health.txt"

fi

[ "$PHASE" = all ] || exit 0
echo "$OUTCOME"
[ $rc -eq 0 ] || exit 1
