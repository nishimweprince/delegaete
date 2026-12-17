import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Domain
import Persistence
import Session
import SwiftUI

struct MainView: View {
    @Bindable var model: AppModel
    @ViewState private var page = "Prepare"
    @ViewState private var providerKey = ""
    @ViewState private var cloudKey = ""
    @ViewState private var deleteSession = false
    @ViewState private var deleteProfile = false
    @ViewState private var resetTrust = false
    @ViewState private var audioRecoveryPresented = false
    @ViewState private var profileFilter = ""
    @ViewState private var historyRange = "All dates"

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Delegaete").font(.title2.bold())
                Spacer()
                if let state = model.status?.state {
                    let captureSession = state == .active && model.status?.manualOnly == false
                    let recording = !model.storageUnavailable && captureSession && !model.capturingSources.isEmpty
                    let label = model.storageUnavailable ? "Storage unavailable" : captureSession ?
                        (recording ? "Capture active" : "Capture stopped") : state.rawValue.capitalized
                    Label(label, systemImage: recording ? "record.circle.fill" : "circle")
                        .foregroundStyle(recording ? .red : .secondary)
                    Button("Stop Session", role: .destructive) { Task { await model.end() } }
                }
                Button("Pair a Phone") { model.pairingPresented = true }
            }.padding()
            Divider()
            TabView(selection: $page) {
                prepare.tabItem { Label("Prepare", systemImage: "slider.horizontal.3") }.tag("Prepare")
                live.tabItem { Label("Live Session", systemImage: "waveform") }.tag("Live Session")
                history.tabItem { Label("History", systemImage: "clock") }.tag("History")
            }.padding(.horizontal, 14).padding(.bottom, 12)
        }
        .sheet(isPresented: $model.pairingPresented) { pairing }
        .sheet(isPresented: $audioRecoveryPresented) {
            VStack(alignment: .leading, spacing: 12) {
                Form { audioSettings }.formStyle(.grouped)
                Text("Select the sources to use when you resume. You can keep the session paused and type questions without recording.")
                    .foregroundStyle(.secondary)
                Button("Done") { audioRecoveryPresented = false }.keyboardShortcut(.defaultAction)
            }.padding().frame(minWidth: 480, minHeight: 420)
        }
        .alert("Delegaete", isPresented: Binding(get: { model.errorText != nil },
                                                  set: { if !$0 { model.errorText = nil } })) {
            Button("OK") { model.errorText = nil }
        } message: { Text(model.errorText ?? "") }
        .onChange(of: model.status?.state) { _, state in
            if state == .active { page = "Live Session" }
        }
    }

    private var prepare: some View {
        Form {
            Section("Workspace") {
                Picker("Profile", selection: Binding(get: { model.profileID },
                                                      set: { value in Task { await model.useProfile(value) } })) {
                    Text("Choose a workspace").tag(nil as UUID?)
                    ForEach(model.profiles) { profile in Text(profile.name).tag(Optional(profile.id)) }
                }
                HStack {
                    Button("Add Workspace…") { Task { await model.chooseWorkspace() } }
                    Button("Reselect…") { Task { await model.chooseWorkspace(replacing: model.profileID) } }
                        .disabled(model.profileID == nil)
                    Button("Reload") { Task { await model.useProfile(model.profileID) } }.disabled(model.profileID == nil)
                    Button("Remove Profile", role: .destructive) { deleteProfile = true }.disabled(model.profileID == nil)
                }
                if let index = model.indexSummary {
                    Text("\(index.indexed) indexed files · Revision \(index.revision)").foregroundStyle(.secondary)
                    ForEach(index.skipped.keys.sorted(), id: \.self) { path in
                        LabeledContent(path, value: index.skipped[path] ?? "")
                    }
                }
            }
            Section("Audio") {
                audioSettings
            }
            if let effective = model.effective {
                Section("Transcription and Model") {
                    LabeledContent("Transcription", value: effective.configuration.stt.mode.rawValue.replacingOccurrences(of: "_", with: " "))
                    HStack {
                        Text(model.localModelsReady ? "Local models verified" : "Local models required for on-device transcription")
                        Button(model.modelDownloadInProgress ? "Downloading…" : "Download and Verify") {
                            Task { await model.downloadModels() }
                        }.disabled(model.modelDownloadInProgress)
                    }
                    if model.usesMLX {
                        LabeledContent("Answer engine", value: "On-device MLX")
                        LabeledContent("Answer model", value: "Qwen2.5 1.5B Instruct (4-bit)")
                        if !model.mlxInstalled {
                            HStack {
                                Text("Run scripts/setup-mlx.sh once to install the answer model.")
                                    .textSelection(.enabled)
                                Button("Check Installation") { model.refreshMLX() }
                            }
                        }
                    } else {
                        LabeledContent("Provider", value: effective.configuration.llm.adapter.rawValue)
                        LabeledContent("Profile model", value: effective.configuration.llm.model)
                        TextField("Model override", text: $model.selectedModelOverride)
                        HStack {
                            Button("Discover Models") { Task { await model.discoverModels() } }
                            if !model.modelList.isEmpty {
                                Menu("Choose Model") {
                                    ForEach(model.modelList, id: \.self) { id in Button(id) { model.selectedModelOverride = id } }
                                }
                            }
                        }
                    }
                    if effective.configuration.llm.adapter.rawValue == "openai" {
                        Link("OpenAI API data controls", destination: URL(string: "https://platform.openai.com/docs/guides/your-data")!)
                    }
                    if effective.configuration.llm.auth == .bearer { keyEntry(speech: false) }
                    if effective.configuration.stt.mode != .local {
                        if effective.configuration.stt.mode == .cloudWithLocalFallback && !model.deepgramKeySet {
                            Text("Without a Deepgram key, transcription starts on this Mac.").foregroundStyle(.secondary)
                        }
                        Link("Deepgram privacy policy", destination: URL(string: "https://deepgram.com/privacy")!)
                        keyEntry(speech: true)
                    }
                }
            }
            Section("Before You Start") {
                Toggle("Manual-only session", isOn: $model.manualOnly)
                Toggle("Enable automatic answers for this session", isOn: $model.automatic).disabled(model.manualOnly)
                Toggle("I have participant consent and authorization to use AI assistance in this session.", isOn: $model.consent)
                Button("Start Session") { Task { await model.start() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.consent || model.effective == nil || model.busy)
            }
        }.formStyle(.grouped)
            .disabled(model.status != nil || model.busy || model.suspendingForSystem)
            .confirmationDialog("Remove this workspace profile and its index?", isPresented: $deleteProfile) {
                Button("Remove Profile", role: .destructive) { Task { await model.removeProfile() } }
            }
    }

    private var audioSettings: some View {
        Group {
            Toggle("Capture microphone", isOn: $model.useMicrophone)
            Picker("Microphone", selection: $model.microphoneID) {
                Text("System default").tag(nil as UInt32?)
                ForEach(model.microphones) { mic in Text(mic.name).tag(Optional(mic.id)) }
            }.disabled(!model.useMicrophone || model.manualOnly)
            Toggle("Capture call audio", isOn: $model.useRemote)
            Picker("Call application", selection: $model.callBundleID) {
                Text("Select an app").tag(nil as String?)
                ForEach(model.captureSelection?.applications ?? []) { app in Text(app.name).tag(Optional(app.id)) }
            }.disabled(!model.useRemote || model.manualOnly)
            Picker("Display", selection: $model.displayID) {
                Text("Select a display").tag(nil as UInt32?)
                if model.captureSelection == nil, let id = model.displayID { Text("Main display").tag(Optional(id)) }
                ForEach(model.captureSelection?.displays ?? []) { display in
                    Text("\(display.width) × \(display.height) (\(display.id))").tag(Optional(display.id))
                }
            }
            LabeledContent("Microphone permission", value: model.microphonePermission ? "Granted" : "Required")
            LabeledContent("Screen and system audio permission", value: model.screenPermission ? "Granted" : "Required")
            HStack {
                Button("Request Microphone Access") { Task { await model.requestMicrophone() } }.disabled(model.microphonePermission)
                Button("Request Screen Access") { Task { await model.requestScreenRecording() } }.disabled(model.screenPermission)
                Button("Refresh Sources") { Task { await model.refreshCaptureChoices() } }
            }
        }
    }

    private func captureIssue(for source: AudioSource) -> String? {
        switch model.sourceHealthCodes[source] {
        case "capture_disabled": return nil
        case "microphone_permission", "microphone_permission_revoked":
            return "Microphone access is unavailable. Grant it in System Settings, then pause and resume capture."
        case "screen_permission", "screen_permission_revoked":
            return "Call audio access is unavailable. Grant Screen & System Audio Recording access, then pause and resume capture."
        case "select_call_app", "source_missing", "call_application_closed":
            return "Call audio is unavailable. Pause, open Audio Sources, and select the call app and display before resuming."
        default:
            let name = source == .local ? "Microphone" : "Call audio"
            return "\(name) stopped. Pause and open Audio Sources to check your selection before resuming."
        }
    }

    private func keyEntry(speech: Bool) -> some View {
        HStack {
            SecureField(speech ? "Deepgram key" : "Provider key", text: speech ? $cloudKey : $providerKey)
            Button("Save Key") {
                model.saveKey(speech ? cloudKey : providerKey, speech: speech)
                if speech { cloudKey = "" } else { providerKey = "" }
            }.disabled((speech ? cloudKey : providerKey).isEmpty)
            if speech ? model.deepgramKeySet : model.providerKeySet {
                Button("Remove Key", role: .destructive) { model.removeKey(speech: speech) }
            }
        }
    }

    private var live: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let session = model.status {
                HStack {
                    ForEach(AudioSource.allCases, id: \.self) { source in
                        Gauge(value: Double(min(1, (model.levels[source] ?? 0) * 4))) {
                            Text(source == .local ? "Microphone" : "Call")
                        } currentValueLabel: {
                            Text(model.sourceHealthCodes[source] == "capture_disabled" ? "off" :
                                session.sources[source.rawValue]?.rawValue ?? "off")
                        }.gaugeStyle(.linearCapacity)
                    }
                    Spacer()
                    if session.state == .paused {
                        if !session.manualOnly {
                            Button("Audio Sources…") { audioRecoveryPresented = true }.disabled(model.busy)
                        }
                        Button("Resume") { Task { await model.resume() } }
                            .disabled(model.busy || model.suspendingForSystem || (!session.manualOnly && !model.useMicrophone && !model.useRemote))
                    }
                    else { Button("Pause") { Task { await model.pause() } }.disabled(session.state != .active) }
                    Toggle("Automatic answers", isOn: Binding(get: { session.autoEnabled },
                                                              set: { enabled in Task { await model.toggleAutomatic(enabled) } }))
                        .disabled(session.manualOnly || session.state != .active)
                }.disabled(model.storageUnavailable)
                if !session.manualOnly {
                    ForEach(AudioSource.allCases, id: \.self) { source in
                        if session.sources[source.rawValue] == .unavailable, let issue = captureIssue(for: source) {
                            Label(issue, systemImage: "exclamationmark.triangle").font(.callout)
                        }
                    }
                }
                HSplitView {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            Text("Transcript").font(.headline)
                            ForEach(model.segments) { transcriptRow($0, canAsk: true) }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding()
                    }.frame(minWidth: 250)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            Text(model.generationBackend == "mlx" ? "On-device Answers" : "Answers").font(.headline)
                            ForEach(model.answers, id: \.id) { answer in answerView(answer) }
                            if let active = model.activeAnswer {
                                Text(active.question ?? "Answer in progress").font(.headline)
                                Text(active.text.isEmpty ? "Waiting for the model…" : active.text).textSelection(.enabled)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding()
                    }.frame(minWidth: 250)
                }.background(.background, in: RoundedRectangle(cornerRadius: 8))
                attachmentQueue
                HStack {
                    TextField("Ask a question", text: $model.draft).onSubmit { Task { await model.askDraft() } }
                    Button("Send") { Task { await model.askDraft() } }.buttonStyle(.borderedProminent)
                        .disabled(model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Ask Latest Turn") { Task { await model.askLatest() } }
                    if model.activeAnswer != nil { Button("Cancel") { Task { await model.cancel() } } }
                    if let last = model.lastAsk, model.activeAnswer == nil {
                        Button(attachmentRetryLabel) { Task { await model.ask(last, includeSelectedScreenshots: false) } }
                    }
                }.disabled(model.storageUnavailable || (session.state != .active && session.state != .paused))
            } else {
                ContentUnavailableView("No Live Session", systemImage: "waveform", description: Text("Choose a workspace and start a session in Prepare."))
            }
        }.padding()
    }

    private var attachmentQueue: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Capture Full Display for Review") { Task { await model.captureSnapshot() } }.disabled(!model.canCaptureSnapshot)
            if !model.attachmentCards.isEmpty {
                Text("Selected screenshots or their extracted text will be sent to your model with the next manual ask.")
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView(.horizontal) {
                    HStack(alignment: .top) {
                        ForEach($model.attachmentCards) { $card in
                            VStack(alignment: .leading, spacing: 4) {
                                if let image = NSImage(data: card.preview) {
                                    Image(nsImage: image).resizable().scaledToFit().frame(width: 120, height: 64)
                                        .accessibilityLabel("Screenshot preview")
                                }
                                if card.reduced { Text("Compressed image").font(.caption).foregroundStyle(.secondary) }
                                Toggle("Attach to Next Ask", isOn: $card.selected)
                                Toggle("Send Extracted Text Only", isOn: $card.ocrOnly).disabled(!model.supportsImages)
                                DisclosureGroup("Extracted text") {
                                    Text(card.ocr.isEmpty ? "No text recognized" : card.ocr).textSelection(.enabled)
                                }.frame(maxWidth: 175)
                                Button("Delete Screenshot", role: .destructive) {
                                    guard let sessionId = model.status?.id else { return }
                                    Task { await model.removeAttachment(card.id, sessionId: sessionId) }
                                }
                            }.padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
        }
    }

    private var attachmentRetryLabel: String {
        model.attachmentCards.isEmpty ? "Retry Last Ask" : "Retry Last Ask Without Screenshots"
    }

    private var history: some View {
        HSplitView {
            VStack {
                Picker("Profile", selection: $profileFilter) {
                    Text("All profiles").tag("")
                    ForEach(Array(Set(model.history.map(\.profileName))).sorted(), id: \.self) { Text($0).tag($0) }
                }
                Picker("Date", selection: $historyRange) {
                    ForEach(["All dates", "Today", "Last 7 days", "Last 30 days"], id: \.self) { Text($0).tag($0) }
                }
                List(selection: Binding(get: { model.historyID }, set: { id in Task { await model.loadHistory(id) } })) {
                    ForEach(filteredHistory, id: \.id) { row in
                        VStack(alignment: .leading) {
                            Text(row.profileName)
                            Text(Date(timeIntervalSince1970: Double(row.startedAt) / 1000), format: .dateTime)
                                .font(.caption).foregroundStyle(.secondary)
                            if row.state == .interrupted { Text("Interrupted").font(.caption).foregroundStyle(.orange) }
                        }.tag(row.id)
                    }
                }
            }.frame(minWidth: 200, idealWidth: 245)
            if model.historyID != nil {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Session History").font(.headline)
                            Spacer()
                            Button("Delete Session…", role: .destructive) { deleteSession = true }
                        }
                        if model.historyCursor != nil {
                            Button("Load Earlier Transcript") { Task { await model.loadEarlierHistory() } }
                                .disabled(model.historyLoading)
                        }
                        ForEach(model.historicalTimeline) { transcriptRow($0, canAsk: false) }
                        ForEach(model.historicalAnswers, id: \.id) { answerView($0) }
                        ForEach(model.historicalAttachments) { attachment in
                            HStack {
                                Text(attachment.state == "missing" ? "Screenshot unavailable" : "Saved screenshot")
                                Button("Delete Screenshot", role: .destructive) {
                                    Task { await model.removeAttachment(attachment.id, sessionId: attachment.sessionId) }
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding()
                }
            } else {
                ContentUnavailableView("Select a Session", systemImage: "clock")
            }
        }.padding()
            .confirmationDialog("Delete this session and its screenshots from Delegaete?", isPresented: $deleteSession) {
                Button("Delete Session", role: .destructive) { Task { await model.deleteHistory() } }
            } message: {
                Text("Copies in backups or held by a provider follow their own retention settings.")
            }
    }

    private var filteredHistory: [StoredSession] {
        let now = Date()
        let threshold: Date? = switch historyRange {
        case "Today": Calendar.current.startOfDay(for: now)
        case "Last 7 days": Calendar.current.date(byAdding: .day, value: -7, to: now)
        case "Last 30 days": Calendar.current.date(byAdding: .day, value: -30, to: now)
        default: nil
        }
        return model.history.filter { row in
            (profileFilter.isEmpty || row.profileName == profileFilter) &&
                (threshold.map { Date(timeIntervalSince1970: Double(row.startedAt) / 1000) >= $0 } ?? true)
        }
    }

    private var pairing: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Pair a Phone").font(.title2.bold())
                Spacer()
                Button("Done") { model.pairingPresented = false }.keyboardShortcut(.defaultAction)
            }
            Form {
                Section("LAN Sharing") {
                    Picker("Interface", selection: $model.interfaceID) {
                        Text("Choose an interface").tag(nil as String?)
                        ForEach(model.interfaces) { interface in Text("\(interface.name) · \(interface.address)").tag(Optional(interface.id)) }
                    }.disabled(model.origin != nil)
                    Toggle("Use the Mac’s local hostname", isOn: $model.preferHostname).disabled(model.origin != nil)
                    if let origin = model.origin {
                        Text(origin.absoluteString).textSelection(.enabled)
                        Button("Stop Sharing", role: .destructive) { Task { await model.stopSharing() } }
                    } else {
                        Button("Start Sharing") { Task { await model.startSharing() } }.disabled(model.interfaceID == nil)
                    }
                }
                if let trust = model.trust {
                    Section("Certificate Trust") {
                        Text("Transfer the public certificate using AirDrop or USB. Compare the fingerprint before trusting it on your phone.")
                        Text(trust.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                        Text("On iPhone, install the certificate profile and enable full trust in Settings › General › About › Certificate Trust Settings. On Android, install it as a CA certificate in Settings.")
                        Button("Export CA Certificate…") { Task { await model.exportCertificate() } }
                        Button("Reset Trust…", role: .destructive) { resetTrust = true }
                    }
                }
                if model.origin != nil {
                    Section("Pairing Invitation") {
                        if let invite = model.invitationURL, let qr = qrImage(invite) {
                            Image(nsImage: qr).interpolation(.none).resizable().frame(width: 156, height: 156)
                                .accessibilityLabel("Pairing QR code")
                            Text("Scan after setting up trust. Check that both devices show the same confirmation code.")
                        } else { Text("Create a fresh invitation to pair another browser.") }
                        Button("New QR Code") { Task { await model.makeInvitation() } }
                    }
                    Section("Browsers") {
                        ForEach(model.pendingDevices, id: \.displayCode) { pending in
                            HStack {
                                Text(pending.deviceLabel)
                                Text(pending.displayCode).monospacedDigit()
                                Spacer()
                                Button("Approve Matching Code") { Task { await model.approve(pending.displayCode) } }
                            }
                        }
                        ForEach(model.pairedDevices, id: \.id) { grant in
                            HStack {
                                Text(grant.deviceLabel)
                                Spacer()
                                Button("Revoke", role: .destructive) { Task { await model.revoke(grant.id) } }
                            }
                        }
                    }
                }
            }.formStyle(.grouped)
        }.padding().frame(width: 620, height: 635)
            .task { model.refreshPermissionsAndInterfaces() }
            .confirmationDialog("Replace the Mac’s companion CA?", isPresented: $resetTrust) {
                Button("Reset Trust", role: .destructive) { Task { await model.resetTrust() } }
            } message: { Text("Remove the previous CA from paired phones’ certificate settings before installing the replacement.") }
    }

    private func transcriptRow(_ row: VisibleSegment, canAsk: Bool) -> some View {
        let source = row.source == .local ? "Microphone" : "Call"
        let time = row.gapEnd.map {
            "\(timestamp(row.offset, includeMilliseconds: true))–\(timestamp($0, includeMilliseconds: true))"
        } ?? timestamp(row.offset)
        return VStack(alignment: .leading, spacing: 3) {
            Text("\(source) · \(time)")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if row.gapEnd != nil {
                Label(row.text, systemImage: "waveform.slash")
                    .foregroundStyle(.secondary)
            } else {
                Text(row.text).textSelection(.enabled).foregroundStyle(row.revision == nil ? .primary : .secondary)
                if canAsk, let turn = row.turnId {
                    Button("Ask About Turn") { Task { await model.ask(AskInput(turnId: turn)) } }
                        .buttonStyle(.link)
                        .disabled(model.storageUnavailable)
                }
            }
        }
    }

    private func answerView(_ answer: Session.GenerationResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(answer.state == .completed ? "Answer" : "Answer \(answer.state.rawValue)").font(.subheadline.bold())
            Text(answer.text).textSelection(.enabled)
            if let citations = answer.citations, !citations.isEmpty {
                Text("Sources").font(.caption.bold())
                ForEach(citations) { citation in
                    VStack(alignment: .leading, spacing: 2) {
                        Text([citation.filename, citation.locator].filter { !$0.isEmpty }.joined(separator: " · "))
                        Text("[source:\(citation.id)]").font(.caption.monospaced()).foregroundStyle(.secondary)
                    }.textSelection(.enabled)
                }
            }
            if let error = answer.error { Text(error.message).foregroundStyle(.secondary) }
        }
    }

    private func timestamp(_ ms: Int64, includeMilliseconds: Bool = false) -> String {
        let total = ms / 1000
        let time = "\(total / 60):\(String(format: "%02lld", total % 60))"
        return includeMilliseconds ? time + String(format: ".%03lld", ms % 1000) : time
    }

    private func qrImage(_ url: URL) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

