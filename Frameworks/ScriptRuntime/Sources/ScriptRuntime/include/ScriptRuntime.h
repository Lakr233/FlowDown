#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// How a script run ended.
typedef NS_ENUM(NSInteger, FDScriptStatus) {
    /// The script finished; `text` describes the value of its last expression.
    FDScriptStatusSucceeded = 0,
    /// The script threw, or a call into Objective-C failed; `text` is the error.
    FDScriptStatusFailed,
    /// The script ran past its time limit and was stopped.
    FDScriptStatusTimedOut,
    /// The run was cancelled before the script finished.
    FDScriptStatusCancelled,
} NS_SWIFT_NAME(ScriptStatus);

/// What one run produced.
NS_SWIFT_SENDABLE
NS_SWIFT_NAME(ScriptOutcome)
@interface FDScriptOutcome : NSObject
@property (nonatomic, readonly) FDScriptStatus status;
/// The described result on success, the error message on failure, empty otherwise.
@property (nonatomic, readonly, copy) NSString *text;
/// Everything the script printed through `console` or `print`.
@property (nonatomic, readonly, copy) NSString *console;
/// Whether the script's thread had stopped when the outcome was reported. It is
/// NO only when a timeout or cancellation had to be reported while the script
/// could not be interrupted.
@property (nonatomic, readonly) BOOL halted;
- (instancetype)initWithStatus:(FDScriptStatus)status
                          text:(NSString *)text
                       console:(NSString *)console
                        halted:(BOOL)halted NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

/// One call a script made to a function the host provided.
NS_SWIFT_SENDABLE
NS_SWIFT_NAME(ScriptHostCall)
@interface FDScriptHostCall : NSObject
/// What the script passed, as Foundation values: strings, numbers, booleans
/// (as NSNumber), arrays and dictionaries, with NSNull for null and undefined.
/// Objective-C objects the script holds are never passed.
@property (nonatomic, readonly, copy) NSArray *arguments;
/// YES once the run was cancelled or its time is up. Work that may take a
/// while checks it and gives up early; the script is stopped either way.
@property (nonatomic, readonly) BOOL shouldStop;
/// YES once the run was cancelled. Unlike `shouldStop`, it stays NO when the
/// time is up.
@property (nonatomic, readonly, getter=isCancelled) BOOL cancelled;
/// Seconds left before the run's time limit, 0 once it is up or the run was
/// cancelled. Work with a budget of its own can end a little before this and
/// return what it has, so the script still gets to use it.
@property (nonatomic, readonly) NSTimeInterval timeRemaining;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

/// A function the host offers scripts. It runs on the script's thread, never
/// on the main thread, and the script waits for it. It returns Foundation
/// values (strings, numbers, arrays, dictionaries, NSNull) that the script
/// receives as plain JavaScript values, nil for undefined, or an NSError whose
/// localized description the script receives as a thrown Error.
typedef id _Nullable (NS_SWIFT_SENDABLE ^FDScriptHostFunction)(FDScriptHostCall *call) NS_SWIFT_NAME(ScriptHostFunction);

/// Runs one JavaScript source on a thread of its own, in a fresh JavaScriptCore
/// context whose only globals beyond the language are `ObjC`, `console`,
/// `print` and the objects the host provides. Every Objective-C message the
/// script sends is performed on the main thread, so the caller must never
/// block the main thread waiting for the outcome.
NS_SWIFT_SENDABLE
NS_SWIFT_NAME(ScriptRunner)
@interface FDScriptRunner : NSObject

/// Whether a script stuck in pure JavaScript (`while (true) {}`) can be
/// stopped. When NO, a timeout is still reported on time but the script's
/// thread keeps running until the process exits.
@property (class, nonatomic, readonly) BOOL canInterrupt;

/// Why a script may not send `selector`, or nil when it may: memory
/// management, variadic methods, and calls that would block the main thread.
+ (nullable NSString *)refusalForSelector:(NSString *)selector NS_SWIFT_NAME(refusal(forSelector:));

/// `timeout` is in seconds and counts from `start`.
- (instancetype)initWithSource:(NSString *)source timeout:(NSTimeInterval)timeout;

/// `globals` adds one frozen global object per name, holding the given
/// functions by name: `@{@"Host": @{@"ping": block}}` lets the script call
/// `Host.ping(1, {a: 2})`. Names that clash with `ObjC`, `console` or `print`
/// are ignored. From Swift, build the inner dictionaries with
/// `@convention(block)` values: Swift closures stored in a dictionary are not
/// turned into blocks when it is bridged.
- (instancetype)initWithSource:(NSString *)source
                       timeout:(NSTimeInterval)timeout
                       globals:(NSDictionary<NSString *, NSDictionary<NSString *, FDScriptHostFunction> *> *)globals
    NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

/// Starts the run. `completion` is called exactly once, on an arbitrary
/// thread. Later calls are ignored.
- (void)startWithCompletion:(void (NS_SWIFT_SENDABLE ^)(FDScriptOutcome *outcome))completion;

/// Stops the run as soon as the script can be interrupted.
- (void)cancel;

@end

NS_ASSUME_NONNULL_END
