import AVFoundation
@testable import FlowDown
import Foundation
import ObjectiveC
import QuartzCore
import ScriptRuntime
import Testing
import UIKit

/// Struct properties, and methods whose small integer arguments arrive intact only when the bridge counts the
/// arm64 registers each struct argument before them takes.
@objc(FDStructProbe)
final class StructProbe: NSObject {
    @objc var box = CGRect.zero
    @objc var span = NSRange(location: 0, length: 0)
    @objc var floatRange = UIFloatRange(minimum: 0, maximum: 0)
    /// Two 32-bit integers, and one, for the methods added under encodings with l and L.
    @objc var dimensions = CMVideoDimensions(width: 0, height: 0)
    @objc var small: Int32 = 0

    /// Both CGRects go in v0 to v7, so the six integers after them are in x2 to x7.
    @objc(floats:other:a:b:c:d:e:f:)
    func floats(_ first: CGRect, other: CGRect, a: Int16, b: Int16, c: Int16, d: Int16, e: Int16, f: Int8) -> String {
        let small = [Int(a), Int(b), Int(c), Int(d), Int(e), Int(f)].map(String.init).joined(separator: ",")
        return "\(Int(first.origin.x)),\(Int(first.size.height)),\(Int(other.origin.y)),\(Int(other.size.width))|\(small)"
    }

    /// The three NSRanges take x2 to x7, so both chars go on the stack, one byte apart.
    @objc(ranges:second:third:c:d:)
    func ranges(_ first: NSRange, second: NSRange, third: NSRange, c: Int8, d: Int8) -> String {
        "\(first.location),\(second.length),\(third.location)|\(c),\(d)"
    }

    /// Each CATransform3D is passed as a pointer in one register: the five take x2 to x6, the short is in x7,
    /// and the chars go on the stack.
    @objc(transforms:t2:t3:t4:t5:s:c:d:)
    func transforms(_ t1: CATransform3D, t2: CATransform3D, t3: CATransform3D, t4: CATransform3D, t5: CATransform3D, s: Int16, c: Int8, d: Int8) -> String {
        "\(Int(t1.m11)),\(Int(t2.m22)),\(Int(t3.m33)),\(Int(t4.m44)),\(Int(t5.m41))|\(s),\(c),\(d)"
    }

    /// Read whole registers: added below under short and char encodings, each sees -1 where the bridge widened a
    /// value in a register and 65535 or 255 where it did not. Swift does not rely on the caller's widening, but
    /// Objective-C methods do, so the bridge must widen every small integer that a register holds.
    @objc(registersAfterRects:other:a:b:c:d:e:f:)
    func registersAfterRects(_: CGRect, other _: CGRect, a: Int32, b: Int32, c: Int32, d: Int32, e: Int32, f: Int32) -> String {
        [a, b, c, d, e, f].map(String.init).joined(separator: ",")
    }

    @objc(registersAfterRanges:second:s:)
    func registersAfterRanges(_: NSRange, second _: NSRange, s: Int32) -> String {
        String(s)
    }

    @objc(registersAfterTransforms:t2:t3:t4:t5:s:)
    func registersAfterTransforms(_: CATransform3D, t2 _: CATransform3D, t3 _: CATransform3D, t4 _: CATransform3D, t5 _: CATransform3D, s: Int32) -> String {
        String(s)
    }

