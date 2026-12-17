#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
// Use from the application's main thread. refresh: only inspects the device.
@interface TBEngine : NSObject
- (instancetype)initWithStateDirectory:(NSString *)path;
@property(nonatomic, readonly) NSInteger minimumNits;
@property(nonatomic, readonly) NSInteger maximumNits;
@property(nonatomic, readonly) NSInteger panelPowerState;  // -1 unknown, 0 off, positive when powered.
@property(nonatomic, readonly) NSInteger currentNits;  // Driver reading, not the slider setpoint.
@property(nonatomic, readonly) NSInteger savedFloor;   // Zero until the first confirmation.
@property(nonatomic, readonly) NSInteger dimmingStep;
@property(nonatomic, readonly) BOOL usesNativeIdle; // Intel backend leaves the final off transition to macOS.
@property(nonatomic, readonly) BOOL previewing;
@property(nonatomic, readonly) BOOL directSleepSuspended; // A forced cutoff failed to wake in this run.
@property(nonatomic, readonly) BOOL blackHoldSupported;
@property(nonatomic, readonly) BOOL blackHoldEnabled;
@property(nonatomic, readonly) BOOL rendererIdle; // DFR status, not a measurement of light output.
@property(nonatomic, readonly) BOOL watchingIdleTransition;
- (BOOL)setBlackHoldEnabled:(BOOL)enabled error:(NSError *_Nullable *_Nullable)error;
- (void)clearBlackHold; // Drop stale ownership at sleep/session boundaries, without hardware I/O.
- (void)suspendForSleep;
- (NSDictionary *)intelDiagnostics; // Latest device reports from refresh:, no hardware writes.
- (nullable NSNumber *)configuredMinimumNits;
- (BOOL)checkCompatibility:(NSError *_Nullable *_Nullable)error; // Read-only installer probe.
- (BOOL)refresh:(NSError *_Nullable *_Nullable)error;
- (BOOL)previewNits:(NSInteger)nits error:(NSError *_Nullable *_Nullable)error;
- (BOOL)saveFloor:(NSInteger)nits error:(NSError *_Nullable *_Nullable)error;
- (BOOL)cancelPreview:(NSError *_Nullable *_Nullable)error;
- (BOOL)tick:(NSError *_Nullable *_Nullable)error;
- (BOOL)restore:(NSError *_Nullable *_Nullable)error;
@end
NS_ASSUME_NONNULL_END
