@testable import ChatClientKit
import Combine
import ConfigurableKit
@testable import FlowDown
import Foundation
import ScriptRuntime
import Storage
import Testing
import UIKit

private enum ScriptTest {
    static func run(_ source: String, timeout: TimeInterval = 5, globals: [String: [String: ScriptHostBlock]] = [:]) async -> ScriptOutcome {
        await withCheckedContinuation { continuation in
            ScriptRunner(source: source, timeout: timeout, globals: globals).start { continuation.resume(returning: $0) }
        }
    }

    static func value(_ source: String) async -> String? {
        let outcome = await run(source)
        return outcome.status == .succeeded ? outcome.text : "\(outcome.status.rawValue): \(outcome.text)"
    }

    static func error(_ source: String) async -> String {
        let outcome = await run(source)
        return outcome.status == .failed ? outcome.text : "unexpected status \(outcome.status.rawValue): \(outcome.text)"
    }

    static func strings(_ json: String?) -> [String] {
        (json.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String]) ?? []
    }

    /// Runs each call in a function of its own and returns what each threw, or "sent".
    static func attempts(_ calls: [String], prelude: String = "") async -> [String] {
        let body = calls.map { "attempt(function () { \($0); })" }.joined(separator: ",\n")
        let script = "function attempt(f) { try { f(); return 'sent'; } catch (e) { return e.message; } }\nvar C = ObjC.classes;\n\(prelude)\n[\(body)]"
        return strings(await value(script))
    }

    // BOOL is a signed char on Intel, so a BOOL result comes back there as 0 or 1.
    #if arch(x86_64)
        static let boolType = "number"
        static let yes = "1"
    #else
        static let boolType = "boolean"
        static let yes = "true"
    #endif
}

struct ScriptRunnerTests {
    @Test
    func `classes are looked up by name and unknown ones throw`() async {
        #expect(await ScriptTest.value("[ObjC.use('NSString').$isClass, ObjC.classes.NSArray.$class, String(ObjC.use('NSObject')), ObjC.classes.NSObject.new().$isClass]") == #"[true,"NSArray","NSObject",false]"#)
        #expect(await ScriptTest.error("ObjC.use('FDNoSuchClass')").contains("No Objective-C class named FDNoSuchClass"))
        #expect(await ScriptTest.error("ObjC.classes.FDNoSuchClass.new()").contains("No Objective-C class named FDNoSuchClass"))
    }

    @Test
    func `class and instance methods take arguments by every naming form`() async {
        let script = """
        var list = ObjC.classes.NSMutableArray.array();
        list.addObject_('a');
        list.addObject('b');
        list['insertObject:atIndex:']('z', 0);
        var dict = ObjC.classes.NSMutableDictionary.dictionary();
        dict.setValue_forKey_(42, 'answer');
        dict.setObject_forKey_([1, 'two', {three: 3}], 'nested');
        var view = ObjC.classes.UIView.alloc().init();
        view.setHidden_(true);
        [list.count(), list.objectAtIndex_(0), list.componentsJoinedByString_('-'), list.$value, dict.objectForKey_('answer'),
         dict.objectForKey_('nested').$value, view.isHidden(), view.$class, ObjC.classes.NSThread.isMainThread()]
        """
        #expect(await ScriptTest.value(script) == #"[3,"z","z-a-b",["z","a","b"],42,[1,"two",{"three":3}],\#(ScriptTest.yes),"UIView",\#(ScriptTest.yes)]"#)
    }

    @Test
    func `strings numbers booleans dates and nil come back as JavaScript values`() async {
        let script = """
        var N = ObjC.classes.NSNumber;
        var s = ObjC.classes.NSString.stringWithString_('flow');
        var t = ObjC.classes.NSThread.isMainThread();
        var d = ObjC.classes.NSDate.dateWithTimeIntervalSince1970_(0);
        var allocated = ObjC.classes.NSMutableString.alloc();
        var kind = [typeof allocated, allocated.$isClass];
        [typeof s, s, typeof ObjC.classes.NSArray.array().count(), N.numberWithDouble_(1.5), typeof t, t, N.numberWithBool_(false),
         d instanceof Date, d.getTime(), ObjC.classes.NSDictionary.dictionary().objectForKey_('nope'), kind, allocated.initWithString_('hey')]
        """
        let values = await ScriptTest.value(script)
        #expect(values == #"["string","flow","number",1.5,"\#(ScriptTest.boolType)",\#(ScriptTest.yes),false,true,0,null,["object",false],"hey"]"#)
        #expect(await ScriptTest.value("var b = ObjC.classes.UIScreen.mainScreen().brightness(); typeof b === 'number' && b >= 0 && b <= 1") == "true")
        #expect(await ScriptTest.value("var x = 6;\nreturn x * 7;") == "42")
        #expect(await ScriptTest.value("ObjC.classes.NSData.dataWithBytes_length_(null, 0).length()") == "0")
    }

    @Test
    func `unknown selectors and raised exceptions become script errors`() async {
        #expect(await ScriptTest.error("ObjC.classes.NSObject.new().fdNoSuchMethod()").contains("Instance of NSObject does not respond to fdNoSuchMethod"))
        #expect(await ScriptTest.error("ObjC.classes.NSObject.fdNoSuch_(1)").contains("Class NSObject does not respond to fdNoSuch:"))
        #expect(await ScriptTest.error("var a = ObjC.classes.NSArray.array();\na.objectAtIndex_(5);").contains("objectAtIndex: raised NSRangeException"))
        #expect(await ScriptTest.error("ObjC.classes.NSException.exceptionWithName_reason_userInfo_('FDScriptTestException', 'boom', null).raise()").contains("FDScriptTestException: boom"))
        #expect(await ScriptTest.value("try { ObjC.classes.NSArray.array().objectAtIndex_(5); 'no' } catch (e) { e.message.indexOf('NSRangeException') >= 0 }") == "true")
        let thrown = await ScriptTest.error("var a = 1;\nnull.foo;")
        #expect(thrown.contains("TypeError") && thrown.contains("(code line 2)"))
        #expect(await ScriptTest.error("var = ;").contains("SyntaxError"))
        #expect(await ScriptTest.value("1 + 1") == "2")
    }

    @Test
    func `structs cross as plain objects while pointers blocks and variadic calls are refused by type`() async {
        let bounds = "var b = ObjC.classes.UIScreen.mainScreen().bounds();\n[b.origin.x, b.origin.y, b.size.width > 0, b.size.height > 0, Object.keys(b), Object.keys(b.size)]"
        #expect(await ScriptTest.value(bounds) == #"[0,0,true,true,["origin","size"],["width","height"]]"#)
        let frame = "var v = ObjC.classes.UIView.new();\nv.setFrame_({origin: {x: 1, y: 2}, size: {width: 3, height: 4}});\nv.frame()"
        #expect(await ScriptTest.value(frame) == #"{"origin":{"x":1,"y":2},"size":{"width":3,"height":4}}"#)
        #expect(await ScriptTest.error("ObjC.classes.UIView.new().setFrame_(null)").contains("Argument 1 of setFrame: must be a CGRect like {origin: {x, y}, size: {width, height}}"))
        #expect(await ScriptTest.error("ObjC.classes.NSData.dataWithBytes_length_('abc', 3)").contains("Argument 1 of dataWithBytes:length: is a pointer (^v)"))
        #expect(await ScriptTest.error("ObjC.classes.NSString.stringWithFormat_('%@', 'x')").contains("variadic methods are not supported"))
        #expect(await ScriptTest.error("ObjC.classes.NSArray.array().enumerateObjectsUsingBlock_(function () {})").contains("block"))
    }

