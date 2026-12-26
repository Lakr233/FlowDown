import Foundation
import Storage
import UIKit

/// Regional API host for Kimi Code membership tokens. Never uses Moonshot open-platform hosts.
enum KimiCodeRegion: String, CaseIterable, Sendable {
    case global
    case china

    var apiBaseURL: URL {
        switch self {
        case .global: URL(string: "https://api.kimi.ai/coding/v1")!
        case .china: URL(string: "https://api.kimi.com/coding/v1")!
        }
    }

    var responsesURL: URL { apiBaseURL.appending(path: "responses") }
    var modelsURL: URL { apiBaseURL.appending(path: "models") }

    var consoleURL: URL {
        switch self {
        case .global: URL(string: "https://www.kimi.ai/code/console")!
        case .china: URL(string: "https://www.kimi.com/code/console")!
        }
    }

    var localizedTitle: String {
        switch self {
        case .global: String(localized: "Global")
        case .china: String(localized: "China Mainland")
        }
    }

    var hostLabel: String {
        switch self {
        case .global: "kimi.ai"
        case .china: "kimi.com"
        }
    }

    var consoleHostDisplay: String {
        switch self {
        case .global: "kimi.ai/code/console"
        case .china: "kimi.com/code/console"
        }
    }

    static var defaultRegion: KimiCodeRegion { defaultRegion(for: .current) }

    static func defaultRegion(for locale: Locale) -> KimiCodeRegion {
        locale.region?.identifier.uppercased() == "CN" ? .china : .global
    }
}

/// Kimi Code token verification and model catalog using FlowDown's own `User-Agent`.
struct KimiCodeSubscriptionClient: Sendable {
    struct Endpoints: Sendable {
        var globalBase: URL = KimiCodeRegion.global.apiBaseURL
        var chinaBase: URL = KimiCodeRegion.china.apiBaseURL

        func baseURL(for region: KimiCodeRegion) -> URL {
            switch region {
            case .global: globalBase
            case .china: chinaBase
            }
        }

        func modelsURL(for region: KimiCodeRegion) -> URL {
            baseURL(for: region).appending(path: "models")
        }

        func responsesURL(for region: KimiCodeRegion) -> URL {
            baseURL(for: region).appending(path: "responses")
        }

        #if DEBUG
            static func debug(at url: URL) -> Endpoints {
                let coding = url.appending(path: "coding/v1")
                return Endpoints(globalBase: coding, chinaBase: coding)
            }
        #endif
    }

    /// Official Kimi Code model identifiers (no suffix). Thinking stays enabled on all of them.
    static let builtInModels: [ManagedModelFile.Model] = [
        .init(identifier: "k3.2-flash", name: "K3.2 Flash", capabilities: [.visual, .tool, .preservedThinking], contextLength: 1_000_000, isEnabled: true, mandatoryReasoning: true),
        .init(identifier: "k3.1-pro", name: "K3.1 Pro", capabilities: [.visual, .tool, .preservedThinking], contextLength: 262_144, isEnabled: true, mandatoryReasoning: true),
        .init(identifier: "k3.1-pro-highspeed", name: "K3.1 Pro Highspeed", capabilities: [.visual, .tool, .preservedThinking], contextLength: 1_000_000, isEnabled: true, mandatoryReasoning: true),
        .init(identifier: "kimi-for-coding", name: "K2.8 Preview", capabilities: [.visual, .tool, .preservedThinking], contextLength: 1_000_000, isEnabled: true),
        .init(identifier: "kimi-for-coding-highspeed", name: "K2.7 Code HighSpeed", capabilities: [.visual, .tool, .preservedThinking], contextLength: 262_144, isEnabled: true),
        .init(identifier: "k3", name: "K3", capabilities: [.visual, .tool, .preservedThinking], contextLength: 262_144, isEnabled: false),
        .init(identifier: "k3-256k", name: "K3 256K", capabilities: [.visual, .tool, .preservedThinking], contextLength: 262_144, isEnabled: false),
    ]

    let endpoints: Endpoints
    private let session: URLSession

    init(endpoints: Endpoints = .init(), configureSession: (URLSessionConfiguration) -> Void = { _ in }) {
        self.endpoints = endpoints
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configureSession(configuration)
        session = URLSession(configuration: configuration)
    }

