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
- (BOOL)dimToStep:(long long)step withPeriod:(float)period andCoefficient:(float)coefficient;
- (long long)getDimmingStep;
- (BOOL)dimToStep:(long long)step withPeriod:(float)period;
- (id)copyPropertyForKey:(id)key andDisplay:(unsigned long long)display;
- (BOOL)setProperty:(id)value withKey:(id)key andDisplay:(unsigned long long)display;
@end

static BOOL fail(NSError **error, NSString *reason) {
    if (error) *error = [NSError errorWithDomain:@"TouchBarDirectSleep" code:1 userInfo:@{NSLocalizedDescriptionKey:reason}];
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
    id _brightness, _dimming;
    int _display;
    io_registry_entry_t _panel;
    double _panelMin, _panelMax;
    NSInteger _currentNits, _dimmingStep, _panelPowerState;
    BOOL _previewing, _switchedOff, _protectionActive, _directSleepSuspended;
    double _previousIdle, _nextHealthCheck;
    unsigned int _lowReadings, _wakeAttempts;
    NSInteger _rejectedIntelFloor;
    uint32_t _rejectedIntelMilliNits;
    double _nextWakeAttempt;
    NSInteger _systemStep;
    NSUInteger _intelDimAttempts;
    double _nextIntelDimAttempt, _intelNormalSince;
    NSError *_intelDimError, *_lastIntelPollError;
    NSDictionary *_beforePreview;
}

// Use the hardware model so an x86_64 process under Rosetta still selects
// the Apple Silicon backend. Intel models must also pass the HID device probe.
- (TBIntelHID *)newIntelBackend {
    char model[64]={0}; size_t length=sizeof(model);
    if (sysctlbyname("hw.model",model,&length,NULL,0)) return nil;
    int family=0, variant=0, consumed=0;
    if (sscanf(model,"MacBookPro%d,%d%n",&family,&variant,&consumed)!=2 || model[consumed] ||
        family<13 || family>16) return nil;
    return [TBIntelHID new];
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
    return step>=1 && step<=4 ? step : -1;
}

- (NSInteger)intelDimmingStep {
    NSInteger hid=_intel.powerStep;
    _systemStep=[self intelSystemDimmingStep];
    // Firmware and TouchBarServer can observe a transition at different times.
    // A reported OFF takes precedence even if the other source still reports dim.
    if (hid==4 || _systemStep==4) return 4;
    if (hid==2 || hid==3) return hid;
    if (_systemStep==2 || _systemStep==3) return _systemStep;
    return (hid==1 || _systemStep==1) ? 1 : -1;
}

- (NSDictionary *)intelDiagnostics {
    if (!_intel) return @{};
    return @{@"hidStep":@(_intel.powerStep), @"systemStep":@(_systemStep),
             @"rawFactorPermille":@(_intel.attenuationPermille),
             @"reportedMilliNits":@(_intel.currentMilliNits), @"automatic":@(_intel.isAutomatic)};
}

- (BOOL)intelSessionAllowsCorrection {
    NSDictionary *session=CFBridgingRelease(CGSessionCopyCurrentDictionary());
    return [session[(__bridge NSString *)kCGSessionOnConsoleKey] boolValue] &&
           ![session[@"CGSSessionScreenIsLocked"] boolValue];
}

- (BOOL)leaveIntelDimStep:(NSError **)error {
    // A DFR dimming step command does not synthesize input or call turnOn.
    // Where supported, explicitly restore the normal factor with the normal step.
    if (methodMatches([_dimming class], @selector(dimToStep:withPeriod:andCoefficient:), "B32@0:8q16f24f28")) {
        if ([_dimming dimToStep:1 withPeriod:0.0f andCoefficient:1.0f]) return YES;
    } else if (methodMatches([_dimming class], @selector(dimToStep:withPeriod:), "B28@0:8q16f24")) {
        if ([_dimming dimToStep:1 withPeriod:0.0f]) return YES;
    }
    return fail(error,@"系统未接受 Intel 触控栏的调暗保护请求。");
}

- (BOOL)needsIntelDimCorrection {
    // At normal step, use the coefficient only as a risk estimate. Both sources
    // must confirm that the panel is active. Zero can be an off transition.
    NSInteger factor=_intel.attenuationPermille;
    return _dimmingStep==2 || _dimmingStep==3 ||
           (_dimmingStep==1 && _intel.powerStep==1 && _systemStep==1 && factor>0 && factor<1000 &&
            (uint64_t)_intel.currentMilliNits*(NSUInteger)factor < (uint64_t)self.savedFloor*1000000);
}

