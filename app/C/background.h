#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// A BGContinuedProcessingTask that may use the GPU: how iOS 26 lets an app go on with GPU work in the background,
/// on the devices that Apple chose. In Objective-C because the scheduler throws exceptions, which Swift can't catch.
@interface GPUTask : NSObject
/// Whether iOS offers it on this device
@property (class, readonly) BOOL offered;
/// Has to be called while the app is on the screen. Returns nil, or why it can't start. `ended` is called if iOS or
/// the user ends the task, not after end. Both blocks are called on the main queue.
+ (nullable NSString *)start:(NSString *)title started:(void (^)(void))started ended:(void (^)(void))ended;
+ (void)progress:(double)share subtitle:(NSString *)subtitle;
+ (void)end;
@end

NS_ASSUME_NONNULL_END
