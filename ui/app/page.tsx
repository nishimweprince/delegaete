import { SessionDemo } from "@/components/session-demo";
import { Button } from "@/components/ui/button";

const repository = "https://github.com/nishimweprince/delegaete";

const features = [
  { title: "Two tracks, one transcript", description: "Your microphone and the call are transcribed separately, on your Mac or in the cloud, so it’s always clear who said what." },
  { title: "Answers from your material", description: "Delegaete draws on your notes, résumé, and the screenshots you select. Ask when you need help, or have answers appear automatically." },
  { title: "Your phone as a second screen", description: "Scan a QR code to follow the session and ask questions in your phone’s browser." },
  { title: "History that stays on your Mac", description: "Go back over transcripts, answers, and attachments. Delete a session whenever you choose." },
];

const buildCommands = [
  "scripts/bootstrap.sh",
  "scripts/build.sh",
  "open .build/macos/Build/Products/Debug/Delegaete.app",
];

export default function Home() {
  return (
    <>
      <header id="top" className="shell flex min-h-20 items-center justify-between gap-4">
        <a href="#top" className="flex items-center gap-2.5 text-lg font-medium">
          <BrandMark />
          Delegaete
        </a>
        <nav aria-label="Main navigation" className="flex items-center gap-5 sm:gap-8">
          <a href="#demo" className="underline-offset-4 hover:underline max-sm:hidden">Sample session</a>
          <a href="#features" className="underline-offset-4 hover:underline">Features</a>
          <Button asChild variant="outline"><a href="#setup">Get started</a></Button>
        </nav>
      </header>
      <main className="shell">
        <section aria-labelledby="headline" className="pt-10 pb-14 sm:pt-14 sm:pb-16">
          <h1 id="headline" className="max-w-[14ch] text-[clamp(2.75rem,7.5vw,5.5rem)] leading-[0.98] font-medium tracking-[-0.045em] text-balance">
            Your notes, ready when the question comes.
          </h1>
          <div className="mt-8 flex flex-wrap items-end justify-between gap-x-16 gap-y-7">
            <p className="max-w-[46ch] text-lg text-pretty text-muted-foreground">
              Delegaete is an open-source Mac app for interview practice, and for interviews that permit AI assistance. It follows the conversation and finds answers in your own material.
            </p>
            <div className="flex flex-wrap gap-2.5">
              <Button asChild size="lg"><a href="#setup">Get started</a></Button>
              <Button asChild size="lg" variant="outline"><a href={repository}>View source</a></Button>
            </div>
          </div>
        </section>

        <section id="demo" aria-label="Sample session" className="scroll-mt-8">
          <SessionDemo />
        </section>

        <section id="features" aria-labelledby="features-title" className="scroll-mt-8 pt-28 sm:pt-36">
          <h2 id="features-title" className="section-title max-w-[20ch]">Everything from the interview, in one place</h2>
          <div className="mt-12 grid gap-x-16 gap-y-10 sm:grid-cols-2 lg:gap-x-28">
            {features.map(({ title, description }) => (
              <article key={title}>
                <h3 className="text-xl font-medium tracking-tight">{title}</h3>
                <p className="mt-2 max-w-[46ch] text-pretty text-muted-foreground">{description}</p>
              </article>
            ))}
          </div>
        </section>

        <section id="setup" aria-labelledby="setup-title" className="grid scroll-mt-8 gap-x-16 gap-y-8 pt-28 pb-24 sm:pt-36 md:grid-cols-2 lg:gap-x-28">
          <div>
            <h2 id="setup-title" className="section-title">Build it on your Mac</h2>
            <p className="mt-4 max-w-[46ch] text-pretty text-muted-foreground">
              You’ll need Apple Silicon, macOS 15.5 or later, and Xcode. The guide covers the remaining tools, choosing a workspace, and pairing your phone.
            </p>
            <Button asChild size="lg" className="mt-6"><a href={`${repository}#build-from-source`}>Read the build guide</a></Button>
          </div>
          <pre tabIndex={0} aria-label="Build commands" className="min-w-0 self-start overflow-x-auto rounded-md border border-border p-5 font-mono text-sm leading-8">
            <code>{buildCommands.join("\n")}</code>
          </pre>
        </section>
      </main>
      <footer className="border-t border-border">
        <div className="shell flex flex-wrap justify-between gap-x-6 gap-y-2 py-8 text-sm text-muted-foreground">
          <p>Delegaete is open source, for Macs with Apple Silicon.</p>
          <a href={repository} className="underline-offset-4 hover:text-foreground hover:underline">GitHub</a>
        </div>
      </footer>
    </>
  );
}

function BrandMark() {
  return (
    <svg aria-hidden="true" viewBox="0 0 24 24" className="size-6">
      <path d="M3 9v6M9 4v16" className="stroke-foreground" strokeWidth="3.5" strokeLinecap="round" />
      <path d="M15 7v10M21 10v4" className="stroke-microphone" strokeWidth="3.5" strokeLinecap="round" />
    </svg>
  );
}
