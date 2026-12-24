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
      <header id="top" className="shell flex min-h-14 items-center justify-between gap-4">
        <a href="#top" className="flex items-center gap-2 text-base font-medium">
          <BrandMark />
          Delegaete
        </a>
        <nav aria-label="Main navigation" className="flex items-center gap-5 text-[13px] sm:gap-6">
          <a href="#demo" className="underline-offset-4 hover:underline max-sm:hidden">Sample session</a>
          <a href="#features" className="underline-offset-4 hover:underline">Features</a>
          <Button asChild variant="outline"><a href="#setup">Get started</a></Button>
        </nav>
      </header>
      <main className="shell">
        <section aria-labelledby="headline" className="pt-10 pb-10 sm:pt-14 sm:pb-12">
          <h1 id="headline" className="text-[32px] leading-tight font-medium tracking-[-0.03em] text-balance">
            Your notes, ready when the question comes.
          </h1>
          <div className="mt-3">
            <p className="max-w-[60ch] text-pretty text-muted-foreground">
              Delegaete is an open-source Mac app for interview practice, and for interviews that permit AI assistance. It follows the conversation and finds answers in your own material.
            </p>
            <div className="mt-4 flex flex-wrap gap-2">
              <Button asChild><a href="#setup">Get started</a></Button>
              <Button asChild variant="outline"><a href={repository}>View source</a></Button>
            </div>
          </div>
        </section>

        <section id="demo" aria-label="Sample session" className="scroll-mt-8">
          <SessionDemo />
        </section>

        <section id="features" aria-labelledby="features-title" className="split scroll-mt-8 pt-16 sm:pt-20">
          <h2 id="features-title" className="heading max-w-[24ch]">Everything from the interview, in one place</h2>
          <div className="grid gap-x-10 gap-y-6 sm:grid-cols-2">
            {features.map(({ title, description }) => (
              <article key={title}>
                <h3 className="heading">{title}</h3>
                <p className="mt-1 max-w-[46ch] text-pretty text-muted-foreground">{description}</p>
              </article>
            ))}
          </div>
        </section>

        <section id="setup" aria-labelledby="setup-title" className="split scroll-mt-8 pt-16 pb-16 sm:pt-20">
          <h2 id="setup-title" className="heading">Build it on your Mac</h2>
          <div className="min-w-0">
            <p className="max-w-[60ch] text-pretty text-muted-foreground">
              You’ll need Apple Silicon, macOS 15.5 or later, and Xcode. The guide covers the remaining tools, choosing a workspace, and pairing your phone.
            </p>
            <pre tabIndex={0} aria-label="Build commands" className="mt-4 overflow-x-auto rounded-md border border-border px-4 py-3 font-mono text-sm leading-7">
              <code>{buildCommands.join("\n")}</code>
            </pre>
            <Button asChild className="mt-4"><a href={`${repository}#build-from-source`}>Read the build guide</a></Button>
          </div>
        </section>
      </main>
      <footer className="border-t border-border">
        <div className="shell flex flex-wrap justify-between gap-x-6 gap-y-2 py-5 text-muted-foreground">
          <p>Delegaete is open source, for Macs with Apple Silicon.</p>
          <a href={repository} className="underline-offset-4 hover:text-foreground hover:underline">GitHub</a>
        </div>
      </footer>
    </>
  );
}

function BrandMark() {
  return (
    <svg aria-hidden="true" viewBox="0 0 24 24" className="size-5">
      <path d="M3 9v6M9 4v16" className="stroke-foreground" strokeWidth="3.5" strokeLinecap="round" />
      <path d="M15 7v10M21 10v4" className="stroke-microphone" strokeWidth="3.5" strokeLinecap="round" />
    </svg>
  );
}
