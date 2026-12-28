import ChatClientKit
import Foundation
import KWWKAI

/// Lets ChatClientKit send a subscription's requests through `SubscriptionRequestClient`: titles, templates, rewriting,
/// Shortcuts and the model check.
struct SubscriptionEventSourceFactory: EventSourceProducing {
    let client: SubscriptionRequestClient

    func makeDataTask(for request: URLRequest) -> EventStreamTask {
        SubscriptionEventStreamTask(client: client, request: request)
    }
}

struct SubscriptionEventStreamTask: EventStreamTask {
    let client: SubscriptionRequestClient
    let request: URLRequest

    func events() -> AsyncStream<EventSource.EventType> {
        AsyncStream { continuation in
            let task = Task {
                do {
                    guard let url = request.url else { throw URLError(.badURL) }
                    let (_, messages) = try await client.open(
                        url: url, method: request.httpMethod ?? "POST", headers: request.allHTTPHeaderFields ?? [:], body: request.httpBody,
                    ) { $0 }
                    continuation.yield(.open)
                    for try await message in messages {
                        SubscriptionPromptCache.log(message.data)
                        continuation.yield(.event(ServerSentEvent(id: message.id, event: message.event, data: message.data)))
                    }
                } catch {
                    if !Task.isCancelled { continuation.yield(.error(error)) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
