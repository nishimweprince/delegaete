import type { Metadata } from "next";
import "@fontsource-variable/google-sans";
import "./globals.css";

export const metadata: Metadata = {
  title: "Delegaete — Interview workspace for Mac",
  description: "Follow the conversation live, get answers grounded in your workspace, and keep everything in view on your phone.",
};

export default function RootLayout({ children }: Readonly<{ children: React.ReactNode }>) {
  return (
    <html lang="en">
      <body>{children}</body>
    </html>
  );
}