    /// Verifies a pasted token for `region` before saving anything to `.fdmm` or Keychain.
    /// Tries `GET /coding/v1/models` first; on 404 falls back to a minimal probe on `/coding/v1/responses`
    /// without disabling thinking.
    func verify(token: String, region: KimiCodeRegion) async throws -> (account: ManagedModelFile.Account, models: [ManagedModelFile.Model]) {
        let modelsRequest = makeRequest(url: endpoints.modelsURL(for: region), method: "GET", token: token)
        let (data, status) = try await perform(modelsRequest)
        let models: [ManagedModelFile.Model]
        switch status {
        case 200 ..< 300:
            models = Self.mergedCatalog(from: data)
        case 404:
            try await probeResponses(token: token, region: region)
            models = Self.builtInModels
        case 401:
            throw Self.invalidTokenOrRegionError()
        case 403:
            throw SubscriptionError.notEligible(.kimiCode)
        default:
            throw mapStatus(status, data: data)
        }

        let subject = "\(region.rawValue):\(SubscriptionIdentity.sha256Hex(token))"
        let account = ManagedModelFile.Account(subject: subject, email: "", clientID: "", region: region.rawValue, keyHash: nil)
        return (account, models)
    }

    /// Refreshes the catalog for an existing Kimi Code account without sending a billed probe when `/models` returns 404.
    func fetchModels(token: String, region: KimiCodeRegion) async throws -> [ManagedModelFile.Model] {
        let request = makeRequest(url: endpoints.modelsURL(for: region), method: "GET", token: token)
        let (data, status) = try await perform(request)
        switch status {
        case 200 ..< 300:
            return Self.mergedCatalog(from: data)
        case 404:
            return Self.builtInModels
        case 401:
            throw SubscriptionError.signInExpired(.kimiCode)
        case 403:
            throw SubscriptionError.notEligible(.kimiCode)
        default:
            throw mapStatus(status, data: data)
        }
    }

