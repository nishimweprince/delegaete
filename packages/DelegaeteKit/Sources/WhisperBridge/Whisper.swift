import Darwin
import Domain
import Foundation

public final class WhisperLibrary: @unchecked Sendable {
    private typealias ABI = @convention(c) () -> Int32
    fileprivate typealias Open = @convention(c) (UnsafePointer<CChar>) -> OpaquePointer?
    fileprivate typealias Close = @convention(c) (OpaquePointer) -> Void
    fileprivate typealias Probability = @convention(c) (OpaquePointer, UnsafePointer<Float>, Int32) -> Float
    fileprivate typealias Decode = @convention(c) (
        OpaquePointer, UnsafePointer<Float>, Int32, UnsafeMutablePointer<CChar>, Int32,
        UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>
    ) -> Int32

    private let handle: UnsafeMutableRawPointer
    fileprivate let openModel: Open
    fileprivate let closeModel: Close
    fileprivate let openVAD: Open
    fileprivate let closeVAD: Close
    fileprivate let probability: Probability
    fileprivate let decode: Decode

    public init(url: URL) throws {
        guard let handle = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) else {
            throw ServiceError("whisper_library", "The signed local transcription library could not be loaded.")
        }
        do {
            func load<T>(_ name: String, _ type: T.Type) throws -> T {
                guard let pointer = dlsym(handle, name) else {
                    throw ServiceError("whisper_library", "The local transcription library is incompatible.")
                }
                return unsafeBitCast(pointer, to: type)
            }
            guard try load("delegaete_whisper_abi", ABI.self)() == 1 else {
                throw ServiceError("whisper_library", "The local transcription library is incompatible.")
            }
            openModel = try load("delegaete_whisper_open", Open.self)
            closeModel = try load("delegaete_whisper_close", Close.self)
            openVAD = try load("delegaete_vad_open", Open.self)
            closeVAD = try load("delegaete_vad_close", Close.self)
            probability = try load("delegaete_vad_probability", Probability.self)
            decode = try load("delegaete_whisper_decode", Decode.self)
            self.handle = handle
        } catch {
            dlclose(handle)
            throw error
        }
    }

    deinit { dlclose(handle) }
}

public final class WhisperModel: @unchecked Sendable {
    public struct Decoded: Sendable {
        public let text: String
        public let startMs: Int64
        public let endMs: Int64
    }

    private let library: WhisperLibrary
    private let model: OpaquePointer
    private let lock = NSLock()

    public init(library: WhisperLibrary, url: URL) throws {
        guard let context = url.path.withCString({ library.openModel($0) }) else {
            throw ServiceError("whisper_model", "The local Whisper model could not be loaded.")
        }
        self.library = library
        self.model = context
    }

    public func decode(_ samples: [Float]) throws -> Decoded {
        guard (1...240_000).contains(samples.count) else {
            throw ServiceError("whisper_window", "The local transcription window is out of range.")
        }
        return try lock.withLock {
            var text = [CChar](repeating: 0, count: 16_384)
            var start: Int32 = 0
            var end: Int32 = 0
            let bytes = library.decode(model, samples, Int32(samples.count), &text, Int32(text.count), &start, &end)
            guard bytes >= 0, bytes < text.count else {
                throw ServiceError("whisper_decode", "Local transcription could not decode this audio.", retryable: true)
            }
            let string = String(decoding: text.prefix(Int(bytes)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return Decoded(text: string.trimmingCharacters(in: .whitespacesAndNewlines),
                           startMs: Int64(start), endMs: Int64(end))
        }
    }

    deinit { library.closeModel(model) }
}

public final class SileroVAD {
    private let library: WhisperLibrary
    private let model: OpaquePointer

    public init(library: WhisperLibrary, url: URL) throws {
        guard let context = url.path.withCString({ library.openVAD($0) }) else {
            throw ServiceError("silero_model", "The local speech detector could not be loaded.")
        }
        self.library = library
        self.model = context
    }

    public func isVoiced(_ samples: [Float]) throws -> Bool {
        guard !samples.isEmpty, samples.count <= 4096 else { return false }
        let probability = library.probability(model, samples, Int32(samples.count))
        guard probability >= 0 else { throw ServiceError("silero_inference", "The local speech detector failed.") }
        return probability >= 0.5
    }

    deinit { library.closeVAD(model) }
}
