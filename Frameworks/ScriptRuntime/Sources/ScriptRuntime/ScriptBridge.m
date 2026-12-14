#import "ScriptBridge.h"

#import <float.h>
#import <limits.h>
#import <objc/runtime.h>

#if !__has_feature(objc_arc)
#error ScriptRuntime must be compiled with ARC
#endif

_Static_assert(sizeof(long) == sizeof(long long), "ScriptRuntime assumes 64-bit long");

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

/// Hands the caller's reference to the main thread and clears it, so that if
/// it is the last one a view is deallocated there and not on the script thread.
static void FDReleaseOnMain(id __strong *reference) {
    if (!*reference) return;
    CFTypeRef owned = (__bridge_retained CFTypeRef)*reference;
    *reference = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        CFRelease(owned);
    });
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
        return [NSString stringWithFormat:@"<%s: describing it raised %@>", object_getClassName(object), exception.name];
    } @catch (id thrown) {
        return [NSString stringWithFormat:@"<%s: describing it raised %s>", object_getClassName(object), object_getClassName(thrown)];
    } @catch (...) {
        return [NSString stringWithFormat:@"<%s: describing it raised a non-Objective-C exception>", object_getClassName(object)];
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
        return [NSString stringWithFormat:@"%@ returns %@, which cannot be used here", selector, FDTypeDescription(result)];
    }
    for (NSUInteger index = 2; index < signature.numberOfArguments; index++) {
        const char *type = FDUnqualified([signature getArgumentTypeAtIndex:index]);
        if (!FDTypeIn(type, FDArgumentTypes)) {
            return [NSString stringWithFormat:@"Argument %lu of %@ is %@, which cannot be passed here", (unsigned long)(index - 1),
                                              selector, FDTypeDescription(type)];
        }
    }
    return nil;
}

#if defined(__arm64__) || defined(__aarch64__)
/// x0–x7. Arguments past them go on the stack at their natural size, where
/// the callee reads exactly that size.
static const NSUInteger FDIntegerArgumentRegisters = 8;
#else
/// Every stack slot is eight bytes, so widening never moves an argument.
static const NSUInteger FDIntegerArgumentRegisters = NSUIntegerMax;
#endif

/// The caller has to sign-extend a char or short argument to 32 bits, but
/// NSInvocation copies only its own one or two bytes into the register, so
/// -1 would arrive as 255. Those arguments are sent as ints instead, which
/// fills the same register and leaves every other argument where it was.
/// Returns the signature to invoke with and adds the widened argument
/// positions (counted from 0) to `widened`; the signature is unchanged when
/// nothing needs widening, and nil when the widened one cannot be made.
static NSMethodSignature *FDWidenedSignature(NSMethodSignature *signature, NSMutableIndexSet *widened) {
    NSMutableString *types = [NSMutableString stringWithUTF8String:signature.methodReturnType];
    NSUInteger integerPosition = 0;
    for (NSUInteger index = 0; index < signature.numberOfArguments; index++) {
        const char *type = [signature getArgumentTypeAtIndex:index];
        const char *bare = FDUnqualified(type);
        if (bare[0] == 'f' || bare[0] == 'd') {
            [types appendFormat:@"%s", type];
            continue;
        }
        if (index >= 2 && integerPosition < FDIntegerArgumentRegisters && (bare[0] == 'c' || bare[0] == 's')) {
            [widened addIndex:index - 2];
            [types appendString:@"i"];
        } else {
            [types appendFormat:@"%s", type];
        }
        integerPosition++;
    }
    if (widened.count == 0) return signature;
    @try {
        NSMethodSignature *result = [NSMethodSignature signatureWithObjCTypes:types.UTF8String];
        if (result.numberOfArguments == signature.numberOfArguments) return result;
    } @catch (id thrown) {
    } @catch (...) {
    }
    [widened removeAllIndexes];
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
        } @catch (id thrown) {
        } @catch (...) {
        }
    }
    Method method = class_getInstanceMethod(cls, selector);
    const char *types = method ? method_getTypeEncoding(method) : NULL;
    if (!types) return nil;
    @try {
        return [NSMethodSignature signatureWithObjCTypes:types];
    } @catch (id thrown) {
        return nil;
    } @catch (...) {
        return nil;
    }
}

/// Whether the method reports errors through its last argument: the last
/// keyword is `error:` and it takes a pointer to an object there (NSError **).
/// The bridge fills that argument itself.
static BOOL FDHasErrorSlot(NSMethodSignature *signature, NSString *selector) {
    NSUInteger count = signature.numberOfArguments;
    if (count < 3 || ![selector hasSuffix:@"error:"]) return NO;
    NSUInteger keyword = selector.length - 6;
    if (keyword > 0 && [selector characterAtIndex:keyword - 1] != ':') return NO;
    const char *type = FDUnqualified([signature getArgumentTypeAtIndex:count - 1]);
    return type[0] == '^' && type[1] == '@' && (type[2] == '\0' || type[2] == '"');
}

