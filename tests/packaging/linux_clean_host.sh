#!/usr/bin/env bash
# Install the packaged counter into pristine containers and prove it runs.
#
#   tests/packaging/linux_clean_host.sh <dist-dir> <dagda-client> <image> [phase...]
#
# <dist-dir> holds dagda-package's Linux output: the AppImage and the
# prefix tarball. Phases default to "appimage prefix desktop"; name some
# to run only those (e.g. "prefix desktop" when built with --no-appimage).
#
# Every app phase starts from a stock distro image with no SDL3, no
# FreeType, no fonts and no compiler, and runs the app under SDL's dummy
# video driver. packaged_counter_smoke.py and dagda-client run on the
# host - a separate process talking over a bind-mounted socket - and read
# the app's /proc/<pid>/maps to prove SDL3 and FreeType were loaded from
# the package, not the system.
#
#   appimage  copy the single file to ~/Applications and run it. Containers
#             have no FUSE, so it runs with APPIMAGE_EXTRACT_AND_RUN=1, the
#             runtime's supported no-FUSE mode. (CI also runs it through
#             FUSE on the runner itself.)
#   prefix    unpack the tarball, install.sh into ~/.local, run the launcher.
#   desktop   a container of the same image with only the freedesktop tools
#             (shared-mime-info, desktop-file-utils, glib's gio) - still no
#             SDL3 or FreeType - installs system-wide, checks the desktop
#             entry and MIME type are registered, re-installs over itself
#             (upgrade path), uninstalls, and checks nothing is left.
#
# The only things this script deletes are its own mktemp directory and
# the containers it named.
set -euo pipefail

pkg_dir=$(readlink -f "$1")
client=$(readlink -f "$2")
image=$3
shift 3
phases=${*:-appimage prefix desktop}
here=$(cd "$(dirname "$0")" && pwd)

