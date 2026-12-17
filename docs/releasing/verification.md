# Release verification

Run verification on demand from an Apple Silicon Mac. Use full Xcode for signed builds and a clean supported Mac for installation checks.

| Milestone | Required acceptance evidence |
| --- | --- |
| Platform spike | Signed screenshot and hotkey tests, permitted call-app filtering and separate tracks, and pairing on physical phones. |
| Live transcript | Dual-track fixture and live runs with stable labels, permission changes, input reroutes, gaps and fallback. |
| Context and generation | Scoped retrieval, both live provider smoke tests, automatic deduplication, preemption, cancel, and confirmed image or OCR handoff. |
| Companion and persistence | Safari and Chrome over peer-reachable Wi-Fi and hotspot, replay, revocation, interrupted launch, migration, and deletion. |
| Release | Device matrix, accessibility, performance and 60-minute soak, license audit, signing, notarization, and clean-Mac installation. |

Record supported OS, browser, phone, and network combinations with the tested app checksum. Verify Keychain access from the signed app before and after an update. Track device, live provider, and signing checks as pending until they run. Review the resolved Swift and npm licenses, bundled font, and native inference library. Model weights in LocalModels.swift are acquired separately from pinned revisions.

## Local development checks

From the repository root with full Xcode selected, run the tests, build the app, and check the generated wire types.

```sh
scripts/bootstrap.sh
pnpm --dir apps/companion test
swift test --package-path packages/DelegaeteKit --disable-xctest
scripts/build.sh
git diff --exit-code -- apps/companion/src/transport/wire.generated.ts
```

## Local release packaging

Use a clean checkout of the release commit. Install the Developer ID Application identity in Keychain and store notarization credentials in a `notarytool` Keychain profile on the release Mac. Set `DELEGAETE_SIGN_IDENTITY`, `DELEGAETE_TEAM_ID`, and `DELEGAETE_NOTARY_PROFILE` for `scripts/package.sh`. Set `DELEGAETE_PROVISIONING_PROFILE` to a local provisioning profile path when the signing setup requires one.

```sh
scripts/package.sh
scripts/verify-release.sh artifacts/Delegaete-arm64.dmg
```

