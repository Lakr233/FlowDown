import Foundation
import Storage

protocol ModelDescribing {
    var model_identifier: String { get }
    var capabilities: Set<ModelCapabilities> { get }
    var inferenceHost: String { get }
}

extension ModelDescribing {
    var scopeIdentifier: String {
        model_identifier.contains("/") ? (model_identifier.components(separatedBy: "/").first ?? "") : ""
    }

    var auxiliaryIdentifier: String {
        "@\(inferenceHost)\(scopeIdentifier.isEmpty ? "" : "@\(scopeIdentifier)")"
    }

    var tags: [String] {
        ([auxiliaryIdentifier] + ModelCapabilities.allCases.filter { capabilities.contains($0) }.map { String(localized: $0.title) }).filter { !$0.isEmpty }
    }

    var scopelessModelName: String {
        var ret = model_identifier
        if !scopeIdentifier.isEmpty, ret.hasPrefix(scopeIdentifier + "/") { ret.removeFirst(scopeIdentifier.count + 1) }
        return ret.isEmpty ? String(localized: "Not Configured") : ret
    }
}

extension LocalModel: ModelDescribing {
    var inferenceHost: String { "localhost" }
}

extension CloudModel: ModelDescribing {
    var inferenceHost: String { URL(string: endpoint)?.host ?? "" }
    var modelDisplayName: String { name.isEmpty ? scopelessModelName : name }
    var modelFullName: String { [model_identifier, URL(string: endpoint)?.host].compactMap(\.self).joined(separator: "@") }
}

extension CloudModel.ResponseFormat {
    var defaultModelListEndpoint: String { self == .chatCompletions ? "$INFERENCE_ENDPOINT$/../../models" : "$INFERENCE_ENDPOINT$/../models" }
    var localizedTitle: String { self == .chatCompletions ? String(localized: "Completions Format") : String(localized: "Responses Format") }
    var localizedDescription: String {
        self == .chatCompletions
            ? String(localized: "Use OpenAI-compatible chat completions.") + " (POST /v1/chat/completions)"
            : String(localized: "Use OpenAI-compatible chat response format.") + " (POST /v1/responses)"
    }

    static func inferredFormat(fromEndpoint endpoint: String) -> CloudModel.ResponseFormat? {
        var normalized = endpoint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let index = normalized.firstIndex(of: "#") { normalized = String(normalized[..<index]) }
        if let index = normalized.firstIndex(of: "?") { normalized = String(normalized[..<index]) }
        normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        while normalized.last == "/" { normalized.removeLast() }
        guard !normalized.isEmpty else { return nil }
        return allCases.first { format in
            (format == .chatCompletions ? ["/v1/chat/completions", "/chat/completions"] : ["/v1/responses", "/responses"]).contains { normalized.hasSuffix($0) }
        }
    }
}

extension ModelManager {
    func scanCloudModels() -> [CloudModel] {
        if usesDataAreaForCloudModels { return scanCloudModelsInDataArea() }
        let models = sdb.cloudModelList()
        for model in models where model.id.isEmpty {
            model.update(\.objectId, to: UUID().uuidString)
            sdb.cloudModelRemove(identifier: "")
            sdb.cloudModelEdit(identifier: model.objectId) { $0.update(\.objectId, to: model.objectId) }
            return scanCloudModels()
        }
        return models
    }

    func newCloudModel() -> CloudModel {
        let object = CloudModel(deviceId: Storage.deviceId)
        insertCloudModel(object)
        return object
    }

    func newCloudModel(profile: CloudModel) -> CloudModel {
        profile.update(\.objectId, to: UUID().uuidString)
        insertCloudModel(profile)
        return profile
    }

    func insertCloudModel(_ model: CloudModel) {
        if usesDataAreaForCloudModels {
            saveCloudModelInDataArea(model)
            return
        }
        try? sdb.cloudModelPut(model)
        cloudModels.send(scanCloudModels())
    }

