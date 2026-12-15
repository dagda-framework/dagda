#!/usr/bin/env bash
set -euo pipefail

# Build the vendored C image-decoder static library (#344) into .tools/imgdec/.
# Idempotent: skips compilation when the archive is already newer than its sources.

root=$(cd "$(dirname "$0")/../../.." && pwd)
src_dir="$root/dagda/sdlhost/imgdec"

case "$(uname -s)" in
  Darwin)
    out_dir="$root/.tools/imgdec/darwin"
    extra_flags=(-mmacosx-version-min=13.0)
    ;;
  Linux)
    out_dir="$root/.tools/imgdec/linux"
    extra_flags=()
    ;;
  *)
    echo "dagda_imgdec: unsupported Unix host $(uname -s)" >&2
    exit 1
    ;;
esac

out_lib="$out_dir/libdagda_imgdec.a"
sources=(
  "$src_dir/dagda_imgdec.c"
  "$src_dir/simplewebp.h"
  "$src_dir/stb_image.h"
  "$src_dir/nanosvg.h"
  "$src_dir/nanosvgrast.h"
)

needs_build=0
if [[ ! -f "$out_lib" ]]; then
  needs_build=1
else
  for f in "${sources[@]}"; do
    if [[ "$f" -nt "$out_lib" ]]; then
      needs_build=1
      break
    fi
  done
fi

if [[ "$needs_build" -eq 0 ]]; then
  exit 0
fi

cc=${CC:-cc}
ar=${AR:-ar}
mkdir -p "$out_dir"
tmp_obj="$out_dir/dagda_imgdec.$$.o"
tmp_lib="$out_dir/libdagda_imgdec.$$.a"
trap 'rm -f "$tmp_obj" "$tmp_lib"' EXIT

"$cc" -O2 -fPIC "${extra_flags[@]}" -c "$src_dir/dagda_imgdec.c" -o "$tmp_obj"
"$ar" rcs "$tmp_lib" "$tmp_obj"
mv -f "$tmp_lib" "$out_lib"
echo "Built $out_lib"
