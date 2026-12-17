// Exercise the saved preference, the real DFR selector and the production USB
// report codec together. Only the two hardware endpoints and the clock are fake.
#import "../Sources/TBEngine.h"
#import "../Sources/TBIntelHID.h"
#import <assert.h>

static void encode32(uint8_t *bytes, uint32_t value) {
    value = CFSwapInt32HostToLittle(value);
    memcpy(bytes, &value, sizeof(value));
}

@interface SimulatedPanel : TBIntelHID
@property uint32_t nominal, coefficient;
@property uint8_t nativeStep, mode;
@property NSUInteger commands;
@property(nonatomic,copy) NSDictionary *deviceCurve;
@property NSUInteger ambientPoint;
@property BOOL interruptCurveWrite;
@property BOOL curveReadOnly;
@property(nonatomic,strong) NSNumber *ambientLux;
@property(nonatomic,strong) NSNumber *overrideAutoLevel;
@property(nonatomic,strong) NSNumber *reportedDFRStep;
@property BOOL zeroAfterModeWrite;
@property BOOL ignoreFactor, unknownLayout;
@end

@implementation SimulatedPanel
- (void)applyAmbientLight {
    if (self.mode != 2 || !self.deviceCurve) return;
    if (self.overrideAutoLevel) {
        self.nominal = self.overrideAutoLevel.unsignedIntValue;
        return;
    }
    NSData *levels = self.deviceCurve[@"luminance"];
    assert(self.ambientPoint < [self.deviceCurve[@"count"] unsignedIntegerValue]);
    uint32_t word;
    [levels getBytes:&word range:NSMakeRange(self.ambientPoint * 4, 4)];
    self.nominal = CFSwapInt32LittleToHost(word);
}
- (NSDictionary *)readDeviceCurve { return self.deviceCurve; }
- (BOOL)connect:(NSError **)error { (void)error; return YES; }
- (NSData *)report:(uint8_t)reportID length:(NSUInteger)length {
    NSMutableData *data = [NSMutableData dataWithLength:length];
    uint8_t *bytes = data.mutableBytes;
    bytes[0] = reportID;
    switch (reportID) {
        case 1:
            assert(length == 11);
            bytes[1] = self.unknownLayout ? 0 : 5;
            bytes[2] = self.nativeStep;
            encode32(bytes + 7, self.coefficient);
            break;
        case 3:
            assert(length == 14);
            bytes[1] = 3;
            encode32(bytes + 2, self.nominal);
            break;
        case 4:
            assert(length == 116);
            bytes[1] = 1;
            bytes[3] = self.mode;
            encode32(bytes + 4, 12000);
            encode32(bytes + 8, 357000);
            if (self.deviceCurve) {
                memset(bytes + 12, 0x79, 8); // These opaque header bytes must survive every SET.
                [self.deviceCurve[@"illuminance"] getBytes:bytes + 20 length:48];
                [self.deviceCurve[@"luminance"] getBytes:bytes + 68 length:48];
            }
            break;
        default: assert(0);
    }
    return data;
}
- (BOOL)sendReport:(NSData *)data {
    const uint8_t *bytes = data.bytes;
    if (bytes[0] == 1) {
        assert(data.length == 11 && bytes[1] == 5 && bytes[2] == self.nativeStep);
        assert(self.nativeStep > 0 && self.nativeStep < 4 && self.coefficient > 0);
        assert(!bytes[3] && !bytes[4] && !bytes[5] && !bytes[6] && !self.unknownLayout);
        uint32_t word;
        memcpy(&word, bytes + 7, 4);
        if (!self.ignoreFactor) self.coefficient = CFSwapInt32LittleToHost(word);
        self.commands++;
        return YES;
    }
    assert(self.nativeStep == 1);
    if (bytes[0] == 4) {
        assert(data.length == 116 && (bytes[3] == 1 || bytes[3] == 2));
        if (self.deviceCurve) {
            NSData *previous = [self report:4 length:116];
            const uint8_t *before = previous.bytes;
            assert(!memcmp(bytes, before, 3) && !memcmp(bytes + 4, before + 4, 64));
            NSData *levels = [data subdataWithRange:NSMakeRange(68,48)];
            if (![levels isEqual:self.deviceCurve[@"luminance"]]) {
                if (self.curveReadOnly) return NO;
                NSMutableDictionary *updated = [self.deviceCurve mutableCopy];
                updated[@"luminance"] = levels;
                self.deviceCurve = updated;
                if (self.interruptCurveWrite) {
                    self.interruptCurveWrite = NO;
                    @throw [NSException exceptionWithName:@"SimulatedPowerLoss" reason:nil userInfo:nil];
                }
            }
        }
        self.mode = bytes[3];
        [self applyAmbientLight];
        if (self.zeroAfterModeWrite) self.coefficient = 0;
    } else {
        assert(bytes[0] == 3 && data.length == 14 && bytes[1] == 2 && self.mode == 1);
        uint32_t word;
        memcpy(&word, bytes + 2, sizeof(word));
        self.nominal = CFSwapInt32LittleToHost(word);
    }
    self.commands++;
    return YES;
}

