// Run on macOS using Tests/run.sh. Device reads, writes, idle time and wake
// eligibility are simulated. No real DFR or CoreBrightness client is created.
#import "../Sources/TBEngine.h"
#import <assert.h>
#import <math.h>

@interface FakePanel : NSObject
@property long long step;
@property NSInteger power, nits;
@property NSUInteger offRequests;
@end

@implementation FakePanel
- (long long)getDimmingStep { return self.step; }
- (BOOL)dimToStep:(long long)step withPeriod:(float)period {
    assert(period == 0.0f);
    self.step = step;
    if (step == 4) {
        self.power = 0;
        self.nits = 12;
        self.offRequests++;
    }
    return YES;
}
@end

@interface TestEngine : TBEngine
@property (nonatomic, strong) FakePanel *panelStub;
@property (nonatomic) double clock, idle, level, limit, highestCommand;
@property (nonatomic) BOOL wakeAllowed, respondsToWake;
@property (nonatomic) NSUInteger wakeRequests;
@property (nonatomic) double previousWakeTime;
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
    if (self.panelStub.power == 1) self.panelStub.nits = lround(12 + 345 * level);
    return YES;
}
@end

static TestEngine *fixture(NSString *directory) {
    TestEngine *engine = [[TestEngine alloc] initWithStateDirectory:directory];
    engine.panelStub = [FakePanel new];
    engine.panelStub.step = 1;
    engine.panelStub.power = 1;
    engine.panelStub.nits = 90;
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
    engine.panelStub.step = 2; // Native dimming can be reasserted after direct sleep.
    engine.idle = 60;
    runFor(engine, 2);
    assert(engine.panelStub.step == 4 && engine.wakeRequests == 0);
    assert(engine.panelStub.offRequests == 2);
    engine.panelStub.step = 1; // Logical state changed before physical power.
    engine.idle = 0.1;
    runFor(engine, 4);
    assert(engine.panelStub.power == 1 && engine.panelStub.nits >= 90);
}

static void testFailedCutoffFallsBack(NSString *directory) {
    TestEngine *engine = fixture(directory);
    engine.panelStub.step = 0; // Some systems report step 0 for a lit panel.
    engine.idle = 50;
    runFor(engine, 2);
    assert(engine.panelStub.offRequests == 1);

    engine.idle = 0.1;
    runFor(engine, 25);
    assert(engine.directSleepSuspended && engine.wakeRequests == 3);
    assert(engine.panelStub.power == 0 && engine.savedFloor == 90);

    // Hardware becomes responsive later; a distinct input can recover it.
    engine.respondsToWake = YES;
    engine.idle = 0.1;
    runFor(engine, 3);
    assert(engine.panelStub.power == 1 && engine.wakeRequests == 4);

    engine.idle = 50;
    runFor(engine, 2);
    engine.panelStub.step = 2;
    engine.idle = 60;
    runFor(engine, 2);
    assert(engine.panelStub.offRequests == 1 && engine.savedFloor == 90);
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

int main(int argc, char **argv) { @autoreleasepool {
    assert(argc == 2);
    NSString *directory = @(argv[1]);
    testStaleAwakeStep(directory, YES);
    testStaleAwakeStep(directory, NO);
    testIdleThenFreshInput(directory);
    testFailedCutoffFallsBack(directory);
    testNoUnwantedRecovery(directory);
    puts("Touch Bar sleep and wake regressions passed.");
    return 0;
} }
