// This test executable substitutes the IOKit boundary, not TBIntelHID methods.
// All handles below are local fixture objects. No real device is enumerated.
#import "../Sources/TBIntelHID.h"
#import "../Sources/TBEngine.h"
#import <IOKit/hid/IOHIDManager.h>
#import <assert.h>

@interface FakeCollection : NSObject
@property uint32_t page, usage, milliNits;
@property BOOL secondaryDFR, opened;
@property IOReturn openResult, readResult;
@property NSUInteger opens, closes, reads;
@property CFIndex badReport;
@property BOOL shortPower, badFactor;
@end
@implementation FakeCollection
@end

static NSArray<FakeCollection *> *candidates;
static NSString *machine;

@interface ModelEngine : TBEngine
@end
@implementation ModelEngine
- (NSString *)hardwareModel { return machine; }
- (NSInteger)intelSystemDimmingStep { return 1; }
@end

static FakeCollection *collection(uint32_t page, uint32_t usage) {
    FakeCollection *item = [FakeCollection new];
    item.page = page;
    item.usage = usage;
    item.milliNits = 137250;
    return item;
}

IOHIDManagerRef IOHIDManagerCreate(CFAllocatorRef allocator, IOOptionBits options) {
    (void)allocator;
    assert(options & kIOHIDManagerOptionIndependentDevices);
    return (__bridge_retained IOHIDManagerRef)[NSMutableDictionary dictionary];
}

void IOHIDManagerSetDeviceMatching(IOHIDManagerRef manager, CFDictionaryRef matching) {
    NSDictionary *expected = @{@kIOHIDVendorIDKey: @0x05ac, @kIOHIDProductIDKey: @0x8102};
    assert([expected isEqual:(__bridge NSDictionary *)matching]);
    [(__bridge NSMutableDictionary *)manager addEntriesFromDictionary:expected];
}

CFSetRef IOHIDManagerCopyDevices(IOHIDManagerRef manager) {
    assert([(__bridge NSDictionary *)manager count] == 2);
    if (!candidates.count) return NULL;
    return (__bridge_retained CFSetRef)[NSSet setWithArray:candidates];
}

CFTypeRef IOHIDDeviceGetProperty(IOHIDDeviceRef device, CFStringRef key) {
    FakeCollection *item = (__bridge FakeCollection *)device;
    if (CFEqual(key, CFSTR(kIOHIDVendorIDKey))) return (__bridge CFTypeRef)@0x05ac;
    if (CFEqual(key, CFSTR(kIOHIDProductIDKey))) return (__bridge CFTypeRef)@0x8102;
    if (CFEqual(key, CFSTR(kIOHIDPrimaryUsagePageKey))) return (__bridge CFTypeRef)@(item.page);
    if (CFEqual(key, CFSTR(kIOHIDPrimaryUsageKey))) return (__bridge CFTypeRef)@(item.usage);
    return NULL; // No transport label is published.
}

Boolean IOHIDDeviceConformsTo(IOHIDDeviceRef device, uint32_t page, uint32_t usage) {
    FakeCollection *item = (__bridge FakeCollection *)device;
    // Exercise both sources of identification independently.
    return item.secondaryDFR && page == 0xff12 && usage == 1;
}

IOReturn IOHIDDeviceOpen(IOHIDDeviceRef device, IOOptionBits options) {
    FakeCollection *item = (__bridge FakeCollection *)device;
    assert(options == kIOHIDOptionsTypeNone && !item.opened);
    assert((item.page == 0xff12 && item.usage == 1) || item.secondaryDFR);
    item.opens++;
    item.opened = item.openResult == kIOReturnSuccess || item.openResult == kIOReturnExclusiveAccess;
    return item.openResult;
}

IOReturn IOHIDDeviceClose(IOHIDDeviceRef device, IOOptionBits options) {
    FakeCollection *item = (__bridge FakeCollection *)device;
    assert(options == kIOHIDOptionsTypeNone && item.opened);
    item.opened = NO;
    item.closes++;
    return kIOReturnSuccess;
}

