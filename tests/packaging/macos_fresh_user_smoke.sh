#!/bin/bash
# Install the counter from a .dmg into this user's ~/Applications and drive
# it: a separate dagda-client inspects and invokes, SDL input clicks, the
# app screenshots itself, and lsof shows where its libraries came from.
# Uses only base-OS programs (bash 3.2, hdiutil, ditto, plutil, sips, lsof,
# codesign, spctl), so it runs where no developer tools are installed.
#
#   macos_fresh_user_smoke.sh <dmg> <dagda-client> <evidence-dir> <label>
set -u
DMG=$1 CLIENT=$2 EVID=$3 LABEL=$4
LOG="$EVID/$LABEL-smoke.txt"
exec > >(tee "$LOG") 2>&1
fail() { echo "FAIL [$LABEL]: $*"; exit 1; }

W=$(mktemp -d /tmp/dagda-verify.XXXXXX)
MNT="$W/mnt"; mkdir "$MNT"
cleanup() {
  [ -n "${APP_PID:-}" ] && kill -9 "$APP_PID" 2>/dev/null
  exec 3>&- 2>/dev/null
  hdiutil detach -quiet "$MNT" 2>/dev/null
  rm -rf "$W"
}
trap cleanup EXIT

echo "user $(id -un), uid $(id -u), home $HOME"
hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$MNT" "$DMG" >/dev/null || fail "hdiutil attach"
SRC=$(ls -d "$MNT"/*.app | head -1); [ -d "$SRC" ] || fail "no .app in the dmg"
# Use HOME's physical path: lsof reports /private/tmp/... for a HOME under /tmp.
HOME=$(cd "$HOME" && pwd -P); export HOME
mkdir -p "$HOME/Applications"
APP="$HOME/Applications/$(basename "$SRC")"
[ -e "$APP" ] && rm -rf "$APP"
ditto "$SRC" "$APP" || fail "ditto"
hdiutil detach -quiet "$MNT"
echo "[0] installed $APP"
codesign --verify --deep --strict "$APP" || fail "codesign --verify"
codesign -dvv "$APP" 2>&1 | grep -E '^(Authority|Signature|TeamIdentifier|Runtime)' | sed 's/^/    /'
if spctl -a -t exec "$APP" 2>/dev/null; then echo "    Gatekeeper: accepted"; else echo "    Gatekeeper: rejected (expected: not notarized)"; fi

EXE="$APP/Contents/MacOS/$(plutil -extract CFBundleExecutable raw -o - "$APP/Contents/Info.plist")"
SOCK="$W/c.sock"; OUT="$W/out"; IN="$W/in"
mkfifo "$IN"; : > "$OUT"
SDL_VIDEODRIVER=dummy "$EXE" --socket "$SOCK" --control-stdin < "$IN" > "$OUT" 2>"$W/err" &
APP_PID=$!
exec 3>"$IN"

NLINE=0
LINE=
# Sets LINE to the app's next stdout line, waiting up to $2 seconds. Call it
# directly, never as $(next_line ...): a command substitution runs in a subshell,
# which would lose the NLINE update and reread the same line next time.
next_line() {
  local i=0 want=$((NLINE + 1)) l
  LINE=
  while [ $i -lt $(( $2 * 10 )) ]; do
    l=$(sed -n "${want}p" "$OUT")
    if [ -n "$l" ]; then NLINE=$want; LINE=$l; return 0; fi
    kill -0 "$APP_PID" 2>/dev/null || { echo "app exited: $(cat "$W/err")" >&2; return 1; }
    sleep 0.1; i=$((i + 1))
  done
  echo "timeout waiting for line $want ($1)" >&2; return 1
}
client() { "$CLIENT" "$SOCK" "$@" 2>&1 | tail -1 > "$W/j"; }
# plutil reads the client's JSON reply directly; a reply it cannot parse fails here.
jget() { plutil -extract "$1" raw -o - "$W/j" 2>/dev/null; }
jcheck() { plutil -lint -s "$W/j" >/dev/null 2>&1 || plutil -convert xml1 -o /dev/null "$W/j" || fail "client reply is not JSON plutil can read: $(cat "$W/j")"; }
control() {
  echo "$1" >&3
  next_line "$1" 15 || fail "no reply to $1"
  case $LINE in CONTROL_OK*) echo "    $1 -> $LINE";; *) fail "$1 -> $LINE";; esac
}
wait_value() {
  local i=0
  while [ $i -lt 100 ]; do client inspect counter.value; [ "$(jget elements.0.text)" = "$1" ] && return 0; sleep 0.05; i=$((i+1)); done
  fail "counter.value never became $1 ($(cat "$W/j"))"
}

next_line startup 30 || fail "no startup line"
[ "$LINE" = "Listening $SOCK" ] || fail "unexpected startup line: $LINE"
echo "[1] app started: $LINE (pid $APP_PID)"

client inspect counter.value
jcheck
cp "$W/j" "$EVID/$LABEL-inspect-value.json"
[ "$(jget ok)" = true ] && [ "$(jget elements.0.text)" = 0 ] || fail "inspect counter.value: $(cat "$W/j")"
client inspect counter.increment
jcheck
cp "$W/j" "$EVID/$LABEL-inspect-increment.json"
ID=$(jget elements.0.id); KIND=$(jget elements.0.kind)
X=$(jget elements.0.bounds.x); Y=$(jget elements.0.bounds.y); BW=$(jget elements.0.bounds.width); BH=$(jget elements.0.bounds.height)
[ "$KIND" = button ] || fail "counter.increment kind $KIND"
echo "[2] separate dagda-client read counter.value=0 and found counter.increment id=$ID bounds=$X,$Y ${BW}x$BH"

control "$(awk -v x="$X" -v y="$Y" -v w="$BW" -v h="$BH" 'BEGIN { printf "click %.1f %.1f", x + w / 2, y + h / 2 }')"
wait_value 1
echo "[3] SDL click on the discovered bounds -> 1"

client invoke "$ID" activate
[ "$(jget ok)" = true ] || fail "invoke: $(cat "$W/j")"
wait_value 2
echo "[4] dagda-client invoke activate -> 2"

PNG="$EVID/$LABEL.png"
control "screenshot $PNG"
i=0; while [ ! -s "$PNG" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done
[ -s "$PNG" ] || fail "screenshot not written"
sleep 0.3
dims=$(sips -g pixelWidth -g pixelHeight "$PNG" | awk '/pixel/ { printf "%s ", $2 }')
size=$(stat -f %z "$PNG")
[ "$size" -gt 1500 ] || fail "screenshot only $size bytes"
echo "[5] screenshot ${dims}pixels, $size bytes"

lsof -p "$APP_PID" -Fn 2>/dev/null | sed -n 's/^n//p' | grep -E '\.dylib$|/Frameworks/|\.framework/' | sort -u > "$EVID/$LABEL-loaded.txt"
FW="$APP/Contents/Frameworks/"
for lib in libSDL3 libfreetype; do
  hit=$(grep "/$lib" "$EVID/$LABEL-loaded.txt")
  [ -n "$hit" ] || fail "$lib not loaded"
  case $hit in "$FW"*) echo "[6] loaded $hit";; *) fail "$lib loaded from $hit, not $FW";; esac
done
bad=$(grep -E '^(/opt/homebrew|/usr/local|/Library/Developer|/Applications/Xcode)' "$EVID/$LABEL-loaded.txt")
[ -z "$bad" ] || fail "loaded from developer locations: $bad"
other=$(grep -v -E "^($FW|/System/|/usr/lib/)" "$EVID/$LABEL-loaded.txt" | grep -v "^$EXE\$")
[ -z "$other" ] || fail "loaded from outside the app and the OS: $other"
echo "[6] $(wc -l < "$EVID/$LABEL-loaded.txt" | tr -d ' ') mapped libraries/frameworks, each from the app's Frameworks, /System or /usr/lib"

control quit
i=0; while kill -0 "$APP_PID" 2>/dev/null && [ $i -lt 150 ]; do sleep 0.1; i=$((i+1)); done
if kill -0 "$APP_PID" 2>/dev/null; then
  # Never wait on a process that did not exit: kill it so wait returns.
  kill -9 "$APP_PID" 2>/dev/null; wait "$APP_PID" 2>/dev/null; APP_PID=
  fail "app still running 15 s after quit was acknowledged"
fi
wait "$APP_PID"; code=$?
APP_PID=
[ $code -eq 0 ] || fail "app exited $code after quit"
[ -e "$SOCK" ] && fail "socket left behind"
echo "[7] quit -> exit 0, socket removed"

rm -rf "$APP"; [ -e "$APP" ] && fail "could not remove $APP"
echo "[8] removed $APP"
echo "FRESH USER SMOKE ($LABEL): PASS"
