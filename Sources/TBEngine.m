#import "TBEngine.h"
#import "TBIntelHID.h"
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>
#import <dlfcn.h>
#import <math.h>
#import <objc/runtime.h>
#import <sys/sysctl.h>

@interface NSObject (TBHardware)
- (int)getDFRDisplayID;
- (void)flushPropertyCache;
- (NSArray *)copyKeyboardBacklightIDs;
- (BOOL)isKeyboardBuiltIn:(unsigned long long)keyboard;
- (double)idleDimTimeForKeyboard:(unsigned long long)keyboard;
- (BOOL)dimToStep:(long long)step withPeriod:(float)period andCoefficient:(float)coefficient;
- (long long)getDimmingStep;
- (BOOL)dimToStep:(long long)step withPeriod:(float)period;
- (id)copyPropertyForKey:(id)key;
- (id)copyPropertyForKey:(id)key andDisplay:(unsigned long long)display;
- (BOOL)setProperty:(id)value withKey:(id)key andDisplay:(unsigned long long)display;
@end

static BOOL fail(NSError **error, NSString *reason) {
    if (error) *error = [NSError errorWithDomain:@"TouchBarDirectSleep" code:1 userInfo:@{NSLocalizedDescriptionKey:reason}];
    return NO;
}
static BOOL intelNotReady(NSError **error, NSString *reason) {
    if (error) *error = [NSError errorWithDomain:@"TouchBarDirectSleep" code:3
        userInfo:@{NSLocalizedDescriptionKey:reason, @"TBIntelRetryable":@YES}];
    return NO;
}
static BOOL validFraction(id n) {
    return [n isKindOfClass:NSNumber.class] && isfinite([n doubleValue]) && [n doubleValue] >= 0 && [n doubleValue] <= 1;
}
static BOOL validSnapshot(id v) {
    return [v isKindOfClass:NSDictionary.class] && validFraction(v[@"minimum"]) &&
           validFraction(v[@"level"]) && [v[@"automatic"] isKindOfClass:NSNumber.class];
}
static BOOL methodMatches(Class cls, SEL selector, const char *signature) {
    Method m = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!m) return NO;
    const char *actual=method_getTypeEncoding(m);
    // macOS BOOL is signed char on x86_64. These methods return a flag and
    // take no BOOL arguments; verify all argument types and offsets as well.
    if (signature[0]=='B' && actual[0]==@encode(BOOL)[0]) return strcmp(actual+1,signature+1)==0;
    return strcmp(actual,signature)==0;
}
typedef unsigned int (*DFRStatusReader)(void);
static DFRStatusReader statusReader(void) {
    static DFRStatusReader reader;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        void *framework=dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation",RTLD_LAZY);
        if (framework) reader=(DFRStatusReader)dlsym(framework,"DFRGetStatus");
    });
    return reader;
}
static io_registry_entry_t findBacklight(void) {
    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMasterPortDefault, IOServiceMatching("AppleARMBacklight"), &iter) != KERN_SUCCESS)
        return IO_OBJECT_NULL;
    io_registry_entry_t panel;
    while ((panel = IOIteratorNext(iter))) {
        io_registry_entry_t parent = IO_OBJECT_NULL;
        io_name_t name = "";
        if (IORegistryEntryGetParentEntry(panel,kIOServicePlane,&parent) == KERN_SUCCESS) {
            IORegistryEntryGetName(parent,name);
            IOObjectRelease(parent);
        }
        if (!strcmp(name,"backlight-dfr")) break;
        IOObjectRelease(panel);
    }
    IOObjectRelease(iter);
    return panel;
}

@implementation TBEngine {
    NSURL *_stateFile;
    NSDictionary *_state, *_stateEnvelope;
    TBIntelHID *_intel;
    NSError *_loadError;
    NSString *_unsupportedModel;
    id _brightness, _dimming;
    int _display;
    io_registry_entry_t _panel;
    double _panelMin, _panelMax;
    NSInteger _currentNits, _dimmingStep, _panelPowerState;
    BOOL _previewing, _switchedOff, _protectionActive, _directSleepSuspended;
    double _previousIdle, _nextHealthCheck, _nextMinimumCheck;
    unsigned int _lowReadings, _wakeAttempts;
    double _nextWakeAttempt, _nextOffAttempt, _nextDimRepair;
    NSUInteger _offAttempts, _litRepairAttempts;
    BOOL _sawLitAfterSuspension, _sawNativeOff;
    NSInteger _heldStep;
    BOOL _holdConfirmed;
    NSUInteger _holdAttempts;
    double _nextHoldAttempt;
    id _keyboardBrightness;
    double _idleCutoff, _nativeDimTime, _nextKeyboardCheck, _watchDimUntil;
    // A verified firmware curve can follow ambient light without switching to a fixed setpoint.
    BOOL _intelCurveAvailable, _triedIntelAutoForClamp;
    NSInteger _intelCurveFloor;
    double _nextIntelCurveCheck;
    NSNumber *_brightIntelAmbient;
    uint32_t _brightIntelMilliNits;
    NSInteger _systemStep, _reportedSystemStep;
    NSInteger _retryHIDStep, _retryDFRStep;
    double _previewDeadline;
    NSUInteger _intelDimAttempts;
    double _nextIntelDimAttempt;
    BOOL _intelReadValid;
    NSInteger _ownedIntelStep, _ownedIntelFactor, _priorIntelStep, _priorIntelFactor;
    double _intelCorrectionInputTime;
    NSError *_intelDimError, *_lastIntelPollError;
    NSDictionary *_beforePreview;
}

// Use the hardware model so an x86_64 process under Rosetta still selects
// the Apple Silicon backend. Intel models must also pass the HID device probe.
- (NSString *)hardwareModel {
    char model[64]={0}; size_t length=sizeof(model);
    return sysctlbyname("hw.model",model,&length,NULL,0) ? @"" : @(model);
}

- (TBIntelHID *)newIntelBackend {
    NSString *name=[self hardwareModel];
    const char *model=name.UTF8String;
    int family=0, variant=0, consumed=0;
    if (sscanf(model,"MacBookPro%d,%d%n",&family,&variant,&consumed)!=2 || model[consumed] ||
        family<13 || family>16) return nil;
    if (family>=15 && variant>=1 && variant<=4) return [TBIntelHID new];
    if (family<=14 && variant==1)
        _unsupportedModel=[NSString stringWithFormat:@"%@ 没有内建 Touch Bar。",name];
    else if (family<=14 && (variant==2 || variant==3))
        _unsupportedModel=[NSString stringWithFormat:@"%@ 配备的是 Apple T1。当前版本支持 2018–2020 年的 Intel T2 机型，暂不支持 T1。",name];
    else
        _unsupportedModel=[NSString stringWithFormat:@"暂不支持这款 Intel Mac（%@）。",name];
    return nil;
}

- (instancetype)initWithStateDirectory:(NSString *)path {
    if ((self = [super init])) {
        _stateFile = [[NSURL fileURLWithPath:path isDirectory:YES] URLByAppendingPathComponent:@"BrightnessState.plist"];
        _intel = [self newIntelBackend];
        _state = @{};
        _previousIdle = -1;
        _panelPowerState = -1;
        if ([NSFileManager.defaultManager fileExistsAtPath:_stateFile.path]) {
            NSError *error = nil;
            NSData *bytes = [NSData dataWithContentsOfURL:_stateFile options:0 error:&error];
            NSDictionary *root = bytes ? [NSPropertyListSerialization propertyListWithData:bytes options:0 format:nil error:&error] : nil;
            // Migrating a home directory across architectures must never apply
            // the other device's calibration or restore its brightness mode.
            NSDictionary *state = root;
            if (_intel && [root isKindOfClass:NSDictionary.class]) {
                _stateEnvelope = root;
                state = root[@"intelHID"] ?: @{};
            }
            if ([state isKindOfClass:NSDictionary.class] && (!state[@"original"] || validSnapshot(state[@"original"])) &&
                (!state[@"floor"] || [state[@"floor"] isKindOfClass:NSNumber.class]) &&
                (!_intel || !state[@"editBaseline"] || (state[@"original"] && validSnapshot(state[@"editBaseline"])))) {
                _state = state;
                if (_intel) _beforePreview = state[@"editBaseline"];
            } else {
                _loadError = error ?: [NSError errorWithDomain:@"TouchBarDirectSleep" code:2
                    userInfo:@{NSLocalizedDescriptionKey:@"无法读取先前的亮度设置，已停止更改触控栏。"}];
            }
        }
    }
    return self;
}
- (void)dealloc { if (_panel) IOObjectRelease(_panel); }
- (BOOL)usesNativeIdle { return _intel != nil; }
- (NSInteger)minimumNits { return _intel ? MAX(1,(NSInteger)ceil(_panelMin)) : (NSInteger)ceil(_panelMin); }
- (NSInteger)maximumNits { return (NSInteger)floor(_panelMax); }
- (NSInteger)panelPowerState { return _panelPowerState; }
- (NSInteger)currentNits { return _currentNits; }
- (NSInteger)savedFloor { return [_state[@"floor"] integerValue]; }
- (NSInteger)dimmingStep { return _dimmingStep; }
- (BOOL)previewing { return _previewing; }
- (BOOL)directSleepSuspended { return _directSleepSuspended; }
- (BOOL)blackHoldSupported {
    return !_intel && statusReader() &&
        methodMatches([_dimming class],@selector(dimToStep:withPeriod:andCoefficient:),"B32@0:8q16f24f28");
}
- (BOOL)blackHoldEnabled {
    return !_intel && self.savedFloor>0 && [_state[@"blackHold"] isEqual:@YES] && self.blackHoldSupported;
}
- (BOOL)rendererIdle {
    // Only accept the exact idle status observed on a Touch Bar. Unknown
    // statuses must never be treated as permission to power up an idle panel.
    DFRStatusReader readStatus=_intel ? NULL : statusReader();
    return readStatus && readStatus()==0x5;
}
- (BOOL)watchingIdleTransition {
    // The two native fades last about half a second on M1. Sample faster
    // around their expected start, never throughout a long idle interval.
    if (!self.blackHoldEnabled || _previewing || _nativeDimTime<=0) return NO;
    double delta=_previousIdle-_nativeDimTime;
    return (delta>=-0.5 && delta<0.8) || (delta>=14.5 && delta<15.8);
}

