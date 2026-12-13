#import "ScriptBridge.h"

#import <objc/runtime.h>

#if !__has_feature(objc_arc)
#error ScriptRuntime must be compiled with ARC
#endif

/// Objects one run may hold before calls start failing: a loop that keeps
/// asking for objects must not take the app's memory with it.
static NSUInteger const FDHandleLimit = 100000;
/// How deep and how large a JavaScript value may be when it is converted to
/// a Foundation object, or a Foundation collection to a JavaScript value.
static NSUInteger const FDConversionDepthLimit = 32;
static NSUInteger const FDConversionCountLimit = 10000;

static NSString *FDPreludeSource(void);

// MARK: - Threads

/// Much of what a script reaches is UIKit, so every message to an object the
/// script holds is sent on the main thread. The script runs on a thread of its
/// own and nothing on the main thread waits for that thread, so waiting here
/// for the main thread cannot deadlock.
static void FDOnMain(dispatch_block_t block) {
    if (NSThread.isMainThread) {
        block();
    } else {
        dispatch_sync(dispatch_get_main_queue(), block);
    }
}

// MARK: - Runtime helpers

/// Asks the runtime rather than the object: a proxy forwards isKindOfClass:
/// and a bare NSProxy raises on it.
static BOOL FDIsKind(id object, Class kind) {
    for (Class cls = object_getClass(object); cls; cls = class_getSuperclass(cls)) {
        if (cls == kind) return YES;
    }
    return NO;
}

/// Objects a script receives as plain JavaScript values.
static BOOL FDIsPlainScalar(id object) {
    return FDIsKind(object, NSString.class) || FDIsKind(object, NSNumber.class) || FDIsKind(object, NSDate.class) ||
           FDIsKind(object, NSNull.class);
}

/// ARC's method-family rule: leading underscores are skipped and the family
/// word must end the name or be followed by a non-lowercase character, so
/// `initWithString:` is an initializer and `initialize` is not.
static BOOL FDInFamily(NSString *selector, NSString *family) {
    NSUInteger start = 0;
    while (start < selector.length && [selector characterAtIndex:start] == '_') start++;
    NSString *word = [selector substringFromIndex:start];
    if (![word hasPrefix:family]) return NO;
    if (word.length == family.length) return YES;
    unichar next = [word characterAtIndex:family.length];
    return next < 'a' || next > 'z';
}

/// Methods whose result the caller owns.
static BOOL FDReturnsOwned(NSString *selector) {
    for (NSString *family in @[ @"alloc", @"new", @"copy", @"mutableCopy", @"init" ]) {
        if (FDInFamily(selector, family)) return YES;
    }
    return NO;
}

static NSString *FDDescriptionOnMain(id object) {
    if (object_isClass(object)) return NSStringFromClass(object);
    @try {
        NSString *text = [object description];
        if (text && FDIsKind(text, NSString.class)) return [text copy];
    } @catch (NSException *exception) {
        return [NSString stringWithFormat:@"<%s: description raised %@>", object_getClassName(object), exception.name];
    }
    return [NSString stringWithFormat:@"<%s>", object_getClassName(object)];
}

/// A Foundation graph JavaScriptCore converts deeply: collections become
/// arrays and objects, values stay values, and anything else its description.
static id FDPlainOnMain(id object, NSUInteger depth, NSUInteger *budget) {
    if (!object || FDIsKind(object, NSNull.class)) return NSNull.null;
    if (FDIsKind(object, NSString.class)) return [object copy];
    if (FDIsKind(object, NSNumber.class) || FDIsKind(object, NSDate.class)) return object;
    if (object_isClass(object) || depth >= FDConversionDepthLimit) return FDDescriptionOnMain(object);
    if (FDIsKind(object, NSArray.class) || FDIsKind(object, NSSet.class) || FDIsKind(object, NSOrderedSet.class)) {
        NSMutableArray *items = [NSMutableArray array];
        for (id item in object) {
            if (*budget == 0) break;
            *budget -= 1;
            [items addObject:FDPlainOnMain(item, depth + 1, budget)];
        }
        return items;
    }
    if (FDIsKind(object, NSDictionary.class)) {
        NSMutableDictionary *items = [NSMutableDictionary dictionary];
        NSDictionary *dictionary = object;
        for (id key in dictionary) {
            if (*budget == 0) break;
            *budget -= 1;
            NSString *name = FDIsKind(key, NSString.class) ? [key copy] : FDDescriptionOnMain(key);
            items[name] = FDPlainOnMain(dictionary[key], depth + 1, budget);
        }
        return items;
    }
    return FDDescriptionOnMain(object);
}

