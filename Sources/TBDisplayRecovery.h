#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@interface TBDisplayRecovery : NSObject
// Main-thread entry point, after the user confirms the brief display sleep.
// A successful return means the requests were scheduled; verify panel power afterward.
+ (BOOL)startWithError:(NSError * _Nullable * _Nullable)error;
+ (int)performDelayedWake;
@end
NS_ASSUME_NONNULL_END
