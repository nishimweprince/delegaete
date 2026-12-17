import assert from "node:assert/strict";
import { createServer } from "node:http";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { createRequire } from "node:module";
import { setTimeout as delay } from "node:timers/promises";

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
let wire;
let authorizedSession = snapshot.payload.status;
const paints = [];
const hellos = [];
const asks = [];
async function waitForCount(collection, count, timeoutMs = 4000) {
  const deadline = performance.now() + timeoutMs;
  while (collection.length < count && performance.now() < deadline) await delay(25);
  assert.equal(collection.length, count);
}
let browser;
try {
  browser = await chromium.launch({ executablePath: process.env.DELEGAETE_CHROME_PATH ?? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", headless: true });
  const context = await browser.newContext({ viewport: { width: 375, height: 667 }, deviceScaleFactor: 2,
                                       isMobile: true, hasTouch: true, colorScheme: "light", reducedMotion: "reduce" });
  const page = await context.newPage();
  await page.route(url => url.pathname === "/api/v1/session", route => route.fulfill({ json: authorizedSession }));
  await page.route(url => url.pathname === "/api/v1/session/transcript", route => {
    requested = new URL(route.request().url()).searchParams.get("before");
    return route.fulfill({ json: { segments: [previous], hasMore: false } });
  });
  await page.routeWebSocket(/\/api\/v1\/ws$/, socket => {
    wire = socket;
    socket.onMessage(message => {
      const parsed = JSON.parse(String(message));
      if (parsed.type === "client.hello") {
        hellos.push(parsed);
        if (hellos.length === 1) {
          socket.send(JSON.stringify(snapshot));
          socket.send(JSON.stringify({ v: 1, type: "session.ready", sessionId: snapshot.sessionId, payload: {} }));
        }
      }
      if (parsed.type === "generation.paint") paints.push(parsed);
      if (parsed.type === "ask.create") asks.push(parsed);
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
  await page.getByText("Settings", { exact: true }).click();

  const send = event => wire.send(JSON.stringify(event));
  const started = messages[3];
  const delta = messages[4];
  const terminal = messages[6];
  const oldId = "50C9CE35-40DB-45CA-BEE6-36F017E729FD";
  send({ ...started, payload: { ...started.payload, id: oldId } });
  send({ ...terminal, payload: { ...terminal.payload, id: oldId, text: "Earlier answer paragraph.\n\n".repeat(50) } });
  const scroller = page.getByRole("main", { name: "Session content" });
  await scroller.getByText("Earlier answer paragraph.", { exact: true }).first().waitFor();

  const answerId = started.payload.id;
  const paintCount = () => paints.filter(message => message.payload.id === answerId).length;
  const settleFrames = () => page.evaluate(() => new Promise(resolve => {
    requestAnimationFrame(() => requestAnimationFrame(() => requestAnimationFrame(resolve)));
  }));
  send({ ...started, seq: 5 });
  send({ ...delta, payload: { ...delta.payload, text: " " } });
  await scroller.getByRole("heading", { name: started.payload.question }).waitFor({ state: "attached" });
  await settleFrames();
  assert.equal(paintCount(), 0);

  await scroller.evaluate(node => { node.scrollTop = 0; });
  await page.getByRole("button", { name: "Jump to latest" }).waitFor();
  const token = "The first visible answer token.";
  send({ ...delta, payload: { ...delta.payload, utf8Offset: 1, text: token } });
  const answer = scroller.getByText(token, { exact: true });
  await answer.waitFor({ state: "attached" });
  assert.equal(await answer.evaluate(node => node.getBoundingClientRect().top >= node.closest("main").getBoundingClientRect().bottom), true);
  await settleFrames();
  assert.equal(paintCount(), 0);

  await page.getByRole("button", { name: "Jump to latest" }).click();
  for (let attempt = 0; attempt < 60 && !paintCount(); attempt++) await delay(50);
  assert.equal(paintCount(), 1);
  assert.equal(paints.find(message => message.payload.id === answerId).sessionId, snapshot.sessionId);
  send({ ...terminal, seq: 6, payload: { ...terminal.payload, text: token } });
  await scroller.getByRole("heading", { name: started.payload.question }).waitFor({ state: "detached" });
  await page.getByRole("tab", { name: "Transcript" }).click();
  await page.getByRole("tab", { name: "Answers" }).click();
  await answer.waitFor();
  await settleFrames();
  assert.equal(paintCount(), 1);

  const composer = page.getByRole("textbox", { name: "Ask a question" });
  const submit = page.getByRole("button", { name: "Send", exact: true });
  await composer.fill("Was my question received?");
  await submit.click();
  await waitForCount(asks, 1);
  await wire.close();
  await waitForCount(hellos, 2);
  assert.deepEqual(hellos[1].payload, { sessionId: snapshot.sessionId, afterSeq: 6 });
  const recoveredId = "00000000-0000-4000-8000-000000000014";
  const recovered = "Here is the recovered answer.";
  send({ ...started, seq: 7, payload: { ...started.payload, id: recoveredId } });
  const source = { id: "doc:3", filename: "Quarterly <draft>.md", locator: "Retries" };
  const citedAnswer = `${recovered}\n\n[source:${source.id}]`;
  send({ ...terminal, seq: 8, payload: { ...terminal.payload, id: recoveredId, text: citedAnswer, citations: [source] } });
  const recoveredAnswer = scroller.getByText(recovered, { exact: true });
  await recoveredAnswer.waitFor();
  const references = scroller.getByRole("list", { name: "Sources" });
  assert.match(await references.innerText(), /Quarterly <draft>\.md · Retries/);
  assert.equal(await references.locator("a").count(), 0);
  assert.equal(await composer.isDisabled(), true);
  assert.equal(asks.length, 1);
  const ready = { v: 1, type: "session.ready", sessionId: snapshot.sessionId, payload: {} };
  send(ready);
  send(ready);
  await waitForCount(asks, 2);
  assert.deepEqual(asks[1], asks[0]);
  send({ v: 1, type: "command.ack", sessionId: snapshot.sessionId, commandId: asks[0].commandId,
    payload: { generationId: recoveredId, state: "completed" } });
  await composer.fill("This question belongs to the original session.");
  await submit.click();
  await waitForCount(asks, 3);
  assert.equal(await recoveredAnswer.count(), 1);

  authorizedSession = { ...authorizedSession, id: "00000000-0000-4000-8000-000000000021" };
  wire.send("{");
  await waitForCount(hellos, 3);
  assert.deepEqual(hellos[2].payload, { sessionId: null, afterSeq: null });
  // Leave this socket open without sending ready, as a stalled host would.
  await waitForCount(hellos, 4, 11000);
  assert.deepEqual(hellos[3].payload, { sessionId: null, afterSeq: null });
  send({ ...messages[1], sessionId: authorizedSession.id, payload: { ...messages[1].payload, status: authorizedSession } });
  send({ ...ready, sessionId: authorizedSession.id });
  await page.getByText("Connected", { exact: true }).waitFor();
  assert.equal(await composer.isEnabled(), true);
  await settleFrames();
  assert.equal(asks.length, 3);
  assert.equal(await recoveredAnswer.count(), 0);
  console.log(`Chrome ${browser.version()} phone viewport: history, accessibility, visible paint, dropped acknowledgments, and reconnect checks passed.`);
} finally {
  await browser?.close();
  server.close();
}
