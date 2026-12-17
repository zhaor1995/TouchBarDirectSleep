#import "TBIntelHID.h"
#import <IOKit/hid/IOHIDManager.h>
#import <IOKit/hid/IOHIDTransaction.h>

enum { TBPowerReport = 1, TBLevelReport = 3, TBModeReport = 4 };
enum { TBPowerLength = 11, TBLevelLength = 14, TBModeLength = 116 };
enum { TBManualMode = 1, TBAutomaticMode = 2, TBAbsoluteLevel = 2, TBReadLevel = 3 };
static const uint32_t maxReadbackError = 2000; // milli-nits

// Intel AppleUSBALS DFRCurve. Apple's transaction writes type 1, the point count,
// the transition period and two 12-word vectors. E is illuminance, L is luminance.
enum { TBCurveType = 0x44, TBCurveCount, TBCurvePeriod, TBCurveE, TBCurveL };
enum { TBPointCapacity = 12, TBVectorLength = TBPointCapacity * sizeof(uint32_t) };
static NSArray<NSString *> *curveKeys(void) {
    return @[@"type", @"count", @"periodMilliSeconds", @"illuminance", @"luminance"];
}

static BOOL failed(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"TouchBarIntelHID" code:1
                                      userInfo:@{NSLocalizedDescriptionKey: message}];
    return NO;
}

static NSError *connectionError(NSString *message, IOReturn result, BOOL retryable) {
    if (result != kIOReturnSuccess)
        message = [message stringByAppendingFormat:@"（IOKit 0x%08x）", (unsigned)result];
    return [NSError errorWithDomain:@"TouchBarIntelHID" code:result ?: 2
                           userInfo:@{NSLocalizedDescriptionKey:message, @"TBIntelRetryable":@(retryable)}];
}

static NSError *deviceError(IOReturn result) {
    switch (result) {
        case kIOReturnNotPermitted:
        case kIOReturnNotPrivileged:
            return connectionError(@"macOS 拒绝访问触控栏亮度设备。请检查系统是否提示授权，并在当前用户的桌面打开助手。", result, NO);
        case kIOReturnBusy:
        case kIOReturnExclusiveAccess:
            return connectionError(@"触控栏亮度设备正在被占用。请退出同时运行的其他触控栏调光工具。", result, YES);
        case kIOReturnSuccess:
            return connectionError(@"触控栏没有返回完整的亮度、模式和调暗报告。", result, YES);
        default:
            return connectionError(@"暂时无法连接触控栏亮度设备。请确认 Mac 已唤醒。", result, YES);
    }
}

static BOOL isDFR(IOHIDDeviceRef device) {
    // PrimaryUsage alone can omit DFR on a composite HID descriptor.
    id page = (__bridge id)IOHIDDeviceGetProperty(device, CFSTR(kIOHIDPrimaryUsagePageKey));
    id usage = (__bridge id)IOHIDDeviceGetProperty(device, CFSTR(kIOHIDPrimaryUsageKey));
    return ([page isEqual:@0xff12] && [usage isEqual:@1]) || IOHIDDeviceConformsTo(device, 0xff12, 1);
}

static uint32_t littleEndianWord(const uint8_t *bytes) {
    uint32_t value;
    memcpy(&value, bytes, sizeof(value));
    return CFSwapInt32LittleToHost(value);
}

@implementation TBIntelHID {
    IOHIDDeviceRef _device;
    NSArray *_curveElements;
    IOReturn _readError;
}

- (void)disconnect {
    _curveElements = nil;
    if (_device) {
        IOHIDDeviceClose(_device, kIOHIDOptionsTypeNone);
        CFRelease(_device);
        _device = NULL;
    }
}
- (void)dealloc { [self disconnect]; }

