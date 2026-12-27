#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
compiler="$root/.tools/odin-dev-2026-12a/odin"
if [[ ! -x "$compiler" ]]; then
  echo 'Pinned Odin is missing. Run: bash scripts/setup-odin.sh' >&2
  exit 1
fi
if [[ ${1:-} == check ]]; then
  # Type checks do not link, so they need no imgdec library (cross-target checks cannot have one).
  set -- "$@" -define:DAGDA_CHECK_ONLY=true
elif [[ -f "$root/dagda/sdlhost/imgdec/build_unix.sh" ]]; then
  bash "$root/dagda/sdlhost/imgdec/build_unix.sh"
fi
exec "$compiler" "$@"
