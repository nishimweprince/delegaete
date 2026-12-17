import Domain
import Foundation
import Generation
import Yams

public struct WorkspaceProfile: Codable, Sendable {
    public struct STT: Codable, Sendable {
        public let mode: TranscriptionMode
        public let cloudModel: String
        public let localModel: String
        public let vocabulary: [String]
        public let endpointingMs: Int
    }

    public struct Model: Codable, Sendable {
        public let adapter: HTTPGenerationProvider.Adapter
        public let endpoint: URL?
        public let model: String
        public let responseStyle: String
        public let maxOutputTokens: Int
        public let contextLimit: Int
        public let supportsImages: Bool
        public let discoverModels: Bool
        public let auth: ModelCapabilities.Auth

        public var capabilities: ModelCapabilities {
            ModelCapabilities(images: supportsImages, discovery: discoverModels, contextLimit: contextLimit,
                              outputLimit: maxOutputTokens, auth: auth)
        }
    }

    public struct Retrieval: Codable, Sendable {
        public let maxChunks: Int
        public let maxTokens: Int
    }

    public let version: Int
    public let language: String
    public let stt: STT
    public let llm: Model
    public let promptFragments: [String]
    public let retrieval: Retrieval
}

public struct EffectiveProfile: Codable, Sendable {
    public let configuration: WorkspaceProfile
    public let system: String
    public let fragments: [String]
}

public enum WorkspaceFolder {
    public static func bookmark(for directory: URL) throws -> Data {
        try directory.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                   includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    public static func resolve(_ bookmark: Data) throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale else { throw ServiceError("workspace_stale", "Reselect the workspace folder on the Mac.") }
        return url
    }

    public static func load(_ directory: URL) throws -> EffectiveProfile {
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        let yaml = try readText("config.yaml", in: directory)
        guard let root = try Yams.compose(yaml: yaml) else {
            throw ServiceError("profile_empty", "Enter a versioned profile in config.yaml.")
        }
        try checkKeys(root, allowed: ["version", "language", "stt", "llm", "promptFragments", "retrieval"], path: "config")
        if let stt = root["stt"] {
            try checkKeys(stt, allowed: ["mode", "cloudModel", "localModel", "vocabulary", "endpointingMs"], path: "stt")
        }
        if let llm = root["llm"] {
            try checkKeys(llm, allowed: ["adapter", "endpoint", "model", "responseStyle", "maxOutputTokens",
                                        "contextLimit", "supportsImages", "discoverModels", "auth"], path: "llm")
        }
        if let retrieval = root["retrieval"] {
            try checkKeys(retrieval, allowed: ["maxChunks", "maxTokens"], path: "retrieval")
        }
        let profile = try YAMLDecoder().decode(WorkspaceProfile.self, from: root)
        guard profile.version == 1, profile.language == "en" else {
            throw ServiceError("profile_version_language", "Use profile version 1 and English (en).")
        }
        guard (100...1500).contains(profile.stt.endpointingMs), profile.stt.vocabulary.count <= 100,
              profile.stt.vocabulary.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 80 }),
              !profile.stt.cloudModel.isEmpty, !profile.stt.localModel.isEmpty else {
            throw ServiceError("profile_stt", "Check transcription models, endpointing and vocabulary in config.yaml.")
        }
        guard (1...6).contains(profile.retrieval.maxChunks), (1...1800).contains(profile.retrieval.maxTokens) else {
            throw ServiceError("profile_retrieval", "Set retrieval.maxChunks to 1–6 and retrieval.maxTokens to 1–1800.")
        }
        guard !profile.llm.model.isEmpty, (1024...2_000_000).contains(profile.llm.contextLimit),
              (1..<profile.llm.contextLimit).contains(profile.llm.maxOutputTokens) else {
            throw ServiceError("profile_model", "Enter a model ID and set an output limit below the context limit.")
        }
        _ = try HTTPGenerationProvider(adapter: profile.llm.adapter, endpoint: profile.llm.endpoint,
                                       key: "configuration-validation", capabilities: profile.llm.capabilities)
        guard profile.promptFragments.count <= 24 else {
            throw ServiceError("profile_fragments", "Use no more than 24 prompt fragments.")
        }
        let system = try readText("system.txt", in: directory)
        let fragments = try profile.promptFragments.map { try readText($0, in: directory, requiredRoot: "prompts") }
        return EffectiveProfile(configuration: profile, system: system, fragments: fragments)
    }

    private static func checkKeys(_ node: Node, allowed: Set<String>, path: String) throws {
        guard let mapping = node.mapping else { throw ServiceError("profile_mapping", "\(path) must be a mapping.") }
        var seen: Set<String> = []
        for (key, _) in mapping {
            guard let text = key.string, allowed.contains(text) else {
                throw ServiceError("profile_key", "Unknown key in \(path): \(key.string ?? "<non-text>").")
            }
            guard seen.insert(text).inserted else {
                throw ServiceError("profile_key", "Duplicate key in \(path): \(text).")
            }
        }
    }

    private static func readText(_ path: String, in directory: URL, requiredRoot: String? = nil) throws -> String {
        let elements = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !elements.isEmpty, elements.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }),
              requiredRoot.map({ elements.first.map(String.init) == $0 && elements.count > 1 }) ?? true else {
            throw ServiceError("profile_prompt_path", "Use a visible relative path in the workspace for \(path).")
        }
        var target = directory
        for element in elements {
            target.append(path: String(element))
            let resource = try target.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard resource.isSymbolicLink == false else {
                throw ServiceError("profile_prompt_symlink", "Replace the symbolic link at \(path) with a regular file.")
            }
        }
        let resource = try target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard resource.isRegularFile == true, let size = resource.fileSize, size <= 128 * 1024 else {
            throw ServiceError("profile_prompt_size", "Use a regular UTF-8 text file up to 128 KiB at \(path).")
        }
        let data = try Data(contentsOf: target)
        guard data.count <= 128 * 1024, let text = String(data: data, encoding: .utf8) else {
            throw ServiceError("profile_prompt_encoding", "Save \(path) as a UTF-8 text file up to 128 KiB.")
        }
        return text
    }
}
