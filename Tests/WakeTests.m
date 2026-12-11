// Run on macOS using Tests/run.sh. Device reads, writes, idle time and wake
// eligibility are simulated. No real DFR or CoreBrightness client is created.
#import "../Sources/TBEngine.h"
#import <assert.h>
#import <math.h>

@interface FakePanel : NSObject
@property long long step;
@property NSInteger power, nits, baseNits;
@property double factor;
@property NSUInteger offRequests, coefficientRequests, normalRequests;
@property BOOL ignoreOff, ignoreCoefficient, ignoreNormal;
@end

@implementation FakePanel
- (long long)getDimmingStep { return self.step; }
- (BOOL)dimToStep:(long long)step withPeriod:(float)period andCoefficient:(float)factor {
    assert(period == 0 && factor >= 0 && factor <= 1);
    if (self.power <= 0) return NO;
    self.coefficientRequests++;
    if (self.ignoreCoefficient) return YES;
    self.step = step;
    self.factor = factor;
    self.nits = lround(self.baseNits * factor);
    return YES;
}
- (BOOL)dimToStep:(long long)step withPeriod:(float)period {
    assert(period == 0.0f);
    if (step == 4) {
        self.offRequests++;
        if (self.ignoreOff) return YES;
        self.power = 0;
        self.nits = 12;
    }
    if (step == 1 && self.power == 1) {
        self.normalRequests++;
        if (self.ignoreNormal) return YES;
        self.factor = 1;
        self.nits = self.baseNits;
    }
    self.step = step;
    return YES;
}
@end

@interface TestEngine : TBEngine
@property (nonatomic, strong) FakePanel *panelStub;
@property (nonatomic) double clock, idle, level, limit, highestCommand;
@property (nonatomic) BOOL wakeAllowed, respondsToWake;
@property (nonatomic) NSUInteger wakeRequests;
@property (nonatomic) double previousWakeTime, nativeIdleDimSeconds;
@end

@implementation TestEngine
// Exercise Apple Silicon policy even when this suite runs on an Intel Mac.
- (id)newIntelBackend { return nil; }
- (double)uptime { return self.clock; }
- (double)idleSeconds { return self.idle; }
- (BOOL)canWakePanel { return self.wakeAllowed; }

- (BOOL)wakePanel:(NSError **)error {
    (void)error;
    if (self.wakeRequests) assert(self.clock - self.previousWakeTime >= 0.49);
    self.previousWakeTime = self.clock;
    self.wakeRequests++;
    self.panelStub.step = 1;
    if (self.respondsToWake) {
        self.panelStub.factor = 1;
        self.panelStub.power = 1;
        self.panelStub.nits = lround(12 + 345 * self.level);
    }
    return YES; // The API can return success even when the physical panel stays off.
}

- (BOOL)connect:(NSError **)error { (void)error; return YES; }
- (BOOL)refresh:(NSError **)error {
    (void)error;
    [self setValue:@12 forKey:@"panelMin"];
    [self setValue:@357 forKey:@"panelMax"];
    [self setValue:@3 forKey:@"display"];
    [self setValue:@(self.panelStub.step) forKey:@"dimmingStep"];
    [self setValue:@(self.panelStub.nits) forKey:@"currentNits"];
    [self setValue:@(self.panelStub.power) forKey:@"panelPowerState"];
    return YES;
}
- (NSDictionary *)snapshot:(NSError **)error {
    (void)error;
    return @{@"automatic": @NO, @"level": @(self.level), @"minimum": @(self.limit)};
}
- (BOOL)manualLevel:(double)level minimum:(double)minimum error:(NSError **)error {
    (void)error;
    self.level = level;
    self.limit = minimum;
    self.highestCommand = MAX(self.highestCommand, level);
    self.panelStub.baseNits = lround(12 + 345 * level);
    if (self.panelStub.power == 1) self.panelStub.nits = lround(self.panelStub.baseNits * self.panelStub.factor);
    return YES;
}
@end

