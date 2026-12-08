//
//  AssistantReplyVersion.swift
//  FlowDown
//

import Foundation

/// A snapshot of an assistant reply that was replaced by a retry (or swapped
/// out when the user restored an earlier version). Stored inside the message's
/// existing `metadata` JSON blob so the database schema stays unchanged.
struct AssistantReplyVersion: Identifiable, Codable, Hashable, Sendable {
    /// Maximum number of previous versions retained per assistant message.
    static let maxCount = 10
    /// Soft byte ceiling for the uncompressed JSON array of previous versions
    /// so a single CloudKit message record stays well below the sync limit.
    static let maxEncodedBytes = 256 * 1024

    let id: String
    let document: String
    let reasoningContent: String
    let thinkingDuration: TimeInterval
    let createdAt: Date

    init(
        id: String = UUID().uuidString,
        document: String,
        reasoningContent: String = "",
        thinkingDuration: TimeInterval = 0,
        createdAt: Date = .now,
    ) {
        self.id = id
        self.document = document
        self.reasoningContent = reasoningContent
        self.thinkingDuration = thinkingDuration
        self.createdAt = createdAt
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }()

    /// Filters empty replies and enforces both the count cap and the encoded
    /// byte ceiling, dropping the oldest versions first (array is newest-first).
    static func normalized(
        _ versions: [AssistantReplyVersion],
        maxCount: Int = Self.maxCount,
        maxEncodedBytes: Int = Self.maxEncodedBytes,
    ) -> [AssistantReplyVersion] {
        guard maxCount > 0, maxEncodedBytes > 0 else { return [] }
        var kept = Array(
            versions
                .filter { !$0.document.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .prefix(maxCount),
        )
        while kept.count > 1, encodedByteCount(of: kept) > maxEncodedBytes {
            kept.removeLast()
        }
        if kept.count == 1, encodedByteCount(of: kept) > maxEncodedBytes {
            kept[0] = trimmed(kept[0], toFitBytes: maxEncodedBytes)
        }
        return kept
    }

    static func encodeJSONArray(_ versions: [AssistantReplyVersion]) -> [Any]? {
        guard let data = try? encoder.encode(versions),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [Any]
        else { return nil }
        return object
    }

    static func decodeJSONArray(_ object: Any?) -> [AssistantReplyVersion] {
        guard let object,
              JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed]),
              let decoded = try? decoder.decode([AssistantReplyVersion].self, from: data)
        else { return [] }
        return decoded
    }

    static func encodedByteCount(of versions: [AssistantReplyVersion]) -> Int {
        (try? encoder.encode(versions).count) ?? Int.max
    }

    private static func trimmed(
        _ version: AssistantReplyVersion,
        toFitBytes limit: Int,
    ) -> AssistantReplyVersion {
        // Drop reasoning first so the actual answer survives intact when possible.
        var candidate = AssistantReplyVersion(
            id: version.id,
            document: version.document,
            reasoningContent: "",
            thinkingDuration: version.thinkingDuration,
            createdAt: version.createdAt,
        )
        if encodedByteCount(of: [candidate]) <= limit {
            return candidate
        }
        // Binary search a safe UTF-8 prefix of the document.
        let characters = Array(version.document)
        var low = 0
        var high = characters.count
        var best = ""
        while low <= high {
            let mid = (low + high) / 2
            let slice = String(characters[..<mid])
            let probe = AssistantReplyVersion(
                id: version.id,
                document: slice,
                reasoningContent: "",
                thinkingDuration: version.thinkingDuration,
                createdAt: version.createdAt,
            )
            if encodedByteCount(of: [probe]) <= limit {
                best = slice
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        candidate = AssistantReplyVersion(
            id: version.id,
            document: best,
            reasoningContent: "",
            thinkingDuration: version.thinkingDuration,
            createdAt: version.createdAt,
        )
        return candidate
    }
}