    /// Methods added under encodings no SDK struct has. Those that work reuse a property's implementation of the
    /// same size and registers, so the bridge meets structs it has no names for; the refused ones are never sent.
    static let added: Void = {
        func add(_ name: String, _ types: String, from selector: Selector?) {
            let never: @convention(block) (AnyObject) -> Void = { _ in }
            let implementation = selector.flatMap { class_getMethodImplementation(StructProbe.self, $0) } ?? imp_implementationWithBlock(never)
            class_addMethod(StructProbe.self, NSSelectorFromString(name), implementation, types)
        }
        add("nested", "{FDOuter={FDInner=dd}{FDInner=dd}}16@0:8", from: #selector(getter: StructProbe.box))
        add("setNested:", "v48@0:8{FDOuter={FDInner=dd}{FDInner=dd}}16", from: #selector(setter: StructProbe.box))
        add("pair", "{FDPair=iq}16@0:8", from: #selector(getter: StructProbe.span))
        add("setPair:", "v32@0:8{FDPair=iq}16", from: #selector(setter: StructProbe.span))
        add("flagged", "{FDFlagged=Bq}16@0:8", from: #selector(getter: StructProbe.span))
        add("setFlagged:", "v32@0:8{FDFlagged=Bq}16", from: #selector(setter: StructProbe.span))
        add("longs", "{FDLongs=lL}16@0:8", from: #selector(getter: StructProbe.dimensions))
        add("setLongs:", "v24@0:8{FDLongs=lL}16", from: #selector(setter: StructProbe.dimensions))
        add("smallLong", "l16@0:8", from: #selector(getter: StructProbe.small))
        add("setSmallLong:", "v20@0:8l16", from: #selector(setter: StructProbe.small))
        let rect = "{CGRect={CGPoint=dd}{CGSize=dd}}"
        let transform = "{CATransform3D=dddddddddddddddd}"
        add("shortsAfterRects:other:a:b:c:d:e:f:", "@@:\(rect)\(rect)sssssc", from: #selector(StructProbe.registersAfterRects(_:other:a:b:c:d:e:f:)))
        add("shortAfterRanges:second:s:", "@@:{_NSRange=QQ}{_NSRange=QQ}s", from: #selector(StructProbe.registersAfterRanges(_:second:s:)))
        add("shortAfterTransforms:t2:t3:t4:t5:s:", "@@:" + String(repeating: transform, count: 5) + "s", from: #selector(StructProbe.registersAfterTransforms(_:t2:t3:t4:t5:s:)))
        for (name, types) in [
            ("pointerPair", "{FDPointerPair=^vi}16@0:8"), ("objectPair", "{FDObjectPair=@i}16@0:8"),
            ("unionPair", "{FDUnionPair=i(FDEither=if)}8@0:8"), ("bitFields", "{FDBits=b3b5i}8@0:8"),
            ("cArray", "{FDArray=[4i]}16@0:8"), ("text", "{FDText=*i}16@0:8"),
            ("setPointerPair:", "v32@0:8{FDPointerPair=^vi}16"), ("setUnionPair:", "v24@0:8{FDUnionPair=i(FDEither=if)}16"),
            ("setBitFields:", "v24@0:8{FDBits=b3b5i}16"), ("setCArray:", "v32@0:8{FDArray=[4i]}16"),
        ] {
            add(name, types, from: nil)
        }
    }()
}

private enum StructTest {
    static func run(_ source: String) async -> ScriptOutcome {
        await withCheckedContinuation { continuation in
            ScriptRunner(source: source, timeout: 10).start { continuation.resume(returning: $0) }
        }
    }

    static func value(_ source: String) async -> String {
        let outcome = await run(source)
        return outcome.status == .succeeded ? outcome.text : "\(outcome.status.rawValue): \(outcome.text)"
    }

    static func parse(_ text: String) -> Any? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
    }

    /// Runs each call in a function of its own and returns what each threw, or "sent".
    static func attempts(_ calls: [String], prelude: String) async -> [String] {
        let body = calls.map { "attempt(function () { \($0); })" }.joined(separator: ",\n")
        let text = await value("function attempt(f) { try { f(); return 'sent'; } catch (e) { return e.message; } }\nvar C = ObjC.classes;\n\(prelude)\n[\(body)]")
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String] ?? [text]
    }

    static let matrixNames = (1 ... 4).flatMap { row in (1 ... 4).map { "m\(row)\($0)" } }

    /// A CATransform3D as the script sees it.
    static func matrix(_ values: [Int]) -> String {
        "{" + zip(matrixNames, values).map { "\"\($0)\":\($1)" }.joined(separator: ",") + "}"
    }

    static let identity = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
}

struct ScriptStructTests {
    @Test
    func `the structs given names keep the encodings their names are matched by`() throws {
        let encodings: [(NSValue, String)] = [
            (NSValue(cgPoint: .zero), "{CGPoint=dd}"), (NSValue(cgSize: .zero), "{CGSize=dd}"), (NSValue(cgVector: .zero), "{CGVector=dd}"),
            (NSValue(cgRect: .zero), "{CGRect={CGPoint=dd}{CGSize=dd}}"), (NSValue(range: NSRange(location: 0, length: 0)), "{_NSRange=QQ}"),
            (NSValue(uiEdgeInsets: .zero), "{UIEdgeInsets=dddd}"), (NSValue(directionalEdgeInsets: .zero), "{NSDirectionalEdgeInsets=dddd}"),
            (NSValue(uiOffset: .zero), "{UIOffset=dd}"), (NSValue(cgAffineTransform: .identity), "{CGAffineTransform=dddddd}"),
            (NSValue(caTransform3D: CATransform3DIdentity), "{CATransform3D=dddddddddddddddd}"),
            // CMTime is an anonymous struct, so it has no name to match and comes back as an array.
            (NSValue(time: .zero), "{?=qiIq}"),
        ]
        for (value, expected) in encodings {
            #expect(String(cString: value.objCType) == expected)
        }
        let methods: [(String, Selector, String)] = [
            ("UIView", #selector(getter: UIView.frame), "{CGRect={CGPoint=dd}{CGSize=dd}}"),
            ("UIScreen", #selector(getter: UIScreen.bounds), "{CGRect={CGPoint=dd}{CGSize=dd}}"),
            ("UIView", #selector(getter: UIView.transform), "{CGAffineTransform=dddddd}"),
            ("CALayer", #selector(getter: CALayer.transform), "{CATransform3D=dddddddddddddddd}"),
            // NSOperatingSystemVersion is anonymous too: an array of three numbers.
            ("NSProcessInfo", #selector(getter: ProcessInfo.operatingSystemVersion), "{?=qqq}"),
        ]
        for (name, selector, expected) in methods {
            let method = try #require(class_getInstanceMethod(NSClassFromString(name), selector), "\(name) \(selector)")
            let types = try #require(method_getTypeEncoding(method))
            #expect(String(cString: types).hasPrefix(expected), "\(selector): \(String(cString: types))")
        }
    }

    @Test
    func `bounds and frame read and write CGRect in object and array form`() async throws {
        let script = """
        var C = ObjC.classes, b = C.UIScreen.mainScreen().bounds(), v = C.UIView.new();
        v.setFrame_({origin: {x: 1, y: 2}, size: {width: 3, height: 4}});
        var first = v.frame();
        v.setFrame_([[5, 6], [7, 8]]);
        [b.origin.x === 0 && b.origin.y === 0 && b.size.width > 0 && b.size.height > 0, first, v.frame(), v.bounds(), v.center(),
         C.UIView.alloc().initWithFrame_({origin: {x: 1, y: 2}, size: {width: 3, height: 4}}).frame(), C.UIView.alloc().initWithFrame_([[1, 2], [3, 4]]).frame()]
        """
        let rect = #"{"origin":{"x":1,"y":2},"size":{"width":3,"height":4}}"#
        #expect(await StructTest.value(script) == #"[true,\#(rect),{"origin":{"x":5,"y":6},"size":{"width":7,"height":8}},{"origin":{"x":0,"y":0},"size":{"width":7,"height":8}},{"x":8.5,"y":10},\#(rect),\#(rect)]"#)
    }

    @Test
    func `NSRange CGSize CGVector UIEdgeInsets NSDirectionalEdgeInsets and UIOffset cross with their field names`() async throws {
        let script = """
        var C = ObjC.classes;
        var re = C.NSRegularExpression.regularExpressionWithPattern_options_error_('wor', 0, null);
        var data = C.NSData.alloc().initWithBase64EncodedString_options_('aGVsbG8gd29ybGQ=', 0), needle = C.NSData.alloc().initWithBase64EncodedString_options_('d29y', 0);
        var label = C.UILabel.new();
        label.setText_('Hello');
        var scroll = C.UIScrollView.new();
        scroll.setContentInset_({top: 1, left: 2, bottom: 3, right: 4});
        var insets = scroll.contentInset();
        scroll.setContentInset_([5, 6, 7, 8]);
        var view = C.UIView.new();
        view.setInsetsLayoutMarginsFromSafeArea_(false);
        view.setDirectionalLayoutMargins_({top: 1, leading: 2, bottom: 3, trailing: 4});
        var item = C.UIBarButtonItem.new();
        item.setTitlePositionAdjustment_forBarMetrics_({horizontal: 3, vertical: -2}, 0);
        var field = C.UIFieldBehavior.linearGravityFieldWithVector_({dx: 0, dy: 2});
        var vector = field.direction();
        field.setDirection_([1, 0]);
        [re.rangeOfFirstMatchInString_options_range_('hello world', 0, {location: 0, length: 11}), re.rangeOfFirstMatchInString_options_range_('hello world', 0, [0, 5]).length,
         data.rangeOfData_options_range_(needle, 0, {location: 0, length: 11}), label.sizeThatFits_({width: 1000, height: 1000}), label.sizeThatFits_([1000, 1000]),
         insets, scroll.contentInset(), view.directionalLayoutMargins(), item.titlePositionAdjustmentForBarMetrics_(0), vector, field.direction()]
        """
        let fitted = await MainActor.run { () -> CGSize in
            let label = UILabel()
            label.text = "Hello"
            return label.sizeThatFits(CGSize(width: 1000, height: 1000))
        }
        let text = await StructTest.value(script)
        let values = try #require(StructTest.parse(text) as? [Any], "\(text)")
        let size: [String: Any] = ["width": fitted.width, "height": fitted.height]
        let expected: [Any] = [
            ["location": 6, "length": 3], 0, ["location": 6, "length": 3], size, size,
            ["top": 1, "left": 2, "bottom": 3, "right": 4], ["top": 5, "left": 6, "bottom": 7, "right": 8],
            ["top": 1, "leading": 2, "bottom": 3, "trailing": 4], ["horizontal": 3, "vertical": -2], ["dx": 0, "dy": 2], ["dx": 1, "dy": 0],
        ]
        #expect(fitted.width > 0 && fitted.height > 0)
        #expect((values as NSArray).isEqual(to: expected), "\(values)")
        // No match is NSNotFound, which JavaScript reads as 2^63.
        #expect(await StructTest.value("ObjC.classes.NSRegularExpression.regularExpressionWithPattern_options_error_('xyz', 0, null).rangeOfFirstMatchInString_options_range_('abc', 0, [0, 3]).location === 9223372036854775807") == "true")
    }

    @Test
    func `CGAffineTransform and CATransform3D are read and written whole`() async throws {
        let script = """
        var C = ObjC.classes, view = C.UIView.new(), layer = C.CALayer.new();
        var before = [view.transform(), layer.transform()];
        view.setTransform_({a: 2, b: 0, c: 0, d: 3, tx: 4, ty: 5});
        var affine = view.transform();
        view.setTransform_([1, 0, 0, 1, 0, -6]);
        var names = [], values = [];
        for (var row = 1; row <= 4; row++) for (var column = 1; column <= 4; column++) names.push('m' + row + column);
        var matrix = {};
        names.forEach(function (name, index) { matrix[name] = index + 1; values.push(16 - index); });
        layer.setTransform_(matrix);
        layer.setSublayerTransform_(values);
        before.concat([affine, view.transform(), layer.transform(), layer.sublayerTransform()])
        """
        let expected = "[" + [
            #"{"a":1,"b":0,"c":0,"d":1,"tx":0,"ty":0}"#, StructTest.matrix(StructTest.identity),
            #"{"a":2,"b":0,"c":0,"d":3,"tx":4,"ty":5}"#, #"{"a":1,"b":0,"c":0,"d":1,"tx":0,"ty":-6}"#,
            StructTest.matrix(Array(1 ... 16)), StructTest.matrix(Array((1 ... 16).reversed())),
        ].joined(separator: ",") + "]"
        #expect(await StructTest.value(script) == expected)
    }

    @Test
    func `small integers after struct arguments keep their values wherever the registers put them`() async {
        _ = StructProbe.added
        let script = """
        var p = ObjC.use('FDStructProbe').new();
        function t(n) { return [n, 0, 0, 0, 0, n, 0, 0, 0, 0, n, 0, n, 0, 0, n]; }
        var named = {};
        StructNames.forEach(function (name, index) { named[name] = t(5)[index]; });
        [p.floats_other_a_b_c_d_e_f_({origin: {x: 1, y: 2}, size: {width: 3, height: 4}}, [[5, 6], [7, 8]], -1, -2, -3, -4, -5, -6),
         p.ranges_second_third_c_d_({location: 1, length: 2}, [3, 4], {location: 5, length: 6}, -3, 5),
         p.transforms_t2_t3_t4_t5_s_c_d_(t(1), t(2), t(3), t(4), named, -2, -3, 5),
         p.floats_other_a_b_c_d_e_f_([[0, 0], [0, 0]], [[0, 0], [0, 0]], 32767, -32768, 1, -1, 0, -128),
         p.shortsAfterRects_other_a_b_c_d_e_f_([[0, 0], [0, 0]], [[0, 0], [0, 0]], -1, -2, -3, -4, -5, -6),
         p.shortAfterRanges_second_s_([1, 2], [3, 4], -2),
         p.shortAfterTransforms_t2_t3_t4_t5_s_(t(1), t(2), t(3), t(4), t(5), -2)]
        """
        let names = "var StructNames = " + "[" + StructTest.matrixNames.map { "'\($0)'" }.joined(separator: ", ") + "];\n"
        let values = await StructTest.value(names + script)
        #expect(values == #"["1,4,6,7|-1,-2,-3,-4,-5,-6","1,4,5|-3,5","1,2,3,4,5|-2,-3,5","0,0,0,0|32767,-32768,1,-1,0,-128","-1,-2,-3,-4,-5,-6","-2","-2"]"#)
    }

    @Test
    func `structs without names cross as arrays of their fields in order`() async throws {
        _ = StructProbe.added
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let script = """
        var p = ObjC.use('FDStructProbe').new(), C = ObjC.classes;
        var range = p.floatRange();
        p.setFloatRange_([1.5, 2.5]);
        p.setNested_([[1, 2], [3, 4]]);
        var nested = [p.nested(), p.box()];
        p.setPair_([-7, 9]);
        var pair = [p.pair(), p.span()];
        p.setFlagged_([true, 5]);
        var flagged = [p.flagged(), p.span()];
        [C.NSProcessInfo.processInfo().operatingSystemVersion(), range, p.floatRange(), nested, pair, flagged, C.NSValue.valueWithCMTime_([600, 30, 1, 0]).CMTimeValue()]
        """
        let expected = "[[\(version.majorVersion),\(version.minorVersion),\(version.patchVersion)],[0,0],[1.5,2.5],"
            + #"[[[1,2],[3,4]],{"origin":{"x":1,"y":2},"size":{"width":3,"height":4}}],[[-7,9],{"location":4294967289,"length":9}],"#
            + #"[[true,5],{"location":1,"length":5}],[600,30,1,0]]"#
        #expect(await StructTest.value(script) == expected)
    }

    @Test
    func `a long in a type encoding is 32 bits in structs arguments and results`() async {
        _ = StructProbe.added
        var size = 0, alignment = 0
        _ = NSGetSizeAndAlignment("l", &size, &alignment)
        #expect(size == 4 && alignment == 4)
        _ = NSGetSizeAndAlignment("L", &size, &alignment)
        #expect(size == 4 && alignment == 4)
        _ = NSGetSizeAndAlignment("{FDLongs=lL}", &size, &alignment)
        #expect(size == 8 && alignment == 4)
        let script = """
        var p = ObjC.use('FDStructProbe').new();
        function attempt(f) { try { f(); return 'sent'; } catch (e) { return e.message; } }
        p.setLongs_([-5, 4000000000]);
        p.setSmallLong_(-7);
        [p.longs(), p.dimensions(), p.smallLong(), p.small(),
         attempt(function () { p.setLongs_([2147483648, 0]); }), attempt(function () { p.setLongs_([0, -1]); }),
         attempt(function () { p.setSmallLong_(-2147483649); }), p.longs(), p.smallLong()]
        """
        #expect(await StructTest.value(script) == "[[-5,4000000000],[-5,-294967296],-7,-7,"
            + #""Argument 1 of setLongs: field [0] must be a whole number from -2147483648 to 2147483647","#
            + #""Argument 1 of setLongs: field [1] must be a whole number from 0 to 4294967295","#
            + #""Argument 1 of setSmallLong: must be a whole number from -2147483648 to 2147483647",[-5,4000000000],-7]"#)
    }

    @Test
    func `an NSValue stays wrapped and gives its struct through $value or its own getter`() async throws {
        let script = """
        var C = ObjC.classes, a = C.UIView.new(), b = C.UIView.new();
        a.setFrame_({origin: {x: 1, y: 2}, size: {width: 3, height: 4}});
        var boxed = a.valueForKey_('frame');
        b.setValue_forKey_(boxed, 'frame');
        var animation = C.CABasicAnimation.animationWithKeyPath_('bounds');
        animation.setToValue_(boxed);
        var views = C.NSArray.arrayWithArray_([a, a]), range = C.NSValue.valueWithRange_({location: 1, length: 2});
        var pointer = C.NSValue.valueWithPointer_(null);
        [typeof boxed === 'object' && boxed.$isClass === false && typeof boxed.$handle === 'number', boxed.$value, boxed.CGRectValue(), b.frame(),
         animation.toValue().CGRectValue(), animation.toValue().$value, a.valueForKeyPath_('center').$value, views.valueForKey_('bounds').$value,
         typeof range.$handle === 'number', range.rangeValue(), range.$value, typeof pointer.$handle === 'number']
        """
        let text = await StructTest.value(script)
        let values = try #require(StructTest.parse(text) as? [Any], "\(text)")
        let frame: [String: Any] = ["origin": ["x": 1, "y": 2], "size": ["width": 3, "height": 4]]
        let bounds: [String: Any] = ["origin": ["x": 0, "y": 0], "size": ["width": 3, "height": 4]]
        let range: [String: Any] = ["location": 1, "length": 2]
        let expected: [Any] = [true, frame, frame, frame, frame, frame, ["x": 2.5, "y": 4], [bounds, bounds], true, range, range, true]
        #expect((values as NSArray).isEqual(to: expected), "\(values)")
    }

    @Test
    func `a struct argument of the wrong shape is refused before anything is sent`() async {
        _ = StructProbe.added
        let messages = await StructTest.attempts([
            "v.setFrame_(null)",
            "v.setFrame_('0 0 10 10')",
            "v.setFrame_(v)",
            "v.setFrame_({origin: {x: 1, y: 2}})",
            "v.setFrame_({origin: {x: 1}, size: {width: 3, height: 4}})",
            "v.setFrame_({origin: {x: 1, y: 2}, size: {width: 3, height: 4}, depth: 5})",
            "v.setFrame_({origin: {x: 1, y: 2, z: 0}, size: {width: 3, height: 4}})",
            "v.setFrame_({origin: {x: '1', y: 2}, size: {width: 3, height: 4}})",
            "v.setFrame_({origin: {x: true, y: 2}, size: {width: 3, height: 4}})",
            "v.setFrame_({origin: [1, 2], size: 5})",
            "v.setFrame_([[1, 2], [3]])",
            "v.setFrame_([1, 2, 3, 4])",
            "p.setSpan_({location: -1, length: 1})",
            "p.setSpan_([1.5, 1])",
            "p.setPair_({a: 1, b: 2})",
            "p.setPair_([2147483648, 1])",
            "p.setNested_([[1, 2], [3, 'x']])",
            "p.setFlagged_(['yes', 1])",
            "C.UIBarButtonItem.new().setTitlePositionAdjustment_forBarMetrics_({horizontal: 1}, 0)",
            "v.setFrame_({origin: {x: 1, y: 2}, size: {width: NaN, height: 4}})",
            "v.setFrame_([[Infinity, 2], [3, 4]])",
            "v.setFrame_({origin: {x: 1, y: -Infinity}, size: {width: 3, height: 4}})",
            "p.setNested_([[1, 2], [3, NaN]])",
            "p.setFloatRange_([0, Infinity])",
            "C.UIView.alloc().initWithFrame_([[0, 0], [NaN, NaN]])",
        ], prelude: """
        var v = C.UIView.new(), p = ObjC.use('FDStructProbe').new();
        v.setFrame_([[9, 9], [9, 9]]);
        p.setSpan_([9, 9]);
        """)
        let rect = "a CGRect is {origin: {x, y}, size: {width, height}}"
        let expectation = "must be a CGRect like {origin: {x, y}, size: {width, height}}, or an array of its fields in order"
        #expect(messages == [
            "Argument 1 of setFrame: \(expectation)",
            "Argument 1 of setFrame: \(expectation)",
            "Argument 1 of setFrame: \(expectation)",
            "Argument 1 of setFrame: is missing field size; \(rect)",
            "Argument 1 of setFrame: is missing field origin.y; a CGPoint is {x, y}",
            "Argument 1 of setFrame: has an unknown field depth; \(rect)",
            "Argument 1 of setFrame: has an unknown field origin.z; a CGPoint is {x, y}",
            "Argument 1 of setFrame: field origin.x must be a number",
            "Argument 1 of setFrame: field origin.x must be a number",
            "Argument 1 of setFrame: field size must be a CGSize like {width, height}, or an array of its fields in order",
            "Argument 1 of setFrame: field size must have 2 items (width, height), got 1",
            "Argument 1 of setFrame: must have 2 items (origin, size), got 4",
            "Argument 1 of setSpan: field location must be a whole number from 0 to 18446744073709551615",
            "Argument 1 of setSpan: field location must be a whole number from 0 to 18446744073709551615",
            "Argument 1 of setPair: must be an array of its 2 fields in order, like [int, long long]",
            "Argument 1 of setPair: field [0] must be a whole number from -2147483648 to 2147483647",
            "Argument 1 of setNested: field [1][1] must be a number",
            "Argument 1 of setFlagged: field [0] must be a number or a boolean",
            "Argument 1 of setTitlePositionAdjustment:forBarMetrics: is missing field vertical; a UIOffset is {horizontal, vertical}",
            "Argument 1 of setFrame: field size.width must be a finite number",
            "Argument 1 of setFrame: field origin.x must be a finite number",
            "Argument 1 of setFrame: field origin.y must be a finite number",
            "Argument 1 of setNested: field [1][1] must be a finite number",
            "Argument 1 of setFloatRange: field [1] must be a finite number",
            "Argument 1 of initWithFrame: field size.width must be a finite number",
        ])
        let unchanged = """
        var v = ObjC.classes.UIView.new(), p = ObjC.use('FDStructProbe').new();
        v.setFrame_([[9, 9], [9, 9]]);
        p.setSpan_([9, 9]);
        try { v.setFrame_({origin: {x: 1, y: 2}}); } catch (e) {}
        try { v.setFrame_({origin: {x: 1, y: 2}, size: {width: 3, height: 'x'}}); } catch (e) {}
        try { p.setSpan_({location: 1, length: -1}); } catch (e) {}
        try { v.setFrame_([[1, 2], [3, NaN]]); } catch (e) {}
        try { v.setFrame_({origin: {x: 1, y: 2}, size: {width: Infinity, height: 4}}); } catch (e) {}
        [v.frame(), p.span()]
        """
        #expect(await StructTest.value(unchanged) == #"[{"origin":{"x":9,"y":9},"size":{"width":9,"height":9}},{"location":9,"length":9}]"#)
        // A proxy may give an array any length; the message never shows a length that is not a count.
        let proxied = await StructTest.attempts([
            "v.setFrame_(new Proxy([], {get: function (target, key) { return key === 'length' ? NaN : undefined; }}))",
            "v.setFrame_(new Proxy([[1, 2], [3, 4]], {get: function (target, key) { return key === 'length' ? 2.5 : target[key]; }}))",
        ], prelude: "var v = C.UIView.new();")
        #expect(proxied.count == 2 && proxied.allSatisfy { $0.hasPrefix("Argument 1 of setFrame: ") && !$0.contains("nan") && !$0.contains("got 2") }, "\(proxied)")
    }

    @Test
    func `structs holding pointers objects unions C arrays or bit fields are refused with the reason`() async {
        _ = StructProbe.added
        let messages = await StructTest.attempts([
            "p.pointerPair()", "p.objectPair()", "p.unionPair()", "p.bitFields()", "p.cArray()", "p.text()",
            "p.setPointerPair_([null, 1])", "p.setUnionPair_([1, 2])", "p.setBitFields_([1, 2, 3])", "p.setCArray_([1, 2, 3, 4])",
        ], prelude: "var p = ObjC.use('FDStructProbe').new();")
        #expect(messages == [
            "pointerPair returns a struct (FDPointerPair) holding a pointer, which cannot be used here",
            "objectPair returns a struct (FDObjectPair) holding an object, which cannot be used here",
            "unionPair returns a struct (FDUnionPair) holding a union, which cannot be used here",
            "bitFields returns a struct (FDBits) holding a bit field, which cannot be used here",
            "cArray returns a struct (FDArray) holding a C array, which cannot be used here",
            "text returns a struct (FDText) holding a pointer, which cannot be used here",
            "Argument 1 of setPointerPair: is a struct (FDPointerPair) holding a pointer, which cannot be passed here",
            "Argument 1 of setUnionPair: is a struct (FDUnionPair) holding a union, which cannot be passed here",
            "Argument 1 of setBitFields: is a struct (FDBits) holding a bit field, which cannot be passed here",
            "Argument 1 of setCArray: is a struct (FDArray) holding a C array, which cannot be passed here",
        ])
    }

    @Test
    func `the model is told how structs are read and written`() {
        let description = MTFlowDownScriptTool().toolDescription
        #expect(description.contains("Structs of numbers come back as plain objects and are passed the same way: CGRect {origin: {x, y}, size: {width, height}}"))
        #expect(description.contains("NSRange {location, length}; other structs of numbers are arrays of their fields in order. An NSValue stays wrapped, and $value gives its struct as a plain object."))
        #expect(description.contains("Refused with an error: structs holding anything but numbers; pointer arguments other than null;"))
        #expect(!description.contains("struct arguments or return values") && !description.contains("\u{00B7}") && !description.contains("\u{2022}"))
    }
}