- (BOOL)connect:(NSError **)error {
    if (_device) return YES;
    // The selected device outlives the enumeration manager. Only open the
    // Touch Bar collection, never the keyboard backlight sharing its product ID.
    IOHIDManagerRef manager = IOHIDManagerCreate(NULL, kIOHIDManagerOptionIndependentDevices);
    if (!manager) {
        if (error) *error = connectionError(@"暂时无法连接 HID 服务。", 0, YES);
        return NO;
    }
    NSDictionary *match = @{@kIOHIDVendorIDKey: @0x05ac, @kIOHIDProductIDKey: @0x8102};
    IOHIDManagerSetDeviceMatching(manager, (__bridge CFDictionaryRef)match);
    NSSet *devices = CFBridgingRelease(IOHIDManagerCopyDevices(manager));
    CFRelease(manager);
    NSError *failure = nil;
    id selected = nil;
    for (id item in devices) {
        IOHIDDeviceRef candidate = (__bridge IOHIDDeviceRef)item;
        if (!isDFR(candidate)) continue;
        IOReturn result = IOHIDDeviceOpen(candidate, kIOHIDOptionsTypeNone);
        if (result != kIOReturnSuccess) {
            if (result == kIOReturnExclusiveAccess) IOHIDDeviceClose(candidate, kIOHIDOptionsTypeNone);
        } else {
            // Probe with GET only. Enumeration can include a stale service
            // during wake. Do not pick by count or by NSSet iteration order.
            _device = candidate; // borrowed from devices during the read
            BOOL valid = [self readReports];
            _device = NULL;
            if (valid && !selected) {
                selected = item;
                continue;
            }
            IOHIDDeviceClose(candidate, kIOHIDOptionsTypeNone);
            if (valid) {
                IOHIDDeviceClose((__bridge IOHIDDeviceRef)selected, kIOHIDOptionsTypeNone);
                if (error) *error = connectionError(@"检测到多个可用的 Touch Bar 亮度设备，无法安全选择，已停止调节。", 0, NO);
                return NO;
            }
            result = _readError;
        }
        NSError *issue = deviceError(result);
        if (!failure || ![issue.userInfo[@"TBIntelRetryable"] boolValue] ||
            ([failure.userInfo[@"TBIntelRetryable"] boolValue] && result != kIOReturnSuccess)) failure = issue;
    }
    if (!selected) {
        if (error) *error = failure ?: connectionError(@"系统暂未识别到 Intel T2 触控栏的亮度接口。", 0, YES);
        return NO;
    }
    _device = (__bridge_retained IOHIDDeviceRef)selected;
    return YES;
}

