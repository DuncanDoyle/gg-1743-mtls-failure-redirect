#!/bin/bash
# Checks options E (api.example.com) and A/B (strict.example.com).
# Overrides: GW_IP (adds --resolve), HTTPS_PORT (E), STRICT_PORT (A/B), HTTP_PORT (diary/portal),
# DIARY_URL (must match the value used by install/setup.sh), OPENSSL (resumption checks need OpenSSL, not LibreSSL).

cd "$(dirname "$0")"

HTTPS_PORT="${HTTPS_PORT:-443}"
STRICT_PORT="${STRICT_PORT:-9443}"
HTTP_PORT="${HTTP_PORT:-80}"
API_URL="https://api.example.com:${HTTPS_PORT}/get"
STRICT_URL="https://strict.example.com:${STRICT_PORT}"
if [ "$HTTP_PORT" = "80" ]; then
  DIARY_URL="${DIARY_URL:-http://diary.example.com}"
  PORTAL_ORIGIN="http://portal.example.com"
else
  DIARY_URL="${DIARY_URL:-http://diary.example.com:${HTTP_PORT}}"
  PORTAL_ORIGIN="http://portal.example.com:${HTTP_PORT}"
fi
OPENSSL="${OPENSSL:-openssl}"

RESOLVE=()
if [ -n "$GW_IP" ]; then
  RESOLVE=(--resolve "api.example.com:${HTTPS_PORT}:${GW_IP}" --resolve "strict.example.com:${STRICT_PORT}:${GW_IP}"
           --resolve "diary.example.com:${HTTP_PORT}:${GW_IP}" --resolve "portal.example.com:${HTTP_PORT}:${GW_IP}")
fi

VALID=(--cert certs/client.crt --key certs/client.key)
ROGUE=(--cert certs/rogue-client.crt --key certs/rogue-client.key)
EXPIRED=(--cert certs/expired-client.crt --key certs/expired-client.key)
FAILED=0
LOCATION=""

pass() { printf "PASS  %-34s %s\n" "$1" "$2"; }
fail() { printf "FAIL  %-34s %s\n" "$1" "$2"; FAILED=1; }

# check <name> <expected status> <expected Location, or ""> -- <curl args...>
# Status 000 means the TLS handshake was rejected.
check() {
  local name="$1" want_code="$2" want_location="$3"
  shift 4
  local out code
  out=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' "${RESOLVE[@]}" --cacert certs/ca.crt "$@")
  code="${out%% *}"
  LOCATION="${out#* }"
  if [ "$code" = "$want_code" ] && [ "$LOCATION" = "$want_location" ]; then
    pass "$name" "expected $want_code $want_location, got $code $LOCATION"
  else
    fail "$name" "expected $want_code $want_location, got $code $LOCATION"
  fi
}

# resumed_pair <host> <port> <s_client args...>: two requests with the valid cert, the second one resuming the session.
resumed_pair() {
  local host=$1 port=$2 session
  shift 2
  session=$(mktemp)
  one() {
    printf 'GET /get HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n' "$host" \
      | "$OPENSSL" s_client -connect "${GW_IP:-$host}:${port}" -servername "$host" \
          -CAfile certs/ca.crt -cert certs/client.crt -key certs/client.key -ign_eof "$@" 2>/dev/null \
      | grep -a -o -E '^(New|Reused),|HTTP/1.1 [0-9]{3}|reason=[a-z-]+' | tr '\n' ' '
  }
  printf '%s| %s' "$(one "$@" -sess_out "$session")" "$(one "$@" -sess_in "$session")"
  rm -f "$session"
}

has_openssl() { ! "$OPENSSL" version | grep -q LibreSSL; }

echo "== Option E: api.example.com (AllowInsecureFallback + RBAC on peer_certificate_valid)"
check "E1. valid client cert" 200 "" -- "${VALID[@]}" "$API_URL"
check "E2. no client cert" 302 "${DIARY_URL}/?reason=no-cert" -- "$API_URL"
REDIRECT="$LOCATION"
check "E3. rogue client cert" 302 "${DIARY_URL}/?reason=invalid-cert" -- "${ROGUE[@]}" "$API_URL"
check "E3b. expired client cert" 302 "${DIARY_URL}/?reason=invalid-cert" -- "${EXPIRED[@]}" "$API_URL"