shopt -s nullglob
tars=("$pkg_dir"/*-linux-*.tar.gz)
appimages=("$pkg_dir"/*.AppImage)
shopt -u nullglob

xchg=$(mktemp -d "${TMPDIR:-/tmp}/dagda-clean.XXXXXX")
mkdir -p "$xchg/sock" "$xchg/capture"
name="dagda-clean-$$"
cleanup() {
  docker rm -f "$name" >/dev/null 2>&1 || true
  rm -rf -- "$xchg"
}
trap cleanup EXIT

# Shell run first in every app container (single-quoted: expands inside).
read -r -d '' CLEAN_CHECK <<'EOF' || true
echo "-- proving the image is clean"
if ldconfig -p | grep -E 'libSDL3|libfreetype'; then echo "image already has SDL3/FreeType"; exit 1; fi
# Distribution SDL3 builds may hard-link these; the package must carry them,
# so the baseline must not provide them.
if ldconfig -p | grep -E 'libasound\.so|libX11\.so|libwayland-client\.so|libpulse\.so|libxkbcommon\.so'; then
  echo "image already has audio/display client libraries"; exit 1
fi
for t in cc gcc clang odin; do
  if command -v "$t" >/dev/null 2>&1; then echo "image has a compiler: $t"; exit 1; fi
done
if [ -d /usr/share/fonts ] && find /usr/share/fonts -name '*.tt[fc]' | grep -q .; then echo "image has fonts"; exit 1; fi
echo "no SDL3, no FreeType, no ALSA/Pulse/X11/Wayland/xkbcommon, no fonts, no compiler"
EOF

# Print the memory maps of the counter process, wherever it is in the tree.
MAPS='for p in /proc/[0-9]*; do [ "$(cat "$p/comm" 2>/dev/null)" = counter ] && cat "$p/maps"; done; true'

# run_app <socket-name> <expected-lib-root> <container-script>
# The container script ends by exec'ing the app with "$@"; the smoke
# appends --socket and --control-stdin.
run_app() {
  local sock=$1 root=$2 script=$3
  python3 "$here/packaged_counter_smoke.py" \
    --client "$client" \
    --socket "$xchg/sock/$sock" --app-socket "/xchg/sock/$sock" \
    --capture-dir "$xchg/capture" --app-capture-dir /xchg/capture \
    --loaded-libs "docker exec $name sh -c '$MAPS'" \
    --expect-lib-root "$root" \
    -- docker run --rm -i --name "$name" --user "$(id -u):$(id -g)" \
       -e HOME=/tmp/home -e SDL_VIDEODRIVER=dummy -e SDL_AUDIODRIVER=dummy \
       -v "$pkg_dir:/pkg:ro" -v "$xchg:/xchg" "$image" sh -c "$script" sh
  docker rm -f "$name" >/dev/null 2>&1 || true
}

phase_appimage() {
  [ ${#appimages[@]} -eq 1 ] || { echo "expected one AppImage in $pkg_dir, found ${#appimages[@]}"; exit 1; }
  local file
  file=$(basename "${appimages[0]}")
  echo "== appimage: $file in a pristine $image"
  run_app appimage.sock /tmp/appimage_extracted_ "
set -eu
exec 3>&1 1>&2   # keep stdout clean for the app's Listening line
$CLEAN_CHECK
mkdir -p \"\$HOME/Applications\"
cp /pkg/$file \"\$HOME/Applications/\"
chmod +x \"\$HOME/Applications/$file\"
exec 1>&3 3>&-
APPIMAGE_EXTRACT_AND_RUN=1 exec \"\$HOME/Applications/$file\" \"\$@\""
}

phase_prefix() {
  [ ${#tars[@]} -eq 1 ] || { echo "expected one prefix tarball in $pkg_dir, found ${#tars[@]}"; exit 1; }
  local pkg top
  pkg=$(basename "${tars[0]}")
  top=${pkg%.tar.gz}
  echo "== prefix: $pkg with install.sh in a pristine $image"
  run_app prefix.sock /tmp/home/.local/lib/dev.dagda.Counter/ "
set -eu
exec 3>&1 1>&2   # keep stdout clean for the app's Listening line
$CLEAN_CHECK
mkdir -p \"\$HOME\" /tmp/unpack
tar -xzf /pkg/$pkg -C /tmp/unpack
sh /tmp/unpack/$top/install.sh
app=\"\$HOME/.local/lib/dev.dagda.Counter/counter\"
echo '-- ldd of the installed app'
ldd \"\$app\"
if ldd \"\$app\" | grep -q 'not found'; then echo 'unresolved libraries'; exit 1; fi
ldd \"\$app\" | grep -E 'libSDL3|libfreetype' | grep -q \"\$HOME/.local/lib/dev.dagda.Counter/\" \
  || { echo 'SDL3/FreeType do not resolve into the bundle'; exit 1; }
exec 1>&3 3>&-
exec \"\$HOME/.local/bin/counter\" \"\$@\""
}

phase_desktop() {
  [ ${#tars[@]} -eq 1 ] || { echo "expected one prefix tarball in $pkg_dir, found ${#tars[@]}"; exit 1; }
  local pkg top
  pkg=$(basename "${tars[0]}")
  top=${pkg%.tar.gz}
  echo "== desktop: entry, MIME type, upgrade and uninstall in $image"
  docker run --rm --name "$name" -v "$pkg_dir:/pkg:ro" "$image" sh -euc "
if command -v apt-get >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null
  apt-get install -y -qq --no-install-recommends shared-mime-info desktop-file-utils libglib2.0-bin >/dev/null
elif command -v pacman >/dev/null; then
  pacman -Sy --noconfirm --needed shared-mime-info desktop-file-utils glib2 >/dev/null
else
  echo 'unsupported image'; exit 1
fi
if ldconfig -p | grep -E 'libSDL3|libfreetype'; then echo 'desktop tools pulled in SDL3/FreeType'; exit 1; fi
mkdir -p /tmp/unpack
tar -xzf /pkg/$pkg -C /tmp/unpack
PREFIX=/usr/local sh /tmp/unpack/$top/install.sh
desktop=/usr/local/share/applications/dev.dagda.Counter.desktop
desktop-file-validate \"\$desktop\"
grep -qx 'Exec=/usr/local/bin/counter' \"\$desktop\" || { echo 'Exec not rewritten to the prefix'; cat \"\$desktop\"; exit 1; }
grep -qx 'MimeType=application/x-dagda-counter;application/x-dagda-shared;' \"\$desktop\"
test -x /usr/local/bin/counter
echo 7 > /tmp/sample.dcounter
type=\$(gio info -a standard::content-type /tmp/sample.dcounter | sed -n 's/.*standard::content-type: //p')
echo \"sample.dcounter content type: \$type\"
[ \"\$type\" = application/x-dagda-counter ]
gio mime application/x-dagda-counter | tee /tmp/handlers
grep -q dev.dagda.Counter.desktop /tmp/handlers
before=\$(wc -l < /usr/local/lib/dev.dagda.Counter/installed-files)
PREFIX=/usr/local sh /tmp/unpack/$top/install.sh
after=\$(wc -l < /usr/local/lib/dev.dagda.Counter/installed-files)
[ \"\$before\" = \"\$after\" ] || { echo \"reinstall changed the file list: \$before -> \$after\"; exit 1; }
echo \"upgrade in place: \$after files, unchanged\"
PREFIX=/usr/local sh /usr/local/lib/dev.dagda.Counter/uninstall.sh
test ! -e /usr/local/bin/counter
test ! -e \"\$desktop\"
test ! -d /usr/local/lib/dev.dagda.Counter
type=\$(gio info -a standard::content-type /tmp/sample.dcounter | sed -n 's/.*standard::content-type: //p')
[ \"\$type\" != application/x-dagda-counter ] || { echo 'MIME type still registered after uninstall'; exit 1; }
echo \"after uninstall: no files left, content type is \$type\""
}

for phase in $phases; do
  case "$phase" in
    appimage) phase_appimage ;;
    prefix) phase_prefix ;;
    desktop) phase_desktop ;;
    *) echo "unknown phase: $phase"; exit 2 ;;
  esac
done
echo "LINUX CLEAN HOST ($phases): PASS"