- (BOOL)writeState:(NSDictionary *)state error:(NSError **)error {
    if (![NSFileManager.defaultManager createDirectoryAtURL:_stateFile.URLByDeletingLastPathComponent
                                 withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:error]) return NO;
    NSDictionary *diskState = state;
    if (_intel) {
        NSMutableDictionary *root = [_stateEnvelope mutableCopy] ?: [NSMutableDictionary dictionary];
        root[@"intelHID"] = state;
        diskState = root;
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:diskState format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (!data || ![data writeToURL:_stateFile options:NSDataWritingAtomic error:error]) return NO;
    _state = [state copy];
    return YES;
}

- (NSInteger)intelSystemDimmingStep {
    static dispatch_once_t once;
    dispatch_once(&once,^{
        dlopen("/System/Library/PrivateFrameworks/DFRBrightness.framework/DFRBrightness",RTLD_NOW);
    });
    if (!_dimming) {
        Class d=NSClassFromString(@"DFRBrightnessClient");
        if (!methodMatches(d,@selector(getDimmingStep),"q16@0:8")) return -1;
        _dimming=[d new];
    }
    if ([_dimming respondsToSelector:@selector(flushPropertyCache)]) [_dimming flushPropertyCache];
    NSInteger step=[_dimming getDimmingStep];
    // 0 is a real uninitialised host state. Distinguish a missing client
    // (-1) and an unrecognised value (-2) from an explicit OFF (4).
    return step>=0 && step<=4 ? step : -2;
}

- (NSInteger)intelDimmingStep {
    NSInteger hid=_intel.powerStep;
    _reportedSystemStep=[self intelSystemDimmingStep];
    _systemStep=_reportedSystemStep;
    // The independent HID feature report already carries the native step.
    // Do not invent an active step or override an explicit host sleep signal.
    if ((_systemStep==0 || _systemStep==-1) && hid>=1 && hid<=4) _systemStep=hid;
    // Firmware and TouchBarServer can observe a transition at different times.
    // A reported OFF takes precedence even if the other source still reports dim.
    if (hid==4 || _systemStep==4) return 4;
    if (hid==2 || hid==3) return hid;
    if (_systemStep==2 || _systemStep==3) return _systemStep;
    return (hid==1 || _systemStep==1) ? 1 : -1;
}

// HID report 3 is the brightness setpoint. Report 1 applies a second,
// dimensionless factor. Compare the product before rounding to display nits.
- (BOOL)intelHasLiveFactor {
    return _intelReadValid && _intel.powerStep>=1 && _intel.powerStep<=3 &&
           _systemStep>=1 && _systemStep<=3 &&
           _intel.currentMilliNits>0 && _intel.attenuationPermille>0 && _intel.attenuationPermille<=1000;
}
- (NSNumber *)intelEstimatedMilliNits {
    if (![self intelHasLiveFactor] || _intel.powerStep!=_systemStep) return nil;
    return @((uint64_t)_intel.currentMilliNits*(NSUInteger)_intel.attenuationPermille/1000);
}
- (NSDictionary *)intelDiagnostics {
    if (!_intel) return @{};
    NSNumber *effective=[self intelEstimatedMilliNits];
    NSString *status=@"disabled";
    if (_previewing) status=@"preview";
    else if (self.savedFloor) {
        if (_intelReadValid && _dimmingStep==4) status=@"off";
        else if (!effective) status=@"unavailable";
        else status=effective.longLongValue>=self.savedFloor*1000 ? @"verified" : @"below";
    }
    NSMutableDictionary *values=[@{@"hidStep":@(_intel.powerStep), @"systemStep":@(_reportedSystemStep),
             @"stepSource":(_reportedSystemStep==0 || _reportedSystemStep==-1) ? @"hid" : @"system+hid",
             @"rawFactorPermille":@(_intel.attenuationPermille), @"floorStatus":status,
             @"reportedMilliNits":@(_intel.currentMilliNits), @"automatic":@(_intel.isAutomatic)} mutableCopy];
    if (effective) values[@"estimatedMilliNits"]=effective;
    return values;
}

- (BOOL)intelSessionAllowsCorrection {
    NSDictionary *session=CFBridgingRelease(CGSessionCopyCurrentDictionary());
    return [session[(__bridge NSString *)kCGSessionOnConsoleKey] boolValue] &&
           ![session[@"CGSSessionScreenIsLocked"] boolValue];
}

- (BOOL)canSetIntelCoefficient {
    return methodMatches([_dimming class],@selector(dimToStep:withPeriod:andCoefficient:),"B32@0:8q16f24f28");
}
- (BOOL)canSetIntelNormalStep {
    return methodMatches([_dimming class],@selector(dimToStep:withPeriod:),"B28@0:8q16f24");
}
- (BOOL)setIntelStep:(NSInteger)step factor:(NSInteger)factor error:(NSError **)error {
    BOOL normal=step==1 && factor==1000 && [self canSetIntelNormalStep];
    if (![self canSetIntelCoefficient] && !normal) {
        if (step!=_intel.powerStep || step!=_systemStep || ![self intelHasLiveFactor] ||
            ![self canWakePanel] || ![self intelSessionAllowsCorrection])
            return fail(error,@"系统未提供跨档调光接口，等待触控栏恢复活动。");
        return [_intel adjustFactor:factor step:step expected:_intel.attenuationPermille error:error];
    }
    if ([self canSetIntelCoefficient]) {
        // AppleHIDALS converts this float back to integer permille by truncation.
        float coefficient=MIN(1.0f,nextafterf(factor/1000.0f,1.0f));
        if ([_dimming dimToStep:step withPeriod:0.0f andCoefficient:coefficient]) return YES;
        if (step!=1 || factor!=1000 || ![self refresh:error] ||
            ![self intelHasLiveFactor] || ![self canWakePanel] || ![self intelSessionAllowsCorrection])
            return fail(error,@"系统未接受 Intel 触控栏的调光请求。");
    }
    if (normal) {
        if ([_dimming dimToStep:1 withPeriod:0.0f]) return YES;
    }
    return fail(error,@"系统未接受 Intel 触控栏的调光请求。");
}

- (BOOL)applyIntelCoefficientForFloor:(NSInteger)nits fallback:(BOOL)fallback activeOnly:(BOOL)activeOnly error:(NSError **)error {
    if (![self refresh:error] || (activeOnly && ![self requireIntelActive:error])) return NO;
    NSNumber *effective=[self intelEstimatedMilliNits];
    if (effective && effective.longLongValue>=nits*1000) return YES;
    if (![self intelHasLiveFactor] || ![self canWakePanel] || ![self intelSessionAllowsCorrection])
        return fail(error,@"当前无法确认 Intel 触控栏的调光状态。");
    NSInteger oldStep=_intel.powerStep, oldFactor=_intel.attenuationPermille;
    if (oldStep!=_systemStep && (uint64_t)_intel.currentMilliNits*(NSUInteger)oldFactor>=(uint64_t)nits*1000000)
        return fail(error,@"触控栏的亮度报告已达到下限，正在等待系统确认调光状态。");
    BOOL sameStep=oldStep==_systemStep;
    uint64_t numerator=(uint64_t)nits*1000000;
    uint32_t base=_intel.currentMilliNits;
    NSInteger targetStep=1, factor=1000;
    // A HID-only retry cannot switch to step 1. Keep retrying in place
    // after a lost acknowledgement instead of permanently skipping the SET.
    BOOL canSwitch=[self canSetIntelCoefficient] || [self canSetIntelNormalStep];
    if ((!fallback || !canSwitch) && sameStep && base>=(uint32_t)nits*1000) {
        targetStep=oldStep;
        factor=(NSInteger)((numerator+base-1)/base);
    }
    // A zero coefficient or OFF from either observer can be a transition to
    // native sleep. Only issue commands from a fresh, positively lit report.
    BOOL owned=sameStep && _ownedIntelStep==oldStep && _ownedIntelFactor==oldFactor;
    if (![self setIntelStep:targetStep factor:factor error:error]) return NO;
    if (!owned) {
        _priorIntelStep=sameStep ? oldStep : 0;
        _priorIntelFactor=oldFactor;
    }
    _ownedIntelStep=targetStep;
    _ownedIntelFactor=factor;
    _intelCorrectionInputTime=[self uptime]-[self idleSeconds];
    if (![self refresh:error]) return NO;
    return YES; // Caller checks the fresh step, factor AND setpoint.
}

- (BOOL)relaxIntelCoefficientForFloor:(NSInteger)nits error:(NSError **)error {
    if (_ownedIntelStep!=1 || _priorIntelStep!=1) return YES;
    if (![self refresh:error] || ![self requireIntelActive:error]) return NO;
    if (_ownedIntelStep!=1 || _intel.attenuationPermille!=_ownedIntelFactor) return YES;
    uint32_t base=_intel.currentMilliNits;
    NSInteger needed=(NSInteger)(((uint64_t)nits*1000000+base-1)/base);
    NSInteger factor=MAX(_priorIntelFactor,needed);
    if (factor>=_ownedIntelFactor) return YES;
    if (![self setIntelStep:1 factor:factor error:error]) return NO;
    _ownedIntelFactor=factor;
    if (![self refresh:error] || ![self requireIntelActive:error]) return NO;
    if (_intel.attenuationPermille!=factor)
        return fail(error,@"系统尚未确认新的调光系数。");
    if (factor==_priorIntelFactor) _ownedIntelStep=0;
    return YES;
}

- (BOOL)releaseIntelCoefficient:(NSError **)error {
    if (!_ownedIntelStep) return YES;
    if (![self refresh:error]) return NO;
    if (_dimmingStep!=4 && ![self intelHasLiveFactor])
        return fail(error,@"暂时无法确认原有调光系数，已保留恢复状态。");
    // A later native transition transfers ownership back to the system. Never
    // replay an old dim step onto a newly awakened panel.
    BOOL ours=[self intelHasLiveFactor] && _intel.powerStep==_ownedIntelStep &&
              _systemStep==_ownedIntelStep && _intel.attenuationPermille==_ownedIntelFactor;
    BOOL newInput=([self uptime]-[self idleSeconds])>_intelCorrectionInputTime+0.1;
    if (ours && _priorIntelStep && (_priorIntelStep==_ownedIntelStep || !newInput)) {
        if (![self canWakePanel] || ![self intelSessionAllowsCorrection])
            return fail(error,@"当前无法恢复 Intel 触控栏的调光系数。");
        if (![self setIntelStep:_priorIntelStep factor:_priorIntelFactor error:error] || ![self refresh:error]) return NO;
        if (_dimmingStep!=4 && (_intel.powerStep!=_priorIntelStep || _systemStep!=_priorIntelStep ||
                                _intel.attenuationPermille!=_priorIntelFactor))
            return fail(error,@"系统尚未确认原有调光系数已恢复。");
    }
    _ownedIntelStep=0;
    return YES;
}

- (void)clearIntelRetry {
    _intelDimAttempts=0;
    _nextIntelDimAttempt=0;
    _intelDimError=nil;
}

// Run the same feedback check for a saved floor and for the candidate being
// committed. An acknowledgement of a SET alone never satisfies this operation.
- (BOOL)reconcileIntelFloor:(NSInteger)nits fallback:(BOOL)fallback activeOnly:(BOOL)activeOnly error:(NSError **)error {
    if (![self refresh:error] || (activeOnly && ![self requireIntelActive:error])) return NO;
    NSNumber *effective=[self intelEstimatedMilliNits];
    if (effective && effective.longLongValue>=nits*1000) return YES;
    if (![self intelHasLiveFactor])
        return fail(error,@"系统未提供可确认的 Intel 触控栏调光系数。");
    if (![self canWakePanel] || ![self intelSessionAllowsCorrection])
        return fail(error,@"触控栏当前无法调整亮度。");
    // A sub-floor base cannot be repaired by a coefficient <= 1. On an
    // agreed normal step, raise the base before computing the required factor.
    if (_intel.powerStep!=1 || _systemStep!=1 || _intel.currentMilliNits>=(uint32_t)nits*1000) {
        if (![self applyIntelCoefficientForFloor:nits fallback:fallback activeOnly:activeOnly error:error]) return NO;
    }
    if (_intel.powerStep==1 && _systemStep==1 && [self intelHasLiveFactor] &&
        _intel.currentMilliNits<(uint32_t)nits*1000) {
        if (![self applyFloor:nits reference:[self levelForNits:nits] error:error] ||
            ![self refresh:error]) return NO;
        effective=[self intelEstimatedMilliNits];
        if (effective && effective.longLongValue<nits*1000 && _intel.currentMilliNits>=(uint32_t)nits*1000 &&
            ![self applyIntelCoefficientForFloor:nits fallback:fallback activeOnly:activeOnly error:error]) return NO;
    }
    effective=[self intelEstimatedMilliNits];
    return (effective && effective.longLongValue>=nits*1000) || fail(error,@"Intel 触控栏尚未确认调光后的亮度达到下限。");
}

- (BOOL)protectIntelFloorAt:(double)now error:(NSError **)error {
    NSInteger nits=self.savedFloor;
    if (![self rangeCheck:nits error:error]) return NO;
    NSNumber *effective=[self intelEstimatedMilliNits];
    if (effective && effective.longLongValue>=nits*1000) {
        [self clearIntelRetry];
        return YES;
    }
    if (![self intelHasLiveFactor]) {
        [self clearIntelRetry];
        return fail(error,@"暂时无法确认 Intel 触控栏调光后的亮度，下限助手将自动重试。");
    }
    // Backoff applies to one native state only. A dim/wake transition or a
    // newly available host report must not inherit a previous 30-second delay.
    if (_retryHIDStep!=_intel.powerStep || _retryDFRStep!=_reportedSystemStep) [self clearIntelRetry];
    if (now>=_nextIntelDimAttempt) {
        _retryHIDStep=_intel.powerStep;
        _retryDFRStep=_reportedSystemStep;
        _nextIntelDimAttempt=now+MIN(30U,1U<<MIN(_intelDimAttempts,5U));
        // After an unconfirmed in-place adjustment, try the normal step at
        // unity. Retry transient service/firmware failures without a write storm.
        BOOL fallback=_intelDimAttempts>0 && _intelDimError!=nil;
        _intelDimAttempts=MIN(_intelDimAttempts+1,6U);
        NSError *failure=nil;
        BOOL ok=[self reconcileIntelFloor:nits fallback:fallback activeOnly:NO error:&failure];
        if (_dimmingStep==4) { [self clearIntelRetry]; return YES; }
        if (!ok && !failure) fail(&failure,@"Intel 触控栏未确认下限，助手将自动重试。");
        _intelDimError=failure;
        if (ok) { [self clearIntelRetry]; return YES; }
    }
    if (_intelDimError && error) *error=_intelDimError;
    return NO;
}

- (BOOL)connect:(NSError **)error {
    if (_unsupportedModel) return fail(error,_unsupportedModel);
    if (_loadError) { if (error) *error = _loadError; return NO; }
    if (_intel) {
        _intelReadValid=NO;
        if (![_intel refresh:error]) return NO;
        _panelMin=_intel.minimumMilliNits/1000.0;
        _panelMax=_intel.maximumMilliNits/1000.0;
        _currentNits=(NSInteger)lround(_intel.currentMilliNits/1000.0);
        _dimmingStep=[self intelDimmingStep];
        if (_dimmingStep<0 || _intel.powerStep<1 || _intel.attenuationPermille<0) {
            _dimming=nil;
            return intelNotReady(error,@"Intel 触控栏的调光状态尚未就绪。");
        }
        _intelReadValid=YES;
        if (_dimmingStep==4 || ([self intelHasLiveFactor] && _intel.powerStep==_systemStep &&
            (_intel.powerStep!=_ownedIntelStep || _intel.attenuationPermille!=_ownedIntelFactor)))
            _ownedIntelStep=0;
        return YES;
    }
    if (!_brightness) {
        NSString *model=[self hardwareModel];
        if (![model isEqual:@"MacBookPro17,1"] && ![model isEqual:@"Mac14,7"])
            return fail(error,@"此工具适用于配备受支持 Touch Bar 的 MacBook Pro。");
        static dispatch_once_t once;
        dispatch_once(&once,^{
            dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW);
            dlopen("/System/Library/PrivateFrameworks/DFRBrightness.framework/DFRBrightness", RTLD_NOW);
        });
        Class d=NSClassFromString(@"DFRBrightnessClient"), c=NSClassFromString(@"BrightnessSystemClient");
        if (!methodMatches(d,@selector(getDFRDisplayID),"i16@0:8") || !methodMatches(d,@selector(getDimmingStep),"q16@0:8") ||
            !methodMatches(d,@selector(dimToStep:withPeriod:),"B28@0:8q16f24") ||
            !methodMatches(c,@selector(copyPropertyForKey:andDisplay:),"@32@0:8@16Q24") ||
            !methodMatches(c,@selector(setProperty:withKey:andDisplay:),"B40@0:8@16@24Q32"))
            return fail(error,@"当前系统未提供兼容的 Touch Bar 亮度接口。");
        _dimming = [d new]; _brightness = [c new];
    }
    int display = [_dimming getDFRDisplayID];
    NSNumber *type = display > 0 ? [_brightness copyPropertyForKey:@"CBDisplayType" andDisplay:display] : nil;
    if (![type isKindOfClass:NSNumber.class] || type.intValue!=3) {
        // Recreate both service clients on the next attempt after a system wake or service restart.
        [self clearBlackHold];
        _brightness=nil; _dimming=nil; _display=0;
        _protectionActive=NO;
        return fail(error,@"系统暂时无法识别触控栏显示器。");
    }
    if (_display != display) {
        [self clearBlackHold];
        _display = display; _protectionActive = NO;
        if (_panel) { IOObjectRelease(_panel); _panel=IO_OBJECT_NULL; }
    }
    if (!_panel) {
        _panel=findBacklight();
        if (!_panel) return fail(error,@"无法找到触控栏的独立亮度设备。");
        NSDictionary *params=CFBridgingRelease(IORegistryEntryCreateCFProperty(_panel,CFSTR("IODisplayParameters"),NULL,0));
        NSDictionary *nits=params[@"BrightnessMilliNits"];
        _panelMin=[nits[@"min"] doubleValue]/1000.0; _panelMax=[nits[@"max"] doubleValue]/1000.0;
        if (!nits[@"min"] || _panelMin<0 || _panelMax <= ceil(_panelMin)+1) {
            IOObjectRelease(_panel); _panel=IO_OBJECT_NULL;
            return fail(error,@"触控栏未提供可用的亮度范围。");
        }
    }
    return YES;
}

