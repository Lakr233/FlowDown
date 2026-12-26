import Foundation
import Storage

/// The model list OpenAI has for one account.
enum ChatGPTModelList {
    /// The models meant to be shown, in OpenAI's order. `nil` when this is not such a list.
    static func models(in data: Data) -> [ManagedModelFile.Model]? {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let list = body["models"] as? [[String: Any]] else { return nil }
        var seen: Set<String> = []
        return list.compactMap { entry in
            guard entry["visibility"] as? String == "list", let slug = (entry["slug"] as? String)?.nilIfEmpty, seen.insert(slug).inserted else { return nil }
            // Audio does not work over this route, whatever a model could do.
            var capabilities: Set<ModelCapabilities> = [.tool, .developerRole]
            let inputs = entry["input_modalities"] as? [String]
            if inputs?.contains("image") ?? true { capabilities.insert(.visual) }
            let length = (entry["context_window"] as? Int) ?? (entry["max_context_window"] as? Int)
            return ManagedModelFile.Model(
                identifier: slug, name: (entry["display_name"] as? String)?.nilIfEmpty ?? slug,
                capabilities: capabilities, contextLength: length.flatMap { $0 > 0 ? $0 : nil },
            )
        }
    }

    /// A new list with the choices made in the old one. New models keep their default `isEnabled` value.
    static func merging(_ fresh: [ManagedModelFile.Model], into known: [ManagedModelFile.Model]) -> [ManagedModelFile.Model] {
        let choices = Dictionary(known.map { ($0.identifier, $0.isEnabled) }, uniquingKeysWith: { first, _ in first })
        return fresh.map { model in
            var model = model
            model.isEnabled = choices[model.identifier] ?? model.isEnabled
            return model
        }
    }
}
