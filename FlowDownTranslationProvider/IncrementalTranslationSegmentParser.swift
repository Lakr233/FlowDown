import ChatClientKit
import Foundation

struct IncrementalTranslationSegmentParser: Sendable {
    private enum Phase: Sendable { case expectRoot, keyOrEnd, key, colon, value, segmentsArray, field(isTranslated: Bool), skip(returnToArray: Bool), done }
    private enum StrMode: Sendable { case normal, escape, hex(UInt32, Int) }

    private struct Draft: Sendable {
        let id = UUID()
        var input = "", translated = "", closed = false
        var isVisible: Bool { !input.isEmpty || !translated.isEmpty || closed }
        var segment: TranslationSegment { TranslationSegment(id: id, input: input, translated: translated) }
    }

    private static let escapeMap: [UnicodeScalar: String] = ["\"": "\"", "\\": "\\", "/": "/", "b": "\u{08}", "f": "\u{0C}", "n": "\n", "r": "\r", "t": "\t"]
    private var phase: Phase = .expectRoot, inSegment = false, strMode: StrMode = .normal
    private var pendingHigh: UInt32?, currentKey = "", drafts: [Draft] = [], activeDraft: Int?, rootSingleDraft: Int?
    private var skip = (depth: 0, inString: false, escaping: false)

    var segments: [TranslationSegment] { drafts.filter(\.isVisible).map(\.segment) }
    mutating func append(_ chunk: String) { for scalar in chunk.unicodeScalars { process(scalar) } }

    private mutating func process(_ scalar: UnicodeScalar) {
        switch phase {
        case .expectRoot: if scalar == "{" { phase = .keyOrEnd }
        case .keyOrEnd:
            if Self.isSpace(scalar) || scalar == "," { return }
            if scalar == "}" {
                if inSegment {
                    if let i = activeDraft { drafts[i].closed = true }
                    (activeDraft, inSegment, phase) = (nil, false, .segmentsArray)
                } else {
                    if let i = rootSingleDraft { drafts[i].closed = true }
                    phase = .done
                }
            } else if scalar == "\"" { (currentKey, strMode, pendingHigh, phase) = ("", .normal, nil, .key) }
        case .key:
            let (piece, done) = feedString(scalar)
            if !piece.isEmpty { currentKey.append(piece) }
            if done { phase = .colon }
        case .colon: if scalar == ":" { phase = .value }
        case .value:
            if Self.isSpace(scalar) { return }
            if !inSegment, currentKey == "segments", scalar == "[" {
                phase = .segmentsArray
            } else if currentKey == "input" || currentKey == "translated", scalar == "\"" {
                if !inSegment {
                    if rootSingleDraft == nil {
                        drafts.append(Draft())
                        rootSingleDraft = drafts.count - 1
                    }
                    activeDraft = rootSingleDraft
                }
                (strMode, pendingHigh, phase) = (.normal, nil, .field(isTranslated: currentKey == "translated"))
            } else {
                (skip, phase) = ((0, false, false), .skip(returnToArray: false))
                stepSkip(scalar, returnToArray: false)
            }
        case .segmentsArray:
            if Self.isSpace(scalar) || scalar == "," { return }
            if scalar == "]" {
                phase = .keyOrEnd
            } else if scalar == "{" {
                drafts.append(Draft())
                (activeDraft, inSegment, phase) = (drafts.count - 1, true, .keyOrEnd)
            } else {
                (skip, phase) = ((0, false, false), .skip(returnToArray: true))
                stepSkip(scalar, returnToArray: true)
            }
        case let .field(isTranslated):
            let (piece, done) = feedString(scalar)
            if !piece.isEmpty, let i = activeDraft {
                if isTranslated { drafts[i].translated.append(piece) } else { drafts[i].input.append(piece) }
            }
            if done { phase = .keyOrEnd }
        case let .skip(returnToArray): stepSkip(scalar, returnToArray: returnToArray)
        case .done: return
        }
    }

