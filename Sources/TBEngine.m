#import "TBEngine.h"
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
    return m && strcmp(method_getTypeEncoding(m), signature) == 0;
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
    NSDictionary *_state;
    NSError *_loadError;
    id _brightness, _dimming;
    int _display;
    io_registry_entry_t _panel;
    double _panelMin, _panelMax;
    NSInteger _currentNits, _dimmingStep;
    BOOL _previewing, _switchedOff, _protectionActive;
    double _previousIdle, _nextHealthCheck;
    unsigned int _lowReadings;
    NSDictionary *_beforePreview;
}

- (instancetype)initWithStateDirectory:(NSString *)path {
    if ((self = [super init])) {
        _stateFile = [[NSURL fileURLWithPath:path isDirectory:YES] URLByAppendingPathComponent:@"BrightnessState.plist"];
        _state = @{};
        _previousIdle = -1;
        if ([NSFileManager.defaultManager fileExistsAtPath:_stateFile.path]) {
            NSError *error = nil;
            NSData *bytes = [NSData dataWithContentsOfURL:_stateFile options:0 error:&error];
            NSDictionary *state = bytes ? [NSPropertyListSerialization propertyListWithData:bytes options:0 format:nil error:&error] : nil;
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
- (NSInteger)minimumNits { return (NSInteger)ceil(_panelMin); }
- (NSInteger)maximumNits { return (NSInteger)floor(_panelMax); }
- (NSInteger)currentNits { return _currentNits; }
- (NSInteger)savedFloor { return [_state[@"floor"] integerValue]; }
- (NSInteger)dimmingStep { return _dimmingStep; }
- (BOOL)previewing { return _previewing; }

- (BOOL)writeState:(NSDictionary *)state error:(NSError **)error {
    if (![NSFileManager.defaultManager createDirectoryAtURL:_stateFile.URLByDeletingLastPathComponent
                                 withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:error]) return NO;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:state format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (!data || ![data writeToURL:_stateFile options:NSDataWritingAtomic error:error]) return NO;
    _state = [state copy];
    return YES;
}

- (BOOL)connect:(NSError **)error {
    if (_loadError) { if (error) *error = _loadError; return NO; }
    if (!_brightness) {
        char model[64]={0}; size_t length=sizeof(model);
        if (sysctlbyname("hw.model",model,&length,NULL,0) || (strcmp(model,"MacBookPro17,1") && strcmp(model,"Mac14,7")))
            return fail(error,@"此工具适用于配备 Touch Bar 的 13 英寸 M1 或 M2 MacBook Pro。");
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
    NSNumber *reading=CFBridgingRelease(IORegistryEntryCreateCFProperty(_panel,CFSTR("CurrentNits"),NULL,0));
    if (![reading isKindOfClass:NSNumber.class]) {
        IOObjectRelease(_panel); _panel=IO_OBJECT_NULL;
        return fail(error,@"无法读取触控栏亮度。");
    }
    _currentNits=reading.integerValue;
    _dimmingStep=[_dimming getDimmingStep];
    return _dimmingStep==1 || _dimmingStep==2 || _dimmingStep==4 || fail(error,@"触控栏暂未就绪，请稍后重试。");
}
- (BOOL)rememberOriginal:(NSError **)error {
    if (_state[@"original"]) return YES;
    NSDictionary *original=[self snapshot:error];
    if (!original) return NO;
    NSMutableDictionary *next=[_state mutableCopy]; next[@"original"]=original;
    return [self writeState:next error:error];
}
- (double)levelForNits:(NSInteger)nits { return (nits-_panelMin)/(_panelMax-_panelMin); }
- (BOOL)rangeCheck:(NSInteger)nits error:(NSError **)error {
    return (nits>=self.minimumNits && nits<=self.maximumNits) || fail(error,@"亮度超出此触控栏的可用范围。");
}
- (BOOL)manualLevel:(double)desired minimum:(double)minimum error:(NSError **)error {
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
    if (_dimmingStep!=1 && ![_dimming dimToStep:1 withPeriod:0.0f]) {
        [self cancelPreview:nil];
        return fail(error,@"系统未能唤亮触控栏。");
    }
    return YES;
}
- (BOOL)saveFloor:(NSInteger)nits error:(NSError **)error {
    if (![self refresh:error] || ![self rangeCheck:nits error:error] || ![self beginEdit:error]) return NO;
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
    double required=MAX([self levelForNits:nits],[_state[@"original"][@"minimum"] doubleValue]);
    if (!applied || [applied[@"automatic"] boolValue] || [applied[@"minimum"] doubleValue]+1e-4<required ||
        [applied[@"level"] doubleValue]+1e-4<required) {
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
- (void)wakeOnRemovalIfNeeded:(BOOL)wasManaging {
    double idle=CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState,kCGAnyInputEventType);
    if ((_switchedOff || wasManaging) && idle<5 && !CGDisplayIsAsleep(CGMainDisplayID())) {
        long long step=[_dimming getDimmingStep];
        if (step==2 || step==4) [_dimming dimToStep:1 withPeriod:0.0f];
    }
    _switchedOff=NO;
}
- (BOOL)restore:(NSError **)error {
    _previewing=NO; _protectionActive=NO;
    if (_loadError) { if (error) *error=_loadError; return NO; }
    NSDictionary *original=_state[@"original"];
    if (!original) { [self wakeOnRemovalIfNeeded:NO]; return YES; }
    if (![self connect:error]) return NO;
    // Restore the pre-existing bound before writing the original brightness.
    if (![self manualLevel:[original[@"level"] doubleValue] minimum:[original[@"minimum"] doubleValue] error:error]) return NO;
    if ([original[@"automatic"] boolValue] && ![self set:@YES key:@"DisplayBrightnessAuto" error:error]) return NO;
    NSDictionary *restored=[self snapshot:error];
    if (!restored || [restored[@"automatic"] boolValue] != [original[@"automatic"] boolValue] ||
        fabs([restored[@"minimum"] doubleValue]-[original[@"minimum"] doubleValue])>1e-4 ||
        (![original[@"automatic"] boolValue] && fabs([restored[@"level"] doubleValue]-[original[@"level"] doubleValue])>.002))
        return fail(error,@"尚未确认原有亮度已恢复，已保留恢复记录。");
    NSMutableDictionary *next=[_state mutableCopy]; [next removeObjectForKey:@"original"];
    if (![self writeState:next error:error]) return NO;
    [self wakeOnRemovalIfNeeded:YES];
    _beforePreview=nil;
    return YES;
}

- (BOOL)tick:(NSError **)error {
    double now=NSProcessInfo.processInfo.systemUptime;
    BOOL health=now>=_nextHealthCheck;
    if (health || !_display) {
        if (![self refresh:error]) { _protectionActive=NO; return NO; }
        _nextHealthCheck=now+1.0;
    } else {
        _dimmingStep=[_dimming getDimmingStep];
    }
    if (!_previewing && _beforePreview && ![self cancelPreview:error]) return NO;
    if (!_previewing && self.savedFloor && (!_protectionActive || health)) {
        if (![self rememberOriginal:error]) return NO;
        NSDictionary *current=[self snapshot:error];
        if (!current) return NO;
        double minimum=MAX([self levelForNits:self.savedFloor],[_state[@"original"][@"minimum"] doubleValue]);
        if (!_protectionActive || [current[@"automatic"] boolValue] || [current[@"level"] doubleValue]+1e-5<minimum ||
            fabs([current[@"minimum"] doubleValue]-minimum)>1e-5) {
            // Crash recovery may find a calibration preview active. Use its pre-session baseline.
            double ref=_protectionActive?[current[@"level"] doubleValue]:[_state[@"original"][@"level"] doubleValue];
            if (![self applyFloor:self.savedFloor reference:ref error:error]) return NO;
        } else if (_dimmingStep==1 && _currentNits<self.savedFloor) {
            // Driver readings are quantized; wait for a settled sample before
            // compensating. Ignore the driver's minimum marker while asleep.
            if (++_lowReadings>=2) {
                double level=[current[@"level"] doubleValue];
                double correction=(self.savedFloor-_currentNits+1.0)/(_panelMax-_panelMin);
                double target=MIN(1.0,level+correction);
                if (target<=level+1e-6) return fail(error,@"驱动报告的亮度仍低于设定下限。");
                if (![self manualLevel:target minimum:minimum error:error]) return NO;
                _lowReadings=0;
            }
        } else {
            _lowReadings=0;
        }
    } else if (health && !_previewing && !self.savedFloor && _state[@"original"]) {
        // Interrupted first calibration: no value was confirmed.
        if (![self restore:error]) return NO;
    }
    double idle=CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState,kCGAnyInputEventType);
    BOOL interacted=_previousIdle>=0 && idle<_previousIdle;
    _previousIdle=idle;
    if (_switchedOff && (interacted || idle<1.5)) {
        if (_dimmingStep==2 || _dimmingStep==4) {
            if (![_dimming dimToStep:1 withPeriod:0.0f]) return fail(error,@"触控栏唤亮失败。");
        }
        _switchedOff=NO;
    } else if ((idle>=50 && _dimmingStep==1) || (_dimmingStep==2 && idle>=1.5)) {
        if (![_dimming dimToStep:4 withPeriod:0.0f]) return fail(error,@"触控栏直接息屏失败。");
        _switchedOff=YES;
    }
    return YES;
}
@end
