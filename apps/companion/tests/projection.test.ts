import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import Ajv from "ajv";
import { emptyActivity, project } from "../src/session/projection";
import type { GenerationResult, WireMessage } from "../src/transport/wire.generated";

const read = (path: string) => JSON.parse(readFileSync(new URL(path, import.meta.url), "utf8"));
const schema = read("../../../contracts/websocket/v1.schema.json");
const fixture = read("../../../contracts/websocket/fixtures/live-flow.json") as WireMessage[];

test("shared wire fixture passes the v1 schema", () => {
  const validate = new Ajv({ strict: false, allErrors: true }).compile(schema);
  for (const message of fixture) assert.equal(validate(message), true, JSON.stringify(validate.errors));
  assert.equal(validate({ ...fixture[0], v: 2 }), false);
});

test("replay enforces UTF-8 offsets and replaces a partial with terminal text", () => {
  let state = emptyActivity;
  for (const message of fixture.slice(1, -1)) {
    const projected = project(state, message);
    assert.ok(projected);
    state = projected;
  }
  assert.equal(state.active?.text, "Café retries");
  assert.equal(state.finals[0].source, "remote");
  const delta = fixture[4];
  assert.equal(project(state, delta), null);
  const terminal = project(state, fixture[6]);
  assert.equal(terminal?.active, null);
  assert.equal(terminal?.answers[0].text, "Use capped exponential backoff.");
});

test("a gap in durable sequence requires a canonical snapshot", () => {
  const initial = project(emptyActivity, fixture[1])!;
  assert.equal(project(initial, fixture[3]), null);
  const final = project(initial, fixture[2])!;
  assert.equal(project(final, fixture[2]), final);
});

test("terminal citations pass the wire schema and survive projection", () => {
  const terminal = fixture[6];
  if (terminal.type !== "generation.terminal") throw new Error("Missing terminal fixture");
  const citations: GenerationResult["citations"] = [{ id: "doc:3", filename: "notes.md", locator: "Retries" }];
  const event = { ...terminal, payload: { ...terminal.payload, citations } };
  const validate = new Ajv({ strict: false }).compile(schema);
  assert.equal(validate(event), true, JSON.stringify(validate.errors));
  assert.deepEqual(project({ ...emptyActivity, cursor: event.seq - 1 }, event)?.answers[0].citations, citations);
});

test("turning off one capture source preserves the other source status", () => {
  const snapshot = fixture[1];
  assert.equal(snapshot.type, "session.snapshot");
  if (snapshot.type !== "session.snapshot") throw new Error("Missing snapshot fixture");
  const initial = project(emptyActivity, { ...snapshot, payload: { ...snapshot.payload,
    status: { ...snapshot.payload.status, sources: { local: "ready", remote: "unavailable" } } } })!;
  const update = { v: 1, type: "source.health", sessionId: snapshot.sessionId, seq: snapshot.seq + 1,
    payload: { source: "remote", health: "unavailable", code: "capture_disabled" } } as const;
  assert.deepEqual(project(initial, update)?.status?.sources, { local: "ready" });
});

test("a persisted audio gap keeps its identity after a canonical resync", () => {
  const snapshot = fixture[1];
  assert.equal(snapshot.type, "session.snapshot");
  if (snapshot.type !== "session.snapshot") throw new Error("Missing snapshot fixture");
  const gap = { id: "00000000-0000-4000-8000-000000000009", source: "remote", startMs: 1000,
    endMs: 1800, reason: "source_reroute" } as const;
  const event = { v: 1, type: "transcript.gap", sessionId: snapshot.sessionId, seq: snapshot.seq + 1,
    payload: gap } as const;
  const initial = project(emptyActivity, snapshot)!;
  const replay = project(initial, event)!;
  const canonical = { ...snapshot, seq: event.seq, payload: { ...snapshot.payload, cursor: event.seq, gaps: [gap] } };
  const validate = new Ajv({ strict: false }).compile(schema);
  assert.equal(validate(event), true, JSON.stringify(validate.errors));
  assert.equal(validate(canonical), true, JSON.stringify(validate.errors));
  assert.deepEqual(project(replay, canonical)?.gaps, replay.gaps);
});

test("a byte-limited snapshot advertises earlier transcript even with few visible segments", () => {
  const snapshot = fixture[1];
  assert.equal(snapshot.type, "session.snapshot");
  if (snapshot.type !== "session.snapshot") throw new Error("Missing snapshot fixture");
  const incoming = {
    ...snapshot,
    payload: { ...snapshot.payload, transcriptCursor: "older-rows", hasEarlierTranscript: true },
  };
  const validate = new Ajv({ strict: false }).compile(schema);
  assert.equal(validate(incoming), true, JSON.stringify(validate.errors));
  const state = project(emptyActivity, incoming)!;
  assert.equal(state.transcriptCursor, "older-rows");
  assert.equal(state.hasEarlierTranscript, true);
  assert.equal(project(state, fixture[2])?.transcriptCursor, "older-rows");
  assert.equal(project(state, snapshot)?.hasEarlierTranscript, false);
});
