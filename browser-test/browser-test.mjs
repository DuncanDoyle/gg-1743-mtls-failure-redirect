// Real browser (BROWSER = chromium | firefox), run once per client identity (IDENTITY = valid | none | rogue | expired)
// by ../browser-test.sh. Option E: valid users get redirected once the browser resumes a TLS session.
// Options A/B: resumption keeps working. For rogue/expired certs we record what the browser does (OBS):
// does the user see a custom page, or the browser's own TLS error?
import { chromium, firefox } from "playwright";

const { BROWSER, IDENTITY, API_URL, STRICT_URL, PORTAL_URL, HOST_RULES } = process.env;
let failed = false;

function line(status, label, detail) {
  console.log(`${status.padEnd(4)}  [${BROWSER}/${IDENTITY}] ${label.padEnd(44)} ${detail}`);
}
function check(ok, label, detail) { line(ok ? "PASS" : "FAIL", label, detail); failed ||= !ok; }

// Where did we end up: the app, a custom page (with its reason), or a browser error?
async function outcome(page, url) {
  try {
    const resp = await page.goto(url);
    const u = page.url();
    if (u.includes("reason=")) return { kind: "page", detail: `custom page ${u.match(/reason=[a-z-]+/)[0]}` };
    return { kind: resp.status() === 200 ? "app" : "other", detail: `${u} (${resp.status()})` };
  } catch (e) {
    return { kind: "error", detail: `browser error: ${e.message.split("\n")[0].replace(/^page\.goto: /, "")}` };
  }
}

// Open the portal and wait until its probe has sent us somewhere else.
async function viaPortal(page) {
  await page.goto(PORTAL_URL);
  await page.waitForURL((u) => !u.href.startsWith(PORTAL_URL), { timeout: 15000 });
  const u = page.url();
  return u.includes("reason=") ? { kind: "page", detail: `custom page ${u.match(/reason=[a-z-]+/)[0]}` } : { kind: "app", detail: u };
}

// Close the connections but keep the TLS session cache, like an idle timeout or a network change does.
async function newConnection(page) {
  if (BROWSER === "chromium") {
    await page.goto("chrome://net-internals/#sockets");
    await page.getByRole("button", { name: /flush socket pools/i }).click();
  } else {
    // Firefox runs with a 1s keep-alive timeout (see prefs below); let the idle connection expire.
    await page.goto("about:blank");
    await page.waitForTimeout(2500);
  }
}

const ctx = BROWSER === "chromium"
  ? await chromium.launchPersistentContext("/tmp/profile", { channel: "chromium", args: [`--host-resolver-rules=${HOST_RULES}`] })
  : await firefox.launchPersistentContext("/tmp/profile", {
      firefoxUserPrefs: {
        "security.default_personal_cert": "Select Automatically", // send the client cert without a picker
        "network.trr.mode": 5,                                     // use /etc/hosts, no DNS over HTTPS
        "network.http.http2.enabled": false,                       // so the keep-alive timeout below applies
        "network.http.keep-alive.timeout": 1,
      },
    });
const page = await ctx.newPage();
// Envoy's ssl.session_reused counter shows Chromium resumes TLS sessions here, but this Firefox build never did.
const resumed = BROWSER === "chromium" ? "resumed TLS session" : "Firefox: no resumption seen";

if (IDENTITY === "valid") {
  check((await outcome(page, API_URL)).kind === "app", "E1. first connection", "app");
  for (const n of [2, 3]) {
    await newConnection(page);
    const o = await outcome(page, API_URL);
    // Known limitation of E: a resumed session is reported as not validated.
    line("INFO", `E${n}. new connection (${resumed})`, o.kind === "app" ? "app" : o.detail);
  }
  const b = await viaPortal(page);
  check(b.kind === "app", "B1. portal, valid cert -> app", b.detail);
  for (const n of [2, 3]) {
    await newConnection(page);
    const o = await outcome(page, `${STRICT_URL}/get`);
    check(o.kind === "app", `A${n}. new connection (${resumed})`, o.detail);
  }
} else if (IDENTITY === "none") {
  const b = await viaPortal(page);
  check(b.detail.includes("reason=no-cert"), "B2. portal, no cert", b.detail);
  const a = await outcome(page, `${STRICT_URL}/get`);
  check(a.detail.includes("reason=no-cert"), "A1. direct link, no cert", a.detail);
  const e = await outcome(page, API_URL);
  check(e.detail.includes("reason=no-cert"), "E1. direct link, no cert", e.detail);
} else {
  // rogue: cert from an untrusted CA. expired: expired cert from the trusted CA.
  // Observations only: is the cert sent at all, and does the user get a custom page?
  line("OBS", `B. portal, ${IDENTITY} cert`, (await viaPortal(page)).detail);
  line("OBS", `A. direct link, ${IDENTITY} cert`, (await outcome(page, `${STRICT_URL}/get`)).detail);
  line("OBS", `E. direct link, ${IDENTITY} cert`, (await outcome(page, API_URL)).detail);
}

await ctx.close();
process.exit(failed ? 1 : 0);
