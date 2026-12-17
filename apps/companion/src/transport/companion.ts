import { emptyActivity, mergeSegments, project, type Activity } from "../session/projection";
import type { Ask, Cancel, DisableAutomatic, ErrorInfo, SessionStatus, TranscriptSegment, WireMessage } from "./wire.generated";

type Connection = "connecting" | "pairing" | "waiting" | "online" | "reconnecting" | "offline";
export type CompanionView = {
  connection: Connection;
  activity: Activity;
  pending: boolean;
  error: string;
  announcement: string;
};

type TranscriptPage = { segments: TranscriptSegment[]; cursor?: string; hasMore: boolean };

export const firstView: CompanionView = {
  connection: "connecting", activity: emptyActivity, pending: false, error: "", announcement: "",
};

export async function api(path: string, data?: unknown, signal?: AbortSignal) {
  return fetch("/api/v1/" + path, {
    method: data === undefined ? "GET" : "POST",
    headers: data === undefined ? undefined : { "Content-Type": "application/json" },
    body: data === undefined ? undefined : JSON.stringify(data),
    cache: "no-store",
    credentials: "same-origin",
    signal,
  });
}

export async function readError(response: Response): Promise<string> {
  const info = await response.json().catch(() => ({})) as { error?: ErrorInfo };
  return info.error?.message || "The Mac could not process this request.";
}

export class Companion {
  private view = firstView;
  private pending: Ask | null = null;
  private socket: WebSocket | null = null;
  private timer: ReturnType<typeof setTimeout> | null = null;
  private controller = new AbortController();
  private attempts = 0;
  private stopped = false;
  private canonical = false;

  constructor(private readonly notify: (view: CompanionView) => void) {}

  start() { void this.connect(); }

  stop() {
    this.stopped = true;
    this.canonical = false;
    this.controller.abort();
    if (this.timer) clearTimeout(this.timer);
    this.socket?.close();
    this.socket = null;
  }

  private change(partial: Partial<CompanionView>) {
    if (this.stopped) return;
    this.view = { ...this.view, ...partial };
    this.notify(this.view);
  }

  private schedule(delay: number) {
    if (this.stopped) return;
    if (this.timer) clearTimeout(this.timer);
    this.timer = setTimeout(() => void this.connect(), delay);
  }

  private reconnect() {
    this.canonical = false;
    this.attempts += 1;
    this.change({ connection: this.attempts >= 3 ? "offline" : "reconnecting" });
    const delay = Math.min(10_000, 500 * 2 ** Math.min(this.attempts - 1, 5) * (0.75 + Math.random() * 0.5));
    this.schedule(Math.max(500, delay));
  }

  private async connect() {
    if (this.stopped || this.socket) return;
    try {
      const response = await api("session", undefined, this.controller.signal);
      if (this.stopped) return;
      if (response.status === 401 || response.status === 403) {
        this.forget();
        this.change({ connection: "pairing", error: "" });
        return;
      }
      if (response.status === 204) {
        this.forget();
        this.change({ connection: "waiting", error: "" });
        this.schedule(3000);
        return;
      }
      if (!response.ok) throw Error(await readError(response));
      const status = await response.json() as SessionStatus;
      if (this.stopped) return;
      if (this.view.activity.status && this.view.activity.status.id.toLowerCase() !== status.id.toLowerCase()) this.forget();
      this.openSocket(status.id);
    } catch {
      if (!this.stopped) this.reconnect();
    }
  }