/// Whether a call with `given` arguments fits the method: one per argument,
/// or one fewer when the error slot is left out.
static BOOL FDFitsArguments(NSMethodSignature *signature, NSString *selector, NSUInteger given) {
    NSUInteger expected = signature.numberOfArguments - 2;
    return given == expected || (given + 1 == expected && FDHasErrorSlot(signature, selector));
}

/// The selector a call reaches, with its signature in `signature`, or nil when
/// the object responds to none. The selector the name spells always wins.
/// When the object does not respond to it, two others are tried, in this
/// order and only among those it responds to: the name with a closing colon
/// when that fits the arguments given (`a_b(x, y)` spells `a:b` and reaches
/// `a:b:`), then the name with `error:` appended when that is an error slot
/// the call leaves out (`contentsOfDirectoryAtPath(p)` reaches
/// `contentsOfDirectoryAtPath:error:`). Sent on the main thread.
static NSString *FDResolveOnMain(id target, NSString *spelled, NSUInteger given, NSMethodSignature *__strong *signature) {
    *signature = FDSignatureOnMain(target, NSSelectorFromString(spelled));
    if (*signature) return spelled;
    BOOL open = ![spelled hasSuffix:@":"];
    NSString *closed = open ? [spelled stringByAppendingString:@":"] : spelled;
    if (open) {
        NSMethodSignature *found = FDSignatureOnMain(target, NSSelectorFromString(closed));
        if (found && FDFitsArguments(found, closed, given)) {
            *signature = found;
            return closed;
        }
    }
    NSString *withError = [closed stringByAppendingString:@"error:"];
    NSMethodSignature *found = FDSignatureOnMain(target, NSSelectorFromString(withError));
    if (found && FDHasErrorSlot(found, withError) && given + 1 == found.numberOfArguments - 2) {
        *signature = found;
        return withError;
    }
    return nil;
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

/// Whether a method with an error slot reports failure by its result: nil for
/// an object, NO for a BOOL, and any result of a void method (whose error slot
/// was set). Other results never do.
static BOOL FDReportsFailure(const char *resultType, id resultObject, FDSlot const *result) {
    switch (resultType[0]) {
    case '@':
    case '#': return resultObject == nil;
    case 'B': return !result->asBool;
    case 'v': return YES;
    default:
        // BOOL is a signed char on Intel.
        return resultType[0] == @encode(BOOL)[0] && result->asChar == 0;
    }
}

// MARK: - Refusals

// Some messages are refused by name before anything is sent, and the same
// names are refused wherever they reach a method indirectly: as a selector
// argument (performSelector:), as a key-value coding key, or inside a
// predicate or expression format. These lists are a guard against the common
// cases, not a sandbox.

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

/// Whether `part` starts with `word` as a whole word, after any leading
/// underscores: `lockWhenCondition` and `lock` start with "lock", `locked`
/// does not.
static BOOL FDStartsWithWord(NSString *part, NSString *word) {
    NSUInteger start = 0;
    while (start < part.length && [part characterAtIndex:start] == '_') start++;
    if (part.length - start < word.length) return NO;
    if ([part compare:word options:0 range:NSMakeRange(start, word.length)] != NSOrderedSame) return NO;
    if (part.length - start == word.length) return YES;
    unichar next = [part characterAtIndex:start + word.length];
    return next < 'a' || next > 'z';
}

/// Parts of a selector that take a format string and read their values as C
/// variadic arguments, which an invocation cannot supply. Lowercased.
static NSSet<NSString *> *FDFormatParts(void) {
    static NSSet *parts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        parts = [NSSet setWithArray:@[
            @"stringwithformat", @"localizedstringwithformat", @"initwithformat", @"appendformat", @"stringbyappendingformat",
            @"predicatewithformat", @"expressionwithformat", @"localizedattributedstringwithformat", @"initwithvalidatedformat",
            @"stringwithvalidatedformat", @"localizedstringwithvalidatedformat", @"deferredlocalizedintentsstringwithformat",
        ]];
    });
    return parts;
}

/// The runtime does not record whether a method is variadic, so the variadic
/// methods of Foundation and UIKit are known by name. Their `va_list` twins
/// (`initWithFormat:arguments:`) are refused with them; the variants that
/// take an array (`predicateWithFormat:argumentArray:`) are not.
static BOOL FDIsVariadic(NSString *selector) {
    NSString *lower = selector.lowercaseString;
    if ([lower hasPrefix:@"raise:format:"]) return YES;
    if ([lower hasPrefix:@"handlefailurein"] && [lower containsString:@"description:"]) return YES;
    BOOL takesArray = [lower containsString:@"argumentarray:"];
    NSArray<NSString *> *parts = [lower componentsSeparatedByString:@":"];
    for (NSString *part in parts) {
        if (!takesArray && [FDFormatParts() containsObject:part]) return YES;
        if ([part hasSuffix:@"otherbuttontitles"]) return YES;
        if ([part isEqualToString:@"encodevaluesofobjctypes"] || [part isEqualToString:@"decodevaluesofobjctypes"]) return YES;
    }
    NSString *last = parts.count > 1 ? parts[parts.count - 2] : parts.lastObject;
    return [last hasSuffix:@"withobjects"] || [last hasSuffix:@"objectsandkeys"];
}

