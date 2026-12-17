import { useState } from "react";
import Markdown from "react-markdown";
import rehypeHighlight from "rehype-highlight";
import remarkGfm from "remark-gfm";
import { Button } from "./Button";

export function Answer({ text }: { text: string }) {
  const [message, setMessage] = useState("");
  return <>
    <Markdown skipHtml remarkPlugins={[remarkGfm]} rehypePlugins={[rehypeHighlight]} components={{
      img: () => null,
      a: ({ children }) => <span>{children}</span>,
      pre: ({ children }) => <div className="code-block"><pre>{children}</pre><Button variant="plain" onClick={async (event) => {
        const code = event.currentTarget.parentElement?.querySelector("pre")?.textContent ?? "";
        try {
          await navigator.clipboard.writeText(code);
          setMessage("Code copied.");
        } catch {
          setMessage("Select the code to copy it.");
        }
      }}>Copy code</Button></div>,
    }}>{text}</Markdown>
    <span className="sr-only" role="status">{message}</span>
  </>;
}
