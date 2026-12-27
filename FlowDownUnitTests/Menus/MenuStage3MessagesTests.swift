import Combine
@preconcurrency @testable import FlowDown
import Foundation
import ListViewKit
import MarkdownView
import OrderedCollections
import Storage
import Testing
import UIKit
import UniformTypeIdentifiers

@MainActor
private final class Stage3EditorDelegateSpy: RichEditorView.Delegate {
    var isReadOnly = false
    var modelIdentifier: String?
    var supportsToolCall = true
    var storedObject: RichEditorView.Object?
    var builtToolsMenusCount = 0
    private(set) var errors: [String] = []

    func onRichEditorSubmit(object _: RichEditorView.Object, completion: @escaping (Bool) -> Void) { completion(true) }
    func onRichEditorError(_ error: String) { errors.append(error) }
    func onRichEditorVisualInputHint(attachments _: [RichEditorView.Object.Attachment], modelIdentifier _: String) -> String? { nil }
    func onRichEditorRequestObjectForRestore() -> RichEditorView.Object? { storedObject }
    func onRichEditorUpdateObject(object: RichEditorView.Object) { storedObject = object }
    func onRichEditorRequestAutomaticModelSelection() {}
    func onRichEditorRequestCurrentModelName() -> String? { modelIdentifier }
    func onRichEditorRequestCurrentModelIdentifier() -> String? { modelIdentifier }
    func onRichEditorBuildModelSelectionMenu(completion _: @escaping () -> Void) -> [UIMenuElement] { [] }
    func onRichEditorCheckIfModelSupportsToolCall(_: String) -> Bool { supportsToolCall }
    func onRichEditorIsReadOnly() -> Bool { isReadOnly }

    func onRichEditorBuildAlternativeToolsMenu(isEnabled: Bool, requestReload: @escaping (Bool) -> Void) -> [UIMenuElement] {
        builtToolsMenusCount += 1
        return [
            UIAction(title: "Enabled", state: isEnabled ? .on : .off) { _ in
                requestReload(!isEnabled)
            },
        ]
    }
}

@MainActor
private final class MockDragSession: NSObject, UIDragSession {
    let items: [UIDragItem]
    var localContext: Any?
    let allowsMoveOperation = true
    let isRestrictedToDraggingApplication = false

    init(items: [UIDragItem]) {
        self.items = items
        super.init()
    }

    func location(in _: UIView) -> CGPoint { .zero }

    func hasItemsConforming(toTypeIdentifiers typeIdentifiers: [String]) -> Bool {
        items.contains { item in
            typeIdentifiers.contains { item.itemProvider.hasItemConformingToTypeIdentifier($0) }
        }
    }

    func canLoadObjects(ofClass aClass: any NSItemProviderReading.Type) -> Bool {
        items.contains { $0.itemProvider.canLoadObject(ofClass: aClass) }
    }
}

@MainActor
private final class MockDropSession: NSObject, UIDropSession {
    let items: [UIDragItem]
    let localDragSession: (any UIDragSession)?
    let allowsMoveOperation = true
    let isRestrictedToDraggingApplication = false
    var progressIndicatorStyle: UIDropSessionProgressIndicatorStyle = .default
    nonisolated let progress = Progress(totalUnitCount: 1)

    init(items: [UIDragItem], localDragSession: (any UIDragSession)? = nil) {
        self.items = items
        self.localDragSession = localDragSession
        super.init()
    }

    func location(in _: UIView) -> CGPoint { .zero }

    func hasItemsConforming(toTypeIdentifiers typeIdentifiers: [String]) -> Bool {
        items.contains { item in
            typeIdentifiers.contains { item.itemProvider.hasItemConformingToTypeIdentifier($0) }
        }
    }

    func canLoadObjects(ofClass aClass: any NSItemProviderReading.Type) -> Bool {
        items.contains { $0.itemProvider.canLoadObject(ofClass: aClass) }
    }

    func loadObjects(
        ofClass _: any NSItemProviderReading.Type,
        completion: @escaping ([any NSItemProviderReading]) -> Void,
    ) -> Progress {
        completion([])
        return progress
    }
}

@Suite(.serialized)
@MainActor
struct MenuStage3MessagesTests {
    // MARK: - Helpers

