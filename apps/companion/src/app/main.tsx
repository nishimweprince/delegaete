import "@fontsource-variable/instrument-sans/wght.css";
import "./styles.css";
import * as Tabs from "@radix-ui/react-tabs";
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import { Answer } from "../components/Answer";
import { Button } from "../components/Button";
import { api, Companion, firstView, readError } from "../transport/companion";
import type { TranscriptSegment } from "../transport/wire.generated";

const initialToken = location.pathname === "/pair" ? location.hash.slice(1) : "";
if (location.hash) history.replaceState(null, "", location.pathname + location.search);

function PairScreen({ token, onPaired }: { token: string; onPaired: () => void }) {
  const [label, setLabel] = useState("Phone");
  const [code, setCode] = useState("");
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const abort = useRef<AbortController | null>(null);
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);
  useEffect(() => () => {
    abort.current?.abort();
    if (timer.current) clearTimeout(timer.current);
  }, []);

  async function pair(event: React.FormEvent) {
    event.preventDefault();
    if (busy) return;
    const controller = new AbortController();
    abort.current = controller;
    const signal = controller.signal;
    setBusy(true);
    setError("");
    try {
      const response = await api("pair/exchange", { token, deviceLabel: label.trim() }, signal);
      if (response.status !== 202) throw Error(await readError(response));
      const { ticket, displayCode, expiresAt } = await response.json() as { ticket: string; displayCode: string; expiresAt: number };
      setCode(displayCode);
      const localDeadline = performance.now() + 120_000;
      const failed = (failure: unknown) => {
        if (!signal.aborted) setError(failure instanceof Error ? failure.message : "The Mac is unavailable.");
      };
      const poll = async () => {
        try {
          if (performance.now() > localDeadline || !Number.isFinite(expiresAt)) throw Error("This code expired. Scan a new QR from the Mac.");
          const reply = await api("pair/claim", { ticket }, signal);
          if (reply.status === 202) {
            timer.current = setTimeout(() => void poll(), 2000);
          } else if (reply.ok) {
            history.replaceState(null, "", "/");
            onPaired();
          } else {
            throw Error(await readError(reply));
          }
        } catch (failure) { failed(failure); }
      };
      timer.current = setTimeout(() => void poll(), 2000);
    } catch (failure) {
      if (!signal.aborted) setError(failure instanceof Error ? failure.message : "The Mac is unavailable.");
      setBusy(false);
    }
  }

  return <section className="pair-screen">
    <h1>Pair this browser</h1>
    {!token ? <p>Open the Mac’s pairing panel and scan a new QR code.</p> : code
      ? <div role="status"><p>Check that the Mac shows the same code, then approve this browser there.</p><output className="pair-code">{code}</output></div>
      : <form onSubmit={pair}>
        <p>Give this browser a name the Mac operator will recognize.</p>
        <label htmlFor="device-label">Device name</label>
        <input id="device-label" value={label} onChange={(event) => setLabel(event.target.value)} maxLength={80} required />
        <Button type="submit" variant="primary" disabled={busy || !label.trim()}>Request pairing</Button>
      </form>}
    {error && <p className="error" role="alert">{error}</p>}
  </section>;
}

const connectionLabel = {
  connecting: "Connecting",
  pairing: "Pairing required",
  waiting: "Waiting for the Mac",
  online: "Connected",
  reconnecting: "Reconnecting",
  offline: "Mac offline",
};

function timestamp(ms: number) {
  const seconds = Math.floor(ms / 1000);
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;
}

function Segment({ row, provisional, enabled, onAsk }: {
  row: TranscriptSegment; provisional: boolean; enabled: boolean; onAsk: (turnId: string) => void;
}) {
  return <li className={`segment ${row.source} ${provisional ? "provisional" : ""}`}>
    <time>{timestamp(row.startMs)}</time>
    <div>
      <span className="speaker">{row.source === "remote" ? "Call" : "Microphone"}</span>
      <p>{row.text}</p>
      {!provisional && row.turnId && <Button variant="plain" disabled={!enabled} onClick={() => onAsk(row.turnId!)}>Ask about this turn</Button>}
    </div>
  </li>;
}

