import { PhonePreview } from "@/components/phone-preview";
import { Button } from "@/components/ui/button";
import { Archive, ArrowUpRight, AudioLines, Smartphone, Sparkles } from "lucide-react";

const features = [
  { icon: AudioLines, title: "Live transcription", description: "Follow separate microphone and call audio tracks with on-device or cloud transcription." },
  { icon: Sparkles, title: "Context-aware answers", description: "Ask on demand or generate automatically using your notes, résumé, and selected screenshots." },
  { icon: Smartphone, title: "Phone companion", description: "Pair with a QR code to follow the session and ask questions in your phone’s browser." },
  { icon: Archive, title: "Local history", description: "Review transcripts, answers, and attachments on your Mac. Delete sessions whenever you choose." },
];

export default function Home() {
  return (
    <>
      <header id="top" className="border-b border-border">
        <div className="shell flex min-h-16 items-center justify-between gap-3">
          <a href="#top" className="flex items-center gap-2.5 text-base">
            <span className="grid size-8 place-items-center rounded-[9px] bg-primary text-primary-foreground">
              <AudioLines aria-hidden="true" className="size-4" />
            </span>
            Delegaete
          </a>
          <nav aria-label="Main navigation" className="flex items-center gap-4 sm:gap-7">
            <a href="#features" className="hover:underline underline-offset-4">Features</a>
            <a href="#demo" className="hover:underline underline-offset-4">Live demo</a>
            <Button asChild variant="outline" className="hidden sm:inline-flex">
              <a href="#setup">Get started <ArrowUpRight aria-hidden="true" /></a>
            </Button>
          </nav>
        </div>
      </header>
      <main className="shell">
        <section aria-labelledby="headline" className="grid items-center gap-8 py-9 sm:py-12 md:grid-cols-2 md:gap-12 lg:gap-20">
          <div>
            <p className="mb-3 flex items-center gap-2 text-primary">
              <span className="size-2 rounded-full bg-[#548260]" aria-hidden="true" />
              Interview workspace for Mac
            </p>
            <h1 id="headline" className="text-[26px] leading-tight font-medium tracking-tight">Your interview, in focus.</h1>
            <p className="mt-3 max-w-sm text-muted-foreground">Follow the conversation live, get answers grounded in your workspace, and keep everything in view on your phone.</p>
            <div className="mt-5 flex flex-wrap gap-2">
              <Button asChild><a href="#demo">Try the live demo <ArrowUpRight aria-hidden="true" /></a></Button>
              <Button asChild variant="outline"><a href="#features">Explore features</a></Button>
            </div>
            <p className="mt-4 text-muted-foreground">Open source <span className="mx-1.5" aria-hidden="true">·</span> Apple Silicon</p>
          </div>
          <figure id="demo" className="min-w-0 scroll-mt-5" aria-labelledby="demo-caption">
            <div className="preview-stage grid place-items-center rounded-[24px] border border-border p-5 sm:p-6">
              <PhonePreview />
            </div>
            <figcaption id="demo-caption" className="mt-2 text-center text-muted-foreground">Interactive preview of the mobile companion</figcaption>
          </figure>
        </section>
        <section id="features" aria-labelledby="features-title" className="border-t border-border py-8">
          <h2 id="features-title" className="text-xl font-medium tracking-tight">From conversation to context</h2>
          <div className="mt-5 grid grid-cols-2 gap-y-6 md:grid-cols-4">
            {features.map(({ icon: Icon, title, description }) => (
              <article key={title} className="border-border pr-3 even:border-l even:pl-4 md:border-l md:px-4 md:first:border-l-0 md:first:pl-0">
                <span className="grid size-8 place-items-center rounded-lg bg-accent text-accent-foreground"><Icon aria-hidden="true" className="size-4" /></span>
                <h3 className="mt-2 text-base font-medium">{title}</h3>
                <p className="mt-1 text-muted-foreground">{description}</p>
              </article>
            ))}
          </div>
        </section>
        <section id="setup" aria-labelledby="setup-title" className="flex flex-wrap items-center justify-between gap-4 rounded-2xl bg-accent p-5 sm:px-6">
          <div>
            <h2 id="setup-title" className="text-xl font-medium tracking-tight">Start on your Mac</h2>
            <p className="mt-1 text-muted-foreground">Open the build guide to set up Delegaete, choose a workspace, and pair your phone.</p>
          </div>
          <Button asChild variant="outline">
            <a href="https://github.com/nishimweprince/delegaete#build-from-source">Read the build guide <ArrowUpRight aria-hidden="true" /></a>
          </Button>
        </section>
      </main>
      <footer className="shell flex flex-wrap justify-between gap-x-3 gap-y-1 py-5 text-muted-foreground">
        <a href="#top" className="hover:underline underline-offset-4">Delegaete</a><span>Open source for Apple Silicon</span>
      </footer>
    </>
  );
}
