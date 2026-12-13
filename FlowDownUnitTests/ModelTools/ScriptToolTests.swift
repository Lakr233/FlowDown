@testable import ChatClientKit
@testable import FlowDown
import Foundation
import ScriptRuntime
import Storage
import Testing

private enum ScriptTest {
    static func run(_ source: String, timeout: TimeInterval = 5) async -> ScriptOutcome {
        await withCheckedContinuation { continuation in
            ScriptRunner(source: source, timeout: timeout).start { continuation.resume(returning: $0) }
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
        #expect(await ScriptTest.value(script) == #"[3,"z","z-a-b",["z","a","b"],42,[1,"two",{"three":3}],true,"UIView",true]"#)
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
        #expect(values == #"["string","flow","number",1.5,"boolean",true,false,true,0,null,["object",false],"hey"]"#)
        #expect(await ScriptTest.value("var b = ObjC.classes.UIScreen.mainScreen().brightness(); typeof b === 'number' && b >= 0 && b <= 1") == "true")
        #expect(await ScriptTest.value("var x = 6;\nreturn x * 7;") == "42")
        #expect(await ScriptTest.value("ObjC.classes.NSData.dataWithBytes_length_(null, 0).length()") == "0")
    }

    @Test
    func `unknown selectors and raised exceptions become script errors`() async {
        #expect(await ScriptTest.error("ObjC.classes.NSObject.new().fdNoSuchMethod()").contains("Instance of NSObject does not respond to fdNoSuchMethod"))
        #expect(await ScriptTest.error("ObjC.classes.NSObject.fdNoSuch_(1)").contains("Class NSObject does not respond to fdNoSuch:"))
        #expect(await ScriptTest.error("var a = ObjC.classes.NSArray.array();\na.objectAtIndex_(5);").contains("objectAtIndex: raised NSRangeException"))
        #expect(await ScriptTest.error("ObjC.classes.NSException.raise_format_('FDScriptTestException', 'boom')").contains("FDScriptTestException: boom"))
        #expect(await ScriptTest.value("try { ObjC.classes.NSArray.array().objectAtIndex_(5); 'no' } catch (e) { e.message.indexOf('NSRangeException') >= 0 }") == "true")
        let thrown = await ScriptTest.error("var a = 1;\nnull.foo;")
        #expect(thrown.contains("TypeError") && thrown.contains("(line 2)"))
        #expect(await ScriptTest.error("var = ;").contains("SyntaxError"))
        #expect(await ScriptTest.value("1 + 1") == "2")
    }

    @Test
    func `structs pointers blocks and variadic calls are refused by type`() async {
        #expect(await ScriptTest.error("ObjC.classes.UIScreen.mainScreen().bounds()").contains("bounds returns a struct (CGRect)"))
        #expect(await ScriptTest.error("ObjC.classes.UIView.new().setFrame_(null)").contains("Argument 1 of setFrame: is a struct (CGRect)"))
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
        #expect(ScriptRunner.refusedSelectors.isSuperset(of: ["retain", "release", "autorelease", "dealloc", "retainCount", "_tryRetain"]))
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

        let runner = ScriptRunner(source: "while (true) {}", timeout: 30)
        let cancelStarted = clock.now
        async let cancelled = withCheckedContinuation { continuation in runner.start { continuation.resume(returning: $0) } }
        try await Task.sleep(for: .milliseconds(200))
        runner.cancel()
        let cancelledOutcome = await cancelled
        #expect(cancelledOutcome.status == .cancelled && clock.now - cancelStarted < .seconds(3))
        #expect(await ScriptTest.value("'still alive'") == "still alive")
    }
}

struct ScriptToolTests {
    @Test
    func `use_script contract approval toggle and arguments`() throws {
        let tool = MTScriptTool()
        #expect(tool.functionName == "use_script" && tool.access == .code && tool.argumentOrder == ["script", "timeout"] && tool.interfaceIcon == "curlybraces")
        #expect(tool.interfaceName == String(localized: "Script") && tool.toolDescription.contains("setValue_forKey_"))
        #expect(ModelToolsManager.shared.configurableTools.contains { $0.functionName == "use_script" })

        let saved = tool.isEnabled
        defer { tool.isEnabled = saved }
        tool.isEnabled = true
        #expect(ModelToolsManager.shared.enabledTools.contains { $0.functionName == "use_script" })
        tool.isEnabled = false
        #expect(!ModelToolsManager.shared.enabledTools.contains { $0.functionName == "use_script" })

        let savedConfirmation = ModelToolAuthorization.requiresConfirmation
        defer { ModelToolAuthorization.requiresConfirmation = savedConfirmation }
        for requiresConfirmation in [true, false] {
            ModelToolAuthorization.requiresConfirmation = requiresConfirmation
            #expect(ModelToolAuthorization.needsApproval(tool))
        }

        let script = "var screen = ObjC.use('UIScreen').mainScreen();\nscreen.brightness()"
        let rows = ToolArgumentLabel.rows(of: #"{"script":"var screen = ObjC.use('UIScreen').mainScreen();\nscreen.brightness()","timeout":5}"#, order: tool.argumentOrder, title: tool.interfaceName)
        #expect(rows == [.init(label: String(localized: "Script"), value: script), .init(label: String(localized: "Timeout (Seconds)"), value: "5")])

        #expect(try MTScriptTool.parse(ModelToolArguments(object: ["script": "1"])) == .init(script: "1", timeout: 10))
        #expect(try MTScriptTool.parse(ModelToolArguments(object: ["script": "1", "timeout": 999])).timeout == 60)
        #expect(try MTScriptTool.parse(ModelToolArguments(object: ["script": "1", "timeout": 0])).timeout == 1)
        #expect(throws: NSError.self) { try MTScriptTool.parse(ModelToolArguments(object: ["script": ""])) }
        #expect(throws: NSError.self) { try MTScriptTool.parse(ModelToolArguments(object: ["script": "1", "timeout": "soon"])) }
    }

    @Test
    func `use_script reports results errors and timeouts as tool output`() async throws {
        let tool = MTScriptTool()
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
            #expect(error.localizedDescription == String(localized: "The script did not finish within \(1) seconds and was stopped."))
        }
    }
}

@Suite(.serialized)
struct ScriptToolShortcutsTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    @Test
    func `shortcuts never offer or run use_script`() async throws {
        #expect(InferenceIntentHandler.Dependencies.live.webReaderToolSet().definition(named: "use_script") == nil)
        var round = 0
        var reply: String?
        var deps = STTest.dependencies(capabilities: [.tool]) { _, messages, _, _ in
            round += 1
            if round == 1 { return makeResponseStream([.tool(ToolRequest(id: "call-script", name: "use_script", args: #"{"script":"console.log(1)"}"#))]) }
            for message in messages {
                if case let .tool(.text(text), id) = message, id == "call-script" { reply = text }
            }
            return makeResponseStream([.text("Done")])
        }
        deps.webReaderToolSet = { ModelToolSet(tools: [MTWebScraperTool(), MTScriptTool()]) }
        let response = try await STTest.execute("Run a script", options: .init(allowsImages: false, enableWebReader: true), deps: deps)
        #expect(round == 2 && response == "Done" && reply?.contains("cannot run in Shortcuts") == true)
    }
}
