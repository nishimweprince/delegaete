import { ChevronLeft, Ellipsis, Wifi } from "lucide-react";
import { cn } from "cn";

// iPhone 17 Pro in silver. The body is 71.9 × 150 mm around a 402 × 874 pt
// screen, drawn here at 260px wide (0.6px per point).
const sideButtons = [
  { name: "action", className: "-left-0.5 top-[18.5%] h-[4.5%]" },
  { name: "volume up", className: "-left-0.5 top-[26%] h-[7.5%]" },
  { name: "volume down", className: "-left-0.5 top-[35%] h-[7.5%]" },
  { name: "side", className: "-right-0.5 top-[29%] h-[12%]" },
];

export function IPhone({ address, children }: { address: string; children: React.ReactNode }) {
  return (
    <div className="relative aspect-[71.9/150] w-[260px]">
      {sideButtons.map(({ name, className }) => (
        <span key={name} aria-hidden="true" className={cn("absolute w-1 rounded-[1px] bg-linear-to-b from-[#a9abb0] via-[#d5d6d9] to-[#a9abb0]", className)} />
      ))}
      <div className="absolute inset-0 rounded-[47px] bg-linear-to-br from-[#eeeef0] via-[#c3c5c9] to-[#e3e4e6] p-1 shadow-[inset_0_0_0_1px_#a4a6ab,inset_0_0_2px_1px_#fff]">
        {/* Camera Control sits flush with the frame. */}
        <span aria-hidden="true" className="absolute right-0 top-[60%] h-[10%] w-[3px] rounded-l-full bg-[#8f9196]" />
        <div className="h-full rounded-[43px] bg-black p-[5.5px]">
          <div className="relative flex h-full flex-col overflow-hidden rounded-[37px] bg-white leading-normal">
            <div aria-hidden="true" className="relative flex h-9 shrink-0 items-center justify-between pt-1 pr-5 pl-8 text-[10px] font-semibold">
              9:41
              <span className="absolute top-2 left-1/2 flex h-[22px] w-[75px] -translate-x-1/2 items-center justify-end rounded-full bg-black pr-[7px]">
                <span className="size-2 rounded-full bg-[radial-gradient(circle_at_40%_40%,#2b3a63,#0b0d16_65%)]" />
              </span>
              <span className="flex items-center gap-[3px]">
                <span className="flex items-end gap-px">
                  {[3, 4.5, 6, 7.5].map((height) => <span key={height} style={{ height }} className="w-[2px] rounded-[0.5px] bg-black" />)}
                </span>
                <Wifi className="size-[11px]" strokeWidth={3} />
                <svg viewBox="0 0 27 13" className="h-[7.5px]">
                  <rect x="0.5" y="0.5" width="23" height="12" rx="3.8" className="fill-none stroke-black/40" />
                  <rect x="2" y="2" width="20" height="9" rx="2.5" />
                  <path d="M25 4.5v4c.8-.3 1.4-1.1 1.4-2s-.6-1.7-1.4-2Z" className="fill-black/45" />
                </svg>
              </span>
            </div>
            <div className="flex min-h-0 flex-1 flex-col px-4 pt-3">{children}</div>
            {/* Safari's compact toolbar. */}
            <div aria-hidden="true" className="flex shrink-0 items-center gap-1.5 px-3 pt-3 text-[10px]">
              <span className="grid size-7 place-items-center rounded-full border border-border"><ChevronLeft className="size-3.5" /></span>
              <span className="grid h-7 flex-1 place-items-center rounded-full border border-border">{address}</span>
              <span className="grid size-7 place-items-center rounded-full border border-border"><Ellipsis className="size-3.5" /></span>
            </div>
            <span aria-hidden="true" className="mx-auto mt-2.5 mb-[5px] h-[3px] w-[84px] shrink-0 rounded-full bg-black" />
          </div>
        </div>
      </div>
    </div>
  );
}
