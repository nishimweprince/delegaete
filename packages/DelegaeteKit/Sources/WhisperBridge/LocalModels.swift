import CryptoKit
import Domain
import Foundation

public enum LocalModel: String, CaseIterable, Sendable {
    case whisper = "ggml-base.en-q5_1.bin"
    case silero = "ggml-silero-v6.2.0.bin"

    public var sha256: String {
        switch self {
        case .whisper: "4baf70dd0d7c4247ba2b81fafd9c01005ac77c2f9ef064e00dcf195d0e2fdd2f"
        case .silero: "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987"
        }
    }

    private var path: String {
        switch self {
        case .whisper: "ggerganov/whisper.cpp/resolve/fb5ed9369c26eaf08392504d8446da431e0fffb9/"
        case .silero: "ggml-org/whisper-vad/resolve/9ffd54a1e1ee413ddf265af9913beaf518d1639b/"
        }
    }

    public func verifiedURL(in directory: URL) throws -> URL {
        let url = directory.appending(path: rawValue)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        var count = 0
        while let block = try handle.read(upToCount: 1024 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            count += block.count
            guard count < 70 * 1024 * 1024 else { throw invalid }
            digest.update(data: block)
        }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard hash == sha256 else { throw invalid }
        return url
    }

    public func download(into directory: URL) async throws {
        if (try? verifiedURL(in: directory)) != nil { return }
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let url = URL(string: "https://huggingface.co/\(path)\(rawValue)") else { throw invalid }
        let (temporary, result) = try await URLSession.shared.download(from: url)
        guard let response = result as? HTTPURLResponse, response.statusCode == 200 else {
            throw ServiceError("model_download", "The local model download failed.", retryable: true)
        }
        let staging = directory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let staged = staging.appending(path: rawValue)
        try files.moveItem(at: temporary, to: staged)
        _ = try verifiedURL(in: staging)
        let destination = directory.appending(path: rawValue)
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: staged)
        } else {
            try files.moveItem(at: staged, to: destination)
        }
    }

    private var invalid: ServiceError { ServiceError("invalid_model", "Download and verify the local model again.") }
}