- (id)value:(NSString *)key { return [_brightness copyPropertyForKey:key andDisplay:_display]; }
- (BOOL)set:(id)value key:(NSString *)key error:(NSError **)error {
    if ([_brightness setProperty:value withKey:key andDisplay:_display]) return YES;
    return fail(error,[NSString stringWithFormat:@"系统未接受触控栏设置（%@）。",key]);
}
- (NSDictionary *)snapshot:(NSError **)error {
    if (_intel) {
        if (![self refresh:error] || ![self requireIntelActive:error]) return nil;
        double level=(_intel.currentMilliNits/1000.0-_panelMin)/(_panelMax-_panelMin);
        if (!validFraction(@(level))) {
            fail(error,@"触控栏的亮度读数超出设备范围，请唤亮后重试。");
            return nil;
        }
        // This HID interface has no minimum-level register. The engine
        // enforces the active floor and separately handles the idle dimming step.
        return @{@"automatic":@(_intel.isAutomatic),@"level":@(level),@"minimum":@0};
    }
    NSDictionary *brightness=[self value:@"DisplayBrightness"];
    NSNumber *automatic=[self value:@"DisplayBrightnessAuto"], *minimum=[self value:@"DisplayBrightnessMin"];
    if (![brightness isKindOfClass:NSDictionary.class] || !validFraction(brightness[@"Brightness"]) ||
        ![automatic isKindOfClass:NSNumber.class] || !validFraction(minimum)) {
        fail(error,@"无法读取触控栏原有的亮度模式和下限。");
        return nil;
    }
    return @{@"automatic":automatic,@"level":brightness[@"Brightness"],@"minimum":minimum};
}
- (NSInteger)readDimmingStep {
    if ([_dimming respondsToSelector:@selector(flushPropertyCache)]) [_dimming flushPropertyCache];
    return [_dimming getDimmingStep];
}
- (NSNumber *)configuredMinimumNits {
    if (_intel || !_display) return nil;
    NSDictionary *settings=[self snapshot:nil];
    if (!settings) return nil;
    return @(lround(_panelMin+[settings[@"minimum"] doubleValue]*(_panelMax-_panelMin)));
}
- (BOOL)refresh:(NSError **)error {
    if (![self connect:error]) return NO;
    if (_intel) {
        _panelPowerState=-1; // The HID report does not measure physical panel power.
        return YES;
    }
    NSNumber *reading=CFBridgingRelease(IORegistryEntryCreateCFProperty(_panel,CFSTR("CurrentNits"),NULL,0));
    if (![reading isKindOfClass:NSNumber.class]) {
        IOObjectRelease(_panel); _panel=IO_OBJECT_NULL;
        return fail(error,@"无法读取触控栏亮度。");
    }
    NSDictionary *power=CFBridgingRelease(IORegistryEntryCreateCFProperty(_panel,CFSTR("IOPowerManagement"),NULL,0));
    NSNumber *actualPower=[power isKindOfClass:NSDictionary.class] ? power[@"CurrentPowerState"] : nil;
    _panelPowerState=[actualPower isKindOfClass:NSNumber.class] ? actualPower.integerValue : -1;
    _currentNits=reading.integerValue;
    _dimmingStep=[self readDimmingStep];
    // After TouchBarServer restarts the logical step may be zero while
    // backlight-dfr is already reporting a valid powered-on or off state.
    return _dimmingStep==1 || _dimmingStep==2 || _dimmingStep==3 || _dimmingStep==4 ||
           (_dimmingStep==0 && _panelPowerState>=0) || fail(error,@"触控栏暂未就绪，请稍后重试。");
}
- (BOOL)checkCompatibility:(NSError **)error {
    if (![self refresh:error]) return NO;
    if (!_intel) return YES;
    if (_systemStep<1) {
        _dimming=nil;
        return intelNotReady(error,@"此 Intel 触控栏尚未提供保护亮度下限所需的调暗状态和系数。");
    }
    // The installer verifies the read path only. Calibration and every
    // correction must independently establish the result by HID readback.
    return YES;
}
- (BOOL)requireIntelActive:(NSError **)error {
    return !_intel || (_intel.powerStep==1 && _systemStep==1 && [self intelHasLiveFactor] && [self canWakePanel] && [self intelSessionAllowsCorrection]) || fail(error,@"触控栏正在息屏或调暗，请先轻触唤亮再试。");
}
- (BOOL)rememberOriginal:(NSError **)error {
    if (_state[@"original"]) return YES;
    NSDictionary *original=[self snapshot:error];
    if (!original) return NO;
    NSMutableDictionary *next=[_state mutableCopy]; next[@"original"]=original;
    return [self writeState:next error:error];
}
- (double)levelForNits:(NSInteger)nits { return (nits-_panelMin)/(_panelMax-_panelMin); }
- (double)levelTolerance {
    return _intel ? 2.0/(_panelMax-_panelMin) : 1e-5;
}
- (BOOL)rangeCheck:(NSInteger)nits error:(NSError **)error {
    return (nits>=self.minimumNits && nits<=self.maximumNits) || fail(error,@"亮度超出此触控栏的可用范围。");
}
- (BOOL)manualLevel:(double)desired minimum:(double)minimum error:(NSError **)error {
    if (_intel) {
        if (![self refresh:error] || ![self requireIntelActive:error]) return NO;
        uint32_t target=(uint32_t)llround((_panelMin+desired*(_panelMax-_panelMin))*1000.0);
        return [_intel setManualMilliNits:target error:error];
    }
    NSDictionary *current=[self snapshot:error];
    if (!current) return NO;
    if ([current[@"automatic"] boolValue] && ![self set:@NO key:@"DisplayBrightnessAuto" error:error]) return NO;
    if (fabs([current[@"minimum"] doubleValue]-minimum)>1e-6 && ![self set:@(minimum) key:@"DisplayBrightnessMin" error:error]) return NO;
    if ([current[@"automatic"] boolValue] || fabs([current[@"level"] doubleValue]-desired)>1e-5 ||
        fabs([current[@"minimum"] doubleValue]-minimum)>1e-6) {
        if (![self set:@{@"Brightness":@(desired)} key:@"DisplayBrightness" error:error]) return NO;
    }
    return YES;
}
// Preserve the complete curve before the first write. A saved intent also covers a
// crash after the USB transaction but before the new floor has been committed.
- (BOOL)syncIntelCurve:(NSInteger)nits restore:(BOOL)restore error:(NSError **)error {
    NSDictionary *journal=_state[@"automaticCurve"];
    _intelCurveAvailable=NO;
    if (restore && !journal) return YES;
    if (![self requireIntelActive:error]) return NO;
    NSDictionary *live=[_intel automaticCurve];
    if (!live) {
        return !journal || fail(error,@"暂时读不到先前管理的自动亮度曲线，已保留恢复记录。");
    }
    if (journal && (![journal isKindOfClass:NSDictionary.class] ||
                    ![journal[@"original"] isKindOfClass:NSDictionary.class] ||
                    ![journal[@"target"] isKindOfClass:NSDictionary.class]))
        return fail(error,@"无法识别已保存的自动亮度曲线恢复记录。");

    BOOL owned=journal && ([live isEqual:journal[@"target"]] || [live isEqual:journal[@"previous"]]);
    // A different curve belongs to the system. Respect it on quit, and use
    // it as the new baseline if protection is still enabled.
    NSDictionary *base=owned ? journal[@"original"] : live;
    NSDictionary *target=restore ? base : [_intel curve:base withFloorMilliNits:(uint32_t)nits*1000];
    if (!target) return !journal || fail(error,@"设备的自动亮度曲线已经改变，暂时无法应用下限。");

    if (![live isEqual:target]) {
        if (!restore) {
            NSDictionary *intent=@{@"original":base, @"previous":live, @"target":target};
            if (![journal isEqual:intent]) {
                NSMutableDictionary *next=[_state mutableCopy];
                next[@"automaticCurve"]=intent;
                if (![self writeState:next error:error]) return NO;
            }
        }
        NSError *writeError=nil;
        if (![_intel replaceAutomaticCurve:live withCurve:target error:&writeError]) {
            // Some firmware exposes a readable but immutable automatic curve.
            // An unchanged readback proves this attempt had no effect. Keep
            // earlier ownership and use setpoint + dimming feedback instead.
            if (!restore && [[_intel automaticCurve] isEqual:live]) {
                NSMutableDictionary *next=[_state mutableCopy];
                if (journal) next[@"automaticCurve"]=journal;
                else [next removeObjectForKey:@"automaticCurve"];
                if (![self writeState:next error:error]) return NO;
                _nextIntelCurveCheck=[self uptime]+60;
                return YES;
            }
            if (error) *error=writeError;
            return NO;
        }
    }
    if ((restore || [target isEqual:base]) && _state[@"automaticCurve"]) {
        NSMutableDictionary *next=[_state mutableCopy];
        [next removeObjectForKey:@"automaticCurve"];
        if (![self writeState:next error:error]) return NO;
    }
    _intelCurveAvailable=!restore;
    return YES;
}

