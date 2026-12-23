#if !targetEnvironment(macCatalyst)

    import FileProvider
    #if FLOWDOWN_UNIT_TESTS
        @preconcurrency @testable import FlowDown
    #endif
    import Foundation

    /// Why Files cannot show something of FlowDown's. Files gets an error for every case, so a folder that cannot be read
    /// never looks like an empty one.
    enum FilesReason: Hashable, Sendable {
        /// FlowDown keeps its data in iCloud, and this extension gets no iCloud container.
        case iCloudUnavailable
        /// FlowDown has not said yet where its data is, and there is none to fall back to.
        case notOpenedYet
        /// The data area, or a folder in it, is there but cannot be read.
        case dataUnreadable(FilesErrorCause)
        /// The folder is in iCloud, and what is in it is not known here yet.
        case folderNotDownloaded(URL)
        /// The key in a model file cannot be taken out, so the file is not handed out.
        case modelKeepsKey
        case modelDamaged
        case modelUnreadable(FilesErrorCause)

        /// For the log: which reason, without paths, names or contents.
        var logText: String {
            switch self {
            case .iCloudUnavailable: "FlowDown uses iCloud, but the extension gets no iCloud container"
            case .notOpenedYet: "no published state and no local data"
            case let .dataUnreadable(cause): "the data area cannot be read: \(cause.text)"
            case .folderNotDownloaded: "a folder is not downloaded from iCloud"
            case .modelKeepsKey: "a model file keeps a key that cannot be taken out"
            case .modelDamaged: "a model file is damaged"
            case let .modelUnreadable(cause): "a model file cannot be read: \(cause.text)"
            }
        }

        /// The error Files gets. For a folder, Files shows only texts of its own, picked by the error's domain and code, so
        /// each cause takes the code whose text comes closest. The exact reason is in the log.
        func error(_ text: FilesText) -> NSError {
            switch self {
            case .iCloudUnavailable:
                // "You don't have permission to see its contents."
                CocoaError(.fileReadNoPermission) as NSError
            case .notOpenedYet:
                // "You need to authenticate in the FlowDown app", with a button that opens FlowDown, which then says where
                // its data is.
                NSFileProviderError(.notAuthenticated) as NSError
            case .dataUnreadable:
                // "An unknown error."
                NSFileProviderError(.cannotSynchronize) as NSError
            case .folderNotDownloaded:
                // "The connection to the server timed out."
                NSFileProviderError(.serverUnreachable) as NSError
            case .modelKeepsKey:
                Self.modelError(text.modelKeepsKey)
            case .modelDamaged:
                Self.modelError(text.modelDamaged)
            case let .modelUnreadable(cause):
                Self.modelError(text.modelUnreadable(cause))
            }
        }

        private static func modelError(_ sentence: String) -> NSError {
            NSError(
                domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.cannotSynchronize.rawValue,
                userInfo: [NSLocalizedDescriptionKey: sentence],
            )
        }
    }

    /// The domain and code of a system error, for the log and for the sentence about a model file.
    struct FilesErrorCause: Hashable, Sendable {
        let domain: String
        let code: Int

        var text: String { "\(domain) \(code)" }

        init(domain: String, code: Int) {
            self.domain = domain
            self.code = code
        }

        /// Cocoa's "unknown read error" says nothing, so the error below it is taken when there is one.
        init(_ error: Error) {
            let error = error as NSError
            if error.domain == NSCocoaErrorDomain, error.code == CocoaError.fileReadUnknown.rawValue,
               let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
            {
                self.init(underlying)
            } else {
                self.init(domain: error.domain, code: error.code)
            }
        }

        /// The file or folder is in iCloud and not downloaded, and the read was not allowed to download it
        /// (`DataAreaItems.withoutMaterializing`).
        var isNotDownloaded: Bool { domain == NSPOSIXErrorDomain && code == Int(EDEADLK) }
    }

    /// The extension's words for Files, in the language FlowDown itself runs in.
    struct FilesText {
        private let bundle: Bundle
        let localization: String

        init(language: String?, bundle: Bundle) {
            self.bundle = bundle
            localization = Self.localization(for: language, in: bundle)
        }

        /// The shipped language closest to `language` (`zh-TW` and `zh-HK` are `zh-Hant`, `en-GB` is `en`), English when
        /// there is none.
        static func localization(for language: String?, in bundle: Bundle) -> String {
            let shipped = bundle.localizations.filter { $0 != "Base" && $0 != "en" }.sorted()
            guard let language, !language.isEmpty else { return "en" }
            let tag = language.replacingOccurrences(of: "_", with: "-")
            return Bundle.preferredLocalizations(from: ["en"] + shipped, forPreferences: [tag]).first ?? "en"
        }

        /// FlowDown's name, which is also the name of its location in Files.
        var productName: String { SharedFiles.displayName(bundle: bundle, localization: localization) }

        func folderName(_ kind: MappedRootKind) -> String {
            switch kind {
            case .conversations: string("Conversations")
            case .cloudModels: string("Cloud Models")
            case .localModels: string("Local Models")
            }
        }

        var modelKeepsKey: String { string("This model file still contains a key. Open the model in FlowDown and save it again.") }
        var modelDamaged: String { string("This model file is damaged.") }
        func modelUnreadable(_ cause: FilesErrorCause) -> String {
            String(format: string("This model file can't be read (%@)."), cause.text)
        }

        private func string(_ key: String) -> String {
            guard let path = bundle.path(forResource: localization, ofType: "lproj"), let lproj = Bundle(path: path) else { return key }
            return lproj.localizedString(forKey: key, value: key, table: "Localizable")
        }
    }

#endif