# Follow the redirect from E2: the diary must load without a client cert, or the redirect would loop.
if [ -n "$REDIRECT" ] && [ "$(curl -s -o /dev/null -w '%{http_code}' "${RESOLVE[@]}" "$REDIRECT")" = "200" ] \
    && curl -s "${RESOLVE[@]}" "$REDIRECT" | grep -q "Dear diary"; then
  pass "E4. diary page" "served at $REDIRECT"
else
  fail "E4. diary page" "not served at ${REDIRECT:-<no redirect>}"
fi

# Known limitation of E: Envoy doesn't re-validate the client cert on a resumed TLS session, so a valid
# client gets redirected. Needs session resumption disabled, which kgateway doesn't expose. Informational.
if has_openssl; then
  for mode in "-tls1_3" "-tls1_2" "-tls1_2 -no_ticket"; do
    printf "INFO  %-34s %s\n" "E5. resumed, valid cert ${mode}" "$(resumed_pair api.example.com "$HTTPS_PORT" $mode)"
  done
else
  printf "SKIP  %-34s needs OpenSSL, not LibreSSL (e.g. OPENSSL=/opt/homebrew/bin/openssl)\n" "E5. session resumption"
fi

echo
echo "== Option A: strict.example.com (optional client cert, strictly validated; RBAC on connection.mtls)"
check "A1. valid client cert" 200 "" -- "${VALID[@]}" "$STRICT_URL/get"
check "A2. no client cert" 302 "${DIARY_URL}/?reason=no-cert&option=a" -- "$STRICT_URL/get"
# rejected <name> <cert> <key>: the gateway must reject the cert with a TLS alert (not just any connection error).
rejected() {
  local name=$1 crt=$2 key=$3 out
  [ -f "$crt" ] && [ -f "$key" ] || { fail "$name" "missing fixture $crt"; return; }
  out=$(curl -sv -o /dev/null "${RESOLVE[@]}" --cacert certs/ca.crt --cert "$crt" --key "$key" "$STRICT_URL/get" 2>&1)
  if grep -qi 'alert' <<< "$out"; then
    pass "$name" "TLS alert: $(grep -io 'alert [a-z ]*' <<< "$out" | head -1)"
  else
    fail "$name" "no TLS alert: $(grep -i -m1 -E 'HTTP/|error' <<< "$out")"
  fi
}
rejected "A3. rogue client cert (rejected)" certs/rogue-client.crt certs/rogue-client.key
rejected "A3b. expired client cert (rejected)" certs/expired-client.crt certs/expired-client.key

# Resumption must keep working on A: a resumed session with a valid cert still gets a 200.
if has_openssl; then
  for mode in "-tls1_3" "-tls1_2" "-tls1_2 -no_ticket"; do
    result=$(resumed_pair strict.example.com "$STRICT_PORT" $mode)
    if [[ "$result" == "New, HTTP/1.1 200 | Reused, HTTP/1.1 200 " ]]; then
      pass "A4. resumed, valid cert ${mode}" "$result"
    else
      fail "A4. resumed, valid cert ${mode}" "$result"
    fi
  done
else
  printf "SKIP  %-34s needs OpenSSL, not LibreSSL (e.g. OPENSSL=/opt/homebrew/bin/openssl)\n" "A4. session resumption"
fi

echo
echo "== Option B: portal.example.com probes strict.example.com/mtls-check (credentialed CORS)"
if curl -s "${RESOLVE[@]}" "http://portal.example.com:${HTTP_PORT}/" | grep -q "mtls-check"; then
  pass "B1. portal page" "served at http://portal.example.com:${HTTP_PORT}/"
else
  fail "B1. portal page" "not served at http://portal.example.com:${HTTP_PORT}/"
fi
headers=$(curl -s -o /dev/null -D - "${RESOLVE[@]}" --cacert certs/ca.crt "${VALID[@]}" -H "Origin: ${PORTAL_ORIGIN}" "$STRICT_URL/mtls-check" | tr -d '\r')
if grep -q '^HTTP/[0-9.]* 204' <<< "$headers" && grep -qi "^access-control-allow-origin: ${PORTAL_ORIGIN}$" <<< "$headers" \
    && grep -qi '^access-control-allow-credentials: true' <<< "$headers"; then
  pass "B2. probe, valid cert" "204 with credentialed CORS for ${PORTAL_ORIGIN}"
else
  fail "B2. probe, valid cert" "$(head -1 <<< "$headers"), CORS headers: $(grep -i '^access-control' <<< "$headers" | tr '\n' ' ')"
fi
echo "      (the browser flow, including the no-cert and rejected-cert cases, is in browser-test.sh)"

exit $FAILED
