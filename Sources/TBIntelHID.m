#import "TBIntelHID.h"
#import <IOKit/hid/IOHIDManager.h>

enum { TBPowerReport = 1, TBLevelReport = 3, TBModeReport = 4 };
enum { TBPowerLength = 11, TBLevelLength = 14, TBModeLength = 116 };
enum { TBManualMode = 1, TBAutomaticMode = 2, TBAbsoluteLevel = 2, TBReadLevel = 3 };
static const uint32_t maxReadbackError = 2000; // milli-nits

static BOOL failed(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"TouchBarIntelHID" code:1
                                      userInfo:@{NSLocalizedDescriptionKey: message}];
    return NO;
}

static uint32_t littleEndianWord(const uint8_t *bytes) {
    uint32_t value;
    memcpy(&value, bytes, sizeof(value));
    return CFSwapInt32LittleToHost(value);
}

@implementation TBIntelHID {
    IOHIDDeviceRef _device;
}

- (void)disconnect {
    if (_device) {
        IOHIDDeviceClose(_device, kIOHIDOptionsTypeNone);
        CFRelease(_device);
        _device = NULL;
    }
}
- (void)dealloc { [self disconnect]; }

- (BOOL)connect:(NSError **)error {
    if (_device) return YES;
    IOHIDManagerRef manager = IOHIDManagerCreate(NULL, kIOHIDOptionsTypeNone);
    if (!manager) return failed(error, @"无法连接到 HID 服务。");
    // The keyboard backlight can share this USB product ID; require the DFR collection.
    NSDictionary *match = @{@kIOHIDVendorIDKey: @0x05ac, @kIOHIDProductIDKey: @0x8102,
                            @kIOHIDPrimaryUsagePageKey: @0xff12, @kIOHIDPrimaryUsageKey: @1,
                            @kIOHIDTransportKey: @"USB"};
    IOHIDManagerSetDeviceMatching(manager, (__bridge CFDictionaryRef)match);
    NSSet *devices = CFBridgingRelease(IOHIDManagerCopyDevices(manager));
    if (devices.count == 1) {
        IOHIDDeviceRef device = (__bridge IOHIDDeviceRef)devices.anyObject;
        if (IOHIDDeviceOpen(device, kIOHIDOptionsTypeNone) == kIOReturnSuccess)
            _device = (IOHIDDeviceRef)CFRetain(device);
    }
    CFRelease(manager);
    return _device != NULL || failed(error, @"无法打开 Intel T2 的 Touch Bar 亮度设备。");
}

// Separating transport from decoding lets tests exercise the same readback and rollback paths.
- (NSData *)report:(uint8_t)reportID length:(NSUInteger)length {
    NSMutableData *data = [NSMutableData dataWithLength:length];
    CFIndex actual = (CFIndex)length;
    if (IOHIDDeviceGetReport(_device, kIOHIDReportTypeFeature, reportID, data.mutableBytes, &actual) ||
        actual != (CFIndex)length) return nil;
    return data;
}
- (BOOL)sendReport:(NSData *)data {
    const uint8_t *bytes = data.bytes;
    return IOHIDDeviceSetReport(_device, kIOHIDReportTypeFeature, bytes[0], bytes, data.length) == kIOReturnSuccess;
}

- (NSData *)modeReport {
    NSData *data = [self report:TBModeReport length:TBModeLength];
    if (data.length != TBModeLength) return nil;
    const uint8_t *p = data.bytes;
    if (p[0] != TBModeReport || p[1] != 1 || p[2] != 0 ||
        (p[3] != TBManualMode && p[3] != TBAutomaticMode)) return nil;
    uint32_t low = littleEndianWord(p + 4), high = littleEndianWord(p + 8);
    if (!low || high > 2000000 || low >= high || high - low <= 1000) return nil;
    return data;
}

