// Simulates a T2 Touch Bar whose HID brightness setpoint stays at 100 nits
// even as the system attenuates its output during idle dimming.
#import "../Sources/TBEngine.h"
#import "../Sources/TBIntelHID.h"
#import <assert.h>

@interface IdleHID : TBIntelHID
@property NSInteger nativeStep;
@property uint32_t level;
@property NSUInteger writes;
@property NSInteger turnOffOnRead;
@property BOOL turnOffAfterWrite;
@property NSInteger factor;
@end

@implementation IdleHID
- (BOOL)refresh:(NSError **)error {
    (void)error;
    if (self.turnOffOnRead > 0 && --self.turnOffOnRead == 0) self.nativeStep=4;
    return YES;
}
- (uint32_t)minimumMilliNits { return 12000; }
- (uint32_t)maximumMilliNits { return 357000; }
- (uint32_t)currentMilliNits { return self.level; }
- (NSInteger)powerStep { return self.nativeStep; }
- (NSInteger)attenuationPermille { return self.factor; }
- (BOOL)isAutomatic { return NO; }
- (BOOL)setManualMilliNits:(uint32_t)level error:(NSError **)error {
    (void)error;
    assert(self.nativeStep==1);
    if (level != self.level) self.writes++;
    self.level=level;
    if (self.turnOffAfterWrite) self.nativeStep=4;
    return YES;
}
@end

@interface IdleEngine : TBEngine
@property(nonatomic,strong) IdleHID *device;
@property NSInteger systemStep;
@property NSUInteger dimCorrections;
@property BOOL screenUnavailable;
@property BOOL inactiveOrLocked;
@property BOOL correctionWorks;
@property NSInteger requestedStep;
@property NSInteger requestedFactor;
@property double clock;
@end

@implementation IdleEngine
- (TBIntelHID *)newIntelBackend {
    _device=[IdleHID new];
    _device.nativeStep=1;
    _device.level=100000;
    _device.factor=1000;
    return _device;
}
- (NSInteger)intelSystemDimmingStep { return self.systemStep; }
- (BOOL)canSetIntelCoefficient { return YES; }
- (BOOL)canWakePanel { return !self.screenUnavailable; }
- (BOOL)intelSessionAllowsCorrection { return !self.inactiveOrLocked; }
- (double)uptime { return self.clock; }
- (double)idleSeconds { return self.clock; }
- (BOOL)setIntelStep:(NSInteger)step factor:(NSInteger)factor error:(NSError **)error {
    (void)error;
    assert(!self.screenUnavailable && !self.inactiveOrLocked);
    assert(self.device.nativeStep>0 && self.device.nativeStep<4 && self.systemStep>0 && self.systemStep<4);
    assert(step>=1 && step<=3 && factor>0 && factor<=1000);
    self.requestedStep=step;
    self.requestedFactor=factor;
    self.dimCorrections++;
    if (self.correctionWorks) {
        self.systemStep=self.device.nativeStep=step;
        self.device.factor=factor;
    }
    return YES; // An acknowledgement without changed readback is deliberately possible.
}
- (void)sample {
    self.clock+=5;
    [self tick:nil];
}
@end

