#import "ScriptRuntime.h"

#import "ScriptBridge.h"

#import <JavaScriptCore/JavaScriptCore.h>
#import <dlfcn.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <time.h>

#if !__has_feature(objc_arc)
#error ScriptRuntime must be compiled with ARC
#endif

/// What a run may print or return, in UTF-16 units.
static NSUInteger const FDConsoleLimit = 64 * 1024;
static NSUInteger const FDTextLimit = 64 * 1024;
static NSUInteger const FDStackSize = 4 * 1024 * 1024;
/// CPU time a script runs between checks of its deadline.
static double const FDWatchdogSlice = 0.05;
/// How long past its deadline, or past a cancellation, a script that cannot be
/// interrupted is waited for before the outcome is reported without it.
static NSTimeInterval const FDTimeoutGrace = 2;
static NSTimeInterval const FDCancelGrace = 0.5;
static NSString *const FDScriptName = @"flowdown.js";

// MARK: - Interruption

/// The public JavaScriptCore API cannot stop a script that never calls out of
/// JavaScript (`while (true) {}`). The C API's execution time limit can; it is
/// exported by JavaScriptCore but declared in a header the SDK does not ship,
/// so it is looked up at run time instead of linked. When it is missing, a
/// timeout is still reported on time, calls into Objective-C start failing,
/// and the script's thread is left to spin until the app exits.
typedef bool (*FDShouldTerminateCallback)(JSContextRef context, void *info);
typedef void (*FDSetExecutionTimeLimit)(JSContextGroupRef group, double limit, FDShouldTerminateCallback callback, void *info);

static FDSetExecutionTimeLimit FDExecutionTimeLimit(void) {
    static FDSetExecutionTimeLimit function;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        function = (FDSetExecutionTimeLimit)dlsym(RTLD_DEFAULT, "JSContextGroupSetExecutionTimeLimit");
    });
    return function;
}

static uint64_t FDNow(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
}

static NSString *FDClip(NSString *text, NSUInteger limit) {
    if (text.length <= limit) return text;
    NSUInteger cut = [text rangeOfComposedCharacterSequenceAtIndex:limit].location;
    return [[text substringToIndex:cut] stringByAppendingString:@"\n[truncated]"];
}

// MARK: - Outcome

@implementation FDScriptOutcome

- (instancetype)initWithStatus:(FDScriptStatus)status text:(NSString *)text console:(NSString *)console halted:(BOOL)halted {
    self = [super init];
    if (self) {
        _status = status;
        _text = [text copy] ?: @"";
        _console = [console copy] ?: @"";
        _halted = halted;
    }
    return self;
}

@end

// MARK: - Runner

@interface FDScriptRunner () <FDScriptBridgeHost>
@end

/// Consulted every slice of CPU time the script spends in JavaScript. Some
/// JavaScriptCore versions consult it only once per limit unless the limit is
/// set again, which it allows from here, so a script that may go on sets it
/// again for the next slice.
static bool FDShouldTerminate(JSContextRef context, void *info) {
    FDScriptRunner *runner = (__bridge FDScriptRunner *)info;
    if ([runner scriptShouldStop]) return true;
    FDSetExecutionTimeLimit setLimit = FDExecutionTimeLimit();
    if (setLimit && context) setLimit(JSContextGetGroup(context), FDWatchdogSlice, FDShouldTerminate, info);
    return false;
}

@implementation FDScriptRunner {
    NSString *_source;
    NSTimeInterval _timeout;
    NSDictionary<NSString *, NSDictionary<NSString *, FDScriptHostFunction> *> *_globals;
    os_unfair_lock _lock;
    void (^_completion)(FDScriptOutcome *);
    BOOL _started;
    BOOL _delivered;
    NSMutableString *_console;
    BOOL _consoleFull;
    _Atomic(bool) _cancelled;
    _Atomic(bool) _timedOut;
    _Atomic(uint64_t) _deadline;
}

+ (BOOL)canInterrupt {
    return FDExecutionTimeLimit() != NULL;
}

+ (NSString *)refusalForSelector:(NSString *)selector {
    return [FDScriptBridge refusalForSelector:selector];
}

- (instancetype)initWithSource:(NSString *)source timeout:(NSTimeInterval)timeout {
    return [self initWithSource:source timeout:timeout globals:@{}];
}

