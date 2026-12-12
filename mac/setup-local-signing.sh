#!/bin/zsh
# Create a per-user signing identity for local builds, or reuse the existing one.
set -euo pipefail
cd "$(dirname "$0")"
umask 077
KC="$HOME/Library/Keychains/login.keychain-db"
PIN=signing/identity.sha1
NAME="TabDisplay Dev"

if [[ -e "$PIN" || -e signing/dev.keychain-db ]]; then
    echo "Local signing is already configured. Keeping the existing identity."
    exit 0
fi
mkdir -p signing
identities=$(security find-identity -p codesigning "$KC")
hash=$(awk -F'"' -v name="$NAME" '$2 == name {print $1}' <<< "$identities" | awk '{print $2}')
if [[ -z "$hash" ]]; then
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    cat > "$tmp/cert.cnf" <<EOF
[req]
prompt = no
distinguished_name = subject
x509_extensions = signing
[subject]
CN = $NAME
[signing]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
    # Use the macOS OpenSSL implementation for Keychain-compatible PKCS#12.
    /usr/bin/openssl req -new -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 \
        -config "$tmp/cert.cnf" -keyout "$tmp/key.pem" -out "$tmp/cert.pem"
    password=$(/usr/bin/openssl rand -hex 32)
    /usr/bin/openssl pkcs12 -export -name "$NAME" -inkey "$tmp/key.pem" \
        -in "$tmp/cert.pem" -out "$tmp/signing.p12" -passout stdin <<< "$password"
    # Non-exportable private key. Only codesign is preauthorized to use it.
    security import "$tmp/signing.p12" -k "$KC" -f pkcs12 -x -T /usr/bin/codesign -P "$password"
    hash=$(/usr/bin/openssl x509 -in "$tmp/cert.pem" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d :)
fi
if [[ ! "$hash" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    echo "Could not identify a unique $NAME certificate in the login keychain." >&2
    exit 1
fi
echo "$hash" > "$PIN"
echo "Configured $NAME for local builds ($hash)."
