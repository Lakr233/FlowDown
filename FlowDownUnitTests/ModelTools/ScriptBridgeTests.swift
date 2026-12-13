@testable import FlowDown
import Foundation
import ScriptRuntime
import Testing

/// Methods with an `error:` slot whose results Foundation cannot be made to give on demand.
@objc(FDBridgeProbe)
final class BridgeProbe: NSObject {
    static let failure = NSError(domain: "FDBridgeProbe", code: 7, userInfo: [NSLocalizedDescriptionKey: "The probe failed."])

    @objc(pick:) func pick(_: Any?) -> String { "pick:" }
    @objc(pick:error:) func pick(_: Any?, error _: NSErrorPointer) -> String { "pick:error:" }
    @objc(load:from:) func load(_: Any?, from _: Any?) -> String { "load:from:" }
    @objc(load:from:error:) func load(_: Any?, from _: Any?, error _: NSErrorPointer) -> String { "load:from:error:" }
    @objc(fetch:error:) func fetch(_: Any?, error _: NSErrorPointer) -> String { "fetch:error:" }
    @objc(fetch:outError:) func fetch(_: Any?, outError _: NSErrorPointer) -> String { "fetch:outError:" }

    @objc(report:returning:error:) func report(_ fails: Bool, returning result: Any?, error: NSErrorPointer) -> Any? {
        if fails { error?.pointee = Self.failure }
        return result
    }

    @objc(check:returning:error:) func check(_ fails: Bool, returning result: Bool, error: NSErrorPointer) -> Bool {
        if fails { error?.pointee = Self.failure }
        return result
    }

    @objc(reset:error:) func reset(_ fails: Bool, error: NSErrorPointer) {
        if fails { error?.pointee = Self.failure }
    }

    @objc(tally:error:) func tally(_ fails: Bool, error: NSErrorPointer) -> Int {
        if fails { error?.pointee = Self.failure }
        return 7
    }
}

private enum BridgeTest {
    static func run(_ source: String) async -> ScriptOutcome {
        await withCheckedContinuation { continuation in
            ScriptRunner(source: source, timeout: 10).start { continuation.resume(returning: $0) }
        }
    }

    static func value(_ source: String) async -> String {
        let outcome = await run(source)
        return outcome.status == .succeeded ? outcome.text : "\(outcome.status.rawValue): \(outcome.text)"
    }

    static func strings(_ source: String) async -> [String] {
        let text = await value(source)
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String] ?? [text]
    }

    /// Runs each call in a function of its own and returns what each threw, or "sent".
    static func attempts(_ calls: [String], prelude: String) async -> [String] {
        let body = calls.map { "attempt(function () { \($0); })" }.joined(separator: ",\n")
        return await strings("function attempt(f) { try { f(); return 'sent'; } catch (e) { return e.message; } }\nvar C = ObjC.classes;\n\(prelude)\n[\(body)]")
    }

    /// A JavaScript string literal.
    static func literal(_ text: String) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
    }

    /// The localized description of the error a Foundation call throws.
    static func message(_ body: () throws -> Void) -> String {
        do {
            try body()
            return "no error"
        } catch {
            return error.localizedDescription
        }
    }

    static var documents: String {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
    }

    // BOOL is a signed char on Intel, so a BOOL result comes back there as 0 or 1.
    #if arch(x86_64)
        static let yes = "1"
        static let no = "0"
    #else
        static let yes = "true"
        static let no = "false"
    #endif
}

/// A directory of its own for one test, holding a.txt (3 bytes) and b.bin (10 bytes).
private struct Scratch {
    let url: URL
    var path: String { url.path }
    var file: String { url.appendingPathComponent("b.bin").path }
    var missing: String { url.appendingPathComponent("missing").path }

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("FDScriptBridgeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: url.appendingPathComponent("a.txt"))
        try Data(count: 10).write(to: url.appendingPathComponent("b.bin"))
    }

