// The transport double exercises the production curve transform, validation, CAS and readback.
#import "../Sources/TBIntelHID.h"
#import <assert.h>

@interface CurveDevice : TBIntelHID
@property(nonatomic, copy) NSDictionary *curve;
@property(nonatomic) NSUInteger writes;
@property(nonatomic) NSInteger step;
@property(nonatomic) uint32_t factor;
@property(nonatomic) BOOL zeroBeforeCurveWrite, zeroAfterCurveWrite;
@property(nonatomic) BOOL ignoreWrite, loseAcknowledgement;
@property(nonatomic) BOOL firmwareChangedMode;
@end

@implementation CurveDevice
- (BOOL)connect:(NSError **)error { (void)error; return YES; }
- (uint32_t)minimumMilliNits { return 11900; }
- (uint32_t)maximumMilliNits { return 357100; }
- (NSDictionary *)readDeviceCurve {
    if (self.zeroBeforeCurveWrite) self.factor = 0;
    return self.curve;
}
- (NSData *)report:(uint8_t)reportID length:(NSUInteger)length {
    if (reportID == 1) {
        uint8_t p[11] = {1, 5, (uint8_t)self.step};
        uint32_t factor = CFSwapInt32HostToLittle(self.factor);
        memcpy(p + 7, &factor, sizeof(factor));
        return [NSData dataWithBytes:p length:sizeof(p)];
    }
    if (reportID == 3) {
        uint8_t level[14] = {3, 3, 0xc0, 0xd4, 1}; // 120000 milli-nits.
        return [NSData dataWithBytes:level length:sizeof(level)];
    }
    assert(reportID == 4 && length == 116);
    if ([self.curve[@"illuminance"] length] != 48 || [self.curve[@"luminance"] length] != 48) return nil;
    NSMutableData *r = [NSMutableData dataWithLength:116];
    uint8_t prefix[20] = {4,1,0,2,0x7c,0x2e,0,0,0xec,0x72,0x05,0,1,0,3,0,0x4a,0x01,0,0};
    if (self.firmwareChangedMode) prefix[3] = 1;
    [r replaceBytesInRange:NSMakeRange(0, sizeof(prefix)) withBytes:prefix];
    [r replaceBytesInRange:NSMakeRange(20,48) withBytes:[self.curve[@"illuminance"] bytes]];
    [r replaceBytesInRange:NSMakeRange(68,48) withBytes:[self.curve[@"luminance"] bytes]];
    return r;
}
- (BOOL)sendReport:(NSData *)report {
    self.writes++;
    NSData *previous = [self report:4 length:116];
    assert(report.length == 116 && !memcmp(report.bytes,previous.bytes,68));
    if (!self.ignoreWrite) {
        NSMutableDictionary *curve = [self.curve mutableCopy];
        curve[@"luminance"] = [report subdataWithRange:NSMakeRange(68,48)];
        self.curve = curve;
    }
    if (self.zeroAfterCurveWrite) self.factor = 0;
    return !self.loseAcknowledgement;
}
@end

static NSData *vector(uint32_t a, uint32_t b, uint32_t c) {
    uint32_t words[12] = {CFSwapInt32HostToLittle(a), CFSwapInt32HostToLittle(b), CFSwapInt32HostToLittle(c)};
    words[11] = CFSwapInt32HostToLittle(0xdeadbeef);  // unassigned entries must survive transforms
    return [NSData dataWithBytes:words length:sizeof(words)];
}

int main(void) {
    @autoreleasepool {
        CurveDevice *hid = [CurveDevice new];
        hid.step = 1;
        hid.factor = 1000;
        NSDictionary *original = @{@"type":@1, @"count":@3, @"periodMilliSeconds":@330,
                                  @"illuminance":vector(0, 250000, 12000000),
                                  @"luminance":vector(12500, 59999, 310000)};
        hid.curve = original;
        assert([[hid automaticCurve] isEqual:original]);
        NSDictionary *bounded = [hid curve:original withFloorMilliNits:60000];
        assert([bounded[@"luminance"] isEqual:vector(60000, 60000, 310000)]);
        for (NSString *key in @[@"type", @"count", @"periodMilliSeconds", @"illuminance"])
            assert([original[key] isEqual:bounded[key]]);
        assert(![hid curve:original withFloorMilliNits:100]);
        assert(![hid curve:original withFloorMilliNits:400000]);
        assert([hid replaceAutomaticCurve:original withCurve:bounded error:nil] && hid.writes == 1);
        assert([hid replaceAutomaticCurve:bounded withCurve:bounded error:nil] && hid.writes == 1);
        assert(![hid replaceAutomaticCurve:original withCurve:bounded error:nil] && hid.writes == 1);
        for (NSNumber *step in @[@-1, @2, @3, @4]) {
            hid.step = step.integerValue;
            assert(![hid replaceAutomaticCurve:bounded withCurve:original error:nil] && hid.writes == 1);
        }
        hid.step = 1;
        hid.loseAcknowledgement = YES;
        assert([hid replaceAutomaticCurve:bounded withCurve:original error:nil] && hid.writes == 2);
        hid.ignoreWrite = YES;
        assert(![hid replaceAutomaticCurve:original withCurve:bounded error:nil] && hid.writes == 3);
        for (NSDictionary *bad in @[@{@"type":@0}, @{@"count":@1}, @{@"count":@13}, @{@"count":@2.5},
                                    @{@"periodMilliSeconds":@-1}, @{@"illuminance":vector(0, 0, 1000)},
                                    @{@"luminance":vector(35000, 30000, 100000)},
                                    @{@"luminance":vector(10000, 35000, 357101)}, @{@"luminance":[NSData data]}]) {
            NSMutableDictionary *invalid = [original mutableCopy];
            [invalid addEntriesFromDictionary:bad];
            hid.curve = invalid;
            assert(![hid automaticCurve] && ![hid curve:invalid withFloorMilliNits:60000]);
            assert(![hid replaceAutomaticCurve:invalid withCurve:bounded error:nil] && hid.writes == 3);
        }
        hid.curve = original;
        NSMutableDictionary *differentAmbient = [bounded mutableCopy];
        differentAmbient[@"illuminance"] = vector(0, 260000, 12000000);
        assert(![hid replaceAutomaticCurve:original withCurve:differentAmbient error:nil] && hid.writes == 3);
        NSMutableDictionary *differentTail = [bounded mutableCopy];
        NSMutableData *levels = [bounded[@"luminance"] mutableCopy];
        ((uint8_t *)levels.mutableBytes)[47] ^= 1;
        differentTail[@"luminance"] = levels;
        assert(![hid replaceAutomaticCurve:original withCurve:differentTail error:nil] && hid.writes == 3);
        hid.ignoreWrite = hid.loseAcknowledgement = NO;
        hid.zeroBeforeCurveWrite = YES;
        assert(![hid replaceAutomaticCurve:original withCurve:bounded error:nil] && hid.writes == 3);
        hid.zeroBeforeCurveWrite = NO;
        hid.factor = 1000;
        hid.zeroAfterCurveWrite = YES;
        assert(![hid replaceAutomaticCurve:original withCurve:bounded error:nil] && hid.writes == 4);
        assert([hid.curve isEqual:bounded] && hid.attenuationPermille == 0);
        puts("Intel automatic curve tests passed");
    }
    return 0;
}
