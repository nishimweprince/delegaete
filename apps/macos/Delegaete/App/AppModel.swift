import AppKit
import AudioCapture
import CompanionServer
import ContextIndex
import CoreAudio
import CoreGraphics
import Domain
import Foundation
import Generation
import Observation
import Persistence
import Screenshots
import Session
import Transcription
import WhisperBridge

struct VisibleSegment: Identifiable {
    let id: UUID
    let source: AudioSource
    let turnId: UUID?
    let offset: Int64
    let text: String
    let revision: Int?
    let gapEnd: Int64?

    init(id: UUID, source: AudioSource, turnId: UUID?, offset: Int64, text: String, revision: Int?, gapEnd: Int64? = nil) {
        self.id = id
        self.source = source
        self.turnId = turnId
        self.offset = offset
        self.text = text
        self.revision = revision
        self.gapEnd = gapEnd
    }

    init(gap: AudioGap) {
        self.init(id: gap.id, source: gap.source, turnId: nil, offset: gap.startMs,
                  text: "Audio gap", revision: nil, gapEnd: gap.endMs)
    }
}

struct VisibleAnswer: Identifiable {
    let id: UUID
    var text: String
    var question: String?
}

struct AttachmentCard: Identifiable {
    let id: UUID
    let preview: Data
    let ocr: String
    let reduced: Bool
    var selected: Bool
    var ocrOnly: Bool
}

struct GenerationTimeoutPreference {
    let key: String
    let defaultSeconds: Int

    static let secondsRange = 1...600
    static let firstText = Self(key: "generation.firstTextSeconds", defaultSeconds: GenerationTimeoutDefaults.firstTextSeconds)
    static let inactivity = Self(key: "generation.inactivitySeconds", defaultSeconds: GenerationTimeoutDefaults.inactivitySeconds)

    var duration: Duration {
        let stored = UserDefaults.standard.integer(forKey: key)
        return .seconds(Self.secondsRange.contains(stored) ? stored : defaultSeconds)
    }
}

@MainActor @Observable
final class AppModel {
    var profiles: [StoredProfile] = []
    var profileID: UUID?
    var effective: EffectiveProfile?
    var profileDirectory: URL?
    var indexSummary: IndexSummary?
    var captureSelection: CaptureSelection?
    var microphones: [MicrophoneDevice] = []
    var microphoneID: AudioDeviceID?
    var displayID: CGDirectDisplayID?
    var callBundleID: String?
    var useMicrophone = true
    var useRemote = true
    var manualOnly = false
    var consent = false
    var automatic = false
    var screenPermission = false
    var microphonePermission = false
    var localModelsReady = false
    var modelDownloadInProgress = false
    var modelList: [String] = []
    var selectedModelOverride = ""
    private(set) var mlxInstalled = false
    private(set) var generationBackend: String?
    private var sessionSupportsImages = false
    var status: SessionStatus?
    private(set) var storageUnavailable = false
    var levels: [AudioSource: Float] = [:]
    private(set) var capturingSources: Set<AudioSource> = []
    private(set) var sourceHealthCodes: [AudioSource: String] = [:]
    var segments: [VisibleSegment] = []
    var answers: [GenerationResult] = []
    var activeAnswer: VisibleAnswer?
    var attachmentCards: [AttachmentCard] = []
    var lastAsk: AskInput?
    var draft = ""
    var busy = false
    var errorText: String?
    var pairingPresented = false
    var interfaces: [LANInterface] = []
    var interfaceID: String?
    var preferHostname = true
    var origin: URL?
    var invitationURL: URL?
    var invitationExpiration: Date?
    var trust: CompanionTrust?
    var pendingDevices: [Pairing.Pending] = []
    var pairedDevices: [Pairing.Grant] = []
    var history: [StoredSession] = []
    var historyID: String?
    var historicalSegments: [TranscriptSegment] = []
    private var historicalGaps: [AudioGap] = []

    var historicalTimeline: [VisibleSegment] {
        let earliest = historyCursor == nil ? nil : historicalSegments.first?.startMs
        let gaps = historicalGaps.filter { gap in earliest.map { gap.endMs >= $0 } ?? true }
        return (historicalSegments.map {
            VisibleSegment(id: $0.id, source: $0.source, turnId: $0.turnId, offset: $0.startMs, text: $0.text, revision: nil)
        } + gaps.map(VisibleSegment.init(gap:))).sorted { ($0.offset, $0.id.uuidString) < ($1.offset, $1.id.uuidString) }
    }
    var historicalAnswers: [GenerationResult] = []
    var historicalAttachments: [AttachmentRecord] = []
    var historyCursor: String?
    private(set) var historyLoading = false
    @ObservationIgnored private var historyLoadID = UUID()
    var providerKeySet = false
    var deepgramKeySet = false