    func cloudModel(identifier: CloudModelIdentifier?) -> CloudModel? {
        guard let identifier else { return nil }
        if usesDataAreaForCloudModels { return cloudModelInDataArea(identifier: identifier) }
        return sdb.cloudModel(with: identifier)
    }

    func removeCloudModel(identifier: CloudModelIdentifier) {
        if usesDataAreaForCloudModels {
            removeCloudModelInDataArea(identifier: identifier)
            return
        }
        sdb.cloudModelRemove(identifier: identifier)
        cloudModels.send(scanCloudModels())
    }

    func editCloudModel(
        identifier: CloudModelIdentifier?,
        updatesSecrets: Bool = false,
        block: @escaping (inout CloudModel) -> Void,
    ) {
        guard let identifier else { return }
        if usesDataAreaForCloudModels {
            editCloudModelInDataArea(identifier: identifier, updatesSecrets: updatesSecrets, block: block)
            return
        }
        sdb.cloudModelEdit(identifier: identifier, block)
        cloudModels.send(scanCloudModels())
    }

    func fetchModelList(identifier: CloudModelIdentifier?, block: @escaping ([String]) -> Void) {
        guard let model = cloudModel(identifier: identifier) else { return block([]) }
        if isMissingSecret(forCloudModel: model.id) { return block([]) }
        var endpoint = model.model_list_endpoint
        if endpoint.contains("$INFERENCE_ENDPOINT$") {
            guard !model.endpoint.isEmpty else { return block([]) }
            endpoint = endpoint.replacingOccurrences(of: "$INFERENCE_ENDPOINT$", with: model.endpoint)
        }
        guard !endpoint.isEmpty, let url = URL(string: endpoint)?.standardized else { return block([]) }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        if !model.token.isEmpty { request.setValue("Bearer \(model.token)", forHTTPHeaderField: "Authorization") }
        for (key, value) in model.headers { request.setValue(value, forHTTPHeaderField: key) }

        let deliver: ([String]) -> Void = { input in Task { @MainActor in block(input) } }
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                Logger.network.errorFile("[fetchModelList] request error: \(error.localizedDescription)")
                return deliver([])
            }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                Logger.network.errorFile("[fetchModelList] non-200 status: \(http.statusCode) for URL: \(url.absoluteString)")
            }
            guard let data else { return deliver([]) }
            guard let json = try? JSONSerialization.jsonObject(with: data) else {
                if let str = String(data: data, encoding: .utf8) { Logger.network.errorFile("[fetchModelList] non-JSON response: \(str.prefix(256))...") }
                return deliver([])
            }
            deliver(self.scrubModel(fromDic: json).sorted())
        }.resume()
    }

    private func scrubModel(fromDic dic: Any) -> [String] {
        func extract(_ value: Any, keys: [String]) -> [String]? {
            if let strings = value as? [String] { return strings }
            return (value as? [[String: Any]])?.compactMap { item in keys.lazy.compactMap { item[$0] as? String }.first }
        }
        if let dict = dic as? [String: Any] {
            for (field, keys) in [("data", ["id"]), ("models", ["id", "name", "model"]), ("items", ["id", "name"])] {
                if let value = dict[field], let result = extract(value, keys: keys) { return result }
            }
            return []
        }
        return extract(dic, keys: ["id", "name"]) ?? []
    }

    func importCloudModel(at url: URL) throws -> CloudModel {
        if usesDataAreaForCloudModels {
            if let area = dataAreaForCloudModels {
                if case let .readOnly(version) = area.access {
                    throw DataAreaError.readOnly(path: area.modelsURL.path, formatVersion: version)
                }
            } else if FDConvSession.rootState() != .opening {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        let model = try PropertyListDecoder().decode(CloudModel.self, from: Data(contentsOf: url))
        let now = dateProvider()
        model.update(\.deviceId, to: Storage.deviceId)
        model.update(\.objectId, to: UUID().uuidString)
        model.update(\.removed, to: false)
        model.update(\.creation, to: now)
        model.update(\.modified, to: now)
        insertCloudModel(model)
        return model
    }
}