    private mutating func feedString(_ scalar: UnicodeScalar) -> (String, Bool) {
        var out = ""
        func flushHigh() {
            guard pendingHigh != nil else { return }
            pendingHigh = nil
            out.append("\u{FFFD}")
        }
        switch strMode {
        case .normal:
            if scalar == "\\" {
                strMode = .escape
                return ("", false)
            }
            flushHigh()
            if scalar == "\"" { return (out, true) }
            out.unicodeScalars.append(scalar)
            return (out, false)
        case .escape:
            if scalar == "u" {
                strMode = .hex(0, 0)
                return ("", false)
            }
            flushHigh()
            strMode = .normal
            return (out + (Self.escapeMap[scalar] ?? String(scalar)), false)
        case let .hex(value, digits):
            guard let nibble = Int(String(scalar), radix: 16).map(UInt32.init) else {
                flushHigh()
                strMode = .normal
                let (rest, done) = feedString(scalar)
                return (out + rest, done)
            }
            let next = (value << 4) | nibble
            guard digits + 1 == 4 else {
                strMode = .hex(next, digits + 1)
                return ("", false)
            }
            strMode = .normal
            if let high = pendingHigh {
                pendingHigh = nil
                if (0xDC00 ... 0xDFFF).contains(next) {
                    out.unicodeScalars.append(UnicodeScalar(0x10000 + ((high - 0xD800) << 10) + (next - 0xDC00)) ?? "\u{FFFD}")
                    return (out, false)
                }
                out.append("\u{FFFD}")
            }
            if (0xD800 ... 0xDBFF).contains(next) { pendingHigh = next }
            else { out.unicodeScalars.append((0xDC00 ... 0xDFFF).contains(next) ? "\u{FFFD}" : (UnicodeScalar(next) ?? "\u{FFFD}")) }
            return (out, false)
        }
    }

    private mutating func stepSkip(_ scalar: UnicodeScalar, returnToArray: Bool) {
        let resume: Phase = returnToArray ? .segmentsArray : .keyOrEnd
        if skip.depth == 0, !skip.inString {
            if Self.isSpace(scalar) { return }
            switch scalar {
            case "{", "[": skip.depth = 1
            case "\"": skip.inString = true
            case ",", "}", "]":
                phase = resume
                process(scalar)
            default: skip.depth = -1
            }
        } else if skip.depth < 0 {
            if Self.isSpace(scalar) { phase = resume }
            else if scalar == "," || scalar == "}" || scalar == "]" {
                phase = resume
                process(scalar)
            }
        } else if skip.inString {
            if skip.escaping { skip.escaping = false }
            else if scalar == "\\" { skip.escaping = true }
            else if scalar == "\"" {
                skip.inString = false
                if skip.depth == 0 { phase = resume }
            }
        } else if scalar == "\"" { skip.inString = true }
        else if scalar == "{" || scalar == "[" { skip.depth += 1 }
        else if scalar == "}" || scalar == "]" {
            skip.depth -= 1
            if skip.depth <= 0 { phase = resume }
        }
    }

    private static func isSpace(_ s: UnicodeScalar) -> Bool { s == " " || s == "\t" || s == "\n" || s == "\r" }
}

struct ToolCallStreamEvent: Sendable, Equatable {
    enum Payload: Sendable, Equatable { case delta(String), completed(String) }
    let key: String, callID: String?, payload: Payload
}

struct TranslationSegmentStreamAccumulator: Sendable {
    private struct Slot: Sendable {
        let key: String
        var callID: String?, parser = IncrementalTranslationSegmentParser(), authoritative: [TranslationSegment]?, reconciled = false
        var segments: [TranslationSegment] { authoritative ?? parser.segments }
    }

    private var slots: [Slot] = []
    var segments: [TranslationSegment] { slots.flatMap(\.segments) }

    mutating func consume(_ event: ToolCallStreamEvent) -> Bool {
        let index = slots.firstIndex { $0.key == event.key }
            ?? event.callID.flatMap { id in id.isEmpty ? nil : slots.firstIndex { $0.callID == id } }
            ?? appendSlot(key: event.key, callID: event.callID)
        let before = slots[index].segments
        if let callID = event.callID, !callID.isEmpty { slots[index].callID = callID }
        if case let .delta(chunk) = event.payload, !chunk.isEmpty {
            slots[index].parser.append(chunk)
        } else if case let .completed(args) = event.payload {
            let decoded = TranslationProviderModel.decodeTranslationSegments(from: args)
            if !decoded.isEmpty { slots[index].authoritative = Self.preservingIDs(from: slots[index].segments, into: decoded) }
        }
        return slots[index].segments != before
    }