    @ObservationIgnored private var store: SessionStore?
    @ObservationIgnored private var coordinator: SessionCoordinator?
    @ObservationIgnored private var index: WorkspaceIndex?
    @ObservationIgnored private var attachmentStore: AttachmentStore?
    @ObservationIgnored private var captureTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var speechTask: Task<Void, Never>?
    @ObservationIgnored private var permissionTask: Task<Void, Never>?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var pairingMonitor: Task<Void, Never>?
    @ObservationIgnored private var observations: [NSObjectProtocol] = []
    @ObservationIgnored private var speech: LiveTranscription?
    @ObservationIgnored private var originHostSeconds: Double = 0
    @ObservationIgnored private var pauseStart: Int64?
    @ObservationIgnored private var pausedSources: Set<AudioSource> = []
    @ObservationIgnored private var captureEpoch: UUID?
    @ObservationIgnored private var captureAdmission = UUID()
    private(set) var suspendingForSystem = false
    @ObservationIgnored private var pinned: EffectiveProfile?
    @ObservationIgnored private var initialized = false
    @ObservationIgnored private let capture = CaptureSources()
    @ObservationIgnored private let listener = CompanionListener()
    @ObservationIgnored private let screenshot = DisplayScreenshot()
    @ObservationIgnored private let hotkeys = Hotkeys()

    private static let openAIKey = UUID(uuid: (0x10, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1))
    private static let deepgramKey = UUID(uuid: (0x10, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 2))

    var canCaptureSnapshot: Bool {
        !storageUnavailable && status?.state == .active && status?.manualOnly == false && consent && displayID != nil && screenPermission
    }

    var usesMLX: Bool { effective?.configuration.llm.auth != .bearer || !providerKeySet }
    var supportsImages: Bool { sessionSupportsImages }

    private var mlxDirectory: URL? { try? SessionStore.defaultDirectory().appending(path: "MLX") }

    private var providerKeyID: UUID {
        if effective?.configuration.llm.adapter == .compatible { return profileID ?? Self.openAIKey }
        return Self.openAIKey
    }