// Production DFR selector validation is architecture dependent, including BOOL.
- (long long)getDimmingStep {
    return self.reportedDFRStep ? self.reportedDFRStep.longLongValue : self.nativeStep;
}
- (id)copyPropertyForKey:(id)key {
    assert([key isEqual:@"DFRTrustedLux"]);
    return self.ambientLux;
}
- (BOOL)dimToStep:(long long)step withPeriod:(float)period andCoefficient:(float)coefficient {
    assert(self.nativeStep != 4 && step >= 1 && step <= 3);
    assert(period == 0 && coefficient > 0 && coefficient <= 1);
    self.nativeStep = (uint8_t)step;
    self.coefficient = (uint32_t)(coefficient * 1000);
    self.commands++;
    return YES;
}
- (uint32_t)modeledOutput {
    if (self.nativeStep == 4) return 0;
    return (uint32_t)((uint64_t)self.nominal * self.coefficient / 1000);
}
@end

@interface IntegrationEngine : TBEngine
@property(nonatomic,strong) SimulatedPanel *panel;
@property double clock;
@end
@implementation IntegrationEngine
- (TBIntelHID *)newIntelBackend {
    _panel = [SimulatedPanel new];
    _panel.nativeStep = 1;
    _panel.nominal = 146700;
    _panel.coefficient = 1000;
    _panel.mode = 2;
    [self setValue:_panel forKey:@"dimming"];
    return _panel;
}
- (double)uptime { return self.clock; }
- (double)idleSeconds { return self.clock; }
- (BOOL)canWakePanel { return YES; }
- (BOOL)intelSessionAllowsCorrection { return YES; }
- (void)sample {
    self.clock += 1.0;
    assert([self tick:nil]);
}
@end

static void testDimmingStages(NSString *dir) {
    IntegrationEngine *engine = [[IntegrationEngine alloc] initWithStateDirectory:dir];
    SimulatedPanel *panel = engine.panel;
    assert([engine saveFloor:60 error:nil] && panel.mode == 2 && !panel.commands);

    // A subsequent launch must enforce the same bound even without opening the window.
    engine = [[IntegrationEngine alloc] initWithStateDirectory:dir];
    panel = engine.panel;
    assert(engine.savedFloor == 60);
    panel.nativeStep = 2;
    panel.coefficient = 600;
    [engine sample];
    assert(panel.modeledOutput == 88020 && panel.commands == 0);

    panel.coefficient = 200;
    [engine sample];
    assert(panel.nativeStep == 2 && panel.mode == 2 && panel.nominal == 146700);
    assert(panel.modeledOutput >= 60000 && panel.modeledOutput < 60200);
    NSUInteger commands = panel.commands;
    [engine sample];
    assert(panel.commands == commands);

    // The system turns the panel off and later wakes it with a different base value.
    panel.nativeStep = 4;
    panel.coefficient = 0;
    panel.nominal = 0;
    [engine sample];
    assert(panel.modeledOutput == 0 && panel.commands == commands);

    panel.nativeStep = 1;
    panel.coefficient = 1000;
    panel.nominal = 59999;
    [engine sample];
    assert(panel.modeledOutput >= 60000 && panel.commands > commands);
    assert([engine restore:nil] && panel.mode == 2);
}

