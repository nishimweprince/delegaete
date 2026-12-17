@preconcurrency import AVFoundation
import CoreAudio
import CoreGraphics
import CoreMedia
import Domain
import Foundation
@preconcurrency import ScreenCaptureKit

public struct CaptureSelection: Sendable {
    public let displays: [Display]
    public let applications: [Application]

    public struct Display: Identifiable, Sendable {
        public let id: CGDirectDisplayID
        public let width: Int
        public let height: Int
    }

    public struct Application: Identifiable, Sendable {
        public let id: String
        public let name: String
    }
}

@MainActor
public final class CaptureSources {
    private var engine: AVAudioEngine?
    private var inputWorker: PCMWorker?
    private var selectedMicrophone: AudioDeviceID?
    private var changeObserver: NSObjectProtocol?
    private var stream: SCStream?
    private var remoteOutput: RemoteOutput?
    private var remoteRequest: UUID?

    public init() {}

    public nonisolated static var hostSeconds: Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }

    public static var screenAuthorized: Bool { CGPreflightScreenCaptureAccess() }

    public static func requestScreenAccess() -> Bool { CGRequestScreenCaptureAccess() }

    public static var microphonePermission: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public static func requestMicrophoneAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    public static func selections() async throws -> CaptureSelection {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        var names: [String: String] = [:]
        for app in content.applications where !app.bundleIdentifier.isEmpty && !app.applicationName.isEmpty {
            names[app.bundleIdentifier] = app.applicationName
        }
        return CaptureSelection(
            displays: content.displays.map { .init(id: $0.displayID, width: $0.width, height: $0.height) },
            applications: names.map { .init(id: $0.key, name: $0.value) }.sorted {
                ($0.name.localizedLowercase, $0.id) < ($1.name.localizedLowercase, $1.id)
            }
        )
    }

    public func startLocal(deviceID: AudioDeviceID? = nil, sessionHostSeconds: Double) throws -> AsyncStream<CaptureEvent> {
        guard Self.microphonePermission == .authorized else {
            throw ServiceError("microphone_permission", "Grant microphone access in System Settings.")
        }
        stopLocal()
        selectedMicrophone = deviceID
        let worker = PCMWorker(source: .local, sessionHostSeconds: sessionHostSeconds)
        try installMicrophoneTap(worker: worker)
        inputWorker = worker
        return worker.events
    }

    private func installMicrophoneTap(worker: PCMWorker) throws {
        let engine = AVAudioEngine()
        let node = engine.inputNode
        if let selectedMicrophone, let unit = node.audioUnit {
            try MicrophoneDevice.apply(selectedMicrophone, to: unit)
        }
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw ServiceError("microphone_unavailable", "Connect or select a microphone.", retryable: true)
        }
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, time in
            guard buffer.frameLength <= 4096,
                  let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return }
            copy.frameLength = buffer.frameLength
            let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
            let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            for index in input.indices {
                guard let from = input[index].mData, let to = destination[index].mData else { return }
                memcpy(to, from, Int(input[index].mDataByteSize))
            }
            let timestamp = time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) :
                CMClockGetTime(CMClockGetHostTimeClock()).seconds - Double(copy.frameLength) / copy.format.sampleRate
            worker.push(copy, hostSeconds: timestamp)
        }
        do {
            try engine.start()
        } catch {
            node.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine
        changeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self, weak worker] _ in
            Task { @MainActor [weak self, weak worker] in
                guard let self, let worker, self.inputWorker === worker else { return }
                worker.health(.degraded, code: "microphone_route_changed")
                self.removeMicrophoneTap()
                do {
                    guard Self.microphonePermission == .authorized else {
                        throw ServiceError("microphone_permission", "Grant microphone access in System Settings.")
                    }
                    try self.installMicrophoneTap(worker: worker)
                    worker.health(.ready, code: nil)
                } catch {
                    worker.health(.unavailable, code: "microphone_recovery_failed")
                }
            }
        }
        worker.health(.ready, code: nil)
    }

    public func startRemote(applicationID: String, displayID: CGDirectDisplayID,
                            sessionHostSeconds: Double) async throws -> AsyncStream<CaptureEvent> {
        guard Self.screenAuthorized else {
            throw ServiceError("screen_permission", "Grant Screen & System Audio Recording access.")
        }
        await stopRemote()
        let request = UUID()
        remoteRequest = request
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let apps = content.applications.filter { $0.bundleIdentifier == applicationID }
        guard let display = content.displays.first(where: { $0.displayID == displayID }), !apps.isEmpty else {
            throw ServiceError("source_missing", "Reselect the call application and display.", retryable: true)
        }
        guard remoteRequest == request, !Task.isCancelled else { throw CancellationError() }
        let filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 1
        let worker = PCMWorker(source: .remote, sessionHostSeconds: sessionHostSeconds)
        let output = RemoteOutput(worker: worker)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: output.queue)
        try await stream.startCapture()
        guard remoteRequest == request, !Task.isCancelled else {
            try? await stream.stopCapture()
            worker.stop()
            throw CancellationError()
        }
        self.stream = stream
        remoteOutput = output
        worker.health(.ready, code: nil)
        return worker.events
    }

    public func stopLocal() {
        removeMicrophoneTap()
        inputWorker?.stop()
        inputWorker = nil
        selectedMicrophone = nil
    }

    private func removeMicrophoneTap() {
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
        changeObserver = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    public func stopRemote() async {
        remoteRequest = nil
        let previous = stream
        let output = remoteOutput
        stream = nil
        remoteOutput = nil
        try? await previous?.stopCapture()
        output?.worker.stop()
    }

    public func stop() async {
        stopLocal()
        await stopRemote()
    }
}

private final class RemoteOutput: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    let queue = DispatchQueue(label: "app.delegaete.remote-audio", qos: .userInitiated)
    let worker: PCMWorker

    init(worker: PCMWorker) {
        self.worker = worker
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sample.isValid, sample.numSamples > 0, sample.numSamples <= 4096,
              let description = sample.formatDescription,
              let format = AVAudioFormat(cmAudioFormatDescription: description) as AVAudioFormat?,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples))
        else { return }
        pcm.frameLength = AVAudioFrameCount(sample.numSamples)
        let code = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sample, at: 0, frameCount: Int32(sample.numSamples), into: pcm.mutableAudioBufferList
        )
        guard code == noErr else { return }
        worker.push(pcm, hostSeconds: sample.presentationTimeStamp.seconds)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        worker.health(.unavailable, code: "remote_capture_stopped")
        worker.stop()
    }
}
