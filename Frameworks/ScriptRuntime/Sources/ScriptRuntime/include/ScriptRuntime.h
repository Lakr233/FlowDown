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

/// Runs one JavaScript source on a thread of its own, in a fresh JavaScriptCore
/// context whose only globals beyond the language are `ObjC`, `console` and
/// `print`. Every Objective-C message the script sends is performed on the
/// main thread, so the caller must never block the main thread waiting for the
/// outcome.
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
- (instancetype)initWithSource:(NSString *)source timeout:(NSTimeInterval)timeout NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

/// Starts the run. `completion` is called exactly once, on an arbitrary
/// thread. Later calls are ignored.
- (void)startWithCompletion:(void (NS_SWIFT_SENDABLE ^)(FDScriptOutcome *outcome))completion;

/// Stops the run as soon as the script can be interrupted.
- (void)cancel;

@end

NS_ASSUME_NONNULL_END