@interface HIDOnlyEngine : IntegrationEngine
@end
@implementation HIDOnlyEngine
- (NSInteger)intelSystemDimmingStep {
    [self setValue:nil forKey:@"dimming"];
    return -1;
}
@end

static void testHIDOnly(NSString *dir) {
    HIDOnlyEngine *engine=[[HIDOnlyEngine alloc] initWithStateDirectory:dir];
    SimulatedPanel *panel=engine.panel;
    assert([engine checkCompatibility:nil] && !panel.commands);
    assert([engine saveFloor:60 error:nil]);
    panel.nativeStep=2;
    panel.nominal=90000;
    panel.coefficient=300;
    [engine sample];
    assert(panel.nativeStep==2 && panel.coefficient==667 && panel.modeledOutput>=60000);
    assert([engine.intelDiagnostics[@"systemStep"] integerValue]==-1);
    panel.coefficient=300;
    panel.ignoreFactor=YES;
    engine.clock+=1;
    assert(![engine tick:nil] && [engine.intelDiagnostics[@"floorStatus"] isEqual:@"below"]);
    panel.ignoreFactor=NO;
    [engine sample];
    assert(panel.modeledOutput>=60000 && panel.nativeStep==2);
    NSUInteger writes=panel.commands;
    panel.coefficient=300;
    panel.unknownLayout=YES;
    panel.nativeStep=3;
    engine.clock+=1;
    assert(![engine tick:nil] && panel.commands==writes);
    panel.nativeStep=4;
    panel.coefficient=0;
    [engine sample];
    assert(panel.commands==writes);
    panel.unknownLayout=NO;
    panel.nativeStep=1;
    panel.coefficient=1000;
    panel.nominal=27000;
    [engine sample];
    assert(panel.modeledOutput>=60000 && [engine restore:nil]);
}

static void testZeroDFRStep(NSString *dir) {
    IntegrationEngine *engine = [[IntegrationEngine alloc] initWithStateDirectory:dir];
    SimulatedPanel *panel = engine.panel;
    // A real getDimmingStep return value of zero differs from a missing client.
    // Report 1 still supplies the step and factor independently of that API.
    panel.reportedDFRStep = @0;
    assert([engine checkCompatibility:nil] && panel.commands == 0);
    assert([engine previewNits:65 error:nil] && panel.modeledOutput == 65000);
    assert([engine saveFloor:60 error:nil] && engine.savedFloor == 60);

    panel.nativeStep = 2;
    panel.nominal = 90000;
    panel.coefficient = 300;
    [engine sample];
    assert(panel.modeledOutput >= 60000);
    NSUInteger writes = panel.commands;
    panel.nativeStep = 4;
    panel.coefficient = 0;
    panel.nominal = 0;
    [engine sample];
    assert(panel.commands == writes);

    // An explicit OFF from DFR must still veto a stale positive HID report.
    panel.reportedDFRStep = @4;
    panel.nativeStep = 1;
    panel.nominal = 27000;
    panel.coefficient = 1000;
    [engine sample];
    assert(panel.commands == writes);
    panel.reportedDFRStep = @0;
    [engine sample];
    assert(panel.modeledOutput >= 60000 && panel.commands > writes);
    assert([engine restore:nil]);
}

