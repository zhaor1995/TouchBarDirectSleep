// Protocol fixtures. No HID device, process-wide defaults or I/O registry writes.
#import "../Sources/TBIntelHID.h"
#import <assert.h>

@interface TBIntelHID (Transport)
- (BOOL)connect:(NSError **)error;
- (NSData *)report:(uint8_t)reportID length:(NSUInteger)length;
- (BOOL)sendReport:(NSData *)data;
@end

@interface FixtureHID : TBIntelHID
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSMutableData *> *reports;
@property (nonatomic) NSUInteger levelWrites, modeWrites;
@property (nonatomic) BOOL ignoreNextLevel, failAfterNextLevel, ignoreNextMode;
@property (nonatomic) BOOL sleepAfterNextMode, sleepAfterFailedLevel;
@property (nonatomic) NSUInteger readsUntilZeroFactor;
@property (nonatomic) uint8_t zeroFactorAfterWrite;
@property (nonatomic) int roundingError;
@end

static void store32(void *bytes, NSUInteger offset, uint32_t value) {
    uint32_t word = CFSwapInt32HostToLittle(value);
    memcpy((uint8_t *)bytes + offset, &word, 4);
}
static NSMutableData *makeReport(uint8_t reportID, NSUInteger size) {
    NSMutableData *data = [NSMutableData dataWithLength:size];
    ((uint8_t *)data.mutableBytes)[0] = reportID;
    return data;
}

@implementation FixtureHID
- (instancetype)init {
    if ((self = [super init])) {
        NSMutableData *mode = makeReport(4, 116), *level = makeReport(3, 14), *power = makeReport(1, 11);
        _reports = [@{@4: mode, @3: level, @1: power} mutableCopy];
        uint8_t *m = mode.mutableBytes;
        m[1] = 1; m[3] = 2; m[60] = 0xa5;
        store32(m, 4, 11899);
        store32(m, 8, 357099);
        ((uint8_t *)level.mutableBytes)[1] = 3;
        store32(level.mutableBytes, 2, 137250);
        ((uint8_t *)power.mutableBytes)[2] = 1;
        store32(power.mutableBytes, 7, 1000);
    }
    return self;
}
- (BOOL)connect:(NSError **)error { (void)error; return YES; }
- (NSData *)report:(uint8_t)reportID length:(NSUInteger)length {
    (void)length;
    if (reportID == 1 && self.readsUntilZeroFactor && --self.readsUntilZeroFactor == 0)
        store32(self.reports[@1].mutableBytes, 7, 0);
    return [self.reports[@(reportID)] copy];
}
- (BOOL)sendReport:(NSData *)data {
    const uint8_t *p = data.bytes;
    if (p[0] == self.zeroFactorAfterWrite) store32(self.reports[@1].mutableBytes, 7, 0);
    if (p[0] == 4) {
        assert(data.length == 116 && p[60] == 0xa5);
        self.modeWrites++;
        if (self.ignoreNextMode) { self.ignoreNextMode = NO; return YES; }
        self.reports[@4] = [data mutableCopy];
        if (self.sleepAfterNextMode) {
            self.sleepAfterNextMode = NO;
            ((uint8_t *)self.reports[@1].mutableBytes)[2] = 4;
        }
        return YES;
    }
    assert(p[0] == 3 && data.length == 14 && p[1] == 2);
    for (NSUInteger i = 6; i < data.length; i++) assert(!p[i]);
    self.levelWrites++;
    if (self.ignoreNextLevel) { self.ignoreNextLevel = NO; return YES; }
    uint32_t value;
    memcpy(&value, p + 2, 4);
    store32(self.reports[@3].mutableBytes, 2, CFSwapInt32LittleToHost(value) + self.roundingError);
    if (self.failAfterNextLevel) {
        self.failAfterNextLevel = NO;
        if (self.sleepAfterFailedLevel) ((uint8_t *)self.reports[@1].mutableBytes)[2] = 4;
        return NO;
    }
    return YES;
}
@end

