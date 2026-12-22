import Foundation

/// https://huggingface.co — search `/api/models`, files `/api/models/{repo}/tree/main`,
/// downloads `/{repo}/resolve/main/{path}` (302 to a CDN that honours `Range`).
struct HuggingFaceHub: ModelHub {
    var endpoint = URL(string: "https://huggingface.co")!
    var revision = "main"

    var source: ModelHubSource { .huggingFace }

    func searchRequest(for query: HubSearchQuery) -> URLRequest? {
        guard var components = URLComponents(url: endpoint.appendingPathComponent("api/models"), resolvingAgainstBaseURL: false) else { return nil }
        let keyword = query.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        components.queryItems = [
            URLQueryItem(name: "full", value: "full"),
            query.verifiedAuthorOnly ? URLQueryItem(name: "author", value: "mlx-community") : nil,
            query.textGenerationOnly ? URLQueryItem(name: "filter", value: "text-generation") : nil,
            URLQueryItem(name: "sort", value: "downloads"),
            keyword.isEmpty ? nil : URLQueryItem(name: "search", value: keyword),
        ].compactMap(\.self)
        return components.url.map { URLRequest.hubGET($0) }
    }

    private struct SearchItem: Decodable {
        let id: String?
        let author: String?
        let downloads: Int?
        let pipeline_tag: String?
    }

    func parseSearchResponse(_ data: Data) throws -> [HubModelSummary] {
        try JSONDecoder().decode([SearchItem].self, from: data).compactMap { item in
            guard let id = item.id, !id.isEmpty else { return nil }
            let author = item.author ?? id.split(separator: "/").first.map(String.init) ?? ""
            return HubModelSummary(source: source, id: id, author: author, downloads: item.downloads ?? 0, task: item.pipeline_tag ?? "")
        }
    }

    func fileListRequest(repository: String) throws -> URLRequest {
        let repo = try validatedRepository(repository)
        let url = endpoint.appendingPathComponent("api/models").appendingPathComponent(repo.owner).appendingPathComponent(repo.name)
            .appendingPathComponent("tree").appendingPathComponent(revision)
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw ModelHubError.invalidRepositoryIdentifier(repository) }
        components.queryItems = [URLQueryItem(name: "recursive", value: "1")]
        guard let final = components.url else { throw ModelHubError.invalidRepositoryIdentifier(repository) }
        return .hubGET(final)
    }

    private struct TreeEntry: Decodable {
        struct LFS: Decodable {
            let oid: String?
            let size: Int64?
        }

        let type: String
        let path: String
        let size: Int64?
        let oid: String?
        let lfs: LFS?
    }

    func parseFileList(_ data: Data) throws -> [HubRepositoryFile] {
        try JSONDecoder().decode([TreeEntry].self, from: data).compactMap { entry in
            guard entry.type == "file" else { return nil }
            let checksum: HubFileChecksum? = if let sha = entry.lfs?.oid, !sha.isEmpty {
                .sha256(sha.lowercased())
            } else if let oid = entry.oid, oid.count == 40 {
                .gitBlobSHA1(oid.lowercased())
            } else {
                nil
            }
            return HubRepositoryFile(path: entry.path, size: entry.lfs?.size ?? entry.size, checksum: checksum)
        }
    }

    func downloadURL(repository: String, path: String) throws -> URL {
        let repo = try validatedRepository(repository)
        var url = endpoint.appendingPathComponent(repo.owner).appendingPathComponent(repo.name).appendingPathComponent("resolve").appendingPathComponent(revision)
        for component in path.split(separator: "/") { url.appendPathComponent(String(component)) }
        return url
    }

    func modelCardRequest(repository: String) throws -> URLRequest {
        try .hubGET(downloadURL(repository: repository, path: "README.md"), accept: "text/markdown, text/plain, */*")
    }

    func parseModelCard(_ data: Data) -> String? { String(data: data, encoding: .utf8) }

    func webPageURL(repository: String) -> URL? {
        guard let repo = try? validatedRepository(repository) else { return nil }
        return endpoint.appendingPathComponent(repo.owner).appendingPathComponent(repo.name)
    }
}
