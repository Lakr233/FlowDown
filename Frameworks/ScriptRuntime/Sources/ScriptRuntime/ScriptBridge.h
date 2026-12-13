#import <Foundation/Foundation.h>
#import <JavaScriptCore/JavaScriptCore.h>

NS_ASSUME_NONNULL_BEGIN

/// The run the bridge reports to. Called on the script thread only.
@protocol FDScriptBridgeHost <NSObject>
/// YES once the run was cancelled or its time is up; the bridge then refuses
/// further calls so a script looping over Objective-C ends too.
- (BOOL)scriptShouldStop;
- (void)scriptDidPrint:(NSString *)line;
@end

/// Installs `ObjC`, `console` and `print` into one context and carries the
/// script's Objective-C calls out. Lives on the script thread; every message
/// to an Objective-C object the script reached is sent on the main thread.
@interface FDScriptBridge : NSObject

/// Why a script may not send `selector`, or nil when it may.
+ (nullable NSString *)refusalForSelector:(NSString *)selector;

- (instancetype)initWithContext:(JSContext *)context host:(id<FDScriptBridgeHost>)host NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Evaluates the prelude. Returns an error message when it could not.
- (nullable NSString *)install;

/// The text a script value stands for: a string as is, an Objective-C object
/// by its description, anything else as JSON where it has one.
- (NSString *)describe:(JSValue *)value;

/// Drops the context and hands every object the script held to the main
/// thread to be released there.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
