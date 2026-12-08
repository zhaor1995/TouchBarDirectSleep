#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
// T2's dedicated Touch Bar HID collection. Calls are serialized on the app thread.
@interface TBIntelHID : NSObject
@property(nonatomic, readonly) uint32_t minimumMilliNits;
@property(nonatomic, readonly) uint32_t maximumMilliNits;
@property(nonatomic, readonly) uint32_t currentMilliNits;
@property(nonatomic, readonly, getter=isAutomatic) BOOL automatic;
@property(nonatomic, readonly) NSInteger powerStep; // Reported native step, -1 if unavailable.
// Raw report 1 coefficient, or -1 if unavailable. Device coefficient, not an optical luminance reading.
@property(nonatomic, readonly) NSInteger attenuationPermille;
- (BOOL)refresh:(NSError *_Nullable *_Nullable)error;
- (BOOL)setManualMilliNits:(uint32_t)target error:(NSError *_Nullable *_Nullable)error;
- (BOOL)setAutomatic:(NSError *_Nullable *_Nullable)error;
@end
NS_ASSUME_NONNULL_END