- (instancetype)initWithSource:(NSString *)source
                       timeout:(NSTimeInterval)timeout
                       globals:(NSDictionary<NSString *, NSDictionary<NSString *, FDScriptHostFunction> *> *)globals {
    self = [super init];
    if (self) {
        _source = [source copy];
        _globals = [globals copy] ?: @{};
        _timeout = isfinite(timeout) && timeout > 0 ? MIN(timeout, 3600) : 10;
        _lock = OS_UNFAIR_LOCK_INIT;
        _console = [NSMutableString string];
        atomic_init(&_cancelled, false);
        atomic_init(&_timedOut, false);
        atomic_init(&_deadline, UINT64_MAX);
    }
    return self;
}

- (void)startWithCompletion:(void (NS_SWIFT_SENDABLE ^)(FDScriptOutcome *))completion {
    os_unfair_lock_lock(&_lock);
    BOOL first = !_started;
    if (first) {
        _started = YES;
        _completion = [completion copy];
    }
    os_unfair_lock_unlock(&_lock);
    if (!first) return;

    atomic_store(&_deadline, FDNow() + (uint64_t)(_timeout * NSEC_PER_SEC));
    NSThread *thread = [[NSThread alloc] initWithTarget:self selector:@selector(runScript) object:nil];
    thread.name = @"FlowDown Script";
    thread.stackSize = FDStackSize;
    thread.qualityOfService = NSQualityOfServiceUserInitiated;
    [thread start];
    [self reportUnfinishedAfter:_timeout + FDTimeoutGrace];
    if (atomic_load(&_cancelled)) [self reportUnfinishedAfter:FDCancelGrace];
}

- (void)cancel {
    atomic_store(&_cancelled, true);
    os_unfair_lock_lock(&_lock);
    BOOL started = _started;
    os_unfair_lock_unlock(&_lock);
    if (started) [self reportUnfinishedAfter:FDCancelGrace];
}

// MARK: Host

- (BOOL)scriptShouldStop {
    if (atomic_load(&_timedOut) || atomic_load(&_cancelled)) return YES;
    if (FDNow() >= atomic_load(&_deadline)) {
        atomic_store(&_timedOut, true);
        return YES;
    }
    return NO;
}

- (BOOL)scriptCancelled {
    return atomic_load(&_cancelled);
}

- (NSTimeInterval)scriptTimeRemaining {
    if ([self scriptShouldStop]) return 0;
    uint64_t deadline = atomic_load(&_deadline);
    if (deadline == UINT64_MAX) return _timeout;
    uint64_t now = FDNow();
    return now >= deadline ? 0 : (NSTimeInterval)(deadline - now) / NSEC_PER_SEC;
}

- (void)scriptDidPrint:(NSString *)line {
    os_unfair_lock_lock(&_lock);
    if (!_consoleFull) {
        NSUInteger room = FDConsoleLimit > _console.length ? FDConsoleLimit - _console.length : 0;
        if (line.length < room) {
            [_console appendString:line];
            [_console appendString:@"\n"];
        } else {
            NSUInteger cut = room < line.length ? [line rangeOfComposedCharacterSequenceAtIndex:room].location : line.length;
            [_console appendString:[line substringToIndex:cut]];
            [_console appendString:@"\n[console output truncated]\n"];
            _consoleFull = YES;
        }
    }
    os_unfair_lock_unlock(&_lock);
}

// MARK: Running

- (void)runScript {
    @autoreleasepool {
        FDScriptOutcome *outcome = [self evaluate];
        [self deliver:outcome];
    }
}

- (BOOL)interrupted {
    return atomic_load(&_timedOut) || atomic_load(&_cancelled);
}

- (FDScriptOutcome *)evaluate {
    if ([self scriptShouldStop]) return [self stoppedOutcomeHalted:YES];

    FDScriptStatus status = FDScriptStatusFailed;
    NSString *text = nil;
    @autoreleasepool {
        JSVirtualMachine *machine = [[JSVirtualMachine alloc] init];
        JSContext *context = [[JSContext alloc] initWithVirtualMachine:machine];
        context.name = @"flowdown";
        // The limit only reliably covers code compiled after it is set, so it
        // goes on before the context runs anything.
        FDSetExecutionTimeLimit setLimit = FDExecutionTimeLimit();
        if (setLimit) setLimit(JSContextGetGroup(context.JSGlobalContextRef), FDWatchdogSlice, FDShouldTerminate, (__bridge void *)self);
        FDScriptBridge *bridge = [[FDScriptBridge alloc] initWithContext:context host:self globals:_globals];
        NSString *installFailure = [bridge install];
        if (installFailure) {
            text = installFailure;
        } else {
            JSValue *value = [self evaluateIn:context];
            JSValue *exception = context.exception;
            context.exception = nil;
            if (![self interrupted]) {
                if (exception) {
                    text = [self messageFor:exception];
                } else {
                    NSString *described = [bridge describe:value];
                    exception = context.exception;
                    context.exception = nil;
                    if (exception) {
                        text = [self messageFor:exception];
                    } else {
                        status = FDScriptStatusSucceeded;
                        text = described;
                    }
                }
            }
        }
        [bridge invalidate];
    }
    if ([self interrupted]) return [self stoppedOutcomeHalted:YES];
    return [[FDScriptOutcome alloc] initWithStatus:status text:FDClip(text ?: @"", FDTextLimit) console:[self consoleSnapshot] halted:YES];
}

