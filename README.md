# Delegaete

Delegaete is a native Apple Silicon Mac app for interview practice, preparation, accessibility, and interviews that permit AI assistance. It transcribes authorized sources on the Mac and can share the current session with a paired phone on the same network.

## Build from source

Use Apple Silicon, macOS 15.5 or later, full Xcode, Node, pnpm 12.21, and CMake.

```sh
scripts/bootstrap.sh
scripts/build.sh
open .build/macos/Build/Products/Debug/Delegaete.app
```

Choose the sample workspace in `examples/workspaces/software-engineer`. Download the verified models for local transcription, select your capture sources, and confirm consent before starting. Manual-only sessions support typed questions without capture.

With no answer provider API key, Delegaete uses MLX with Qwen2.5 1.5B Instruct (4-bit). Install uv and run `scripts/setup-mlx.sh` once from the source checkout. Setup downloads the runtime and weights. Afterward, the Mac can generate and stream answers offline, including replies to paired phones. Screenshots contribute extracted text. Saving a compatible provider key in Prepare selects the workspace's configured provider for the next session. [uv install instructions](https://docs.astral.sh/uv/getting-started/installation/) · [MLX LM](https://github.com/ml-explore/mlx-lm) · [Model card](https://huggingface.co/mlx-community/Qwen2.5-1.5B-Instruct-4bit)

Use the pairing panel to enable LAN sharing. Install the Mac’s public CA using a user-controlled transfer, scan the QR, and confirm the matching code. The packaged app embeds the companion and requires no Node runtime.

- [Web overview and Vercel setup](ui/README.md)
- [Technical specification](docs/technical-specifications.md)
- [Contributing](CONTRIBUTING.md)
- [On-demand local verification and release checks](docs/releasing/verification.md)
- [Data handling](docs/privacy/data-handling.md)