- (BOOL)updateIntelAutoPolicy:(NSInteger)nits editing:(BOOL)editing error:(NSError **)error {
    if (!_intel || !nits) return YES;
    double now=[self uptime];
    if (!editing && _intelCurveFloor==nits && now<_nextIntelCurveCheck) return YES;
    if (_intelCurveFloor!=nits) _triedIntelAutoForClamp=NO;
    _intelCurveFloor=nits;
    _nextIntelCurveCheck=now+5;
    // Recover a manual clamp owned by older versions when upgrading. A higher
    // independent manual brightness must survive the edit or restart.
    BOOL nativeAuto=_intel.isAutomatic || [_beforePreview[@"automatic"] boolValue];
    double baselineNits=_beforePreview ? _panelMin+[_beforePreview[@"level"] doubleValue]*(_panelMax-_panelMin)
                                       : _intel.currentMilliNits/1000.0;
    BOOL previousClamp=[_state[@"original"][@"automatic"] boolValue] && self.savedFloor>0 &&
        fabs(baselineNits-self.savedFloor)<=2.0;
    if (!nativeAuto && !previousClamp && !_state[@"automaticCurve"]) return YES;
    if (![self syncIntelCurve:nits restore:NO error:error]) return NO;
    if (_intelCurveAvailable && !_intel.isAutomatic && (nativeAuto || (previousClamp && !_triedIntelAutoForClamp && !_state[@"ambientClamp"]))) {
        if (![_intel setAutomatic:error]) return NO;
        _triedIntelAutoForClamp=YES;
    }
    return [self refresh:error] && [self requireIntelActive:error];
}

