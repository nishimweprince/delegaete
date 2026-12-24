import type { Metadata } from "next";
import "@fontsource-variable/google-sans";
import "./globals.css";

export const metadata: Metadata = {
  title: "Delegaete, an interview workspace for Mac",
  description: "An open-source Mac app that follows your interview and finds answers in your own notes, with a live view on your phone.",
};

export default function RootLayout({ children }: Readonly<{ children: React.ReactNode }>) {
  return (
    <html lang="en">
      <body>{children}</body>
    </html>
  );
}