/// Every message is sent on the main thread and a time limit cannot interrupt
/// a message in progress, so anything that waits there is refused: run loops,
/// waits, locks, sleeps and synchronous URL loading.
static BOOL FDBlocksApp(NSString *selector) {
    NSArray<NSString *> *parts = [selector componentsSeparatedByString:@":"];
    NSString *first = parts.firstObject;
    if ([first isEqualToString:@"run"] || [first isEqualToString:@"runUntilDate"] || [first isEqualToString:@"runMode"] ||
        [first isEqualToString:@"acceptInputForMode"] || FDStartsWithWord(first, @"runModal")) {
        return YES;
    }
    for (NSString *part in parts) {
        if (FDStartsWithWord(part, @"wait") || FDStartsWithWord(part, @"sleep") || FDStartsWithWord(part, @"lock")) return YES;
        NSString *lower = part.lowercaseString;
        if ([lower containsString:@"contentsofurl"] || [lower hasPrefix:@"sendsynchronousrequest"] || [lower hasPrefix:@"readdata"] ||
            [lower hasPrefix:@"readtoendoffile"] || [lower isEqualToString:@"availabledata"]) {
            return YES;
        }
    }
    return NO;
}

static NSString *FDRefusal(NSString *selector) {
    if ([FDMemorySelectors() containsObject:selector]) {
        return [NSString stringWithFormat:@"%@ is not allowed: memory cannot be managed by hand here", selector];
    }
    if (FDIsVariadic(selector)) {
        return [NSString stringWithFormat:@"%@ is variadic, and variadic methods are not supported", selector];
    }
    if (FDBlocksApp(selector)) {
        return [NSString stringWithFormat:@"%@ is not allowed: it would block the app", selector];
    }
    return nil;
}

/// Selector arguments that only ask about a method rather than send it.
static NSSet<NSString *> *FDIntrospectionSelectors(void) {
    static NSSet *selectors;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        selectors = [NSSet setWithArray:@[
            @"respondsToSelector:", @"instancesRespondToSelector:", @"methodSignatureForSelector:",
            @"instanceMethodSignatureForSelector:", @"methodForSelector:", @"instanceMethodForSelector:",
        ]];
    });
    return selectors;
}

/// A selector handed to a method that sends it (performSelector: and the
/// like). Methods whose result the caller owns are refused too: sent that
/// way, their result is neither balanced nor, for alloc, safe to use.
static NSString *FDSelectorArgumentRefusal(NSString *receiving, NSString *name) {
    if ([FDIntrospectionSelectors() containsObject:receiving]) return nil;
    NSString *refusal = FDRefusal(name);
    if (refusal) return refusal;
    if (FDReturnsOwned(name)) {
        return [NSString stringWithFormat:@"%@ cannot be passed as a selector; call it directly so the object it returns is owned correctly", name];
    }
    return nil;
}

/// A name key-value coding may turn into a message: as written, without the
/// `@` a collection forwards past, and with the `_` prefix it also tries.
static NSString *FDNameRefusal(NSString *name) {
    NSString *part = name;
    while ([part hasPrefix:@"@"] || [part hasPrefix:@"$"]) part = [part substringFromIndex:1];
    if (part.length == 0) return nil;
    return FDRefusal(part) ?: FDRefusal([@"_" stringByAppendingString:part]);
}

static NSString *FDKeyPathRefusal(NSString *path) {
    for (NSString *part in [path componentsSeparatedByString:@"."]) {
        NSString *refusal = FDNameRefusal(part);
        if (refusal) return refusal;
    }
    return nil;
}

/// Whether argument `index` of a selector split at its colons names keys or
/// key paths: valueForKey:, setValue:forKey(Path):, dictionaryWithValuesForKeys:,
/// setValuesForKeysWithDictionary:, sort descriptor keys, observed key paths.
static BOOL FDNamesKeys(NSArray<NSString *> *parts, NSUInteger index) {
    if (index >= parts.count) return NO;
    NSString *part = parts[index].lowercaseString;
    if ([part hasSuffix:@"valueforkey"] || [part hasSuffix:@"valueforkeypath"] || [part hasSuffix:@"valuesforkeys"] ||
        [part hasSuffix:@"keypath"] || [part hasSuffix:@"keypaths"] || [part hasSuffix:@"withkey"] ||
        [part hasSuffix:@"forkeyswithdictionary"]) {
        return YES;
    }
    return [part isEqualToString:@"forkey"] && [parts.firstObject.lowercaseString hasSuffix:@"value"];
}

/// Predicates and expressions evaluate key paths, and FUNCTION() sends any
/// selector, so their format strings are held to the same names.
static BOOL FDTakesFormats(NSArray<NSString *> *parts) {
    NSString *first = parts.firstObject.lowercaseString;
    return [first hasPrefix:@"predicatewith"] || [first hasPrefix:@"expressionfor"] || [first hasPrefix:@"expressionwith"];
}