- (BOOL)protectIntelDimStepAt:(double)now error:(NSError **)error {
    if (![self needsIntelDimCorrection]) {
        if (_dimmingStep==4 || (_intelNormalSince>0 && now-_intelNormalSince>=2)) {
            _intelDimAttempts=0;
            _nextIntelDimAttempt=0;
        }
        if (!_intelNormalSince) _intelNormalSince=now;
        _intelDimError=nil;
        return YES;
    }
    _intelNormalSince=0;
    if (!self.savedFloor || _previewing || ![self canWakePanel] || ![self intelSessionAllowsCorrection]) return YES;
    if (now>=_nextIntelDimAttempt && _intelDimAttempts<3) {
        // Recheck immediately before the write. The native off timer remains
        // in charge and can expire between two regular samples.
        if (![self refresh:error]) return NO;
        if (![self needsIntelDimCorrection] || ![self canWakePanel] || ![self intelSessionAllowsCorrection]) return YES;
        _nextIntelDimAttempt=now+(1U<<_intelDimAttempts);
        _intelDimAttempts++;
        _intelDimError=nil;
        NSError *rejection=nil;
        if (![self leaveIntelDimStep:&rejection]) _intelDimError=rejection;
    } else if (_intelDimAttempts>=3 && now>=_nextIntelDimAttempt && !_intelDimError) {
        NSError *unconfirmed=nil;
        fail(&unconfirmed,@"Intel 触控栏持续报告调暗，暂时无法确认下限保护。请使用安装包中的亮度诊断记录状态。");
        _intelDimError=unconfirmed;
    }
    if (_intelDimError && error) *error=_intelDimError;
    return _intelDimError==nil;
}