// DFRTrustedLux is compared only to earlier readings from this same device.
// No conversion from the ambient sensor to a target panel luminance is assumed.
- (NSNumber *)intelAmbient {
    if (!methodMatches([_dimming class],@selector(copyPropertyForKey:),"@24@0:8@16")) return nil;
    id value=[_dimming copyPropertyForKey:@"DFRTrustedLux"];
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value)==CFBooleanGetTypeID() ||
        !isfinite([value doubleValue]) || [value doubleValue]<0) return nil;
    return value;
}

- (void)observeIntelAutomaticBrightness:(NSInteger)nits {
    if (!_intel || !_intel.isAutomatic || _state[@"automaticCurve"] ||
        [self intelEstimatedMilliNits].longLongValue<nits*1000 || ![self requireIntelActive:nil]) return;
    NSNumber *ambient=[self intelAmbient];
    if (!ambient) return;
    BOOL previousSafe=_brightIntelAmbient && (uint64_t)_brightIntelMilliNits*(NSUInteger)_intel.attenuationPermille>=(uint64_t)nits*1000000;
    if (previousSafe && (ambient.doubleValue>_brightIntelAmbient.doubleValue ||
        (ambient.doubleValue==_brightIntelAmbient.doubleValue && _intel.currentMilliNits>=_brightIntelMilliNits))) return;
    _brightIntelAmbient=ambient;
    _brightIntelMilliNits=_intel.currentMilliNits;
}

- (BOOL)storeIntelClamp:(NSDictionary *)record error:(NSError **)error {
    if ([_state[@"ambientClamp"] isEqual:record] || (!_state[@"ambientClamp"] && !record)) return YES;
    NSMutableDictionary *next=[_state mutableCopy];
    if (record) next[@"ambientClamp"]=record;
    else [next removeObjectForKey:@"ambientClamp"];
    return [self writeState:next error:error];
}

- (BOOL)updateIntelAmbientHandoff:(NSInteger)nits error:(NSError **)error {
    NSDictionary *record=_state[@"ambientClamp"];
    if (_intel.isAutomatic) {
        [self observeIntelAutomaticBrightness:nits];
        return !record || [self storeIntelClamp:nil error:error];
    }
    if (!record) return YES;
    if (![record isKindOfClass:NSDictionary.class] || [record[@"floor"] integerValue]!=nits ||
        [record[@"manual"] unsignedIntValue]!=_intel.currentMilliNits)
        return [self storeIntelClamp:nil error:error]; // The user or another controller took ownership.
    NSNumber *lux=[self intelAmbient];
    NSNumber *dark=record[@"dark"], *bright=record[@"bright"], *base=record[@"automaticMilliNits"];
    if (!lux || ![dark isKindOfClass:NSNumber.class] || ![bright isKindOfClass:NSNumber.class] ||
        ![base isKindOfClass:NSNumber.class] || bright.doubleValue<=0 ||
        lux.doubleValue<=dark.doubleValue || lux.doubleValue<bright.doubleValue ||
        base.unsignedLongLongValue*(uint64_t)_intel.attenuationPermille<(uint64_t)nits*1000000) return YES;
    // Persist a failed observation too: do not switch modes repeatedly, even
    // across restarts, if automatic brightness is still too low in this light.
    NSMutableDictionary *attempt=[record mutableCopy];
    attempt[@"dark"]=lux;
    if (![self storeIntelClamp:attempt error:error]) return NO;
    if (![self refresh:error] || ![self requireIntelActive:error]) return NO;
    if (_intel.isAutomatic || _intel.currentMilliNits!=[record[@"manual"] unsignedIntValue]) return YES;
    NSNumber *fresh=[self intelAmbient];
    if (!fresh || fresh.doubleValue<lux.doubleValue) return YES;
    if (base.unsignedLongLongValue*(uint64_t)_intel.attenuationPermille<(uint64_t)nits*1000000) return YES;
    _brightIntelAmbient=bright;
    _brightIntelMilliNits=base.unsignedIntValue;
    NSError *modeError=nil;
    BOOL switched=[_intel setAutomatic:&modeError];
    if (![self refresh:error] || ![self requireIntelActive:error]) return NO;
    if ([self intelEstimatedMilliNits].longLongValue<nits*1000 &&
        ![self reconcileIntelFloor:nits fallback:NO activeOnly:YES error:error]) return NO;
    if (_intel.isAutomatic) return [self storeIntelClamp:nil error:error];
    if (!switched && error) *error=modeError;
    return switched;
}

- (BOOL)applyFloor:(NSInteger)nits reference:(double)reference error:(NSError **)error {
    if (![self rangeCheck:nits error:error] || ![self rememberOriginal:error]) return NO;
    NSDictionary *original=_state[@"original"];
    double minimum=MAX([self levelForNits:nits],[original[@"minimum"] doubleValue]);
    double desired=MAX(minimum,reference);
    uint32_t target=(uint32_t)nits*1000;
    if (![self updateIntelAutoPolicy:nits editing:_beforePreview!=nil error:error]) return NO;
    // A preview temporarily takes manual control. Give the original
    // automatic controller back the panel before evaluating its own level.
    if (_intel && [_beforePreview[@"automatic"] boolValue] && !_intel.isAutomatic) {
        if (![self requireIntelActive:error] || ![_intel setAutomatic:error] ||
            ![self refresh:error] || ![self requireIntelActive:error]) return NO;
    }
    BOOL useAutomatic=_intel && _intel.isAutomatic;
    if (useAutomatic) desired=minimum;
    BOOL autoMeetsFloor=useAutomatic && _intel.currentMilliNits>=target;
    NSNumber *dark=useAutomatic && !autoMeetsFloor ? [self intelAmbient] : nil;
    uint32_t darkAutoLevel=_intel.currentMilliNits;
    if (!autoMeetsFloor && ![self manualLevel:desired minimum:minimum error:error]) return NO;
    // Transport tolerates quantization; the floor comparison uses the full
    // milli-nit report. A rounded UI value can conceal a sub-threshold panel.
    if (_intel && _intel.currentMilliNits<target) {
        uint32_t corrected=MIN(_intel.maximumMilliNits,target+MIN(2000U,target-_intel.currentMilliNits));
        double level=(corrected/1000.0-_panelMin)/(_panelMax-_panelMin);
        if (![self manualLevel:level minimum:minimum error:error]) return NO;
        if (_intel.currentMilliNits<target) return fail(error,@"Intel 触控栏的亮度读数仍低于所选下限。");
    }
    if (dark && _brightIntelAmbient && !_intel.isAutomatic && _intel.currentMilliNits>=target &&
        (uint64_t)_brightIntelMilliNits*(NSUInteger)_intel.attenuationPermille>=(uint64_t)nits*1000000) {
        NSDictionary *record=@{@"floor":@(nits), @"manual":@(_intel.currentMilliNits), @"dark":dark,
                               @"bright":_brightIntelAmbient, @"automaticMilliNits":@(_brightIntelMilliNits),
                               @"darkAutomaticMilliNits":@(darkAutoLevel)};
        if (![self storeIntelClamp:record error:error]) return NO;
    }
    _protectionActive=YES; _lowReadings=0;
    return YES;
}