    private static func makeImageItem(
        width: CGFloat = 160,
        height: CGFloat = 120,
        name: String = "photo.png",
        color: UIColor = .systemBlue,
    ) -> AttachmentsBar.Item {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let data = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: CGSize(width: width, height: height)))
        }.pngData() ?? Data()
        return AttachmentsBar.Item(
            type: .image,
            name: name,
            previewImage: data,
            imageRepresentation: data,
            textRepresentation: "",
            storageSuffix: "\(UUID().uuidString).png",
        )
    }

    private static func makeTextFileItem(name: String = "notes.md", content: String = "# Hello") -> AttachmentsBar.Item {
        AttachmentsBar.Item(
            type: .text,
            name: name,
            previewImage: Data(),
            imageRepresentation: Data(),
            textRepresentation: content,
            storageSuffix: "\(UUID().uuidString).md",
        )
    }

    private static func collectActions(_ element: UIMenuElement) -> [UIAction] {
        if let action = element as? UIAction {
            return [action]
        }
        if let menu = element as? UIMenu {
            return menu.children.flatMap(collectActions)
        }
        return []
    }

    private static func collectNonInlineSubmenuTitles(_ element: UIMenuElement) -> [String] {
        guard let menu = element as? UIMenu else { return [] }
        var titles: [String] = []
        if !menu.options.contains(.displayInline), !menu.title.isEmpty {
            titles.append(menu.title)
        }
        for child in menu.children {
            titles.append(contentsOf: collectNonInlineSubmenuTitles(child))
        }
        return titles
    }

    private static func descendants<V: UIView>(of view: UIView, _: V.Type) -> [V] {
        view.subviews.flatMap { sub in [sub as? V].compactMap { $0 } + descendants(of: sub, V.self) }
    }

    // MARK: - 1. Message Row Menus, Icons, Confirmations, Read-Only Guard & Hint

    @Test
    func messageContextMenuFlatteningIconsConfirmationsReadOnlyGuardAndHint() async throws {
        try await withTemporarySession { session in
            let userMsg = session.addUser("First prompt")
            let assistantMsg = session.addAssistant("First reply")
            let imageOnlyAssistant = session.addAssistant("")
            session.addAttachments([Self.makeImageItem(name: "chart.png")], to: imageOnlyAssistant)
            let hintMsg = session.appendNewMessage(role: .hint) {
                $0.update(\.document, to: "Compressed chat")
            }

            try withWindow(size: CGSize(width: 600, height: 800)) { window, _ in
                let editor = RichEditorView()
                editor.frame = CGRect(x: 0, y: 650, width: 600, height: 120)
                window.addSubview(editor)

                let list = MessageListView()
                list.session = session
                list.frame = CGRect(x: 0, y: 0, width: 600, height: 640)
                window.addSubview(list)

                let entries = list.entries(from: session.messages, isExecuting: false)
                list.listView.apply(entries)
                list.layoutIfNeeded()
                list.listView.layoutIfNeeded()

                let userEntry = try #require(entries.first {
                    if case let .userContent(id, _, _) = $0 { return id == userMsg.objectId }
                    return false
                })
                let assistantEntry = try #require(entries.first {
                    if case let .aiContent(id, _, _) = $0 { return id == assistantMsg.objectId }
                    return false
                })
                let imageOnlyEntry = try #require(entries.first {
                    if case let .aiContent(id, _, _) = $0 { return id == imageOnlyAssistant.objectId }
                    return false
                })
                let hintEntry = try #require(entries.first {
                    if case let .hint(id, _) = $0 { return id == "message.\(hintMsg.objectId)" }
                    return false
                })

                let userRow = try #require(list.listView.rowView(for: userEntry.id) as? UserMessageView)
                let userMenu = try #require(list.contextMenu(for: userEntry, referenceView: userRow))
                let userActions = Self.collectActions(userMenu)
                let userTitles = Set(userActions.map(\.title))
                let userSubmenus = Self.collectNonInlineSubmenuTitles(userMenu)

                // Flattened: no "More" submenu, 1-level Rewrite submenu present.
                #expect(!userSubmenus.contains(String(localized: "More")))
                #expect(userSubmenus.contains(String(localized: "Rewrite")))

                // Fixed & differentiated icons.
                let retryAction = try #require(userActions.first { $0.title == String(localized: "Retry") })
                let redoAction = try #require(userActions.first { $0.title == String(localized: "Redo (Edit)") })
                let shareAction = try #require(userActions.first { $0.title == String(localized: "Share") })
                let deleteAction = try #require(userActions.first { $0.title == String(localized: "Delete") })
                let deleteAfterAction = try #require(userActions.first { $0.title == String(localized: "Delete w/ After") })

                #expect(retryAction.image == UIImage(systemName: "arrow.clockwise"))
                #expect(redoAction.image == UIImage(systemName: "arrow.uturn.backward"))
                #expect(retryAction.image != redoAction.image)
                #expect(shareAction.image == UIImage(systemName: "square.and.arrow.up"))
                #expect(deleteAction.image == UIImage(systemName: "trash"))
                #expect(deleteAfterAction.image == UIImage(systemName: "trash.slash"))
                #expect(deleteAction.image != deleteAfterAction.image)
                #expect(deleteAction.attributes.contains(.destructive))
                #expect(deleteAfterAction.attributes.contains(.destructive))
                #expect(userTitles.contains(String(localized: "Copy")))
                #expect(userTitles.contains(String(localized: "View Raw")))
                #expect(userTitles.contains(String(localized: "Copy as Image")))
                #expect(userTitles.contains(String(localized: "Edit")))

                // Following count matches visible rows strictly after userEntry (assistantMsg + imageOnlyAssistant = 2).
                let resolvedUser = try #require(MessageMenuExecutor.subjectAndFacts(for: userEntry, in: list))
                if case let .message(ref) = resolvedUser.subject {
                    #expect(ref.followingMessageCount == 2)
                    let plan = MenuPlanner.plan(subject: resolvedUser.subject, place: resolvedUser.place, surface: .contextMenu, facts: resolvedUser.facts)
                    let deleteItems = plan.sections.last?.compactMap { node -> MenuPlanItem? in
                        if case let .item(item) = node { return item }
                        return nil
                    } ?? []
                    #expect(deleteItems.count == 2)
                    #expect(deleteItems.allSatisfy { $0.confirms })
                    #expect(deleteItems.last?.confirmation?.message.contains("3") == true)
                } else {
                    Issue.record("Expected .message subject for user entry")
                }

                // VoiceOver custom actions populated on row and cleared on prepareForReuse.
                #expect((userRow.accessibilityCustomActions?.isEmpty) == false)
                #expect(userRow.accessibilityCustomActions?.contains { $0.name == String(localized: "Copy") } == true)
                userRow.prepareForReuse()
                #expect(userRow.accessibilityCustomActions == nil)

                // Pure-image assistant message (last row): omits text actions & omits Delete w/ After.
                let imageOnlyMenu = try #require(list.contextMenu(for: imageOnlyEntry, referenceView: nil))
                let imageOnlyTitles = Set(Self.collectActions(imageOnlyMenu).map(\.title))
                #expect(imageOnlyTitles == [
                    String(localized: "Retry"),
                    String(localized: "Copy as Image"),
                    String(localized: "Delete"),
                ])

                // Hint message returns nil menu.
                #expect(list.contextMenu(for: hintEntry, referenceView: nil) == nil)

                // 6.0 failed-migration read-only guard: ZERO mutating actions on message menus.
                session.readOnlyMigrationFallback.send(true)
                defer { session.readOnlyMigrationFallback.send(false) }

                let readOnlyAssistantMenu = try #require(list.contextMenu(for: assistantEntry, referenceView: nil))
                let readOnlyAssistantTitles = Set(Self.collectActions(readOnlyAssistantMenu).map(\.title))
                let readOnlySubmenus = Self.collectNonInlineSubmenuTitles(readOnlyAssistantMenu)
                #expect(readOnlyAssistantTitles == [
                    String(localized: "Copy"),
                    String(localized: "View Raw"),
                    String(localized: "Copy as Image"),
                    String(localized: "Share"),
                ])
                #expect(!readOnlySubmenus.contains(String(localized: "Rewrite")))

                let readOnlyImageMenu = try #require(list.contextMenu(for: imageOnlyEntry, referenceView: nil))
                let readOnlyImageTitles = Set(Self.collectActions(readOnlyImageMenu).map(\.title))
                #expect(readOnlyImageTitles == [String(localized: "Copy as Image")])

                // Defensive executor guard refuses deletion in read-only mode.
                let countBefore = session.messages.count
                MessageMenuExecutor.perform(
                    MenuLayout.item(.deleteMessage),
                    subject: .message(MenuMessageRef(id: assistantMsg.objectId, conversationID: session.id, role: .assistant)),
                    in: list,
                )
                MessageMenuExecutor.perform(
                    MenuLayout.item(.deleteMessageAndAfter),
                    subject: .message(MenuMessageRef(id: userMsg.objectId, conversationID: session.id, role: .user)),
                    in: list,
                )
                #expect(session.messages.count == countBefore)
            }
        }
    }

    // MARK: - 2. Tool Attachments Row Menu & Multi-File Exporter

    @Test
    func toolAttachmentsRowMenuReflectsSingleVsMultipleImagesAndStagesMultiFileExport() async throws {
        try await withTemporarySession { session in
            let toolOne = session.addTool("flowdown_script", state: 1, message: "1 image")
            let img1 = Self.makeImageItem(name: "plot.png", color: .systemRed)
            session.addAttachments([img1], to: toolOne)

            let toolTwo = session.addTool("flowdown_script", state: 1, message: "2 images")
            let img2 = Self.makeImageItem(name: "plot.png", color: .systemGreen)
            let img3 = Self.makeImageItem(name: "summary.png", color: .systemPurple)
            session.addAttachments([img2, img3], to: toolTwo)

            let list = MessageListView()
            list.session = session
            let entries = list.entries(from: session.messages, isExecuting: false)
            let toolEntries = entries.filter {
                if case .toolAttachments = $0 { return true }
                return false
            }
            #expect(toolEntries.count == 2)

            let singleMenu = try #require(list.contextMenu(for: toolEntries[0], referenceView: nil))
            let singleTitles = Self.collectActions(singleMenu).map(\.title)
            #expect(singleTitles == [
                String(localized: "Copy as Image"),
                String(localized: "Share"),
            ])

            let multiMenu = try #require(list.contextMenu(for: toolEntries[1], referenceView: nil))
            let multiTitles = Self.collectActions(multiMenu).map(\.title)
            #expect(multiTitles == [
                String(localized: "Copy as Image"),
                String(localized: "Save All Images"),
                String(localized: "Share"),
            ])

            // Multi-file staging handles colliding filenames cleanly.
            let files = [img1, img2, img3].compactMap(MessageMenuExecutor.exportFile(for:))
            #expect(files.count == 3)
            let exporter = DisposableExporter.make(files: files, title: "Save All Images")
            #expect(exporter != nil)
        }
    }

    // MARK: - 3. Single Attachment Tile Menu, Drag Item, File Chips & Import to Editor

    @Test
    func attachmentTileContextMenuDragItemFileChipsAndImportToInput() async throws {
        try await withTemporarySession { session in
            let imageItem = Self.makeImageItem(name: "architecture.png")
            let fileItem = Self.makeTextFileItem(name: "spec.md", content: "# Architecture Spec")
            var addedItems: [AttachmentsBar.Item] = []

            let attachmentsView = MessageAttachmentsView()
            attachmentsView.frame = CGRect(x: 0, y: 0, width: 400, height: 280)
            attachmentsView.previewHeightLimit = 180
            attachmentsView.displayScale = 2
            attachmentsView.menuContext = MessageAttachmentMenuContext(
                messageID: "msg-1",
                conversationID: session.id,
                isFailedMigrationReadOnly: false,
                onAddToInput: { addedItems.append($0) },
                viewControllerProvider: { nil },
            )
            attachmentsView.show([imageItem, fileItem], animated: false)
            attachmentsView.layoutIfNeeded()

            let grid = try #require(Self.descendants(of: attachmentsView, MessageImageGrid.self).first)
            #expect(grid.tiles.count == 1)
            #expect(grid.tileInteractions.count == 1)
            let tile = grid.tiles[0]
            let tileInteraction = grid.tileInteractions[0]

            // Image tile has both UIContextMenuInteraction and UIDragInteraction.
            #expect(tile.interactions.contains { $0 is UIContextMenuInteraction })
            #expect(tile.interactions.contains { $0 is UIDragInteraction })

            // Single-tile context menu has stable MenuItemID and expected actions.
            let menuInteraction = try #require(tile.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
            let config = try #require(
                tileInteraction.contextMenuInteraction(menuInteraction, configurationForMenuAtLocation: .zero),
            )
            let itemID = try #require(MenuItemID(identifier: config.identifier))
            #expect(itemID == MenuItemID.attachment(imageItem.id.uuidString))

            let writablePlan = MenuPlanner.plan(
                subject: .messageAttachment(tileInteraction.attachmentRef),
                place: MenuPlace(screen: .messageAttachmentTile),
                surface: .contextMenu,
                facts: MenuFacts(isFailedMigrationReadOnly: false),
            )
            #expect(writablePlan.outline == "«architecture.png» [Quick Look|Copy Image|Share|Add to Input]")

            // VoiceOver actions exclude Quick Look (tile tap already opens Quick Look).
            let a11yNames = (tile.accessibilityCustomActions ?? []).map(\.name)
            #expect(!a11yNames.contains(String(localized: "Quick Look")))
            #expect(a11yNames == [
                String(localized: "Copy Image"),
                String(localized: "Share"),
                String(localized: "Add to Input"),
            ])

            // Executing Add to Input delivers the attachment via context callback.
            tileInteraction.menuHost.execute(MenuLayout.item(.addAttachmentToInput), subject: .messageAttachment(tileInteraction.attachmentRef))
            #expect(addedItems.count == 1 && addedItems.first?.id == imageItem.id)

            // Drag item carries MenuDraggedMessageAttachment localObject and image data provider.
            let dragInteraction = try #require(tile.interactions.compactMap { $0 as? UIDragInteraction }.first)
            let dragItems = tileInteraction.dragInteraction(dragInteraction, itemsForBeginning: MockDragSession(items: []))
            #expect(dragItems.count == 1)
            let dragged = try #require(dragItems.first?.localObject as? MenuDraggedMessageAttachment)
            #expect(dragged.item.id == imageItem.id)
            #expect(dragged.conversationID == session.id)
            #expect(dragged.messageID == "msg-1")
            #expect(dragItems.first?.itemProvider.hasItemConformingToTypeIdentifier(UTType.image.identifier) == true)

            // File chip bar (isDeletable == false) exposes MenuHost context menu and VoiceOver actions.
            let filesBar = attachmentsView.filesBar
            #expect(filesBar.isDeletable == false)
            let fileIndexPath = try #require(filesBar.indexPath(for: fileItem.id))
            let fileConfig = try #require(
                filesBar.collectionView(filesBar.collectionView, contextMenuConfigurationForItemAt: fileIndexPath, point: .zero),
            )
            #expect(MenuItemID(identifier: fileConfig.identifier) == MenuItemID.attachment(fileItem.id.uuidString))
            let fileA11y = filesBar.accessibilityCustomActionsProvider?(fileItem) ?? []
            #expect(fileA11y.map(\.name) == [
                String(localized: "Share"),
                String(localized: "Add to Input"),
            ])

            // Read-only conversation omits Add to Input on both image tiles and file chips.
            attachmentsView.menuContext = MessageAttachmentMenuContext(
                messageID: "msg-1",
                conversationID: session.id,
                isFailedMigrationReadOnly: true,
                onAddToInput: { addedItems.append($0) },
                viewControllerProvider: { nil },
            )
            let readOnlyTileA11y = (grid.tiles[0].accessibilityCustomActions ?? []).map(\.name)
            #expect(!readOnlyTileA11y.contains(String(localized: "Add to Input")))
            #expect(readOnlyTileA11y == [
                String(localized: "Copy Image"),
                String(localized: "Share"),
            ])
            let readOnlyFileA11y = (filesBar.accessibilityCustomActionsProvider?(fileItem) ?? []).map(\.name)
            #expect(readOnlyFileA11y == [String(localized: "Share")])

            // editor.importMessageAttachment stages into editor.storage and inserts into attachmentsBar.
            try withTemporaryStorage { storage in
                let spy = Stage3EditorDelegateSpy()
                let editor = RichEditorView()
                editor.delegate = spy
                editor.storage = storage

                let importedImage = try #require(editor.importMessageAttachment(imageItem))
                #expect(importedImage.id != imageItem.id)
                #expect(FileManager.default.fileExists(atPath: storage.absoluteURL(importedImage.storageSuffix).path))
                #expect(editor.attachmentsBar.attachments[importedImage.id] != nil)

                let importedFile = try #require(editor.importMessageAttachment(fileItem))
                #expect(FileManager.default.fileExists(atPath: storage.absoluteURL(importedFile.storageSuffix).path))
                #expect(editor.attachmentsBar.attachments.count == 2)

                // Read-only editor rejects importMessageAttachment.
                spy.isReadOnly = true
                #expect(editor.importMessageAttachment(imageItem) == nil)
                #expect(editor.attachmentsBar.attachments.count == 2)
            }
        }
    }

    @Test
    func attachmentGridPreservesInteractionsAcrossSameScopeReconfigures() throws {
        let imageA = Self.makeImageItem(name: "chart-a.png", color: .systemBlue)
        let imageB = Self.makeImageItem(name: "chart-b.png", color: .systemTeal)
        let fileItem = Self.makeTextFileItem(name: "notes.txt", content: "notes")
        var closureLog: [String] = []

        let attachmentsView = MessageAttachmentsView()
        attachmentsView.frame = CGRect(x: 0, y: 0, width: 400, height: 280)
        attachmentsView.previewHeightLimit = 180
        attachmentsView.displayScale = 2
        attachmentsView.menuContext = MessageAttachmentMenuContext(
            messageID: "msg-stable",
            conversationID: "conv-stable",
            isFailedMigrationReadOnly: false,
            onAddToInput: { _ in closureLog.append("first") },
            viewControllerProvider: { nil },
        )
        attachmentsView.show([imageA, imageB, fileItem], animated: false)
        attachmentsView.layoutIfNeeded()

        let grid = try #require(Self.descendants(of: attachmentsView, MessageImageGrid.self).first)
        #expect(grid.tiles.count == 2)
        #expect(grid.tileInteractions.count == 2)

        let initialControllers = grid.tileInteractions
        let initialMenuInteractions = try grid.tiles.map {
            try #require($0.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        }
        let initialDragInteractions = try grid.tiles.map {
            try #require($0.interactions.compactMap { $0 as? UIDragInteraction }.first)
        }

        // Calling show(sameImages) must not detach or recreate UIContextMenuInteraction / UIDragInteraction.
        grid.show([imageA, imageB])
        for index in 0 ..< 2 {
            #expect(grid.tileInteractions[index] === initialControllers[index])
            let currentMenu = try #require(grid.tiles[index].interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
            let currentDrag = try #require(grid.tiles[index].interactions.compactMap { $0 as? UIDragInteraction }.first)
            #expect(currentMenu === initialMenuInteractions[index])
            #expect(currentDrag === initialDragInteractions[index])
        }

        // Re-applying menuContext with the same scope keeps exact interaction instances and refreshes closures in-place.
        attachmentsView.menuContext = MessageAttachmentMenuContext(
            messageID: "msg-stable",
            conversationID: "conv-stable",
            isFailedMigrationReadOnly: false,
            onAddToInput: { _ in closureLog.append("second") },
            viewControllerProvider: { nil },
        )
        for index in 0 ..< 2 {
            #expect(grid.tileInteractions[index] === initialControllers[index])
            let currentMenu = try #require(grid.tiles[index].interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
            let currentDrag = try #require(grid.tiles[index].interactions.compactMap { $0 as? UIDragInteraction }.first)
            #expect(currentMenu === initialMenuInteractions[index])
            #expect(currentDrag === initialDragInteractions[index])
        }

        // Triggering Add to Input invokes the refreshed closure rather than the stale initial closure.
        grid.tileInteractions[0].menuHost.execute(
            MenuLayout.item(.addAttachmentToInput),
            subject: .messageAttachment(grid.tileInteractions[0].attachmentRef),
        )
        #expect(closureLog == ["second"])

        // Changing scope (e.g. read-only flip) rebuilds interactions and updates VoiceOver actions.
        attachmentsView.menuContext = MessageAttachmentMenuContext(
            messageID: "msg-stable",
            conversationID: "conv-stable",
            isFailedMigrationReadOnly: true,
            onAddToInput: { _ in closureLog.append("third") },
            viewControllerProvider: { nil },
        )
        #expect(grid.tileInteractions[0] !== initialControllers[0])
        let updatedMenu = try #require(grid.tiles[0].interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        #expect(updatedMenu !== initialMenuInteractions[0])
        let readOnlyA11y = (grid.tiles[0].accessibilityCustomActions ?? []).map(\.name)
        #expect(!readOnlyA11y.contains(String(localized: "Add to Input")))
    }

    // MARK: - 4. TraceSearchController Context Menu, Security Guard, VoiceOver & Freeze

    @Test
    func traceSearchControllerMenuHostSecurityVoiceOverSafePreviewAndFreeze() throws {
        let webResult = Message.WebSearchStatus.SearchResult(
            title: "Swift Documentation",
            url: URL(string: "https://swift.org/documentation/")!,
        )
        let deepLinkResult = Message.WebSearchStatus.SearchResult(
            title: "Internal Deep Link",
            url: URL(string: "flowdown://conversation/abc")!,
        )
        let initialSearch = TraceSearch(
            queries: ["swift docs"],
            status: "Browsed 2 website(s)",
            sources: [webResult, deepLinkResult],
        )

        let controller = TraceSearchController(stepID: "WebSearch.1", search: initialSearch, title: "Web Search")
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 400, height: 600)
        controller.tableView.reloadData()
        controller.view.layoutIfNeeded()

        // Section 0 (query row) has no context menu and no VoiceOver custom actions.
        let queryPath = IndexPath(row: 0, section: 0)
        #expect(controller.tableView(controller.tableView, contextMenuConfigurationForRowAt: queryPath, point: .zero) == nil)
        let queryCell = controller.tableView(controller.tableView, cellForRowAt: queryPath)
        #expect(queryCell.accessibilityCustomActions == nil)

        // Web URL row has stable MenuItemID, View/Share/Open in Default Browser, and VoiceOver excluding View.
        let webPath = IndexPath(row: 0, section: 1)
        let webConfig = try #require(
            controller.tableView(controller.tableView, contextMenuConfigurationForRowAt: webPath, point: .zero),
        )
        #expect(MenuItemID(identifier: webConfig.identifier) == MenuItemID.traceSource(webResult.url.absoluteString))
        let webCell = controller.tableView(controller.tableView, cellForRowAt: webPath)
        let webA11yNames = (webCell.accessibilityCustomActions ?? []).map(\.name)
        #expect(webA11yNames == [
            String(localized: "Share"),
            String(localized: "Open in Default Browser"),
        ])

        // Non-web URL row preserves security check: ONLY Share (never View or Open in Default Browser).
        let deepLinkPath = IndexPath(row: 1, section: 1)
        let deepLinkConfig = try #require(
            controller.tableView(controller.tableView, contextMenuConfigurationForRowAt: deepLinkPath, point: .zero),
        )
        #expect(MenuItemID(identifier: deepLinkConfig.identifier) == MenuItemID.traceSource(deepLinkResult.url.absoluteString))
        let deepLinkCell = controller.tableView(controller.tableView, cellForRowAt: deepLinkPath)
        #expect((deepLinkCell.accessibilityCustomActions ?? []).map(\.name) == [String(localized: "Share")])

        // Detached controller returns nil preview safely.
        #expect(
            controller.tableView(controller.tableView, previewForHighlightingContextMenuWithConfiguration: webConfig) == nil,
        )

        // Attached controller returns valid preview and freezes updates while context menu is displayed.
        try withWindow(size: CGSize(width: 400, height: 600), makeKey: true) { _, rootVC in
            rootVC.addChild(controller)
            controller.view.frame = rootVC.view.bounds
            rootVC.view.addSubview(controller.view)
            controller.didMove(toParent: rootVC)
            controller.tableView.reloadData()
            controller.view.layoutIfNeeded()

            let preview = controller.tableView(controller.tableView, previewForHighlightingContextMenuWithConfiguration: webConfig)
            #expect(preview != nil)

            controller.tableView(controller.tableView, willDisplayContextMenu: webConfig, animator: nil)
            #expect(controller.menuHost.isShowingContextMenu == true)

            let thirdResult = Message.WebSearchStatus.SearchResult(
                title: "Apple Developer",
                url: URL(string: "https://developer.apple.com/")!,
            )
            let updatedSearch = TraceSearch(
                queries: ["swift docs"],
                status: "Browsed 3 website(s)",
                sources: [webResult, deepLinkResult, thirdResult],
            )
            controller.show(updatedSearch)
            // Frozen while open: still shows 2 sources.
            #expect(controller.search.sources.count == 2)

            controller.tableView(controller.tableView, willEndContextMenuInteraction: webConfig, animator: nil)
            #expect(controller.menuHost.isShowingContextMenu == false)
            // Flushed after close: now shows 3 sources.
            #expect(controller.search.sources.count == 3)
        }
    }

    // MARK: - 5. QuickSettingBar Weak-Reference Deallocation & Menu Stability

    @Test
    func quickSettingBarReleasesCleanlyWithoutRetainCycleAndKeepsMenuIdentity() async {
        let savedToolsEnabled = QuickSettingBar.toolsEnabledValue
        defer { QuickSettingBar.toolsEnabledValue = savedToolsEnabled }

        // Standalone QuickSettingBar and its menu button deallocate cleanly after reloadToolsState calls.
        weak var weakStandaloneBar: QuickSettingBar?
        weak var weakStandaloneToggle: BlockButton?
        autoreleasepool {
            let bar = QuickSettingBar()
            weakStandaloneBar = bar
            weakStandaloneToggle = bar.toolsToggle

            let initialToolsMenu = bar.toolsToggle.menu
            let initialModelMenu = bar.modelPicker.menu
            #expect(initialToolsMenu != nil)
            #expect(initialModelMenu != nil)
            #expect(bar.toolsToggle.showsMenuAsPrimaryAction == true)
            #expect(bar.modelPicker.showsMenuAsPrimaryAction == true)

            // Reloading tools state updates value without replacing toolsToggle.menu identity.
            bar.reloadToolsState(true)
            #expect(QuickSettingBar.toolsEnabledValue == true)
            #expect(bar.toolsToggle.menu === initialToolsMenu)

            bar.reloadToolsState(false)
            #expect(QuickSettingBar.toolsEnabledValue == false)
            #expect(bar.toolsToggle.menu === initialToolsMenu)
        }
        #expect(weakStandaloneBar == nil, "QuickSettingBar leaked via strong retain cycle")
        #expect(weakStandaloneToggle == nil, "QuickSettingBar.toolsToggle leaked via menu closure")

        // Editor-hosted QuickSettingBar also releases cleanly once RichEditorView's init task finishes.
        weak var weakHostedBar: QuickSettingBar?
        weak var weakHostedToggle: BlockButton?
        autoreleasepool {
            let spy = Stage3EditorDelegateSpy()
            let editor = RichEditorView()
            editor.delegate = spy
            weakHostedBar = editor.quickSettingBar
            weakHostedToggle = editor.quickSettingBar.toolsToggle
            editor.quickSettingBar.reloadToolsState(true)
            editor.quickSettingBar.reloadToolsState(false)
        }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(weakHostedBar == nil, "Editor-hosted QuickSettingBar leaked")
        #expect(weakHostedToggle == nil, "Editor-hosted QuickSettingBar.toolsToggle leaked")
    }

    // MARK: - 6. Folder Collection, Serial Import Queue & RichEditor Drop Gating

    @Test
    func collectImportableFilesRecursesSkipsHiddenAndEnforcesBatchLimit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-s3-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Hidden file and hidden directory should be skipped.
        try Data("secret".utf8).write(to: root.appendingPathComponent(".DS_Store"))
        let hiddenDir = root.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        try Data("config".utf8).write(to: hiddenDir.appendingPathComponent("config"))

        // Create 25 regular files across root and a nested subfolder.
        let nestedDir = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        for index in 1 ... 12 {
            try Data("root \(index)".utf8).write(to: root.appendingPathComponent(String(format: "a_%02d.txt", index)))
        }
        for index in 1 ... 13 {
            try Data("nested \(index)".utf8).write(to: nestedDir.appendingPathComponent(String(format: "b_%02d.txt", index)))
        }

        let capped = MenuDragDrop.collectImportableFiles(from: root, maxCount: 20)
        #expect(capped.files.count == 20)
        #expect(capped.truncated == true)
        #expect(capped.files.allSatisfy { !$0.lastPathComponent.hasPrefix(".") })
        #expect(capped.files.first?.lastPathComponent == "a_01.txt")
        #expect(capped.files[11].lastPathComponent == "a_12.txt")
        #expect(capped.files[12].lastPathComponent == "b_01.txt")

        let uncapped = MenuDragDrop.collectImportableFiles(from: root, maxCount: 30)
        #expect(uncapped.files.count == 25)
        #expect(uncapped.truncated == false)

        // Empty folder (only hidden file) yields zero files and truncated == false.
        let emptyDir = root.appendingPathComponent("only-hidden")
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        try Data("hidden".utf8).write(to: emptyDir.appendingPathComponent(".hidden"))
        let emptyResult = MenuDragDrop.collectImportableFiles(from: emptyDir, maxCount: 20)
        #expect(emptyResult.files.isEmpty && emptyResult.truncated == false)
    }

    @Test
    func richEditorSerialImportQueuePreventsConcurrentOverlapAndGatesReadOnlyDrops() async throws {
        let storage = TemporaryStorage(id: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage.storageDir) }

        let spy = Stage3EditorDelegateSpy()
        let editor = RichEditorView()
        editor.delegate = spy
        editor.storage = storage

        // 1. Serial queue executes async jobs strictly one at a time in FIFO order.
        var active = 0
        var maxActive = 0
        var order: [String] = []

        for idx in 1 ... 3 {
            editor.importQueue.enqueue {
                active += 1
                maxActive = max(maxActive, active)
                order.append("begin-\(idx)")
                try? await Task.sleep(nanoseconds: 10_000_000)
                order.append("end-\(idx)")
                active -= 1
            }
        }
        await editor.importQueue.waitUntilIdle()
        #expect(maxActive == 1)
        #expect(order == ["begin-1", "end-1", "begin-2", "end-2", "begin-3", "end-3"])

        // 2. Local dragged message attachment is accepted when writable and rejected when read-only.
        let imageItem = Self.makeImageItem(name: "diagram.png")
        let dragItem = MenuHost.dragItem(for: imageItem, conversationID: "conv-1", messageID: "msg-1")
        let localDrag = MockDragSession(items: [dragItem])
        let localDrop = MockDropSession(items: [dragItem], localDragSession: localDrag)
        let dropInteraction = UIDropInteraction(delegate: editor)

        spy.isReadOnly = false
        #expect(editor.dropInteraction(dropInteraction, canHandle: localDrop) == true)
        #expect(editor.dropInteraction(dropInteraction, sessionDidUpdate: localDrop).operation == .copy)

        // Performing the local drop inserts directly into attachmentsBar and stages into storage.
        editor.dropInteraction(dropInteraction, performDrop: localDrop)
        #expect(editor.attachmentsBar.attachments.count == 1)
        let droppedAttachment = try #require(editor.attachmentsBar.attachments.values.first)
        #expect(FileManager.default.fileExists(atPath: storage.absoluteURL(droppedAttachment.storageSuffix).path))

        // Read-only editor rejects local and external drops.
        spy.isReadOnly = true
        #expect(editor.dropInteraction(dropInteraction, canHandle: localDrop) == false)
        #expect(editor.dropInteraction(dropInteraction, sessionDidUpdate: localDrop).operation == .forbidden)

        // External folder drop accepted when writable, rejected when read-only.
        let folderProvider = NSItemProvider()
        folderProvider.registerDataRepresentation(forTypeIdentifier: UTType.folder.identifier, visibility: .all) { completion in
            completion(Data(), nil)
            return nil
        }
        let folderDrop = MockDropSession(items: [UIDragItem(itemProvider: folderProvider)], localDragSession: nil)
        #expect(editor.dropInteraction(dropInteraction, canHandle: folderDrop) == false)

        spy.isReadOnly = false
        #expect(editor.dropInteraction(dropInteraction, canHandle: folderDrop) == true)
        #expect(editor.dropInteraction(dropInteraction, sessionDidUpdate: folderDrop).operation == .copy)

        // Dropped plain text: short appends directly; large (>512) inserts as text attachment.
        let previousLargeRule = EditorBehavior.pasteLargeTextContentAsFile
        defer { EditorBehavior.pasteLargeTextContentAsFile = previousLargeRule }
        EditorBehavior.pasteLargeTextContentAsFile = true

        editor.handleDroppedText("Hello drop")
        #expect(editor.inputEditor.textView.text == "Hello drop")
        editor.handleDroppedText(String(repeating: "x", count: 600))
        #expect(editor.attachmentsBar.attachments.count == 2)
    }

    @Test
    func textExportAndReImportSanitizePDFAndOverlongDottedExtensions() throws {
        // 1. Non-truncated PDF text extracts export as `.txt` (never `.pdf`), regardless of storageSuffix.
        let pdfWithTxtSuffix = AttachmentsBar.Item(
            type: .text,
            name: "manual.pdf",
            textRepresentation: "Extracted PDF text",
            storageSuffix: "stored.txt",
        )
        let pdfWithLegacySuffix = AttachmentsBar.Item(
            type: .text,
            name: "manual.pdf",
            textRepresentation: "Extracted PDF text",
            storageSuffix: "legacy.pdf",
        )
        let pdfWithoutSuffix = AttachmentsBar.Item(
            type: .text,
            name: "manual.pdf",
            textRepresentation: "Extracted PDF text",
            storageSuffix: "",
        )
        for item in [pdfWithTxtSuffix, pdfWithLegacySuffix, pdfWithoutSuffix] {
            let exported = try #require(MessageMenuExecutor.exportFile(for: item))
            #expect(exported.pathExtension == "txt")
            #expect(DisposableExporter.make(files: [exported], title: "Export Document", keepsPublicCopy: false) != nil)
        }

        // Model-written extensionless file (e.g. Makefile) still preserves empty extension, and long dotted title exports as `.txt`.
        let makefile = AttachmentsBar.Item(type: .text, name: "Makefile", textRepresentation: "all:", storageSuffix: "")
        #expect(MessageMenuExecutor.exportFile(for: makefile)?.pathExtension == "")

        let longDottedTitle = "FlowDown 6.0.5 Release Notes - " + String(repeating: "details", count: 40)
        let webAttachment = AttachmentsBar.Item(
            type: .text,
            name: longDottedTitle,
            textRepresentation: "Scrubbed web article text",
            storageSuffix: "web.txt",
        )
        let exportedWeb = try #require(MessageMenuExecutor.exportFile(for: webAttachment))
        #expect(exportedWeb.pathExtension == "txt")
        #expect(DisposableExporter.make(files: [exportedWeb], title: "Share") != nil)

        // 2. Re-adding a long dotted-title web-scrubbed text attachment (or PDF text extract) to input succeeds without ENAMETOOLONG.
        try withTemporaryStorage { storage in
            let spy = Stage3EditorDelegateSpy()
            let editor = RichEditorView()
            editor.delegate = spy
            editor.storage = storage

            let importedWeb = try #require(editor.importMessageAttachment(webAttachment))
            #expect(importedWeb.storageSuffix.hasSuffix(".txt"))
            #expect(importedWeb.storageSuffix.utf8.count <= 255)
            #expect(FileManager.default.fileExists(atPath: storage.absoluteURL(importedWeb.storageSuffix).path))

            let importedPDF = try #require(editor.importMessageAttachment(pdfWithLegacySuffix))
            #expect(importedPDF.storageSuffix.hasSuffix(".txt"))
            #expect(FileManager.default.fileExists(atPath: storage.absoluteURL(importedPDF.storageSuffix).path))
        }
    }
}
