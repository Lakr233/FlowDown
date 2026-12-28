import Foundation
#if canImport(FoundationModels)
    import FoundationModels
#endif

/// The model of Apple Intelligence on this device. It runs outside the keyboard and takes none of its memory.
enum KeyboardAppleModel {
    /// As in the app's `AppleIntelligenceModel`.
    static let identifier = "apple.intelligence.ondevice"

    /// Asks the system, which can take a moment: not for the main thread.
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
            if #available(iOS 26.0, macCatalyst 26.0, *) { return SystemLanguageModel.default.isAvailable }
        #endif
        return false
    }

    /// Every request has its own session: reusing one has crashed keyboards.
    static func edit(_ text: String, instructions: String) async -> Result<String, KeyboardServiceFailure> {
        #if canImport(FoundationModels)
            if #available(iOS 26.0, macCatalyst 26.0, *) {
                let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
                let session = LanguageModelSession(model: model, instructions: instructions)
                do {
                    let edited = try await session.respond(to: prompt(for: text)).content.trimmingCharacters(in: .whitespacesAndNewlines)
                    return edited.isEmpty ? .failure(.failed) : .success(edited)
                } catch {
                    // Busy, too long, refused, or a language it does not know.
                    return .failure(.failed)
                }
            }
        #endif
        return .failure(.failed)
    }

    /// A small model answers a bare question instead of editing it.
    static func prompt(for text: String) -> String {
        "Text to edit:\n\"\"\"\n\(text)\n\"\"\""
    }
}