static TestEngine *fixture(NSString *directory) {
    TestEngine *engine = [[TestEngine alloc] initWithStateDirectory:directory];
    engine.panelStub = [FakePanel new];
    engine.panelStub.step = 1;
    engine.panelStub.power = 1;
    engine.panelStub.nits = engine.panelStub.baseNits = 90;
    engine.panelStub.factor = 1;
    engine.nativeIdleDimSeconds = 60;
    engine.level = engine.limit = (90.0 - 12) / 345;
    engine.idle = 0.1;
    engine.clock = 100;
    engine.wakeAllowed = YES;
    [engine setValue:engine.panelStub forKey:@"dimming"];
    [engine setValue:@{@"floor": @90, @"original": [engine snapshot:nil]} forKey:@"state"];
    return engine;
}

static void runFor(TestEngine *engine, double seconds) {
    for (NSUInteger i = 0; i < (NSUInteger)lround(seconds * 5.0); i++) {
        [engine tick:nil];
        engine.clock += 0.2;
        engine.idle += 0.2;
    }
}

static void testStaleAwakeStep(NSString *directory, BOOL respondsToWake) {
    TestEngine *engine = fixture(directory);
    engine.respondsToWake = respondsToWake;
    engine.panelStub.power = 0;
    engine.panelStub.nits = 12;
    runFor(engine, 10);
    assert(engine.wakeRequests > 0 && engine.wakeRequests <= 3);
    assert(engine.highestCommand <= (91.0 - 12) / 345);
    if (respondsToWake) {
        assert(engine.panelStub.power == 1 && engine.panelStub.nits >= 90);
    } else {
        assert(engine.wakeRequests > 1 && engine.panelStub.power == 0);
    }
}

static void testIdleThenFreshInput(NSString *directory) {
    TestEngine *engine = fixture(directory);
    engine.respondsToWake = YES;
    engine.idle = 50;
    runFor(engine, 2);
    assert(engine.panelStub.step == 4 && engine.panelStub.offRequests == 1);
    engine.panelStub.step = 2; // Firmware actually relights in the native dim step.
    engine.panelStub.power = 1;
    engine.panelStub.nits = 14;
    engine.idle = 60;
    runFor(engine, 2);
    assert(engine.panelStub.step == 4 && engine.wakeRequests == 0);
    assert(engine.panelStub.offRequests == 2);
    engine.panelStub.step = 1; // Logical state changed before physical power.
    engine.idle = 0.1;
    runFor(engine, 4);
    assert(engine.panelStub.power == 1 && engine.panelStub.nits >= 90);
}

static void testFailedCutoffFallsBack(NSString *directory, BOOL wakesNatively, BOOL ignoresCoefficient) {
    TestEngine *engine = fixture(directory);
    assert([engine saveFloor:180 error:nil]);
    engine.panelStub.step = 0; // Some systems report step 0 for a lit panel.
    engine.idle = 50;
    runFor(engine, 2);
    assert(engine.panelStub.offRequests == 1);

    engine.idle = 0.1;
    runFor(engine, 25);
    assert(engine.directSleepSuspended && engine.wakeRequests == 3);
    assert(engine.panelStub.power == 0 && engine.savedFloor == 180);

    // After a missed wake, either macOS recovers on its own or a later
    // independent input allows a bounded wake attempt to succeed.
    engine.respondsToWake = YES;
    if (wakesNatively) {
        engine.panelStub.power = 1;
        engine.panelStub.step = 1;
        engine.panelStub.nits = engine.panelStub.baseNits;
        runFor(engine, 2);
    }
    engine.idle = 0.1;
    runFor(engine, 3);
    assert(engine.panelStub.power == 1 && engine.wakeRequests == (wakesNatively ? 3U : 4U));
    assert(engine.directSleepSuspended);

    engine.idle = 50;
    runFor(engine, 2);
    engine.panelStub.step = 2;
    engine.panelStub.factor = 0.15;
    engine.panelStub.nits = 27;
    engine.panelStub.ignoreCoefficient = ignoresCoefficient;
    engine.idle = 60;
    runFor(engine, 5);
    assert(engine.panelStub.power == 1 && engine.panelStub.nits >= 180);
    assert(engine.panelStub.offRequests == 1 && engine.savedFloor == 180);

    // Let macOS complete a full physical sleep/wake cycle on its own.
    NSUInteger wakes = engine.wakeRequests;
    engine.panelStub.step = 4;
    engine.panelStub.power = 0;
    engine.panelStub.nits = 12;
    runFor(engine, 4);
    assert(engine.panelStub.power == 0 && engine.wakeRequests == wakes);
    engine.panelStub.step = 1;
    engine.panelStub.power = 1;
    engine.panelStub.nits = engine.panelStub.baseNits;
    engine.idle = 0.1;
    runFor(engine, 2);
    assert(!engine.directSleepSuspended && engine.savedFloor == 180);
}

