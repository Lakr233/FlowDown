import ConfigurableKit
import Foundation

/// A place local MLX models can be downloaded from. Every source shares the same
/// downloader, staging directory and on-disk layout; only endpoints and response
/// formats differ.
enum ModelHubSource: String, CaseIterable, Codable, Hashable {
    case huggingFace
    case modelScope

    var hub: any ModelHub {
        switch self {
        case .huggingFace: HuggingFaceHub()
        case .modelScope: ModelScopeHub()
        }
    }

    var displayName: String {
        switch self {
        case .huggingFace: "Hugging Face"
        case .modelScope: String(localized: "ModelScope")
        }
    }

    /// Mainland China devices start on ModelScope, everyone else on Hugging Face.
    static func regionDefault(locale: Locale = .current) -> ModelHubSource {
        locale.region?.identifier.uppercased() == "CN" ? .modelScope : .huggingFace
    }

    private static let storageKey = "ModelDownloadController.hubSource"

    /// The last source the user picked, or the regional default when none was picked yet.
    static func preferred(storage: KeyValueStorage = ConfigurableKit.storage, locale: Locale = .current) -> ModelHubSource {
        (ConfigurableKit.value(forKey: storageKey, storage: storage) as String?).flatMap(Self.init(rawValue:)) ?? regionDefault(locale: locale)
    }

    static func remember(_ source: ModelHubSource, storage: KeyValueStorage = ConfigurableKit.storage) {
        ConfigurableKit.set(value: source.rawValue, forKey: storageKey, storage: storage)
    }
}

/// One search result row.
struct HubModelSummary: Codable, Equatable, Hashable {
    let source: ModelHubSource
    let id: String
    let author: String
    let downloads: Int
    let task: String
}

/// How a hub lets us check a downloaded file.
enum HubFileChecksum: Codable, Equatable, Hashable {
    /// SHA-256 of the file content (ModelScope `Sha256`, Hugging Face LFS `oid`).
    case sha256(String)
    /// Git blob id: SHA-1 of `"blob <size>\0" + content` (Hugging Face non-LFS `oid`).
    case gitBlobSHA1(String)
}

struct HubRepositoryFile: Codable, Equatable, Hashable {
    let path: String
    let size: Int64?
    let checksum: HubFileChecksum?
}

struct HubSearchQuery: Equatable {
    var keyword: String = ""
    var verifiedAuthorOnly = true
    var textGenerationOnly = true
}

enum ModelHubError: LocalizedError, Equatable {
    case invalidRepositoryIdentifier(String)
    case repositoryNotFound(String)
    case invalidResponse(Int)

    var errorDescription: String? {
        switch self {
        case let .invalidRepositoryIdentifier(identifier), let .repositoryNotFound(identifier):
            String(localized: "Model \(identifier) was not found on the server.")
        case let .invalidResponse(status):
            String(localized: "The server returned an unexpected response (\(status)).")
        }
    }
}

/// Request building and response parsing for a model hub. Network I/O goes
/// through `HubTransport` so both halves stay testable.
protocol ModelHub {
    var source: ModelHubSource { get }
    func searchRequest(for query: HubSearchQuery) -> URLRequest?
    func parseSearchResponse(_ data: Data) throws -> [HubModelSummary]
    func fileListRequest(repository: String) throws -> URLRequest
    func parseFileList(_ data: Data) throws -> [HubRepositoryFile]
    func downloadURL(repository: String, path: String) throws -> URL
    func modelCardRequest(repository: String) throws -> URLRequest
    func parseModelCard(_ data: Data) -> String?
    func webPageURL(repository: String) -> URL?
}

extension ModelHub {
    /// `owner/name` with safe path components only.
    func validatedRepository(_ repository: String) throws -> (owner: String, name: String) {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains(where: { $0.isWhitespace || $0 == "\\" || $0 == "?" || $0 == "#" || $0 == "%" }) })
        else { throw ModelHubError.invalidRepositoryIdentifier(repository) }
        return (parts[0], parts[1])
    }

    /// Repository file paths must stay inside the model folder.
    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    func search(_ query: HubSearchQuery, transport: HubTransport) async throws -> [HubModelSummary] {
        guard let request = searchRequest(for: query) else { return [] }
        let (data, response) = try await transport.data(for: request)
        guard (200 ..< 300).contains(response.statusCode) else { throw ModelHubError.invalidResponse(response.statusCode) }
        return try parseSearchResponse(data)
    }

    func files(repository: String, transport: HubTransport) async throws -> [HubRepositoryFile] {
        let (data, response) = try await transport.data(for: fileListRequest(repository: repository))
        if response.statusCode == 404 { throw ModelHubError.repositoryNotFound(repository) }
        guard (200 ..< 300).contains(response.statusCode) else { throw ModelHubError.invalidResponse(response.statusCode) }
        return try parseFileList(data).filter { Self.isSafeRelativePath($0.path) }
    }

    func modelCard(repository: String, transport: HubTransport) async throws -> String? {
        let (data, response) = try await transport.data(for: modelCardRequest(repository: repository))
        guard (200 ..< 300).contains(response.statusCode) else { return nil }
        return parseModelCard(data).map(Self.strippingFrontMatter)
    }

    static func strippingFrontMatter(_ markdown: String) -> String {
        markdown.replacingOccurrences(of: #"(?s)\A\s*---\n.*?\n(?:---|\.\.\.)\s*\n"#, with: "", options: .regularExpression)
    }
}

extension [HubRepositoryFile] {
    var totalSize: Int64 { reduce(0) { $0 + ($1.size ?? 0) } }
}

extension URLRequest {
    static func hubGET(_ url: URL, accept: String = "application/json") -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "GET"
        request.setValue(accept, forHTTPHeaderField: "Accept")
        return request
    }
}
