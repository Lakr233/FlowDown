import Foundation

/// https://modelscope.cn — search `/openapi/v1/models`, card `/openapi/v1/models/{owner}/{name}`,
/// files `/api/v1/models/{owner}/{name}/repo/files`, downloads `/api/v1/models/{owner}/{name}/repo?FilePath=`
/// (served directly with `Accept-Ranges: bytes`). See notes in the pull request for the verified responses.
struct ModelScopeHub: ModelHub {
    var endpoint = URL(string: "https://modelscope.cn")!
    var revision = "master"
    /// The OpenAPI rejects `page_size` above 50.
    var pageSize = 50

    var source: ModelHubSource { .modelScope }

    func searchRequest(for query: HubSearchQuery) -> URLRequest? {
        guard var components = URLComponents(url: endpoint.appendingPathComponent("openapi/v1/models"), resolvingAgainstBaseURL: false) else { return nil }
        let keyword = query.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        components.queryItems = [
            keyword.isEmpty ? nil : URLQueryItem(name: "search", value: keyword),
            query.verifiedAuthorOnly ? URLQueryItem(name: "owner", value: "mlx-community") : nil,
            query.textGenerationOnly ? URLQueryItem(name: "filter.task", value: "text-generation") : nil,
            URLQueryItem(name: "sort", value: "downloads"),
            URLQueryItem(name: "page_number", value: "1"),
            URLQueryItem(name: "page_size", value: String(pageSize)),
        ].compactMap(\.self)
        return components.url.map { URLRequest.hubGET($0) }
    }

    private struct Envelope<Payload: Decodable>: Decodable {
        let success: Bool?
        let message: String?
        let data: Payload?
    }

    private struct SearchPayload: Decodable {
        struct Model: Decodable {
            let id: String?
            let owner: String?
            let downloads: Int?
            let tasks: [String]?
        }

        let models: [Model]?
    }

    func parseSearchResponse(_ data: Data) throws -> [HubModelSummary] {
        let envelope = try JSONDecoder().decode(Envelope<SearchPayload>.self, from: data)
        guard envelope.success != false, let payload = envelope.data else { throw ModelHubError.invalidResponse(200) }
        return (payload.models ?? []).compactMap { model in
            guard let id = model.id, !id.isEmpty else { return nil }
            let author = model.owner ?? id.split(separator: "/").first.map(String.init) ?? ""
            return HubModelSummary(source: source, id: id, author: author, downloads: model.downloads ?? 0, task: model.tasks?.first ?? "")
        }
    }

    private func repositoryURL(_ repository: String, api: String) throws -> URL {
        let repo = try validatedRepository(repository)
        return endpoint.appendingPathComponent(api).appendingPathComponent(repo.owner).appendingPathComponent(repo.name)
    }

    func fileListRequest(repository: String) throws -> URLRequest {
        let url = try repositoryURL(repository, api: "api/v1/models").appendingPathComponent("repo/files")
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw ModelHubError.invalidRepositoryIdentifier(repository) }
        components.queryItems = [URLQueryItem(name: "Recursive", value: "true"), URLQueryItem(name: "Revision", value: revision)]
        guard let final = components.url else { throw ModelHubError.invalidRepositoryIdentifier(repository) }
        return .hubGET(final)
    }

    private struct FilesPayload: Decodable {
        struct File: Decodable {
            let path: String?
            let kind: String?
            let size: Int64?
            let sha256: String?

            enum CodingKeys: String, CodingKey {
                case path = "Path", kind = "Type", size = "Size", sha256 = "Sha256"
            }
        }

        let files: [File]?

        enum CodingKeys: String, CodingKey { case files = "Files" }
    }

    private struct LegacyEnvelope: Decodable {
        let code: Int?
        let success: Bool?
        let payload: FilesPayload?

        enum CodingKeys: String, CodingKey {
            case code = "Code", success = "Success", payload = "Data"
        }
    }

    func parseFileList(_ data: Data) throws -> [HubRepositoryFile] {
        let envelope = try JSONDecoder().decode(LegacyEnvelope.self, from: data)
        guard envelope.success != false, let files = envelope.payload?.files else { throw ModelHubError.invalidResponse(envelope.code ?? 0) }
        return files.compactMap { file in
            guard file.kind == "blob", let path = file.path, !path.isEmpty else { return nil }
            let checksum = file.sha256.flatMap { $0.count == 64 ? HubFileChecksum.sha256($0.lowercased()) : nil }
            return HubRepositoryFile(path: path, size: file.size, checksum: checksum)
        }
    }

    func downloadURL(repository: String, path: String) throws -> URL {
        let url = try repositoryURL(repository, api: "api/v1/models").appendingPathComponent("repo")
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw ModelHubError.invalidRepositoryIdentifier(repository) }
        components.queryItems = [URLQueryItem(name: "Revision", value: revision), URLQueryItem(name: "FilePath", value: path)]
        // `URLComponents` leaves `+` and `&`-adjacent characters alone; encode the value strictly.
        components.percentEncodedQuery = components.queryItems?.map { item in
            let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#"))
            return "\(item.name)=\(item.value?.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&")
        guard let final = components.url else { throw ModelHubError.invalidRepositoryIdentifier(repository) }
        return final
    }

    func modelCardRequest(repository: String) throws -> URLRequest {
        try .hubGET(repositoryURL(repository, api: "openapi/v1/models"))
    }

    private struct DetailPayload: Decodable { let readme: String? }

    func parseModelCard(_ data: Data) -> String? {
        guard let envelope = try? JSONDecoder().decode(Envelope<DetailPayload>.self, from: data), envelope.success != false else { return nil }
        return envelope.data?.readme
    }

    func webPageURL(repository: String) -> URL? {
        guard let repo = try? validatedRepository(repository) else { return nil }
        return endpoint.appendingPathComponent("models").appendingPathComponent(repo.owner).appendingPathComponent(repo.name)
    }
}