/// A top-level `return` is a syntax error in a script; one written that way is
/// run as the body of a function instead, on the same lines.
- (JSValue *)evaluateIn:(JSContext *)context {
    NSString *source = _source;
    if (![self isValid:source in:context]) {
        NSString *body = [NSString stringWithFormat:@"(function () {%@\n})()", source];
        if ([self isValid:body in:context]) source = body;
    }
    return [context evaluateScript:source withSourceURL:[NSURL URLWithString:FDScriptName]];
}

- (BOOL)isValid:(NSString *)source in:(JSContext *)context {
    JSStringRef script = JSStringCreateWithCFString((__bridge CFStringRef)source);
    JSValueRef exception = NULL;
    bool valid = JSCheckScriptSyntax(context.JSGlobalContextRef, script, NULL, 1, &exception);
    JSStringRelease(script);
    return valid;
}

/// The error and, where the script raised it, the line it was raised on.
- (NSString *)messageFor:(JSValue *)exception {
    JSContext *context = exception.context;
    NSString *message = [exception toString] ?: @"The run failed";
    // JavaScriptCore reports unfinished code as "Unexpected end of script", and the user reads this text too.
    message = [message stringByReplacingOccurrencesOfString:@"end of script" withString:@"end of input"];
    NSString *line = nil;
    if (exception.isObject) {
        JSValue *stack = exception[@"stack"];
        NSString *trace = stack.isString ? [stack toString] : nil;
        NSString *marker = [FDScriptName stringByAppendingString:@":"];
        NSRange found = trace ? [trace rangeOfString:marker] : NSMakeRange(NSNotFound, 0);
        if (found.location != NSNotFound) {
            NSScanner *scanner = [NSScanner scannerWithString:[trace substringFromIndex:NSMaxRange(found)]];
            NSInteger number = 0;
            if ([scanner scanInteger:&number]) line = [NSString stringWithFormat:@"%ld", (long)number];
        }
        JSValue *sourceURL = exception[@"sourceURL"];
        JSValue *lineValue = exception[@"line"];
        if (!line && sourceURL.isString && [[sourceURL toString] hasSuffix:FDScriptName] && lineValue.isNumber) {
            line = [lineValue toString];
        }
    }
    context.exception = nil;
    return line ? [NSString stringWithFormat:@"%@ (code line %@)", message, line] : message;
}

- (NSString *)consoleSnapshot {
    os_unfair_lock_lock(&_lock);
    NSString *snapshot = [_console copy];
    os_unfair_lock_unlock(&_lock);
    return snapshot;
}

- (FDScriptOutcome *)stoppedOutcomeHalted:(BOOL)halted {
    FDScriptStatus status = atomic_load(&_timedOut) ? FDScriptStatusTimedOut : FDScriptStatusCancelled;
    return [[FDScriptOutcome alloc] initWithStatus:status text:@"" console:[self consoleSnapshot] halted:halted];
}

/// Reports a timeout or cancellation without waiting for a script that has
/// not stopped by then. Does nothing once the outcome was reported.
- (void)reportUnfinishedAfter:(NSTimeInterval)delay {
    dispatch_time_t when = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC));
    dispatch_after(when, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (!atomic_load(&self->_cancelled)) atomic_store(&self->_timedOut, true);
        [self deliver:[self stoppedOutcomeHalted:NO]];
    });
}

- (void)deliver:(FDScriptOutcome *)outcome {
    void (^completion)(FDScriptOutcome *) = nil;
    os_unfair_lock_lock(&_lock);
    if (_started && !_delivered) {
        _delivered = YES;
        completion = _completion;
        _completion = nil;
    }
    os_unfair_lock_unlock(&_lock);
    if (completion) completion(outcome);
}

@end
