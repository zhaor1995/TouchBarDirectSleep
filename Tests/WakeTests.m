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
@property BOOL supportsBlackHold, rejectOff;
@end

@implementation FakePanel
- (long long)getDimmingStep { return self.step; }
- (BOOL)dimToStep:(long long)step withPeriod:(float)period andCoefficient:(float)factor {
    assert(period == 0 && factor >= 0 && factor <= 1);
    self.coefficientRequests++;
    if (self.power <= 0) {
        if (!self.supportsBlackHold || self.power < 0) return NO;
        assert((step == 1 || step == 2) && factor == 1);
    }
    if (self.ignoreCoefficient) return YES;
    self.power = 1;
    self.step = step;
    self.factor = factor;
    self.nits = lround(self.baseNits * factor);
    return YES;
}
- (BOOL)dimToStep:(long long)step withPeriod:(float)period {
    assert(period == 0.0f);
    if (step == 4) {
        self.offRequests++;
        if (self.rejectOff) return NO;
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
@property (nonatomic) BOOL wakeAllowed, respondsToWake, rendererBlank;
@property (nonatomic) NSUInteger wakeRequests;
@property (nonatomic) double previousWakeTime, nativeIdleDimSeconds;
@end

@implementation TestEngine
// Exercise Apple Silicon policy even when this suite runs on an Intel Mac.
- (id)newIntelBackend { return nil; }
- (double)uptime { return self.clock; }
- (double)idleSeconds { return self.idle; }
- (BOOL)canWakePanel { return self.wakeAllowed; }
- (BOOL)blackHoldSupported { return self.panelStub.supportsBlackHold; }
- (BOOL)rendererIdle { return self.rendererBlank; }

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

static TestEngine *blackHoldPanel(NSString *directory) {
    TestEngine *engine = protectedPanel(directory);
    engine.panelStub.supportsBlackHold = YES;
    assert(!engine.blackHoldEnabled);
    assert([engine setBlackHoldEnabled:YES error:nil] && engine.blackHoldEnabled);
    runFor(engine, 1);
    return engine;
}

static void nativeOff(TestEngine *engine) {
    engine.idle = 76;
    engine.rendererBlank = YES;
    engine.panelStub.step = 4;
    engine.panelStub.power = 0;
    engine.panelStub.nits = 12;
}

static void testBlackHoldCycle(NSString *directory) {
    TestEngine *engine = blackHoldPanel(directory);
    FakePanel *panel = engine.panelStub;
    double level = engine.level;
    engine.idle = 50;
    runFor(engine, 10);
    assert(engine.watchingIdleTransition);
    assert(panel.power == 1 && panel.offRequests == 0);
    for (long long step = 2; step <= 3; ++step) {
        panel.step = step;
        panel.factor = 0.15;
        panel.nits = 27;
        runFor(engine, 3);
        assert(panel.power == 1 && panel.factor == 1 && panel.nits >= 180);
    }

    // The renderer has stopped drawing icons. Later the physical drive
    // also powers down. The app should fix this only once per transition.
    nativeOff(engine);
    runFor(engine, 4);
    assert(!engine.watchingIdleTransition);
    assert(panel.power == 1 && (panel.step == 1 || panel.step == 2));
    assert(panel.nits >= 180 && panel.factor == 1 && panel.offRequests == 0);
    NSUInteger writes = panel.coefficientRequests + panel.normalRequests;
    runFor(engine, 30 * 60);
    assert(panel.coefficientRequests + panel.normalRequests == writes);
    assert(panel.offRequests == 0 && panel.power == 1 && panel.nits >= 180);
    assert(engine.wakeRequests == 0 && engine.highestCommand == level);

    engine.rendererBlank = NO;
    engine.idle = 0.05;
    runFor(engine, 2);
    assert(panel.step <= 1 && panel.power == 1 && panel.nits >= 180);
    assert(engine.savedFloor == 180 && engine.level == level);
    assert([engine setBlackHoldEnabled:NO error:nil] && !engine.blackHoldEnabled);
    engine.idle = 50;
    runFor(engine, 2);
    assert(panel.step == 4 && panel.power == 0 && panel.offRequests == 1);
}

static void testBlackHoldGuards(NSString *directory) {
    TestEngine *engine = fixture(directory);
    assert(![engine setBlackHoldEnabled:YES error:nil] && !engine.blackHoldEnabled);
    engine.panelStub.supportsBlackHold = YES;
    [engine setValue:@{} forKey:@"state"];
    assert(![engine setBlackHoldEnabled:YES error:nil] && !engine.blackHoldEnabled);

    engine = blackHoldPanel(directory);
    assert([engine previewNits:27 error:nil]);
    assert(![engine setBlackHoldEnabled:NO error:nil] && engine.blackHoldEnabled);
    assert([engine cancelPreview:nil]);
    nativeOff(engine);
    engine.rendererBlank = NO; // A step 4 report alone cannot confirm a black frame.
    runFor(engine, 5);
    assert(engine.panelStub.power == 0 && engine.panelStub.coefficientRequests == 0);
    engine.wakeAllowed = NO; // Locked session, closed lid or sleeping main display.
    engine.rendererBlank = YES;
    runFor(engine, 10);
    assert(engine.panelStub.power == 0 && engine.panelStub.coefficientRequests == 0);
    engine.panelStub.power = -1; // Power telemetry is missing.
    engine.wakeAllowed = YES;
    runFor(engine, 10);
    assert(engine.panelStub.coefficientRequests == 0);
    assert(engine.wakeRequests == 0 && engine.panelStub.offRequests == 0);
}

static void testBlackHoldRelease(NSString *directory) {
    for (NSNumber *quit in @[@NO, @YES]) {
        TestEngine *engine = blackHoldPanel(directory);
        nativeOff(engine);
        runFor(engine, 2);
        assert(engine.panelStub.step == 2 && engine.panelStub.power == 1);
        if (quit.boolValue) assert([engine restore:nil]);
        else assert([engine setBlackHoldEnabled:NO error:nil]);
        assert(engine.panelStub.step == 4 && engine.panelStub.power == 0);
        assert(engine.panelStub.offRequests == 1 && engine.wakeRequests == 0);

        // Quitting releases the hold without losing the user's preference.
        TestEngine *restarted = [[TestEngine alloc] initWithStateDirectory:directory];
        restarted.panelStub = [FakePanel new];
        restarted.panelStub.supportsBlackHold = YES;
        assert(restarted.savedFloor == 180 && restarted.blackHoldEnabled == quit.boolValue);
    }

    TestEngine *engine = blackHoldPanel(directory);
    nativeOff(engine);
    runFor(engine, 2);
    engine.rendererBlank = NO; // macOS resumed rendering before our next poll.
    assert([engine restore:nil]);
    assert(engine.panelStub.power == 1 && engine.panelStub.offRequests == 0);

    engine = blackHoldPanel(directory);
    nativeOff(engine);
    runFor(engine, 2);
    engine.panelStub.rejectOff = YES;
    NSError *error = nil;
    assert(![engine restore:&error] && error);
    assert(engine.panelStub.offRequests == 1 && engine.panelStub.nits == 90);
    assert(engine.savedFloor == 180);
}

static void testBlackHoldBoundaries(NSString *directory) {
    TestEngine *engine = blackHoldPanel(directory);
    nativeOff(engine);
    runFor(engine, 2);
    assert(engine.panelStub.step == 2 && engine.panelStub.coefficientRequests == 1);
    engine.wakeAllowed = NO;
    runFor(engine, 3);
    engine.panelStub.step = 0; // A restarted service, with no new input.
    engine.panelStub.power = 0;
    engine.panelStub.nits = 12;
    engine.wakeAllowed = YES;
    runFor(engine, 5);
    assert(engine.panelStub.coefficientRequests == 2 && engine.wakeRequests == 0);
    assert(engine.panelStub.power==1 && engine.panelStub.nits>=engine.savedFloor);
    engine.panelStub.step=0;
    engine.panelStub.power=0;
    engine.panelStub.nits=12;
    engine.rendererBlank = NO;
    engine.respondsToWake = NO;
    engine.idle = 0.01; // A single user input is enough to allow all three wake retries.
    runFor(engine, 7);
    assert(engine.wakeRequests == 3 && engine.panelStub.power == 0);
}

static void testUpgradeWhileOff(NSString *directory) {
    TestEngine *engine=fixture(directory);
    [engine setValue:@{@"floor":@180} forKey:@"state"];
    engine.level=(117.0-12)/345;
    engine.limit=0;
    nativeOff(engine);
    engine.wakeAllowed=NO;
    runFor(engine,2);
    assert(!engine.limit && engine.panelStub.power==0);
    engine.wakeAllowed=YES;
    runFor(engine,2);
    assert(engine.configuredMinimumNits.integerValue==180 && engine.panelStub.baseNits==180);
    assert(engine.panelStub.power==0 && engine.panelStub.nits==12 && !engine.wakeRequests);
    assert(engine.panelStub.coefficientRequests==0 && !engine.panelStub.offRequests);
    engine.idle=0.05;
    engine.rendererBlank=NO;
    engine.respondsToWake=YES;
    runFor(engine,2);
    assert(engine.panelStub.power==1 && engine.panelStub.nits>=180);
    assert([engine restore:nil] && engine.panelStub.baseNits==117 && engine.limit==0);
}

static void testStaleIdlePower(NSString *directory) {
    TestEngine *engine=blackHoldPanel(directory);
    nativeOff(engine);
    engine.panelStub.step=0;
    engine.panelStub.ignoreCoefficient=YES;
    runFor(engine,10);
    assert(engine.panelStub.coefficientRequests==3 && !engine.wakeRequests);
    // A whole night of short remote interactions must not reset the budget
    // or cause an unpowered panel to be reported as successfully protected.
    for (unsigned i=0; i<120; ++i) {
        engine.idle=0.1;
        runFor(engine,30);
        NSError *error=nil;
        assert(![engine tick:&error] && error);
    }
    assert(engine.panelStub.coefficientRequests==3 && !engine.wakeRequests);
    engine.rendererBlank=NO;
    engine.respondsToWake=YES;
    engine.idle=0.1;
    runFor(engine,2);
    assert(engine.panelStub.power==1 && engine.panelStub.nits>=engine.savedFloor);
}

static void testPreemptiveCompensation(NSString *directory) {
    TestEngine *engine=blackHoldPanel(directory);
    engine.idle=60;
    engine.panelStub.step=2;
    engine.panelStub.factor=0.15;
    // The driver still reports the last bright sample at the start of a fade.
    engine.panelStub.nits=180;
    runFor(engine,0.2);
    assert(engine.panelStub.coefficientRequests==1 && engine.panelStub.factor==1);
    runFor(engine,10);
    assert(engine.panelStub.coefficientRequests==1 && engine.panelStub.nits>=180);
}

static void testExpiredPreview(NSString *directory) {
    TestEngine *engine=protectedPanel(directory);
    assert([engine previewNits:27 error:nil]);
    runFor(engine,32);
    assert(!engine.previewing && engine.panelStub.nits>=180);
    assert([engine previewNits:27 error:nil]);
    [engine suspendForSleep];
    assert(!engine.previewing && engine.panelStub.nits==27);
    engine.idle=0;
    runFor(engine,2);
    assert(engine.panelStub.nits>=180);
}

static void testBlackHoldIgnored(NSString *directory) {
    TestEngine *engine = blackHoldPanel(directory);
    double level = engine.level;
    nativeOff(engine);
    engine.panelStub.ignoreCoefficient = YES;
    engine.panelStub.ignoreNormal = YES;
    engine.respondsToWake = NO;
    runFor(engine, 60);
    // Acknowledgement without a change in readback must not result in a
    // write on every tick or increase the underlying brightness setpoint.
    assert(engine.panelStub.coefficientRequests == 3 && engine.wakeRequests == 0);
    assert(engine.panelStub.power == 0 && engine.panelStub.offRequests == 0);
    assert(engine.highestCommand == level && engine.savedFloor == 180);

    engine.panelStub.ignoreCoefficient = engine.panelStub.ignoreNormal = NO;
    runFor(engine, 30);
    assert(engine.panelStub.coefficientRequests == 3 && engine.panelStub.power == 0);
    engine.respondsToWake = YES;
    engine.rendererBlank = NO;
    engine.idle = 0.05;
    runFor(engine, 2);
    assert(engine.panelStub.power == 1 && engine.panelStub.nits >= 180);
    nativeOff(engine);
    runFor(engine, 4);
    assert(engine.panelStub.coefficientRequests == 4 && engine.panelStub.power == 1);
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
    testBlackHoldCycle(directory);
    testBlackHoldGuards(directory);
    testBlackHoldRelease(directory);
    testBlackHoldBoundaries(directory);
    testBlackHoldIgnored(directory);
    testStaleIdlePower(directory);
    testUpgradeWhileOff(directory);
    testPreemptiveCompensation(directory);
    testExpiredPreview(directory);
    puts("Touch Bar sleep and wake regressions passed.");
    return 0;
} }