- (BOOL)applyReadings:(NSData *)mode {
    NSData *level = [self report:TBLevelReport length:TBLevelLength];
    if (level.length != TBLevelLength) return NO;
    const uint8_t *l = level.bytes, *m = mode.bytes;
    if (l[0] != TBLevelReport || l[1] != TBReadLevel) return NO;
    uint32_t low = littleEndianWord(m + 4), high = littleEndianWord(m + 8), current = littleEndianWord(l + 2);
    // A dimmed or sleeping panel can report less than the minimum selectable active setpoint.
    BOOL nativeDimOrOff = _powerStep >= 2 && _powerStep <= 4;
    if ((current < low && !nativeDimOrOff) || current > high) return NO;
    _minimumMilliNits = low;
    _maximumMilliNits = high;
    _currentMilliNits = current;
    _automatic = m[3] == TBAutomaticMode;
    return YES;
}
- (void)readNativePower {
    _powerStep = -1;
    _attenuationPermille = -1;
    NSData *data = [self report:TBPowerReport length:TBPowerLength];
    if (data.length != TBPowerLength) return;
    const uint8_t *p = data.bytes;
    if (p[0] != TBPowerReport || p[2] < 1 || p[2] > 4) return;
    _powerStep = p[2];
    uint32_t factor = littleEndianWord(p + 7);
    if (factor <= 1000) _attenuationPermille = factor;
}
- (BOOL)refresh:(NSError **)error {
    if (![self connect:error]) return NO;
    NSData *mode = [self modeReport];
    [self readNativePower];
    if (!mode || ![self applyReadings:mode]) {
        [self disconnect];
        return failed(error, @"Intel Touch Bar 未返回兼容的亮度和模式报告。");
    }
    return YES;
}

- (BOOL)changeMode:(uint8_t)mode {
    NSMutableData *data = [[self modeReport] mutableCopy];
    if (!data) return NO;
    uint8_t *p = data.mutableBytes;
    if (p[3] == mode) return YES;
    p[3] = mode;
    if (![self sendReport:data]) return NO;
    NSData *verified = [self modeReport];
    return verified && ((const uint8_t *)verified.bytes)[3] == mode;
}

- (BOOL)writeLevel:(uint32_t)milliNits {
    // Feature 3 GET reports selector 3; SET requires selector 2 and absolute milli-nits.
    uint8_t bytes[TBLevelLength] = {TBLevelReport, TBAbsoluteLevel};
    uint32_t encoded = CFSwapInt32HostToLittle(milliNits);
    memcpy(bytes + 2, &encoded, sizeof(encoded));
    return [self sendReport:[NSData dataWithBytes:bytes length:sizeof(bytes)]];
}
- (BOOL)setManualMilliNits:(uint32_t)target error:(NSError **)error {
    if (![self refresh:error]) return NO;
    if (_powerStep == 2 || _powerStep == 3 || _powerStep == 4)
        return failed(error, @"请先轻触触控板唤亮 Touch Bar，再调整亮度。");
    if (target < _minimumMilliNits || target > _maximumMilliNits)
        return failed(error, @"亮度超出当前 Intel Touch Bar 的范围。");
    uint32_t previous = _currentMilliNits;
    BOOL wasAutomatic = _automatic;
    if (!wasAutomatic && previous == target) return YES;
    if ([self changeMode:TBManualMode] && [self writeLevel:target] &&
        [self refresh:nil] && !_automatic && llabs((int64_t)_currentMilliNits - target) <= maxReadbackError)
        return YES;

    // A failed SET or readback may already have changed the hardware. Restore the prior
    // manual setpoint, or give the automatic controller ownership again. The engine also
    // keeps its original snapshot on disk if the device is temporarily disconnected.
    BOOL restored = [self connect:nil];
    if (restored && wasAutomatic) restored = [self changeMode:TBAutomaticMode];
    if (restored && !wasAutomatic) restored = [self changeMode:TBManualMode] && [self writeLevel:previous];
    if (restored) restored = [self refresh:nil] && _automatic == wasAutomatic &&
        (wasAutomatic || llabs((int64_t)_currentMilliNits - previous) <= maxReadbackError);
    return failed(error, restored ? @"Intel Touch Bar 未确认目标亮度，已恢复之前的设置。" :
                                     @"Intel Touch Bar 未确认目标亮度，暂时无法确认恢复结果。");
}
- (BOOL)setAutomatic:(NSError **)error {
    if (![self refresh:error]) return NO;
    if (_automatic) return YES;
    if (_powerStep == 2 || _powerStep == 3 || _powerStep == 4)
        return failed(error, @"请先唤亮 Touch Bar，再恢复自动亮度。");
    if ([self changeMode:TBAutomaticMode]) {
        _automatic = YES;
        return YES;
    }
    [self disconnect];
    return failed(error, @"Intel Touch Bar 尚未确认自动亮度模式。");
}
@end
