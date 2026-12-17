import AudioCapture
import Domain
import Foundation
import Screenshots

@main
struct PlatformProbe {
    @MainActor
    static func main() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = arguments.first else {
            print("""
            Use only after confirming participant consent and AI authorization.
            local-replay <library> <models> <local WAV> <remote WAV> [runs]
                                       Measure the local two-track pipeline using fixture files.
            local-soak <library> <models> <local WAV> <remote WAV> [minutes]
                                       Repeat the fixtures continuously (default 60 minutes).
            permission                 Show current macOS permissions.
            list                       List display and running-application IDs.
            meters <display> <bundle>  Log local and remote RMS levels for ten seconds.
            snapshot <display> <file>  Write one reviewed JPEG to the requested file.
            """)
            return
        }
        if command == "local-replay" || command == "local-soak" {
            guard (5...6).contains(arguments.count) else { throw invalidArguments }
            let soak = command == "local-soak"
            let count = arguments.count == 6 ? Int(arguments[5]) : (soak ? 60 : 1)
            guard let count, (1...(soak ? 60 : 20)).contains(count) else { throw invalidArguments }
            try await LocalReplay.run(library: URL(filePath: arguments[1]), models: URL(filePath: arguments[2]),
                                      local: URL(filePath: arguments[3]), remote: URL(filePath: arguments[4]),
                                      runs: soak ? 1 : count, soakMinutes: soak ? count : nil)
            return
        }
        if command == "permission" {
            print("Screen recording authorized: \(CaptureSources.screenAuthorized)")
            print("Microphone authorization: \(CaptureSources.microphonePermission.rawValue)")
            return
        }
        guard ProcessInfo.processInfo.environment["DELEGAETE_PROBE_CONSENT"] == "yes" else {
            throw ServiceError("consent_required", "Set DELEGAETE_PROBE_CONSENT=yes after confirming consent and authorization.")
        }
        switch command {
        case "list":
            let sources = try await CaptureSources.selections()
            for display in sources.displays {
                print("Display \(display.id): \(display.width) × \(display.height)")
            }
            for application in sources.applications {
                print("\(application.id)  \(application.name)")
            }
        case "meters" where arguments.count == 3:
            guard let display = UInt32(arguments[1]) else { throw invalidArguments }
            let capture = CaptureSources()
            let start = CaptureSources.hostSeconds
            let local = try capture.startLocal(sessionHostSeconds: start)
            let remote: AsyncStream<CaptureEvent>
            do {
                remote = try await capture.startRemote(applicationID: arguments[2], displayID: display,
                                                       sessionHostSeconds: start)
            } catch {
                await capture.stop()
                throw error
            }
            async let localLevels: Void = logLevels(local)
            async let remoteLevels: Void = logLevels(remote)
            try? await Task.sleep(for: .seconds(10))
            await capture.stop()
            _ = await (localLevels, remoteLevels)
        case "snapshot" where arguments.count == 3:
            guard let display = UInt32(arguments[1]) else { throw invalidArguments }
            let result = try await DisplayScreenshot().capture(displayID: display)
            try result.upload.write(to: URL(filePath: arguments[2]), options: [.withoutOverwriting, .completeFileProtection])
        default:
            throw invalidArguments
        }
    }

    private static let invalidArguments = ServiceError("invalid_arguments", "Run without arguments for usage.")

    private static func logLevels(_ stream: AsyncStream<CaptureEvent>) async {
        var last = ContinuousClock.now.advanced(by: .seconds(-1))
        for await event in stream {
            switch event {
            case .level(let source, let value) where ContinuousClock.now - last >= .milliseconds(500):
                print("\(source.rawValue) RMS \(String(format: "%.4f", value))")
                last = .now
            case .health(let source, let health, let code):
                print("\(source.rawValue) \(health.rawValue) \(code ?? "")")
            default:
                break
            }
        }
    }
}