function App() {
  const [token, setToken] = useState(initialToken);
  const [view, setView] = useState(firstView);
  const [draft, setDraft] = useState("");
  const [pane, setPane] = useState("transcript");
  const [theme, setTheme] = useState("system");
  const [size, setSize] = useState("regular");
  const [loadingOlder, setLoadingOlder] = useState(false);
  const [jump, setJump] = useState(false);
  const client = useRef<Companion | null>(null);
  const scroller = useRef<HTMLElement | null>(null);
  const paintTarget = useRef<HTMLDivElement | null>(null);
  const earlierButton = useRef<HTMLButtonElement | null>(null);
  const atTail = useRef(true);
  const lastPaint = useRef<string | null>(null);
  const restore = useRef<{ height: number; top: number } | null>(null);

  useEffect(() => {
    if (token) return;
    const instance = new Companion(setView);
    client.current = instance;
    instance.start();
    return () => { instance.stop(); client.current = null; };
  }, [token]);
  useEffect(() => {
    document.documentElement.dataset.theme = theme;
    document.documentElement.dataset.size = size;
  }, [theme, size]);

  const { connection, activity, pending, announcement, error } = view;
  const session = activity.status;
  const sessionId = session?.id;
  useEffect(() => { setDraft(""); }, [sessionId]);
  useLayoutEffect(() => {
    const node = scroller.current;
    if (!node) return;
    if (restore.current) {
      node.scrollTop = restore.current.top + node.scrollHeight - restore.current.height;
      restore.current = null;
    } else if (atTail.current) {
      node.scrollTop = node.scrollHeight;
    }
  }, [activity, pane]);

  const candidate = activity.active ?? activity.answers.at(-1);
  const paintable = candidate?.text.trim() ? candidate.id : undefined;
  const streaming = activity.active !== null;
  useEffect(() => {
    const node = paintTarget.current;
    const viewport = scroller.current;
    if (pane !== "answers" || connection !== "online" || !node || !viewport || !paintable || lastPaint.current === paintable) return;
    let frame = 0;
    let inner = 0;
    const schedule = () => {
      cancelAnimationFrame(frame);
      cancelAnimationFrame(inner);
      if (document.hidden || lastPaint.current === paintable) return;
      frame = requestAnimationFrame(() => {
        inner = requestAnimationFrame(() => {
          const body = node.getBoundingClientRect();
          const clip = viewport.getBoundingClientRect();
          const visible = Math.min(body.bottom, clip.bottom, window.innerHeight) > Math.max(body.top, clip.top, 0)
            && Math.min(body.right, clip.right, window.innerWidth) > Math.max(body.left, clip.left, 0);
          if (!document.hidden && node.isConnected && visible && client.current?.reportPaint(paintable)) {
            lastPaint.current = paintable;
          }
        });
      });
    };
    const observer = new IntersectionObserver(([entry]) => {
      if (entry.isIntersecting) schedule();
    });
    observer.observe(node);
    document.addEventListener("visibilitychange", schedule);
    return () => {
      observer.disconnect();
      document.removeEventListener("visibilitychange", schedule);
      cancelAnimationFrame(frame);
      cancelAnimationFrame(inner);
    };
  }, [pane, paintable, connection, streaming]);

  const ready = connection === "online" && (session?.state === "active" || session?.state === "paused");
  const finals = activity.finals.map((row) => ({ kind: "final" as const, start: row.startMs, key: row.id, row }));
  const partials = activity.partials.map((row) => ({ kind: "partial" as const, start: row.startMs, key: row.id, row }));
  const gaps = activity.gaps.map((row) => ({ kind: "gap" as const, start: row.startMs, key: `gap-${row.key}`, row }));
  const transcript = [...finals, ...partials, ...gaps].sort((a, b) => a.start - b.start || a.key.localeCompare(b.key));

  function follow() {
    atTail.current = true;
    setJump(false);
    if (scroller.current) scroller.current.scrollTop = scroller.current.scrollHeight;
  }

  function ask(turnId?: string) {
    if (client.current?.ask(turnId ? "" : draft, turnId)) {
      if (!turnId) setDraft("");
      setPane("answers");
      follow();
    }
  }

  return <div className="screen">
    <header className="masthead">
      <div><div className="wordmark">Delegaete</div>
        <span className="connection"><i className={connection === "online" ? "connected" : ""} />{connectionLabel[connection]}</span>
      </div>
      <details className="settings">
        <summary>Settings</summary>
        <div className="preferences">
          <label>Appearance <select value={theme} onChange={(event) => setTheme(event.target.value)}>
            <option value="system">System</option><option value="light">Light</option><option value="dark">Dark</option>
          </select></label>
          <label>Text size <select value={size} onChange={(event) => setSize(event.target.value)}>
            <option value="regular">Regular</option><option value="large">Large</option><option value="largest">Largest</option>
          </select></label>
          {session?.autoEnabled && <Button disabled={!ready} onClick={() => client.current?.disableAuto()}>Turn off automatic answers</Button>}
          {(connection === "online" || connection === "waiting") && <Button onClick={() => void client.current?.unpair()}>Unpair this browser</Button>}
        </div>
      </details>
    </header>

    {token || connection === "pairing" ? <PairScreen token={token} onPaired={() => setToken("")} /> :
      !session ? <main className="empty">
        <h1>{connection === "waiting" ? "Ready when the Mac starts" : connectionLabel[connection]}</h1>
        <p>{connection === "waiting" ? "Start a session on the Mac to see it here." : "Keep this page open and check that both devices are on the same network."}</p>
      </main> : <Tabs.Root value={pane} onValueChange={(next) => { setPane(next); atTail.current = true; setJump(false); }} className="live">
        <div className="session-strip">
          <span>{session.manualOnly ? "Manual session" : session.state === "active" ? "Capture active" : session.state === "paused" ? "Capture paused" : session.state}</span>
          <span>{session.autoEnabled ? "Automatic answers on" : "Manual answers"}</span>
        </div>
        <Tabs.List className="tabs" aria-label="Session views">
          <Tabs.Trigger value="transcript">Transcript</Tabs.Trigger>
          <Tabs.Trigger value="answers">Answers{activity.active && <span className="active-tab-dot" aria-label="Streaming" />}</Tabs.Trigger>
        </Tabs.List>
        <main ref={scroller} className="scrollbox" tabIndex={-1} aria-label="Session content" onScroll={(event) => {
          const node = event.currentTarget;
          atTail.current = node.scrollHeight - node.scrollTop - node.clientHeight < 36;
          setJump(!atTail.current);
        }}>
          <Tabs.Content value="transcript">
            <div className="sources" aria-label="Audio sources">
              <span>Call · {session.sources.remote ?? "off"}</span><span>Microphone · {session.sources.local ?? "off"}</span>
            </div>
            {activity.hasEarlierTranscript && <Button ref={earlierButton} aria-disabled={loadingOlder} disabled={!ready} onClick={async () => {
              if (loadingOlder) return;
              setLoadingOlder(true);
              await client.current?.older((hasMore) => {
                const node = scroller.current;
                if (node) {
                  restore.current = { height: node.scrollHeight, top: node.scrollTop };
                  if (!hasMore && document.activeElement === earlierButton.current) node.focus({ preventScroll: true });
                }
              });
              setLoadingOlder(false);
            }}>Load earlier transcript</Button>}
            {!transcript.length && <p className="empty-note">{session.manualOnly ? "This session uses typed questions." : "Speech appears here when capture receives audio."}</p>}
            <ol className="segments">
              {transcript.map((entry) => entry.kind === "gap" ? <li key={entry.key} className="gap">
                <time>{timestamp(entry.row.startMs)}</time> {entry.row.source === "remote" ? "Call" : "Microphone"} audio gap
              </li> : <Segment key={entry.key} row={entry.row} provisional={entry.kind === "partial"}
                              enabled={ready && !pending} onAsk={ask} />)}
            </ol>
          </Tabs.Content>
          <Tabs.Content value="answers">
            {!activity.answers.length && !activity.active && <p className="empty-note">Ask a question or choose a finalized turn in the transcript.</p>}
            {activity.answers.map((answer) => <article className="answer" key={answer.id}>
              <h2>{answer.state === "completed" ? "Answer" : `Answer ${answer.state}`}</h2>
              <div ref={answer.id === paintable ? paintTarget : undefined}><Answer text={answer.text} /></div>
              {!!answer.citations?.length && <ul aria-label="Sources">
                {answer.citations.map(source => <li key={source.id}>
                  {[source.filename, source.locator].filter(Boolean).join(" · ")} <code>[source:{source.id}]</code>
                </li>)}
              </ul>}
              {answer.error && <p className="error">{answer.error.message}</p>}
            </article>)}
            {activity.active && <article className="answer active-answer">
              <h2>{activity.active.question || "Answer in progress"}</h2>
              {activity.active.text ? <div ref={paintTarget}><Answer text={activity.active.text} /></div>
                : <p className="empty-note">Waiting for the model…</p>}
            </article>}
          </Tabs.Content>
        </main>
        {jump && <div className="jump"><Button onClick={follow}>Jump to latest</Button></div>}
        <form className="composer" onSubmit={(event) => { event.preventDefault(); ask(); }}>
          {error && <p className="error" role="alert">{error}</p>}
          <label htmlFor="question">Ask a question</label>
          <div className="composer-controls">
            <textarea id="question" rows={1} maxLength={4000} value={draft} onChange={(event) => setDraft(event.target.value)}
                      disabled={!ready} onKeyDown={(event) => {
                        if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) { event.preventDefault(); ask(); }
                      }} />
            {activity.active && <Button disabled={!ready} onClick={() => client.current?.cancel(activity.active!.id)}>Cancel</Button>}
            <Button type="submit" variant="primary" disabled={!ready || pending || !draft.trim()}>Send</Button>
          </div>
        </form>
      </Tabs.Root>}
    <span className="sr-only" role="status" aria-live="polite" aria-atomic="true">{announcement}</span>
  </div>;
}

createRoot(document.getElementById("root")!).render(<App />);
