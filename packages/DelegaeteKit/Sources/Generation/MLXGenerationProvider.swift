import Darwin
import Domain
import Foundation

public struct MLXGenerationProvider: GenerationProvider {
    public static let modelID = "mlx-community/Qwen2.5-1.5B-Instruct-4bit"
    private static let limits = ModelCapabilities(contextLimit: 8192, outputLimit: 512, auth: .none)
    private let python: URL
    private let model: URL

    public static func isInstalled(in runtime: URL) -> Bool {
        let files = FileManager.default
        return files.isExecutableFile(atPath: runtime.appending(path: "venv/bin/python").path)
            && files.fileExists(atPath: runtime.appending(path: "model/model.safetensors").path)
            && files.fileExists(atPath: runtime.appending(path: ".ready").path)
    }

    public init(runtime: URL) throws {
        guard Self.isInstalled(in: runtime) else {
            throw ServiceError("mlx_setup_required", "Run scripts/setup-mlx.sh once to install the on-device answer model.")
        }
        python = runtime.appending(path: "venv/bin/python")
        model = runtime.appending(path: "model")
    }

    public func capabilities(for model: ModelID) throws -> ModelCapabilities {
        guard model == Self.modelID else {
            throw ServiceError("mlx_model", "Select the installed MLX answer model.")
        }
        return Self.limits
    }

    public func listModels() async throws -> [ModelDescriptor] {
        [ModelDescriptor(id: Self.modelID)]
    }

    public func stream(_ request: GenerationRequest) async throws -> AsyncThrowingStream<GenerationEvent, Error> {
        let limits = try capabilities(for: request.model)
        guard request.contextLimit <= limits.contextLimit, (1...limits.outputLimit).contains(request.maxOutputTokens) else {
            throw ServiceError("model_capabilities", "The request exceeds the selected model's capabilities.")
        }
        let text = try request.input.map { part in
            guard case .text(let value) = part else {
                throw ServiceError("model_capabilities", "The MLX model accepts text and screenshot OCR.")
            }
            return value
        }.joined(separator: "\n\n")

        struct Input: Encodable {
            let system: String
            let text: String
            let maxTokens: Int
        }
        let body = try JSONEncoder().encode(Input(system: request.instructions.joined(separator: "\n\n"),
                                                  text: text, maxTokens: request.maxOutputTokens))

        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(256)) { continuation in
            let task = Task.detached {
                let process = Process()
                let input = Pipe()
                let output = Pipe()
                process.executableURL = python
                process.arguments = ["-I", "-u", "-c", Self.worker, model.path]
                process.standardInput = input
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                var environment = ProcessInfo.processInfo.environment
                environment["HF_HUB_OFFLINE"] = "1"
                environment["TRANSFORMERS_OFFLINE"] = "1"
                environment["HF_HUB_DISABLE_TELEMETRY"] = "1"
                process.environment = environment

                do {
                    try Task.checkCancellation()
                    try process.run()
                    defer { if process.isRunning { process.terminate() } }
                    try await withTaskCancellationHandler {
                        let sink = input.fileHandleForWriting
                        guard fcntl(sink.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw Self.workerFailed }
                        try sink.write(contentsOf: body)
                        try sink.close()

                        struct Output: Decodable { let text: String?; let done: Bool? }
                        let decoder = JSONDecoder()
                        for try await line in output.fileHandleForReading.bytes.lines {
                            try Task.checkCancellation()
                            let event = try decoder.decode(Output.self, from: Data(line.utf8))
                            if let delta = event.text, !delta.isEmpty {
                                switch continuation.yield(.textDelta(delta)) {
                                case .dropped: throw ServiceError("provider_backpressure", "Response consumer fell behind.")
                                case .terminated: return
                                default: break
                                }
                            }
                            if event.done == true {
                                continuation.yield(.completion)
                                return
                            }
                        }
                        throw Self.workerFailed
                    } onCancel: {
                        if process.isRunning { process.terminate() }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let error as ServiceError {
                    continuation.finish(throwing: error)
                } catch {
                    continuation.finish(throwing: Self.workerFailed)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static let workerFailed = ServiceError("mlx_failed", "Local MLX generation failed. Re-run scripts/setup-mlx.sh to repair the installation.", retryable: true)

    private static let worker = #"""
        import json
        import sys

        # Reserve stdout for protocol events and keep library output out of the stream.
        output = sys.stdout
        sys.stdout = sys.stderr
        request = json.load(sys.stdin)

        from mlx_lm import load, stream_generate
        from mlx_lm.sample_utils import make_sampler

        model, tokenizer = load(sys.argv[1])
        prompt = tokenizer.apply_chat_template(
            [{"role": "system", "content": request["system"]},
             {"role": "user", "content": request["text"]}],
            tokenize=False, add_generation_prompt=True,
        )
        for update in stream_generate(model, tokenizer, prompt, max_tokens=request["maxTokens"],
                                      sampler=make_sampler(temp=0.2)):
            if update.text:
                print(json.dumps({"text": update.text}), file=output, flush=True)
        print(json.dumps({"done": True}), file=output, flush=True)
        """#
}
