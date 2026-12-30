#!/bin/zsh
# Keep one local code-signing identity so rebuilds keep a stable code identity.
# Ad-hoc `codesign --sign -` pins everything to the binary cdhash, which changes every build.
set -euo pipefail

identity="OpenCodeBillingWidget Local Signing"
support="$HOME/Library/Application Support/OpenCodeBillingWidget"
kc="$support/signing.keychain-db"
passfile="$support/signing.keychain-pass"
mkdir -p "$support"

if [[ ! -f "$passfile" ]]; then
  openssl rand -hex 16 > "$passfile"
  chmod 600 "$passfile"
fi
pass="$(cat "$passfile")"

if [[ ! -f "$kc" ]]; then
  security create-keychain -p "$pass" "$kc"
fi
security unlock-keychain -p "$pass" "$kc"
security set-keychain-settings -lut 21600 "$kc"

if ! security find-identity -p codesigning "$kc" | grep -Fq "$identity"; then
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  cat > "$tmp/cert.conf" <<EOF
[ req ]
distinguished_name = req_distinguished_name
x509_extensions = v3_req
prompt = no
[ req_distinguished_name ]
CN = $identity
[ v3_req ]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
  openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
    -keyout "$tmp/key.pem" -out "$tmp/cert.pem" -config "$tmp/cert.conf"
  if ! openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
      -out "$tmp/cert.p12" -passout pass:ocbw 2>/dev/null; then
    openssl pkcs12 -export -legacy -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
      -out "$tmp/cert.p12" -passout pass:ocbw
  fi
  security import "$tmp/cert.p12" -k "$kc" -P ocbw -T /usr/bin/codesign -T /usr/bin/security
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$pass" "$kc" >/dev/null
fi

# codesign looks up identities on the user search list. Keep the list intact
# (zsh does not word-split $existing, so handle entries as an array).
existing=("${(@f)$(security list-keychains -d user | sed -e 's/^ *"//' -e 's/ *"$//')}")
if (( ${existing[(Ie)$kc]} == 0 )); then
  security list-keychains -d user -s "$kc" "${existing[@]}"
fi

echo "$identity"
