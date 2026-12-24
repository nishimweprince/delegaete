"use client";

import { useRef, useState } from "react";
import { ArrowUpRight } from "lucide-react";
import { Button } from "@/components/ui/button";

const tabs = ["Transcript", "AI answer"] as const;
type Tab = (typeof tabs)[number];

export function PhonePreview() {
  const [selected, setSelected] = useState<Tab>("Transcript");
  const tabButtons = useRef<Partial<Record<Tab, HTMLButtonElement>>>({});

  function selectTab(tab: Tab, focus = false) {
    setSelected(tab);
    if (focus) tabButtons.current[tab]?.focus();
  }

  return (
    <div className="w-full max-w-[290px] rounded-[26px] border border-[#a8b8a6] bg-white p-3.5 shadow-[0_12px_24px_#253f311a]">
      <span className="mx-auto mb-3 block h-1 w-9 rounded-full bg-border" aria-hidden="true" />
      <div className="mb-3 flex items-start justify-between gap-2">
        <div>
          <h2 className="text-base font-medium">Practice interview</h2>
          <p className="text-muted-foreground">Software Engineering</p>
        </div>
        <span className="rounded-full bg-accent px-2 py-0.5 text-primary">Sample</span>
      </div>
      <div role="tablist" aria-label="Sample session" className="flex gap-1 rounded-lg bg-accent p-1">
        {tabs.map((tab, index) => (
          <Button
            key={tab}
            ref={(element) => { if (element) tabButtons.current[tab] = element; }}
            type="button"
            variant="ghost"
            role="tab"
            id={`demo-tab-${index}`}
            aria-controls={`demo-panel-${index}`}
            aria-selected={selected === tab}
            tabIndex={selected === tab ? 0 : -1}
            className="h-8 flex-1 rounded-md aria-selected:bg-white aria-selected:shadow-xs"
            onClick={() => selectTab(tab)}
            onKeyDown={(event) => {
              if (event.key === "Home") selectTab(tabs[0], true);
              else if (event.key === "End") selectTab(tabs[1], true);
              else if (event.key === "ArrowLeft" || event.key === "ArrowRight") selectTab(tabs[1 - index], true);
              else return;
              event.preventDefault();
            }}
          >
            {tab}
          </Button>
        ))}
      </div>
      <div className="min-h-55 py-2.5">
        <section id="demo-panel-0" role="tabpanel" aria-labelledby="demo-tab-0" tabIndex={0} hidden={selected !== "Transcript"} className="space-y-2">
          <TranscriptEntry speaker="Remote participant" time="12:42">
            How would you explain the difference between a process and a thread?
          </TranscriptEntry>
          <TranscriptEntry speaker="Local participant" time="12:43">
            A process has its own memory. Threads share memory within a process.
          </TranscriptEntry>
        </section>
        <section id="demo-panel-1" role="tabpanel" aria-labelledby="demo-tab-1" tabIndex={0} hidden={selected !== "AI answer"} className="rounded-lg bg-surface p-2.5">
          <p className="font-medium">Suggested answer</p>
          <p className="mt-1">A process owns its address space. Threads share the process’s memory, which makes communication cheaper but requires synchronization.</p>
          <p className="mt-3 text-muted-foreground">Workspace context</p>
          <p>systems-notes.md</p>
        </section>
      </div>
      <Button type="button" className="w-full justify-between rounded-lg" onClick={() => selectTab(selected === "Transcript" ? "AI answer" : "Transcript", true)}>
        {selected === "Transcript" ? "Show sample answer" : "Back to transcript"} <ArrowUpRight aria-hidden="true" />
      </Button>
    </div>
  );
}

function TranscriptEntry({ speaker, time, children }: { speaker: string; time: string; children: React.ReactNode }) {
  return (
    <div className="rounded-lg bg-surface p-2.5">
      <div className="flex justify-between gap-2">
        <span className="font-medium">{speaker}</span>
        <time className="text-muted-foreground">{time}</time>
      </div>
      <p className="mt-1">{children}</p>
    </div>
  );
}
