// Exercises the production calibration and durable recovery logic with an
// in-memory T2 Backlight. Neither HID nor CoreBrightness is opened.
#import "../Sources/TBEngine.h"
#import "../Sources/TBIntelHID.h"
#import <assert.h>

@interface MockHID : TBIntelHID
@property(nonatomic) BOOL automaticMode;
@property(nonatomic) NSInteger step;
@property(nonatomic) uint32_t level;
@property(nonatomic) NSUInteger writes;
@property(nonatomic) BOOL rejectWrite;
@property(nonatomic) uint32_t readbackDeficit;
@property(nonatomic) uint32_t automaticLevel;
@end

@implementation MockHID
- (BOOL)refresh:(NSError **)error { (void)error; return YES; }
- (uint32_t)minimumMilliNits { return 11899; }
- (uint32_t)maximumMilliNits { return 357099; }
- (uint32_t)currentMilliNits { return self.level; }
- (NSInteger)powerStep { return self.step; }
- (NSInteger)attenuationPermille { return 1000; }
- (BOOL)isAutomatic { return self.automaticMode; }
- (BOOL)setManualMilliNits:(uint32_t)level error:(NSError **)error {
    (void)error;
    assert(self.step==1 && level>=self.minimumMilliNits && level<=self.maximumMilliNits);
    if (self.rejectWrite) return NO;
    self.writes++;
    self.level=level-self.readbackDeficit;
    self.automaticMode=NO;
    return YES;
}
- (BOOL)setAutomatic:(NSError **)error {
    (void)error;
    assert(self.step==1);
    if (self.rejectWrite) return NO;
    self.writes++;
    self.automaticMode=YES;
    if (self.automaticLevel) self.level=self.automaticLevel;
    return YES;
}
@end

@interface TestIntelEngine : TBEngine
@property(nonatomic,strong) MockHID *device;
@property(nonatomic) double clock;
@property(nonatomic) BOOL lidClosed;
@end
@implementation TestIntelEngine
- (TBIntelHID *)newIntelBackend {
    _device=[MockHID new];
    _device.level=75999;
    _device.automaticMode=YES;
    _device.step=1;
    return _device;
}
- (NSInteger)intelSystemDimmingStep { return self.device.step; }
- (BOOL)intelSessionAllowsCorrection { return YES; }
- (BOOL)leaveIntelDimStep:(NSError **)error { (void)error; return YES; }
- (BOOL)canWakePanel { return !self.lidClosed; }
- (double)uptime { return self.clock; }
@end

static void testActiveFloor(NSString *dir) {
    TestIntelEngine *e=[[TestIntelEngine alloc] initWithStateDirectory:dir];
    MockHID *hid=e.device;
    assert([e saveFloor:60 error:nil] && hid.level==75999 && hid.automaticMode && hid.writes==0);
    hid.level=135100; e.clock+=2;
    assert([e tick:nil] && hid.level==135100 && hid.automaticMode && hid.writes==0);

    // Displayed as 60 nits, but still below the reported flicker threshold.
    hid.readbackDeficit=1;
    hid.level=59999; e.clock+=2;
    assert([e tick:nil] && hid.level==60000 && !hid.automaticMode && hid.writes==2);
    e.clock+=2;
    assert([e tick:nil] && hid.writes==2);

    // A brighter independent setting survives a crash and restart.
    e=[[TestIntelEngine alloc] initWithStateDirectory:dir];
    hid=e.device; hid.level=151234; hid.automaticMode=NO;
    assert([e tick:nil] && hid.level==151234 && hid.writes==0);
    // An interrupted, unconfirmed preview recovers its own pre-edit level.
    assert([e previewNits:220 error:nil]);
    e=[[TestIntelEngine alloc] initWithStateDirectory:dir];
    hid=e.device; hid.level=220000; hid.automaticMode=NO;
    assert([e tick:nil] && hid.level==151234 && !hid.automaticMode && e.savedFloor==60);

    // Give native auto back its controller after a preview. Clamp only if
    // the automatic brightness actually falls below the selected floor.
    hid.level=90555; hid.automaticMode=YES; hid.automaticLevel=91234;
    assert([e previewNits:65 error:nil] && [e saveFloor:65 error:nil]);
    assert(hid.automaticMode && hid.level==91234 && e.savedFloor==65);
    hid.automaticLevel=70001;
    assert([e previewNits:22 error:nil] && [e cancelPreview:nil]);
    assert(hid.automaticMode && hid.level==70001 && e.savedFloor==65);
    hid.automaticLevel=50000;
    assert([e previewNits:70 error:nil] && [e saveFloor:70 error:nil]);
    assert(!hid.automaticMode && hid.level==70000 && e.savedFloor==70);
}