IOReturn IOHIDDeviceGetReport(IOHIDDeviceRef device, IOHIDReportType type, CFIndex reportID,
                              uint8_t *report, CFIndex *length) {
    FakeCollection *item = (__bridge FakeCollection *)device;
    assert(type == kIOHIDReportTypeFeature && item.opened && item.openResult == kIOReturnSuccess);
    if (item.readResult) return item.readResult;
    uint8_t power[11] = {1, 5, 1, 0, 0, 0, 0, 0xe8, 3}; // Active, 1000 permille.
    uint8_t level[14] = {3, 3};
    uint8_t mode[116] = {4, 1, 0, 2, 0xe0, 0x2e, 0, 0, 0x88, 0x72, 5}; // 12–357 nits.
    uint32_t nits = CFSwapInt32HostToLittle(item.milliNits);
    memcpy(level + 2, &nits, sizeof(nits));
    assert(reportID == 1 || reportID == 3 || reportID == 4);
    CFIndex required = reportID == 1 ? sizeof(power) : reportID == 3 ? sizeof(level) : sizeof(mode);
    assert(*length >= required);
    *length = required;
    memcpy(report, reportID == 1 ? power : reportID == 3 ? level : mode, required);
    if (reportID == item.badReport) report[0] = 0;
    if (reportID == 1 && item.shortPower) *length = 0;
    if (reportID == 1 && item.badFactor) report[7] = 0xe9; // 1001 permille
    item.reads |= 1u << reportID;
    return kIOReturnSuccess;
}

IOReturn IOHIDDeviceSetReport(IOHIDDeviceRef device, IOHIDReportType type, CFIndex reportID,
                              const uint8_t *report, CFIndex length) {
    (void)device; (void)type; (void)reportID; (void)report; (void)length;
    assert(0 && "Discovery, reconnect and ambiguous-device handling must never write a report");
    return kIOReturnUnsupported;
}

static NSError *expectFailure(TBIntelHID *hid, BOOL retryable) {
    NSError *error = nil;
    assert(![hid refresh:&error] && error);
    assert([error.userInfo[@"TBIntelRetryable"] boolValue] == retryable);
    return error;
}

static void testModelRouting(NSString *directory) {
    FakeCollection *bar = collection(0xff12, 1);
    candidates = @[bar];
    for (NSString *name in @[@"MacBookPro13,1", @"MacBookPro13,2", @"MacBookPro13,3",
                             @"MacBookPro14,1", @"MacBookPro14,2", @"MacBookPro14,3"]) {
        machine = name;
        ModelEngine *engine = [[ModelEngine alloc] initWithStateDirectory:directory];
        NSError *error = nil;
        assert(!engine.usesNativeIdle && ![engine checkCompatibility:&error] && error);
        assert([error.localizedDescription containsString:([name hasSuffix:@",1"] ? @"没有内建" : @"T1")]);
        assert(![error.userInfo[@"TBIntelRetryable"] boolValue] && bar.opens == 0);
    }
    for (unsigned family = 15; family <= 16; ++family) {
        for (unsigned variant = 1; variant <= 4; ++variant) {
            machine = [NSString stringWithFormat:@"MacBookPro%u,%u", family, variant];
            ModelEngine *engine = [[ModelEngine alloc] initWithStateDirectory:directory];
            assert(engine.usesNativeIdle && [engine refresh:nil] && bar.opened);
            assert(engine.currentNits == 137 && engine.dimmingStep == 1);
            engine = nil;
            assert(!bar.opened);
        }
    }
    assert(bar.opens == 8 && bar.opens == bar.closes);
    for (NSString *name in @[@"MacBookPro17,1", @"Mac14,7"]) {
        machine = name;
        ModelEngine *engine = [[ModelEngine alloc] initWithStateDirectory:directory];
        assert(!engine.usesNativeIdle);
    }
}

static void testDelayedArrival(void) {
    TBIntelHID *hid = [TBIntelHID new];
    candidates = @[];
    expectFailure(hid, YES);
    // A sibling backlight has the same VID/PID. Neither half of a usage pair suffices.
    candidates = @[collection(0xff12, 2), collection(0xff13, 1)];
    expectFailure(hid, YES);
    FakeCollection *bar = collection(0xff12, 1);
    candidates = @[bar];
    assert([hid refresh:nil] && hid.currentMilliNits == bar.milliNits && bar.opened);
    assert(bar.reads == ((1u << 4) | (1u << 3) | (1u << 1)));
    bar.milliNits = 95000;
    assert([hid refresh:nil] && hid.currentMilliNits == 95000 && bar.opens == 1);
    hid = nil;
    assert(!bar.opened && bar.closes == 1);
}