static NSNumber *FDNumber(double value) {
    if (isfinite(value) && value == floor(value) && fabs(value) <= 9007199254740992.0) return @((long long)value);
    return @(value);
}

// MARK: - Type encodings

static char const FDQualifiers[] = "rnNoORVA";

static const char *FDUnqualified(const char *type) {
    while (*type && strchr(FDQualifiers, *type)) type++;
    return type;
}

static BOOL FDIsConst(const char *type) {
    for (; *type && strchr(FDQualifiers, *type); type++) {
        if (*type == 'r') return YES;
    }
    return NO;
}

static BOOL FDTypeIn(const char *type, const char *allowed) {
    return type[0] != '\0' && strchr(allowed, type[0]) != NULL;
}

/// "a struct (CGRect)", "a pointer (^v)": what a refusal names.
static NSString *FDTypeDescription(const char *type) {
    switch (type[0]) {
    case '{':
    case '(': {
        const char *start = type + 1;
        const char *end = start;
        while (*end && *end != '=' && *end != '}' && *end != ')') end++;
        NSString *name = [[NSString alloc] initWithBytes:start length:(NSUInteger)(end - start) encoding:NSUTF8StringEncoding];
        if (name.length == 0 || [name isEqualToString:@"?"]) name = @(type);
        return [NSString stringWithFormat:@"%@ (%@)", type[0] == '{' ? @"a struct" : @"a union", name];
    }
    case '[': return [NSString stringWithFormat:@"a C array (%s)", type];
    case '^': return [NSString stringWithFormat:@"a pointer (%s)", type];
    case 'b': return [NSString stringWithFormat:@"a bit field (%s)", type];
    default: return [NSString stringWithFormat:@"an unsupported type (%s)", type];
    }
}

static char const FDScalarTypes[] = "cCsSiIlLqQfdB";
static char const FDReturnTypes[] = "v@#:*cCsSiIlLqQfdB";
static char const FDArgumentTypes[] = "@#:*^cCsSiIlLqQfdB";

/// Structs, unions, C arrays, bit fields and pointer returns are refused
/// before anything is sent.
static NSString *FDSignatureProblem(NSMethodSignature *signature, NSString *selector) {
    const char *result = FDUnqualified(signature.methodReturnType);
    if (!FDTypeIn(result, FDReturnTypes)) {
        return [NSString stringWithFormat:@"%@ returns %@, which scripts cannot use", selector, FDTypeDescription(result)];
    }
    for (NSUInteger index = 2; index < signature.numberOfArguments; index++) {
        const char *type = FDUnqualified([signature getArgumentTypeAtIndex:index]);
        if (!FDTypeIn(type, FDArgumentTypes)) {
            return [NSString stringWithFormat:@"Argument %lu of %@ is %@, which scripts cannot pass", (unsigned long)(index - 1),
                                              selector, FDTypeDescription(type)];
        }
    }
    return nil;
}

/// The signature the object reports or, where it reports none, the one the
/// runtime describes. Sent on the main thread.
static NSMethodSignature *FDSignatureOnMain(id target, SEL selector) {
    Class cls = object_getClass(target);
    if (class_respondsToSelector(cls, @selector(methodSignatureForSelector:))) {
        @try {
            NSMethodSignature *signature = [target methodSignatureForSelector:selector];
            if (signature) return signature;
        } @catch (NSException *exception) {
        }
    }
    Method method = class_getInstanceMethod(cls, selector);
    const char *types = method ? method_getTypeEncoding(method) : NULL;
    if (!types) return nil;
    @try {
        return [NSMethodSignature signatureWithObjCTypes:types];
    } @catch (NSException *exception) {
        return nil;
    }
}