int main(int argc, char **argv) { @autoreleasepool {
    assert(argc==2);
    NSString *dir=@(argv[1]);
    NSString *file=[dir stringByAppendingPathComponent:@"BrightnessState.plist"];
    NSDictionary *armState=@{@"floor":@137,@"original":@{@"level":@0.23,@"automatic":@YES,@"minimum":@0}};
    assert([armState writeToFile:file atomically:YES]);
    TestIntelEngine *e=[[TestIntelEngine alloc] initWithStateDirectory:dir];
    MockHID *hid=e.device;
    assert(e.usesNativeIdle && e.savedFloor==0);
    assert([e refresh:nil] && e.minimumNits==12 && e.maximumNits==357);
    assert(e.panelPowerState==-1 && e.dimmingStep==1 && e.currentNits==76);
    assert(hid.writes==0);

    // First unconfirmed edit takes a durable snapshot. Cancel restores auto.
    assert([e previewNits:120 error:nil] && hid.level==120000 && !hid.automaticMode);
    assert([e cancelPreview:nil] && hid.automaticMode && !e.savedFloor);
    hid.level=75999;
    hid.automaticMode=NO;
    assert([e saveFloor:90 error:nil] && e.savedFloor==90 && hid.level==90000);
    NSDictionary *settings=[NSDictionary dictionaryWithContentsOfFile:file];
    assert([settings[@"floor"] isEqual:armState[@"floor"]]);
    assert([settings[@"original"] isEqual:armState[@"original"]]);
    assert([settings[@"intelHID"][@"floor"] integerValue]==90);

    assert([e previewNits:42 error:nil] && hid.level==42000);
    hid.step=4;
    NSUInteger writes=hid.writes;
    assert(![e saveFloor:42 error:nil] && ![e cancelPreview:nil]);
    assert(![e restore:nil] && hid.writes==writes);
    for (hid.step=2; hid.step<=4; hid.step++) {
        e.clock+=60;
        // This stub has no dim-step actuator and its base is only 42 nits.
        // An interrupted preview cannot be reported as protected until wake.
        BOOL ok=[e tick:nil];
        assert(ok==(hid.step==4) && e.dimmingStep==hid.step && hid.writes==writes);
        if (hid.step!=4) assert([e.intelDiagnostics[@"floorStatus"] isEqual:@"below"]);
        assert(![e previewNits:100 error:nil] && hid.writes==writes);
    }
    hid.step=1;
    e.clock+=60;
    assert([e tick:nil] && hid.level==90000);
    assert([e previewNits:130 error:nil] && [e saveFloor:130 error:nil]);
    hid.level=52000;
    hid.automaticMode=YES;
    e.clock+=2;
    assert([e tick:nil] && hid.level==130000 && !hid.automaticMode);

    e.lidClosed=YES;
    writes=hid.writes;
    assert(![e previewNits:42 error:nil] && ![e restore:nil] && hid.writes==writes);
    e.lidClosed=NO;
    // Readback failure retains the original manual brightness for a later retry.
    hid.rejectWrite=YES;
    assert(![e restore:nil]);
    hid.rejectWrite=NO;
    assert([e restore:nil] && !hid.automaticMode && hid.level==75999);
    // Quantized readback can be within two nits of a successful write but
    // below the selected floor. The engine makes one bounded correction.
    hid.readbackDeficit=1000;
    assert([e saveFloor:120 error:nil] && hid.level==120000);
    assert([e restore:nil]);
    // A near-maximum floor that the hardware cannot reproduce is never
    // recorded as successful; cancellation leaves the prior valid floor.
    assert(![e saveFloor:357 error:nil] && e.savedFloor==120);
    TestIntelEngine *restarted=[[TestIntelEngine alloc] initWithStateDirectory:dir];
    assert(restarted.savedFloor==120 && restarted.device.writes==0);
    testActiveFloor([dir stringByAppendingPathComponent:@"active-floor"]);
    puts("Intel calibration, native idle and restoration regressions passed.");
    return 0;
} }
