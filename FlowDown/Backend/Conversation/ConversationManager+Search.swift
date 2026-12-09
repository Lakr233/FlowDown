//
//  ConversationManager+Search.swift
//  FlowDown
//
//  Created by Alan Ye on 7/8/25.
//

import Foundation
import Storage

extension ConversationManager {
    /// Returns recent conversations in the same order shown by the sidebar
    /// (favorites first, then non-favorites, each sorted by creation date
    /// descending with a deterministic identifier tie-breaker), along with a
    /// single-line preview of the latest non-system message.
    func recentConversations() -> [ConversationSearchResult] {
        Self.buildRecentResults(
            conversations: Array(conversations.value.values),
            messagesProvider: { [self] conversationID in
                message(within: conversationID)
            },
        )
    }

    /// Searches conversations deterministically: title matches first (most
    /// recent first), followed by message content matches (most recent first).
    func searchConversations(query: String) -> [ConversationSearchResult] {
        Self.buildSearchResults(
            query: query,
            conversations: Array(conversations.value.values),
            messagesProvider: { [self] conversationID in
                message(within: conversationID)
            },
        )
    }

    static func buildRecentResults(
        conversations: [Conversation],
        messagesProvider: (Conversation.ID) -> [Message],
    ) -> [ConversationSearchResult] {
        sortedRecentConversations(conversations).map { conversation in
            let preview = latestNonSystemMessagePreview(in: messagesProvider(conversation.id))
            return ConversationSearchResult(
                conversation: conversation,
                matchType: .recent,
                matchedText: "",
                messagePreview: preview,
            )
        }
    }

    static func buildSearchResults(
        query: String,
        conversations: [Conversation],
        messagesProvider: (Conversation.ID) -> [Message],
    ) -> [ConversationSearchResult] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return [] }

        let orderedConversations = sortedConversationsByRecency(conversations)
        var titleResults: [ConversationSearchResult] = []
        var messageResults: [ConversationSearchResult] = []

        for conversation in orderedConversations {
            let messages = messagesProvider(conversation.id)
            if conversation.title.range(of: trimmedQuery, options: [.caseInsensitive]) != nil {
                titleResults.append(ConversationSearchResult(
                    conversation: conversation,
                    matchType: .title,
                    matchedText: conversation.title,
                    messagePreview: latestNonSystemMessagePreview(in: messages),
                ))
            } else {
                let searchableMessages = messages.filter { $0.role != .system }
                if let match = searchableMessages.last(where: {
                    $0.document.range(of: trimmedQuery, options: [.caseInsensitive]) != nil
                }) {
                    let preview = extractPreview(from: match.document, around: trimmedQuery)
                    messageResults.append(ConversationSearchResult(
                        conversation: conversation,
                        matchType: .message,
                        matchedText: trimmedQuery,
                        messagePreview: preview,
                    ))
                }
            }
        }

        return titleResults + messageResults
    }

    /// Matches `ConversationSelectionView.updateDataSource` ordering:
    /// favorites first, then non-favorites, each ordered by `creation` descending
    /// with a deterministic identifier tie-breaker.
    static func sortedRecentConversations(_ conversations: [Conversation]) -> [Conversation] {
        conversations.sorted { lhs, rhs in
            if lhs.isFavorite != rhs.isFavorite {
                return lhs.isFavorite
            }
            if lhs.creation != rhs.creation {
                return lhs.creation > rhs.creation
            }
            return lhs.id < rhs.id
        }
    }

    /// Deterministic recency sort: most recent `creation` first, tie-breaking by `id`.
    static func sortedConversationsByRecency(_ conversations: [Conversation]) -> [Conversation] {
        conversations.sorted { lhs, rhs in
            if lhs.creation != rhs.creation {
                return lhs.creation > rhs.creation
            }
            return lhs.id < rhs.id
        }
    }

    /// Returns a collapsed single-line preview of the latest non-system message
    /// containing visible text, or `nil` if the conversation has none.
    static func latestNonSystemMessagePreview(in messages: [Message], maxLength: Int = 140) -> String? {
        for message in messages.reversed() {
            guard message.role != .system,
                  !message.role.isSupplementKind,
                  message.role != .toolHint
            else { continue }
            if let collapsed = collapsedSingleLinePreview(from: message.document, maxLength: maxLength) {
                return collapsed
            }
        }
        return nil
    }

    /// Collapses runs of whitespace and newlines into single spaces and trims ends.
    static func collapsedSingleLinePreview(from text: String, maxLength: Int = 140) -> String? {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxLength {
            return collapsed
        }
        return String(collapsed.prefix(maxLength))
    }

    static func extractPreview(from text: String, around query: String, maxLength: Int = 100) -> String {
        let normalized = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        // Match on the normalized string itself: lowercasing can change length
        // (such as "İ"), so indices from a lowercased copy may not fit.
        let source: String
        let matchRange: Range<String.Index>
        if let range = normalized.range(of: query, options: [.caseInsensitive]) {
            source = normalized
            matchRange = range
        } else if let range = text.range(of: query, options: [.caseInsensitive]) {
            source = text
            matchRange = range
        } else {
            return String(normalized.prefix(maxLength))
        }

        let startIndex = source.index(
            matchRange.lowerBound,
            offsetBy: -min(30, source.distance(from: source.startIndex, to: matchRange.lowerBound)),
        )
        let endIndex = source.index(
            matchRange.upperBound,
            offsetBy: min(70, source.distance(from: matchRange.upperBound, to: source.endIndex)),
        )

        var preview = String(source[startIndex ..< endIndex])
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if startIndex > source.startIndex {
            preview = "..." + preview
        }
        if endIndex < source.endIndex {
            preview = preview + "..."
        }

        return preview.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