// Capture the value to roll back to for BOTH direct Save and slider preview.
// Do not conflate this per-edit snapshot with the original setting kept for uninstall.
- (BOOL)beginEdit:(NSError **)error {
    if (_beforePreview) return YES;
    NSDictionary *before=[self snapshot:error];
    if (!before) return NO;
    if (_intel) [self observeIntelAutomaticBrightness:self.savedFloor];
    if (!_state[@"original"] || _intel) {
        NSMutableDictionary *next=[_state mutableCopy];
        if (!next[@"original"]) next[@"original"]=before;
        if (_intel) next[@"editBaseline"]=before;
        if (![self writeState:next error:error]) return NO;
    }
    _beforePreview=before;
    return YES;
}
- (BOOL)previewNits:(NSInteger)nits error:(NSError **)error {
    if (![self refresh:error] || ![self rangeCheck:nits error:error]) return NO;
    double level=[self levelForNits:nits];
    if (_intel) {
        if (![self requireIntelActive:error]) return NO;
        // The slider is calibrated in effective nits. Compensate any residual
        // attenuation on the active step without changing system dimming.
        uint64_t factor=(NSUInteger)_intel.attenuationPermille;
        uint64_t base=((uint64_t)nits*1000000+factor-1)/factor;
        if (base>_intel.maximumMilliNits)
            return fail(error,@"当前调光系数下无法达到所选亮度，请在触控栏完全唤亮后调整。");
        level=(base/1000.0-_panelMin)/(_panelMax-_panelMin);
    }
    if (![self beginEdit:error]) return NO;
    _previewing=YES; _protectionActive=NO; _lowReadings=0;
    _previewDeadline=[self uptime]+30;
    if (![self manualLevel:level minimum:0 error:error]) {
        [self cancelPreview:nil];
        return NO;
    }
    if (_intel && (![self refresh:error] || ![self requireIntelActive:error] ||
                   llabs([self intelEstimatedMilliNits].longLongValue-nits*1000)>2000)) {
        [self cancelPreview:nil];
        return fail(error,@"触控栏未确认预览亮度，请在正常亮度下重新校准。");
    }
    if ([self needsWake] && ![self requestWakeAt:[self uptime] error:error]) {
        [self cancelPreview:nil];
        return fail(error,@"系统未能唤亮触控栏。");
    }
    return YES;
}
- (BOOL)saveFloor:(NSInteger)nits error:(NSError **)error {
    if (![self refresh:error] || ![self rangeCheck:nits error:error]) return NO;
    if (![self requireIntelActive:error]) return NO;
    if ([self needsWake]) {
        if (![self requestWakeAt:[self uptime] error:error]) return NO;
        return fail(error,@"请等触控栏唤亮，确认亮度后再保存。");
    }
    if (![self beginEdit:error]) return NO;
    if (_intel) [self observeIntelAutomaticBrightness:nits];
    NSDictionary *heldClamp=_intel ? _state[@"ambientClamp"] : nil;
    double reference=[_state[@"original"][@"level"] doubleValue];
    double preEdit=[_beforePreview[@"level"] doubleValue];
    // An independent bright setpoint survives calibration. If the current level
    // was supplied by the old floor, selecting a lower one releases that bound.
    if (_intel) {
        double previousFloor=[self levelForNits:self.savedFloor];
        BOOL atPreviousFloor=self.savedFloor>0 && fabs(preEdit-previousFloor)*(_panelMax-_panelMin)<0.0005;
        reference=atPreviousFloor ? MIN(reference,preEdit) : preEdit;
        uint32_t preEditLevel=(uint32_t)llround((_panelMin+preEdit*(_panelMax-_panelMin))*1000);
        if (![heldClamp isKindOfClass:NSDictionary.class] || [_beforePreview[@"automatic"] boolValue] ||
            [heldClamp[@"floor"] integerValue]!=self.savedFloor || [heldClamp[@"manual"] unsignedIntValue]!=preEditLevel)
            heldClamp=nil;
        if (heldClamp[@"darkAutomaticMilliNits"]) {
            double nativeNits=[heldClamp[@"darkAutomaticMilliNits"] unsignedIntValue]/1000.0;
            reference=(nativeNits-_panelMin)/(_panelMax-_panelMin);
        }
    } else if (!self.savedFloor || preEdit>[self levelForNits:self.savedFloor]+1.0/(_panelMax-_panelMin)) {
        reference=MAX(reference,preEdit);
    }
    if (![self applyFloor:nits reference:reference error:error]) {
        [self cancelPreview:nil];
        return NO;
    }
    if (_intel && (![self relaxIntelCoefficientForFloor:nits error:error] ||
                   ![self reconcileIntelFloor:nits fallback:NO activeOnly:YES error:error])) {
        [self cancelPreview:nil];
        return NO;
    }
    NSDictionary *applied=[self snapshot:error];
    if (![self refresh:error] || [self needsWake]) {
        [self cancelPreview:nil];
        return fail(error,@"触控栏尚未亮起，未保存本次下限。");
    }
    double required=MAX([self levelForNits:nits],[_state[@"original"][@"minimum"] doubleValue]);
    if (!applied || (!_intel && [applied[@"automatic"] boolValue]) || (_intel && (![self requireIntelActive:nil] || [self intelEstimatedMilliNits].longLongValue<nits*1000)) || (!_intel && [applied[@"minimum"] doubleValue]+1e-4<required) ||
        [applied[@"level"] doubleValue]+MAX(1e-4,[self levelTolerance])<required) {
        [self cancelPreview:nil];
        return fail(error,@"系统尚未确认亮度下限，请稍后重试。");
    }
    NSMutableDictionary *next=[_state mutableCopy]; next[@"floor"]=@(nits);
    if (heldClamp && [heldClamp isEqual:next[@"ambientClamp"]] && !_intel.isAutomatic) {
        NSMutableDictionary *updated=[heldClamp mutableCopy];
        updated[@"floor"]=@(nits);
        updated[@"manual"]=@(_intel.currentMilliNits);
        next[@"ambientClamp"]=updated;
    }
    if (_intel) [next removeObjectForKey:@"editBaseline"];
    if (![self writeState:next error:error]) {
        [self cancelPreview:nil];
        return NO;
    }
    _previewing=NO; _beforePreview=nil;
    if (_intel) [self clearIntelRetry];
    return YES;
}
- (BOOL)cancelPreview:(NSError **)error {
    if (!_beforePreview) return YES;
    _previewing=NO;
    if (!self.savedFloor) return [self restore:error];
    // A correction made after an idle transition protects the saved floor.
    // Replaying its old dim step here would put a just-awakened bar straight
    // back to sleep and make the baseline impossible to recover.
    if (_intel && _priorIntelStep==1 && ![self releaseIntelCoefficient:error]) return NO;
    if (![self refresh:error]) return NO;
    double reference=[_beforePreview[@"level"] doubleValue];
    BOOL ok=[self applyFloor:self.savedFloor reference:reference error:error];
    if (ok && _intel) ok=[self reconcileIntelFloor:self.savedFloor fallback:NO activeOnly:YES error:error];
    if (ok && _intel) {
        NSMutableDictionary *next=[_state mutableCopy];
        [next removeObjectForKey:@"editBaseline"];
        ok=[self writeState:next error:error];
    }
    if (ok) _beforePreview=nil;
    return ok;
}
- (BOOL)needsWake {
    if (_intel) return _dimmingStep!=1;
    if (_dimmingStep>=2 && _dimmingStep<=4) return YES;
    return _panelPowerState==0;
}
- (double)idleSeconds {
    return CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState,kCGAnyInputEventType);
}
- (double)uptime { return NSProcessInfo.processInfo.systemUptime; }

- (BOOL)canWakePanel {
    if (CGDisplayIsAsleep(CGMainDisplayID())) return NO;
    if (!_intel && ![self intelSessionAllowsCorrection]) return NO;
    io_service_t root=IOServiceGetMatchingService(kIOMasterPortDefault,IOServiceMatching("IOPMrootDomain"));
    if (!root) return NO;
    NSNumber *closed=CFBridgingRelease(IORegistryEntryCreateCFProperty(root,CFSTR("AppleClamshellState"),NULL,0));
    IOObjectRelease(root);
    return [closed isKindOfClass:NSNumber.class] && !closed.boolValue;
}
- (BOOL)wakePanel:(NSError **)error {
    return [_dimming dimToStep:1 withPeriod:0.0f] || fail(error,@"系统暂未接受触控栏唤醒请求。");
}

- (void)clearBlackHold {
    _heldStep=0;
    _holdConfirmed=NO;
    _holdAttempts=0;
    _nextHoldAttempt=0;
}

- (BOOL)releaseBlackHold:(NSError **)error {
    if (_heldStep) {
        if (![self refresh:error]) return NO;
        // Release only a dimming step we still own. Do not turn off a bar
        // macOS has already brought back or one in a different session.
        if (self.dimmingStep==_heldStep && self.panelPowerState>0 && [self idleSeconds]>=5 &&
            [self canWakePanel] && self.rendererIdle && ![_dimming dimToStep:4 withPeriod:0.0f])
            return fail(error,@"未能交还触控栏的息屏控制。");
    }
    [self clearBlackHold];
    return YES;
}

- (BOOL)setBlackHoldEnabled:(BOOL)enabled error:(NSError **)error {
    if (_loadError) { if (error) *error=_loadError; return NO; }
    if (_intel || _previewing) return fail(error,@"当前不能更改息屏防闪设置。");
    if (enabled) {
        if (!self.savedFloor) return fail(error,@"请先保存亮度下限。");
        if (![self refresh:error]) return NO;
        if (!self.blackHoldSupported) return fail(error,@"当前系统未提供息屏防闪所需的接口。");
    } else if (![self releaseBlackHold:error]) return NO;
    NSMutableDictionary *next=[_state mutableCopy];
    if (enabled) next[@"blackHold"]=@YES;
    else [next removeObjectForKey:@"blackHold"];
    if (![self writeState:next error:error]) return NO;
    _nextHealthCheck=0;
    return YES;
}