/// One argument or return value, large enough for every type let through.
typedef union {
    bool asBool;
    char asChar;
    unsigned char asUnsignedChar;
    short asShort;
    unsigned short asUnsignedShort;
    int asInt;
    unsigned int asUnsignedInt;
    long asLong;
    unsigned long asUnsignedLong;
    long long asLongLong;
    unsigned long long asUnsignedLongLong;
    float asFloat;
    double asDouble;
    void *asPointer;
    const char *asCString;
    SEL asSelector;
    uint8_t bytes[16];
} FDSlot;

// MARK: - Refusals

static NSSet<NSString *> *FDMemorySelectors(void) {
    static NSSet *selectors;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        selectors = [NSSet setWithArray:@[
            @"retain", @"release", @"autorelease", @"dealloc", @"retainCount", @"_tryRetain", @"_isDeallocating",
            @"allowsWeakReference", @"retainWeakReference", @".cxx_destruct", @"finalize",
        ]];
    });
    return selectors;
}

static NSSet<NSString *> *FDBlockingSelectors(void) {
    static NSSet *selectors;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        selectors = [NSSet setWithArray:@[ @"sleepForTimeInterval:", @"sleepUntilDate:" ]];
    });
    return selectors;
}

static NSString *FDRefusal(NSString *selector) {
    if ([FDMemorySelectors() containsObject:selector]) {
        return [NSString stringWithFormat:@"%@ is not allowed: scripts cannot manage memory by hand", selector];
    }
    if ([FDBlockingSelectors() containsObject:selector]) {
        return [NSString stringWithFormat:@"%@ is not allowed: it would block the app", selector];
    }
    return nil;
}