  private openSocket(sessionId: string) {
    const url = new URL("/api/v1/ws", location.href);
    url.protocol = "wss:";
    const socket = new WebSocket(url, "delegaete.v1");
    this.socket = socket;
    const handshakeDeadline = setTimeout(() => {
      if (!this.stopped && this.socket === socket && !this.canonical) socket.close(1000, "Handshake timed out");
    }, 8000);
    socket.onopen = () => {
      const id = this.view.activity.cursor === null ? null : sessionId;
      socket.send(JSON.stringify({ v: 1, type: "client.hello", payload: { sessionId: id, afterSeq: this.view.activity.cursor } } satisfies WireMessage));
    };
    socket.onmessage = ({ data }) => {
      if (this.stopped || this.socket !== socket) return;
      try {
        const event = JSON.parse(String(data)) as WireMessage;
        if (event.v !== 1 || !("sessionId" in event) || event.sessionId.toLowerCase() !== sessionId.toLowerCase()) {
          throw Error("Unexpected companion frame.");
        }
        const activity = project(this.view.activity, event);
        if (!activity) throw Error("Companion state needs resynchronization.");
        if (event.type === "session.ready") {
          if (this.canonical) return;
          if (!activity.status || activity.cursor === null || !Number.isSafeInteger(activity.cursor) || activity.cursor < 0) {
            throw Error("Missing session state.");
          }
          clearTimeout(handshakeDeadline);
          this.canonical = true;
          this.attempts = 0;
          this.change({ activity, connection: "online", error: "" });
          if (this.pending?.sessionId.toLowerCase() === sessionId.toLowerCase()) this.send(this.pending);
          return;
        }
        if (event.type === "command.ack" || event.type === "command.error") {
          if (this.pending?.commandId.toLowerCase() === event.commandId.toLowerCase()) {
            this.pending = null;
            this.change({ pending: false });
          }
          if (event.payload.error) this.change({ error: event.payload.error.message });
        }
        if (event.type === "session.error") this.change({ error: "Capture stopped. Check storage on the Mac." });
        const announcement = event.type === "transcript.final" ? event.payload.text :
          event.type === "generation.terminal" ? `Answer ${event.payload.state}.` : this.view.announcement;
        this.change({ activity, announcement });
      } catch {
        this.canonical = false;
        this.change({ activity: { ...this.view.activity, cursor: null } });
        socket.close(1000, "Resync");
      }
    };
    socket.onclose = () => {
      clearTimeout(handshakeDeadline);
      if (this.socket !== socket) return;
      this.socket = null;
      this.reconnect();
    };
  }

  ask(text: string, turnId?: string) {
    if (!this.canonical || this.pending || !this.view.activity.status || (!text.trim() && !turnId)) return false;
    const command: Ask = {
      v: 1, type: "ask.create", sessionId: this.view.activity.status.id, commandId: crypto.randomUUID(),
      payload: { ...(text.trim() ? { text: text.trim() } : {}), ...(turnId ? { turnId } : {}) },
    };
    if (!this.send(command)) return false;
    this.pending = command;
    this.change({ pending: true, error: "" });
    return true;
  }

  cancel(id: string) {
    this.control("generation.cancel", { id });
  }

  reportPaint(id: string) {
    const sessionId = this.view.activity.status?.id;
    return !!sessionId && this.canonical && this.send({ v: 1, type: "generation.paint", sessionId, payload: { id } });
  }

  disableAuto() {
    this.control("session.auto.disable", {});
  }

  async unpair() {
    try {
      const response = await api("unpair", {}, this.controller.signal);
      if (!response.ok) throw Error(await readError(response));
      this.forget();
      this.socket?.close();
      this.change({ connection: "pairing", error: "" });
    } catch (error) {
      this.change({ error: error instanceof Error ? error.message : "The Mac is unavailable." });
    }
  }

  async older(beforeMerge?: (hasMore: boolean) => void) {
    const { activity } = this.view;
    const sessionId = activity.status?.id;
    const socket = this.socket;
    if (!this.canonical || !sessionId || !activity.hasEarlierTranscript) return;
    const cursor = activity.transcriptCursor;
    const path = "session/transcript?limit=100" + (cursor ? "&before=" + encodeURIComponent(cursor) : "");
    try {
      const response = await api(path, undefined, this.controller.signal);
      if (!response.ok) throw Error(await readError(response));
      const page = await response.json() as TranscriptPage;
      const current = this.view.activity;
      if (!this.canonical || this.socket !== socket || current.status?.id !== sessionId ||
          current.transcriptCursor !== cursor || !current.hasEarlierTranscript) return;
      beforeMerge?.(page.hasMore);
      this.change({ activity: {
        ...current,
        finals: mergeSegments(page.segments, current.finals),
        transcriptCursor: page.cursor ?? null,
        hasEarlierTranscript: page.hasMore,
      } });
    } catch (error) {
      this.change({ error: error instanceof Error ? error.message : "Transcript history is unavailable." });
    }
  }

  private control(type: Cancel["type"] | DisableAutomatic["type"], payload: { id?: string }) {
    if (!this.canonical || !this.view.activity.status) return;
    const ids = { v: 1 as const, sessionId: this.view.activity.status.id, commandId: crypto.randomUUID() };
    if (type === "generation.cancel" && payload.id) this.send({ ...ids, type, payload: { id: payload.id } });
    if (type === "session.auto.disable") this.send({ ...ids, type, payload: {} });
  }

  private send(command: WireMessage) {
    if (this.socket?.readyState !== WebSocket.OPEN) return false;
    this.socket.send(JSON.stringify(command));
    return true;
  }

  private forget() {
    this.pending = null;
    this.canonical = false;
    this.change({ activity: emptyActivity, pending: false, announcement: "" });
  }
}
