import Domain
import Foundation

public actor LiveTranscription {
    private enum Engine: Sendable { case cloud, local }

    private struct Track {
        var engine: Engine
        var captureEpoch: UUID
        var engineEpoch = UUID()
        var opened = false
        var fallback = false
        var gapStart: Int64?
        var lastFinal: Int64?
        var expectedSample: Int64?
        var nextAttempt = ContinuousClock.now
        var attempts = 0
    }

    public nonisolated let updates: AsyncStream<TranscriptionUpdate>
    private let output: AsyncStream<TranscriptionUpdate>.Continuation
    private let mode: TranscriptionMode
    private let local: (any Transcriber)?
    private let cloud: (any Transcriber)?
    private var tracks: [AudioSource: Track] = [:]
    private var observerTasks: [Task<Void, Never>] = []
    private var stopped = false
    private var unavailableSources: Set<AudioSource> = []

    private var startsLocally: Bool {
        mode == .local || (mode == .cloudWithLocalFallback && cloud == nil)
    }

    public init(mode: TranscriptionMode, local: (any Transcriber)?, cloud: (any Transcriber)?) {
        self.mode = mode
        self.local = local
        self.cloud = cloud
        (updates, output) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(768))
    }

    public func prepare(local localConfig: TranscriberConfiguration, cloud cloudConfig: TranscriberConfiguration) async throws {
        guard observerTasks.isEmpty, !stopped else {
            throw ServiceError("stt_already_prepared", "Restart the session to change transcription engines.")
        }
        if mode != .cloud {
            guard let local else { throw ServiceError("local_stt_unavailable", "Install and verify the local transcription models.") }
            try await local.prepare(localConfig)
            observe(local, engine: .local)
        }
        if !startsLocally {
            guard let cloud else { throw ServiceError("cloud_stt_unavailable", "Configure the Deepgram key and model.") }
            try await cloud.prepare(cloudConfig)
            observe(cloud, engine: .cloud)
        }
    }

    public func push(_ frame: AudioFrame) async {
        guard !stopped, !unavailableSources.contains(frame.source) else { return }
        var track = tracks[frame.source] ?? Track(engine: startsLocally ? .local : .cloud, captureEpoch: frame.epoch,
                                                  fallback: startsLocally && mode == .cloudWithLocalFallback)
        if track.captureEpoch != frame.epoch || track.expectedSample.map({ $0 != frame.sampleOffset }) == true {
            track.gapStart = track.gapStart ?? track.expectedSample.map { $0 / 16 } ?? frame.startMs
            track.captureEpoch = frame.epoch
            track.engineEpoch = UUID()
            track.opened = false
        }
        track.expectedSample = frame.sampleOffset + Int64(AudioFrame.sampleCount)
        tracks[frame.source] = track
        guard track.nextAttempt <= .now else { return }
        let engine = track.engine
        guard let service = service(for: engine) else { return }
        let epoch = track.engineEpoch
        if !track.opened {
            do {
                try await service.start(source: frame.source, epoch: epoch)
                guard var current = tracks[frame.source], current.engineEpoch == epoch, !stopped else { return }
                current.opened = true
                if let start = current.gapStart {
                    output.yield(.gap(frame.source, startMs: start, endMs: max(frame.startMs, start),
                                      reason: current.fallback ? "cloud_to_local" : "transcription_restart"))
                    current.gapStart = nil
                }
                tracks[frame.source] = current
                output.yield(.health(frame.source, .ready, code: current.fallback ? "local_fallback" : nil))
            } catch {
                failed(source: frame.source, engine: engine, epoch: epoch)
                return
            }
        }
        guard let rewritten = AudioFrame(source: frame.source, epoch: epoch, sampleOffset: frame.sampleOffset,
                                         samples: frame.samples) else { return }
        do {
            try await service.push(rewritten)
        } catch {
            failed(source: frame.source, engine: engine, epoch: epoch)
        }
    }

    public func loseSource(_ source: AudioSource, reason: String) async {
        guard !stopped, unavailableSources.insert(source).inserted else { return }
        if let track = tracks.removeValue(forKey: source) {
            let start = track.gapStart ?? track.lastFinal ?? max(0, (track.expectedSample ?? 0) / 16 - 20)
            let end = (track.expectedSample ?? 0) / 16
            output.yield(.gap(source, startMs: start, endMs: max(start, end), reason: reason))
            await service(for: track.engine)?.stop(source: source)
        }
        output.yield(.health(source, .unavailable, code: reason))
    }

    public func finish() async {
        stopped = true
        async let localDrain: Void = local?.finish() ?? ()
        async let cloudDrain: Void = cloud?.finish() ?? ()
        _ = await (localDrain, cloudDrain)
        for (source, track) in tracks {
            if let gap = track.gapStart, let expected = track.expectedSample {
                output.yield(.gap(source, startMs: gap, endMs: max(gap, expected / 16), reason: "transcription_uncovered"))
            }
        }
        for task in observerTasks { task.cancel() }
        observerTasks.removeAll()
        output.finish()
    }

    private func observe(_ service: any Transcriber, engine: Engine) {
        observerTasks.append(Task { [weak self] in
            for await update in service.updates { await self?.receive(update, engine: engine) }
        })
    }

    private func service(for engine: Engine) -> (any Transcriber)? {
        engine == .cloud ? cloud : local
    }

    private func receive(_ event: TranscriptionUpdate, engine: Engine) {
        switch event {
        case .final(let segment):
            guard var track = tracks[segment.source], track.engine == engine, track.engineEpoch == segment.sourceEpoch else { return }
            track.lastFinal = max(track.lastFinal ?? 0, segment.endMs)
            track.attempts = 0
            tracks[segment.source] = track
        case .partial(let segment, _):
            guard let track = tracks[segment.source], track.engine == engine, track.engineEpoch == segment.sourceEpoch else { return }
        case .boundary(let source, let epoch, _):
            guard let track = tracks[source], track.engine == engine, track.engineEpoch == epoch else { return }
        case .health(let source, let health, _):
            guard let track = tracks[source], track.engine == engine else { return }
            if health != .ready, engine == .cloud, !stopped {
                failed(source: source, engine: engine, epoch: track.engineEpoch)
                return
            }
        case .gap(let source, _, _, _):
            guard tracks[source]?.engine == engine else { return }
        }
        output.yield(event)
    }

    private func failed(source: AudioSource, engine: Engine, epoch: UUID) {
        guard !stopped, var track = tracks[source], track.engine == engine, track.engineEpoch == epoch else { return }
        let previous = (track.expectedSample ?? 0) / 16 - 20
        track.gapStart = track.gapStart ?? track.lastFinal ?? max(0, previous)
        track.opened = false
        track.engineEpoch = UUID()
        if engine == .cloud, mode == .cloudWithLocalFallback {
            track.engine = .local
            track.fallback = true
            track.attempts = 0
            track.nextAttempt = .now
        } else {
            track.attempts = min(6, track.attempts + 1)
            track.nextAttempt = .now.advanced(by: .milliseconds(min(10_000, 500 * (1 << (track.attempts - 1)))))
        }
        tracks[source] = track
        output.yield(.health(source, .degraded, code: track.fallback ? "local_fallback" : "stt_reconnecting"))
    }

    deinit {
        for task in observerTasks { task.cancel() }
        output.finish()
    }
}