struct ShortcutsSettings: View {
    let model: AppModel

    var body: some View {
        Form {
            ForEach(Hotkeys.Action.allCases) { action in
                ShortcutRow(action: action, model: model)
            }
        }.formStyle(.grouped)
    }
}

struct DeveloperSettings: View {
    @AppStorage(GenerationTimeoutPreference.firstText.key)
    private var firstText = GenerationTimeoutPreference.firstText.defaultSeconds
    @AppStorage(GenerationTimeoutPreference.inactivity.key)
    private var inactivity = GenerationTimeoutPreference.inactivity.defaultSeconds

    var body: some View {
        Form {
            Section("Generation Timeouts") {
                timeout("First answer text", seconds: $firstText)
                timeout("Inactivity after first text", seconds: $inactivity)
                Text("Changes apply to the next session.").foregroundStyle(.secondary)
                Button("Restore Defaults") {
                    firstText = GenerationTimeoutPreference.firstText.defaultSeconds
                    inactivity = GenerationTimeoutPreference.inactivity.defaultSeconds
                }
            }
        }.formStyle(.grouped)
    }

    private func timeout(_ label: String, seconds: Binding<Int>) -> some View {
        Stepper(value: seconds, in: GenerationTimeoutPreference.secondsRange) {
            LabeledContent(label, value: "\(seconds.wrappedValue) s")
        }
    }
}

private struct ShortcutRow: View {
    let action: Hotkeys.Action
    let model: AppModel
    @ViewState private var letter = ""

    var body: some View {
        LabeledContent(action.title) {
            Text("⌃⌥⌘")
            TextField("Letter", text: $letter).frame(width: 42).onSubmit { model.rebind(action, letter: letter) }
            Button("Apply") { model.rebind(action, letter: letter) }
        }.onAppear { letter = model.hotkeyLetter(action) }
    }
}