    /// Declares `fm`, `dir`, `file`, `missing` and `message(f)`, which returns what `f` threw.
    var prelude: String {
        """
        var fm = ObjC.classes.NSFileManager.defaultManager(), dir = \(BridgeTest.literal(path)), file = \(BridgeTest.literal(file)), missing = \(BridgeTest.literal(missing));
        function message(f) { try { f(); return 'no error'; } catch (e) { return e.message; } }

        """
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

struct ScriptBridgeTests {
    @Test
    func `contentsOfDirectoryAtPath error is reached in every style a model writes`() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let script = scratch.prelude + """
        function names(list) { return list.$value.sort().join(','); }
        [names(fm.contentsOfDirectoryAtPath_error_(dir)), names(fm.contentsOfDirectoryAtPath_error_(dir, null)),
         names(fm.contentsOfDirectoryAtPath_error(dir)), names(fm.contentsOfDirectoryAtPath(dir)),
         names(fm.contentsOfDirectoryAtPath_error(dir, undefined)), names(fm.contentsOfDirectoryAtPath_(dir)),
         names(fm['contentsOfDirectoryAtPath:error:'](dir)), names(fm['contentsOfDirectoryAtPath:'](dir))]
        """
        #expect(await BridgeTest.strings(script) == Array(repeating: "a.txt,b.bin", count: 8))
    }

    @Test
    func `a failing call throws the localized description of the error Foundation reports`() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let expected = BridgeTest.message { _ = try FileManager.default.contentsOfDirectory(atPath: scratch.missing) }
        #expect(expected != "no error" && !expected.isEmpty)
        let script = scratch.prelude + """
        [message(function () { fm.contentsOfDirectoryAtPath_error_(missing); }), message(function () { fm.contentsOfDirectoryAtPath_error_(missing, null); }),
         message(function () { fm.contentsOfDirectoryAtPath_error(missing); }), message(function () { fm.contentsOfDirectoryAtPath(missing); }),
         message(function () { fm.attributesOfItemAtPath(missing); }) === message(function () { fm.attributesOfItemAtPath_error_(missing, null); }) ? 'same' : 'differs',
         (function () { try { fm.contentsOfDirectoryAtPath(missing); } catch (e) { return e instanceof Error ? 'Error' : typeof e; } })()]
        """
        #expect(await BridgeTest.strings(script) == [expected, expected, expected, expected, "same", "Error"])

        let uncaught = await BridgeTest.run(scratch.prelude + "fm.contentsOfDirectoryAtPath(missing)")
        #expect(uncaught.status == .failed && uncaught.text.contains(expected), "\(uncaught.text)")
    }

