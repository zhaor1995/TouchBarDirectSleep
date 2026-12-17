#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface TBPanel : NSObject <NSWindowDelegate>
- (instancetype)initWithOnPreview:(BOOL (^)(NSInteger nits))preview
                           onSave:(BOOL (^)(NSInteger nits))save
                         onCancel:(void (^)(void))cancel;
- (void)showWithMinimum:(NSInteger)minimum
                maximum:(NSInteger)maximum
              candidate:(NSInteger)candidate
             savedFloor:(nullable NSNumber *)savedFloor
                current:(nullable NSNumber *)current
             nativeIdle:(BOOL)nativeIdle
               activate:(BOOL)activate;
- (void)endPreview;
- (void)updateCurrent:(nullable NSNumber *)current;
- (void)updateBlackHoldEnabled:(BOOL)enabled supported:(BOOL)supported;
- (void)showError:(NSString *)message;
- (void)close;
@property (nonatomic, readonly) BOOL visible;
@end

NS_ASSUME_NONNULL_END