static void testCompositeAndInvalidCollections(void) {
    for (NSNumber *report in @[@4, @3, @1]) {
        FakeCollection *sibling = collection(0xff13, 1);
        FakeCollection *denied = collection(0xff12, 1);
        denied.openResult = kIOReturnNotPermitted;
        FakeCollection *malformed = collection(0xff12, 1);
        malformed.badReport = report.integerValue;
        FakeCollection *bar = collection(0xff13, 1);
        bar.secondaryDFR = YES;
        bar.milliNits = 219000;
        candidates = @[sibling, denied, malformed, bar];
        TBIntelHID *hid = [TBIntelHID new];
        assert([hid refresh:nil] && hid.currentMilliNits == 219000 && bar.opened);
        assert(!sibling.opens && denied.opens && !denied.closes && !denied.reads);
        assert(malformed.opens && !malformed.opened && malformed.opens == malformed.closes);
        hid = nil;
        assert(!bar.opened);
    }
}

static void testAmbiguous(void) {
    FakeCollection *a = collection(0xff12, 1), *b = collection(0xff12, 1);
    candidates = @[a, b];
    TBIntelHID *hid = [TBIntelHID new];
    expectFailure(hid, NO);
    assert(![hid setManualMilliNits:120000 error:nil]);
    assert(a.opens && b.opens && !a.opened && !b.opened);
    candidates = @[b];
    assert([hid refresh:nil] && b.opened);
}

static void testAccessErrors(void) {
    for (NSNumber *code in @[@(kIOReturnNotPermitted), @(kIOReturnNotPrivileged),
                              @(kIOReturnExclusiveAccess), @(kIOReturnBusy)]) {
        FakeCollection *bar = collection(0xff12, 1);
        bar.openResult = code.intValue;
        candidates = @[bar];
        TBIntelHID *hid = [TBIntelHID new];
        BOOL busy = bar.openResult == kIOReturnExclusiveAccess || bar.openResult == kIOReturnBusy;
        NSError *error = expectFailure(hid, busy);
        NSString *hex = [NSString stringWithFormat:@"0x%08x", (unsigned)bar.openResult];
        assert([error.localizedDescription.lowercaseString containsString:hex]);
        assert(!bar.opened && !bar.reads);
        bar.openResult = kIOReturnSuccess;
        assert([hid refresh:nil] && bar.opened);
    }
    // The service can open but deny GET_REPORT. Keep that error distinct
    // from a short, malformed or stale report and close the borrowed device.
    FakeCollection *bar = collection(0xff12, 1);
    candidates = @[bar];
    TBIntelHID *hid = [TBIntelHID new];
    bar.readResult = kIOReturnNotPermitted;
    NSError *error = expectFailure(hid, NO);
    NSString *hex = [NSString stringWithFormat:@"0x%08x", (unsigned)bar.readResult];
    assert([error.localizedDescription.lowercaseString containsString:hex] && !bar.opened);
    bar.readResult = kIOReturnSuccess;
    bar.badReport = 3;
    expectFailure(hid, YES);
    assert(!bar.opened);
    bar.badReport = 0;
    assert([hid refresh:nil] && bar.opened);
}

static void testReconnect(void) {
    FakeCollection *old = collection(0xff12, 1), *replacement = collection(0xff12, 1);
    TBIntelHID *hid = [TBIntelHID new];
    candidates = @[old];
    assert([hid refresh:nil] && old.opened);
    old.readResult = kIOReturnNoDevice;
    candidates = @[];
    expectFailure(hid, YES);
    assert(!old.opened);
    replacement.milliNits = 114000;
    candidates = @[replacement];
    assert([hid refresh:nil] && hid.currentMilliNits == 114000 && replacement.opened);
}

static void testStalePowerReport(void) {
    // A stale service can still answer reports 3 and 4 with plausible values.
    // Invalid power data must release its handle so the next poll can rediscover.
    for (unsigned fault = 0; fault < 3; ++fault) {
        FakeCollection *old = collection(0xff12, 1), *replacement = collection(0xff12, 1);
        candidates = @[old];
        TBIntelHID *hid = [TBIntelHID new];
        assert([hid refresh:nil] && old.opened);
        old.badReport = fault == 0 ? 1 : 0;
        old.shortPower = fault == 1;
        old.badFactor = fault == 2;
        replacement.milliNits = 96000;
        candidates = @[replacement];
        expectFailure(hid, YES);
        assert(!old.opened && old.closes == 1 && !replacement.opened);
        assert([hid refresh:nil] && replacement.opened && hid.currentMilliNits == 96000);
        hid = nil;
        assert(!replacement.opened && replacement.closes == 1);
    }
}

int main(int argc, char **argv) { @autoreleasepool {
    assert(argc == 2);
    testModelRouting(@(argv[1]));
    testDelayedArrival();
    testCompositeAndInvalidCollections();
    testAmbiguous();
    testAccessErrors();
    testReconnect();
    testStalePowerReport();
    puts("Intel T2 HID discovery, selection, error handling and reconnection tests passed.");
} }
