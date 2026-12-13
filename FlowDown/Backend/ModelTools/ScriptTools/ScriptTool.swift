import ChatClientKit
import ConfigurableKit
import Foundation
import ScriptRuntime

/// Runs a short JavaScript snippet that talks to the app through Objective-C.
/// Every run asks the user first, whatever the Require Confirmation setting says.
final class MTScriptTool: ConfigurableModelTool, @unchecked Sendable {
    static let defaultTimeout = 10
    static let timeoutRange = 1 ... 60

    struct Request: Equatable {
        let script: String
        let timeout: Int
    }

    var access: ModelToolAccess { .code }
    var toolName: String { "use_script" }
    var toolDescription: String {
        """
        Run a short JavaScript snippet inside this app and get back the value of its last expression (a top-level return also works) plus anything it printed. Use it to read or change device and app state through Objective-C when no other tool can. Every run is shown to the user, who may deny it.
        Globals: ObjC, console.log, print. JavaScript itself has no file, network, process or timer API, but Objective-C calls reach whatever the app can, including its files, settings and the network.
        Classes: ObjC.use('UIScreen') or ObjC.classes.UIScreen. Methods are called by name: an underscore stands for a colon (dict.setValue_forKey_(1, 'k')), a bare name takes one colon per argument (array.objectAtIndex(0)), and a quoted selector is used as written (dict['setValue:forKey:'](1, 'k')).
        Strings, numbers, booleans and dates come back as JavaScript values and nil as null; other objects stay wrapped: $value converts a collection, $class names the class, $isClass tells a class from an instance. JavaScript arrays and objects are converted where an object is expected.
        Refused with an error: struct arguments or return values (frame, bounds); pointer arguments other than null; blocks; variadic methods (stringWithFormat:, arrayWithObjects:, appendFormat:); retain, release, autorelease and dealloc; and calls that would block the app (run loops, wait, lock and sleep methods, synchronous URL loading such as dataWithContentsOfURL:). Integer arguments must be whole numbers that fit the parameter's type.
        Each call runs on the main thread. A bad call can crash the app, so prefer read-only calls.
        Example: ObjC.use('UIScreen').mainScreen().brightness()
        """
    }
    var parameters: [ModelToolParameter] {
        [
            .str("script", "JavaScript source to run.", required: true),
            .int("timeout", "Seconds before the script is stopped (default: 10, range: 1 to 60)."),
        ]
    }
    /// Off until the user turns it on, on fresh installs and upgrades alike.
    static var controlObject: ConfigurableObject {
        toggleObject(
            "curlybraces", "Script", "Allows LLM to run scripts that call into the app. Asks every time. May crash the app.",
            "wiki.qaq.ModelTools.ScriptTool.enabled", defaultValue: false,
        )
    }

    /// The card shows the script itself and the time limit that will apply, after clamping.
    func approvalSummary(for arguments: ModelToolArguments) async -> String? {
        guard let request = try? Self.parse(arguments) else { return nil }
        return String(localized: "Time limit: \(request.timeout) seconds")
    }

    func approvalCode(for arguments: ModelToolArguments) -> String? {
        try? Self.parse(arguments).script
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        let outcome = await Self.run(request)
        try Task.checkCancellation()
        return try Self.output(for: outcome, timeout: request.timeout)
    }

    static func parse(_ arguments: ModelToolArguments) throws -> Request {
        let script = try arguments.requireNonEmpty("script", error: String(localized: "A script is required."))
        let timeout = try arguments.presentInt("timeout", error: String(localized: "timeout must be an integer."))
            .map { min(max($0, timeoutRange.lowerBound), timeoutRange.upperBound) } ?? defaultTimeout
        return Request(script: script, timeout: timeout)
    }

    /// Never blocks the calling thread: the script sends its messages on the main thread.
    static func run(_ request: Request) async -> ScriptOutcome {
        let runner = ScriptRunner(source: request.script, timeout: TimeInterval(request.timeout))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                runner.start { continuation.resume(returning: $0) }
            }
        } onCancel: {
            runner.cancel()
        }
    }

    static func output(for outcome: ScriptOutcome, timeout: Int) throws -> ModelToolOutput {
        let console = outcome.console.trimmingCharacters(in: .newlines)
        let printed = console.isEmpty ? nil : "Console output:\n\(console)"
        switch outcome.status {
        case .succeeded:
            return ModelToolOutput(text: [printed, "Result: \(outcome.text)"].compactMap(\.self).joined(separator: "\n\n"))
        case .failed:
            throw ModelToolError.failure([outcome.text, printed].compactMap(\.self).joined(separator: "\n\n"))
        case .timedOut:
            // Not halted: the script is stuck in a call the time limit cannot interrupt.
            let message = outcome.halted
                ? String(localized: "The script did not finish within \(timeout) seconds and was stopped.")
                : String(localized: "The script did not finish within \(timeout) seconds and could not be stopped. It may still be running.")
            throw ModelToolError.failure([message, printed].compactMap(\.self).joined(separator: "\n\n"))
        case .cancelled:
            throw CancellationError()
        @unknown default:
            throw ModelToolError.failure(outcome.text)
        }
    }
}