    @Test
    func `attributesOfItemAtPath error gives the attributes with the file size`() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let script = scratch.prelude + """
        var a = fm.attributesOfItemAtPath_error_(file, null), b = fm.attributesOfItemAtPath(file), c = fm.attributesOfItemAtPath_error(file);
        [a.objectForKey_('NSFileSize'), b.objectForKey('NSFileSize'), c.$value.NSFileSize, a.objectForKey('NSFileType')]
        """
        #expect(await BridgeTest.value(script) == #"[10,10,10,"NSFileTypeRegular"]"#)
    }

    @Test
    func `URLForDirectory and URLsForDirectory take enum numbers and give the Documents URL`() async throws {
        let documents = BridgeTest.documents
        let expected = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false).path
        #expect(expected == documents)
        let single = """
        var fm = ObjC.classes.NSFileManager.defaultManager();
        [fm.URLForDirectory_inDomain_appropriateForURL_create_error_(9, 1, null, false).path(),
         fm.URLForDirectory_inDomain_appropriateForURL_create_error_(9, 1, null, false, null).path(),
         fm.URLForDirectory_inDomain_appropriateForURL_create_(9, 1, null, false).path(),
         fm.URLForDirectory_inDomain_appropriateForURL_create(9, 1, null, false).path()]
        """
        #expect(await BridgeTest.strings(single) == Array(repeating: documents, count: 4))

        let list = """
        var fm = ObjC.classes.NSFileManager.defaultManager(), a = fm.URLsForDirectory_inDomains_(9, 1), b = fm.URLsForDirectory_inDomains(9, 1);
        [String(a.count()), a.objectAtIndex(0).path(), String(b.count()), b.firstObject().path(), b.$class.indexOf('Array') >= 0 ? 'array' : b.$class]
        """
        #expect(await BridgeTest.strings(list) == ["1", documents, "1", documents, "array"])
    }

    @Test
    func `BOOL methods with an error slot return true or throw`() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let made = scratch.url.appendingPathComponent("made/deeper").path
        let existing = scratch.url.appendingPathComponent("a.txt").path
        let createFailure = BridgeTest.message { try FileManager.default.createDirectory(atPath: existing, withIntermediateDirectories: false) }
        let removeFailure = BridgeTest.message { try FileManager.default.removeItem(atPath: scratch.missing) }
        #expect(createFailure != "no error" && removeFailure != "no error")
        let script = scratch.prelude + """
        var made = \(BridgeTest.literal(made)), other = dir + '/other', existing = \(BridgeTest.literal(existing));
        [String(fm.createDirectoryAtPath_withIntermediateDirectories_attributes_error_(made, true, null)),
         String(fm.createDirectoryAtPath_withIntermediateDirectories_attributes(other, false, null)),
         String(fm.fileExistsAtPath(made)), String(fm.fileExistsAtPath(other)),
         message(function () { fm.createDirectoryAtPath_withIntermediateDirectories_attributes_error_(existing, false, null); }),
         message(function () { fm.removeItemAtPath_error(missing); })]
        """
        let yes = BridgeTest.yes
        #expect(await BridgeTest.strings(script) == [yes, yes, yes, yes, createFailure, removeFailure])
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: made, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    @Test
    func `the error slot reports failure only by the method's result`() async {
        _ = BridgeProbe.self
        let script = """
        var p = ObjC.use('FDBridgeProbe').new();
        function message(f) { try { var r = f(); return r === undefined ? 'undefined' : r; } catch (e) { return 'threw: ' + e.message; } }
        [message(function () { return p.report_returning_error_(true, null, null); }),
         message(function () { return p.report_returning(true, 'kept'); }),
         message(function () { return p.report_returning(false, null); }),
         message(function () { return p.check_returning_error_(true, false, null); }),
         message(function () { return p.check_returning(true, true); }),
         message(function () { return p.check_returning(false, false); }),
         message(function () { return p.reset(true); }),
         message(function () { return p.reset_error_(false, null); }),
         message(function () { return p.tally(true); })]
        """
        let values = await BridgeTest.value(script)
        #expect(values == #"["threw: The probe failed.","kept",null,"threw: The probe failed.",\#(BridgeTest.yes),\#(BridgeTest.no),"threw: The probe failed.","undefined",7]"#)
    }

    @Test
    func `the selector a name spells wins and the variants are tried in order`() async {
        _ = BridgeProbe.self
        let script = """
        var p = ObjC.use('FDBridgeProbe').new();
        [p.pick(1), p.pick_(1), p.pick_error_(1), p.pick_error(1), p.pick_error_(1, null), p.load_from(1, 2), p.load_from_(1, 2), p.load_from_error_(1, 2),
         p.load_from_error(1, 2), p.fetch(1), p.fetch_(1), p.fetch_error(1, null), p.fetch_outError_(1, null)]
        """
        #expect(await BridgeTest.strings(script) == [
            "pick:", "pick:", "pick:error:", "pick:error:", "pick:error:", "load:from:", "load:from:", "load:from:error:",
            "load:from:error:", "fetch:error:", "fetch:error:", "fetch:error:", "fetch:outError:",
        ])
    }

    @Test
    func `only a null error argument is taken and only error slots may be left out`() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let messages = await BridgeTest.attempts([
            "fm.contentsOfDirectoryAtPath_error_(dir, {})",
            "fm.contentsOfDirectoryAtPath_error(dir, fm)",
            "fm.contentsOfDirectoryAtPath_error_(dir, 0)",
            "fm.contentsOfDirectoryAtPath_error_()",
            "fm.contentsOfDirectoryAtPath_error_(dir, null, 1)",
            "fm.contentsOfDirectoryAtPath_error(dir, null, 1)",
            "fm.fileExistsAtPath_isDirectory_(dir)",
            "fm.URLsForDirectory_inDomains_(9)",
            "fm.URLsForDirectory_inDomains(9)",
            "fm.contentsOfDirectory(dir)",
            "C.NSObject.new().fdNoSuch_thing(1, 2)",
            "C.FDBridgeProbe.new().fetch_outError_(1)",
            "C.FDBridgeProbe.new().fetch_outError(1)",
        ], prelude: scratch.prelude)
        #expect(messages == [
            "Argument 2 of contentsOfDirectoryAtPath:error: is a pointer (^@); only null can be passed",
            "Argument 2 of contentsOfDirectoryAtPath:error: is a pointer (^@); only null can be passed",
            "Argument 2 of contentsOfDirectoryAtPath:error: is a pointer (^@); only null can be passed",
            "contentsOfDirectoryAtPath:error: takes 2 arguments, got 0",
            "contentsOfDirectoryAtPath:error: takes 2 arguments, got 3 (variadic methods are not supported)",
            "Instance of NSFileManager does not respond to contentsOfDirectoryAtPath:error",
            "fileExistsAtPath:isDirectory: takes 2 arguments, got 1",
            "URLsForDirectory:inDomains: takes 2 arguments, got 1",
            "Instance of NSFileManager does not respond to URLsForDirectory:inDomains",
            "Instance of NSFileManager does not respond to contentsOfDirectory:",
            "Instance of NSObject does not respond to fdNoSuch:thing",
            "fetch:outError: takes 2 arguments, got 1",
            "Instance of FDBridgeProbe does not respond to fetch:outError",
        ])
    }

    @Test
    func `refused selectors stay refused when a variant reaches them`() async {
        let messages = await BridgeTest.attempts([
            "C.NSException.raise_format('FDScriptTestException', 'boom')",
            "C.NSString.stringWithContentsOfURL_encoding(url, 4)",
            "C.NSString.stringWithContentsOfURL(url)",
            "C.NSData.dataWithContentsOfURL_options(url, 0)",
            "C.NSFileHandle.fileHandleForReadingAtPath(path).readDataUpToLength(1)",
            "C.NSFileHandle.fileHandleForReadingAtPath(path).readDataUpToLength_(1)",
            "C.NSRunLoop.mainRunLoop().runMode_beforeDate('kCFRunLoopDefaultMode', soon)",
            "C.NSCondition.new().waitUntilDate(soon)",
        ], prelude: """
        var url = C.NSURL.fileURLWithPath_('/fd-missing'), path = C.NSBundle.mainBundle().executablePath(), soon = C.NSDate.dateWithTimeIntervalSinceNow_(0.01);
        """)
        #expect(messages.count == 8)
        #expect(messages.first == "raise:format: is variadic, and variadic methods are not supported")
        for message in messages.dropFirst() { #expect(message.contains("would block the app"), "\(message)") }
        #expect(ScriptRunner.refusal(forSelector: "raise:format") == nil && ScriptRunner.refusal(forSelector: "raise:format:") != nil)
    }

    @Test
    func `the model is told it may leave the error argument out`() {
        #expect(MTFlowDownScriptTool().toolDescription.contains("Methods ending in error: can be called without the error argument; a failure throws with Apple's message."))
    }

    @Test
    func `ordinary Foundation calls reach their methods in the styles a model writes`() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let calls = [
            "fm.fileExistsAtPath(file)",
            "fm.fileExistsAtPath_isDirectory(dir, null)",
            "fm.contentsAtPath(file).length()",
            "fm.enumeratorAtPath(dir).nextObject()",
            "fm.contentsOfDirectoryAtPath(dir).count()",
            "fm.contentsOfDirectoryAtPath_error(dir, null).count()",
            "fm.subpathsOfDirectoryAtPath_error(dir).count()",
            "fm.attributesOfItemAtPath(file).fileSize()",
            "fm.attributesOfFileSystemForPath_error(dir).count()",
            "fm.contentsOfDirectoryAtURL_includingPropertiesForKeys_options_error(C.NSURL.fileURLWithPath(dir), null, 0).count()",
            "fm.URLsForDirectory_inDomains(9, 1).count()",
            "fm.URLForDirectory_inDomain_appropriateForURL_create(9, 1, null, false).path()",
            "C.NSString.stringWithContentsOfFile_encoding_error(dir + '/a.txt', 4)",
            "C.NSString.stringWithContentsOfFile_encoding(dir + '/a.txt', 4)",
            "C.NSData.dataWithContentsOfFile_options_error(file, 0).length()",
            "C.NSURL.fileURLWithPath_isDirectory(dir, true).path()",
            "C.NSURL.URLWithString_relativeToURL('a', C.NSURL.URLWithString('https://example.com/')).absoluteString()",
            "C.NSMutableDictionary.dictionary().setObject_forKey('v', 'k')",
            "C.NSBundle.mainBundle().pathForResource_ofType('Info', 'plist')",
            "C.NSJSONSerialization.dataWithJSONObject_options_error({a: 1}, 0).length()",
            "C.NSJSONSerialization.JSONObjectWithData_options_error(C.NSJSONSerialization.dataWithJSONObject_options_error_({a: 1}, 0, null), 0).count()",
            "C.NSPropertyListSerialization.dataWithPropertyList_format_options_error({a: 1}, 200, 0).length()",
            "C.NSProcessInfo.processInfo().environment().objectForKey('HOME')",
            "C.NSBundle.mainBundle().objectForInfoDictionaryKey('CFBundleShortVersionString')",
            "C.NSArray.arrayWithArray([3, 1, 2]).sortedArrayUsingSelector('compare:').$value",
            "C.NSString.pathWithComponents(['/', 'tmp'])",
        ]
        let messages = await BridgeTest.attempts(calls, prelude: scratch.prelude)
        #expect(messages.count == calls.count)
        for (call, message) in zip(calls, messages) {
            #expect(message == "sent", "\(call): \(message)")
        }
    }
}
