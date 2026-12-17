import assert from "node:assert/strict";
import { createServer } from "node:http";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { createRequire } from "node:module";

const require = createRequire(resolve(".build/companion-browser-check/package.json"));
const AxeBuilder = require("@axe-core/playwright").default;
const { chromium } = require("playwright");

const directory = resolve("apps/companion/dist");
const mime = { html: "text/html", js: "application/javascript", css: "text/css", woff2: "font/woff2" };
const server = createServer(async (request, reply) => {
  try {
    const path = new URL(request.url, "http://localhost").pathname;
    const file = path === "/" ? "/index.html" : path;
    reply.setHeader("Content-Type", mime[file.split(".").at(-1)] ?? "application/octet-stream");
    reply.end(await readFile(directory + file));
  } catch {
    reply.statusCode = 404;
    reply.end();
  }
});
await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
const origin = `http://127.0.0.1:${server.address().port}`;
const messages = JSON.parse(await readFile("contracts/websocket/fixtures/live-flow.json", "utf8"));
const snapshot = structuredClone(messages[1]);
snapshot.seq = 2;
snapshot.payload.cursor = 2;
snapshot.payload.transcript = [messages[2].payload];
snapshot.payload.transcriptCursor = "oldest-visible";
snapshot.payload.hasEarlierTranscript = true;
const previous = { ...messages[2].payload, id: "50C9CE35-40DB-45CA-BEE6-36F017E729FC", text: "An earlier transcript entry.", startMs: 10 };
let requested;
let browser;
try {
  browser = await chromium.launch({ executablePath: process.env.DELEGAETE_CHROME_PATH ?? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", headless: true });
  const context = await browser.newContext({ viewport: { width: 375, height: 667 }, deviceScaleFactor: 2,
                                       isMobile: true, hasTouch: true, colorScheme: "light", reducedMotion: "reduce" });
  const page = await context.newPage();
  await page.route(url => url.pathname === "/api/v1/session", route => route.fulfill({ json: snapshot.payload.status }));
  await page.route(url => url.pathname === "/api/v1/session/transcript", route => {
    requested = new URL(route.request().url()).searchParams.get("before");
    return route.fulfill({ json: { segments: [previous], hasMore: false } });
  });
  await page.routeWebSocket(/\/api\/v1\/ws$/, socket => {
    socket.onMessage(message => {
      if (JSON.parse(String(message)).type === "client.hello") {
        socket.send(JSON.stringify(snapshot));
        socket.send(JSON.stringify({ v: 1, type: "session.ready", sessionId: snapshot.sessionId, payload: {} }));
      }
    });
  });
  await page.goto(origin);
  await page.getByText("Connected", { exact: true }).waitFor();
  await page.getByRole("button", { name: "Load earlier transcript" }).focus();
  await page.keyboard.press("Enter");
  await page.getByText(previous.text, { exact: true }).waitFor();
  assert.equal(await page.evaluate(() => document.activeElement?.getAttribute("aria-label")), "Session content");
  assert.equal(requested, "oldest-visible");
  assert.equal(await page.getByRole("button", { name: "Load earlier transcript" }).count(), 0);
  assert.equal(await page.getByText(messages[2].payload.text, { exact: true }).count(), 1);
  await page.getByRole("tab", { name: "Transcript" }).focus();
  await page.keyboard.press("ArrowRight");
  await page.locator('[role="tab"][aria-selected="true"]').filter({ hasText: "Answers" }).waitFor({ timeout: 3000 });
  assert.equal(await page.getByRole("tab", { name: "Answers" }).getAttribute("aria-selected"), "true");
  const light = await new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21aa"]).analyze();
  await page.getByText("Settings", { exact: true }).click();
  await page.getByLabel("Appearance").selectOption("dark");
  await page.getByLabel("Text size").selectOption("largest");
  const dark = await new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21aa"]).analyze();
  for (const result of [light, dark]) assert.deepEqual(result.violations.map(v => ({ id: v.id, nodes: v.nodes.map(n => n.target) })), []);
  assert.equal(await page.evaluate(() => window.innerWidth), 375);
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth), true);
  console.log(`Chrome ${browser.version()} phone viewport: cursor paging, keyboard focus and tabs, light and dark accessibility scans, and largest text width passed.`);
} finally {
  await browser?.close();
  server.close();
}
