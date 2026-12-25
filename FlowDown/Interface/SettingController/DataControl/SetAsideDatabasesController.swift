import Storage
import UIKit

extension SettingController.SettingContent {
    /// The databases 5.x set aside. The conversations of the chosen one that are missing are added; it stays where it is.
    class SetAsideDatabasesController: SettingPageController {
        private let databases: [SetAsideDatabase]
        /// Reads the whole file. Replaced by tests.
        var readDatabase: @Sendable (LegacySQLiteReader) throws -> Void = { _ = try $0.legacyReadableConversations() }

        init(databases: [SetAsideDatabase]) {
            self.databases = databases
            super.init(title: "Try Recovering Database")
        }

        override func setupContentViews() {
            super.setupContentViews()
            addSeparator()
            for database in databases {
                let date = database.date.formatted(date: .abbreviated, time: .shortened)
                let size = ByteCountFormatter.string(fromByteCount: database.size, countStyle: .file)
                addActionRow(icon: "cylinder.split.1x2", title: "\(date)", description: "\(size)") { [weak self] _ in self?.check(database) }
            }
            addFooter("Add the conversations in a database that FlowDown set aside earlier. Your current data will not be changed.")
        }

        /// The row in Maintenance is hidden meanwhile, but this page may be open since before.
        private func mayStart() -> Bool {
            guard DataAreaMigrationCoordinator.shared.isMovingOldData else { return true }
            presentSettingAlert(title: "Moving Your Data", message: "", allowSimpleDispose: true)
            return false
        }

        func check(_ database: SetAsideDatabase) {
            guard mayStart() else { return }
            let read = readDatabase
            Indicator.progress(title: "Checking...", controller: self) { [weak self] completion in
                // Checking reads the whole file: the same reader goes on.
                let reader = LegacySQLiteReader(databaseDir: database.directory, readsDamaged: true)
                do {
                    // This closure is on the main thread.
                    try await Task.detached(priority: .userInitiated) { try read(reader) }.value
                } catch let error as LegacySQLiteError where !error.isTemporary {
                    Logger.app.errorFile("[SetAside] cannot open \(database.directory.lastPathComponent): \(error.logCode)")
                    await completion { [weak self] in
                        self?.presentSettingAlert(
                            title: "Unable to Open This Database",
                            message: "This database is damaged or isn't a FlowDown database. Nothing was changed.",
                            allowSimpleDispose: true,
                        )
                    }
                    return
                }
                await completion { [weak self] in
                    self?.presentSettingAlert(
                        title: "Recover This Database?",
                        message: "Add the conversations in a database that FlowDown set aside earlier. Your current data will not be changed.",
                        confirmTitle: "Recover", cancelTitle: "Cancel",
                        onCancel: { reader.close() },
                        onConfirm: { [weak self] in self?.recover(from: reader) },
                    )
                }
            }
        }

        private func recover(from reader: LegacySQLiteReader) {
            guard mayStart() else { return reader.close() }
            Indicator.progress(title: "Recovering...", controller: self) { [weak self] completion in
                defer { reader.close() }
                let result = try await DataAreaMigrationCoordinator.shared.addMissingConversations(from: reader)
                await completion { [weak self] in
                    let texts = Self.texts(for: result)
                    self?.presentSettingAlert(title: "\(texts.title)", message: "\(texts.message ?? "")", allowSimpleDispose: true)
                }
            }
        }

        static func texts(for result: SetAsideDatabaseImporter.Result) -> (title: String, message: String?) {
            let title = switch result.added {
            case 0: String(localized: "Nothing new")
            case 1: String(localized: "1 conversation added")
            default: String(format: String(localized: "%lld conversations added"), result.added)
            }
            var notes = LegacyDatabaseDamage.notes(unreadable: result.unreadable, isDamaged: result.isDamaged)
            switch result.leftToMigration {
            case 0: break
            case 1: notes.append(String(localized: "1 conversation was not added because it is still in the old data. Try Migrate Data in Maintenance first."))
            default: notes.append(String(format: String(localized: "%lld conversations were not added because they are still in the old data. Try Migrate Data in Maintenance first."), result.leftToMigration))
            }
            return (title, notes.isEmpty ? nil : notes.joined(separator: "\n"))
        }
    }
}