    @Test
    func `memory management selectors are refused`() async {
        let script = """
        var o = ObjC.classes.NSObject.new();
        function attempt(f) { try { f(); return 'sent'; } catch (e) { return e.message; } }
        ['retain', 'release', 'autorelease', 'dealloc', 'retainCount', '_tryRetain'].map(function (name) { return attempt(function () { o[name](); }); })
          .concat([attempt(function () { o.performSelector_('release'); }), attempt(function () { o.valueForKey_('retainCount'); })])
        """
        let messages = ScriptTest.strings(await ScriptTest.value(script))
        #expect(messages.count == 8 && messages.allSatisfy { $0.contains("is not allowed") })
        for name in ["retain", "release", "autorelease", "dealloc", "retainCount", "_tryRetain"] {
            #expect(ScriptRunner.refusal(forSelector: name)?.contains("is not allowed") == true)
        }
        #expect(ScriptRunner.refusal(forSelector: "count") == nil && ScriptRunner.refusal(forSelector: "setDateFormat:") == nil)
    }

    @Test
    func `variadic methods are refused even when the argument count matches`() async {
        let messages = await ScriptTest.attempts([
            "C.NSString.stringWithFormat_('%@')",
            "C.NSString.alloc().initWithFormat_('%@')",
            "C.NSArray.arrayWithObjects_('x')",
            "C.NSSet.setWithObjects_('x')",
            "C.NSDictionary.dictionaryWithObjectsAndKeys_('v')",
            "C.NSPredicate.predicateWithFormat_('a == %@')",
            "C.NSExpression.expressionWithFormat_('%@')",
            "C.NSException.raise_format_('FDScriptTestException', 'boom')",
            "C.NSObject.new().performSelector_withObject_('stringWithFormat:', '%@')",
        ])
        #expect(messages.count == 9)
        for message in messages { #expect(message.contains("variadic methods are not supported"), "\(message)") }
        // Strings come back as JavaScript strings, so their variadic methods are checked by name.
        for selector in [
            "appendFormat:", "stringByAppendingFormat:", "localizedStringWithFormat:", "initWithFormat:locale:", "initWithFormat:arguments:",
            "predicateWithFormat:arguments:", "orderedSetWithObjects:", "initWithObjectsAndKeys:", "encodeValuesOfObjCTypes:",
            "initWithTitle:message:delegate:cancelButtonTitle:otherButtonTitles:", "handleFailureInMethod:object:file:lineNumber:description:",
        ] {
            #expect(ScriptRunner.refusal(forSelector: selector)?.contains("variadic") == true, "\(selector)")
        }
        for selector in [
            "predicateWithFormat:argumentArray:", "setDateFormat:", "constraintsWithVisualFormat:options:metrics:views:",
            "dataWithPropertyList:format:options:error:", "initWithObjects:forKeys:", "dictionaryWithObjects:forKeys:",
        ] {
            #expect(ScriptRunner.refusal(forSelector: selector) == nil, "\(selector)")
        }
        let allowed = "[C.NSPredicate.predicateWithFormat_argumentArray_('SELF == %@', ['x']).evaluateWithObject_('x'), "
            + "(function () { var f = C.NSDateFormatter.new(); f.setDateFormat_('yyyy'); return f.dateFormat(); })(), C.NSString.stringWithString_('ok')]"
        #expect(await ScriptTest.value("var C = ObjC.classes; \(allowed)") == #"[\#(ScriptTest.yes),"yyyy","ok"]"#)
    }

    @Test
    func `calls that would block the main thread are refused`() async {
        // Each would return at once if it were let through, so a missing rule fails here instead of hanging.
        let messages = await ScriptTest.attempts([
            "C.NSRunLoop.mainRunLoop().runUntilDate_(soon)",
            "C.NSRunLoop.mainRunLoop().runMode_beforeDate_('kCFRunLoopDefaultMode', soon)",
            "C.NSRunLoop.mainRunLoop().acceptInputForMode_beforeDate_('kCFRunLoopDefaultMode', soon)",
            "C.NSObject.new().run()",
            "C.NSCondition.new().waitUntilDate_(soon)",
            "C.NSObject.new().wait()",
            "C.NSOperationQueue.new().waitUntilAllOperationsAreFinished()",
            "C.NSLock.new().lock()",
            "C.NSConditionLock.alloc().initWithCondition_(1).lockWhenCondition_(1)",
            "C.NSThread.sleepForTimeInterval_(0.01)",
            "C.NSData.dataWithContentsOfURL_(C.NSURL.fileURLWithPath_('/fd-missing'))",
            "C.NSString.stringWithContentsOfURL_encoding_error_(C.NSURL.fileURLWithPath_('/fd-missing'), 4, null)",
            "C.NSObject.new().valueForKey_('run')",
            "C.NSObject.new().performSelector_('run')",
        ], prelude: "var soon = C.NSDate.dateWithTimeIntervalSinceNow_(0.01);")
        #expect(messages.count == 14)
        for message in messages { #expect(message.contains("would block the app"), "\(message)") }
    }

    @Test
    func `oversized arrays and objects are refused before they are walked`() async {
        let clock = ContinuousClock()
        let started = clock.now
        let messages = await ScriptTest.attempts([
            "list.addObject_(new Array(4294967295))",
            "list.addObject_(sparse)",
            "list.addObject_(many)",
            "list.addObject_(wide)",
            "list.addObject_([new Array(6000), new Array(6000)])",
            "list.addObject_(new Uint8Array(4))",
            "list.addObject_(new Map())",
            "list.addObject_(new Array(5000))",
        ], prelude: """
        var list = C.NSMutableArray.array();
        var sparse = []; sparse[100000000] = 1;
        var many = []; for (var i = 0; i < 20000; i++) many.push(i);
        var wide = {}; for (var j = 0; j < 20000; j++) wide['k' + j] = j;
        """)
        #expect(clock.now - started < .seconds(3))
        #expect(messages.count == 8)
        for message in messages.prefix(5) { #expect(message.contains("is too large or too deeply nested"), "\(message)") }
        for message in messages.dropFirst(5).prefix(2) { #expect(message.contains("is not an array or a plain object"), "\(message)") }
        #expect(messages.last == "sent")
    }

    @Test
    func `refused names stay refused through keys key paths predicates and selector arguments`() async {
        let refused = await ScriptTest.attempts([
            "C.NSDictionary.dictionary().valueForKey_('@release')",
            "holder.valueForKeyPath_('@unionOfObjects.release')",
            "o.dictionaryWithValuesForKeys_(['retainCount'])",
            "o.dictionaryWithValuesForKeys_(C.NSArray.arrayWithObject_('retainCount'))",
            "o.setValuesForKeysWithDictionary_({ release: 1 })",
            "o.valueForKey_('tryRetain')",
            "C.NSSortDescriptor.sortDescriptorWithKey_ascending_('release', true)",
            "C.NSPredicate.predicateWithFormat_argumentArray_('release == 1', [])",
            "C.NSPredicate.predicateWithFormat_argumentArray_('%K == 1', ['release'])",
            "C.NSExpression.expressionForKeyPath_('retainCount')",
            "C.NSPredicate.predicateWithFormat_argumentArray_(\"FUNCTION(SELF, 'description') == 'x'\", [])",
        ], prelude: "var o = C.NSObject.new(); var holder = C.NSArray.arrayWithObject_(o);")
        #expect(refused.count == 11)
        for message in refused { #expect(message.contains("is not allowed"), "\(message)") }

        let owned = await ScriptTest.attempts([
            "o.performSelector_('init')",
            "C.NSString.performSelector_('alloc')",
            "o.performSelector_('copy')",
            "C.NSObject.performSelector_('new')",
            "o.performSelector_withObject_('mutableCopyWithZone:', null)",
        ], prelude: "var o = C.NSObject.new();")
        #expect(owned.count == 5)
        for message in owned { #expect(message.contains("cannot be passed as a selector"), "\(message)") }

        let allowed = """
        var C = ObjC.classes, o = C.NSObject.new(), d = C.NSMutableDictionary.dictionary();
        d.setValue_forKey_('release', 'k');
        d.setObject_forKey_('x', 'run');
        [o.respondsToSelector_('init'), o.respondsToSelector_('release'), d.objectForKey_('k'), d.objectForKey_('run'), o.performSelector_('description').length > 0]
        """
        #expect(await ScriptTest.value(allowed) == #"[\#(ScriptTest.yes),\#(ScriptTest.yes),"release","x",true]"#)
    }

    @Test
    func `numbers outside an argument's type are refused instead of wrapping`() async {
        let messages = await ScriptTest.attempts([
            "empty.objectAtIndex_(-1)",
            "empty.objectAtIndex_(1.5)",
            "N.numberWithUnsignedChar_(256)",
            "N.numberWithInt_(2147483648)",
            "N.numberWithInteger_(NaN)",
            "N.numberWithFloat_(1e39)",
        ], prelude: "var N = C.NSNumber, empty = C.NSArray.array();")
        #expect(messages == [
            "Argument 1 of objectAtIndex: must be a whole number from 0 to 18446744073709551615",
            "Argument 1 of objectAtIndex: must be a whole number from 0 to 18446744073709551615",
            "Argument 1 of numberWithUnsignedChar: must be a whole number from 0 to 255",
            "Argument 1 of numberWithInt: must be a whole number from -2147483648 to 2147483647",
            "Argument 1 of numberWithInteger: must be a whole number from -9223372036854775808 to 9223372036854775807",
            "Argument 1 of numberWithFloat: is too large for a float",
        ])
        let script = """
        var N = ObjC.classes.NSNumber, notFound = ObjC.classes.NSArray.array().indexOfObject_('x');
        [N.numberWithUnsignedChar_(255), N.numberWithShort_(-32768), N.numberWithChar_(-128), N.numberWithLongLong_(-9007199254740992),
         N.numberWithInteger_(notFound) === notFound, N.numberWithUnsignedInteger_(notFound) === notFound, N.numberWithInt_(true)]
        """
        // Negative chars and shorts keep their sign through NSInvocation.
        let numbers = await ScriptTest.value(script)
        #expect(numbers == "[255,-32768,-128,-9007199254740992,true,true,1]")
    }

    @Test
    func `console output is captured alongside the result`() async {
        let outcome = await ScriptTest.run("console.log('hello', 1, {a: 2}, [true, null]);\nprint('second');\nconsole.error(ObjC.use('NSObject'));\n'done'")
        #expect(outcome.status == .succeeded && outcome.text == "done")
        #expect(outcome.console == "hello 1 {\"a\":2} [true,null]\nsecond\nNSObject\n")
        let failed = await ScriptTest.run("console.log('partial'); throw new Error('stop here')")
        #expect(failed.status == .failed && failed.console == "partial\n" && failed.text.contains("stop here"))
    }

    @Test
    func `runaway scripts time out promptly while the main thread stays free`() async throws {
        #expect(ScriptRunner.canInterrupt)
        let clock = ContinuousClock()
        let started = clock.now
        async let looped = ScriptTest.run("console.log('before'); while (true) {}", timeout: 1)
        try await Task.sleep(for: .milliseconds(300))
        let ping = clock.now
        await MainActor.run {}
        #expect(clock.now - ping < .milliseconds(500))
        let outcome = await looped
        #expect(outcome.status == .timedOut && outcome.halted && outcome.console == "before\n")
        #expect(clock.now - started < .seconds(3))

        let swallowed = await ScriptTest.run("while (true) { try { for (;;) {} } catch (e) {} }", timeout: 1)
        #expect(swallowed.status == .timedOut && swallowed.halted)
        let calling = await ScriptTest.run("var D = ObjC.classes.NSDate; while (true) { try { D.timeIntervalSinceReferenceDate(); } catch (e) {} }", timeout: 1)
        #expect(calling.status == .timedOut && calling.halted)
        let inspecting = await ScriptTest.run("var a = ObjC.classes.NSArray.arrayWithObject_(1); while (true) { try { a.$value; String(a); } catch (e) {} }", timeout: 1)
        #expect(inspecting.status == .timedOut && inspecting.halted)

        let runner = ScriptRunner(source: "while (true) {}", timeout: 30)
        let cancelStarted = clock.now
        async let cancelled = withCheckedContinuation { continuation in runner.start { continuation.resume(returning: $0) } }
        try await Task.sleep(for: .milliseconds(200))
        runner.cancel()
        let cancelledOutcome = await cancelled
        #expect(cancelledOutcome.status == .cancelled && clock.now - cancelStarted < .seconds(3))
        #expect(await ScriptTest.value("'still alive'") == "still alive")
    }

    @Test
    func `host functions trade plain values and errors but never Objective-C objects`() async {
        let onMain = ScriptFlag()
        let host: [String: ScriptHostBlock] = [
            "echo": { call in
                if Thread.isMainThread { onMain.set() }
                return call.arguments
            },
            "fail": { _ in NSError(domain: "HostTest", code: 7, userInfo: [NSLocalizedDescriptionKey: "host said no"]) },
            "nothing": { _ in nil },
            "object": { _ in ["n": 1.5, "on": true, "list": ["a", NSNull()], "nested": ["k": "v"]] as [String: Any] },
        ]
        let reserved: [String: ScriptHostBlock] = ["hijack": { _ in "hijacked" }]
        let globals = ["Host": host, "ObjC": reserved, "console": reserved, "print": reserved, "": reserved, "Empty": [:]]
        let script = """
        function attempt(f) { try { return f(); } catch (e) { return 'threw: ' + e.message; } }
        var echoed = Host.echo('a', 1, 2.5, true, null, undefined, [1, {b: [2]}], {c: 'd', e: null});
        var made = Host.object();
        Host.echo = null;
        Host.extra = 1;
        [
          echoed, Array.isArray(echoed), made.list.length, typeof made.on, made.nested.k, made.n,
          typeof Host.nothing(), attempt(function () { return Host.fail(); }),
          attempt(function () { return Host.echo(ObjC.classes.NSObject.new()); }),
          attempt(function () { return Host.echo({inner: [ObjC.use('NSString')]}); }),
          attempt(function () { return Host.echo(function () {}); }),
          Object.isFrozen(Host), typeof Host.echo, typeof Host.extra, Object.keys(Host).sort(),
          typeof ObjC.use, typeof ObjC.hijack, typeof console.log, typeof console.hijack, typeof print, typeof Empty,
          typeof ObjC.classes.NSString.stringWithString_('still works')
        ]
        """
        let outcome = await ScriptTest.run(script, globals: globals)
        #expect(outcome.status == .succeeded, "\(outcome.text)")
        let values = try? JSONSerialization.jsonObject(with: Data(outcome.text.utf8)) as? [Any]
        let expected: [Any] = [
            ["a", 1, 2.5, true, NSNull(), NSNull(), [1, ["b": [2]]], ["c": "d", "e": NSNull()]], true, 2, "boolean", "v", 1.5,
            "undefined", "threw: host said no",
            "threw: An argument of Host.echo is an Objective-C object, which cannot be passed here",
            "threw: An argument of Host.echo is an Objective-C object, which cannot be passed here",
            "threw: An argument of Host.echo is a function, which cannot be passed to Objective-C",
            true, "function", "undefined", ["echo", "fail", "nothing", "object"],
            "function", "undefined", "function", "undefined", "function", "undefined",
            "string",
        ]
        #expect((values as NSArray?)?.isEqual(to: expected) == true, "\(outcome.text)")
        #expect(!onMain.value)

        let uncaught = await ScriptTest.run("console.log('first'); Host.fail(); 'unreachable'", globals: globals)
        #expect(uncaught.status == .failed && uncaught.text.contains("host said no") && uncaught.console == "first\n")
    }

    @Test
    func `a host call sees the time limit and cancellation and the script stops after it returns`() async throws {
        let clock = ContinuousClock()
        let noticed = ScriptFlag()
        let waiting: [String: ScriptHostBlock] = [
            "wait": { call in
                while !call.shouldStop { usleep(5000) }
                noticed.set()
                return "late"
            },
        ]
        let started = clock.now
        let timedOut = await ScriptTest.run("console.log('before'); var r = Host.wait(); console.log('after', r); r", timeout: 1, globals: ["Host": waiting])
        #expect(timedOut.status == .timedOut && timedOut.halted && noticed.value && timedOut.console == "before\n")
        #expect(clock.now - started < .seconds(3))

        let runner = ScriptRunner(source: "Host.wait(); while (true) {}", timeout: 30, globals: ["Host": waiting])
        let cancelStarted = clock.now
        async let cancelled = withCheckedContinuation { continuation in runner.start { continuation.resume(returning: $0) } }
        try await Task.sleep(for: .milliseconds(200))
        runner.cancel()
        let outcome = await cancelled
        #expect(outcome.status == .cancelled && outcome.halted && clock.now - cancelStarted < .seconds(3))
    }
}

extension ScriptRunnerTests {
    @Test
    func `a host call knows the time left and tells cancellation apart from the time limit`() async throws {
        let report: [String: ScriptHostBlock] = [
            "now": { call in ["remaining": call.timeRemaining, "cancelled": call.isCancelled, "stop": call.shouldStop] as [String: Any] },
        ]
        let outcome = await ScriptTest.run("JSON.stringify(Host.now())", timeout: 5, globals: ["Host": report])
        let values = try #require(try JSONSerialization.jsonObject(with: Data(outcome.text.utf8)) as? [String: Any], "\(outcome.text)")
        let remaining = try #require(values["remaining"] as? Double)
        #expect(remaining > 3 && remaining <= 5 && values["cancelled"] as? Bool == false && values["stop"] as? Bool == false)

        let timedOut = ScriptFlag()
        let cancelled = ScriptFlag()
        let waiting: [String: ScriptHostBlock] = [
            "wait": { call in
                while !call.shouldStop { usleep(5000) }
                if call.isCancelled { cancelled.set() } else if call.timeRemaining == 0 { timedOut.set() }
                return nil
            },
        ]
        #expect(await ScriptTest.run("Host.wait()", timeout: 1, globals: ["Host": waiting]).status == .timedOut)
        #expect(timedOut.value && !cancelled.value)

        let runner = ScriptRunner(source: "Host.wait()", timeout: 30, globals: ["Host": waiting])
        async let stopped = withCheckedContinuation { continuation in runner.start { continuation.resume(returning: $0) } }
        try await Task.sleep(for: .milliseconds(200))
        runner.cancel()
        #expect(await stopped.status == .cancelled)
        try await Task.sleep(for: .milliseconds(100))
        #expect(cancelled.value)
    }
}

/// A toggle whose default is not a Bool, so only the fallback decides whether the tool starts on.
private final class UnreadableDefaultTool: ConfigurableModelTool, @unchecked Sendable {
    var toolName: String { "unit_test_unreadable_default" }
    var toolDescription: String { "" }
    var parameters: [ModelToolParameter] { [] }
    static var controlObject: ConfigurableObject {
        .init(icon: "xmark", title: "Unreadable", explain: "", key: "wiki.qaq.ModelTools.UnitTest.UnreadableDefault.enabled", defaultValue: "not a bool", annotation: .toggle)
    }
    static var isEnabledByDefault: Bool { defaultEnabled(fallback: false) }
    func execute(_: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput { .init(text: "") }
}

private final class LenientDefaultTool: ConfigurableModelTool, @unchecked Sendable {
    var toolName: String { "unit_test_lenient_default" }
    var toolDescription: String { "" }
    var parameters: [ModelToolParameter] { [] }
    static var controlObject: ConfigurableObject {
        .init(icon: "xmark", title: "Lenient", explain: "", key: "wiki.qaq.ModelTools.UnitTest.LenientDefault.enabled", defaultValue: "not a bool", annotation: .toggle)
    }
    func execute(_: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput { .init(text: "") }
}

/// What Advanced Features (`flowdown_script`) shows the user, in every language the app ships.
private enum ScriptToolText {
    static let names = [
        ("en", "Advanced Features"), ("de", "Erweiterte Funktionen"), ("es", "Funciones avanzadas"), ("fr", "Fonctionnalités avancées"),
        ("ja", "高度な機能"), ("ko", "고급 기능"), ("zh-Hans", "复杂功能"), ("zh-Hant", "進階功能"),
    ]
    static let englishExplain = "Lets the language model read and write app data as FlowDown, with FlowDown's permissions, in a defined way."
    /// "Script" in each language; none of them may reach the user.
    static let scriptWords = ["script", "脚本", "腳本", "skript", "スクリプト", "스크립트", "guion", "guión"]

    /// Every string the user can meet: the Settings row and Tools menu, the Require Confirmation row and the Authorization footer, the approval card,
    /// the trace's labels, and the errors a run can end with in the chat, including those the conversation functions throw.
    static var userVisible: [String.LocalizationValue] {
        [
            MTFlowDownScriptTool.controlObject.title, MTFlowDownScriptTool.controlObject.explain, ModelToolAuthorization.configurableObject.explain,
            "When this is off, tools run without asking, including ones that change your calendar or reminders. Reading web pages never asks.",
            "Time limit: \(10) seconds", "View Details", "Model’s Reason", "Details", "Timeout (Seconds)", "Result", "Allow", "Don’t Allow",
            "Nothing to run was provided.", "timeout must be an integer.",
            "Did not finish within \(10) seconds and was stopped.", "Did not finish within \(10) seconds and could not be stopped. It may still be running.",
            "Conversation not found. It may have been deleted.", "limit must be an integer.", "offset must be an integer 0 or greater.", "maxLength must be an integer.",
            "Invalid mode. Use \"last_reply\", \"all\", or \"paged\".", "\("favoritesOnly") must be a boolean.", "\("mode") must be a string.",
            "The options of \("listConversations") must be an object with any of: \("limit, includeCurrent, favoritesOnly").",
            "\("listConversations") has no option \"\("max")\". Use any of: \("limit, includeCurrent, favoritesOnly").",
            "searchConversations needs a query string, such as searchConversations('price').",
            "readConversation needs a conversation id or link, such as readConversation(list[0].id).",
        ]
    }

    static func bundle(_ language: String) throws -> Bundle {
        try #require(Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)), "\(language)")
    }

    static func mentionsScript(_ text: String) -> Bool {
        scriptWords.contains { text.localizedCaseInsensitiveContains($0) }
    }

    static func request(code: String, reason: String?, summary: String?) -> ModelToolApprovalRequest {
        ModelToolApprovalRequest(
            id: UUID(), toolName: String(localized: "Advanced Features"), icon: "curlybraces", source: nil, reason: reason,
            summary: summary, arguments: #"{"script":"x","timeout":999}"#, argumentOrder: MTFlowDownScriptTool().argumentOrder, code: code,
        )
    }
}

/// Set from a host function on the script's thread and read by the test.
private final class ScriptFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var value: Bool { lock.withLock { raised } }
    func set() { lock.withLock { raised = true } }
}

@Suite(.serialized, .globalAppState)
struct ScriptToolTests {
    @Test
    func `flowdown_script contract approval toggle and arguments`() async throws {
        let tool = MTFlowDownScriptTool()
        #expect(tool.functionName == "flowdown_script" && tool.access == .code && tool.argumentOrder == ["script", "timeout"] && tool.interfaceIcon == "curlybraces")
        #expect(tool.interfaceName == String(localized: "Advanced Features") && tool.interfaceName == "Advanced Features" && tool.toolDescription.contains("setValue_forKey_"))
        for function in ["FlowDown.listConversations(", "FlowDown.searchConversations(", "FlowDown.readConversation(", "console.log", "ObjC.use("] {
            #expect(tool.toolDescription.contains(function), "\(function)")
        }
        #expect(tool.toolDescription.contains(ConversationToolsShared.linkInstruction) && tool.toolDescription.contains("FlowDown.listConversations({limit: 1})[0]"))
        #expect(ModelToolsManager.shared.configurableTools.contains { $0.functionName == "flowdown_script" })
        for (language, name) in ScriptToolText.names {
            let bundle = try ScriptToolText.bundle(language)
            #expect(String(localized: MTFlowDownScriptTool.controlObject.title, bundle: bundle) == name, "\(language)")
        }

        let saved = tool.isEnabled
        defer { tool.isEnabled = saved }
        tool.isEnabled = true
        #expect(ModelToolsManager.shared.enabledTools.contains { $0.functionName == "flowdown_script" })
        tool.isEnabled = false
        #expect(!ModelToolsManager.shared.enabledTools.contains { $0.functionName == "flowdown_script" })

        let savedConfirmation = ModelToolAuthorization.requiresConfirmation
        defer { ModelToolAuthorization.requiresConfirmation = savedConfirmation }
        for requiresConfirmation in [true, false] {
            ModelToolAuthorization.requiresConfirmation = requiresConfirmation
            #expect(ModelToolAuthorization.needsApproval(tool) == requiresConfirmation)
        }

        let script = "var screen = ObjC.use('UIScreen').mainScreen();\nscreen.brightness()"
        let rows = ToolArgumentLabel.rows(of: #"{"script":"var screen = ObjC.use('UIScreen').mainScreen();\nscreen.brightness()","timeout":5}"#, order: tool.argumentOrder, title: tool.interfaceName)
        #expect(rows == [.init(label: String(localized: "Details"), value: script), .init(label: String(localized: "Timeout (Seconds)"), value: "5")])

        let clamped = ModelToolArguments(object: ["script": "ObjC.use('UIScreen')", "timeout": 999])
        #expect(await tool.approvalSummary(for: clamped) == String(localized: "Time limit: \(60) seconds") && tool.approvalCode(for: clamped) == "ObjC.use('UIScreen')")
        #expect(await tool.approvalSummary(for: ModelToolArguments(object: ["script": ""])) == nil && tool.approvalCode(for: ModelToolArguments(object: [:])) == nil)
        #expect(tool.toolDescription.contains("files, settings and the network") && !tool.toolDescription.contains("There is no file"))

        #expect(try MTFlowDownScriptTool.parse(ModelToolArguments(object: ["script": "1"])) == .init(script: "1", timeout: 10))
        #expect(try MTFlowDownScriptTool.parse(ModelToolArguments(object: ["script": "1", "timeout": 999])).timeout == 60)
        #expect(try MTFlowDownScriptTool.parse(ModelToolArguments(object: ["script": "1", "timeout": 0])).timeout == 1)
        #expect(throws: NSError.self) { try MTFlowDownScriptTool.parse(ModelToolArguments(object: ["script": ""])) }
        #expect(throws: NSError.self) { try MTFlowDownScriptTool.parse(ModelToolArguments(object: ["script": "1", "timeout": "soon"])) }
        #expect(throws: NSError.self) { try MTFlowDownScriptTool.parse(ModelToolArguments(object: ["script": "1", "timeout": 2.5])) }

        // Whole numbers beyond Int, as a model may write them, are clamped instead of trapping before the card shows.
        for (json, timeout) in [
            (#"{"script":"1","timeout":9223372036854775808}"#, 60), (#"{"script":"1","timeout":1e300}"#, 60),
            (#"{"script":"1","timeout":-9223372036854775809}"#, 1), (#"{"script":"1","timeout":-1e300}"#, 1),
        ] {
            let arguments = ModelToolArguments(json: json)
            #expect(try MTFlowDownScriptTool.parse(arguments).timeout == timeout, "\(json)")
            #expect(await tool.approvalSummary(for: arguments) == String(localized: "Time limit: \(timeout) seconds") && tool.approvalCode(for: arguments) == "1", "\(json)")
        }
        #expect(try MTFlowDownScriptTool.parse(ModelToolArguments(object: ["script": "1", "timeout": Double(UInt64(1) << 63)])).timeout == 60)
    }

    @Test
    func `flowdown_script stays off even when its default cannot be read`() throws {
        #expect(!(MTFlowDownScriptTool.self as any ConfigurableModelTool.Type).isEnabledByDefault)
        let storage = ConfigurableKit.storage
        #expect(storage.value(forKey: UnreadableDefaultTool.controlObject.key) == nil && storage.value(forKey: LenientDefaultTool.controlObject.key) == nil)
        #expect(!(UnreadableDefaultTool.self as any ConfigurableModelTool.Type).isEnabledByDefault && !UnreadableDefaultTool().isEnabled)
        #expect((LenientDefaultTool.self as any ConfigurableModelTool.Type).isEnabledByDefault && LenientDefaultTool().isEnabled)
    }

    @Test
    func `flowdown_script description names the shared folder without any path and sharedFolder returns it`() async throws {
        let sentence = "The user's shared folder is called FlowDown (浮望 in Chinese) in the Files app, and it is what the user means by the shared folder or files in the Files app: FlowDown.sharedFolder() returns its absolute path, or null on a Mac, where there is none."
        #expect(MTFlowDownScriptTool.sharedFolderSentence == sentence)
        let description = MTFlowDownScriptTool().toolDescription
        #expect(description == MTFlowDownScriptTool().toolDescription && description.contains("including its files, settings and the network.\n\(sentence)\n\n"))
        // Twice in the opening and the sentence, once in the file functions.
        #expect(description.components(separatedBy: "shared folder").count == 5 && !description.contains("File Provider Storage"))
        #if !targetEnvironment(macCatalyst)
            if let live = SharedFiles.folderURL() {
                #expect(!description.contains(live.path) && !description.contains(live.deletingLastPathComponent().path))
            }
        #endif

        let tool = MTFlowDownScriptTool()
        let output = try await tool.execute(ModelToolArguments(object: ["script": "var p = FlowDown.sharedFolder(); p === null ? 'null' : p"]), context: .headless)
        #if targetEnvironment(macCatalyst)
            #expect(output.text == "Result: null")
        #else
            // Builds without the App Group entitlement, as on CI, have no container, and the function returns null.
            if let live = SharedFiles.folderURL() {
                #expect(output.text == "Result: \(live.path)" && MTFlowDownScriptTool.sharedFolderPath() == live.path)
                var isDirectory: ObjCBool = false
                #expect(FileManager.default.fileExists(atPath: live.path, isDirectory: &isDirectory) && isDirectory.boolValue)
            } else {
                #expect(output.text == "Result: null" && MTFlowDownScriptTool.sharedFolderPath() == nil)
            }
        #endif
        let names = try await tool.execute(ModelToolArguments(object: ["script": "Object.keys(FlowDown).sort().join(',')"]), context: .headless)
        #expect(names.text == "Result: createFolder,deleteItem,listConversations,listFolder,moveItem,readConversation,readDocument,readImage,readText,replaceText,searchConversations,sharedFolder,writeText")
    }

    @Test @MainActor
    func `flowdown_script stays off until the user turns it on while other tools keep their defaults`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let storage = ConfigurableKit.storage
        let manager = ModelToolsManager.shared
        let keys = manager.tools.map { type(of: $0).controlObject.key }
        let stored = keys.map { storage.value(forKey: $0) }
        defer { for (key, data) in zip(keys, stored) { storage.setValue(data, forKey: key) } }
        for key in keys { storage.setValue(nil, forKey: key) }

        let chatView = ChatView()
        func toolsMenuStates() throws -> [String: UIMenuElement.State] {
            let menu = chatView.onRichEditorBuildAlternativeToolsMenu(isEnabled: true) { _ in }
            let builtin = try #require(menu.compactMap { $0 as? UIMenu }.first { $0.title == String(localized: "Built-in Tools") })
            return Dictionary(builtin.children.compactMap { $0 as? UIAction }.map { ($0.title, $0.state) }) { first, _ in first }
        }
        func settingsRowIsOn(_ tool: any ConfigurableModelTool) throws -> Bool {
            try #require(tool.createConfigurableObjectView() as? ConfigurableToggleView).switchView.isOn
        }

        let script = try #require(manager.tools.first { $0.functionName == "flowdown_script" })
        var menu = try toolsMenuStates()
        #expect(MTFlowDownScriptTool.controlObject.key == "wiki.qaq.ModelTools.FlowDownScriptTool.enabled" && !MTFlowDownScriptTool.isEnabledByDefault)
        #expect(!script.isEnabled && !manager.enabledTools.contains { $0.functionName == "flowdown_script" })
        #expect(try !settingsRowIsOn(script) && menu[script.interfaceName] == .off)
        // The conversation features live inside Advanced Features, so nothing else offers them.
        #expect(menu[String(localized: "Advanced Features")] == .off && menu.keys.filter { $0.localizedCaseInsensitiveContains("conversation") }.isEmpty)

        let others = manager.tools.filter { $0.functionName != "flowdown_script" }
        #expect(Set(manager.enabledTools.map(\.functionName)) == Set(others.map(\.functionName)))
        for tool in others {
            #expect(tool.isEnabled && type(of: tool).controlObject.valueStorage.defaultValue == true, "\(tool.functionName)")
        }
        for tool in manager.configurableTools where tool.functionName != "flowdown_script" {
            #expect(try settingsRowIsOn(tool) && menu[tool.interfaceName] == .on, "\(tool.functionName)")
        }
        for group in [String(localized: "Calendar Tools"), String(localized: "Reminder Tools")] {
            #expect(menu[group] == .on, "\(group)")
        }

        script.isEnabled = true
        menu = try toolsMenuStates()
        #expect(script.isEnabled && manager.enabledTools.contains { $0.functionName == "flowdown_script" })
        #expect(try settingsRowIsOn(script) && menu[script.interfaceName] == .on)
        script.isEnabled = false
        #expect(!script.isEnabled && !manager.enabledTools.contains { $0.functionName == "flowdown_script" } && storage.value(forKey: MTFlowDownScriptTool.controlObject.key) != nil)
    }

    @Test
    func `flowdown_script reports results errors and timeouts as tool output`() async throws {
        let tool = MTFlowDownScriptTool()
        let output = try await tool.execute(ModelToolArguments(object: ["script": "console.log('hi'); 40 + 2"]), context: .headless)
        #expect(output.text == "Console output:\nhi\n\nResult: 42")
        #expect(try await tool.execute(ModelToolArguments(object: ["script": "'quiet'"]), context: .headless).text == "Result: quiet")

        do {
            _ = try await tool.execute(ModelToolArguments(object: ["script": "console.log('step'); ObjC.classes.NSObject.new().fdMissing()"]), context: .headless)
            Issue.record("expected the call to fail")
        } catch {
            #expect(error.localizedDescription.contains("does not respond to fdMissing") && error.localizedDescription.hasSuffix("Console output:\nstep"))
        }
        do {
            _ = try await tool.execute(ModelToolArguments(object: ["script": "while (true) {}", "timeout": 1]), context: .headless)
            Issue.record("expected a timeout")
        } catch {
            #expect(error.localizedDescription == String(localized: "Did not finish within \(1) seconds and was stopped."))
        }

        // A script stuck in a call the time limit cannot interrupt is not reported as stopped.
        let unstopped = ScriptOutcome(status: .timedOut, text: "", console: "step\n", halted: false)
        do {
            _ = try MTFlowDownScriptTool.output(for: unstopped, timeout: 3)
            Issue.record("expected a timeout")
        } catch {
            let expected = String(localized: "Did not finish within \(3) seconds and could not be stopped. It may still be running.")
            #expect(error.localizedDescription == "\(expected)\n\nConsole output:\nstep")
        }
    }

    @Test
    func `hidden characters in a script are written out as escapes`() {
        let revealed = ToolApprovalCode.reveal("a\u{202E}b\u{200B}c\u{3164}d\u{FE0F}\u{00A0}e\r\n\tf 字")
        #expect(revealed.text == #"a\u{202E}b\u{200B}c\u{3164}d\u{FE0F}\u{00A0}e\u{000D}"# + "\n\tf 字")
        #expect(revealed.escapes.count == 6 && revealed.escapes.first == NSRange(location: 1, length: 8))
        #expect(ToolApprovalCode.reveal("ObjC.use('UIScreen')") == .init(text: "ObjC.use('UIScreen')", escapes: []))
    }

    @Test @MainActor
    func `the approval card shows the reason and time limit and keeps the code behind View Details`() throws {
        let card = ToolApprovalSection()
        card.frame = CGRect(x: 0, y: 0, width: 393, height: 800)
        let name = String(localized: "Advanced Features")
        let limit = String(localized: "Time limit: \(60) seconds")
        card.show(ScriptToolText.request(code: "ObjC.use('UIScreen')\u{202E}", reason: "Check the brightness", summary: limit))
        card.layoutIfNeeded()
        let scroll = try #require(card.subviews.compactMap { $0 as? UIScrollView }.first)
        func labels() -> [UILabel] { scroll.subviews.compactMap { $0 as? UILabel }.filter { !$0.isHidden } }
        let collapsedHeight = card.heightPublisher.value

        #expect(!card.showsCode && labels().map(\.text) == [name, String(localized: "Model’s Reason"), "Check the brightness", limit])
        let timeLimit = try #require(labels().last)
        let details = try #require(scroll.subviews.compactMap { $0 as? UIButton }.first)
        #expect(details.configuration?.title == String(localized: "View Details") && details.frame.minY >= timeLimit.frame.maxY && details.frame.minX == 0)
        #expect(details.frame.width < scroll.bounds.width && details.frame.maxY == scroll.contentSize.height && labels()[2].textColor == .label)

        details.sendActions(for: .touchUpInside)
        card.layoutIfNeeded()
        let expanded = labels()
        #expect(card.showsCode && details.superview == nil && !scroll.subviews.contains { $0 is UIButton })
        #expect(expanded.map(\.text) == [name, String(localized: "Model’s Reason"), "Check the brightness", limit, #"ObjC.use('UIScreen')\u{202E}"#])
        let font = try #require(expanded[4].attributedText?.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        #expect(font.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) && expanded[4].frame.minY > timeLimit.frame.maxY && expanded[4].frame.width == scroll.bounds.width)
        // The card now ends at the code: one short line can be shorter than View Details was.
        #expect(card.heightPublisher.value != collapsedHeight && scroll.contentSize.height == expanded[4].frame.maxY && scroll.frame.height == scroll.contentSize.height)
        #expect(!expanded.contains { $0.text?.contains("999") == true })
        details.sendActions(for: .touchUpInside)
        #expect(labels().count == expanded.count)

        // Every new request starts with its code hidden, and a card without code has no View Details.
        card.show(ScriptToolText.request(code: "1", reason: nil, summary: limit))
        #expect(!card.showsCode && labels().map(\.text) == [name, limit] && scroll.subviews.contains { $0 is UIButton })
        card.show(ModelToolApprovalRequest(id: UUID(), toolName: "Add to Calendar", icon: "calendar", source: nil, reason: "Save it", summary: "Event: Dentist", arguments: "{}"))
        #expect(!scroll.subviews.contains { $0 is UIButton } && labels().map(\.text) == ["Add to Calendar", "Save it", "Event: Dentist"])
    }

    @Test(arguments: [CGSize(width: 320, height: 568), CGSize(width: 440, height: 956), CGSize(width: 820, height: 1180), CGSize(width: 1280, height: 800)])
    @MainActor
    func `the approval card fits narrow and wide windows collapsed and expanded and long code scrolls`(size: CGSize) throws {
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        let card = ToolApprovalSection()
        host.view.addSubview(card)
        card.frame = CGRect(x: 16, y: 0, width: size.width - 32, height: 0)
        let code = (1 ... 300).map { "var line\($0) = FlowDown.listConversations({limit: \($0 % 50 + 1)}).map(function (item) { return item.title; });" }.joined(separator: "\n")
        let reason = "Find the price we agreed on in the conversation next door, then compare it with this month's numbers"
        card.show(ScriptToolText.request(code: code, reason: reason, summary: String(localized: "Time limit: \(10) seconds")))
        card.layoutIfNeeded()
        let scroll = try #require(card.subviews.compactMap { $0 as? UIScrollView }.first)
        let actions = card.subviews.compactMap { $0 as? UIButton }
        let details = try #require(scroll.subviews.compactMap { $0 as? UIButton }.first)
        let collapsed = card.heightPublisher.value
        #expect(actions.count == 2 && scroll.frame.height == scroll.contentSize.height, "\(size)")
        #expect(details.frame.minX == 0 && details.frame.maxX <= scroll.bounds.width && details.frame.maxY == scroll.contentSize.height, "\(size)")
        for action in actions {
            #expect(action.frame.minY >= scroll.frame.maxY && action.frame.maxY < collapsed && action.frame.maxX <= card.bounds.width, "\(size)")
        }

        details.sendActions(for: .touchUpInside)
        card.layoutIfNeeded()
        let expanded = card.heightPublisher.value
        let codeLabel = try #require(scroll.subviews.compactMap { $0 as? UILabel }.last)
        #expect(card.showsCode && codeLabel.attributedText?.string == code && codeLabel.frame.width == scroll.bounds.width, "\(size)")
        // The card stops at half the window and the code scrolls inside it, with the buttons still below.
        #expect(expanded > collapsed && scroll.frame.height <= size.height / 2 && scroll.contentSize.height > scroll.frame.height, "\(size)")
        for action in actions {
            #expect(action.frame.minY >= scroll.frame.maxY && action.frame.maxY < expanded && action.frame.maxX <= card.bounds.width, "\(size)")
        }
    }

    @Test
    func `nothing the user sees of Advanced Features says script in any language`() throws {
        for (language, name) in ScriptToolText.names {
            let bundle = try ScriptToolText.bundle(language)
            let explain = String(localized: MTFlowDownScriptTool.controlObject.explain, bundle: bundle)
            #expect(String(localized: MTFlowDownScriptTool.controlObject.title, bundle: bundle) == name, "\(language)")
            #expect(explain.contains(language.hasPrefix("zh") ? "浮望" : "FlowDown") && (language == "en" || explain != ScriptToolText.englishExplain), "\(language)")
            // Require Confirmation names Advanced Features in every language.
            #expect(String(localized: ModelToolAuthorization.configurableObject.explain, bundle: bundle).contains(name), "\(language)")
            for value in ScriptToolText.userVisible {
                let text = String(localized: value, bundle: bundle)
                #expect(!ScriptToolText.mentionsScript(text), "\(language): \(text)")
            }
        }
        let english = try ScriptToolText.bundle("en")
        let chinese = try ScriptToolText.bundle("zh-Hans")
        #expect(String(localized: MTFlowDownScriptTool.controlObject.explain, bundle: english) == ScriptToolText.englishExplain)
        #expect(String(localized: MTFlowDownScriptTool.controlObject.explain, bundle: chinese) == "允许大语言模型以浮望的身份和权限，按约定的方式读写应用内的数据。")
        #expect(String(localized: ModelToolAuthorization.configurableObject.explain, bundle: english) == "Asks before tools use your calendar, reminders, or location, before tools from MCP servers run, and before Advanced Features runs.")
        #expect(String(localized: ModelToolAuthorization.configurableObject.explain, bundle: chinese) == "在工具使用你的日历、提醒事项或位置前，运行 MCP 服务器的工具前，以及使用复杂功能前先向你确认。")
        #expect(String(localized: "When this is off, tools run without asking, including ones that change your calendar or reminders. Reading web pages never asks.", bundle: chinese) == "关闭后，工具会直接运行，包括会更改日历或提醒事项的工具。网页读取从不需要确认。")
        #expect(String(localized: "Nothing to run was provided.", bundle: chinese) == "没有提供要运行的内容。")
        #expect(String(localized: "Did not finish within \(5) seconds and was stopped.", bundle: chinese) == "未在 5 秒内完成，已停止运行。")
        #expect(String(localized: "View Details", bundle: chinese) == "查看详情" && String(localized: "Details", bundle: chinese) == "详情")

        // What the code puts on screen, from the same strings.
        var shown: [String] = [MTFlowDownScriptTool().interfaceName, String(localized: MTFlowDownScriptTool.controlObject.explain)]
        for arguments in [ModelToolArguments(object: ["script": ""]), ModelToolArguments(object: [:]), ModelToolArguments(object: ["script": "1", "timeout": "soon"])] {
            do {
                _ = try MTFlowDownScriptTool.parse(arguments)
                Issue.record("expected \(arguments.json) to be refused")
            } catch { shown.append(error.localizedDescription) }
        }
        for halted in [true, false] {
            do {
                _ = try MTFlowDownScriptTool.output(for: ScriptOutcome(status: .timedOut, text: "", console: "", halted: halted), timeout: 3)
            } catch { shown.append(error.localizedDescription) }
        }
        let calls: [() throws -> Any] = [{ try ScriptConversationAPI.parseList(["all"]) }, { try ScriptConversationAPI.parseSearch([]) }, { try ScriptConversationAPI.parseRead([]) }]
        for call in calls {
            do { _ = try call() } catch { shown.append(error.localizedDescription) }
        }
        // The card gets the arguments without the reason; the trace keeps it.
        shown += ToolArgumentLabel.rows(of: #"{"script":"return 1","timeout":5}"#, order: MTFlowDownScriptTool().argumentOrder, title: MTFlowDownScriptTool().interfaceName).compactMap(\.label)
        shown += ToolCallDetail(arguments: #"{"reason":"Find the price","script":"return 1","timeout":5}"#, result: "Result: 1", title: MTFlowDownScriptTool().interfaceName).sections.compactMap(\.name)
        #expect(shown.count == 16 && !shown.contains { $0.isEmpty })
        for text in shown { #expect(!ScriptToolText.mentionsScript(text), "\(text)") }
    }

    @Test
    func `a run that fails never says script in what the chat and the trace show`() async throws {
        let tool = MTFlowDownScriptTool()
        // Each run fails a different way and none of the code says script, so nothing the run reports may either.
        let runs: [(code: String, timeout: Int?, expected: String)] = [
            ("var a = 1;\nthrow new Error('boom')", nil, "Error: boom (code line 2)"),
            ("var = ;", nil, "SyntaxError"),
            ("if (true) {", nil, "SyntaxError"),
            ("ObjC.classes.NSObject.new().retain()", nil, "retain is not allowed: memory cannot be managed by hand here"),
            ("ObjC.classes.UIView.new().setFrame_({origin: {x: 1, y: 2}})", nil, "Argument 1 of setFrame: is missing field size; a CGRect is {origin: {x, y}, size: {width, height}}"),
            ("ObjC.classes.UIView.new().setFrame_(null)", nil, "Argument 1 of setFrame: must be a CGRect like {origin: {x, y}, size: {width, height}}, or an array of its fields in order"),
            ("ObjC.classes.NSMutableArray.new().addObject_({$handle: 987654})", nil, "Argument 1 of addObject: is not an object received in this run"),
            ("ObjC.classes.NSObject.new().hidden = true", nil, "Properties cannot be set on Objective-C objects"),
            ("FlowDown.readConversation()", nil, String(localized: "readConversation needs a conversation id or link, such as readConversation(list[0].id).")),
            ("console.log('working'); while (true) {}", 1, String(localized: "Did not finish within \(1) seconds and was stopped.")),
        ]
        for run in runs {
            var arguments: [String: Any] = ["script": run.code]
            if let timeout = run.timeout { arguments["timeout"] = timeout }
            do {
                let output = try await tool.execute(ModelToolArguments(object: arguments), context: .headless)
                Issue.record("expected \(run.code) to fail, got \(output.text)")
            } catch {
                let text = error.localizedDescription
                #expect(text.contains(run.expected) && !ScriptToolText.mentionsScript(text), "\(run.code): \(text)")
            }
        }
        // A host call made after the run was stopped ends with this, though the time limit's message replaces it.
        #expect(!ScriptToolText.mentionsScript(ScriptConversationAPI.stoppedError.localizedDescription))

        // Struct results and arguments, refused before, now come back as plain objects.
        let bounds = try await tool.execute(ModelToolArguments(object: ["script": "ObjC.classes.UIScreen.mainScreen().bounds()"]), context: .headless)
        #expect(bounds.text.hasPrefix(#"Result: {"origin":{"x":0,"y":0},"size":{"width":"#) && !ScriptToolText.mentionsScript(bounds.text), "\(bounds.text)")
        let frame = try await tool.execute(ModelToolArguments(object: ["script": "var v = ObjC.classes.UIView.new();\nv.setFrame_([[1, 2], [3, 4]]);\nv.frame()"]), context: .headless)
        #expect(frame.text == #"Result: {"origin":{"x":1,"y":2},"size":{"width":3,"height":4}}"#)
    }

    @Test @MainActor
    func `the trace of a run labels the reason, the code and the time limit in words`() {
        let arguments = #"{"reason":"Find the price","script":"var next = 1;\nreturn next","timeout":5}"#
        let detail = ToolCallDetail(arguments: arguments, result: "Result: 39", title: String(localized: "Advanced Features"))
        #expect(detail.sections.map(\.name) == [String(localized: "Model’s Reason"), String(localized: "Timeout (Seconds)"), String(localized: "Details"), String(localized: "Result")])
        #expect(detail.sections.map(\.key) == ["reason", "timeout", "script", nil] && detail.sections.map(\.value) == ["Find the price", "5", "var next = 1;\nreturn next", "Result: 39"])
        // The line under the step still leads with the reason and falls back to the code.
        let status = Message.ToolStatus(name: String(localized: "Advanced Features"), state: 1, message: "Result: 39")
        #expect(TraceStep(.tool("call", status: status), arguments: arguments).subtitle == "Find the price")
        #expect(TraceStep(.tool("call", status: status), arguments: #"{"script":"return 39"}"#).subtitle == "return 39")
        // Other tools keep their keys as sent.
        #expect(ToolCallDetail(arguments: #"{"reason":"Check","query":"launch"}"#, result: "", title: "Search").sections.map(\.name) == [String(localized: "Model’s Reason"), "query"])
    }
}

@Suite(.serialized)
struct ScriptToolShortcutsTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    @Test
    func `shortcuts never offer or run flowdown_script`() async throws {
        #expect(InferenceIntentHandler.Dependencies.live.webReaderToolSet().definition(named: "flowdown_script") == nil)
        var round = 0
        var reply: String?
        var deps = STTest.dependencies(capabilities: [.tool]) { _, messages, _, _ in
            round += 1
            if round == 1 { return makeResponseStream([.tool(ToolRequest(id: "call-script", name: "flowdown_script", args: #"{"script":"FlowDown.listConversations()"}"#))]) }
            for message in messages {
                if case let .tool(.text(text), id) = message, id == "call-script" { reply = text }
            }
            return makeResponseStream([.text("Done")])
        }
        deps.webReaderToolSet = { ModelToolSet(tools: [MTWebScraperTool(), MTFlowDownScriptTool()]) }
        let response = try await STTest.execute("Run a script", options: .init(allowsImages: false, enableWebReader: true), deps: deps)
        #expect(round == 2 && response == "Done" && reply?.contains("cannot run in Shortcuts") == true)
    }
}