static void testParsingAndSleep(void) {
    FixtureHID *hid = [FixtureHID new];
    assert([hid refresh:nil] && hid.minimumMilliNits == 11899 && hid.maximumMilliNits == 357099);
    assert(hid.currentMilliNits == 137250 && hid.automatic && hid.powerStep == 1 && hid.attenuationPermille == 1000);
    for (uint8_t step = 2; step <= 4; ++step) {
        uint32_t coefficient = step == 4 ? 0 : 150;
        ((uint8_t *)hid.reports[@1].mutableBytes)[2] = step;
        store32(hid.reports[@1].mutableBytes, 7, coefficient);
        store32(hid.reports[@3].mutableBytes, 2, step == 4 ? 0 : 5500);
        assert([hid refresh:nil] && hid.powerStep == step && hid.attenuationPermille == coefficient);
        assert(![hid setManualMilliNits:150000 error:nil] && !hid.modeWrites && !hid.levelWrites);
    }
    ((uint8_t *)hid.reports[@1].mutableBytes)[2] = 1;
    assert(![hid refresh:nil]); // Active step plus impossible active setpoint.
    store32(hid.reports[@3].mutableBytes, 2, 137250);
    store32(hid.reports[@1].mutableBytes, 7, UINT32_MAX);
    assert(![hid refresh:nil] && hid.powerStep == -1 && hid.attenuationPermille == -1);
    [hid.reports[@1] setLength:10];
    assert(![hid refresh:nil] && hid.powerStep == -1 && hid.attenuationPermille == -1);
    [hid.reports removeObjectForKey:@1];
    assert(![hid refresh:nil] && hid.powerStep == -1 && hid.attenuationPermille == -1);
    assert(![hid setManualMilliNits:120000 error:nil] && ![hid setAutomatic:nil]);
    hid = [FixtureHID new];
    [hid.reports[@3] setLength:13];
    assert(![hid refresh:nil]);
    assert(!hid.modeWrites && !hid.levelWrites);
    for (NSUInteger fault = 0; fault < 5; fault++) {
        hid = [FixtureHID new];
        uint8_t *m = hid.reports[@4].mutableBytes, *v = hid.reports[@3].mutableBytes;
        switch (fault) {
            case 0: m[0] = 1; break;
            case 1: m[3] = 0xff; break;
            case 2: store32(m, 8, 10); break;
            case 3: v[1] = 0xff; break;
            case 4: store32(v, 2, 0xffffffff); break;
        }
        assert(![hid setManualMilliNits:120000 error:nil] && !hid.modeWrites && !hid.levelWrites);
    }
}

static void testZeroFactorGuards(void) {
    // The step may lag behind the factor. Test both sides of the mode and
    // level transactions, including rollback when the panel just went dark.
    for (uint8_t mode = 1; mode <= 2; ++mode) {
        FixtureHID *hid = [FixtureHID new];
        ((uint8_t *)hid.reports[@4].mutableBytes)[3] = mode;
        hid.readsUntilZeroFactor = 2; // after the initial refresh, before SET
        assert(![hid setManualMilliNits:90000 error:nil]);
        assert(!hid.modeWrites && !hid.levelWrites && hid.powerStep == 1 && hid.attenuationPermille == 0);
        assert([hid refresh:nil] && ![hid setAutomatic:nil] && !hid.modeWrites);
    }
    for (NSNumber *reportID in @[@4, @3]) {
        FixtureHID *hid = [FixtureHID new];
        hid.zeroFactorAfterWrite = reportID.unsignedCharValue;
        assert(![hid setManualMilliNits:90000 error:nil]);
        assert(hid.modeWrites == 1 && hid.levelWrites == (reportID.intValue == 3 ? 1u : 0u));
        assert(hid.powerStep == 1 && hid.attenuationPermille == 0);
    }
    FixtureHID *hid = [FixtureHID new];
    ((uint8_t *)hid.reports[@4].mutableBytes)[3] = 1;
    hid.zeroFactorAfterWrite = 4;
    assert(![hid setAutomatic:nil] && hid.modeWrites == 1 && !hid.levelWrites);
}

static void testOwnershipAndRecovery(void) {
    FixtureHID *hid = [FixtureHID new];
    assert(![hid setManualMilliNits:11 error:nil] && !hid.modeWrites && !hid.levelWrites);
    assert([hid setManualMilliNits:120000 error:nil] && hid.currentMilliNits == 120000);
    assert(!hid.automatic && hid.modeWrites == 1 && hid.levelWrites == 1);
    assert([hid setManualMilliNits:120000 error:nil] && hid.levelWrites == 1);
    hid.ignoreNextLevel = YES;
    assert(![hid setManualMilliNits:160000 error:nil] && !hid.automatic && hid.currentMilliNits == 120000);
    hid.failAfterNextLevel = YES; // SET can take effect before an I/O error reaches the app.
    assert(![hid setManualMilliNits:170000 error:nil] && !hid.automatic && hid.currentMilliNits == 120000);
    hid.roundingError = -850;
    assert([hid setManualMilliNits:155000 error:nil] && hid.currentMilliNits == 154150);
    ((uint8_t *)hid.reports[@1].mutableBytes)[2] = 4;
    NSUInteger modeWrites = hid.modeWrites;
    assert(![hid setAutomatic:nil] && hid.modeWrites == modeWrites);
    ((uint8_t *)hid.reports[@1].mutableBytes)[2] = 1;
    assert([hid setAutomatic:nil] && hid.automatic);
    hid.ignoreNextMode = YES;
    assert(![hid setManualMilliNits:100000 error:nil] && hid.automatic);
    hid.ignoreNextLevel = YES;
    assert(![hid setManualMilliNits:100000 error:nil] && hid.automatic);
    hid = [FixtureHID new];
    hid.sleepAfterNextMode = YES;
    assert(![hid setManualMilliNits:100000 error:nil]);
    assert(hid.modeWrites == 1 && hid.levelWrites == 0 && hid.powerStep == 4);
    hid = [FixtureHID new];
    hid.failAfterNextLevel = YES;
    hid.sleepAfterFailedLevel = YES;
    assert(![hid setManualMilliNits:100000 error:nil]);  // do not roll back an off panel
    assert(hid.modeWrites == 1 && hid.levelWrites == 1 && hid.powerStep == 4);
}
int main(void) {
    @autoreleasepool {
        testParsingAndSleep();
        testZeroFactorGuards();
        testOwnershipAndRecovery();
        puts("Intel HID protocol tests passed.");
    }
}
