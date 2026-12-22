#!/bin/bash
set -euo pipefail

# One-time USER-APPROVED helper to create a persistent local self-signed code-signing
# certificate in your login Keychain so macOS TCC permissions survive local rebuilds.
#
# DO NOT invoke automatically from build scripts or CI. Run interactively once yourself.
# After signing, verify Screen Recording / Input Monitoring / Mic survive a 1-line edit
# rebuild on macOS 27.2.1 (some modern macOS builds tighten non-Apple-root checks on SCK;
# if so, fall back to a free Xcode Personal Team cert or paid Developer ID Application).

CERT_NAME="${1:-Rot Local Dev}"
DAYS=3650

# Not -v: this certificate is deliberately untrusted, and -v lists only trusted ones.
if security find-identity -p codesigning | grep -Fq "\"$CERT_NAME\""; then
    echo "Identity '$CERT_NAME' already exists in your Keychain."
    echo "Export it before building:"
    echo "  export ROT_SIGNING_IDENTITY=\"$CERT_NAME\""
    exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/openssl.cnf" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = req_distinguished_name
x509_extensions    = v3_code_sign
prompt             = no

[ req_distinguished_name ]
CN = $CERT_NAME

[ v3_code_sign ]
basicConstraints = critical, CA:FALSE
keyUsage         = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

echo "Generating RSA-2048 code-signing certificate '$CERT_NAME' ($DAYS days)..."
# The system OpenSSL writes a P12 that macOS can import. Newer Homebrew versions do not by default.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$TMP_DIR/dev.key" \
    -out "$TMP_DIR/dev.crt" \
    -days "$DAYS" \
    -config "$TMP_DIR/openssl.cnf"

# Protects the P12 only for the moment between export and import. Never shown or kept.
P12_PASS="$(/usr/bin/openssl rand -hex 24)"
export P12_PASS

/usr/bin/openssl pkcs12 -export \
    -inkey "$TMP_DIR/dev.key" \
    -in "$TMP_DIR/dev.crt" \
    -out "$TMP_DIR/dev.p12" \
    -name "$CERT_NAME" \
    -passout env:P12_PASS

security import "$TMP_DIR/dev.p12" \
    -k "$HOME/Library/Keychains/login.keychain-db" \
    -P "$P12_PASS" \
    -T /usr/bin/codesign

# The certificate is NOT marked as trusted. macOS remembers permissions by matching the same certificate,
# which needs no trust, and a trusted root would let anything signed with this key pass as trusted.

echo
echo "Done! Verify with:"
echo "  security find-identity -p codesigning"
echo "Then build Rot with:"
echo "  ROT_SIGNING_IDENTITY=\"$CERT_NAME\" ./Scripts/build-app.sh debug"