static void testNoUnwantedRecovery(NSString *directory) {
    TestEngine *engine = fixture(directory);
    engine.panelStub.power = 0;
    engine.panelStub.nits = 12;
    engine.wakeAllowed = NO; // A closed lid or sleeping display.
    runFor(engine, 5);
    assert(engine.wakeRequests == 0 && engine.highestCommand <= engine.limit);

    engine = fixture(directory);
    engine.panelStub.power = -1; // No readable power state.
    engine.panelStub.nits = 12;
    runFor(engine, 5);
    assert(engine.highestCommand <= (91.0 - 12) / 345);

    engine = fixture(directory);
    assert([engine previewNits:12 error:nil]);
    runFor(engine, 5);
    assert(engine.panelStub.power == 1 && engine.panelStub.nits == 12);
    assert(engine.wakeRequests == 0 && engine.savedFloor == 90);
    assert([engine cancelPreview:nil]);
    assert(engine.panelStub.nits >= 90);
}

static TestEngine *protectedPanel(NSString *directory) {
    TestEngine *engine = fixture(directory);
    engine.respondsToWake = YES;
    assert([engine saveFloor:180 error:nil]);
    runFor(engine, 1);
    assert(engine.panelStub.nits >= 180 && engine.savedFloor == 180);
    assert(engine.panelStub.power == 1 && engine.wakeRequests == 0);
    return engine;
}

// Hold the CoreBrightness minimum AND setpoint at the saved floor; only the
// downstream driver readback changes, just as it can during native idle dimming.
static void testPoweredIdleBelowFloor(NSString *directory) {
    for (NSNumber *reportedStep in @[@1, @0, @2, @3, @4]) {
        TestEngine *engine = protectedPanel(directory);
        double before = engine.level;
        engine.idle = 10;
        engine.panelStub.step = reportedStep.integerValue;
        engine.panelStub.factor = 0.15;
        engine.panelStub.nits = 27;
        runFor(engine, 3);
        assert(engine.panelStub.power == 0 && engine.panelStub.offRequests == 1);
        assert(engine.wakeRequests == 0 && engine.level == before);

        runFor(engine, 40);
        assert(engine.panelStub.offRequests == 1 && engine.wakeRequests == 0);
        engine.idle = 0.05; // The next actual interaction should restore the panel.
        runFor(engine, 3);
        assert(engine.panelStub.power == 1 && engine.panelStub.nits >= 180);
        assert(engine.savedFloor == 180 && engine.highestCommand == before);
    }
}

static void testLowReadbackWhileActive(NSString *directory) {
    TestEngine *engine = protectedPanel(directory);
    double before = engine.level;
    engine.panelStub.factor = 0.15;
    engine.panelStub.nits = 27;
    for (NSUInteger i = 0; i < 20; i++) {
        engine.idle = 0.05; // Sustained input must keep the display available.
        runFor(engine, 0.2);
    }
    assert(engine.panelStub.offRequests == 0 && engine.panelStub.power == 1);
    assert(engine.panelStub.nits >= 180 && engine.highestCommand == before);
}