static NSString *FDFormatRefusal(NSString *format) {
    static NSCharacterSet *separators;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *kept = [NSMutableCharacterSet alphanumericCharacterSet];
        [kept addCharactersInString:@"_:@$"];
        separators = [kept invertedSet];
    });
    for (NSString *token in [format componentsSeparatedByCharactersInSet:separators]) {
        if (token.length == 0) continue;
        if ([token caseInsensitiveCompare:@"FUNCTION"] == NSOrderedSame) {
            return @"FUNCTION is not allowed: a predicate or expression cannot send messages by name";
        }
        NSString *refusal = FDNameRefusal(token);
        if (refusal) return refusal;
    }
    return nil;
}

/// A key, a key path, or a collection of them (a dictionary's keys). Runs on
/// the main thread, where the collections a script holds are touched.
static NSString *FDKeysRefusalOnMain(id keys, BOOL nested) {
    if (!keys) return nil;
    if (FDIsKind(keys, NSString.class)) return FDKeyPathRefusal(keys);
    if (nested) return nil;
    id collection = FDIsKind(keys, NSDictionary.class) ? [(NSDictionary *)keys allKeys] : keys;
    if (!(FDIsKind(collection, NSArray.class) || FDIsKind(collection, NSSet.class) || FDIsKind(collection, NSOrderedSet.class))) return nil;
    NSUInteger seen = 0;
    for (id key in collection) {
        if (++seen > FDConversionCountLimit) return @"Too many keys to check";
        NSString *refusal = FDKeysRefusalOnMain(key, YES);
        if (refusal) return refusal;
    }
    return nil;
}

/// A format string, or the strings of an argument array that %K substitutes.
static NSString *FDFormatsRefusalOnMain(id argument) {
    if (!argument) return nil;
    if (FDIsKind(argument, NSString.class)) return FDFormatRefusal(argument);
    if (!FDIsKind(argument, NSArray.class)) return nil;
    NSUInteger seen = 0;
    for (id item in (NSArray *)argument) {
        if (++seen > FDConversionCountLimit) return @"Too many arguments to check";
        if (FDIsKind(item, NSString.class)) {
            NSString *refusal = FDFormatRefusal(item);
            if (refusal) return refusal;
        }
    }
    return nil;
}

// MARK: - Host calls

/// Names a host global may not take: the runtime's own.
static NSSet<NSString *> *FDReservedGlobals(void) {
    static NSSet *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = [NSSet setWithArray:@[ @"ObjC", @"console", @"print" ]];
    });
    return names;
}

@interface FDScriptHostCall ()
- (instancetype)initWithArguments:(NSArray *)arguments host:(id<FDScriptBridgeHost>)host;
@end

@implementation FDScriptHostCall {
    __weak id<FDScriptBridgeHost> _host;
}

- (instancetype)initWithArguments:(NSArray *)arguments host:(id<FDScriptBridgeHost>)host {
    self = [super init];
    if (self) {
        _arguments = [arguments copy];
        _host = host;
    }
    return self;
}

- (BOOL)shouldStop {
    id<FDScriptBridgeHost> host = _host;
    return !host || [host scriptShouldStop];
}

- (BOOL)isCancelled {
    id<FDScriptBridgeHost> host = _host;
    return !host || [host scriptCancelled];
}

- (NSTimeInterval)timeRemaining {
    id<FDScriptBridgeHost> host = _host;
    return host ? [host scriptTimeRemaining] : 0;
}

@end

// MARK: - Bridge

@implementation FDScriptBridge {
    JSContext *_context;
    __weak id<FDScriptBridgeHost> _host;
    NSDictionary<NSString *, NSDictionary<NSString *, FDScriptHostFunction> *> *_globals;
    JSValue *_wrap;
    JSValue *_describe;
    JSValue *_objectPrototype;
    NSMutableArray *_objects;
}

+ (NSString *)refusalForSelector:(NSString *)selector {
    return FDRefusal(selector);
}

- (instancetype)initWithContext:(JSContext *)context
                           host:(id<FDScriptBridgeHost>)host
                        globals:(NSDictionary<NSString *, NSDictionary<NSString *, FDScriptHostFunction> *> *)globals {
    self = [super init];
    if (self) {
        _context = context;
        _host = host;
        NSMutableDictionary *kept = [NSMutableDictionary dictionary];
        [globals enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSDictionary<NSString *, FDScriptHostFunction> *functions, BOOL *stop) {
            if (name.length && functions.count && ![FDReservedGlobals() containsObject:name]) kept[name] = [functions copy];
        }];
        _globals = kept;
        _objects = [NSMutableArray array];
    }
    return self;
}

