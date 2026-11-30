// Real Chromium, run once per client identity (IDENTITY = valid | none | rogue | expired) by ../browser-test.sh.
// Option E: valid users get redirected once the browser resumes a TLS session.
// Options A/B: resumption keeps working, and the portal sends users without a usable cert to the diary.
import { chromium } from "playwright";

const { IDENTITY, API_URL, STRICT_URL, PORTAL_URL, HOST_RULES } = process.env;
const args = [`--host-resolver-rules=${HOST_RULES}`];
let failed = false;

function report(ok, label, detail, info = false) {
  console.log(`${ok ? (info ? "INFO" : "PASS") : "FAIL"}  [${IDENTITY}] ${label.padEnd(46)} ${detail}`);
  failed ||= !ok;
}

// Load a URL and check whether we end up on the diary (redirect) or not.
async function load(page, url, label, expectRedirect, info = false) {
  const resp = await page.goto(url);
  const redirected = page.url().includes("reason=");
  // Both outcomes must be a real page: the app (200) or the diary (200, with its content).
  const body = await page.content();
  const ok = redirected === expectRedirect && resp.status() === 200 && (!redirected || body.includes("Dear diary"));
  report(ok, label, `${page.url()} (${resp.status()})`, info && expectRedirect);
}

// Open the portal and wait until its probe has sent us somewhere else.
async function viaPortal(page, label, expected) {
  await page.goto(PORTAL_URL);
  await page.waitForURL((u) => !u.href.startsWith(PORTAL_URL), { timeout: 15000 });
  report(expected.test(page.url()), label, page.url());
}

async function flushSockets(page) {
  // Closes the connections but keeps the TLS session cache, like an idle timeout or a network change.
  await page.goto("chrome://net-internals/#sockets");
  await page.getByRole("button", { name: /flush socket pools/i }).click();
}

const ctx = await chromium.launchPersistentContext("/tmp/profile", { channel: "chromium", args });
const page = await ctx.newPage();

if (IDENTITY === "valid") {
  await load(page, API_URL, "E1. first connection (full handshake)", false);
  await load(page, API_URL, "E2. same connection", false);
  for (const n of [3, 4]) {
    await flushSockets(page);
    // Known limitation of E: Envoy doesn't re-validate the cert on a resumed session.
    await load(page, API_URL, `E${n}. new connection (resumed TLS session)`, true, true);
  }

  await viaPortal(page, "B1. portal, valid cert -> app", /^https:\/\/strict\.example\.com(:\d+)?\/get$/);
  for (const n of [2, 3]) {
    await flushSockets(page);
    await load(page, `${STRICT_URL}/get`, `A${n}. new connection (resumed TLS session)`, false);
  }
} else if (IDENTITY === "none") {
  await viaPortal(page, "B2. portal, no cert -> diary", /reason=no-cert&option=b/);
  await load(page, `${STRICT_URL}/get`, "A1. direct link, no cert -> diary", true);
} else if (IDENTITY === "rogue") {
  // The browser only offers certs from the CAs the server asks for, so it withholds the rogue cert entirely.
  await viaPortal(page, "B3. portal, rogue cert (withheld) -> diary", /reason=no-cert&option=b/);
  await load(page, `${STRICT_URL}/get`, "A4. direct link, rogue cert (withheld)", true);
} else if (IDENTITY === "expired") {
  // Chromium also withholds an expired cert, even one from the trusted CA, so this is a "no cert" case too.
  // The portal's rejected-cert path is only reached for certs the browser does send but the gateway rejects
  // (e.g. revoked); curl-request.sh covers the handshake rejection itself.
  await viaPortal(page, "B4. portal, expired cert (withheld) -> diary", /reason=no-cert&option=b/);
  await load(page, `${STRICT_URL}/get`, "A5. direct link, expired cert (withheld)", true);
  await load(page, API_URL, "E5. direct link, expired cert (withheld)", true);
}

await ctx.close();
process.exit(failed ? 1 : 0);
