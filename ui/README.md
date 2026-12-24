# Delegaete web UI

The public overview and interactive sample session live in this Next.js app.

## Local development

Run these commands in `ui` with Node.js 22 or newer and pnpm.

```sh
pnpm install --frozen-lockfile
pnpm dev
```

Run `pnpm build` to check the production build and `pnpm start` to serve it locally.

## Vercel

Import the GitHub repository into Vercel. Set the project’s Root Directory to `ui`, Framework Preset to Next.js, and Production Branch to `main`. Keep the repository’s build settings and the default output directory. The sample session runs in the browser and requires no environment variables.

Google Sans is bundled through Fontsource under the SIL Open Font License.
