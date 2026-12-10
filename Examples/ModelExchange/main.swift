import FlowDownModelExchange
import SwiftUI

FlowDownModelExchangeExampleApp.main()

struct FlowDownModelExchangeExampleApp: App {
    var body: some Scene { WindowGroup { NavigationStack { ExampleView() } } }
}

private struct ExampleView: View {
    private struct ExchangeState {
        var keyPair = ModelExchangeKeyPair()
        var sessionId: String?
        var status = "Idle"
        var receivedModels = "No payload yet"
        var lastExchangeURL: String?
        var lastPayload: String?
    }

    @Environment(\.openURL) private var openURL
    @State private var state = ExchangeState()
    @State private var selectedCapabilities: Set<ModelExchangeCapability> = [.audio, .developerRole]

    private let callbackScheme = "example-callback"
    private static let capabilityNames: [ModelExchangeCapability: String] = [.audio: "Audio", .visual: "Visual", .tool: "Tool", .developerRole: "Role"]
    private var builder: ModelExchangeRequestBuilder { .init(callbackScheme: callbackScheme, keyPair: state.keyPair) }

    var body: some View {
        List {
            Section("Flow") {
                Button("Start handshake with FlowDown") {
                    if let url = builder.makeHandshakeURL() {
                        state.status = "Opening FlowDown for verification"
                        openURL(url)
                    } else { state.status = "Handshake URL unavailable" }
                }
                Button("Rotate key pair") { state = ExchangeState(status: "Keys rotated") }
            }
            Section("Capabilities") {
                ForEach(ModelExchangeCapability.allCases, id: \.self) { cap in
                    Toggle(Self.capabilityNames[cap] ?? cap.rawValue, isOn: Binding(
                        get: { selectedCapabilities.contains(cap) },
                        set: { if $0 { selectedCapabilities.insert(cap) } else { selectedCapabilities.remove(cap) } }
                    ))
                }
            }
            Section("Current session") {
                LabeledContent("Session", value: state.sessionId ?? "Not verified")
                LabeledContent("Status", value: state.status)
            }
            textSection("Handshake URL", builder.makeHandshakeURL()?.absoluteString ?? "Unavailable")
            if let url = state.lastExchangeURL { textSection("Last exchange request", url) }
            if let payload = state.lastPayload { textSection("Raw payload", payload, mono: true) }
            textSection("Received models", state.receivedModels, mono: true)
            textSection("Public key", "Signing: \(state.keyPair.publicKey.signing.base64EncodedString())\nAgreement: \(state.keyPair.publicKey.agreement.base64EncodedString())")
        }
        .navigationTitle("Model Exchange Demo")
        .onOpenURL { handleCallback(url: $0) }
    }

    private func textSection(_ title: String, _ text: String, mono: Bool = false) -> some View {
        Section(title) { Text(text).font(mono ? .footnote.monospaced() : .footnote).textSelection(.enabled) }
    }

    private func handleCallback(url: URL) {
        guard url.scheme == callbackScheme, let dict = ModelExchangeURL.queryParameters(from: url) else { return }
        switch dict["stage"]?.lowercased() {
        case "verification": handleVerification(dict)
        case "completed": handleCompletion(dict)
        case "cancelled":
            state.sessionId = nil
            state.status = "User cancelled in FlowDown"
        default: state.status = "Unknown callback stage"
        }
    }

    private func handleVerification(_ dict: [String: String]) {
        guard let session = dict["session"], dict["pk"] == state.keyPair.encodedPublicKey else {
            state.status = dict["session"] == nil ? "Missing session in verification" : "Public key mismatch in verification"
            return
        }
        state.sessionId = session
        do {
            let signed = try builder.makeExchangeURL(session: session, appName: "Example Integrator", reason: "Request models from FlowDown", capabilities: Array(selectedCapabilities), multipleSelection: false)
            state.lastExchangeURL = signed.url.absoluteString
            state.status = "Opening FlowDown to pick models"
            openURL(signed.url)
        } catch {
            state.status = "Build request failed: \(error.localizedDescription)"
        }
    }

    private func handleCompletion(_ dict: [String: String]) {
        guard let payload = dict["payload"], dict["session"] == state.sessionId else {
            state.status = dict["payload"] == nil ? "Missing payload" : "Session mismatch"
            return
        }
        do {
            let data = try ModelExchangeCrypto.decrypt(ModelExchangeEncryptedPayload.decode(from: payload), with: state.keyPair)
            let (text, count) = try renderModels(from: data, format: dict["format"] ?? "plist")
            state.receivedModels = text
            state.status = "Received \(count) model(s)"
            state.lastPayload = payload
        } catch {
            state.status = "Decrypt failed: \(error.localizedDescription)"
        }
        state.sessionId = nil
    }

    private func renderModels(from data: Data, format: String) throws -> (String, Int) {
        guard format.lowercased() == "plist" else { return (String(data: data, encoding: .utf8) ?? "Unsupported payload", 0) }
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let xml = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        return (xml.flatMap { String(data: $0, encoding: .utf8) } ?? String(describing: plist), (plist as? [Any])?.count ?? 0)
    }
}
