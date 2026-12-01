# Redirect to a custom page when mTLS fails (gloo-gateway#1743)

Solo Enterprise for kgateway can send browsers without a usable client certificate to a custom page, similar to nginx's `error_page 495 496`. This reproducer compares the ways to build that with existing APIs, and shows the trade-off that drives the choice: **TLS session resumption**.

Issue: https://github.com/solo-io/gloo-gateway/issues/1743

## The options

If Envoy rejects a client certificate during the TLS handshake, there is no HTTP connection to send a page on. So either the handshake must succeed for bad certs (and the check moves to HTTP), or something outside the handshake has to notice the failure.

Envoy doesn't re-validate a client certificate when a TLS session is resumed ([envoy#21235](https://github.com/envoyproxy/envoy/issues/21235)). Any design that accepts untrusted certs at the handshake and checks validity at the HTTP layer then sees a resumed session with a **valid** cert as "not validated".

| Option | How | Session resumption | Custom page for | Effort | Implemented here |
|---|---|---|---|---|---|
| **A** | Client cert optional but strictly validated; RBAC on "cert presented" | ✅ kept | missing cert (invalid cert: TLS error) | config only | ✅ `strict.example.com` |
| **B** | A + a portal page that probes the mTLS host before sending users there | ✅ kept | missing cert, and rejected cert when entering via the portal | config + a static page | ✅ `portal.example.com` |
| **C** | E's fallback mode + an ext-auth service that re-validates the cert chain (XFCC) per request | ✅ kept | missing and invalid cert | a verifier service | ❌ |
| **D** | Patch Envoy to re-validate the cert on resumed sessions (revives [envoy#28758](https://github.com/envoyproxy/envoy/pull/28758)) | ✅ kept | missing and invalid cert | Envoy change | ❌ |
| **E** | `AllowInsecureFallback` (accept any cert at the handshake); RBAC on "cert validated" | ❌ must be disabled, which kgateway doesn't expose yet | missing and invalid cert | config only (+ a new kgateway option) | ✅ `api.example.com` |
| nginx in front | nginx terminates mTLS and serves 495/496 | ✅ kept | missing and invalid cert | extra proxy | ❌ |

What the tests here show:

- **E** works for new connections, but a valid user is redirected as soon as the browser resumes a TLS session (checks E5, Chromium E2/E3).
- **A** keeps valid users at 200 on resumed sessions, on all three resumption paths: TLS 1.3 ticket, TLS 1.2 ticket and TLS 1.2 session ID (checks A4, Chromium A2/A3). This works because on this listener an invalid cert never gets a TLS session. So "presented" can only mean "validated".
- **Browsers don't send certs that would fail.** Chromium and Firefox only offer client certs issued by a CA the server asks for, and withhold expired ones. Both the rogue cert and the expired cert from the trusted CA end up as "no certificate", and get the custom page, in A, B and E. So a browser only hits A's "TLS error" gap with a cert it does send that still fails validation, e.g. a revoked cert. Tested on Linux with each browser's NSS certificate store; Safari, and Chrome on macOS or Windows (OS certificate stores, smart cards), were not tested.

## How the implemented options work

### E: accept any cert at the handshake, check validity over HTTP (`api.example.com`, port 443)

| ![E: no certificate](images/diary-no-cert-desktop.png) | ![E: invalid certificate](images/diary-invalid-cert-desktop.png) |
|---|---|

1. **Gateway** ([gateways/gw.yaml](gateways/gw.yaml)): `spec.tls.frontend.perPort` sets `mode: AllowInsecureFallback` for port 443 only (Envoy `trust_chain_verification: ACCEPT_UNTRUSTED`). The Gateway reports `InsecureFrontendValidationMode=True`.
2. **TrafficPolicy** ([policies/option-e/require-valid-client-cert-trafficpolicy.yaml](policies/option-e/require-valid-client-cert-trafficpolicy.yaml)) on the `https` listener: RBAC only allows `connection.peer_certificate_valid` (needs Envoy 1.39 or newer). It uses `Allow`, so it fails closed if the attribute is missing.
3. **ListenerPolicy** ([policies/option-e/mtls-failure-redirect-listenerpolicy.yaml](policies/option-e/mtls-failure-redirect-listenerpolicy.yaml)): local-reply mappers turn the RBAC 403 into a 302 with `?reason=no-cert` or `?reason=invalid-cert`. They also match `response.code_details`, so they only rewrite RBAC denials.

To be usable, E needs session resumption disabled on the listener: `disable_stateless_session_resumption` and `disable_stateful_session_resumption` on the `DownstreamTlsContext`. Both are needed, because TLS 1.2 session-ID resumption is on by default (check E5 `-no_ticket`). These settings are not in the SEFK 2.4.1 CRDs or in the kgateway and SEFK API source.

### A: optional cert, strictly validated (`strict.example.com`, port 9443)

![A: no certificate](images/diary-no-cert-option-a.png)

1. **Gateway** ([gateways/gw.yaml](gateways/gw.yaml)): the `strict` listener has its own port, so no fallback mode can apply to it. The default frontend validation is `AllowValidOnly`.
2. **ListenerPolicy** ([policies/option-a/strict-optional-client-cert-listenerpolicy.yaml](policies/option-a/strict-optional-client-cert-listenerpolicy.yaml)): `clientCertificateValidation.mode: Optional` allows a missing cert and rejects an invalid one during the handshake (Envoy `require_client_certificate: false`, default `VERIFY_TRUST_CHAIN`). The same policy maps the RBAC 403 to a 302 with `?reason=no-cert&option=a`.
3. **TrafficPolicy** ([policies/option-a/require-client-cert-trafficpolicy.yaml](policies/option-a/require-client-cert-trafficpolicy.yaml)): RBAC only allows `connection.mtls` (cert presented). That survives resumption, unlike `peer_certificate_valid`.

Things to keep in mind with A:

- Keep A's listener on a port without `AllowInsecureFallback`, and don't overlap its hostname with wildcard listeners on the same port (see the "Security Note" on `clientCertificateValidation` in the ListenerPolicy CRD).
- A resumed session carries the original validation forward, also past the cert's expiry or a trust change. This is normal TLS resumption behaviour (nginx and Go do the same). When you remove trust, drain connections and change the TLS context. Envoy 1.39.6 only hashes the *first* CA of the bundle into the session context.

### B: a portal page probes the mTLS host first (`portal.example.com`, port 80)

| ![B: portal](images/portal.png) | ![B: rejected certificate](images/diary-rejected-cert-option-b.png) |
|---|---|

1. Users open the portal ([apis/diary/portal.html](apis/diary/portal.html)). Its script calls `https://strict.example.com:9443/mtls-check` with `fetch()` (`mode: "cors"`, `credentials: "include"`, `redirect: "manual"`). With credentials included, the browser sends the client cert.
2. The `/mtls-check` route ([routes/strict-example-com-httproute.yaml](routes/strict-example-com-httproute.yaml)) returns a fixed 204 with no data, behind a credentialed CORS filter for the portal origin. The CORS headers are also added to the 302 the gateway sends when there is no cert.
3. The portal reads the result:
   - 204: cert accepted → go to the app.
   - redirect: no cert → diary `?reason=no-cert&option=b`.
   - network error: most likely the TLS handshake was rejected → diary `?reason=rejected-cert&option=b`. `fetch()` can't tell a rejected cert apart from a DNS or network failure.

Direct links to `strict.example.com` still behave like A. The portal and diary run over plain HTTP here to keep the demo small; serve them over HTTPS in production, so nobody on the network can change the portal's script. The portal assumes the strict host is on port 9443, and the CORS filter allows the portal origin on port 80 and 8080 only.

## Installation

Install Solo Enterprise for kgateway (needs `ENT_KGATEWAY_LICENSE_KEY`):
```
cd install
./install-ent-kgateway-with-helm.sh
```

## Setup the environment

Run the `install/setup.sh` script to setup the environment:

- Generate the certificates in `certs/` (`install/generate-certs.sh`):
  - a trusted CA ("Mutual Trust CA") with a valid client cert, and an expired client cert (the expired one needs OpenSSL 3.4 or newer)
  - a rogue CA ("Totally Legit CA") with a client cert the Gateway doesn't trust
- Create the namespaces, the server certificate secret and the client CA ConfigMap
- Deploy the Gateway, the option A and E policies, HTTPBin, the HTTPRoutes, and the diary and portal pages

```
./setup.sh
cd ..
```

The redirects point to `http://diary.example.com` by default. If port 80 isn't reachable, set `DIARY_URL` before running setup, e.g. `DIARY_URL=http://diary.example.com:8080 ./setup.sh`.

## Access the Gateway

| Host | Port | Option |
|---|---|---|
| `api.example.com` | 443 | E |
| `strict.example.com` | 9443 | A, B |
| `portal.example.com` | 80 | B (entry page) |
| `diary.example.com` | 80 | redirect target for all options |

Make the hosts resolve to the Gateway's address. With `minikube tunnel` that's usually `127.0.0.1`; otherwise use the `EXTERNAL-IP` from `kubectl -n ingress-gw get svc gw`. Example `/etc/hosts` entry:
```
127.0.0.1 api.example.com strict.example.com portal.example.com diary.example.com
```

Run the checks from the repository root:
```
./curl-request.sh
```

Without `/etc/hosts` entries, or on other ports, use `GW_IP`, `HTTPS_PORT` (E), `STRICT_PORT` (A/B) and `HTTP_PORT`. The HTTP port must match the `DIARY_URL` used at setup. The resumption checks (E5, A4) need OpenSSL rather than LibreSSL; on macOS use `OPENSSL=/opt/homebrew/bin/openssl`. Example with the Gateway on `127.0.0.1` with ports 8443, 9443 and 8080:
```
(cd install && DIARY_URL=http://diary.example.com:8080 ./setup.sh)
GW_IP=127.0.0.1 HTTPS_PORT=8443 HTTP_PORT=8080 OPENSSL=/opt/homebrew/bin/openssl ./curl-request.sh
```

Expected output (default ports):
```
== Option E: api.example.com (AllowInsecureFallback + RBAC on peer_certificate_valid)
PASS  E1. valid client cert              expected 200 , got 200
PASS  E2. no client cert                 expected 302 http://diary.example.com/?reason=no-cert, got 302 http://diary.example.com/?reason=no-cert
PASS  E3. rogue client cert              expected 302 http://diary.example.com/?reason=invalid-cert, got 302 http://diary.example.com/?reason=invalid-cert
PASS  E3b. expired client cert           expected 302 http://diary.example.com/?reason=invalid-cert, got 302 http://diary.example.com/?reason=invalid-cert
PASS  E4. diary page                     served at http://diary.example.com/?reason=no-cert
INFO  E5. resumed, valid cert -tls1_3    New, HTTP/1.1 200 | Reused, HTTP/1.1 302 reason=invalid-cert
INFO  E5. resumed, valid cert -tls1_2    New, HTTP/1.1 200 | Reused, HTTP/1.1 302 reason=invalid-cert
INFO  E5. resumed, valid cert -tls1_2 -no_ticket New, HTTP/1.1 200 | Reused, HTTP/1.1 302 reason=invalid-cert

== Option A: strict.example.com (optional client cert, strictly validated; RBAC on connection.mtls)
PASS  A1. valid client cert              expected 200 , got 200
PASS  A2. no client cert                 expected 302 http://diary.example.com/?reason=no-cert&option=a, got 302 http://diary.example.com/?reason=no-cert&option=a
PASS  A3. rogue client cert (rejected)   TLS alert: alert unknown ca
PASS  A3b. expired client cert (rejected) TLS alert: alert certificate expired
PASS  A4. resumed, valid cert -tls1_3    New, HTTP/1.1 200 | Reused, HTTP/1.1 200
PASS  A4. resumed, valid cert -tls1_2    New, HTTP/1.1 200 | Reused, HTTP/1.1 200
PASS  A4. resumed, valid cert -tls1_2 -no_ticket New, HTTP/1.1 200 | Reused, HTTP/1.1 200

== Option B: portal.example.com probes strict.example.com/mtls-check (credentialed CORS)
PASS  B1. portal page                    served at http://portal.example.com:80/
PASS  B2. probe, valid cert              204 with credentialed CORS for http://portal.example.com
```

### In a real browser

`browser-test.sh` runs Chromium 131 and Firefox 132 (the Playwright 1.49.1 builds) in Docker, once per client identity: valid cert, no cert, rogue cert (untrusted CA), expired cert (trusted CA). The client cert sits in the browser's own NSS certificate store, and each browser auto-selects it: a `AutoSelectCertificateForUrls` policy in Chromium, `security.default_personal_cert` in Firefox. It walks through E, A and B. For rogue and expired certs it records what the user sees (`OBS`). It needs Docker and the same overrides as `curl-request.sh`; `BROWSERS="chromium"` runs one browser only:
```
GW_IP=127.0.0.1 HTTPS_PORT=8443 HTTP_PORT=8080 ./browser-test.sh
```
```
PASS  [chromium/valid] E1. first connection                         app
INFO  [chromium/valid] E2. new connection (resumed TLS session)     custom page reason=invalid-cert
INFO  [chromium/valid] E3. new connection (resumed TLS session)     custom page reason=invalid-cert
PASS  [chromium/valid] B1. portal, valid cert -> app                https://strict.example.com:9443/get
PASS  [chromium/valid] A2. new connection (resumed TLS session)     https://strict.example.com:9443/get (200)
PASS  [chromium/valid] A3. new connection (resumed TLS session)     https://strict.example.com:9443/get (200)
PASS  [chromium/none] B2. portal, no cert                          custom page reason=no-cert
PASS  [chromium/none] A1. direct link, no cert                     custom page reason=no-cert
PASS  [chromium/none] E1. direct link, no cert                     custom page reason=no-cert
OBS   [chromium/rogue] B. portal, rogue cert                        custom page reason=no-cert
OBS   [chromium/rogue] A. direct link, rogue cert                   custom page reason=no-cert
OBS   [chromium/rogue] E. direct link, rogue cert                   custom page reason=no-cert
OBS   [chromium/expired] B. portal, expired cert                      custom page reason=no-cert
OBS   [chromium/expired] A. direct link, expired cert                 custom page reason=no-cert
OBS   [chromium/expired] E. direct link, expired cert                 custom page reason=no-cert
PASS  [firefox/valid] E1. first connection                         app
INFO  [firefox/valid] E2. new connection (Firefox: no resumption seen) app
INFO  [firefox/valid] E3. new connection (Firefox: no resumption seen) app
PASS  [firefox/valid] B1. portal, valid cert -> app                https://strict.example.com:9443/get
PASS  [firefox/valid] A2. new connection (Firefox: no resumption seen) https://strict.example.com:9443/get (200)
PASS  [firefox/valid] A3. new connection (Firefox: no resumption seen) https://strict.example.com:9443/get (200)
PASS  [firefox/none] B2. portal, no cert                          custom page reason=no-cert
PASS  [firefox/none] A1. direct link, no cert                     custom page reason=no-cert
PASS  [firefox/none] E1. direct link, no cert                     custom page reason=no-cert
OBS   [firefox/rogue] B. portal, rogue cert                        custom page reason=no-cert
OBS   [firefox/rogue] A. direct link, rogue cert                   custom page reason=no-cert
OBS   [firefox/rogue] E. direct link, rogue cert                   custom page reason=no-cert
OBS   [firefox/expired] B. portal, expired cert                      custom page reason=no-cert
OBS   [firefox/expired] A. direct link, expired cert                 custom page reason=no-cert
OBS   [firefox/expired] E. direct link, expired cert                 custom page reason=no-cert
```

What this shows:

- **Neither browser sends a cert from an untrusted CA, or an expired cert from the trusted CA.** Envoy sees no cert, so all options show the custom page. This matches Envoy's `ssl.no_certificate` counter.
- **Firefox never resumed a TLS session against these listeners.** During a Firefox run, Envoy's `ssl.handshake` counter went up by 16 and `ssl.session_reused` by 0, for every identity. So E's resumption problem didn't show in Firefox. Chromium resumes, and hits it. The cause in Firefox wasn't investigated (every listener here asks for a client cert). The Firefox A2/A3 checks therefore show working new connections, not resumed ones.
- **WebKit/Safari is not covered.** Playwright's WebKit on Linux has no client-cert store, and its `clientCertificates` option goes through a Playwright proxy, not the browser's TLS stack. Safari on macOS, and Chrome on macOS or Windows (OS certificate stores, smart cards), need a manual test.

To try it by hand, open http://portal.example.com/ or https://strict.example.com:9443/get. To get through, import `certs/client.p12` (password: `password`) into your browser or Keychain, and trust `certs/ca.crt` or accept the certificate warning.

## Versions

| Component | Version |
|---|---|
| Solo Enterprise for kgateway | 2.4.1 |
| kgateway OSS (from SEFK `go.mod`) | v2.5.1 |
| Kubernetes Gateway API | v1.7.0 |
| Envoy (proxy `/server_info`) | 1.39.6 |

Built on 2026-11-20 and extended with options A and B on 2026-11-30, tested on a kind cluster.
