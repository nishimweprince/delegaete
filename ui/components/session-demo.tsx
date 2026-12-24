"use client";

import { useEffect, useState } from "react";
import { Pause, Play } from "lucide-react";
import { Button } from "@/components/ui/button";
import { cn } from "cn";

type Track = "call" | "microphone";

// Times are seconds into the sample. The content matches
// examples/workspaces/software-engineer/context/example-project.md.
const lines: { track: Track; speaker: string; start: number; end: number; text: string }[] = [
  { track: "call", speaker: "Interviewer", start: 0.5, end: 4.5, text: "How did you stop a repeated request from creating two jobs?" },
  { track: "microphone", speaker: "You", start: 7, end: 12.5, text: "The client sent an idempotency key with each request. If we’d seen the key before, we returned the existing job." },
  { track: "call", speaker: "Interviewer", start: 14, end: 17, text: "And if a worker crashed halfway through one?" },
  { track: "microphone", speaker: "You", start: 19.5, end: 24.5, text: "A separate reconciliation job looked for abandoned work, so nothing stayed stuck." },
];

const answers = [
  { start: 5, end: 7.5, question: lines[0].text, text: "The job API stored a client-generated idempotency key. A duplicate request returned the existing job instead of starting another." },
  { start: 17.5, end: 20, question: lines[2].text, text: "A reconciliation job detected work abandoned after a crash. Failed jobs went back to the queue with capped exponential backoff." },
];

const DURATION = 26;
const BAR_COUNT = 130;
const INITIAL_TIME = 9.6;

const tracks: { id: Track; label: string; color: string }[] = [
  { id: "call", label: "Call", color: "bg-foreground" },
  { id: "microphone", label: "Microphone", color: "bg-microphone" },
];

function barHeight(track: Track, index: number) {
  const time = ((index + 0.5) / BAR_COUNT) * DURATION;
  const line = lines.find((item) => item.track === track && time >= item.start && time <= item.end);
  if (!line) return 5;
  const edge = Math.min(1, (time - line.start) / 0.5, (line.end - time) / 0.5);
  const wave = Math.abs(Math.sin(index * 1.7) * 0.55 + Math.sin(index * 0.61) * 0.45);
  return Math.round(14 + edge * wave * 86);
}

const bars: Record<Track, number[]> = {
  call: Array.from({ length: BAR_COUNT }, (_, index) => barHeight("call", index)),
  microphone: Array.from({ length: BAR_COUNT }, (_, index) => barHeight("microphone", index)),
};

function wordsReached(text: string, start: number, end: number, time: number) {
  const words = text.split(" ");
  const progress = Math.min(1, Math.max(0, (time - start) / (end - start)));
  const count = Math.round(progress * words.length);
  return [words.slice(0, count).join(" "), words.slice(count).join(" ")];
}

function formatTime(time: number) {
  return `0:${String(Math.floor(time)).padStart(2, "0")}`;
}

export function SessionDemo() {
  const [time, setTime] = useState(INITIAL_TIME);
  const [playing, setPlaying] = useState(false);

  useEffect(() => {
    if (!playing) return;
    let previous = performance.now();
    let frame = requestAnimationFrame(function tick(now) {
      const elapsed = Math.max(0, now - previous) / 1000;
      previous = now;
      setTime((current) => Math.min(DURATION, current + elapsed));
      frame = requestAnimationFrame(tick);
    });
    return () => cancelAnimationFrame(frame);
  }, [playing]);

  const ended = time >= DURATION;
  const active = playing && !ended;

  function togglePlayback() {
    if (ended) setTime(0);
    setPlaying(!active);
  }

  return (
    <div>
      <div className="flex items-center gap-4">
        <Button type="button" onClick={togglePlayback} className="w-32">
          {active ? <Pause aria-hidden="true" className="fill-current" /> : <Play aria-hidden="true" className="fill-current" />}
          {active ? "Pause" : "Play sample"}
        </Button>
        <p className="text-muted-foreground tabular-nums">
          {formatTime(time)} of {formatTime(DURATION)}<span className="max-sm:hidden">, no sound</span>
        </p>
      </div>

      <div className="relative mt-6 rounded-md has-focus-visible:outline-2 has-focus-visible:outline-offset-4 has-focus-visible:outline-ring">
        {tracks.map(({ id, label, color }) => (
          <div key={id} className="mb-3">
            <p className="flex items-center gap-2 text-sm">
              <span aria-hidden="true" className={cn("size-2 rounded-full", color)} />
              {label}
            </p>
            <div aria-hidden="true" className="mt-1 flex h-16 items-center gap-px sm:h-20 sm:gap-[3px]">
              {bars[id].map((height, index) => (
                <span
                  key={index}
                  style={{ height: `${height}%` }}
                  className={cn("min-w-0 flex-1 rounded-full", color, (index + 0.5) / BAR_COUNT > time / DURATION && "opacity-20")}
                />
              ))}
            </div>
          </div>
        ))}
        <span aria-hidden="true" className="pointer-events-none absolute inset-y-0 w-px bg-foreground" style={{ left: `${(time / DURATION) * 100}%` }} />
        <input
          type="range"
          aria-label="Position in the sample session"
          aria-valuetext={`${formatTime(time)} of ${formatTime(DURATION)}`}
          min={0}
          max={DURATION}
          step={0.1}
          value={time}
          onChange={(event) => { setPlaying(false); setTime(Number(event.target.value)); }}
          className="absolute inset-0 size-full cursor-ew-resize opacity-0"
        />
      </div>

      <div className="mt-10 grid gap-12 md:grid-cols-[minmax(0,1fr)_300px] md:gap-16 lg:gap-28">
        <div>
          <h2 className="text-muted-foreground">On your Mac</h2>
          <ol className="mt-4 space-y-6">
            {lines.map((line) => {
              const [spoken, upcoming] = wordsReached(line.text, line.start, line.end, time);
              return (
                <li key={line.start}>
                  <p className={cn("text-sm", line.track === "microphone" ? "text-microphone-text" : "text-foreground")}>{line.speaker}</p>
                  <p className="mt-1 text-xl leading-snug text-pretty text-upcoming sm:text-2xl sm:leading-snug">
                    <span className="text-foreground">{spoken}</span>{spoken && upcoming ? " " : ""}{upcoming}
                  </p>
                </li>
              );
            })}
          </ol>
        </div>
        <div>
          <h2 className="text-muted-foreground">On your phone</h2>
          <PhoneAnswer time={time} />
        </div>
      </div>
    </div>
  );
}

function PhoneAnswer({ time }: { time: number }) {
  const answer = answers.findLast((item) => time >= item.start);
  const [visible, pending] = answer ? wordsReached(answer.text, answer.start, answer.end, time) : ["", ""];

  return (
    <div className="mt-4 flex min-h-[440px] w-full max-w-[300px] flex-col rounded-[40px] border-[7px] border-foreground px-5 pt-3 pb-6 max-md:mx-auto">
      <span aria-hidden="true" className="mx-auto h-5 w-20 rounded-full bg-foreground" />
      {answer ? (
        <>
          <p className="mt-7 text-sm text-muted-foreground">{answer.question}</p>
          <p className="mt-4 text-lg leading-snug">
            {visible}{pending && <span className="invisible"> {pending}</span>}
          </p>
          <p className={cn("mt-auto border-t border-border pt-4 text-sm text-muted-foreground", pending && "invisible")}>
            From your notes
            <span className="block text-foreground">example-project.md</span>
          </p>
        </>
      ) : (
        <p className="mt-7 text-lg leading-snug text-muted-foreground">Answers appear here after a question.</p>
      )}
    </div>
  );
}