// Separating transport from decoding lets tests exercise the same readback and rollback paths.
- (NSData *)report:(uint8_t)reportID length:(NSUInteger)length {
    NSMutableData *data = [NSMutableData dataWithLength:length];
    CFIndex actual = (CFIndex)length;
    IOReturn result = IOHIDDeviceGetReport(_device, kIOHIDReportTypeFeature, reportID, data.mutableBytes, &actual);
    if (result && !_readError) _readError = result;
    if (result || actual != (CFIndex)length) return nil;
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
- (BOOL)readNativePower {
    _powerStep = -1;
    _attenuationPermille = -1;
    NSData *data = [self report:TBPowerReport length:TBPowerLength];
    if (data.length != TBPowerLength) return NO;
    const uint8_t *p = data.bytes;
    if (p[0] != TBPowerReport || p[2] < 1 || p[2] > 4) return NO;
    uint32_t factor = littleEndianWord(p + 7);
    if (factor > 1000) return NO;
    _powerStep = p[2];
    _attenuationPermille = factor;
    return YES;
}
- (BOOL)readReports {
    _readError = kIOReturnSuccess;
    NSData *mode = [self modeReport];
    // Validate report 1 on every poll, including devices selected before sleep.
    return [self readNativePower] && mode && [self applyReadings:mode];
}
- (BOOL)refresh:(NSError **)error {
    if (![self connect:error]) return NO;
    // Re-read the selected service: the last candidate examined need not
    // have been the one we kept. A dead handle must not survive a failed GET.
    if ([self readReports] && !_readError) return YES;
    [self disconnect];
    if (error) *error = deviceError(_readError);
    return NO;
}

// A zero factor is a valid observation during sleep, even if the step is still
// active. Only positive attenuation permits SET or confirms a completed write.
- (BOOL)hasActivePower {
    return self.powerStep == 1 && self.attenuationPermille > 0 && self.attenuationPermille <= 1000;
}
- (BOOL)checkActivePower {
    if (![self readNativePower]) {
        [self disconnect];
        return NO;
    }
    return [self hasActivePower];
}

- (BOOL)adjustFactor:(NSInteger)factor step:(NSInteger)step expected:(NSInteger)prior error:(NSError **)error {
    // Limit this fallback to the known 11-byte selector-5 layout. The host
    // can blank the bar between polls, so compare a fresh report before SET.
    if (step<1 || step>3 || prior<1 || prior>1000 || factor<1 || factor>1000 ||
        self.powerStep!=step || self.attenuationPermille!=prior)
        return failed(error,@"触控栏的调光状态已变化。");
    NSData *before=[self report:TBPowerReport length:TBPowerLength];
    const uint8_t *p=before.bytes;
    if (before.length!=TBPowerLength || p[0]!=TBPowerReport || p[1]!=5 ||
        p[2]!=step || littleEndianWord(p+7)!=prior)
        return failed(error,@"未确认兼容的 Intel 触控栏调光报告。");
    uint8_t bytes[TBPowerLength]={TBPowerReport,5,(uint8_t)step};
    uint32_t word=CFSwapInt32HostToLittle((uint32_t)factor);
    memcpy(bytes+7,&word,sizeof(word));
    BOOL accepted=[self sendReport:[NSData dataWithBytes:bytes length:sizeof(bytes)]];
    if (![self refresh:error]) return NO;
    return (accepted && self.powerStep==step && self.attenuationPermille==factor) ||
        failed(error,@"Intel 触控栏未确认调光系数。");
}

- (BOOL)changeMode:(uint8_t)mode {
    NSMutableData *data = [[self modeReport] mutableCopy];
    if (!data) return NO;
    uint8_t *p = data.mutableBytes;
    if (p[3] == mode) return YES;
    if (![self checkActivePower]) return NO;
    p[3] = mode;
    if (![self sendReport:data]) return NO;
    NSData *verified = [self modeReport];
    return verified && ((const uint8_t *)verified.bytes)[3] == mode && [self checkActivePower];
}

- (BOOL)writeLevel:(uint32_t)milliNits {
    if (![self checkActivePower]) return NO;
    // Feature 3 GET reports selector 3; SET requires selector 2 and absolute milli-nits.
    uint8_t bytes[TBLevelLength] = {TBLevelReport, TBAbsoluteLevel};
    uint32_t encoded = CFSwapInt32HostToLittle(milliNits);
    memcpy(bytes + 2, &encoded, sizeof(encoded));
    return [self sendReport:[NSData dataWithBytes:bytes length:sizeof(bytes)]];
}
- (BOOL)setManualMilliNits:(uint32_t)target error:(NSError **)error {
    if (![self refresh:error]) return NO;
    if (![self hasActivePower])
        return failed(error, @"请先轻触触控板唤亮 Touch Bar，再调整亮度。");
    if (target < _minimumMilliNits || target > _maximumMilliNits)
        return failed(error, @"亮度超出当前 Intel Touch Bar 的范围。");
    uint32_t previous = _currentMilliNits;
    BOOL wasAutomatic = _automatic;
    if (!wasAutomatic && previous == target) return YES;
    if ([self changeMode:TBManualMode] && [self writeLevel:target] &&
        [self refresh:nil] && [self hasActivePower] && !_automatic && llabs((int64_t)_currentMilliNits - target) <= maxReadbackError)
        return YES;

    // A failed SET or readback may already have changed the hardware. Restore the prior
    // manual setpoint, or give the automatic controller ownership again. The engine also
    // keeps its original snapshot on disk if the device is temporarily disconnected.
    BOOL restored = [self hasActivePower] && [self refresh:nil] && [self hasActivePower];
    if (restored && wasAutomatic) restored = [self changeMode:TBAutomaticMode];
    if (restored && !wasAutomatic) restored = [self changeMode:TBManualMode] && [self writeLevel:previous];
    if (restored) restored = [self refresh:nil] && [self hasActivePower] && _automatic == wasAutomatic &&
        (wasAutomatic || llabs((int64_t)_currentMilliNits - previous) <= maxReadbackError);
    return failed(error, restored ? @"Intel Touch Bar 未确认目标亮度，已恢复之前的设置。" :
                                     @"Intel Touch Bar 未确认目标亮度，暂时无法确认恢复结果。");
}
- (BOOL)setAutomatic:(NSError **)error {
    if (![self refresh:error]) return NO;
    if (![self hasActivePower])
        return failed(error, @"请先唤亮 Touch Bar，再恢复自动亮度。");
    if (_automatic) return YES;
    if ([self changeMode:TBAutomaticMode] && [self refresh:nil] && [self hasActivePower] && _automatic) return YES;
    [self disconnect];
    return failed(error, @"Intel Touch Bar 尚未确认自动亮度模式。");
}

// Resolve usages from the matched device descriptor. Do not assume report offsets,
// or treat the range exported by usages 0x42/0x43 as a writable floor.
- (NSArray *)curveElements {
    if (!_device) return nil;
    if (_curveElements) return _curveElements;
    NSDictionary *match = @{@kIOHIDElementUsagePageKey: @0xff12,
                            @kIOHIDElementTypeKey: @(kIOHIDElementTypeFeature),
                            @kIOHIDElementReportIDKey: @(TBModeReport)};
    NSArray *all = CFBridgingRelease(IOHIDDeviceCopyMatchingElements(_device, (__bridge CFDictionaryRef)match, 0));
    NSMutableDictionary *byUsage = [NSMutableDictionary dictionary];
    for (id item in all) {
        IOHIDElementRef el = (__bridge IOHIDElementRef)item;
        if (IOHIDElementGetType(el) != kIOHIDElementTypeFeature || IOHIDElementGetUsagePage(el) != 0xff12 ||
            IOHIDElementGetReportID(el) != TBModeReport) continue;
        uint32_t usage = IOHIDElementGetUsage(el);
        if (usage < TBCurveType || usage > TBCurveL) continue;
        // The HID parser can return scalar children alongside the full vector.
        if (usage >= TBCurveE && IOHIDElementGetReportCount(el) < 2) continue;
        if (byUsage[@(usage)]) return nil;
        byUsage[@(usage)] = item;
    }
    if (byUsage.count != 5) return nil;
    _curveElements = @[byUsage[@(TBCurveType)], byUsage[@(TBCurveCount)], byUsage[@(TBCurvePeriod)],
                       byUsage[@(TBCurveE)], byUsage[@(TBCurveL)]];
    return _curveElements;
}

// Report 4 has two adjacent 48-byte vectors at the end. Confirm both against
// independently named HID elements before editing any byte; future layouts fall back.
static BOOL hasCurveVectors(NSData *report, NSDictionary *curve) {
    if (report.length != TBModeLength || [curve[@"illuminance"] length] != TBVectorLength ||
        [curve[@"luminance"] length] != TBVectorLength) return NO;
    const uint8_t *p = report.bytes;
    return !memcmp(p + TBModeLength - TBVectorLength*2, [curve[@"illuminance"] bytes], TBVectorLength) &&
           !memcmp(p + TBModeLength - TBVectorLength, [curve[@"luminance"] bytes], TBVectorLength);
}

// Read all fields in one input transaction. Keep unused vector entries and period
// byte-for-byte, including when restoring a curve after a restart.
- (NSDictionary *)readDeviceCurve {
    NSArray *elements = [self curveElements];
    if (!elements) return nil;
    IOHIDTransactionRef tr = IOHIDTransactionCreate(NULL, _device, kIOHIDTransactionDirectionTypeInput, 0);
    if (!tr) return nil;
    for (id item in elements) IOHIDTransactionAddElement(tr, (__bridge IOHIDElementRef)item);
    NSMutableDictionary *curve = [NSMutableDictionary dictionary];
    NSArray *keys = curveKeys();
    if (IOHIDTransactionCommit(tr) == kIOReturnSuccess) {
        for (NSUInteger i = 0; i < elements.count; i++) {
            IOHIDElementRef el = (__bridge IOHIDElementRef)elements[i];
            IOHIDValueRef value = IOHIDTransactionGetValue(tr, el, 0);
            if (!value) break;
            if (i < 3) {
                curve[keys[i]] = @(IOHIDValueGetIntegerValue(value));
            } else {
                if (IOHIDValueGetLength(value) != TBVectorLength || !IOHIDValueGetBytePtr(value)) break;
                curve[keys[i]] = [NSData dataWithBytes:IOHIDValueGetBytePtr(value) length:TBVectorLength];
            }
        }
    }
    CFRelease(tr);
    return curve.count == keys.count && hasCurveVectors([self modeReport], curve) ? curve : nil;
}

- (BOOL)validDeviceCurve:(NSDictionary *)curve {
    if (![curve isKindOfClass:NSDictionary.class] || curve.count != 5) return NO;
    for (NSString *key in @[@"type", @"count", @"periodMilliSeconds"]) {
        NSNumber *n = curve[key];
        if (![n isKindOfClass:NSNumber.class] || ![n isEqualToNumber:@(n.unsignedIntValue)]) return NO;
    }
    NSUInteger count = [curve[@"count"] unsignedIntegerValue];
    NSData *lux = curve[@"illuminance"], *nits = curve[@"luminance"];
    if ([curve[@"type"] unsignedIntegerValue] != 1 || count < 2 || count > TBPointCapacity ||
        ![lux isKindOfClass:NSData.class] || lux.length != TBVectorLength ||
        ![nits isKindOfClass:NSData.class] || nits.length != TBVectorLength) return NO;
    const uint8_t *e = lux.bytes, *l = nits.bytes;
    uint32_t previousLux = 0, previousNits = 0;
    for (NSUInteger i = 0; i < count; i++) {
        uint32_t x = littleEndianWord(e + i*4), y = littleEndianWord(l + i*4);
        // The driver decodes these as signed milli-units. Only edit an ascending
        // ambient curve with display values within this device's hardware range.
        if (x > INT32_MAX || y > self.maximumMilliNits ||
            (i && (x <= previousLux || y < previousNits))) return NO;
        previousLux = x;
        previousNits = y;
    }
    return previousNits >= self.minimumMilliNits;
}

- (NSDictionary *)automaticCurve {
    NSDictionary *curve = [self readDeviceCurve];
    return [self validDeviceCurve:curve] ? curve : nil;
}

- (NSDictionary *)curve:(NSDictionary *)curve withFloorMilliNits:(uint32_t)floor {
    if (floor < self.minimumMilliNits || floor > self.maximumMilliNits || ![self validDeviceCurve:curve]) return nil;
    NSMutableData *levels = [curve[@"luminance"] mutableCopy];
    uint8_t *p = levels.mutableBytes;
    uint32_t encoded = CFSwapInt32HostToLittle(floor);
    for (NSUInteger i = 0; i < [curve[@"count"] unsignedIntegerValue]; i++) {
        if (littleEndianWord(p + i*4) < floor) memcpy(p + i*4, &encoded, sizeof(encoded));
    }
    NSMutableDictionary *result = [curve mutableCopy];
    result[@"luminance"] = [levels copy];
    return [result copy];
}

- (BOOL)writeDeviceCurve:(NSDictionary *)desired replacing:(NSDictionary *)expected {
    NSMutableData *report = [[self modeReport] mutableCopy];
    if (!hasCurveVectors(report, expected) || ![[self automaticCurve] isEqual:expected] ||
        ![[self modeReport] isEqual:report]) return NO;
    // Preserve mode, range, period, other fields and inactive points. A partial
    // output-element transaction may synthesize defaults for unspecified fields.
    [report replaceBytesInRange:NSMakeRange(TBModeLength - TBVectorLength, TBVectorLength)
                      withBytes:[desired[@"luminance"] bytes]];
    if (![self checkActivePower]) return NO;
    [self sendReport:report];
    // The device can commit before returning an I/O error. Verify the complete
    // report, including fields this operation must leave intact.
    return [[self modeReport] isEqual:report];
}

- (BOOL)replaceAutomaticCurve:(NSDictionary *)expected withCurve:(NSDictionary *)desired error:(NSError **)error {
    if (![self refresh:error]) return NO;
    if (![self hasActivePower]) return failed(error, @"触控栏正在调暗或息屏，已推迟自动亮度设置。");
    if (![self validDeviceCurve:expected] || ![self validDeviceCurve:desired])
        return failed(error, @"此设备的自动亮度曲线暂不可用。");
    for (NSString *key in @[@"type", @"count", @"periodMilliSeconds", @"illuminance"]) {
        if (![expected[key] isEqual:desired[key]]) return failed(error, @"设备自动亮度曲线的结构已改变。");
    }
    NSUInteger used = [expected[@"count"] unsignedIntegerValue] * sizeof(uint32_t);
    const uint8_t *before = [expected[@"luminance"] bytes], *after = [desired[@"luminance"] bytes];
    if (memcmp(before + used, after + used, TBVectorLength - used) ||
        ![[self automaticCurve] isEqual:expected]) return failed(error, @"设备自动亮度曲线已更新。");
    if ([expected isEqual:desired]) return YES;
    // Readback is authoritative even if the caller lost the acknowledgement. On
    // disagreement, the engine retains its journal for reconciliation on a fresh sample.
    return ([self writeDeviceCurve:desired replacing:expected] && [[self automaticCurve] isEqual:desired] &&
            [self checkActivePower]) ||
           failed(error, @"设备暂未确认新的自动亮度曲线。");
}
@end
