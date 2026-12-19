import FlowDownModelExchange
import Storage
import UIKit

final class ModelExchangeCoordinator {
    static let shared = ModelExchangeCoordinator()

    struct Context {
        let publicKey: ModelExchangePublicKey
        let callbackScheme: String
    }

    private var contexts: [String: Context] = [:]
    private let timeout: TimeInterval = 300
    weak var presenter: UIViewController?

    private var presentationRoot: UIViewController? {
        presenter ?? UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
    }

    func registerPresenter(_ presenter: UIViewController) { self.presenter = presenter }

    func resolve(url: URL) -> Bool? {
        guard let stage = ModelExchangeURL.resolve(url) else { return nil }
        switch stage {
        case let .handshake(payload):
            guard let publicKey = ModelExchangePublicKey(encoded: payload.publicKey) else { return false }
            let session = "\(Storage.deviceId)-\(UUID().uuidString)"
            contexts[session] = Context(publicKey: publicKey, callbackScheme: payload.callbackScheme)
            openCallback(scheme: payload.callbackScheme, stage: "verification", session: session, extraItems: [.init(name: "pk", value: payload.publicKey)])
            return true
        case let .exchange(payload):
            guard let context = contexts[payload.session],
                  let signingKey = context.publicKey.signingKey,
                  abs(payload.timestamp.timeIntervalSinceNow) < timeout,
                  let signature = payload.signature,
                  var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            else { return false }
            components.queryItems = components.queryItems?.filter { $0.name.lowercased() != "sig" }
            guard let canonical = components.url.flatMap(ModelExchangeAPI.canonicalPath(from:)),
                  ModelExchangeAPI.verify(path: canonical, signature: signature, publicKey: signingKey)
            else { return false }
            presentSelector(for: payload, context: context)
            return true
        case let .cancelled(session):
            if let session { contexts.removeValue(forKey: session) }
            return true
        }
    }

    private func openCallback(scheme: String, stage: String, session: String, extraItems: [URLQueryItem] = []) {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "models"
        components.path = "/exchange"
        components.queryItems = [.init(name: "stage", value: stage), .init(name: "session", value: session)] + extraItems
        guard let url = components.url else { return }
        Task { @MainActor in UIApplication.shared.open(url) }
    }

    private func presentSelector(for payload: ModelExchangeURL.Exchange, context: Context) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let presented = ModelExchangeSelectionController.makePresentedController(
                appName: payload.appName, reason: payload.reason, capabilities: payload.capabilities, multipleSelection: payload.multipleSelection,
                onCancel: { [weak self] in
                    self?.openCallback(scheme: context.callbackScheme, stage: "cancelled", session: payload.session)
                    self?.contexts.removeValue(forKey: payload.session)
                },
                onConfirm: { [weak self] models in self?.deliver(models: models, payload: payload, context: context) },
            )
            presentationRoot?.topMostController.present(presented, animated: true)
        }
    }

    private func deliver(models: [CloudModel], payload: ModelExchangeURL.Exchange, context: Context) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { contexts.removeValue(forKey: payload.session) }
            do {
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .xml
                let hydrated = models.map { ModelManager.shared.hydratedCloudModel($0) }
                let sealed = try ModelExchangeCrypto.encrypt(encoder.encode(hydrated), for: context.publicKey, session: payload.session)
                openCallback(scheme: context.callbackScheme, stage: "completed", session: payload.session, extraItems: [.init(name: "format", value: "plist"), .init(name: "payload", value: try sealed.encoded())])
            } catch {
                presentationRoot?.presentNotice(title: "Share Failed", message: "Model encryption or delivery failed: \(error.localizedDescription)", accent: false)
            }
        }
    }
}

public extension ModelExchangeAPI {
    static func resolveInputScheme(_ url: URL) -> Bool? { ModelExchangeCoordinator.shared.resolve(url: url) }
}
