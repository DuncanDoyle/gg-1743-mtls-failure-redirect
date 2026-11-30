#!/bin/sh
# Generates the server cert, a trusted client cert and a "rogue" client cert signed by an untrusted CA.
set -e

cd "$(dirname "$0")/.."
mkdir -p certs
cd certs

# Self-signed CA: <name> <CN>
create_ca() {
  openssl req -x509 -newkey rsa:2048 -nodes -days 365 -keyout "$1.key" -out "$1.crt" -subj "/O=gg-1743/CN=$2" 2>/dev/null
}

# Leaf cert signed by a CA: <name> <CN> <ca-name> <extensions>
create_cert() {
  openssl req -newkey rsa:2048 -nodes -keyout "$1.key" -out "$1.csr" -subj "/O=gg-1743/CN=$2" 2>/dev/null
  printf '%s\n' "$4" > "$1.ext"
  openssl x509 -req -in "$1.csr" -CA "$3.crt" -CAkey "$3.key" -CAcreateserial -days 365 -out "$1.crt" -extfile "$1.ext" 2>/dev/null
  rm -f "$1.csr" "$1.ext"
}

printf "\nGenerate CAs ...\n"
create_ca ca "Mutual Trust CA"            # Trusted by the Gateway.
create_ca rogue-ca "Totally Legit CA"     # NOT trusted by the Gateway.

printf "\nGenerate server and client certificates ...\n"
create_cert server api.example.com ca "subjectAltName=DNS:api.example.com,DNS:strict.example.com
extendedKeyUsage=serverAuth"
create_cert client "valid-client" ca "extendedKeyUsage=clientAuth"
create_cert rogue-client "rogue-client" rogue-ca "extendedKeyUsage=clientAuth"

# Expired cert from the trusted CA. Browsers only offer certs from the CAs the server asks for,
# so this (not the rogue cert) is the realistic "invalid certificate" case for a browser. Needs OpenSSL >= 3.4.
openssl req -newkey rsa:2048 -nodes -keyout expired-client.key -out expired-client.csr -subj "/O=gg-1743/CN=expired-client" 2>/dev/null
printf 'extendedKeyUsage=clientAuth\n' > expired-client.ext
openssl x509 -req -in expired-client.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out expired-client.crt -extfile expired-client.ext \
  -not_before 20240101000000Z -not_after 20250101000000Z 2>/dev/null \
  || printf "WARNING: no expired-client cert (this openssl lacks -not_before/-not_after)\n"
rm -f expired-client.csr expired-client.ext

# PKCS#12 bundle (password: "password") to import the valid client cert into a browser.
openssl pkcs12 -export -legacy -in client.crt -inkey client.key -out client.p12 -passout pass:password 2>/dev/null \
  || openssl pkcs12 -export -in client.crt -inkey client.key -out client.p12 -passout pass:password

ls -1 "$PWD"
