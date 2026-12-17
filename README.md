# Delegaete

Delegaete is a native Apple Silicon Mac app for interview practice, preparation, accessibility, and interviews that permit AI assistance. It transcribes authorized sources on the Mac and can share the current session with a paired phone on the same network.

## Build from source

Use Apple Silicon, macOS 15.5 or later, full Xcode, Node, pnpm 12.21, and CMake.

```sh
scripts/bootstrap.sh
scripts/build.sh
open .build/macos/Build/Products/Debug/Delegaete.app
```

Choose the sample workspace in examples/workspaces/software-engineer. Set a provider key on the Mac and download the verified models for local transcription. Select and authorize the capture sources, then confirm consent and start a session. Manual-only sessions support typed questions without capture.

Use the pairing panel to enable LAN sharing. Install the Mac’s public CA using a user-controlled transfer, scan the QR, and confirm the matching code. The packaged app embeds the companion and requires no Node runtime.

- [Technical specification](docs/technical-specifications.md)
- [Release verification](docs/releasing/verification.md)
- [Data handling](docs/privacy/data-handling.md)
