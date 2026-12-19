import Foundation

enum MenuDragPayload: Hashable, Sendable {
    case conversations([String])
    case messageImage(messageID: String, attachmentID: String)
    case externalText
    case externalImages(count: Int)
    case externalFiles(count: Int)
    case externalFolder
    case modelFile
    case templateFile
    case mcpServerFile
    case evaluationManifestFile
    case evaluationReportFile
    case templateReorder(UUID)
    case unsupported
}

enum MenuDropDestination: Hashable, Sendable {
    case sidebarFavoriteSection
    case sidebarRegularSection
    case sidebarNewChat
    case chatInput(isReadOnly: Bool)
    case modelList
    case chatTemplateList(isLocalReorder: Bool)
    case mcpServerList
    case evaluationAssistant
    case evaluationHistory
}

enum MenuDropOperation: String, Hashable, Sendable {
    case copy
    case move
    case forbidden
    case cancel
}

struct MenuDropProposal: Hashable, Sendable {
    var operation: MenuDropOperation
    var serializesImports: Bool

    init(operation: MenuDropOperation, serializesImports: Bool = false) {
        self.operation = operation
        self.serializesImports = serializesImports
    }
}

enum MenuDragDrop {
    static func propose(
        payload: MenuDragPayload,
        destination: MenuDropDestination,
    ) -> MenuDropProposal {
        switch destination {
        case .sidebarFavoriteSection, .sidebarRegularSection:
            switch payload {
            case let .conversations(ids) where !ids.isEmpty:
                return MenuDropProposal(operation: .move)
            case .externalText:
                return MenuDropProposal(operation: .copy)
            case let .externalImages(count) where count > 0:
                return MenuDropProposal(operation: .copy, serializesImports: true)
            case .unsupported:
                return MenuDropProposal(operation: .cancel)
            default:
                return MenuDropProposal(operation: .forbidden)
            }

        case .sidebarNewChat:
            switch payload {
            case .externalText:
                return MenuDropProposal(operation: .copy)
            case let .externalImages(count) where count > 0:
                return MenuDropProposal(operation: .copy, serializesImports: true)
            default:
                return MenuDropProposal(operation: .cancel)
            }

        case let .chatInput(isReadOnly):
            guard !isReadOnly else {
                return MenuDropProposal(operation: .forbidden)
            }
            switch payload {
            case .messageImage, .externalText:
                return MenuDropProposal(operation: .copy)
            case let .externalImages(count) where count > 0:
                return MenuDropProposal(operation: .copy, serializesImports: true)
            case let .externalFiles(count) where count > 0:
                return MenuDropProposal(operation: .copy, serializesImports: true)
            case .externalFolder:
                return MenuDropProposal(operation: .copy, serializesImports: true)
            case .unsupported:
                return MenuDropProposal(operation: .cancel)
            default:
                return MenuDropProposal(operation: .forbidden)
            }

        case .modelList:
            return payload == .modelFile
                ? MenuDropProposal(operation: .copy, serializesImports: true)
                : MenuDropProposal(operation: .cancel)

        case let .chatTemplateList(isLocalReorder):
            switch payload {
            case .templateReorder where isLocalReorder:
                return MenuDropProposal(operation: .move)
            case .templateFile where !isLocalReorder:
                return MenuDropProposal(operation: .copy, serializesImports: true)
            default:
                return MenuDropProposal(operation: .cancel)
            }

        case .mcpServerList:
            return payload == .mcpServerFile
                ? MenuDropProposal(operation: .copy, serializesImports: true)
                : MenuDropProposal(operation: .cancel)

        case .evaluationAssistant:
            return payload == .evaluationManifestFile
                ? MenuDropProposal(operation: .copy, serializesImports: true)
                : MenuDropProposal(operation: .cancel)

        case .evaluationHistory:
            return payload == .evaluationReportFile
                ? MenuDropProposal(operation: .copy, serializesImports: true)
                : MenuDropProposal(operation: .cancel)
        }
    }
}

/// Strictly serial FIFO import queue preventing concurrent modal alert/picker collisions
/// when multiple PDF, audio, or document files are dropped or opened at once.
@MainActor
final class MenuSerialImportQueue {
    private var pendingJobs: [@MainActor () async -> Void] = []
    private var isRunning = false
    private var idleContinuations: [CheckedContinuation<Void, Never>] = []

    var pendingCount: Int {
        pendingJobs.count
    }

    var isProcessing: Bool {
        isRunning
    }

    func enqueue(_ job: @escaping @MainActor () async -> Void) {
        pendingJobs.append(job)
        guard !isRunning else { return }
        isRunning = true
        Task { @MainActor [weak self] in
            await self?.drain()
        }
    }

    func waitUntilIdle() async {
        guard isRunning || !pendingJobs.isEmpty else { return }
        await withCheckedContinuation { continuation in
            idleContinuations.append(continuation)
        }
    }

    private func drain() async {
        while !pendingJobs.isEmpty {
            let job = pendingJobs.removeFirst()
            await job()
        }
        isRunning = false
        let waiters = idleContinuations
        idleContinuations.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}
