#!/bin/bash
# Runs options E, A and B in a real browser (Chromium in Docker), once per client identity: valid, none, rogue, expired.
# Same overrides as curl-request.sh: GW_IP, HTTPS_PORT, STRICT_PORT, HTTP_PORT. DOCKER_NETWORK picks the container network.

cd "$(dirname "$0")"

HTTPS_PORT="${HTTPS_PORT:-443}"
STRICT_PORT="${STRICT_PORT:-9443}"
HTTP_PORT="${HTTP_PORT:-80}"
PLAYWRIGHT_VERSION="1.49.1"

# The browser runs in a container, so a gateway on the host's loopback is reached via host.docker.internal.
GW_HOST="${GW_IP:-127.0.0.1}"
case "$GW_HOST" in
  127.*|localhost) GW_HOST="host.docker.internal" ;;
esac

API_ORIGIN="https://api.example.com"; [ "$HTTPS_PORT" != "443" ] && API_ORIGIN="${API_ORIGIN}:${HTTPS_PORT}"
STRICT_ORIGIN="https://strict.example.com"; [ "$STRICT_PORT" != "443" ] && STRICT_ORIGIN="${STRICT_ORIGIN}:${STRICT_PORT}"
PORTAL_ORIGIN="http://portal.example.com"; [ "$HTTP_PORT" != "80" ] && PORTAL_ORIGIN="${PORTAL_ORIGIN}:${HTTP_PORT}"

FAILED=0
for identity in valid none rogue expired; do
  docker run --rm --network "${DOCKER_NETWORK:-bridge}" --add-host host.docker.internal:host-gateway \
    -v "$PWD/browser-test:/test:ro" -v "$PWD/certs:/certs:ro" \
    -e IDENTITY="$identity" -e GW_HOST="$GW_HOST" \
    -e API_URL="${API_ORIGIN}/get" -e STRICT_URL="$STRICT_ORIGIN" -e PORTAL_URL="${PORTAL_ORIGIN}/" \
    -e API_ORIGIN="$API_ORIGIN" -e STRICT_ORIGIN="$STRICT_ORIGIN" \
    "mcr.microsoft.com/playwright:v${PLAYWRIGHT_VERSION}-noble" bash -c '
      set -e
      apt-get -qq update >/dev/null && apt-get -qq install -y libnss3-tools openssl >/dev/null 2>&1
      # Trust the CA and import this run'"'"'s client cert (if any) into the browser (NSS) cert store.
      DB=sql:$HOME/.pki/nssdb && mkdir -p $HOME/.pki/nssdb
      certutil -N --empty-password -d $DB
      certutil -A -n gg-1743-ca -t "C,," -i /certs/ca.crt -d $DB
      case "$IDENTITY" in
        valid) pk12util -i /certs/client.p12 -W password -d $DB >/dev/null ;;
        rogue|expired) openssl pkcs12 -export -in /certs/$IDENTITY-client.crt -inkey /certs/$IDENTITY-client.key -out /tmp/id.p12 -passout pass:password
               pk12util -i /tmp/id.p12 -W password -d $DB >/dev/null ;;
      esac
      # Chrome policy: send the client cert without a certificate picker.
      mkdir -p /etc/chromium/policies/managed
      node -e "const p = (o) => JSON.stringify({pattern: o, filter: {}});
        console.log(JSON.stringify({AutoSelectCertificateForUrls: [p(process.env.API_ORIGIN), p(process.env.STRICT_ORIGIN)]}))" \
        > /etc/chromium/policies/managed/client-cert.json
      cp /test/browser-test.mjs /tmp/ && cd /tmp && npm install --silent playwright@'"$PLAYWRIGHT_VERSION"' >/dev/null 2>&1
      # Chromium does not resolve host.docker.internal in its own resolver, so map to the IP.
      GW_ADDR=$(getent hosts "$GW_HOST" | awk "{print \$1; exit}"); GW_ADDR=${GW_ADDR:-$GW_HOST}
      export HOST_RULES="MAP api.example.com $GW_ADDR, MAP strict.example.com $GW_ADDR, MAP diary.example.com $GW_ADDR, MAP portal.example.com $GW_ADDR"
      node browser-test.mjs' || FAILED=1
done
exit $FAILED