    func boot() async {
        guard !initialized else { return }
        initialized = true
        do {
            let directory: URL
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--ui-testing") {
                directory = FileManager.default.temporaryDirectory.appending(path: "DelegaeteUITest-\(getpid())")
            } else {
                directory = try SessionStore.defaultDirectory()
            }
            #else
            directory = try SessionStore.defaultDirectory()
            #endif
            let store = try await Task.detached { try SessionStore(directory: directory) }.value
            try await store.recover()
            self.store = store
            self.coordinator = SessionCoordinator(store: store) { [weak self] in
                Task { @MainActor [weak self] in await self?.storageFailed() }
            }
            index = WorkspaceIndex(store: store)
            attachmentStore = AttachmentStore(store: store)
            profiles = try await store.profiles()
            if let profile = profiles.first { await useProfile(profile.id) }
            await refreshHistory()
            refreshPermissionsAndInterfaces()
            await refreshCaptureChoices()
            await validateModels()
            refreshKeys()
            refreshMLX()
            observeSystemEvents()
            hotkeys.callback = { [weak self] action in
                Task { @MainActor [weak self] in
                    switch action {
                    case .ask: await self?.askLatest()
                    case .screenshot: await self?.captureSnapshot()
                    case .cancel: await self?.cancel()
                    }
                }
            }
            #if DEBUG
            if !ProcessInfo.processInfo.arguments.contains("--ui-testing") { try hotkeys.registerSaved() }
            #else
            try hotkeys.registerSaved()
            #endif
        } catch { report(error) }
    }

    func chooseWorkspace(replacing previous: UUID? = nil) async {
        guard status == nil, let index, let store else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a Delegaete workspace"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let directory = panel.url else { return }
        do {
            let (id, _) = try await index.addProfile(id: previous ?? UUID(), name: directory.lastPathComponent, directory: directory)
            profiles = try await store.profiles()
            await useProfile(id)
        } catch { report(error) }
    }

    func useProfile(_ id: UUID?) async {
        guard status == nil, let index else { return }
        if let existing = profileID { await index.stopWatching(profile: existing) }
        profileID = id
        effective = nil
        profileDirectory = nil
        indexSummary = nil
        modelList = []
        selectedModelOverride = ""
        guard let id, let profile = profiles.first(where: { $0.id == id }) else { return }
        do {
            let directory = try WorkspaceFolder.resolve(profile.folderBookmark)
            profileDirectory = directory
            effective = try await Task.detached { try WorkspaceFolder.load(directory) }.value
            indexSummary = try await index.refresh(profile: id, directory: directory)
            try await index.watch(profile: id, directory: directory) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self, self.profileID == id else { return }
                    switch result {
                    case .success(let summary): self.indexSummary = summary
                    case .failure(let error): self.report(error)
                    }
                }
            }
            refreshKeys()
        } catch { report(error) }
    }

    func removeProfile() async {
        guard status == nil, let id = profileID, let index, let store else { return }
        do {
            await index.stopWatching(profile: id)
            try await store.removeProfile(id)
            profiles = try await store.profiles()
            await useProfile(profiles.first?.id)
        } catch { report(error) }
    }

    func refreshPermissionsAndInterfaces() {
        screenPermission = CaptureSources.screenAuthorized
        microphonePermission = CaptureSources.microphonePermission == .authorized
        microphones = MicrophoneDevice.list()
        if let mic = microphoneID, !microphones.contains(where: { $0.id == mic }) { microphoneID = nil }
        interfaces = LANInterface.available()
        if !interfaces.contains(where: { $0.id == interfaceID }) { interfaceID = interfaces.first?.id }
    }

    func requestMicrophone() async {
        microphonePermission = await CaptureSources.requestMicrophoneAccess()
    }

    func requestScreenRecording() async {
        screenPermission = CaptureSources.requestScreenAccess()
        if screenPermission { await refreshCaptureChoices() }
    }

    func refreshCaptureChoices() async {
        refreshPermissionsAndInterfaces()
        guard screenPermission else {
            // Display IDs are available before screen-capture permission.
            if displayID == nil { displayID = CGMainDisplayID() }
            return
        }
        do {
            let choices = try await CaptureSources.selections()
            captureSelection = choices
            if !choices.displays.contains(where: { $0.id == displayID }) { displayID = choices.displays.first?.id }
            if !choices.applications.contains(where: { $0.id == callBundleID }) { callBundleID = nil }
        } catch { report(error) }
    }

    private func modelFolder() throws -> URL {
        try SessionStore.defaultDirectory().appending(path: "Models", directoryHint: .isDirectory)
    }

    func validateModels() async {
        do {
            let folder = try modelFolder()
            localModelsReady = await Task.detached {
                LocalModel.allCases.allSatisfy { (try? $0.verifiedURL(in: folder)) != nil }
            }.value
        } catch { localModelsReady = false }
    }

    func downloadModels() async {
        guard !modelDownloadInProgress else { return }
        modelDownloadInProgress = true
        defer { modelDownloadInProgress = false }
        do {
            let folder = try modelFolder()
            for model in LocalModel.allCases { try await model.download(into: folder) }
            await validateModels()
        } catch { report(error) }
    }

    func saveKey(_ key: String, speech: Bool) {
        do {
            try ProviderKeychain.store(key, id: speech ? Self.deepgramKey : providerKeyID)
            refreshKeys()
        } catch { report(error) }
    }

    func removeKey(speech: Bool) {
        do {
            try ProviderKeychain.remove(speech ? Self.deepgramKey : providerKeyID)
            refreshKeys()
        } catch { report(error) }
    }

    private func refreshKeys() {
        providerKeySet = (try? ProviderKeychain.read(providerKeyID)) != nil
        deepgramKeySet = (try? ProviderKeychain.read(Self.deepgramKey)) != nil
    }

    func refreshMLX() {
        mlxInstalled = mlxDirectory.map(MLXGenerationProvider.isInstalled(in:)) ?? false
    }

    func discoverModels() async {
        guard let settings = effective?.configuration.llm else { return }
        do {
            let (provider, _, _) = try generation(settings)
            modelList = try await provider.listModels().map(\.id).sorted()
        }
        catch { report(error) }
    }

    private func generation(_ model: WorkspaceProfile.Model) throws -> (any GenerationProvider, ModelID, String) {
        let key = model.auth == .bearer ? try ProviderKeychain.read(providerKeyID) : nil
        let firstText = GenerationTimeoutPreference.firstText.duration
        let inactivity = GenerationTimeoutPreference.inactivity.duration
        if let key, !key.isEmpty {
            let provider = try HTTPGenerationProvider(adapter: model.adapter, endpoint: model.endpoint, key: key,
                                                      capabilities: model.capabilities,
                                                      firstTextTimeout: firstText, inactivityTimeout: inactivity)
            return (provider, selectedModelOverride.isEmpty ? model.model : selectedModelOverride, model.adapter.rawValue)
        }
        let directory = try SessionStore.defaultDirectory().appending(path: "MLX")
        let provider = try MLXGenerationProvider(runtime: directory, firstTextTimeout: firstText, inactivityTimeout: inactivity)
        return (provider, MLXGenerationProvider.modelID, "mlx")
    }

    func start() async {
        guard status == nil, !busy, !suspendingForSystem, consent, let coordinator, let effective,
              let directory = profileDirectory, let index, let profileID, let attachmentStore else { return }
        busy = true
        var started: UUID?
        let admission = captureAdmission
        defer { busy = false }
        do {
            let profile = try await Task.detached { try WorkspaceFolder.load(directory) }.value
            guard profile.configuration.llm.adapter == effective.configuration.llm.adapter else {
                throw ServiceError("profile_changed", "Reload the profile and confirm provider settings before starting.")
            }
            indexSummary = try await index.refresh(profile: profileID, directory: directory)
            let model = profile.configuration.llm
            let (generationProvider, modelID, providerName) = try generation(model)
            let limits = try await generationProvider.capabilities(for: modelID)
            let preparedSpeech = manualOnly ? nil : try await buildSpeech(profile)
            guard captureAdmission == admission else { throw captureSuspended }
            let config = SessionStart(profileId: profileID, profileName: profiles.first(where: { $0.id == profileID })?.name ?? directory.lastPathComponent,
                                      configuration: String(decoding: try JSONEncoder().encode(profile), as: UTF8.self),
                                      consent: consent, automatic: automatic, manualOnly: manualOnly,
                                      provider: providerName, model: modelID)
            let hostOrigin = CaptureSources.hostSeconds
            let captureTiming: SessionCoordinator.CaptureTiming? = manualOnly ? nil :
                .init(mode: profile.configuration.stt.mode, originHostMs: Int64(hostOrigin * 1000)) {
                    max(0, Int64((CaptureSources.hostSeconds - hostOrigin) * 1000))
                }
            let id = try await coordinator.begin(config, provider: generationProvider, captureTiming: captureTiming) { input in
                let retrievalStart = ContinuousClock.now
                let result = try await index.retrieve(profile: profileID, query: input.question,
                                                      maxChunks: profile.configuration.retrieval.maxChunks,
                                                      maxTokens: profile.configuration.retrieval.maxTokens)
                let retrieval = retrievalStart.duration(to: .now).components
                let retrievalMs = retrieval.seconds * 1000 + retrieval.attoseconds / 1_000_000_000_000_000
                let sources = result.sources.map { PromptBuilder.Snippet(id: $0.id, text: $0.text) }
                var images: [GenerationRequest.Part] = []
                var ocr: [String] = []
                var hashes: [String] = []
                for attachment in input.attachments {
                    let content = try await attachmentStore.load(attachment, sessionId: input.sessionId)
                    guard content.record.state == "ready" || content.record.state == "ready_ocr" else {
                        throw ServiceError("attachment_review", "Review and approve each screenshot on the Mac.")
                    }
                    ocr.append(content.record.ocr)
                    hashes.append(content.record.digest)
                    if content.record.state == "ready" { images.append(.image(content.image, mediaType: "image/jpeg")) }
                }
                let request = try PromptBuilder.build(id: input.generationId, model: modelID, system: profile.system,
                                                      fragments: profile.fragments, style: model.responseStyle, question: input.question,
                                                      turns: input.transcript, exchanges: input.exchanges, sources: sources,
                                                      ocr: ocr, images: images, capabilities: limits, maxOutput: model.maxOutputTokens)
                let provenance: JSONValue = .object([
                    "indexRevision": .integer(result.revision),
                    "sources": try .encode(result.sources.filter { request.includedSourceIDs.contains($0.id) }.map { SourceProvenance(source: $0) }),
                    "attachmentDigests": .array(hashes.map(JSONValue.string)),
                ])
                return PreparedGeneration(request: request, provenance: provenance, attachmentIds: input.attachments,
                                          retrievalMs: retrievalMs)
            }
            started = id
            pinned = profile
            generationBackend = providerName
            sessionSupportsImages = limits.images
            resetLiveView()
            status = await coordinator.status()
            await listener.pairing.setSession(id)
            try await subscribe(id)
            originHostSeconds = hostOrigin
            guard captureAdmission == admission else { throw captureSuspended }
            if let preparedSpeech { try await beginCapture(id: id, transcriber: preparedSpeech, admission: admission) }
            guard captureAdmission == admission else { throw captureSuspended }
            try await coordinator.transition(.active, sessionId: id)
            status = await coordinator.status()
        } catch {
            if let started { await closeSession(started) }
            report(error)
        }
    }

    func pause() async {
        guard !busy, let id = status?.id, status?.state == .active, let coordinator else { return }
        busy = true
        defer { busy = false }
        do {
            try await coordinator.transition(.paused, sessionId: id)
            status = await coordinator.status()
            pauseStart = sessionOffset()
            pausedSources = capturingSources
            await stopCapture()
        } catch {
            await stopCapture()
            report(error)
        }
    }

    func resume() async {
        guard !busy, !suspendingForSystem, !storageUnavailable, status?.state == .paused,
              let status, let coordinator, let pinned else { return }
        let admission = captureAdmission
        busy = true
        defer { busy = false }
        do {
            refreshPermissionsAndInterfaces()
            if !status.manualOnly {
                let speech = try await buildSpeech(pinned)
                guard captureAdmission == admission else { throw captureSuspended }
                try await beginCapture(id: status.id, transcriber: speech, admission: admission, pausedSince: pauseStart)
            }
            guard captureAdmission == admission else { throw captureSuspended }
            try await coordinator.transition(.active, sessionId: status.id)
            self.status = await coordinator.status()
        } catch {
            await stopCapture()
            report(error)
        }
    }

    func end() async {
        guard let id = status?.id, !busy else { return }
        busy = true
        defer { busy = false }
        await closeSession(id)
    }

    private func closeSession(_ id: UUID) async {
        guard let coordinator else { return }
        do {
            let existing = await coordinator.status()
            if existing?.state != .ending { try await coordinator.transition(.ending, sessionId: id) }
            status = await coordinator.status()
            await stopCapture()
            try await coordinator.transition(.ended, sessionId: id)
            await listener.pairing.setSession(nil)
            status = nil
            storageUnavailable = false
            eventTask?.cancel()
            consent = false
            automatic = false
            pinned = nil
            generationBackend = nil
            sessionSupportsImages = false
            invitationURL = nil
            await refreshHistory()
        } catch {
            await stopCapture()
            await listener.pairing.setSession(nil)
            report(error)
        }
    }

    private func storageFailed() async {
        guard !storageUnavailable, status != nil else { return }
        storageUnavailable = true
        await stopCapture()
        await listener.pairing.setSession(nil)
        errorText = "Capture stopped because the Mac could not write the session. Free storage, then use Stop Session."
    }

    func toggleAutomatic(_ enabled: Bool) async {
        guard let id = status?.id, let coordinator else { automatic = enabled; return }
        do {
            _ = try await coordinator.setAutomation(enabled, sessionId: id)
            status = await coordinator.status()
        } catch { report(error) }
    }

    func askLatest() async {
        guard let id = status?.id, let coordinator else { return }
        do {
            guard let turn = try await coordinator.latestTurn(sessionId: id) else {
                throw ServiceError("no_turn", "Wait for a finalized remote turn or type a question.")
            }
            await ask(AskInput(turnId: turn))
        } catch { report(error) }
    }

    func askDraft() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if await ask(AskInput(text: text)) { draft = "" }
    }

    @discardableResult
    func ask(_ input: AskInput, includeSelectedScreenshots: Bool = true) async -> Bool {
        guard !storageUnavailable, let id = status?.id, let coordinator else { return false }
        do {
            let approvals = includeSelectedScreenshots ? attachmentCards.filter(\.selected).map {
                AttachmentApproval(id: $0.id, ocrOnly: $0.ocrOnly || !supportsImages)
            } : []
            let result = try await coordinator.ask(input, sessionId: id, attachments: approvals)
            if let error = result.error { throw error }
            if status?.id == id {
                lastAsk = input
                let submitted = Set(approvals.map(\.id))
                for i in attachmentCards.indices where submitted.contains(attachmentCards[i].id) {
                    attachmentCards[i].selected = false
                }
            }
            return true
        } catch {
            await coordinator.noteStorageFailure(error, sessionId: id)
            report(error)
            return false
        }
    }

    func cancel() async {
        guard let id = status?.id, let generation = activeAnswer?.id, let coordinator else { return }
        do { _ = try await coordinator.cancel(generation, sessionId: id) }
        catch { report(error) }
    }

    func captureSnapshot() async {
        guard canCaptureSnapshot, let displayID, let id = status?.id, let attachmentStore, let coordinator else { return }
        do {
            let review = try await screenshot.capture(displayID: displayID)
            guard status?.id == id, canCaptureSnapshot else { return }
            let record = try await attachmentStore.insert(sessionId: id, image: review.upload, preview: review.preview, ocr: review.ocr)
            guard status?.id == id else { return }
            attachmentCards.append(AttachmentCard(id: record.id, preview: review.preview, ocr: review.ocr,
                                                  reduced: review.reducedForSize, selected: false, ocrOnly: !supportsImages))
        } catch {
            await coordinator.noteStorageFailure(error, sessionId: id)
            if error as? ScreenshotError == .displayUnavailable {
                await refreshCaptureChoices()
                report(ServiceError("display_missing", "Reselect an available display."))
            } else { report(error) }
        }
    }

    func removeAttachment(_ id: UUID, sessionId: UUID) async {
        guard let attachmentStore else { return }
        do {
            try await attachmentStore.delete(id, sessionId: sessionId)
            if status?.id == sessionId { attachmentCards.removeAll { $0.id == id } }
            historicalAttachments.removeAll { $0.id == id && $0.sessionId == sessionId }
        } catch { report(error) }
    }

    func exportGenerationTimings() async {
        guard let coordinator else { return }
        let samples = await coordinator.generationTimings()
        guard !samples.isEmpty else {
            report(ServiceError("timings_empty", "Generate an answer before exporting timings."))
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Delegaete-generation-timings.json"
        guard await panel.begin() == .OK, let url = panel.url else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(samples).write(to: url, options: .atomic)
        } catch { report(error) }
    }

    func refreshHistory() async {
        do { history = try await store?.history() ?? [] }
        catch { report(error) }
    }

    func loadHistory(_ id: String?) async {
        let request = UUID()
        historyLoadID = request
        historyID = id
        historicalAnswers = []
        historicalSegments = []
        historicalGaps = []
        historicalAttachments = []
        historyCursor = nil
        historyLoading = false
        guard let uuid = id.flatMap(UUID.init(uuidString:)), let coordinator else { return }
        historyLoading = true
        defer { if historyLoadID == request { historyLoading = false } }
        do {
            let page = try await coordinator.transcript(sessionId: uuid, before: nil, historical: true)
            let answers = try await coordinator.answers(sessionId: uuid)
            let gaps = try await coordinator.historicalAudioGaps(sessionId: uuid)
            let attachments = try await attachmentStore?.records(sessionId: uuid) ?? []
            guard historyLoadID == request else { return }
            historicalSegments = page.segments
            historicalGaps = gaps
            historyCursor = page.cursor
            historicalAnswers = answers
            historicalAttachments = attachments
        } catch {
            if historyLoadID == request { report(error) }
        }
    }

    func loadEarlierHistory() async {
        guard !historyLoading, let cursor = historyCursor, let id = historyID.flatMap(UUID.init(uuidString:)), let coordinator else { return }
        let request = historyLoadID
        historyLoading = true
        defer { if historyLoadID == request { historyLoading = false } }
        do {
            let page = try await coordinator.transcript(sessionId: id, before: cursor, historical: true)
            guard historyLoadID == request else { return }
            historicalSegments = page.segments + historicalSegments
            historyCursor = page.cursor
        } catch {
            if historyLoadID == request { report(error) }
        }
    }

    func deleteHistory() async {
        guard let id = historyID.flatMap(UUID.init(uuidString:)), let store else { return }
        do {
            try await store.deleteSession(id)
            if historyID.flatMap(UUID.init(uuidString:)) == id { await loadHistory(nil) }
            await refreshHistory()
        } catch { report(error) }
    }

    func startSharing() async {
        guard let id = interfaceID, let interface = interfaces.first(where: { $0.id == id }),
              let coordinator, let resources = Bundle.main.resourceURL else { return }
        do {
            let configuredTrust = try await listener.authority.trust()
            let origin = try await listener.start(interface: interface, useHostname: preferHostname,
                                                  assets: resources.appending(path: "Companion"), coordinator: coordinator)
            trust = configuredTrust
            self.origin = origin
            await makeInvitation()
            startPairingMonitor()
        } catch { report(error) }
    }

    func stopSharing() async {
        pairingMonitor?.cancel()
        pairingMonitor = nil
        origin = nil
        invitationURL = nil
        pendingDevices = []
        pairedDevices = []
        await listener.stop()
    }

    func makeInvitation() async {
        guard let origin else { return }
        do {
            let invitation = try await listener.pairing.invite()
            var link = URLComponents(url: origin.appending(path: "pair"), resolvingAgainstBaseURL: false)
            link?.fragment = invitation.token
            invitationURL = link?.url
            invitationExpiration = Date(timeIntervalSince1970: Double(invitation.expiresAt) / 1000)
        } catch { report(error) }
    }

    func exportCertificate() async {
        guard let trust else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Delegaete-Companion-CA.cer"
        guard await panel.begin() == .OK, let url = panel.url else { return }
        do { try trust.certificate.write(to: url, options: .atomic) }
        catch { report(error) }
    }

    func resetTrust() async {
        await stopSharing()
        do {
            try await listener.authority.reset()
            trust = nil
        } catch { report(error) }
    }

    func approve(_ code: String) async {
        do { try await listener.pairing.approve(code: code) }
        catch { report(error) }
    }

    func revoke(_ grant: UUID) async {
        await listener.pairing.revoke(grant)
    }

    func rebind(_ action: Hotkeys.Action, letter: String) {
        do { try hotkeys.bind(action, letter: letter) }
        catch { report(error) }
    }

    func hotkeyLetter(_ action: Hotkeys.Action) -> String { hotkeys.letter(action) }

    private func startPairingMonitor() {
        pairingMonitor?.cancel()
        pairingMonitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if !(await listener.running) {
                    origin = nil
                    invitationURL = nil
                    pendingDevices = []
                    pairedDevices = []
                    errorText = "The LAN address changed. Select the interface and start sharing again."
                    return
                }
                if let expiration = invitationExpiration, expiration <= Date() { invitationURL = nil }
                pendingDevices = await listener.pairing.requests()
                pairedDevices = await listener.pairing.devices()
                try? await Task.sleep(for: .milliseconds(750))
            }
        }
    }

    private func sessionOffset() -> Int64 {
        max(0, Int64((CaptureSources.hostSeconds - originHostSeconds) * 1000))
    }

    private func buildSpeech(_ profile: EffectiveProfile) async throws -> LiveTranscription {
        let options = profile.configuration.stt
        var local: LocalTranscriber?
        var cloud: DeepgramTranscriber?
        if options.mode != .cloud {
            guard let library = Bundle.main.privateFrameworksURL?.appending(path: "libDelegaeteWhisper.dylib"),
                  FileManager.default.fileExists(atPath: library.path) else {
                throw ServiceError("whisper_library", "Install a Delegaete app build with the local transcription library.")
            }
            local = LocalTranscriber(libraryURL: library, modelDirectory: try modelFolder(), endpointingMs: options.endpointingMs)
        }
        if options.mode != .local {
            if let key = try ProviderKeychain.read(Self.deepgramKey) {
                cloud = DeepgramTranscriber(key: key, endpointingMs: options.endpointingMs)
            } else if options.mode == .cloud {
                throw ServiceError("stt_key_missing", "Save the Deepgram key in Prepare before starting.")
            }
        }
        let speech = LiveTranscription(mode: options.mode, local: local, cloud: cloud)
        try await speech.prepare(local: .init(model: options.localModel, vocabulary: options.vocabulary),
                                 cloud: .init(model: options.cloudModel, vocabulary: options.vocabulary))
        return speech
    }

    private func beginCapture(id: UUID, transcriber: LiveTranscription, admission: UUID, pausedSince: Int64? = nil) async throws {
        guard let coordinator else { return }
        refreshPermissionsAndInterfaces()
        let epoch = UUID()
        captureEpoch = epoch
        speech = transcriber
        speechTask = Task {
            for await update in transcriber.updates { await coordinator.receive(update, sessionId: id) }
        }
        var sources: [AudioSource: AsyncStream<CaptureEvent>] = [:]
        if useMicrophone {
            do { sources[.local] = try capture.startLocal(deviceID: microphoneID, sessionHostSeconds: originHostSeconds) }
            catch {
                await coordinator.receive(.health(.local, .unavailable, code: (error as? ServiceError)?.code ?? "microphone_unavailable"), sessionId: id)
            }
        }
        guard captureAdmission == admission else { throw captureSuspended }
        if useRemote, let callBundleID, let displayID {
            do { sources[.remote] = try await capture.startRemote(applicationID: callBundleID, displayID: displayID,
                                                                 sessionHostSeconds: originHostSeconds) }
            catch {
                await coordinator.receive(.health(.remote, .unavailable, code: (error as? ServiceError)?.code ?? "remote_unavailable"), sessionId: id)
            }
        } else if useRemote {
            await coordinator.receive(.health(.remote, .unavailable, code: "select_call_app"), sessionId: id)
        }
        guard captureEpoch == epoch else { throw captureSuspended }
        guard !sources.isEmpty else {
            await stopCapture()
            throw ServiceError("capture_unavailable", "Authorize and select a working audio source or confirm manual-only mode.")
        }
        for source in AudioSource.allCases where source == .local ? !useMicrophone : !useRemote {
            await coordinator.receive(.health(source, .unavailable, code: "capture_disabled"), sessionId: id)
        }
        guard captureEpoch == epoch else { throw captureSuspended }
        capturingSources = Set(sources.keys)
        for (source, events) in sources {
            captureTasks.append(Task { [weak self, gapStart = pausedSources.contains(source) ? pausedSince : nil] in
                var firstFrameGap = gapStart
                for await event in events {
                    guard let self, captureEpoch == epoch, capturingSources.contains(source) else { return }
                    switch event {
                    case .frame(let frame):
                        if let start = firstFrameGap {
                            firstFrameGap = nil
                            do {
                                try await coordinator.recordGap(source, startMs: start, endMs: max(start, frame.startMs),
                                                                reason: "capture_paused", sessionId: id)
                            } catch { await storageFailed(); return }
                            guard captureEpoch == epoch, capturingSources.contains(source) else { return }
                        }
                        await transcriber.push(frame)
                    case .level(_, let value): levels[source] = value
                    case .gap(_, let start, let end, let reason):
                        do { try await coordinator.recordGap(source, startMs: start, endMs: end, reason: reason, sessionId: id) }
                        catch { await storageFailed() }
                    case .health(_, let health, let code):
                        if health == .unavailable {
                            await loseCapture(source, epoch: epoch, transcriber: transcriber, reason: code ?? "capture_unavailable")
                            return
                        } else {
                            await coordinator.receive(.health(source, health, code: code), sessionId: id)
                        }
                    }
                }
            })
        }
        let application = callBundleID
        permissionTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, captureEpoch == epoch, !capturingSources.isEmpty else { return }
                if capturingSources.contains(.local), CaptureSources.microphonePermission != .authorized {
                    microphonePermission = false
                    await loseCapture(.local, epoch: epoch, transcriber: transcriber, reason: "microphone_permission_revoked")
                }
                if captureEpoch == epoch, capturingSources.contains(.remote) {
                    let allowed = CaptureSources.screenAuthorized
                    let running = application.map { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty } ?? false
                    if !allowed || !running {
                        screenPermission = allowed
                        await loseCapture(.remote, epoch: epoch, transcriber: transcriber,
                                          reason: allowed ? "call_application_closed" : "screen_permission_revoked")
                    }
                }
            }
        }
    }

    private func loseCapture(_ source: AudioSource, epoch: UUID, transcriber: LiveTranscription, reason: String) async {
        guard captureEpoch == epoch, capturingSources.remove(source) != nil else { return }
        levels[source] = nil
        switch source {
        case .local: capture.stopLocal()
        case .remote: await capture.stopRemote()
        }
        guard captureEpoch == epoch else { return }
        await transcriber.loseSource(source, reason: reason)
    }

    private func stopCapture() async {
        captureEpoch = nil
        capturingSources.removeAll()
        permissionTask?.cancel()
        permissionTask = nil
        for task in captureTasks { task.cancel() }
        captureTasks.removeAll()
        let stoppingSpeech = speech
        let stoppingSpeechTask = speechTask
        speech = nil
        speechTask = nil
        levels = [:]
        await capture.stop()
        await stoppingSpeech?.finish()
        await stoppingSpeechTask?.value
    }

    private func observeSystemEvents() {
        let workspace = NSWorkspace.shared.notificationCenter
        observations.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.suspendForSystem() }
        })
        observations.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.refreshCaptureChoices() }
        })
        observations.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.suspendForSystem() }
        })
    }

    private func suspendForSystem() async {
        captureAdmission = UUID()
        guard !suspendingForSystem else { return }
        suspendingForSystem = true
        defer { suspendingForSystem = false }
        if status?.state == .active || !capturingSources.isEmpty {
            pauseStart = sessionOffset()
            pausedSources = capturingSources
        }
        // Fence capture callbacks immediately, before awaiting the session actor.
        captureEpoch = nil
        do {
            if let coordinator {
                status = try await coordinator.pauseCaptureForSystem()
            }
        } catch {
            report(error)
        }
        await stopCapture()
    }

    private var captureSuspended: ServiceError {
        ServiceError("capture_suspended", "Capture was suspended when the Mac locked or slept.")
    }

    func releaseHotkeys() {
        hotkeys.release()
    }

    private func subscribe(_ id: UUID) async throws {
        guard let coordinator else { return }
        let subscription = try await coordinator.subscribe(sessionId: id)
        for event in subscription.initial { consume(event) }
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            for await event in subscription.updates {
                self?.consume(event)
                await subscription.delivered()
            }
        }
    }

    private func consume(_ event: SessionMessage) {
        struct Transcript: Decodable {
            let id: UUID
            let source: AudioSource
            let turnId: UUID?
            let startMs: Int64
            let text: String
            let revision: Int?

            var visible: VisibleSegment {
                VisibleSegment(id: id, source: source, turnId: turnId, offset: startMs, text: text, revision: revision)
            }
        }
        struct Start: Decodable { let id: UUID; let question: String }
        struct Delta: Decodable { let id: UUID; let text: String; let utf8Offset: Int }
        struct Snapshot: Decodable {
            let status: SessionStatus
            let transcript: [Transcript]?
            let partials: [Transcript]?
            let gaps: [AudioGap]?
            let answers: [GenerationResult]?
        }
        struct Health: Decodable { let source: AudioSource; let health: SourceHealth; let code: String? }
        switch event.type {
        case "session.snapshot":
            if let snapshot = try? event.payload.decode(Snapshot.self) {
                status = snapshot.status
                answers = snapshot.answers ?? []
                segments = ((snapshot.transcript ?? []) + (snapshot.partials ?? [])).map(\.visible)
                    + (snapshot.gaps ?? []).map(VisibleSegment.init(gap:))
                sortTimeline()
            }
        case "session.state":
            if let next = try? event.payload.decode(SessionStatus.self), next.state != .ended { status = next }
        case "source.health":
            if status?.id == event.sessionId, let update = try? event.payload.decode(Health.self) {
                sourceHealthCodes[update.source] = update.code
                if update.health == .unavailable { levels[update.source] = nil }
                Task { [weak self] in
                    guard let self, self.status?.id == event.sessionId else { return }
                    let latest = await self.coordinator?.status()
                    if self.status?.id == event.sessionId, latest?.id == event.sessionId { self.status = latest }
                }
            }
        case "transcript.partial", "transcript.final":
            if let row = try? event.payload.decode(Transcript.self) { upsertTimeline(row.visible) }
        case "transcript.gap":
            if let gap = try? event.payload.decode(AudioGap.self) {
                segments.removeAll { $0.source == gap.source && $0.revision != nil }
                upsertTimeline(VisibleSegment(gap: gap))
            }
        case "generation.started":
            if let item = try? event.payload.decode(Start.self) { activeAnswer = VisibleAnswer(id: item.id, text: "", question: item.question) }
        case "generation.delta":
            if let item = try? event.payload.decode(Delta.self), let current = activeAnswer,
               current.id == item.id, current.text.utf8.count == item.utf8Offset { activeAnswer?.text += item.text }
        case "generation.terminal":
            if let result = try? event.payload.decode(GenerationResult.self) {
                if activeAnswer?.id == result.id { activeAnswer = nil }
                answers.append(result)
            }
        default: break
        }
    }

    private func upsertTimeline(_ row: VisibleSegment) {
        if let index = segments.firstIndex(where: { $0.id == row.id }) { segments[index] = row }
        else { segments.append(row) }
        sortTimeline()
    }

    private func sortTimeline() {
        segments.sort { ($0.offset, $0.id.uuidString) < ($1.offset, $1.id.uuidString) }
    }

    private func resetLiveView() {
        levels = [:]
        sourceHealthCodes = [:]
        pauseStart = nil
        pausedSources = []
        segments = []
        answers = []
        activeAnswer = nil
        lastAsk = nil
        attachmentCards = []
        draft = ""
    }

    private func report(_ error: Error) {
        errorText = (error as? ServiceError)?.message ?? error.localizedDescription
    }
}

private struct SourceProvenance: Encodable {
    let id: String
    let filename: String
    let locator: String
    let digest: String

    init(source: RetrievedSource) {
        id = source.id
        filename = source.filename
        locator = source.locator
        digest = source.digest
    }
}