static void testPowerLossDuringPreview(NSString *dir) {
    IntegrationEngine *engine = [[IntegrationEngine alloc] initWithStateDirectory:dir];
    SimulatedPanel *panel = engine.panel;
    assert([engine saveFloor:60 error:nil] && !panel.commands);
    panel.zeroAfterModeWrite = YES;
    assert(![engine previewNits:27 error:nil]);
    assert(panel.coefficient == 0 && panel.commands == 1 && panel.nominal == 146700);
    panel.zeroAfterModeWrite = NO;
    panel.coefficient = 1000;
    [engine sample];
    assert(!engine.previewing && panel.mode == 2 && panel.modeledOutput >= 60000);
    assert([engine restore:nil]);
}

static void testPreviewExpiration(NSString *dir) {
    IntegrationEngine *engine = [[IntegrationEngine alloc] initWithStateDirectory:dir];
    SimulatedPanel *panel = engine.panel;
    assert([engine saveFloor:60 error:nil]);
    assert([engine previewNits:27 error:nil]);
    [engine sample];
    assert(engine.previewing && panel.modeledOutput == 27000);
    engine.clock += 29;
    [engine sample];
    assert(!engine.previewing && engine.savedFloor == 60 && panel.modeledOutput >= 60000);

    // A dim transition can arrive before the preview timeout.
    assert([engine previewNits:27 error:nil]);
    panel.nativeStep = 2;
    panel.coefficient = 350;
    [engine sample];
    assert(!engine.previewing && panel.modeledOutput >= 60000);
    panel.nativeStep = 1;
    panel.coefficient = 1000;
    [engine sample];
    assert(engine.savedFloor == 60 && panel.modeledOutput >= 60000);

    // OFF may be the first observed transition. Defer writes until wake.
    assert([engine previewNits:27 error:nil]);
    NSUInteger writes = panel.commands;
    panel.nativeStep = 4;
    panel.coefficient = 0;
    [engine sample];
    assert(!engine.previewing && panel.commands == writes);
    panel.nativeStep = 1;
    panel.coefficient = 1000;
    [engine sample];
    assert(engine.savedFloor == 60 && panel.modeledOutput >= 60000);
    assert([engine restore:nil]);
}

static void testDimRetryAfterTransition(NSString *dir) {
    IntegrationEngine *engine = [[IntegrationEngine alloc] initWithStateDirectory:dir];
    SimulatedPanel *panel = engine.panel;
    assert([engine saveFloor:60 error:nil]);
    // Disagreement on an already bright panel must not trigger writes. Let
    // that condition last long enough for the old retry delay to reach 30 s.
    panel.reportedDFRStep = @2;
    for (int i = 0; i < 32; ++i) {
        engine.clock += 1.0;
        [engine tick:nil];
    }
    assert(panel.commands == 0);
    panel.reportedDFRStep = nil;
    panel.nativeStep = 2;
    panel.coefficient = 184; // 146.7 * 0.184 = 26.9928 nits.
    [engine sample];
    assert(panel.modeledOutput >= 60000 && panel.commands > 0);
}

// Input and output HID curve elements hold twelve little-endian words, even
// for a three-point curve. Preserve unused elements as well as active values.
static NSDictionary *sampleCurve(uint32_t dark) {
    NSMutableData *lux = [NSMutableData dataWithLength:48];
    NSMutableData *nits = [NSMutableData dataWithLength:48];
    memset(lux.mutableBytes, 0xa5, lux.length);
    memset(nits.mutableBytes, 0x5a, nits.length);
    uint32_t ambient[] = {0, 12000, 120000};
    uint32_t levels[] = {dark, 80000, 146700};
    for (NSUInteger i = 0; i < 3; i++) {
        encode32((uint8_t *)lux.mutableBytes + 4*i, ambient[i]);
        encode32((uint8_t *)nits.mutableBytes + 4*i, levels[i]);
    }
    return @{@"type":@1, @"count":@3, @"periodMilliSeconds":@750,
             @"illuminance":[lux copy], @"luminance":[nits copy]};
}