    mutating func reconcile(callID: String?, arguments: String) -> Bool {
        let (decoded, before) = (TranslationProviderModel.decodeTranslationSegments(from: arguments), segments)
        let matched = callID.flatMap { id in id.isEmpty ? nil : slots.firstIndex { !$0.reconciled && ($0.callID == id || $0.key == id) } }
            ?? slots.firstIndex { !$0.reconciled }
        if let index = matched {
            slots[index].reconciled = true
            if !decoded.isEmpty { slots[index].authoritative = Self.preservingIDs(from: slots[index].segments, into: decoded) }
            return segments != before
        }
        guard !decoded.isEmpty else { return false }
        slots.append(Slot(key: callID ?? UUID().uuidString, callID: callID, authoritative: decoded, reconciled: true))
        return true
    }

    private mutating func appendSlot(key: String, callID: String?) -> Int {
        slots.append(Slot(key: key, callID: callID))
        return slots.count - 1
    }

    private static func preservingIDs(from existing: [TranslationSegment], into incoming: [TranslationSegment]) -> [TranslationSegment] {
        incoming.enumerated().map { TranslationSegment(id: existing.indices.contains($0) ? existing[$0].id : $1.id, input: $1.input, translated: $1.translated) }
    }
}

struct ToolCallSSEExtractor: Sendable {
    private struct CallState: Sendable {
        let key: String
        var callID: String?, name = "", accumulated = "", pending: [String] = [], matched = false
    }

    let targetToolName: String
    private var calls: [String: CallState] = [:], completionsSlot: [Int: String] = [:], responsesAliases: [String: String] = [:]
    private var lastSlotKey = 0, sequence = 0

    init(targetToolName: String) { self.targetToolName = targetToolName.lowercased() }

    mutating func consume(rawData: String) -> [ToolCallStreamEvent] {
        let trimmed = rawData.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.uppercased() != "[DONE]",
              trimmed.contains("\"tool_calls\"") || trimmed.contains("output_item.") || trimmed.contains("_call_arguments."),
              let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any]
        else { return [] }

