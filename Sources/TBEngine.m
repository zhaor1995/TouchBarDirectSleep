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
    NSInteger _rejectedIntelFloor, _rejectedIntelReading;
    double _nextWakeAttempt;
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
                (!state[@"floor"] || [state[@"floor"] isKindOfClass:NSNumber.class])) {
                _state = state;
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

- (NSInteger)intelDimmingStep {
    NSInteger step=_intel.powerStep;
    if (step>=1 && step<=4) return step;
    // On firmware that only accepts output report 1, ask the native DFR
    // service for its logical idle state. Never send a power command to it.
    static dispatch_once_t once;
    dispatch_once(&once,^{
        dlopen("/System/Library/PrivateFrameworks/DFRBrightness.framework/DFRBrightness",RTLD_NOW);
    });
    if (!_dimming) {
        Class d=NSClassFromString(@"DFRBrightnessClient");
        if (!methodMatches(d,@selector(getDimmingStep),"q16@0:8")) return -1;
        _dimming=[d new];
    }
    step=[_dimming getDimmingStep];
    return step>=1 && step<=4 ? step : -1;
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
        // enforces the floor while active and leaves native idle untouched.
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
    return !_intel || (_dimmingStep==1 && [self canWakePanel]) || fail(error,@"触控栏正在息屏或调暗，请先轻触唤亮再试。");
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
    if (![self manualLevel:desired minimum:minimum error:error]) return NO;
    // A HID command can round down within its transport tolerance. For a
    // floor (unlike a preview), require the displayed integer nits to meet it.
    if (_intel && lround(_intel.currentMilliNits/1000.0)<nits) {
        uint32_t target=(uint32_t)nits*1000;
        uint32_t corrected=MIN(_intel.maximumMilliNits,target+MIN(2000U,target-_intel.currentMilliNits));
        double level=(corrected/1000.0-_panelMin)/(_panelMax-_panelMin);
        if (![self manualLevel:level minimum:minimum error:error]) return NO;
        NSInteger measured=lround(_intel.currentMilliNits/1000.0);
        if (measured<nits) {
            _rejectedIntelFloor=nits;
            _rejectedIntelReading=measured;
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
    if (!_state[@"original"]) {
        NSMutableDictionary *next=[_state mutableCopy]; next[@"original"]=before;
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
    if (!self.savedFloor || preEdit>[self levelForNits:self.savedFloor]+1.0/(_panelMax-_panelMin)) {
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
    if (!applied || [applied[@"automatic"] boolValue] || (_intel && _currentNits<nits) || (!_intel && [applied[@"minimum"] doubleValue]+1e-4<required) ||
        [applied[@"level"] doubleValue]+MAX(1e-4,[self levelTolerance])<required) {
        [self cancelPreview:nil];
        return fail(error,@"系统尚未确认亮度下限，请稍后重试。");
    }
    NSMutableDictionary *next=[_state mutableCopy]; next[@"floor"]=@(nits);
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
    if (_intel && !health) return YES;
    if (health || !_display) {
        if (![self refresh:error]) { _protectionActive=NO; return NO; }
        _nextHealthCheck=now+1.0;
    } else {
        _dimmingStep=[_dimming getDimmingStep];
    }
    if (_intel) {
        // Trust the hardware dimming state, including immediately after wake.
        // There is no power or dimming write on the Intel path.
        if (_dimmingStep!=1) { _rejectedIntelFloor=0; return YES; }
    } else if (![self handleDirectSleepAt:now error:error]) return NO;
    if (!_previewing && _beforePreview && ![self cancelPreview:error]) return NO;
    if (!_previewing && self.savedFloor && (!_protectionActive || health)) {
        if (![self rememberOriginal:error]) return NO;
        NSDictionary *current=[self snapshot:error];
        if (!current) return NO;
        // Retry on explicit calibration, changed readback, or a new wake. An
        // unreachable hardware level must not cause repeated writes each tick.
        if (_intel && _rejectedIntelFloor==self.savedFloor && _currentNits==_rejectedIntelReading &&
            ![current[@"automatic"] boolValue]) return fail(error,@"Intel 触控栏的亮度读数仍低于所选下限。");
        _rejectedIntelFloor=0;
        double minimum=MAX([self levelForNits:self.savedFloor],[_state[@"original"][@"minimum"] doubleValue]);
        if (!_protectionActive || [current[@"automatic"] boolValue] || (_intel && _currentNits<self.savedFloor) ||
            [current[@"level"] doubleValue]+[self levelTolerance]<minimum ||
            (!_intel && fabs([current[@"minimum"] doubleValue]-minimum)>1e-5)) {
            // Crash recovery may find a calibration preview active. Use its pre-session baseline.
            double ref=_protectionActive?[current[@"level"] doubleValue]:[_state[@"original"][@"level"] doubleValue];
            if (![self applyFloor:self.savedFloor reference:ref error:error]) return NO;
        } else if (!_intel && [self idleSeconds]<50 && ![self needsWake] && _panelPowerState>0 &&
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