static IdleEngine *fixture(NSString *directory, BOOL save) {
    NSString *path=[directory stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    IdleEngine *e=[[IdleEngine alloc] initWithStateDirectory:path];
    e.systemStep=1;
    e.clock=100;
    e.correctionWorks=YES;
    if (save) assert([e saveFloor:60 error:nil]);
    assert(e.device.level==100000 && e.device.writes==0);
    return e;
}

static void testEffectiveFloor(NSString *directory) {
    IdleEngine *e=fixture(directory,YES);
    e.device.nativeStep=e.systemStep=2;
    e.device.factor=700; // 100 × 0.7 = 70, safely above the selected 60.
    [e sample];
    assert(!e.dimCorrections && !e.device.writes && e.device.nativeStep==2);
    assert([e.intelDiagnostics[@"estimatedMilliNits"] intValue]==70000);
    e.device.level=99999;
    e.device.factor=600; // 59.9994 nits is below 60 despite rounding to 60 in a UI.
    [e sample];
    assert(e.dimCorrections==1 && e.requestedStep==2 && e.requestedFactor==601 && !e.device.writes);
    [e sample];
    assert(e.dimCorrections==1 && [e.intelDiagnostics[@"floorStatus"] isEqual:@"verified"]);
    // Native wake and a later independent drop in the base.
    e.device.nativeStep=e.systemStep=1;
    e.device.factor=1000;
    e.device.level=55000;
    [e sample];
    assert(e.device.level==60000 && e.device.writes==1 && e.dimCorrections==1);
}

static void testFallback(NSString *directory) {
    for (NSArray *pair in @[@[@2,@1], @[@1,@3], @[@3,@2]]) {
        IdleEngine *e=fixture(directory,YES);
        e.device.nativeStep=[pair[0] integerValue];
        e.systemStep=[pair[1] integerValue];
        e.device.factor=200;
        [e sample];
        assert(e.dimCorrections==1 && e.requestedStep==1 && e.requestedFactor==1000);
        assert(!e.device.writes && e.device.level==100000);
    }
    IdleEngine *e=fixture(directory,YES);
    e.device.nativeStep=e.systemStep=3;
    e.device.factor=400;
    e.device.level=50000; // No fraction of this base can reach the floor.
    [e sample];
    assert(e.dimCorrections==1 && e.requestedStep==1 && e.requestedFactor==1000);
    assert(e.device.level==60000 && e.device.writes==1);
}

static void testOffAndGuards(NSString *directory) {
    for (NSArray *row in @[@[@4,@2,@100], @[@2,@4,@100], @[@4,@4,@0], @[@2,@(-2),@100],
                           @[@(-1),@1,@200], @[@1,@1,@0], @[@3,@3,@(-1)]]) {
        IdleEngine *e=fixture(directory,YES);
        e.device.nativeStep=[row[0] integerValue];
        e.systemStep=[row[1] integerValue];
        e.device.factor=[row[2] integerValue];
        e.device.level=50000;
        [e sample];
        assert(!e.dimCorrections && !e.device.writes && !e.intelDiagnostics[@"estimatedMilliNits"]);
    }
    IdleEngine *e=fixture(directory,NO);
    e.device.nativeStep=e.systemStep=2;
    e.device.factor=200;
    [e sample];
    assert(!e.dimCorrections && !e.device.writes);
    e=fixture(directory,YES);
    e.device.nativeStep=e.systemStep=3;
    e.device.factor=100;
    e.screenUnavailable=YES;
    [e sample];
    e.screenUnavailable=NO;
    e.inactiveOrLocked=YES;
    [e sample];
    assert(!e.dimCorrections && !e.device.writes);
    e=fixture(directory,YES);
    assert([e previewNits:80 error:nil]);
    NSUInteger writes=e.device.writes;
    e.device.nativeStep=e.systemStep=2;
    e.device.factor=100;
    [e sample];
    assert(!e.previewing && e.dimCorrections==1 && e.device.writes==writes);
    assert([e.intelDiagnostics[@"floorStatus"] isEqual:@"verified"]);
    for (NSInteger turnOff=2; turnOff<=3; turnOff++) {
        e=fixture(directory,YES);
        e.device.nativeStep=e.systemStep=2;
        e.device.factor=100;
        e.device.turnOffOnRead=turnOff; // Transition during detection or pre-write verification.
        [e sample];
        assert(e.device.nativeStep==4 && !e.dimCorrections && !e.device.writes);
    }
}

static void testCandidateAndRelease(NSString *directory) {
    IdleEngine *e=fixture(directory,YES);
    e.device.factor=400;
    assert(![e previewNits:200 error:nil] && !e.device.writes); // Unreachable at 0.4 × max.
    assert([e previewNits:80 error:nil] && e.device.level==200000 && e.device.factor==400);
    assert([e.intelDiagnostics[@"estimatedMilliNits"] intValue]==80000);
    assert([e saveFloor:75 error:nil] && e.device.factor==750 && e.requestedStep==1);
    assert(e.savedFloor==75 && [e.intelDiagnostics[@"estimatedMilliNits"] intValue]==75000);
    assert([e saveFloor:60 error:nil] && e.device.factor==600 && e.savedFloor==60);
    assert([e restore:nil] && e.device.factor==400);
    e=fixture(directory,YES);
    e.device.factor=400;
    e.correctionWorks=NO;
    assert(![e saveFloor:75 error:nil] && e.savedFloor==60);
    e=fixture(directory,YES);
    e.device.factor=400;
    [e sample];
    assert(e.device.factor==600);
    e.device.factor=900; // System independently reclaimed the coefficient.
    assert([e restore:nil] && e.device.factor==900 && e.dimCorrections==1);
}

static void testCalibrationRace(NSString *directory) {
    for (NSNumber *preview in @[@YES,@NO]) {
        IdleEngine *e=fixture(directory,YES);
        e.device.turnOffAfterWrite=YES;
        BOOL ok=preview.boolValue ? [e previewNits:120 error:nil] : [e saveFloor:120 error:nil];
        assert(!ok && e.savedFloor==60 && e.device.writes==1 && !e.dimCorrections);
        assert(e.device.nativeStep==4);
    }
}

static void testBoundedRetries(NSString *directory) {
    IdleEngine *e=fixture(directory,YES);
    e.correctionWorks=NO;
    e.device.nativeStep=e.systemStep=2;
    e.device.factor=200;
    e.clock=101;
    assert(![e tick:nil] && e.requestedStep==2 && e.dimCorrections==1);
    assert([e.intelDiagnostics[@"floorStatus"] isEqual:@"below"]);
    e.clock+=0.5;
    assert(![e tick:nil] && e.dimCorrections==1);
    e.clock+=0.5;
    assert(![e tick:nil] && e.requestedStep==1 && e.dimCorrections==2);
    for (int i=0; i<90; i++) { e.clock+=0.5; [e tick:nil]; }
    assert(e.dimCorrections>=5 && e.dimCorrections<=6 && !e.device.writes);
    e.correctionWorks=YES;
    e.clock+=31;
    assert([e tick:nil] && e.device.factor==1000 && e.device.nativeStep==1);
    assert([e.intelDiagnostics[@"floorStatus"] isEqual:@"verified"]);
}

int main(int argc, char **argv) { @autoreleasepool {
    assert(argc==2);
    NSString *directory=@(argv[1]);
    testEffectiveFloor(directory);
    testFallback(directory);
    testOffAndGuards(directory);
    testCandidateAndRelease(directory);
    testBoundedRetries(directory);
    testCalibrationRace(directory);
    puts("Intel effective floor, guarded readback, restoration and retry regressions passed.");
    return 0;
} }
