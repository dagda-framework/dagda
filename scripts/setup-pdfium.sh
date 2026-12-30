#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    platform_key="linux-amd64"
    expected_lib="lib/libpdfium.so"
    ;;
  Darwin-arm64)
    platform_key="macos-arm64"
    expected_lib="lib/libpdfium.dylib"
    ;;
  *)
    echo "The current PDFium pin supports Linux x86_64 and macOS ARM64 only." >&2
    exit 1
    ;;
esac

for dependency in python3 curl tar; do
  command -v "$dependency" >/dev/null || { echo "Missing dependency: $dependency" >&2; exit 1; }
done

pin=()
while IFS= read -r line; do
  pin+=("$line")
done < <(PLATFORM_KEY="$platform_key" python3 - <<'PY'
import json, os
data = json.load(open('dagda-pdf.lock'))
p = data['platforms'][os.environ['PLATFORM_KEY']]
print(p['version'])
print(p['url'])
print(p['sha256'])
PY
)

destination="$PWD/.tools/pdfium-${pin[0]}"
if [[ -f "$destination/$expected_lib" && -f "$destination/include/fpdfview.h" ]]; then
  echo "PDFium ${pin[0]} already installed at $destination"
  exit 0
fi

mkdir -p .tools
stage=$(mktemp -d "$PWD/.tools/pdfium-install.XXXXXX")
trap 'rm -rf "$stage"' EXIT

archive="$stage/pdfium.tgz"
if [[ $# -eq 1 ]]; then
  cp -- "$1" "$archive"
elif [[ $# -eq 0 ]]; then
  curl --fail --location --retry 2 --connect-timeout 15 "${pin[1]}" --output "$archive"
else
  echo 'Usage: bash scripts/setup-pdfium.sh [existing-release-archive]' >&2
  exit 1
fi

ARCHIVE_PATH="$archive" EXPECTED_SHA="${pin[2]}" python3 - <<'PY' || {
import hashlib, os, sys
actual = hashlib.sha256(open(os.environ['ARCHIVE_PATH'], 'rb').read()).hexdigest()
if actual != os.environ['EXPECTED_SHA'].lower():
    print('PDFium release checksum mismatch; nothing installed.', file=sys.stderr)
    sys.exit(1)
PY
  exit 1
}

mkdir "$stage/unpacked"
tar -xzf "$archive" -C "$stage/unpacked"

if [[ ! -f "$stage/unpacked/$expected_lib" || ! -f "$stage/unpacked/include/fpdfview.h" ]]; then
  echo "Verified archive is missing $expected_lib or include/fpdfview.h; nothing installed." >&2
  exit 1
fi

rm -rf "$destination"
mv -- "$stage/unpacked" "$destination"
echo "Installed PDFium ${pin[0]} at $destination"