- (NSString *)install {
    JSContext *context = _context;
    __weak FDScriptBridge *weakSelf = self;
    JSValue *natives = [JSValue valueWithNewObjectInContext:context];
    // Each call drains its own pool, so a long loop of calls does not pile up
    // the values it made until the script ends.
    natives[@"findClass"] = ^JSValue *(NSString *name) {
        JSValue *result;
        @autoreleasepool {
            result = [weakSelf findClassNamed:name];
        }
        return result;
    };
    natives[@"send"] = ^JSValue *(JSValue *handle, NSString *selector, JSValue *arguments) {
        JSValue *result;
        @autoreleasepool {
            result = [weakSelf send:selector to:handle arguments:arguments];
        }
        return result;
    };
    natives[@"inspect"] = ^JSValue *(JSValue *handle, int aspect) {
        JSValue *result;
        @autoreleasepool {
            result = [weakSelf inspect:handle aspect:aspect];
        }
        return result;
    };
    natives[@"emit"] = ^(NSString *line) {
        @autoreleasepool {
            [weakSelf emit:line];
        }
    };
    natives[@"call"] = ^JSValue *(NSString *space, NSString *name, JSValue *arguments) {
        JSValue *result;
        @autoreleasepool {
            result = [weakSelf callGlobal:space function:name arguments:arguments];
        }
        return result;
    };
    NSMutableDictionary<NSString *, NSArray<NSString *> *> *spaces = [NSMutableDictionary dictionary];
    [_globals enumerateKeysAndObjectsUsingBlock:^(NSString *space, NSDictionary *functions, BOOL *stop) {
        spaces[space] = [functions.allKeys sortedArrayUsingSelector:@selector(compare:)];
    }];
    _objectPrototype = context[@"Object"][@"prototype"];
    JSValue *setup = [context evaluateScript:FDPreludeSource() withSourceURL:[NSURL URLWithString:@"prelude.js"]];
    JSValue *exports = context.exception ? nil : [setup callWithArguments:@[ context.globalObject, natives, spaces ]];
    if (context.exception || !exports.isObject) {
        NSString *message = context.exception ? [context.exception toString] : nil;
        context.exception = nil;
        return message ?: @"The runtime could not start";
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
    _objectPrototype = nil;
    _context = nil;
    // The last reference to a view must go on the main thread.
    id objects = _objects;
    _objects = [NSMutableArray array];
    if ([objects count]) FDReleaseOnMain(&objects);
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
    if (_objects.count >= FDHandleLimit) return [self fail:@"Too many Objective-C objects are held in this run"];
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
/// unwrapped where `handles` allows them, and arrays and plain objects become
/// collections. Every value counts against the budget, holes and scalars
/// included, and a collection's size is checked before it is walked: the walk
/// is native code, which the time limit cannot interrupt.
- (id)objectFromValue:(JSValue *)value
                depth:(NSUInteger)depth
                count:(NSUInteger *)count
              handles:(BOOL)handles
              problem:(NSString **)problem {
    *count += 1;
    if (*count > FDConversionCountLimit) {
        *problem = @"is too large or too deeply nested to convert";
        return nil;
    }
    if ([self stopped]) {
        *problem = @"was not converted because the run was stopped";
        return nil;
    }
    if (value.isUndefined || value.isNull) return nil;
    if (value.isBoolean) return @([value toBool]);
    if (value.isNumber) return FDNumber([value toDouble]);
    if (value.isString) return [value toString];
    if (!value.isObject) {
        *problem = @"cannot be converted to an Objective-C object";
        return nil;
    }
    if (depth >= FDConversionDepthLimit) {
        *problem = @"is too large or too deeply nested to convert";
        return nil;
    }
    JSValue *handle = value[@"$handle"];
    if (handle.isNumber) {
        if (!handles) {
            *problem = @"is an Objective-C object, which cannot be passed here";
            return nil;
        }
        id object = [self objectForHandle:handle];
        if (!object) *problem = @"is not an object received in this run";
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
    NSUInteger room = FDConversionCountLimit - *count;
    if (value.isArray) {
        double length = [value[@"length"] toDouble];
        if (!(length >= 0) || length > (double)room) {
            *problem = @"is too large or too deeply nested to convert";
            return nil;
        }
        NSUInteger total = (NSUInteger)length;
        NSMutableArray *array = [NSMutableArray arrayWithCapacity:total];
        for (NSUInteger index = 0; index < total; index++) {
            id element = [self objectFromValue:[value valueAtIndex:index] depth:depth + 1 count:count handles:handles problem:problem];
            if (*problem) return nil;
            [array addObject:element ?: NSNull.null];
        }
        return array;
    }
    // Only object literals and objects without a prototype: anything else
    // (typed arrays, String objects, maps, class instances) is not a
    // dictionary, and some have more properties than their source shows.
    JSValueRef prototype = JSObjectGetPrototype(context, object);
    BOOL plain = (JSValueIsNull(context, prototype) ||
                  (_objectPrototype && JSValueIsStrictEqual(context, prototype, _objectPrototype.JSValueRef))) &&
                 JSValueGetTypedArrayType(context, value.JSValueRef, NULL) == kJSTypedArrayTypeNone;
    if (!plain) {
        *problem = @"is not an array or a plain object, so it cannot be converted";
        return nil;
    }
    JSPropertyNameArrayRef names = JSObjectCopyPropertyNames(context, object);
    size_t total = JSPropertyNameArrayGetCount(names);
    if (total > room) {
        JSPropertyNameArrayRelease(names);
        *problem = @"is too large or too deeply nested to convert";
        return nil;
    }
    NSMutableDictionary *dictionary = [NSMutableDictionary dictionaryWithCapacity:total];
    for (size_t index = 0; index < total && !*problem; index++) {
        NSString *key = CFBridgingRelease(JSStringCopyCFString(kCFAllocatorDefault, JSPropertyNameArrayGetNameAtIndex(names, index)));
        id element = [self objectFromValue:value[key] depth:depth + 1 count:count handles:handles problem:problem];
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
        id object = [self objectFromValue:value depth:0 count:&count handles:YES problem:&issue];
        if (issue) {
            [self fail:problem(issue)];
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
        NSString *refusal = FDSelectorArgumentRefusal(selector, name);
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
    double number = value.isBoolean ? ([value toBool] ? 1 : 0) : [value toDouble];
    switch (type[0]) {
    case 'B': slot->asBool = [value toBool]; return YES;
    case 'd': slot->asDouble = number; return YES;
    case 'f':
        if (isfinite(number) && fabs(number) > FLT_MAX) {
            [self fail:problem(@"is too large for a float")];
            return NO;
        }
        slot->asFloat = (float)number;
        return YES;
    default: break;
    }
    // Converting a double outside an integer type's range is undefined, so
    // the value is checked first. The top of a 64-bit range has no double;
    // its nearest one (2^63 or 2^64, which is what NSNotFound or
    // NSUIntegerMax reads as in JavaScript) stands for it.
    double low = 0, high = 0;
    switch (type[0]) {
    case 'c': low = CHAR_MIN; high = CHAR_MAX; break;
    case 'C': high = UCHAR_MAX; break;
    case 's': low = SHRT_MIN; high = SHRT_MAX; break;
    case 'S': high = USHRT_MAX; break;
    case 'i': low = INT_MIN; high = INT_MAX; break;
    case 'I': high = UINT_MAX; break;
    case 'l':
    case 'q': low = -0x1p63; high = 0x1p63; break;
    default: high = 0x1p64; break;
    }
    if (!(number == floor(number) && number >= low && number <= high)) {
        NSString *range;
        switch (type[0]) {
        case 'l':
        case 'q': range = [NSString stringWithFormat:@"%lld to %lld", LLONG_MIN, LLONG_MAX]; break;
        case 'L':
        case 'Q': range = [NSString stringWithFormat:@"0 to %llu", ULLONG_MAX]; break;
        default: range = [NSString stringWithFormat:@"%.0f to %.0f", low, high]; break;
        }
        [self fail:problem([@"must be a whole number from " stringByAppendingString:range])];
        return NO;
    }
    switch (type[0]) {
    case 'c': slot->asChar = (char)number; break;
    case 'C': slot->asUnsignedChar = (unsigned char)number; break;
    case 's': slot->asShort = (short)number; break;
    case 'S': slot->asUnsignedShort = (unsigned short)number; break;
    case 'i': slot->asInt = (int)number; break;
    case 'I': slot->asUnsignedInt = (unsigned int)number; break;
    case 'l': slot->asLong = number >= 0x1p63 ? LONG_MAX : (long)number; break;
    case 'q': slot->asLongLong = number >= 0x1p63 ? LLONG_MAX : (long long)number; break;
    case 'L': slot->asUnsignedLong = number >= 0x1p64 ? ULONG_MAX : (unsigned long)number; break;
    default: slot->asUnsignedLongLong = number >= 0x1p64 ? ULLONG_MAX : (unsigned long long)number; break;
    }
    return YES;
}

// MARK: Natives

- (JSValue *)findClassNamed:(NSString *)name {
    if ([self stopped]) return [self fail:@"The run was stopped"];
    Class cls = name.length ? NSClassFromString(name) : Nil;
    if (!cls) return [JSValue valueWithNullInContext:_context];
    return [self wrap:cls];
}

- (void)emit:(NSString *)line {
    [_host scriptDidPrint:line ?: @""];
}

/// Runs a host function on this thread with the script's arguments as plain
/// Foundation values and hands its result back as plain JavaScript values.
- (JSValue *)callGlobal:(NSString *)space function:(NSString *)name arguments:(JSValue *)arguments {
    if ([self stopped]) return [self fail:@"The run was stopped"];
    FDScriptHostFunction function = _globals[space][name];
    if (!function) return [self fail:[NSString stringWithFormat:@"%@.%@ is not a function", space, name]];
    NSUInteger count = 0;
    NSString *problem = nil;
    id converted = [self objectFromValue:arguments depth:0 count:&count handles:NO problem:&problem];
    if (problem) return [self fail:[NSString stringWithFormat:@"An argument of %@.%@ %@", space, name, problem]];
    NSArray *list = FDIsKind(converted, NSArray.class) ? converted : @[];
    FDScriptHostCall *call = [[FDScriptHostCall alloc] initWithArguments:list host:_host];
    id result = nil;
    NSString *raised = nil;
    @try {
        result = function(call);
    } @catch (NSException *exception) {
        raised = [NSString stringWithFormat:@"%@.%@ raised %@: %@", space, name, exception.name, exception.reason ?: @""];
    } @catch (id thrown) {
        raised = [NSString stringWithFormat:@"%@.%@ raised an instance of %s", space, name, object_getClassName(thrown)];
    } @catch (...) {
        raised = [NSString stringWithFormat:@"%@.%@ raised a non-Objective-C exception", space, name];
    }
    if (raised) return [self fail:raised];
    if ([self stopped]) return [self fail:@"The run was stopped"];
    if (FDIsKind(result, NSError.class)) {
        NSString *message = [(NSError *)result localizedDescription];
        return [self fail:message.length ? message : [NSString stringWithFormat:@"%@.%@ failed", space, name]];
    }
    if (!result) return [self undefined];
    return [JSValue valueWithObject:result inContext:_context];
}

- (JSValue *)inspect:(JSValue *)handle aspect:(int)aspect {
    // Reading $value or a description waits on the main thread, which the
    // time limit does not count, so a loop of them is stopped here.
    if ([self stopped]) return [self fail:@"The run was stopped"];
    id object = [self objectForHandle:handle];
    if (!object) return [self fail:@"Not an object received in this run"];
    switch (aspect) {
    case 1: return [JSValue valueWithObject:@(object_getClassName(object)) inContext:_context];
    case 2: return [JSValue valueWithBool:object_isClass(object) inContext:_context];
    case 3: {
        __block id plain = nil;
        FDOnMain(^{
            NSUInteger budget = FDConversionCountLimit;
            @try {
                plain = FDPlainOnMain(object, 0, &budget);
            } @catch (id thrown) {
                plain = nil;
            } @catch (...) {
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

- (JSValue *)send:(NSString *)spelled to:(JSValue *)handle arguments:(JSValue *)arguments {
    if ([self stopped]) return [self fail:@"The run was stopped"];
    id target = [self objectForHandle:handle];
    if (!target) return [self fail:@"Not an object received in this run"];
    if (spelled.length == 0) return [self fail:@"A method name is required"];
    NSString *refusal = FDRefusal(spelled);
    if (refusal) return [self fail:refusal];

    NSUInteger given = [arguments[@"length"] toUInt32];
    __block NSString *resolved = nil;
    __block NSMethodSignature *signature = nil;
    FDOnMain(^{
        NSMethodSignature *found = nil;
        resolved = FDResolveOnMain(target, spelled, given, &found);
        signature = found;
    });
    BOOL isClass = object_isClass(target);
    if (!signature || !resolved) {
        return [self fail:[NSString stringWithFormat:@"%@ %s does not respond to %@", isClass ? @"Class" : @"Instance of",
                                                     object_getClassName(target), spelled]];
    }
    // From here on every check is made against the selector the call reaches.
    NSString *selectorName = resolved;
    if (![selectorName isEqualToString:spelled]) {
        refusal = FDRefusal(selectorName);
        if (refusal) return [self fail:refusal];
    }
    SEL selector = NSSelectorFromString(selectorName);
    NSString *signatureProblem = FDSignatureProblem(signature, selectorName);
    if (signatureProblem) return [self fail:signatureProblem];

    NSUInteger expected = signature.numberOfArguments - 2;
    BOOL errorSlot = FDHasErrorSlot(signature, selectorName);
    if (!FDFitsArguments(signature, selectorName, given)) {
        NSString *message = [NSString stringWithFormat:@"%@ takes %lu argument%@, got %lu", selectorName, (unsigned long)expected,
                                                       expected == 1 ? @"" : @"s", (unsigned long)given];
        if (given > expected) message = [message stringByAppendingString:@" (variadic methods are not supported)"];
        return [self fail:message];
    }

    // Both stay alive until the main thread is done with the invocation:
    // the slots live in `storage` and the arguments are owned by `holds`.
    // The slot after the arguments is where an error slot points.
    NS_VALID_UNTIL_END_OF_SCOPE NSMutableArray *holds = [NSMutableArray array];
    NS_VALID_UNTIL_END_OF_SCOPE NSMutableData *storage = [NSMutableData dataWithLength:(expected + 1) * sizeof(FDSlot)];
    FDSlot *slots = storage.mutableBytes;
    // `given` is one short of `expected` only when the error slot is left out;
    // when it is passed, it must be null.
    for (NSUInteger index = 0; index < given; index++) {
        const char *type = [signature getArgumentTypeAtIndex:index + 2];
        if (![self fill:&slots[index] type:type value:[arguments valueAtIndex:index] position:index + 1 selector:selectorName holds:holds]) {
            return [self undefined];
        }
    }
    if (errorSlot) slots[expected - 1].asPointer = &slots[expected].asPointer;
    // A char or short argument is sent as an int; see FDWidenedSignature.
    NSMutableIndexSet *widened = [NSMutableIndexSet indexSet];
    NSMethodSignature *invoked = FDWidenedSignature(signature, widened);
    if (!invoked) return [self fail:[NSString stringWithFormat:@"The arguments of %@ could not be prepared", selectorName]];
    for (NSUInteger index = widened.firstIndex; index != NSNotFound; index = [widened indexGreaterThanIndex:index]) {
        BOOL isChar = FDUnqualified([signature getArgumentTypeAtIndex:index + 2])[0] == 'c';
        int wide = isChar ? (int)(signed char)slots[index].asChar : (int)slots[index].asShort;
        slots[index].asInt = wide;
    }
    // Keys and formats are checked on the main thread, where any collection
    // the script holds is touched.
    NSArray<NSString *> *parts = [selectorName componentsSeparatedByString:@":"];
    BOOL takesFormats = FDTakesFormats(parts);
    NSMutableIndexSet *keyArguments = [NSMutableIndexSet indexSet];
    for (NSUInteger index = 0; index < expected; index++) {
        if (FDUnqualified([signature getArgumentTypeAtIndex:index + 2])[0] != '@') continue;
        if (FDNamesKeys(parts, index) || takesFormats) [keyArguments addIndex:index];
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
            if (keyArguments.count) {
                __block NSString *keyRefusal = nil;
                @try {
                    [keyArguments enumerateIndexesUsingBlock:^(NSUInteger index, BOOL *stop) {
                        id argument = (__bridge id)slots[index].asPointer;
                        keyRefusal = (FDNamesKeys(parts, index) ? FDKeysRefusalOnMain(argument, NO) : nil)
                                         ?: (takesFormats ? FDFormatsRefusalOnMain(argument) : nil);
                        *stop = keyRefusal != nil;
                    }];
                } @catch (id thrown) {
                    keyRefusal = [NSString stringWithFormat:@"The keys passed to %@ could not be checked", selectorName];
                } @catch (...) {
                    keyRefusal = [NSString stringWithFormat:@"The keys passed to %@ could not be checked", selectorName];
                }
                if (keyRefusal) {
                    raised = keyRefusal;
                    return;
                }
            }
            NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:invoked];
            invocation.target = target;
            invocation.selector = selector;
            for (NSUInteger index = 0; index < expected; index++) {
                [invocation setArgument:&slots[index] atIndex:(NSInteger)(index + 2)];
            }
            if (consumesReceiver) (void)CFBridgingRetain(target);
            @try {
                [invocation invoke];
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
                if (errorSlot) {
                    // The method left an autoreleased error here, if any: it
                    // is retained before this pool drains and kept until its
                    // message is read.
                    NSError *error = (__bridge NSError *)slots[expected].asPointer;
                    if (error && FDIsKind(error, NSError.class) && FDReportsFailure(resultType, resultObject, &result)) {
                        NSString *message = error.localizedDescription;
                        raised = message.length ? [message copy] : [NSString stringWithFormat:@"%@ failed", selectorName];
                    }
                }
            } @catch (NSException *exception) {
                raised = [NSString stringWithFormat:@"%@ raised %@: %@", selectorName, exception.name, exception.reason ?: @""];
            } @catch (id thrown) {
                raised = [NSString stringWithFormat:@"%@ raised an instance of %s", selectorName, object_getClassName(thrown)];
            } @catch (...) {
                raised = [NSString stringWithFormat:@"%@ raised a non-Objective-C exception", selectorName];
            }
        }
    });
    if (raised) {
        FDReleaseOnMain(&resultObject);
        return [self fail:raised];
    }

    JSContext *context = _context;
    switch (resultType[0]) {
    case 'v': return [self undefined];
    case '@':
    case '#': {
        JSValue *value = resultType[0] == '#' && resultObject ? [self wrap:resultObject]
                                                              : [self valueForObject:resultObject keepWrapped:placeholder];
        // When the result was not kept (a value, or too many objects held),
        // this was its last reference.
        FDReleaseOnMain(&resultObject);
        return value;
    }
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
/// underscores belong to the name (`_setFlag_` is `_setFlag:`). Where the
/// object does not respond to that selector, `send:to:arguments:` tries a
/// closing colon and an `error:` slot left out (see FDResolveOnMain). Each host
/// global is a frozen object of functions that hand their arguments to the
/// host and return what it returns.
static NSString *FDPreludeSource(void) {
    return
    @"(function (global, native, spaces) {\n"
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
    @"        throw new TypeError('Properties cannot be set on Objective-C objects; call a setter such as setHidden_(true)');\n"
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
    @"  Object.keys(spaces).forEach(function (space) {\n"
    @"    var api = {};\n"
    @"    spaces[space].forEach(function (name) {\n"
    @"      api[name] = function () { return native.call(space, name, slice.call(arguments)); };\n"
    @"    });\n"
    @"    global[space] = Object.freeze(api);\n"
    @"  });\n"
    @"  global.ObjC = Object.freeze(ObjC);\n"
    @"  global.console = Object.freeze({ log: log, info: log, warn: log, error: log, debug: log });\n"
    @"  global.print = log;\n"
    @"  return { wrap: wrap, describe: describe };\n"
    @"})\n";
}