static void testUnconfirmedRepairs(NSString *directory) {
    TestEngine *engine = protectedPanel(directory);
    engine.panelStub.factor = 0.15;
    engine.panelStub.nits = 27;
    engine.panelStub.ignoreCoefficient = engine.panelStub.ignoreNormal = YES;
    BOOL reportedFailure = NO;
    for (NSUInteger i = 0; i < 300; i++) {
        engine.idle = 0.1;
        NSError *error = nil;
        if (![engine tick:&error] && error) reportedFailure = YES;
        engine.clock += 0.2;
    }
    assert(reportedFailure && engine.panelStub.nits == 27);
    assert(engine.panelStub.coefficientRequests > 0 && engine.panelStub.normalRequests > 0);
    assert(engine.panelStub.coefficientRequests + engine.panelStub.normalRequests < 40);
    assert(engine.panelStub.offRequests == 0 && engine.savedFloor == 180);
    engine.panelStub.ignoreCoefficient = engine.panelStub.ignoreNormal = NO;
    for (NSUInteger i = 0; i < 300; i++) {
        engine.idle = 0.1;
        runFor(engine, 0.2);
    }
    assert(engine.panelStub.nits >= 180 && engine.panelStub.power == 1);
}

static void testIgnoredOffAcknowledgment(NSString *directory) {
    TestEngine *engine = protectedPanel(directory);
    engine.idle = 55;
    engine.panelStub.nits = 27;
    engine.panelStub.ignoreOff = YES;
    runFor(engine, 10);
    assert(engine.panelStub.offRequests > 0 && engine.panelStub.offRequests < 10);
    assert(engine.wakeRequests == 0);

    // Firmware begins accepting the same direct-off command again.
    engine.panelStub.ignoreOff = NO;
    runFor(engine, 60);
    assert(engine.wakeRequests == 0);
    assert(engine.panelStub.power == 0 || engine.panelStub.nits >= 180);
}

static void testShortNativeTimeout(NSString *directory) {
    TestEngine *engine = protectedPanel(directory);
    engine.nativeIdleDimSeconds = 15;
    // The panel and driver are still bright. Beat the configured native fade.
    runFor(engine, 14);
    assert(engine.panelStub.offRequests == 1 && engine.panelStub.power == 0);
    assert(engine.wakeRequests == 0);
}

static void testPoweredLowDuringPreviewOrUnavailable(NSString *directory) {
    TestEngine *engine = protectedPanel(directory);
    assert([engine previewNits:27 error:nil]);
    engine.idle = 10;
    runFor(engine, 3);
    assert(engine.panelStub.nits == 27 && engine.panelStub.offRequests == 0);
    assert([engine cancelPreview:nil] && engine.panelStub.nits >= 180);

    engine.wakeAllowed = NO;
    engine.panelStub.nits = 27;
    engine.idle = 10;
    runFor(engine, 4);
    assert(engine.wakeRequests == 0 && engine.panelStub.offRequests == 0);
}

int main(int argc, char **argv) { @autoreleasepool {
    assert(argc == 2);
    NSString *directory = @(argv[1]);
    testPoweredIdleBelowFloor(directory);
    testLowReadbackWhileActive(directory);
    testIgnoredOffAcknowledgment(directory);
    testUnconfirmedRepairs(directory);
    testPoweredLowDuringPreviewOrUnavailable(directory);
    testShortNativeTimeout(directory);
    testStaleAwakeStep(directory, YES);
    testStaleAwakeStep(directory, NO);
    testIdleThenFreshInput(directory);
    testFailedCutoffFallsBack(directory, NO, NO);
    testFailedCutoffFallsBack(directory, YES, NO);
    testFailedCutoffFallsBack(directory, YES, YES);
    testNoUnwantedRecovery(directory);
    puts("Touch Bar sleep and wake regressions passed.");
    return 0;
} }