// A dimming step acknowledgement can precede or disagree with physical power.
// Retry a missed wake on fresh input, without repeatedly raising brightness.
- (BOOL)requestWakeAt:(double)now error:(NSError **)error {
    if (_intel) return [self requireIntelActive:error];
    if (now<_nextWakeAttempt || ![self canWakePanel]) return YES;
    if (_wakeAttempts>=3) {
        if (_switchedOff && _panelPowerState==0 && !_directSleepSuspended) {
            _directSleepSuspended=YES;
            _sawLitAfterSuspension=NO;
            _sawNativeOff=NO;
        }
        return fail(error,@"触控栏仍未唤醒。请让 Mac 显示器睡眠，再按键唤醒。");
    }
    _nextWakeAttempt=now+(0.5*(1U<<_wakeAttempts));
    _wakeAttempts++;
    _nextHealthCheck=0;
    return [self wakePanel:error];
}
- (void)wakeOnRemovalIfNeeded:(BOOL)wasManaging {
    if (_intel) return;
    if ((_switchedOff || wasManaging) && [self idleSeconds]<5 && [self refresh:nil] &&
        [self needsWake]) {
        [self requestWakeAt:[self uptime] error:nil];
    }
    _switchedOff=NO;
}
- (BOOL)restore:(NSError **)error {
    _previewing=NO; _protectionActive=NO;
    if (_loadError) { if (error) *error=_loadError; return NO; }
    // Restoring the user's original brightness must not depend on whether
    // the driver accepts a final idle step during termination.
    NSError *holdError=nil;
    BOOL released=[self releaseBlackHold:&holdError];
    if (!released && error) *error=holdError;
    if (_intel && ![self releaseIntelCoefficient:error]) return NO;
    NSDictionary *original=_state[@"original"];
    if (!original) { [self wakeOnRemovalIfNeeded:self.savedFloor>0]; return released; }
    if (![self connect:error]) return NO;
    if (_intel && ![self syncIntelCurve:0 restore:YES error:error]) return NO;
    // Restore the pre-existing bound before writing the original brightness.
    if (_intel && [original[@"automatic"] boolValue]) {
        if (![self requireIntelActive:error] || ![_intel setAutomatic:error]) return NO;
    } else {
        if (![self manualLevel:[original[@"level"] doubleValue] minimum:[original[@"minimum"] doubleValue] error:error]) return NO;
        if ([original[@"automatic"] boolValue] && ![self set:@YES key:@"DisplayBrightnessAuto" error:error]) return NO;
    }
    NSDictionary *restored=[self snapshot:error];
    if (!restored || [restored[@"automatic"] boolValue] != [original[@"automatic"] boolValue] ||
        fabs([restored[@"minimum"] doubleValue]-[original[@"minimum"] doubleValue])>1e-4 ||
        (![original[@"automatic"] boolValue] && fabs([restored[@"level"] doubleValue]-[original[@"level"] doubleValue])>MAX(.002,[self levelTolerance])))
        return fail(error,@"尚未确认原有亮度已恢复，已保留恢复记录。");
    NSMutableDictionary *next=[_state mutableCopy]; [next removeObjectForKey:@"original"];
    if (_intel) {
        [next removeObjectForKey:@"editBaseline"];
        [next removeObjectForKey:@"ambientClamp"];
        _brightIntelAmbient=nil;
        _brightIntelMilliNits=0;
    }
    if (![self writeState:next error:error]) return NO;
    [self wakeOnRemovalIfNeeded:YES];
    _beforePreview=nil;
    return released;
}

// TouchBarServer takes the dim timeout from the built-in keyboard. The
// framework can be missing on older systems; the live panel guard still runs.
- (double)nativeIdleDimSeconds {
    Class cls=NSClassFromString(@"KeyboardBrightnessClient");
    if (!methodMatches(cls,@selector(copyKeyboardBacklightIDs),"@16@0:8") ||
        !methodMatches(cls,@selector(isKeyboardBuiltIn:),"B24@0:8Q16") ||
        !methodMatches(cls,@selector(idleDimTimeForKeyboard:),"d24@0:8Q16")) return 60;
    if (!_keyboardBrightness) _keyboardBrightness=[cls new];
    for (NSNumber *kid in [_keyboardBrightness copyKeyboardBacklightIDs]) {
        if (![kid isKindOfClass:NSNumber.class] || ![_keyboardBrightness isKeyboardBuiltIn:kid.unsignedLongLongValue]) continue;
        double seconds=[_keyboardBrightness idleDimTimeForKeyboard:kid.unsignedLongLongValue];
        if (isfinite(seconds) && seconds>=1.0 && seconds<=60) return seconds;
    }
    return 60;
}

- (BOOL)restoreLitBrightnessAt:(double)now error:(NSError **)error {
    if (now<_nextDimRepair) return YES;
    if (![self refresh:error]) return NO;
    if (_panelPowerState<=0 || _dimmingStep==4 || _currentNits>=self.savedFloor || ![self canWakePanel]) return YES;
    // An acknowledged command can leave the physical output unchanged. Wait
    // for a fresh powered reading before escalating from the same dim step
    // to the normal step. Back off if neither operation restores luminance.
    NSUInteger attempt=_litRepairAttempts;
    _litRepairAttempts=MIN(attempt+1,4U);
    _nextDimRepair=now+0.4*(1U<<attempt);
    _nextHealthCheck=0;
    if (!attempt && methodMatches([_dimming class],@selector(dimToStep:withPeriod:andCoefficient:),"B32@0:8q16f24f28") &&
        [_dimming dimToStep:MAX(1,_dimmingStep) withPeriod:0.0f andCoefficient:1.0f]) return YES;
    if (![self refresh:error]) return NO;
    if (_panelPowerState<=0 || _dimmingStep==4 || _currentNits>=self.savedFloor || ![self canWakePanel]) return YES;
    if (![_dimming dimToStep:1 withPeriod:0.0f]) return fail(error,@"系统暂未接受亮屏调光保护请求。");
    return attempt<2 || fail(error,@"触控栏驱动读数仍低于下限，助手会自动重试。");
}

// Content blanking and the driver's dimming step are independent. Wait for
// TouchBarServer to blank content. Some hosts then reset their step to 0.
// A successful write is provisional until a later driver sample confirms it.
- (BOOL)maintainBlackHoldAt:(double)now error:(NSError **)error {
    if (now<_nextHoldAttempt) return YES;
    if (![self refresh:error]) return NO;
    if (_panelPowerState<0 || ![self canWakePanel] || [self idleSeconds]<5 || !self.rendererIdle) return YES;
    if (_panelPowerState>0 && _dimmingStep!=4 && _currentNits>=self.savedFloor) return YES;
    if (_panelPowerState!=0 && _dimmingStep!=4 && !_heldStep) return YES;
    // Bound all attempts per idle interval, including commands acknowledged
    // by the service but ignored by the display. Do not cycle power in a loop.
    if (_holdAttempts>=3) return fail(error,@"未能确认息屏防闪已生效，等待触控栏恢复。");
    NSInteger target=_holdAttempts<2 ? 2 : 1;
    _nextHoldAttempt=now+0.5*(1U<<_holdAttempts++);
    _nextHealthCheck=0;
    if (![_dimming dimToStep:target withPeriod:0.0f andCoefficient:1.0f])
        return fail(error,@"系统未接受息屏防闪请求。");
    _heldStep=target;
    _holdConfirmed=NO;
    return YES;
}

- (BOOL)handleDirectSleepAt:(double)now error:(NSError **)error {
    double idle=[self idleSeconds];
    BOOL newInput=_previousIdle>=0 && idle<_previousIdle;
    BOOL freshInput=idle<1.5 || (_previousIdle<0 && idle<5) || newInput;
    if (newInput && _previousIdle>=3 && _wakeAttempts>=3 && now>=_nextWakeAttempt+15)
        _wakeAttempts=0;
    _previousIdle=idle;
    if (now>=_nextKeyboardCheck || !_idleCutoff) {
        // Leave time for the zero-period cutoff before the native fade begins.
        _nativeDimTime=[self nativeIdleDimSeconds];
        _idleCutoff=MIN(50.0,_nativeDimTime-MIN(1.0,_nativeDimTime/2.0));
        _nextKeyboardCheck=now+5.0;
    }

    BOOL dimming=(_dimmingStep==2 || _dimmingStep==3);
    BOOL underFloor=_panelPowerState>0 && _currentNits<self.savedFloor && !_previewing;
    BOOL low=underFloor && (dimming || _currentNits+2<self.savedFloor);
    if (!underFloor) { _litRepairAttempts=0; _nextDimRepair=0; }
    BOOL hold=self.blackHoldEnabled;
    if (hold) {
        BOOL blank=self.rendererIdle;
        // Remote or synthetic input can reset HID idle time indefinitely
        // while the renderer stays blank. Never rearm the write budget on
        // idle time alone. Wait for the renderer to leave its idle state.
        if (!blank && (_holdAttempts || _heldStep)) [self clearBlackHold];
        if (_heldStep && _dimmingStep!=_heldStep) _heldStep=0;
        if (blank && !_previewing && (_panelPowerState==0 || _dimmingStep==4 || _heldStep)) {
            _wakeAttempts=0; _nextWakeAttempt=0; _lowReadings=0;
            if (_panelPowerState>0 && _dimmingStep!=4 && !underFloor) {
                if (!_holdConfirmed && now>=_nextHoldAttempt) {
                    _holdConfirmed=YES;
                    NSLog(@"息屏防闪已回读：图标隐藏，驱动档位 %ld，通电读数 %ld 尼特。",
                          (long)_dimmingStep,(long)_currentNits);
                }
                return YES;
            }
            if (_holdAttempts>=3 && now>=_nextHoldAttempt)
                return fail(error,@"未能确认息屏防闪已生效，等待触控栏恢复。");
            if (idle<5 || freshInput) return YES;
            return [self maintainBlackHoldAt:now error:error];
        }
        if (!freshInput && !_previewing && !(_wakeAttempts && idle<8)) {
            _wakeAttempts=0; _nextWakeAttempt=0; _lowReadings=0;
            // While icons are still rendered, compensate the ordinary dim
            // step without cutting power or interfering with native blanking.
            return !low || [self restoreLitBrightnessAt:now error:error];
        }
    }
    if (_directSleepSuspended) {
        // A complete native sleep and physical wake permits another direct
        // cutoff. A stale logical awake step alone must never rearm it.
        if (_panelPowerState>0 && _dimmingStep<=1) {
            if (_sawNativeOff) {
                _directSleepSuspended=NO;
                _offAttempts=0;
                _sawNativeOff=NO;
            }
            _sawLitAfterSuspension=YES;
        } else if (_sawLitAfterSuspension && _panelPowerState==0 && _dimmingStep==4) {
            _sawNativeOff=YES;
        }
    }
    if (newInput) { _offAttempts=0; _nextOffAttempt=0; }
    BOOL cutoff=!hold &&
        (idle>=_idleCutoff || (!freshInput && (dimming || low) && (!_wakeAttempts || idle>=8)));
    if (cutoff) {
        _wakeAttempts=0; _nextWakeAttempt=0; _lowReadings=0;
        if (_panelPowerState==0) { _offAttempts=0; return YES; }
        if (_panelPowerState<0) return YES;
        if (_directSleepSuspended)
            return !underFloor || [self restoreLitBrightnessAt:now error:error];
        if (now<_nextOffAttempt || (_dimmingStep==4 && !low)) return YES;
        if (![self refresh:error]) return NO;
        if (_panelPowerState<=0 || ![self canWakePanel]) return YES;
        if (_offAttempts>=3) {
            _directSleepSuspended=YES;
            _sawLitAfterSuspension=NO; _sawNativeOff=NO;
            return !underFloor || [self restoreLitBrightnessAt:now error:error];
        }
        _nextOffAttempt=now+(0.5*(1U<<_offAttempts++));
        _nextHealthCheck=0;
        if (![_dimming dimToStep:4 withPeriod:0.0f]) return fail(error,@"触控栏直接息屏失败。");
        _switchedOff=YES;
    } else if (![self needsWake]) {
        if (_panelPowerState>0) {
            _wakeAttempts=0; _nextWakeAttempt=0; _switchedOff=NO;
            if (low && _protectionActive) return [self restoreLitBrightnessAt:now error:error];
        }
    } else if (freshInput || (_wakeAttempts && idle<8)) {
        if (![self requestWakeAt:now error:error]) return NO;
    }
    return YES;
}

