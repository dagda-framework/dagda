#!/usr/bin/env bash
set -euo pipefail

# Build the vendored C image-decoder static library (#344) into .tools/imgdec/.
# Uses a SHA-256 content stamp over all C sources and this build script so
# checkouts or C edits never leave a stale archive behind.
# On macOS, builds a universal (arm64 + x86_64) static archive.

root=$(cd "$(dirname "$0")/../../.." && pwd)
src_dir="$root/dagda/sdlhost/imgdec"
host_os=$(uname -s)

case "$host_os" in
  Darwin)
    out_dir="$root/.tools/imgdec/darwin"
    ;;
  Linux)
    out_dir="$root/.tools/imgdec/linux"
    ;;
  *)
    echo "dagda_imgdec: unsupported Unix host $host_os" >&2
    exit 1
    ;;
esac

out_lib="$out_dir/libdagda_imgdec.a"
out_stamp="$out_dir/libdagda_imgdec.a.sha256"

sources=(
  "$src_dir/dagda_imgdec.c"
  "$src_dir/simplewebp.h"
  "$src_dir/stb_image.h"
  "$src_dir/nanosvg.h"
  "$src_dir/nanosvgrast.h"
  "$src_dir/build_unix.sh"
)

compute_stamp() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${sources[@]}" | shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${sources[@]}" | sha256sum | awk '{print $1}'
  else
    python3 - "${sources[@]}" <<'PY'
import hashlib, sys
h = hashlib.sha256()
for p in sys.argv[1:]:
    with open(p, "rb") as f:
        h.update(f.read())
    h.update(b"\0")
print(h.hexdigest())
PY
  fi
}

want_stamp="${host_os}:$(compute_stamp)"
if [[ -f "$out_lib" && -f "$out_stamp" ]]; then
  have_stamp=$(cat "$out_stamp" 2>/dev/null || true)
  if [[ "$have_stamp" == "$want_stamp" ]]; then
    exit 0
  fi
fi

cc=${CC:-cc}
ar=${AR:-ar}
mkdir -p "$out_dir"
tmp_dir=$(mktemp -d "$out_dir/.build.XXXXXX")
trap 'rm -rf "$tmp_dir"' EXIT

if [[ "$host_os" == "Darwin" ]]; then
  "$cc" -O2 -fPIC -mmacosx-version-min=13.0 -arch arm64  -c "$src_dir/dagda_imgdec.c" -o "$tmp_dir/dagda_imgdec-arm64.o"
  "$cc" -O2 -fPIC -mmacosx-version-min=13.0 -arch x86_64 -c "$src_dir/dagda_imgdec.c" -o "$tmp_dir/dagda_imgdec-x86_64.o"
  "$ar" rcs "$tmp_dir/lib-arm64.a"  "$tmp_dir/dagda_imgdec-arm64.o"
  "$ar" rcs "$tmp_dir/lib-x86_64.a" "$tmp_dir/dagda_imgdec-x86_64.o"
  lipo -create "$tmp_dir/lib-arm64.a" "$tmp_dir/lib-x86_64.a" -output "$tmp_dir/libdagda_imgdec.a"
else
  "$cc" -O2 -fPIC -c "$src_dir/dagda_imgdec.c" -o "$tmp_dir/dagda_imgdec.o"
  "$ar" rcs "$tmp_dir/libdagda_imgdec.a" "$tmp_dir/dagda_imgdec.o"
fi

mv -f "$tmp_dir/libdagda_imgdec.a" "$out_lib"
printf '%s\n' "$want_stamp" > "$tmp_dir/stamp"
mv -f "$tmp_dir/stamp" "$out_stamp"
echo "Built $out_lib"
