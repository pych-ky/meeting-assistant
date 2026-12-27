#!/bin/sh
# Create the named signing identity in the login keychain unless it already exists.
set -eu
name=$1
# A certificate can't sign without its key, so look for the pair.
if security find-identity -p codesigning | grep -qF "\"$name\""; then exit; fi
umask 077
work=$(mktemp -d "${TMPDIR:-/tmp}/meeting-signing.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
cat > "$work/request.cnf" <<CONFIG
[req]
distinguished_name = name
x509_extensions = usage
prompt = no
[name]
CN = $name
[usage]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CONFIG
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$work/request.cnf" \
    -keyout "$work/key.pem" -out "$work/certificate.pem" 2>/dev/null
keychain=$(security login-keychain | sed 's/^ *"//; s/"$//')
# Only codesign may use the key, and it cannot be exported again.
security import "$work/key.pem" -k "$keychain" -t priv -x -T /usr/bin/codesign >/dev/null
security import "$work/certificate.pem" -k "$keychain" >/dev/null
echo "署名用の証明書「${name}」をキーチェーンに作りました。"