Packaging runs the verification script after stapling. Run the script separately whenever you need to check an existing DMG for its ticket, signature, Gatekeeper assessment, architecture, and embedded resources. Publish the verified DMG, checksum, tagged source, and release notes manually. [Delegaete repository](https://github.com/nishimweprince/delegaete)

Run `scripts/package.sh --source-only` to produce the committed source archive and `artifacts/source-manifest.json` on a development Mac. This mode needs Git and Python 3. Both manifests identify the archived commit and record SHA-256 checksums for the source archive, lockfiles, and model setup inputs. The signed packaging command adds the verified DMG checksum and Xcode version to `artifacts/release-manifest.json`.

Resource preparation collects the notices for installed dependencies. Six pinned Radix npm packages omit their license file, so the collector uses the checksum-verified copy shipped with Radix Tabs. That copy matches the upstream license at the omitted packages’ published Git revision. Resource preparation reports any installed npm package whose license text is still missing. [Pinned Radix Primitives license](https://github.com/radix-ui/primitives/blob/fcef0668a5c827e5a4baac405474d75680f9a4eb/LICENSE)

## Development host checks

On a host with only Command Line Tools, `swift test` cannot find the Swift Testing module or macro plugin. Pass the toolchain locations explicitly:

```sh
CLT=/Library/Developer/CommandLineTools
swift test --package-path packages/DelegaeteKit --disable-xctest \
  -Xswiftc -F -Xswiftc "$CLT/Library/Developer/Frameworks" \
  -Xswiftc -plugin-path -Xswiftc "$CLT/usr/lib/swift/host/plugins/testing" \
  -Xlinker -rpath -Xlinker "$CLT/Library/Developer/Frameworks"
```

The most recent development-host run, on the working tree with the screenshot approval changes applied on top of `ded1a73`, passed 33 Swift tests and 7 companion tests. The generated wire types matched the checked-in file. `scripts/build.sh` produced an ad hoc arm64 bundle that passes `codesign --verify --deep --strict` and stays running when launched with `--ui-testing` against a temporary store. The Chrome 159 smoke fixture, including the axe checks, passed. `artifacts/source-manifest.json` still identifies `ded1a73` because the source archive is built from the committed `HEAD`. Regenerate it after those working-tree changes are committed.

The available arm64 host uses Command Line Tools. The build script can create an ad hoc development bundle for local launch checks in this environment. Developer ID signing, notarization, Xcode UI tests, physical phone trust and hotspot checks, live provider smoke tests, and the reference-hardware benchmark require the corresponding external prerequisites.

The development host built the companion and native bridge, passed the Swift and companion test suites, and launched an ad hoc arm64 app into an isolated SQLite store. Silero and Whisper detected and transcribed both synthetic tracks. The signed release, phone, live service, and reference performance checks remain pending. The loopback test uses an ephemeral CA to verify real HTTPS cookie pairing, Origin rejection, a WSS snapshot, live gap delivery, and socket closure on revocation. Browser and Swift tests verify that a canonical snapshot retains recorded gaps. The provider fixtures verify OpenAI request serialization with storage disabled, image bytes in both adapters, and OpenAI-compatible streaming over loopback HTTP. They also cover model discovery, throttling, redirect rejection, manual preemption, and cancellation that preserves visible text. A disposable SQLite database with a fixed page limit verifies that an exhausted write emits a storage error, leaves the failed transcript uncommitted, and fences later capture callbacks. The user can close the session after storage becomes available.

The Mac live transcript and saved history display each capture gap with its source and time interval. The session regression test checks that the gap keeps its identity across an event, a canonical snapshot after replay rollover, and a history query after reopening the database. It also checks that querying a different session excludes the gap.

The MLX worker fixtures simulate a stall before the first text and a stall after partial output. Both cases terminate the worker and return a retryable timeout. Partial text remains available to the session coordinator.

Open Settings › Developer to change the first-text and inactivity budgets for new sessions. Hosted and MLX generation both default to 10 seconds for first text and 60 seconds of inactivity after the first text. The loopback provider fixture checks that a shorter first-text budget produces a retryable timeout and that the HTTP request allows a longer configured inactivity budget.

The crash fixture kills a separate SQLite writer with a committed answer checkpoint in the WAL and a second update still in an open transaction. Launch recovery restores the checkpoint in history, marks the session and answer as interrupted, disables automation, and discards the open transaction. The deletion fixture reopens a store with a pending deletion and verifies that launch recovery removes both the hidden database records and managed attachment files.

The database upgrade fixture uses the original V1 schema and migration marker. The current store opens it, runs launch recovery, reads the completed session, transcript, gap, answer, and source label, then saves a new session alongside the old one. This covers development database compatibility. The packaged update and signed Keychain checks still need release hardware.

Attachment fixtures block creation of the session folder and reject the database insert after both files are written. They verify that neither failure leaves a review record, that a rejected insert removes both files, and that a retry succeeds. A separate startup fixture checks that recovery marks a screenshot with a missing preview, removes an orphan file, and preserves a complete screenshot.

The screenshot approval fixture verifies that a rejected request rolls back approval, and that a busy request cannot change an accepted OCR-only screenshot to image mode. Retry Last Ask sends the previous question without screenshots and leaves the current selection available for a new manual ask.

The attachment deletion fixture opens a new session before removing a screenshot from history. It verifies that the saved screenshot and preview are removed from their original session and that the live session's files are preserved. In the Mac History view, verify that repeated clicks on Load Earlier Transcript do not duplicate rows and that switching sessions during a load displays only the selected session.

The hybrid transcription fixtures cover startup without a Deepgram key and a remote-track cloud disconnect. They verify the new local epoch and recorded gap interval, rejection of stale cloud results, and continued cloud transcription on the microphone track. The cloud-only fixture checks that the configuration still requires a cloud engine.

The pairing expiry fixture advances a monotonic clock across the invitation, approved ticket, and grant deadlines. It checks that grant expiry invalidates the cookie and closes registered sockets. The live socket timer uses the same deadline as grant validation, so a wall-clock adjustment cannot shorten or extend the authorization window.

The citation fixture checks that terminal answers remove unselected source IDs and preserve the cited filenames and section labels across replay, snapshot, and a database reopen. The Chrome fixture verifies that the companion renders those labels as text.

## Pending acceptance checks

These checks have no evidence yet. Each needs the prerequisite listed, so V1 release acceptance remains open until they run.

| Check | Prerequisite |
| --- | --- |
| Xcode UI tests, signed hotkey and screenshot tests | Full Xcode selected |
| Developer ID signing, notarization, stapling, Gatekeeper assessment | Developer ID Application identity and a `notarytool` Keychain profile |
| Keychain access before and after an update, permission prompts of the signed app | Signed build on a clean supported Mac |
| Trust, QR pairing, replay and revocation on iOS Safari and Android Chrome, over shared Wi-Fi and a peer-reachable hotspot | Physical phones and networks |
| Call-app filtering with real browser and native call clients | Authorized live call on the target macOS |
| Deepgram, OpenAI and OpenAI-compatible smoke tests | Separately administered provider keys |
| Warm cloud p50 and p95 latency, local STT finalization p95, 60-minute soak, manual assistive-technology review | M1 Mac with 8 GB RAM and both audio sources active |
| Clean-Mac installation of the notarized DMG | Clean reference Mac |

## Signed device run

Use an explicitly authorized call with synthetic dialogue. Start with microphone and screen-recording permissions unset. Record the prompt and denial behavior, then grant access and confirm that local and remote utterances appear on the intended tracks. Verify that other applications do not appear in the remote track. Change the audio input and briefly interrupt it. Record the gap, revised source health, and correct label. Take a full-display screenshot using the configured hotkey and confirm that its review state precedes submission. Verify that cancelling review leaves the attachment out of the model request.

Close the selected call app during a two-track session and verify that the microphone keeps recording and the Mac explains how to recover the call track. Pause, open Audio Sources, and select a replacement call app or turn off call audio. Verify that a typed question still works while paused. Resume capture and check that a disabled track shows off and a resumed track's pause gap ends at its first new audio frame.

Lock the Mac during capture and again during a resume. After unlock, verify that the recording indicator stays off and the session requires Resume. Repeat with sleep and wake. The Swift fixture verifies that repeated system pause requests publish one pause, keep typed questions available, and preserve the paused state until an explicit transition.

For each phone and network combination, install the exported public CA on the phone using a user-controlled transfer. Compare its SHA-256 fingerprint before trusting it. Open the QR link, compare the approval code on the Mac and phone, and approve the browser. Confirm a denied or revoked browser cannot read the transcript. Issue the same ask before and after a disconnect and inspect history for a single answer. Repeat on shared Wi-Fi and a hotspot that permits peers to reach one another.

The local HTTPS loopback test disconnects before reading an acknowledgment, replays the committed answer after reconnect, and sends the same command ID again. The host returns the original generation ID with no duplicate answer. The Chrome fixture checks that the composer stays disabled during replay, retries the pending command once after readiness, and drops it if the authorized session changes. It also exercises malformed frames and a stalled handshake.

Run the provider checks with credentials configured on the Mac. Use separate sessions for cloud STT with fallback, local STT, OpenAI, and OpenAI-compatible generation. Use synthetic input for screenshot transmission. Record the provider and model, whether streaming and cancellation work, and the observed request outcome. Keep keys and transcripts out of the evidence report.

Before distribution, export timing results and document the reference hardware, device matrix, soak duration, accessibility observations, app checksum, and any failed cases. Run Gatekeeper assessment and install the notarized DMG on a clean supported Mac before publishing the tagged artifacts.

## Companion browser smoke test

Run this from the repository root with Google Chrome installed. Set `DELEGAETE_CHROME_PATH` to use a different Chrome executable.

```sh
pnpm --dir apps/companion build
npm install --prefix .build/companion-browser-check --no-audit --no-fund playwright@1.58.2 @axe-core/playwright@4.11.1
node fixtures/companion/chrome-smoke.mjs
```

The fixture uses a 375 × 667 emulated phone viewport and a synthetic session. It verifies history paging from a byte-limited snapshot, keyboard activation and focus after loading the last page, keyboard switching between tabs, and horizontal layout at the largest text size. It also runs axe checks tagged WCAG 2.0 A/AA and WCAG 2.1 AA in light and dark modes. Physical Safari and Chrome pairing and manual assistive-technology checks remain release gates.