static IntegrationEngine *relaunch(NSString *dir, SimulatedPanel *panel) {
    IntegrationEngine *engine = [[IntegrationEngine alloc] initWithStateDirectory:dir];
    engine.panel = panel;
    [engine setValue:panel forKey:@"intel"];
    [engine setValue:panel forKey:@"dimming"];
    return engine;
}

static void testAmbientCurve(NSString *dir) {
    IntegrationEngine *engine = [[IntegrationEngine alloc] initWithStateDirectory:dir];
    SimulatedPanel *panel = engine.panel;
    NSDictionary *original = sampleCurve(18000);
    panel.deviceCurve = original;
    panel.ambientPoint = 2;
    [panel applyAmbientLight];
    assert([engine previewNits:61 error:nil] && panel.nominal == 61000 && panel.mode == 1);
    assert([engine saveFloor:60 error:nil] && panel.nominal == 146700 && panel.mode == 2);
    assert([panel.deviceCurve isEqual:sampleCurve(60000)]);
    NSUInteger writes = panel.commands;
    for (NSNumber *point in @[@0,@1,@2,@0,@2]) {
        panel.ambientPoint = point.unsignedIntegerValue;
        [panel applyAmbientLight];
        // The firmware responds before the app gets another sample.
        const uint32_t expected[] = {60000,80000,146700};
        assert(panel.nominal == expected[panel.ambientPoint] && panel.mode == 2);
        [engine sample];
        assert(panel.commands == writes && panel.mode == 2);
    }
    engine = relaunch(dir,panel);
    [engine sample];
    assert(panel.commands == writes && engine.savedFloor == 60);
    assert([engine restore:nil] && [panel.deviceCurve isEqual:original]);
}

static void testRestoreOwnership(NSString *dir) {
    IntegrationEngine *engine = [[IntegrationEngine alloc] initWithStateDirectory:dir];
    SimulatedPanel *panel = engine.panel;
    panel.deviceCurve = sampleCurve(19000);
    panel.ambientPoint = 2;
    assert([engine saveFloor:60 error:nil]);
    // A later OS replacement becomes the baseline for subsequent management.
    NSDictionary *external = sampleCurve(23000);
    panel.deviceCurve = external;
    engine.clock += 10;
    [engine sample];
    assert([panel.deviceCurve isEqual:sampleCurve(60000)]);
    assert([engine restore:nil] && [panel.deviceCurve isEqual:external]);
}

static void testInterruptedFirstSave(NSString *dir) {
    IntegrationEngine *engine = [[IntegrationEngine alloc] initWithStateDirectory:dir];
    SimulatedPanel *panel = engine.panel;
    NSDictionary *original = sampleCurve(20000);
    panel.deviceCurve = original;
    panel.ambientPoint = 2;
    panel.interruptCurveWrite = YES;
    @try {
        [engine saveFloor:60 error:nil];
        assert(0); // Simulate losing the process between device write and readback.
    } @catch (NSException *exception) {
        assert([exception.name isEqual:@"SimulatedPowerLoss"]);
    }
    assert([panel.deviceCurve isEqual:sampleCurve(60000)]);
    engine = relaunch(dir,panel);
    [engine sample];
    assert(!engine.savedFloor && panel.mode == 2 && [panel.deviceCurve isEqual:original]);
}