- (BOOL)connect:(NSError **)error {
    if (_loadError) { if (error) *error = _loadError; return NO; }
    if (_intel) {
        if (![_intel refresh:error]) return NO;
        _panelMin=_intel.minimumMilliNits/1000.0;
        _panelMax=_intel.maximumMilliNits/1000.0;
        _currentNits=(NSInteger)lround(_intel.currentMilliNits/1000.0);
        _dimmingStep=[self intelDimmingStep];
        if (_dimmingStep<0) {
            _dimming=nil;
            return fail(error,@"无法确认 Intel 触控栏的调光状态。请轻触唤亮后重试。");
        }
        return YES;
    }
    if (!_brightness) {
        char model[64]={0}; size_t length=sizeof(model);
        if (sysctlbyname("hw.model",model,&length,NULL,0) || (strcmp(model,"MacBookPro17,1") && strcmp(model,"Mac14,7")))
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
        _brightness=nil; _dimming=nil; _display=0;
        _protectionActive=NO;
        return fail(error,@"系统暂时无法识别触控栏显示器。");
    }
    if (_display != display) {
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
    _dimmingStep=[_dimming getDimmingStep];
    // After TouchBarServer restarts the logical step may be zero while
    // backlight-dfr is already reporting a valid powered-on or off state.
    return _dimmingStep==1 || _dimmingStep==2 || _dimmingStep==4 ||
           (_dimmingStep==0 && _panelPowerState>=0) || fail(error,@"触控栏暂未就绪，请稍后重试。");
}
- (BOOL)requireIntelActive:(NSError **)error {
    return !_intel || (_dimmingStep==1 && [self canWakePanel] && [self intelSessionAllowsCorrection]) || fail(error,@"触控栏正在息屏或调暗，请先轻触唤亮再试。");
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
- (BOOL)applyFloor:(NSInteger)nits reference:(double)reference error:(NSError **)error {
    if (![self rangeCheck:nits error:error] || ![self rememberOriginal:error]) return NO;
    NSDictionary *original=_state[@"original"];
    double minimum=MAX([self levelForNits:nits],[original[@"minimum"] doubleValue]);
    double desired=MAX(minimum,reference);
    uint32_t target=(uint32_t)nits*1000;
    // A preview temporarily takes manual control. Give the original
    // automatic controller back the panel before evaluating its own level.
    if (_intel && [_beforePreview[@"automatic"] boolValue] && !_intel.isAutomatic) {
        if (![self requireIntelActive:error] || ![_intel setAutomatic:error] ||
            ![self refresh:error] || ![self requireIntelActive:error]) return NO;
    }
    BOOL useAutomatic=_intel && _intel.isAutomatic && (!_beforePreview || [_beforePreview[@"automatic"] boolValue]);
    if (useAutomatic) desired=minimum;
    BOOL autoMeetsFloor=useAutomatic && _intel.currentMilliNits>=target;
    if (!autoMeetsFloor && ![self manualLevel:desired minimum:minimum error:error]) return NO;
    // Transport tolerates quantization; the floor comparison uses the full
    // milli-nit report. A rounded UI value can conceal a sub-threshold panel.
    if (_intel && _intel.currentMilliNits<target) {
        uint32_t corrected=MIN(_intel.maximumMilliNits,target+MIN(2000U,target-_intel.currentMilliNits));
        double level=(corrected/1000.0-_panelMin)/(_panelMax-_panelMin);
        if (![self manualLevel:level minimum:minimum error:error]) return NO;
        if (_intel.currentMilliNits<target) {
            _rejectedIntelFloor=nits;
            _rejectedIntelMilliNits=_intel.currentMilliNits;
            return fail(error,@"Intel 触控栏的亮度读数仍低于所选下限。");
        }
    }
    _rejectedIntelFloor=0;
    _protectionActive=YES; _lowReadings=0;
    return YES;
}

// Capture the value to roll back to for BOTH direct Save and slider preview.
// Do not conflate this per-edit snapshot with the original setting kept for uninstall.
- (BOOL)beginEdit:(NSError **)error {
    if (_beforePreview) return YES;
    NSDictionary *before=[self snapshot:error];
    if (!before) return NO;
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
    if (![self refresh:error] || ![self rangeCheck:nits error:error] || ![self beginEdit:error]) return NO;
    _previewing=YES; _protectionActive=NO; _lowReadings=0;
    if (![self manualLevel:[self levelForNits:nits] minimum:0 error:error]) {
        [self cancelPreview:nil];
        return NO;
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
    double reference=[_state[@"original"][@"level"] doubleValue];
    double preEdit=[_beforePreview[@"level"] doubleValue];
    // An independent bright setpoint survives calibration. If the current level
    // was supplied by the old floor, selecting a lower one releases that bound.
    if (_intel) {
        double previousFloor=[self levelForNits:self.savedFloor];
        BOOL atPreviousFloor=self.savedFloor>0 && fabs(preEdit-previousFloor)*(_panelMax-_panelMin)<0.0005;
        reference=atPreviousFloor ? MIN(reference,preEdit) : preEdit;
    } else if (!self.savedFloor || preEdit>[self levelForNits:self.savedFloor]+1.0/(_panelMax-_panelMin)) {
        reference=MAX(reference,preEdit);
    }
    if (![self applyFloor:nits reference:reference error:error]) {
        [self cancelPreview:nil];
        return NO;
    }
    NSDictionary *applied=[self snapshot:error];
    if (![self refresh:error] || [self needsWake]) {
        [self cancelPreview:nil];
        return fail(error,@"触控栏尚未亮起，未保存本次下限。");
    }
    double required=MAX([self levelForNits:nits],[_state[@"original"][@"minimum"] doubleValue]);
    if (!applied || (!_intel && [applied[@"automatic"] boolValue]) || (_intel && _intel.currentMilliNits<(uint32_t)nits*1000) || (!_intel && [applied[@"minimum"] doubleValue]+1e-4<required) ||
        [applied[@"level"] doubleValue]+MAX(1e-4,[self levelTolerance])<required) {
        [self cancelPreview:nil];
        return fail(error,@"系统尚未确认亮度下限，请稍后重试。");
    }
    NSMutableDictionary *next=[_state mutableCopy]; next[@"floor"]=@(nits);
    if (_intel) [next removeObjectForKey:@"editBaseline"];
    if (![self writeState:next error:error]) {
        [self cancelPreview:nil];
        return NO;
    }
    _previewing=NO; _beforePreview=nil;
    return YES;
}
- (BOOL)cancelPreview:(NSError **)error {
    if (!_beforePreview) return YES;
    _previewing=NO;
    if (!self.savedFloor) return [self restore:error];
    if (![self refresh:error]) return NO;
    double reference=[_beforePreview[@"level"] doubleValue];
    BOOL ok=[self applyFloor:self.savedFloor reference:reference error:error];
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
    if (_dimmingStep==2 || _dimmingStep==4) return YES;
    return _panelPowerState==0;
}
- (double)idleSeconds {
    return CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState,kCGAnyInputEventType);
}
- (double)uptime { return NSProcessInfo.processInfo.systemUptime; }

- (BOOL)canWakePanel {
    if (CGDisplayIsAsleep(CGMainDisplayID())) return NO;
    io_service_t root=IOServiceGetMatchingService(kIOMasterPortDefault,IOServiceMatching("IOPMrootDomain"));
    if (!root) return NO;
    NSNumber *closed=CFBridgingRelease(IORegistryEntryCreateCFProperty(root,CFSTR("AppleClamshellState"),NULL,0));
    IOObjectRelease(root);
    return [closed isKindOfClass:NSNumber.class] && !closed.boolValue;
}
- (BOOL)wakePanel:(NSError **)error {
    return [_dimming dimToStep:1 withPeriod:0.0f] || fail(error,@"系统暂未接受触控栏唤醒请求。");
}

// A dimming step acknowledgement can precede or disagree with physical power.
// Retry a missed wake on fresh input, without repeatedly raising brightness.
- (BOOL)requestWakeAt:(double)now error:(NSError **)error {
    if (_intel) return [self requireIntelActive:error];
    if (now<_nextWakeAttempt || ![self canWakePanel]) return YES;
    if (_wakeAttempts>=3) {
        if (_switchedOff && _panelPowerState==0) _directSleepSuspended=YES;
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
    NSDictionary *original=_state[@"original"];
    if (!original) { [self wakeOnRemovalIfNeeded:self.savedFloor>0]; return YES; }
    if (![self connect:error]) return NO;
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
    if (_intel) [next removeObjectForKey:@"editBaseline"];
    if (![self writeState:next error:error]) return NO;
    [self wakeOnRemovalIfNeeded:YES];
    _beforePreview=nil;
    return YES;
}

- (BOOL)handleDirectSleepAt:(double)now error:(NSError **)error {
    double idle=[self idleSeconds];
    BOOL newInput=_previousIdle>=0 && idle<_previousIdle;
    BOOL freshInput=idle<1.5 || (_previousIdle<0 && idle<5) || newInput;
    if (newInput && _previousIdle>=3 && _wakeAttempts>=3 && now>=_nextWakeAttempt+15) {
        // A separate interaction can start another bounded attempt after a hardware stall.
        _wakeAttempts=0;
    }
    _previousIdle=idle;
    if (idle>=50 || (_dimmingStep==2 && !freshInput && (!_wakeAttempts || idle>=8))) {
        _wakeAttempts=0; _nextWakeAttempt=0; _lowReadings=0;
        BOOL activeOrDimming=(_panelPowerState!=0 || _dimmingStep==2);
        if (!_directSleepSuspended && activeOrDimming && _dimmingStep!=4 && [self canWakePanel]) {
            if (![_dimming dimToStep:4 withPeriod:0.0f]) return fail(error,@"触控栏直接息屏失败。");
            _switchedOff=YES;
        }
    } else if (![self needsWake]) {
        if (_panelPowerState>0) {
            _wakeAttempts=0; _nextWakeAttempt=0; _switchedOff=NO;
        }
    } else if (freshInput || (_wakeAttempts && idle<8)) {
        if (![self requestWakeAt:now error:error]) return NO;
    }
    return YES;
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

- (BOOL)pollAt:(double)now health:(BOOL)health error:(NSError **)error {
    if (health || !_display) {
        if (![self refresh:error]) { _protectionActive=NO; return NO; }
        if (!_intel) _nextHealthCheck=now+1.0;
    } else {
        _dimmingStep=[_dimming getDimmingStep];
    }
    if (_intel) {
        if (![self canWakePanel] || ![self intelSessionAllowsCorrection]) {
            _intelDimError=nil;
            return YES;
        }
        if (![self protectIntelDimStepAt:now error:error]) return NO;
        if (_dimmingStep!=1) { _rejectedIntelFloor=0; return YES; }
    } else if (![self handleDirectSleepAt:now error:error]) return NO;
    if (!_previewing && _beforePreview && ![self cancelPreview:error]) return NO;
    if (!_previewing && self.savedFloor && (!_protectionActive || health)) {
        if (![self rememberOriginal:error]) return NO;
        NSDictionary *current=[self snapshot:error];
        if (!current) return NO;
        // Retry on explicit calibration, changed readback, or a new wake. An
        // unreachable hardware level must not cause repeated writes each tick.
        if (_intel && _rejectedIntelFloor==self.savedFloor && _intel.currentMilliNits==_rejectedIntelMilliNits &&
            ![current[@"automatic"] boolValue]) return fail(error,@"Intel 触控栏的亮度读数仍低于所选下限。");
        _rejectedIntelFloor=0;
        if (_intel) {
            if (![self rangeCheck:self.savedFloor error:error]) return NO;
            if (_intel.currentMilliNits<(uint32_t)self.savedFloor*1000)
                return [self applyFloor:self.savedFloor reference:[current[@"level"] doubleValue] error:error];
            _protectionActive=YES;
            return YES;
        }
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
