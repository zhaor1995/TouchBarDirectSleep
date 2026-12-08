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
- (BOOL)canWakePanel { return !self.screenUnavailable; }
- (BOOL)intelSessionAllowsCorrection { return !self.inactiveOrLocked; }
- (double)uptime { return self.clock; }
- (BOOL)leaveIntelDimStep:(NSError **)error {
    (void)error;
    assert(!self.screenUnavailable && !self.inactiveOrLocked && !self.previewing && self.savedFloor>0);
    assert(self.device.nativeStep!=4 && self.systemStep!=4);
    self.dimCorrections++;
    if (self.correctionWorks) {
        self.systemStep=1;
        self.device.nativeStep=1;
        self.device.factor=1000;
    }
    return YES; // Acknowledgement alone does not prove the device left dim.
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

static void testDimReadback(NSString *directory, NSInteger hid, NSInteger system) {
    IdleEngine *e=fixture(directory,YES);
    e.device.nativeStep=hid;
    e.systemStep=system;
    [e sample];
    assert(e.dimCorrections==1 && e.device.level==100000 && !e.device.writes);
    // The next awake observation has a separate, genuine below-floor setpoint.
    e.device.level=55000;
    [e sample];
    assert(e.device.level==60000 && e.device.writes==1 && e.dimCorrections==1);
}

static void testOffAndGuards(NSString *directory) {
    for (NSArray *pair in @[@[@4,@2], @[@2,@4], @[@4,@4]]) {
        IdleEngine *e=fixture(directory,YES);
        e.device.nativeStep=[pair[0] integerValue];
        e.systemStep=[pair[1] integerValue];
        [e sample];
        assert(!e.dimCorrections && !e.device.writes);
    }

    IdleEngine *e=fixture(directory,NO);
    e.device.nativeStep=e.systemStep=2;
    [e sample];
    assert(!e.dimCorrections && !e.device.writes);

    e=fixture(directory,YES);
    e.device.nativeStep=e.systemStep=3;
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
    [e sample];
    assert(!e.dimCorrections && e.device.writes==writes);

    e=fixture(directory,YES);
    e.device.nativeStep=e.systemStep=2;
    e.device.turnOffOnRead=2; // Native off wins between detection and correction.
    [e sample];
    assert(e.device.nativeStep==4 && !e.dimCorrections && !e.device.writes);
}

static void testResidualFactor(NSString *directory) {
    IdleEngine *e=fixture(directory,YES);
    e.device.factor=150;
    [e sample];
    assert(e.dimCorrections==1 && e.device.factor==1000 && !e.device.writes);

    for (NSArray *row in @[@[@1,@1,@0], @[@1,@1,@(-1)], @[@1,@1,@1000], @[@1,@1,@900],
                           @[@(-1),@1,@150], @[@1,@(-1),@150], @[@4,@1,@150]]) {
        e=fixture(directory,YES);
        e.device.nativeStep=[row[0] integerValue];
        e.systemStep=[row[1] integerValue];
        e.device.factor=[row[2] integerValue];
        [e sample];
        assert(!e.dimCorrections && !e.device.writes);
    }
}

static void testBoundedRetries(NSString *directory) {
    IdleEngine *e=fixture(directory,YES);
    e.correctionWorks=NO;
    e.device.nativeStep=e.systemStep=2;
    for (int i=0; i<15; i++) [e sample];
    assert(e.dimCorrections==3 && !e.device.writes);
    e.device.nativeStep=e.systemStep=1;
    [e sample];
    [e sample]; // A later independent dim transition may be corrected.
    e.correctionWorks=YES;
    e.device.nativeStep=e.systemStep=2;
    [e sample];
    assert(e.dimCorrections==4 && e.device.nativeStep==1 && !e.device.writes);
}

int main(int argc, char **argv) { @autoreleasepool {
    assert(argc==2);
    NSString *directory=@(argv[1]);
    testDimReadback(directory,2,1);
    testDimReadback(directory,1,3);
    testDimReadback(directory,3,2);
    testOffAndGuards(directory);
    testResidualFactor(directory);
    testBoundedRetries(directory);
    puts("Intel dim-stage floor and native sleep regressions passed.");
    return 0;
} }