static void testOldManualClamp(NSString *dir) {
    assert([NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                                   attributes:nil error:nil]);
    NSDictionary *state = @{@"intelHID":@{@"floor":@60, @"original":@{@"automatic":@YES,@"level":@0.5,@"minimum":@0}}};
    assert([state writeToFile:[dir stringByAppendingPathComponent:@"BrightnessState.plist"] atomically:YES]);
    IntegrationEngine *engine = [[IntegrationEngine alloc] initWithStateDirectory:dir];
    SimulatedPanel *panel = engine.panel;
    panel.deviceCurve = sampleCurve(21000);
    panel.mode = 1;
    panel.nominal = 60000;
    panel.ambientPoint = 2;
    [engine sample];
    assert(panel.mode == 2 && panel.nominal == 146700 && [panel.deviceCurve isEqual:sampleCurve(60000)]);
    assert([engine restore:nil] && [panel.deviceCurve isEqual:sampleCurve(21000)]);
}

static void testReadOnlyCurve(NSString *dir) {
    IntegrationEngine *engine = [[IntegrationEngine alloc] initWithStateDirectory:dir];
    SimulatedPanel *panel = engine.panel;
    NSDictionary *original = sampleCurve(24000);
    panel.deviceCurve = original;
    panel.curveReadOnly = YES;
    panel.ambientPoint = 2;
    panel.ambientLux = @120;
    assert([engine saveFloor:60 error:nil] && engine.savedFloor == 60);
    assert(panel.mode == 2 && panel.nominal == 146700 && [panel.deviceCurve isEqual:original]);
    NSDictionary *record = [NSDictionary dictionaryWithContentsOfFile:
                            [dir stringByAppendingPathComponent:@"BrightnessState.plist"]];
    assert(!record[@"intelHID"][@"automaticCurve"]); // An unchanged table is not ours to restore.
    // Having seen stronger light must not displace the known-safe 120 reading.
    panel.ambientLux = @9000;
    [engine sample];
    panel.ambientPoint = 0;
    panel.ambientLux = @0;
    [panel applyAmbientLight];
    assert(panel.nominal == 24000);
    [engine sample];
    assert(panel.modeledOutput >= 60000 && [panel.deviceCurve isEqual:original]);
    NSUInteger writes = panel.commands;
    for (NSUInteger i = 0; i < 15; ++i) [engine sample];
    assert(panel.commands == writes);

    panel.ambientPoint = 2;
    panel.ambientLux = nil;
    [panel applyAmbientLight];
    for (NSUInteger i = 0; i < 125; ++i) [engine sample];
    assert(panel.commands == writes && panel.mode == 1 && panel.nominal == 60000);

    engine = relaunch(dir,panel);
    panel.ambientLux = @50; // The previous sufficient automatic output was seen at 120.
    for (NSUInteger i = 0; i < 125; ++i) [engine sample];
    assert(panel.commands == writes && panel.mode == 1 && panel.nominal == 60000);
    panel.ambientLux = @120;
    for (NSUInteger i = 0; i < 125; ++i) [engine sample];
    assert(panel.mode == 2 && panel.nominal == 146700);
    panel.ambientPoint = 0;
    panel.ambientLux = @0;
    [panel applyAmbientLight];
    [engine sample];
    assert(panel.mode == 1 && panel.nominal == 60000 && [panel.deviceCurve isEqual:original]);
    panel.nominal = 86666; // An independent manual change ends ownership of the clamp.
    [engine sample];
    writes = panel.commands;
    panel.ambientPoint = 2;
    panel.ambientLux = @120;
    for (NSUInteger i = 0; i < 125; ++i) [engine sample];
    assert(panel.commands == writes && panel.mode == 1 && panel.nominal == 86666);
    assert([engine restore:nil] && panel.mode == 2 && panel.nominal == 146700);
}

