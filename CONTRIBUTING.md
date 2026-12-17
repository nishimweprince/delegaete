# Contributing

Delegaete is a macOS app with a browser companion for authorized interview and practice sessions. Contributions can cover the Mac app, companion, shared contracts, synthetic fixtures, and release verification.

## Set up a development checkout

On Apple Silicon, use macOS 15.5 or later, Xcode, Node, pnpm 12.21.0, and CMake. Fork and clone the repository, then run these commands from the root. The build script can also produce an ad hoc development app with Command Line Tools.

```sh
scripts/bootstrap.sh
scripts/build.sh
open .build/macos/Build/Products/Debug/Delegaete.app
```

Use `examples/workspaces/software-engineer` as the sample workspace. Start with a manual-only session for typed-question testing. For local answer generation, install uv and run `scripts/setup-mlx.sh`. For capture checks, download the transcription models in Prepare and use synthetic dialogue with consenting participants.

## Find the code

| Area | Location |
| --- | --- |
| Mac UI and app integration | `apps/macos/Delegaete/App/` |
| Browser UI, state, and transport | `apps/companion/src/` |
| Session, storage, transcription, and providers | `packages/DelegaeteKit/Sources/` |
| HTTP and WebSocket contracts | `contracts/` |
| Synthetic audio, browser, and provider fixtures | `fixtures/` |

Edit `contracts/websocket/v1.schema.json` before running `pnpm --dir apps/companion contracts`, and commit the generated TypeScript with the schema. When changing `apps/macos/project.yml`, regenerate the checked-in project with XcodeGen 2.44.1.

## Verify and submit a change

Run the checks affected by the change locally on demand. With full Xcode selected, the standard suites are:

```sh
swift test --package-path packages/DelegaeteKit --disable-xctest
pnpm --dir apps/companion test
```

For browser changes, use the Chrome smoke fixture. For capture, pairing, performance, and signed release changes, follow the relevant verification procedure. [Local verification commands](docs/releasing/verification.md#local-development-checks) · [Browser smoke test](docs/releasing/verification.md#companion-browser-smoke-test) · [Timing benchmarks](docs/performance/benchmark.md)

Open a pull request with a short description of the user-visible change, how to reproduce it, the local checks you ran, and any remaining verification. For device reports, include the Mac model and OS, phone model and browser version, network type, and tested commit or app checksum. Reports from physical phones over Wi-Fi or hotspot and timing results from an M1 Mac with 8 GB RAM help close V1 release checks. [Signed-device procedure](docs/releasing/verification.md#signed-device-run)

Keep real transcripts, screenshots, audio, and provider credentials outside the repository and PRs. Use synthetic fixtures and follow the private reporting route for security issues. [Security reporting](SECURITY.md) · [Data handling](docs/privacy/data-handling.md)