/// Key-value coding reaches methods by name, so a key passed to it is held to
/// the same rule as a selector.
static NSString *FDKeyRefusal(NSString *selector, id argument) {
    BOOL keyed = [selector rangeOfString:@"ValueFor" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                 [selector hasPrefix:@"setValue:"];
    if (!keyed || !FDIsKind(argument, NSString.class)) return nil;
    for (NSString *part in [(NSString *)argument componentsSeparatedByString:@"."]) {
        NSString *refusal = FDRefusal(part);
        if (refusal) return refusal;
    }
    return nil;
}

// MARK: - Bridge

@implementation FDScriptBridge {
    JSContext *_context;
    __weak id<FDScriptBridgeHost> _host;
    JSValue *_wrap;
    JSValue *_describe;
    NSMutableArray *_objects;
}

+ (NSSet<NSString *> *)refusedSelectors {
    return [FDMemorySelectors() setByAddingObjectsFromSet:FDBlockingSelectors()];
}

- (instancetype)initWithContext:(JSContext *)context host:(id<FDScriptBridgeHost>)host {
    self = [super init];
    if (self) {
        _context = context;
        _host = host;
        _objects = [NSMutableArray array];
    }
    return self;
}

- (NSString *)install {
    JSContext *context = _context;
    __weak FDScriptBridge *weakSelf = self;
    JSValue *natives = [JSValue valueWithNewObjectInContext:context];
    natives[@"findClass"] = ^JSValue *(NSString *name) {
        return [weakSelf findClassNamed:name];
    };
    natives[@"send"] = ^JSValue *(JSValue *handle, NSString *selector, JSValue *arguments) {
        return [weakSelf send:selector to:handle arguments:arguments];
    };
    natives[@"inspect"] = ^JSValue *(JSValue *handle, int aspect) {
        return [weakSelf inspect:handle aspect:aspect];
    };
    natives[@"emit"] = ^(NSString *line) {
        [weakSelf emit:line];
    };
    JSValue *setup = [context evaluateScript:FDPreludeSource() withSourceURL:[NSURL URLWithString:@"prelude.js"]];
    JSValue *exports = context.exception ? nil : [setup callWithArguments:@[ context.globalObject, natives ]];
    if (context.exception || !exports.isObject) {
        NSString *message = context.exception ? [context.exception toString] : nil;
        context.exception = nil;
        return message ?: @"The script runtime could not start";
    }
    _wrap = exports[@"wrap"];
    _describe = exports[@"describe"];
    return nil;
}

- (NSString *)describe:(JSValue *)value {
    JSValue *text = _describe ? [_describe callWithArguments:@[ value ]] : nil;
    if (text.isString) return [text toString];
    return [value toString] ?: @"undefined";
}

- (void)invalidate {
    _wrap = nil;
    _describe = nil;
    _context = nil;
    NSArray *objects = [_objects copy];
    [_objects removeAllObjects];
    // The last reference to a view must go on the main thread.
    if (objects.count) {
        dispatch_async(dispatch_get_main_queue(), ^{
            (void)objects.count;
        });
    }
}

// MARK: Helpers

- (JSValue *)undefined {
    return [JSValue valueWithUndefinedInContext:_context];
}

- (JSValue *)fail:(NSString *)message {
    _context.exception = [JSValue valueWithNewErrorFromMessage:message inContext:_context];
    return [self undefined];
}

- (BOOL)stopped {
    id<FDScriptBridgeHost> host = _host;
    return !host || [host scriptShouldStop];
}

- (JSValue *)wrap:(id)object {
    if (_objects.count >= FDHandleLimit) return [self fail:@"The script holds too many Objective-C objects"];
    [_objects addObject:object];
    return [_wrap callWithArguments:@[ @(_objects.count - 1) ]];
}

- (id)objectForHandle:(JSValue *)handle {
    if (!handle.isNumber) return nil;
    double raw = [handle toDouble];
    if (!(raw >= 0) || raw >= (double)_objects.count || raw != floor(raw)) return nil;
    return _objects[(NSUInteger)raw];
}

/// A value from Objective-C as the script sees it: strings, numbers, booleans
/// and dates as themselves, nil and NSNull as null, anything else wrapped.
- (JSValue *)valueForObject:(id)object keepWrapped:(BOOL)keepWrapped {
    if (!object || (!keepWrapped && FDIsKind(object, NSNull.class))) return [JSValue valueWithNullInContext:_context];
    if (!keepWrapped && FDIsPlainScalar(object)) return [JSValue valueWithObject:object inContext:_context];
    return [self wrap:object];
}

/// A value from the script as Objective-C receives it. Wrapped objects are
/// unwrapped and arrays and plain objects become collections.
- (id)objectFromValue:(JSValue *)value depth:(NSUInteger)depth count:(NSUInteger *)count problem:(NSString **)problem {
    if (value.isUndefined || value.isNull) return nil;
    if (value.isBoolean) return @([value toBool]);
    if (value.isNumber) return FDNumber([value toDouble]);
    if (value.isString) return [value toString];
    if (!value.isObject) {
        *problem = @"cannot be converted to an Objective-C object";
        return nil;
    }
    *count += 1;
    if (depth >= FDConversionDepthLimit || *count > FDConversionCountLimit) {
        *problem = @"is too large or too deeply nested to convert";
        return nil;
    }
    JSValue *handle = value[@"$handle"];
    if (handle.isNumber) {
        id object = [self objectForHandle:handle];
        if (!object) *problem = @"is not an object this script received";
        return object;
    }
    if (value.isDate) return [value toDate];
    JSContextRef context = _context.JSGlobalContextRef;
    JSObjectRef object = JSValueToObject(context, value.JSValueRef, NULL);
    if (!object) {
        *problem = @"cannot be converted to an Objective-C object";
        return nil;
    }
    if (JSObjectIsFunction(context, object)) {
        *problem = @"is a function, which cannot be passed to Objective-C";
        return nil;
    }
    if (value.isArray) {
        uint32_t length = [value[@"length"] toUInt32];
        NSMutableArray *array = [NSMutableArray array];
        for (uint32_t index = 0; index < length; index++) {
            id element = [self objectFromValue:[value valueAtIndex:index] depth:depth + 1 count:count problem:problem];
            if (*problem) return nil;
            [array addObject:element ?: NSNull.null];
        }
        return array;
    }
    NSMutableDictionary *dictionary = [NSMutableDictionary dictionary];
    JSPropertyNameArrayRef names = JSObjectCopyPropertyNames(context, object);
    size_t total = JSPropertyNameArrayGetCount(names);
    for (size_t index = 0; index < total && !*problem; index++) {
        NSString *key = CFBridgingRelease(JSStringCopyCFString(kCFAllocatorDefault, JSPropertyNameArrayGetNameAtIndex(names, index)));
        id element = [self objectFromValue:value[key] depth:depth + 1 count:count problem:problem];
        if (!*problem) dictionary[key] = element ?: NSNull.null;
    }
    JSPropertyNameArrayRelease(names);
    return *problem ? nil : dictionary;
}

/// Fills one argument. Returns NO with the context's exception set when the
/// value cannot be passed as `rawType`.
- (BOOL)fill:(FDSlot *)slot
        type:(const char *)rawType
       value:(JSValue *)value
    position:(NSUInteger)position
    selector:(NSString *)selector
       holds:(NSMutableArray *)holds {
    const char *type = FDUnqualified(rawType);
    BOOL empty = value.isNull || value.isUndefined;
    NSString *(^problem)(NSString *) = ^NSString *(NSString *detail) {
        return [NSString stringWithFormat:@"Argument %lu of %@ %@", (unsigned long)position, selector, detail];
    };
    switch (type[0]) {
    case '@': {
        if (type[1] == '?') {
            if (empty) return YES;
            [self fail:problem(@"is a block; only null can be passed for it")];
            return NO;
        }
        NSUInteger count = 0;
        NSString *issue = nil;
        id object = [self objectFromValue:value depth:0 count:&count problem:&issue];
        if (issue) {
            [self fail:problem(issue)];
            return NO;
        }
        NSString *refusal = FDKeyRefusal(selector, object);
        if (refusal) {
            [self fail:refusal];
            return NO;
        }
        if (object) [holds addObject:object];
        slot->asPointer = (__bridge void *)object;
        return YES;
    }
    case '#': {
        if (empty) return YES;
        id object = value.isString ? NSClassFromString([value toString]) : [self objectForHandle:value[@"$handle"]];
        if (!object || !object_isClass(object)) {
            [self fail:problem(@"must be a class, a class name or null")];
            return NO;
        }
        slot->asPointer = (__bridge void *)object;
        return YES;
    }
    case ':': {
        if (empty) return YES;
        NSString *name = value.isString ? [value toString] : nil;
        if (name.length == 0) {
            [self fail:problem(@"must be a selector name or null")];
            return NO;
        }
        NSString *refusal = FDRefusal(name);
        if (refusal) {
            [self fail:refusal];
            return NO;
        }
        slot->asSelector = NSSelectorFromString(name);
        return YES;
    }
    case '*': {
        // A method may write through a char *, so only a const one takes a string.
        if (empty) return YES;
        const char *bytes = value.isString && FDIsConst(rawType) ? [value toString].UTF8String : NULL;
        if (!bytes) {
            [self fail:problem(FDIsConst(rawType) ? @"must be a string or null" : @"is a writable C string; only null can be passed")];
            return NO;
        }
        NSData *storage = [NSData dataWithBytes:bytes length:strlen(bytes) + 1];
        [holds addObject:storage];
        slot->asCString = storage.bytes;
        return YES;
    }
    case '^':
        if (empty) return YES;
        [self fail:problem([NSString stringWithFormat:@"is a pointer (%s); only null can be passed", type])];
        return NO;
    default:
        break;
    }
    if (!FDTypeIn(type, FDScalarTypes) || !(value.isNumber || value.isBoolean)) {
        [self fail:problem(@"must be a number or a boolean")];
        return NO;
    }
    double number = [value toDouble];
    switch (type[0]) {
    case 'B': slot->asBool = [value toBool]; break;
    case 'c': slot->asChar = (char)number; break;
    case 'C': slot->asUnsignedChar = (unsigned char)number; break;
    case 's': slot->asShort = (short)number; break;
    case 'S': slot->asUnsignedShort = (unsigned short)number; break;
    case 'i': slot->asInt = (int)number; break;
    case 'I': slot->asUnsignedInt = (unsigned int)number; break;
    case 'l': slot->asLong = (long)number; break;
    case 'L': slot->asUnsignedLong = (unsigned long)number; break;
    case 'q': slot->asLongLong = (long long)number; break;
    case 'Q': slot->asUnsignedLongLong = (unsigned long long)number; break;
    case 'f': slot->asFloat = (float)number; break;
    default: slot->asDouble = number; break;
    }
    return YES;
}

// MARK: Natives

- (JSValue *)findClassNamed:(NSString *)name {
    if ([self stopped]) return [self fail:@"The script was stopped"];
    Class cls = name.length ? NSClassFromString(name) : Nil;
    if (!cls) return [JSValue valueWithNullInContext:_context];
    return [self wrap:cls];
}

- (void)emit:(NSString *)line {
    [_host scriptDidPrint:line ?: @""];
}

- (JSValue *)inspect:(JSValue *)handle aspect:(int)aspect {
    id object = [self objectForHandle:handle];
    if (!object) return [self fail:@"Not an object this script received"];
    switch (aspect) {
    case 1: return [JSValue valueWithObject:@(object_getClassName(object)) inContext:_context];
    case 2: return [JSValue valueWithBool:object_isClass(object) inContext:_context];
    case 3: {
        __block id plain = nil;
        FDOnMain(^{
            NSUInteger budget = FDConversionCountLimit;
            @try {
                plain = FDPlainOnMain(object, 0, &budget);
            } @catch (NSException *exception) {
                plain = nil;
            }
        });
        if (!plain) return [self fail:@"The object could not be converted"];
        return [JSValue valueWithObject:plain inContext:_context];
    }
    default: {
        __block NSString *text = nil;
        FDOnMain(^{
            text = FDDescriptionOnMain(object);
        });
        return [JSValue valueWithObject:text inContext:_context];
    }
    }
}

- (JSValue *)send:(NSString *)selectorName to:(JSValue *)handle arguments:(JSValue *)arguments {
    if ([self stopped]) return [self fail:@"The script was stopped"];
    id target = [self objectForHandle:handle];
    if (!target) return [self fail:@"Not an object this script received"];
    if (selectorName.length == 0) return [self fail:@"A method name is required"];
    NSString *refusal = FDRefusal(selectorName);
    if (refusal) return [self fail:refusal];

    SEL selector = NSSelectorFromString(selectorName);
    __block NSMethodSignature *signature = nil;
    FDOnMain(^{
        signature = FDSignatureOnMain(target, selector);
    });
    BOOL isClass = object_isClass(target);
    if (!signature) {
        return [self fail:[NSString stringWithFormat:@"%@ %s does not respond to %@", isClass ? @"Class" : @"Instance of",
                                                     object_getClassName(target), selectorName]];
    }
    NSString *signatureProblem = FDSignatureProblem(signature, selectorName);
    if (signatureProblem) return [self fail:signatureProblem];

    NSUInteger expected = signature.numberOfArguments - 2;
    NSUInteger given = [arguments[@"length"] toUInt32];
    if (given != expected) {
        NSString *message = [NSString stringWithFormat:@"%@ takes %lu argument%@, got %lu", selectorName, (unsigned long)expected,
                                                       expected == 1 ? @"" : @"s", (unsigned long)given];
        if (given > expected) message = [message stringByAppendingString:@" (variadic methods are not supported)"];
        return [self fail:message];
    }

    NSMutableArray *holds = [NSMutableArray array];
    NSMutableData *storage = [NSMutableData dataWithLength:MAX(expected, 1) * sizeof(FDSlot)];
    FDSlot *slots = storage.mutableBytes;
    for (NSUInteger index = 0; index < expected; index++) {
        const char *type = [signature getArgumentTypeAtIndex:index + 2];
        if (![self fill:&slots[index] type:type value:[arguments valueAtIndex:index] position:index + 1 selector:selectorName holds:holds]) {
            return [self undefined];
        }
    }

    const char *resultType = FDUnqualified(signature.methodReturnType);
    BOOL owned = FDReturnsOwned(selectorName);
    BOOL placeholder = FDInFamily(selectorName, @"alloc");
    // An initializer consumes its receiver and the script keeps its own
    // reference, so it is handed one more.
    BOOL consumesReceiver = !isClass && FDInFamily(selectorName, @"init");
    __block NSString *raised = nil;
    __block id resultObject = nil;
    __block NSString *resultText = nil;
    __block FDSlot result = {0};
    FDOnMain(^{
        @autoreleasepool {
            NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
            invocation.target = target;
            invocation.selector = selector;
            for (NSUInteger index = 0; index < expected; index++) {
                [invocation setArgument:&slots[index] atIndex:(NSInteger)(index + 2)];
            }
            if (consumesReceiver) (void)CFBridgingRetain(target);
            @try {
                [invocation invoke];
            } @catch (NSException *exception) {
                raised = [NSString stringWithFormat:@"%@ raised %@: %@", selectorName, exception.name, exception.reason ?: @""];
                return;
            }
            switch (resultType[0]) {
            case '@':
            case '#': {
                void *raw = NULL;
                [invocation getReturnValue:&raw];
                resultObject = owned && resultType[0] == '@' ? CFBridgingRelease(raw) : (__bridge id)raw;
                // Copy strings here: a mutable one may change once the main thread moves on.
                if (!placeholder && resultObject && FDIsKind(resultObject, NSString.class)) resultObject = [resultObject copy];
                break;
            }
            case '*': {
                const char *raw = NULL;
                [invocation getReturnValue:&raw];
                if (raw) resultText = [NSString stringWithUTF8String:raw] ?: @"";
                break;
            }
            case ':': {
                SEL raw = NULL;
                [invocation getReturnValue:&raw];
                if (raw) resultText = NSStringFromSelector(raw);
                break;
            }
            case 'v': break;
            default:
                if (signature.methodReturnLength <= sizeof(result)) [invocation getReturnValue:&result];
                break;
            }
        }
    });
    if (raised) return [self fail:raised];

    JSContext *context = _context;
    switch (resultType[0]) {
    case 'v': return [self undefined];
    case '@': return [self valueForObject:resultObject keepWrapped:placeholder];
    case '#': return resultObject ? [self wrap:resultObject] : [JSValue valueWithNullInContext:context];
    case '*':
    case ':': return resultText ? [JSValue valueWithObject:resultText inContext:context] : [JSValue valueWithNullInContext:context];
    case 'B': return [JSValue valueWithBool:result.asBool inContext:context];
    case 'c': return [JSValue valueWithInt32:result.asChar inContext:context];
    case 'C': return [JSValue valueWithUInt32:result.asUnsignedChar inContext:context];
    case 's': return [JSValue valueWithInt32:result.asShort inContext:context];
    case 'S': return [JSValue valueWithUInt32:result.asUnsignedShort inContext:context];
    case 'i': return [JSValue valueWithInt32:result.asInt inContext:context];
    case 'I': return [JSValue valueWithUInt32:result.asUnsignedInt inContext:context];
    case 'l': return [JSValue valueWithDouble:(double)result.asLong inContext:context];
    case 'L': return [JSValue valueWithDouble:(double)result.asUnsignedLong inContext:context];
    case 'q': return [JSValue valueWithDouble:(double)result.asLongLong inContext:context];
    case 'Q': return [JSValue valueWithDouble:(double)result.asUnsignedLongLong inContext:context];
    case 'f': return [JSValue valueWithDouble:result.asFloat inContext:context];
    default: return [JSValue valueWithDouble:result.asDouble inContext:context];
    }
}

@end

// MARK: - Prelude

/// The script-facing layer. Every Objective-C object is a proxy: reading a
/// property gives a function that sends the selector the name spells, so
/// `obj.setValue_forKey_(v, k)` sends `setValue:forKey:`, `obj.count()` sends
/// `count`, `obj.objectAtIndex(0)` sends `objectAtIndex:` and
/// `obj['setValue:forKey:'](v, k)` sends the name as written. Leading
/// underscores belong to the name (`_setFlag_` is `_setFlag:`).
static NSString *FDPreludeSource(void) {
    return
    @"(function (global, native) {\n"
    @"  'use strict';\n"
    @"  var slice = Array.prototype.slice;\n"
    @"  function selectorFor(name, count) {\n"
    @"    if (name.indexOf(':') >= 0) return name;\n"
    @"    var lead = /^_*/.exec(name)[0];\n"
    @"    var rest = name.slice(lead.length);\n"
    @"    if (rest.indexOf('_') >= 0) return lead + rest.replace(/_/g, ':');\n"
    @"    return lead + rest + new Array(count + 1).join(':');\n"
    @"  }\n"
    @"  function isWrapped(value) {\n"
    @"    return value !== null && typeof value === 'object' && typeof value.$handle === 'number';\n"
    @"  }\n"
    @"  function wrap(id) {\n"
    @"    function text() { return native.inspect(id, 0); }\n"
    @"    return new Proxy(Object.create(null), {\n"
    @"      get: function (target, key) {\n"
    @"        if (typeof key === 'symbol') {\n"
    @"          if (key === Symbol.toPrimitive) return text;\n"
    @"          if (key === Symbol.toStringTag) return native.inspect(id, 1);\n"
    @"          return undefined;\n"
    @"        }\n"
    @"        switch (key) {\n"
    @"          case '$handle': return id;\n"
    @"          case '$class': return native.inspect(id, 1);\n"
    @"          case '$isClass': return native.inspect(id, 2);\n"
    @"          case '$value': return native.inspect(id, 3);\n"
    @"          case 'toString': case 'toJSON': case 'valueOf': case 'inspect': return text;\n"
    @"          case 'then': case 'constructor': return undefined;\n"
    @"        }\n"
    @"        return function () {\n"
    @"          var args = slice.call(arguments);\n"
    @"          return native.send(id, selectorFor(key, args.length), args);\n"
    @"        };\n"
    @"      },\n"
    @"      set: function () {\n"
    @"        throw new TypeError('Objective-C objects take no JavaScript properties; call a setter such as setHidden_(true)');\n"
    @"      },\n"
    @"      has: function (target, key) {\n"
    @"        return key === '$handle' || key === '$class' || key === '$isClass' || key === '$value';\n"
    @"      },\n"
    @"    });\n"
    @"  }\n"
    @"  function describe(value) {\n"
    @"    switch (typeof value) {\n"
    @"      case 'string': return value;\n"
    @"      case 'undefined': return 'undefined';\n"
    @"      case 'function': return 'function ' + (value.name || '(anonymous)');\n"
    @"      case 'object':\n"
    @"        if (value === null) return 'null';\n"
    @"        if (isWrapped(value)) return native.inspect(value.$handle, 0);\n"
    @"        if (value instanceof Error) return String(value);\n"
    @"        try {\n"
    @"          var json = JSON.stringify(value);\n"
    @"          if (json !== undefined) return json;\n"
    @"        } catch (error) {}\n"
    @"        return String(value);\n"
    @"    }\n"
    @"    return String(value);\n"
    @"  }\n"
    @"  function log() { native.emit(slice.call(arguments).map(describe).join(' ')); }\n"
    @"  var ignored = { then: true, toJSON: true, toString: true, valueOf: true, inspect: true, constructor: true };\n"
    @"  var ObjC = {\n"
    @"    use: function (name) {\n"
    @"      var found = native.findClass(String(name));\n"
    @"      if (found === null) throw new Error('No Objective-C class named ' + name);\n"
    @"      return found;\n"
    @"    },\n"
    @"  };\n"
    @"  ObjC.classes = new Proxy(Object.create(null), {\n"
    @"    get: function (target, key) {\n"
    @"      if (typeof key !== 'string' || key.charAt(0) === '$' || ignored[key]) return undefined;\n"
    @"      return ObjC.use(key);\n"
    @"    },\n"
    @"  });\n"
    @"  global.ObjC = Object.freeze(ObjC);\n"
    @"  global.console = Object.freeze({ log: log, info: log, warn: log, error: log, debug: log });\n"
    @"  global.print = log;\n"
    @"  return { wrap: wrap, describe: describe };\n"
    @"})\n";
}
