#!/usr/bin/env bash
# Create a throwaway, self-signed code signing identity for CI on macOS.
#
#   tests/packaging/macos_test_identity.sh <work-dir>
#
# This exercises dagda-package's identity-signing path (codesign with a
# named identity from a named keychain, hardened runtime, signed .dmg)
# without any publisher credential. The certificate is self-signed, is
# labelled as a test identity, expires in two days, lives in a temporary
# keychain with a random password that is never printed or saved, and is
# trusted by nothing: Gatekeeper rejects what it signs, exactly as it
# rejects ad hoc signatures. A real release uses a Developer ID
# Application certificate held by the publisher (docs/packaging.md).
#
# Writes <work-dir>/test-signing.pem (public certificate only) and, when
# GITHUB_ENV is set, exports DAGDA_MACOS_SIGN_IDENTITY (the certificate's
# SHA-1 fingerprint) and DAGDA_MACOS_KEYCHAIN for later steps.
set -euo pipefail
work=$(mkdir -p "$1" && cd "$1" && pwd)
keychain="$work/dagda-test-signing.keychain-db"
openssl=/usr/bin/openssl   # the system LibreSSL writes PKCS#12 that `security` imports

pw=$("$openssl" rand -hex 24)
private=$(mktemp -d "${TMPDIR:-/tmp}/dagda-test-id.XXXXXX")
trap 'rm -rf -- "$private"' EXIT

cat > "$private/req.cnf" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = Dagda CI test signing - not a publisher identity
O = Dagda CI (untrusted test certificate)
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
"$openssl" req -x509 -newkey rsa:2048 -nodes -days 2 -config "$private/req.cnf" \
  -keyout "$private/key.pem" -out "$work/test-signing.pem" 2>/dev/null
"$openssl" pkcs12 -export -inkey "$private/key.pem" -in "$work/test-signing.pem" \
  -out "$private/id.p12" -passout "pass:$pw" -name "Dagda CI test signing"

security create-keychain -p "$pw" "$keychain"
security set-keychain-settings -lut 7200 "$keychain"
security unlock-keychain -p "$pw" "$keychain"
security import "$private/id.p12" -k "$keychain" -P "$pw" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$pw" "$keychain" >/dev/null
# Put the keychain on the search list so codesign can find the identity.
existing=$(security list-keychains -d user | tr -d '"' | xargs)
# shellcheck disable=SC2086
security list-keychains -d user -s "$keychain" $existing

fingerprint=$("$openssl" x509 -in "$work/test-signing.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')
echo "test identity: $fingerprint (self-signed, untrusted, expires in 2 days)"
security find-identity -p codesigning "$keychain" || true
if [ -n "${GITHUB_ENV:-}" ]; then
  echo "DAGDA_MACOS_SIGN_IDENTITY=$fingerprint" >> "$GITHUB_ENV"
  echo "DAGDA_MACOS_KEYCHAIN=$keychain" >> "$GITHUB_ENV"
fi