    /// Merges server-reported names, context lengths, and capabilities onto the built-in catalog.
    static func mergedCatalog(from data: Data) -> [ManagedModelFile.Model] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return builtInModels
        }
        let entries = (root["data"] as? [[String: Any]]) ?? (root["models"] as? [[String: Any]]) ?? []
        guard !entries.isEmpty else { return builtInModels }

        var reported: [String: [String: Any]] = [:]
        var reportedOrder: [String] = []
        for entry in entries {
            guard let id = ((entry["id"] as? String) ?? (entry["slug"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
                continue
            }
            if reported[id] == nil {
                reported[id] = entry
                reportedOrder.append(id)
            }
        }
        guard !reported.isEmpty else { return builtInModels }

        var result: [ManagedModelFile.Model] = []
        var seen: Set<String> = []
        for base in builtInModels {
            seen.insert(base.identifier)
            if let entry = reported[base.identifier] {
                result.append(applyMetadata(from: entry, onto: base))
            } else {
                result.append(base)
            }
        }
        for id in reportedOrder where seen.insert(id).inserted {
            guard let entry = reported[id] else { continue }
            let fallback = ManagedModelFile.Model(
                identifier: id,
                name: id,
                capabilities: [.visual, .tool, .preservedThinking],
                contextLength: nil,
                isEnabled: true,
            )
            result.append(applyMetadata(from: entry, onto: fallback))
        }
        return result
    }

    // MARK: Helpers

    private func probeResponses(token: String, region: KimiCodeRegion) async throws {
        var request = makeRequest(url: endpoints.responsesURL(for: region), method: "POST", token: token)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": "k3.2-flash",
            "input": "hi",
            "max_output_tokens": 16,
            "stream": false,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let (data, status) = try await perform(request)
        switch status {
        case 200 ..< 300:
            return
        case 401:
            throw Self.invalidTokenOrRegionError()
        case 403:
            throw SubscriptionError.notEligible(.kimiCode)
        default:
            throw mapStatus(status, data: data)
        }
    }

    private static func applyMetadata(from entry: [String: Any], onto base: ManagedModelFile.Model) -> ManagedModelFile.Model {
        var model = base
        if let name = ((entry["display_name"] as? String) ?? (entry["name"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            model.name = name
        }
        let rawContext = (entry["context_length"] as? Int)
            ?? (entry["context_window"] as? Int)
            ?? (entry["max_context_window"] as? Int)
        if let rawContext, rawContext > 0 {
            model.contextLength = rawContext
        }
        if let inputs = entry["input_modalities"] as? [String] {
            if inputs.contains(where: { $0 == "image" || $0.hasPrefix("image/") }) {
                model.capabilities.insert(.visual)
            } else {
                model.capabilities.remove(.visual)
            }
        }
        if let supportsTools = entry["supports_tools"] as? Bool {
            if supportsTools { model.capabilities.insert(.tool) } else { model.capabilities.remove(.tool) }
        }
        return model
    }

    private func makeRequest(url: URL, method: String, token: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(SubscriptionIdentity.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    private func perform(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if !(200 ..< 300).contains(status) {
            Logger.network.errorFile("[Subscription] Kimi Code \(request.url?.lastPathComponent ?? "") answered HTTP \(status)")
        }
        return (data, status)
    }

    private func mapStatus(_ status: Int, data: Data) -> SubscriptionError {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return SubscriptionRequestFailure.error(status: status, details: .init(root), provider: .kimiCode)
    }

    private static func invalidTokenOrRegionError() -> SubscriptionError {
        .requestRefused(String(localized: "This authorization token wasn't accepted. Check the token and the selected region."))
    }
}

/// Enforces Kimi Code's 2 MB (`2_097_152` byte) request body limit before sending over the network.
/// Inline base64 images are progressively downscaled and JPEG-recompressed first; payloads still over 2 MB fail locally.
enum KimiCodePayloadGuard {
    static let maxPayloadBytes = 2_097_152

    private static let passes: [(maxDimension: CGFloat, quality: CGFloat)] = [
        (1280, 0.72),
        (960, 0.55),
        (640, 0.42),
    ]

    static func prepare(_ body: Data?) throws -> Data? {
        guard let body, body.count > maxPayloadBytes else { return body }
        guard let json = try? JSONSerialization.jsonObject(with: body) else {
            throw SubscriptionError.payloadTooLarge(.kimiCode)
        }
        var current = json
        for pass in passes {
            var didShrink = false
            let transformed = transformImages(in: current, maxDimension: pass.maxDimension, quality: pass.quality, didShrink: &didShrink)
            guard didShrink else { break }
            current = transformed
            if let encoded = try? JSONSerialization.data(withJSONObject: current, options: [.withoutEscapingSlashes]), encoded.count <= maxPayloadBytes {
                return encoded
            }
        }
        throw SubscriptionError.payloadTooLarge(.kimiCode)
    }

    private static func transformImages(in value: Any, maxDimension: CGFloat, quality: CGFloat, didShrink: inout Bool) -> Any {
        if let string = value as? String {
            if let compressed = compressImageDataURI(string, maxDimension: maxDimension, quality: quality) {
                didShrink = true
                return compressed
            }
            return string
        }
        if let array = value as? [Any] {
            return array.map { transformImages(in: $0, maxDimension: maxDimension, quality: quality, didShrink: &didShrink) }
        }
        if let dict = value as? [String: Any] {
            var updated: [String: Any] = [:]
            updated.reserveCapacity(dict.count)
            for (key, nested) in dict {
                updated[key] = transformImages(in: nested, maxDimension: maxDimension, quality: quality, didShrink: &didShrink)
            }
            return updated
        }
        return value
    }

    private static func compressImageDataURI(_ uri: String, maxDimension: CGFloat, quality: CGFloat) -> String? {
        guard uri.hasPrefix("data:image/"), let comma = uri.range(of: ";base64,") else { return nil }
        let base64 = String(uri[comma.upperBound...])
        guard let raw = Data(base64Encoded: base64), let image = UIImage(data: raw) else { return nil }
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let longest = max(pixelWidth, pixelHeight)
        guard longest > 0 else { return nil }
        let scale = min(1, maxDimension / longest)
        let targetSize = CGSize(width: max(1, floor(pixelWidth * scale)), height: max(1, floor(pixelHeight * scale)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: targetSize, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: targetSize))
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        guard let jpeg = rendered.jpegData(compressionQuality: quality) else { return nil }
        let candidate = "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
        return candidate.utf8.count < uri.utf8.count ? candidate : nil
    }
}