- (void)suspendForSleep {
    [self clearBlackHold];
    [self clearIntelRetry];
    _nextHealthCheck=0;
    _nextMinimumCheck=0;
    // Keep the snapshot. Never attempt a rollback while displays are sleeping.
    _previewing=NO;
}

- (BOOL)tick:(NSError **)error {
    double now=[self uptime];
    BOOL health=now>=_nextHealthCheck;
    if (!_intel) return [self pollAt:now health:health error:error];
    if (health) {
        NSError *failure=nil;
        _nextHealthCheck=now+(self.savedFloor ? 0.4 : 1.0);
        if (![self pollAt:now health:YES error:&failure] && !failure)
            fail(&failure,@"Intel 亮度助手尚未确认设备状态。");
        _lastIntelPollError=failure;
    }
    if (_lastIntelPollError && error) *error=_lastIntelPollError;
    return _lastIntelPollError==nil;
}

// Quitting an older agent restores the previous CoreBrightness settings.
// When launched on a blank bar, prime its dedicated display before wake.
// Use the saved floor and system setpoint only, never the off-state marker.
- (BOOL)prepareSleepingMinimum:(NSError **)error {
    if (![self rangeCheck:self.savedFloor error:error]) return NO;
    NSDictionary *current=[self snapshot:error];
    if (!current || ![self rememberOriginal:error]) return NO;
    double minimum=MAX([self levelForNits:self.savedFloor],[_state[@"original"][@"minimum"] doubleValue]);
    if ([current[@"automatic"] boolValue] || [current[@"level"] doubleValue]+1e-5<minimum ||
        fabs([current[@"minimum"] doubleValue]-minimum)>1e-5) {
        if (![self manualLevel:MAX(minimum,[current[@"level"] doubleValue]) minimum:minimum error:error]) return NO;
        current=[self snapshot:error];
        if (!current) return NO;
    }
    return (![current[@"automatic"] boolValue] && [current[@"minimum"] doubleValue]+1e-4>=minimum &&
            [current[@"level"] doubleValue]+1e-4>=minimum) ||
        fail(error,@"系统尚未确认唤醒时的亮度下限。");
}

- (BOOL)pollAt:(double)now health:(BOOL)health error:(NSError **)error {
    NSInteger previousStep=_dimmingStep;
    BOOL refreshed=health || !_display;
    if (refreshed) {
        if (![self refresh:error]) {
            _protectionActive=NO;
            if (_intel) [self clearIntelRetry];
            return NO;
        }
        if (!_intel) _nextHealthCheck=now+1.0;
    } else {
        _dimmingStep=[self readDimmingStep];
    }
    // The native dim step can change before CurrentNits starts its fade.
    // While using native sleep, observe that transition at the main timer's
    // cadence, including the tick on which the logical step first changes.
    if (!_intel && (_directSleepSuspended || self.blackHoldEnabled) && self.savedFloor &&
        (_dimmingStep==2 || _dimmingStep==3 || _dimmingStep==4)) {
        if (_dimmingStep!=previousStep) _watchDimUntil=now+1.0;
        if (!refreshed && now<_watchDimUntil && ![self refresh:error]) return NO;
    }
    if (_previewing && (now>=_previewDeadline || _dimmingStep>=2 || (!_intel && _panelPowerState==0)))
        _previewing=NO;
    if (_intel) {
        if (![self canWakePanel] || ![self intelSessionAllowsCorrection]) {
            [self clearIntelRetry];
            _previewing=NO;
            return YES;
        }
        if (_dimmingStep==4) { [self clearIntelRetry]; _ownedIntelStep=0; return YES; }
        if (_previewing) return YES;
        // Recover the baseline on an active report. While dimmed the saved
        // floor still applies, including during an interrupted preview.
        if (_beforePreview && _dimmingStep==1 && ![self cancelPreview:error]) return NO;
        if (self.savedFloor) {
            if ([self requireIntelActive:nil] && !_previewing && !_beforePreview) {
                if (![self rememberOriginal:error] || ![self updateIntelAutoPolicy:self.savedFloor editing:NO error:error] ||
                    ![self updateIntelAmbientHandoff:self.savedFloor error:error]) return NO;
            }
            return [self protectIntelFloorAt:now error:error];
        }
        if (_dimmingStep!=1) return YES;
    } else {
        if (self.blackHoldEnabled && health && ![self canWakePanel]) {
            [self clearBlackHold];
            return YES;
        }
        if (health && !_previewing && !_beforePreview && self.savedFloor && _panelPowerState==0 &&
            now>=_nextMinimumCheck && [self canWakePanel]) {
            _nextMinimumCheck=now+30;
            if (![self prepareSleepingMinimum:error]) return NO;
        }
        // A timed-out slider value can be far below the floor. Roll it back
        // before interpreting that value as a new native idle fade.
        if (!_previewing && _beforePreview && _panelPowerState>0 && _dimmingStep<=1) {
            if (![self canWakePanel]) return YES;
            if (![self cancelPreview:error] || ![self refresh:error]) return NO;
        }
        // The native dim command precedes the first sub-floor sample. Stop
        // that ramp at its onset instead of waiting until it crosses the floor.
        // This one-shot request preserves the step and never changes power.
        if (self.blackHoldEnabled && !_previewing && _dimmingStep!=previousStep &&
            (_dimmingStep==2 || _dimmingStep==3) && _panelPowerState>0 &&
            _currentNits>=self.savedFloor && [self idleSeconds]>=5 && [self canWakePanel] &&
            !self.rendererIdle && [self refresh:nil] && _panelPowerState>0 &&
            (_dimmingStep==2 || _dimmingStep==3)) {
            [_dimming dimToStep:_dimmingStep withPeriod:0.0f andCoefficient:1.0f];
            _nextHealthCheck=0;
        }
        if (![self handleDirectSleepAt:now error:error]) return NO;
        if (_panelPowerState<=0 || _dimmingStep==4) return YES;
        if ((health || !_protectionActive || _beforePreview) && ![self canWakePanel]) return YES;
    }
    if (!_previewing && _beforePreview && ![self cancelPreview:error]) return NO;
    if (!_previewing && self.savedFloor && (!_protectionActive || health)) {
        if (![self rememberOriginal:error]) return NO;
        NSDictionary *current=[self snapshot:error];
        if (!current) return NO;
        double minimum=MAX([self levelForNits:self.savedFloor],[_state[@"original"][@"minimum"] doubleValue]);
        if (!_protectionActive || [current[@"automatic"] boolValue] ||
            [current[@"level"] doubleValue]+[self levelTolerance]<minimum ||
            fabs([current[@"minimum"] doubleValue]-minimum)>1e-5) {
            // Crash recovery may find a calibration preview active. Use its pre-session baseline.
            double ref=_protectionActive?[current[@"level"] doubleValue]:[_state[@"original"][@"level"] doubleValue];
            if (![self applyFloor:self.savedFloor reference:ref error:error]) return NO;
        } else if ([self idleSeconds]<50 && ![self needsWake] && _panelPowerState>0 &&
                   _currentNits<self.savedFloor && self.savedFloor-_currentNits<=2) {
            // Only correct panel quantization near the floor. A power-off marker
            // or a stale reading must never ratchet the setpoint to maximum.
            if (++_lowReadings>=2) {
                double level=[current[@"level"] doubleValue];
                double target=MIN(1.0,minimum+3.0/(_panelMax-_panelMin));
                if (target>level+1e-6 && ![self manualLevel:target minimum:minimum error:error]) return NO;
                _lowReadings=0;
            }
        } else {
            _lowReadings=0;
        }
    } else if (health && !_previewing && !self.savedFloor && _state[@"original"]) {
        // Interrupted first calibration: no value was confirmed.
        if (![self restore:error]) return NO;
    }
    return YES;
}
@end
