#import "background.h"
#import <BackgroundTasks/BackgroundTasks.h>

static BGContinuedProcessingTask *task;   // all on the main queue
static BOOL wanted;
static void (^onStart)(void), (^onEnd)(void);

@implementation GPUTask

+ (BOOL)offered { return (BGTaskScheduler.supportedResources & BGContinuedProcessingTaskRequestResourcesGPU) != 0; }

/// "<bundle id>.gpu.*" of the Info.plist, made concrete. iOS wants the app's bundle ID in front, which the app may have
/// got another one of when it was signed.
+ (NSString *)identifier {
  for (NSString *s in [NSBundle.mainBundle objectForInfoDictionaryKey:@"BGTaskSchedulerPermittedIdentifiers"])
    if ([s hasSuffix:@".gpu.*"]) return [[s substringToIndex:s.length - 1] stringByAppendingString:@"unit"];
  return nil;
}

+ (NSString *)start:(NSString *)title started:(void (^)(void))started ended:(void (^)(void))ended {
  if (task || wanted) return nil;
  NSString *name = [self identifier];
  if (!name) return @"no identifier for the task";
  if (![name hasPrefix:NSBundle.mainBundle.bundleIdentifier ?: @"?"]) return @"the app was signed with another bundle ID than its task's";
  static BOOL registered;
  @try {
    if (!registered) {
      registered = [BGTaskScheduler.sharedScheduler registerForTaskWithIdentifier:name usingQueue:dispatch_get_main_queue() launchHandler:^(BGTask *t) {
        if (!wanted) return [t setTaskCompletedWithSuccess:YES];
        task = (BGContinuedProcessingTask *)t;
        task.progress.totalUnitCount = 1000000;
        t.expirationHandler = ^{
          dispatch_async(dispatch_get_main_queue(), ^{
            if (!task) return;
            void (^call)(void) = onEnd;
            [task setTaskCompletedWithSuccess:NO];
            [self forget];
            if (call) call();
          });
        };
        if (onStart) onStart();
      }];
      if (!registered) return @"iOS did not accept the task's identifier";
    }
    BGContinuedProcessingTaskRequest *r = [[BGContinuedProcessingTaskRequest alloc] initWithIdentifier:name title:title subtitle:@"Folding@home"];
    r.strategy = BGContinuedProcessingTaskRequestSubmissionStrategyFail;   // if it can't run at once
    r.requiredResources = BGContinuedProcessingTaskRequestResourcesGPU;
    onStart = started, onEnd = ended, wanted = YES;
    NSError *error;
    if (![BGTaskScheduler.sharedScheduler submitTaskRequest:r error:&error]) {
      [self forget];
      return [NSString stringWithFormat:@"%@ %ld: %@", error.domain, (long)error.code, error.localizedDescription];
    }
  } @catch (NSException *e) {
    [self forget];
    return [NSString stringWithFormat:@"%@: %@", e.name, e.reason];
  }
  return nil;
}

+ (void)forget { task = nil, onStart = nil, onEnd = nil, wanted = NO; }

+ (void)progress:(double)share subtitle:(NSString *)subtitle {
  if (!task) return;
  task.progress.completedUnitCount = (int64_t)(1e6 * fmin(fmax(share, 0), 1));
  [task updateTitle:task.title subtitle:subtitle];
}

+ (void)end {
  [task setTaskCompletedWithSuccess:YES];
  [self forget];
}

@end
