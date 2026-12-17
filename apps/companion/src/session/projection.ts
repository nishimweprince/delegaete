import type { AudioGap, GenerationResult, SessionStatus, TranscriptSegment, WireMessage } from "../transport/wire.generated";

export type Activity = {
  status: SessionStatus | null;
  cursor: number | null;
  transcriptCursor: string | null;
  hasEarlierTranscript: boolean;
  finals: TranscriptSegment[];
  partials: TranscriptSegment[];
  gaps: (AudioGap & { key: string })[];
  answers: GenerationResult[];
  active: { id: string; text: string; question?: string } | null;
};

export const emptyActivity: Activity = {
  status: null, cursor: null, transcriptCursor: null, hasEarlierTranscript: false, finals: [], partials: [], gaps: [], answers: [], active: null,
};

export function mergeSegments(left: TranscriptSegment[], right: TranscriptSegment[]) {
  return [...new Map([...left, ...right].map((item) => [item.id, item])).values()]
    .sort((a, b) => a.startMs - b.startMs || a.id.localeCompare(b.id));
}

const encoder = new TextEncoder();

export function project(state: Activity, event: WireMessage): Activity | null {
  if (event.type === "session.snapshot") {
    return {
      status: event.payload.status,
      cursor: event.payload.cursor,
      transcriptCursor: event.payload.transcriptCursor ?? null,
      hasEarlierTranscript: event.payload.hasEarlierTranscript ?? event.payload.transcript.length >= 100,
      finals: event.payload.transcript,
      partials: event.payload.partials ?? [],
      gaps: (event.payload.gaps ?? []).map((gap, index) => ({ ...gap, key: gap.id ?? `snapshot-${index}` })),
      answers: event.payload.answers,
      active: event.payload.activeAnswer,
    };
  }
  if ("sessionId" in event && state.status && state.status.id.toLowerCase() !== event.sessionId.toLowerCase()) return null;
  if ("seq" in event) {
    if (!Number.isSafeInteger(event.seq) || state.cursor === null) return null;
    if (event.seq <= state.cursor) return state;
    if (event.seq !== state.cursor + 1) return null;
    state = { ...state, cursor: event.seq };
  }
  switch (event.type) {
    case "session.state":
      return { ...state, status: event.payload, partials: event.payload.state === "active" ? state.partials : [] };
    case "source.health": {
      if (!state.status) return null;
      const sources = { ...state.status.sources };
      if (event.payload.code === "capture_disabled") delete sources[event.payload.source];
      else sources[event.payload.source] = event.payload.health;
      return { ...state, status: { ...state.status, sources } };
    }
    case "transcript.partial": {
      if (state.finals.some(({ id }) => id === event.payload.id)) return state;
      const previous = state.partials.find(({ id }) => id === event.payload.id);
      if ((previous?.revision ?? -1) >= (event.payload.revision ?? 0)) return state;
      return { ...state, partials: mergeSegments(state.partials, [event.payload]) };
    }
    case "transcript.final":
      return { ...state, finals: mergeSegments(state.finals, [event.payload]), partials: state.partials.filter(({ id }) => id !== event.payload.id) };
    case "transcript.gap":
      return { ...state, gaps: [...state.gaps, { ...event.payload, key: event.payload.id ?? `event-${event.seq}` }], partials: state.partials.filter(({ source }) => source !== event.payload.source) };
    case "generation.started":
      return { ...state, active: { id: event.payload.id, text: "", question: event.payload.question } };
    case "generation.prefix":
      return { ...state, active: { ...event.payload, question: state.active?.id === event.payload.id ? state.active.question : undefined } };
    case "generation.delta": {
      if (state.active?.id !== event.payload.id || encoder.encode(state.active.text).length !== event.payload.utf8Offset) return null;
      return { ...state, active: { ...state.active, text: state.active.text + event.payload.text } };
    }
    case "generation.terminal":
      return { ...state, active: state.active?.id === event.payload.id ? null : state.active,
        answers: [...state.answers.filter(({ id }) => id !== event.payload.id), event.payload] };
    default:
      return state;
  }
}