static void testIgnoredCurve(NSString *dir) {
    IntegrationEngine *engine = [[IntegrationEngine alloc] initWithStateDirectory:dir];
    SimulatedPanel *panel = engine.panel;
    panel.deviceCurve = sampleCurve(24000);
    panel.ambientPoint = 2;
    panel.ambientLux = @120;
    assert([engine saveFloor:60 error:nil] && [panel.deviceCurve isEqual:sampleCurve(60000)]);

    // A device can acknowledge the curve yet still drive the old brightness.
    panel.ambientPoint = 0;
    panel.ambientLux = @0;
    panel.overrideAutoLevel = @24000;
    [panel applyAmbientLight];
    [engine sample];
    assert(panel.mode == 1 && panel.nominal == 60000);
    panel.ambientLux = @120;
    panel.ambientPoint = 2;
    for (NSUInteger i = 0; i < 120; ++i) [engine sample];
    NSUInteger writes = panel.commands;
    for (NSUInteger i = 0; i < 120; ++i) [engine sample];
    assert(panel.mode == 1 && panel.nominal == 60000 && panel.commands == writes);
    assert([engine restore:nil] && panel.mode == 2);
}

static void testFloorMatrix(NSString *dir) {
    unsigned total=0;
    for (NSNumber *floor in @[@12,@60,@120,@357]) {
        NSString *path=[dir stringByAppendingPathComponent:floor.stringValue];
        IntegrationEngine *installer=[[IntegrationEngine alloc] initWithStateDirectory:path];
        assert([installer saveFloor:floor.integerValue error:nil]);
        for (uint8_t step=1; step<=4; ++step)
        for (NSNumber *factor in @[@0,@1,@100,@184,@350,@999,@1000])
        for (NSNumber *level in @[@12000,@27000,@59999,@60000,@146700,@357000])
        for (NSNumber *zeroHost in @[@NO,@YES]) { @autoreleasepool {
            IntegrationEngine *engine=[[IntegrationEngine alloc] initWithStateDirectory:path];
            assert(engine.savedFloor==floor.integerValue);
            SimulatedPanel *panel=engine.panel;
            panel.nativeStep=step;
            panel.reportedDFRStep=zeroHost.boolValue ? @0 : nil;
            panel.coefficient=factor.unsignedIntValue;
            panel.nominal=level.unsignedIntValue;
            uint32_t before=panel.modeledOutput;
            BOOL ok=[engine tick:nil];
            if (step==4 || !factor.intValue) {
                assert(!panel.commands && !engine.intelDiagnostics[@"estimatedMilliNits"]);
            } else {
                assert(ok && panel.modeledOutput>=floor.unsignedIntValue*1000);
                assert(panel.modeledOutput>=before);
                assert([engine.intelDiagnostics[@"floorStatus"] isEqual:@"verified"]);
            }
            total++;
        }}
    }
    assert(total==1344);
    printf("%u simulated Intel brightness combinations passed.\n",total);
}

int main(int argc, char **argv) { @autoreleasepool {
    assert(argc == 2);
    NSString *dir = @(argv[1]);
    testDimmingStages([dir stringByAppendingPathComponent:@"idle"]);
    testZeroDFRStep([dir stringByAppendingPathComponent:@"zero-dfr"]);
    testHIDOnly([dir stringByAppendingPathComponent:@"hid-only"]);
    testPowerLossDuringPreview([dir stringByAppendingPathComponent:@"preview-power-loss"]);
    testPreviewExpiration([dir stringByAppendingPathComponent:@"preview-expiry"]);
    testDimRetryAfterTransition([dir stringByAppendingPathComponent:@"dim-retry"]);
    testAmbientCurve([dir stringByAppendingPathComponent:@"ambient"]);
    testRestoreOwnership([dir stringByAppendingPathComponent:@"ownership"]);
    testInterruptedFirstSave([dir stringByAppendingPathComponent:@"interrupt"]);
    testOldManualClamp([dir stringByAppendingPathComponent:@"upgrade"]);
    testReadOnlyCurve([dir stringByAppendingPathComponent:@"immutable"]);
    testIgnoredCurve([dir stringByAppendingPathComponent:@"ignored"]);
    testFloorMatrix([dir stringByAppendingPathComponent:@"matrix"]);
    puts("Intel HID and DFR integration passed for automatic curves, dimming, wake, upgrade and rollback.");
    return 0;
} }