        var events: [ToolCallStreamEvent] = []
        if let choices = object["choices"] as? [[String: Any]] {
            for choice in choices {
                for tc in (choice["delta"] as? [String: Any])?["tool_calls"] as? [[String: Any]] ?? [] {
                    let fn = tc["function"] as? [String: Any]
                    let (id, name, args) = (tc["id"] as? String, fn?["name"] as? String, fn?["arguments"] as? String)
                    guard fn != nil || id != nil else { continue }
                    lastSlotKey = (tc["index"] as? Int) ?? lastSlotKey
                    let key = resolveCompletionsKey(slot: lastSlotKey, id: id ?? "", name: name ?? "")
                    updateCall(key: key, callID: id, name: name, mergeName: true, delta: args, completed: nil, into: &events)
                }
            }
            return events
        }
        guard let type = object["type"] as? String else { return [] }
        let isDone = type.hasSuffix(".done")
        switch type {
        case "response.output_item.added", "response.output_item.done":
            guard let item = object["item"] as? [String: Any], let itemType = item["type"] as? String, itemType == "function_call" || itemType == "tool_call" else { return [] }
            let fn = item["function"] as? [String: Any]
            let key = resolveResponsesKey(itemID: (item["id"] as? String) ?? (object["item_id"] as? String), callID: item["call_id"] as? String)
            let args = (item["arguments"] as? String) ?? (fn?["arguments"] as? String)
            updateCall(key: key, callID: item["call_id"] as? String, name: (item["name"] as? String) ?? (fn?["name"] as? String), mergeName: false, delta: isDone ? nil : args, completed: isDone ? args : nil, into: &events)
        case "response.function_call_arguments.delta", "response.tool_call_arguments.delta", "response.function_call_arguments.done", "response.tool_call_arguments.done":
            guard let itemID = object["item_id"] as? String else { return [] }
            let key = resolveResponsesKey(itemID: itemID, callID: nil)
            updateCall(key: key, callID: nil, name: object["name"] as? String, mergeName: false, delta: isDone ? nil : object["delta"] as? String, completed: isDone ? object["arguments"] as? String : nil, into: &events)
        default: break
        }
        return events
    }

    private mutating func updateCall(key: String, callID: String?, name: String?, mergeName: Bool, delta: String?, completed: String?, into events: inout [ToolCallStreamEvent]) {
        var state = calls[key] ?? CallState(key: key)
        if let callID, !callID.isEmpty, (state.callID ?? "").isEmpty { state.callID = callID }
        if let name, !name.isEmpty {
            if !mergeName || state.name.isEmpty || name.hasPrefix(state.name) { state.name = name } else { state.name.append(name) }
        }
        if !state.matched {
            let lowerName = state.name.lowercased()
            if lowerName == targetToolName || lowerName.hasSuffix(".\(targetToolName)") { state.matched = true }
        }
        if let delta, !delta.isEmpty {
            state.accumulated.append(delta)
            if state.matched || state.name.isEmpty { state.pending.append(delta) }
        }
        if state.matched, !state.pending.isEmpty {
            events.append(.init(key: key, callID: state.callID, payload: .delta(state.pending.joined())))
            state.pending.removeAll()
        }
        if state.matched, let completed, !completed.isEmpty { events.append(.init(key: key, callID: state.callID, payload: .completed(completed))) }
        calls[key] = state
    }

    private mutating func resolveCompletionsKey(slot: Int, id: String, name: String) -> String {
        if let key = completionsSlot[slot], let cur = calls[key], !startsNewCall(id: id, name: name, current: cur) { return key }
        sequence += 1
        let key = "completions-\(slot)-\(sequence)"
        completionsSlot[slot] = key
        return key
    }

    private func startsNewCall(id: String, name: String, current: CallState) -> Bool {
        guard !current.name.isEmpty || !current.accumulated.isEmpty else { return false }
        let trimmed = current.accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
        let isComplete = { !trimmed.isEmpty && (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) != nil }
        let currentID = current.callID ?? ""
        if !id.isEmpty, !currentID.isEmpty { return id != currentID && (!name.isEmpty || isComplete()) }
        guard !name.isEmpty, !current.name.isEmpty else { return false }
        return isComplete() || !(name == current.name || name.hasPrefix(current.name) || current.accumulated.isEmpty)
    }

    private mutating func resolveResponsesKey(itemID: String?, callID: String?) -> String {
        let key = itemID.flatMap { responsesAliases[$0] } ?? callID.flatMap { responsesAliases[$0] } ?? {
            sequence += 1
            return callID ?? itemID ?? "responses-\(sequence)"
        }()
        if let itemID { responsesAliases[itemID] = key }
        if let callID { responsesAliases[callID] = key }
        return key
    }
}

struct ToolCallArgumentTapEventSourceFactory: EventSourceProducing {
    typealias EventHandler = @Sendable ([ToolCallStreamEvent]) async -> Void
    let base: any EventSourceProducing, targetToolName: String, onEvents: EventHandler

    func makeDataTask(for request: URLRequest) -> EventStreamTask {
        TapTask(upstream: base.makeDataTask(for: request), targetToolName: targetToolName.lowercased(), onEvents: onEvents)
    }

    private struct TapTask: EventStreamTask {
        let upstream: any EventStreamTask, targetToolName: String, onEvents: EventHandler
        func events() -> AsyncStream<EventSource.EventType> {
            AsyncStream { continuation in
                let task = Task {
                    var extractor = ToolCallSSEExtractor(targetToolName: targetToolName)
                    for await event in upstream.events() {
                        if case let .event(sse) = event, let raw = sse.data {
                            let extracted = extractor.consume(rawData: raw)
                            if !extracted.isEmpty { await onEvents(extracted) }
                        }
                        continuation.yield(event)
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }
}
