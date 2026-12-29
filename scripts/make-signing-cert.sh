#!/bin/zsh
# Creates a code signing certificate in the login keychain, for use on this Mac only.
# An app signed with the same certificate keeps Full Disk Access when it is rebuilt.
# To remove it: Keychain Access > login > delete the "DiskClean Local Signing" certificate and its private key
set -e
name="DiskClean Local Signing"
if security find-certificate -c "$name" >/dev/null 2>&1; then
  echo "Already there: $name"
  exit 0
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
umask 077
cat > "$work/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$work/cert.cnf" -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
password=$(/usr/bin/openssl rand -hex 16)
/usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -name "$name" -out "$work/id.p12" -passout "pass:$password"
# -x: the private key cannot be exported again. -T: only codesign may use it.
security import "$work/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$password" -x -T /usr/bin/codesign >/dev/null
echo "Created: $name"
