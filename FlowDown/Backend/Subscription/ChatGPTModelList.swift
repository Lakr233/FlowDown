import Foundation
import Storage

/// The model list of an account, and what somebody chose in it.
enum ChatGPTModelList {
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
