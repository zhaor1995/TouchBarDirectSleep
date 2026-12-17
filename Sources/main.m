#import <Cocoa/Cocoa.h>
#import <errno.h>
#import <fcntl.h>
#import <IOKit/IOReturn.h>
#import <signal.h>
#import <sys/file.h>
#import <unistd.h>
#import "TBEngine.h"
#import "TBDisplayRecovery.h"
#import "TBPanel.h"

static NSString *const ShowPanel = @"local.touchbar-direct-sleep.show";
static NSString *const StopApp = @"local.touchbar-direct-sleep.stop";
static NSString *const CheckOwner = @"local.touchbar-direct-sleep.check";
static NSString *const OwnerReady = @"local.touchbar-direct-sleep.checked";

static NSString *stateDirectory(void) {
    NSString *library = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [library stringByAppendingPathComponent:@"TouchBarDirectSleep"];
}

static NSString *notificationObject(void) {
    return [NSString stringWithFormat:@"uid-%u", getuid()];
}

// A stable inode serializes the GUI, login item and recovery command across installations.
static int openLock(BOOL create) {
    NSString *dir = stateDirectory();
    if (create && ![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                                           attributes:@{NSFilePosixPermissions:@0700} error:nil]) return -1;
    return open([dir stringByAppendingPathComponent:@"app-instance.lock"].fileSystemRepresentation,
                O_RDWR | O_NOFOLLOW | O_CLOEXEC | (create ? O_CREAT : 0), 0600);
}

static void notifyOwner(NSString *name) {
    [NSDistributedNotificationCenter.defaultCenter postNotificationName:name object:notificationObject()
                                                               userInfo:nil deliverImmediately:YES];
}

static void printError(NSError *error) {
    fprintf(stderr, "%s\n", (error.localizedDescription ?: @"Touch Bar 操作未成功。").UTF8String);
}

static BOOL intelRetryable(NSError *error) {
    return [error.userInfo[@"TBIntelRetryable"] boolValue];
}

// Only the installed agent can settle a context-dependent HID failure.
// Unsupported models, ambiguous devices and damaged settings remain fatal.
static BOOL canDeferToIntelAgent(NSError *error) {
    if (![error.domain isEqual:@"TouchBarIntelHID"]) return NO;
    return intelRetryable(error) || error.code==kIOReturnNotPermitted || error.code==kIOReturnNotPrivileged;
}

// Only the command-line installer waits here. The GUI already polls the engine.
static BOOL checkForInstaller(TBEngine *engine, NSError **error) {
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 3.0;
    while (YES) {
        NSError *cause = nil;
        if ([engine checkCompatibility:&cause]) return YES;
        NSTimeInterval remaining = deadline - NSProcessInfo.processInfo.systemUptime;
        if (!intelRetryable(cause) || remaining <= 0) {
            if (error) *error = cause;
            return NO;
        }
        [NSThread sleepForTimeInterval:MIN(0.25, remaining)];
    }
}

// A Terminal probe and a login agent have different execution contexts.
// Ask the installed agent to verify its own handle, without opening a second
// HID client. Only a random correlation ID and a readiness flag are exchanged.
static BOOL confirmIntelAgent(NSString *recipient) {
    NSDistributedNotificationCenter *center = NSDistributedNotificationCenter.defaultCenter;
    NSString *request = NSUUID.UUID.UUIDString;
    __block BOOL ready = NO;
    __block NSString *lastIssue = nil;
    id observer = [center addObserverForName:OwnerReady object:request queue:nil usingBlock:^(NSNotification *note) {
        if ([note.userInfo[@"ready"] isEqual:@YES]) ready = YES;
        else if ([note.userInfo[@"issue"] isKindOfClass:NSString.class]) lastIssue = note.userInfo[@"issue"];
    }];
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 5.0;
    do {
        [center postNotificationName:CheckOwner object:recipient
                            userInfo:@{@"request":request} deliverImmediately:YES];
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.25]];
    } while (!ready && NSProcessInfo.processInfo.systemUptime < deadline);
    [center removeObserver:observer];
    if (!ready && lastIssue.length) fprintf(stderr, "%s\n", lastIssue.UTF8String);
    return ready;
}

// Return as soon as the existing app has released its hardware ownership.
static int stopOwner(void) {
    int fd = openLock(NO);
    if (fd < 0) return errno == ENOENT ? 0 : 1;
    for (int i = 0; i < 60; i++) {
        if (flock(fd, LOCK_EX | LOCK_NB) == 0) { close(fd); return 0; }
        if (errno != EWOULDBLOCK) break;
        if (i % 10 == 0) notifyOwner(StopApp);
        usleep(100000);
    }
    close(fd);
    fprintf(stderr, "现有亮度助手没有退出，请先从菜单栏退出。\n");
    return 1;
}

@interface AppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation, NSWindowDelegate>
@property(nonatomic, strong) TBEngine *engine;
@property(nonatomic, strong) TBPanel *panel;
@property(nonatomic, strong) NSWindow *intelNotice;
@property(nonatomic) BOOL waitingForIntel;
@property(nonatomic, strong) NSStatusItem *item;
@property(nonatomic, strong) NSMenuItem *status, *recoveryItem;
@property(nonatomic, strong) NSMenuItem *blackHoldItem, *blackHoldNote;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, strong) dispatch_source_t terminateSignal;
@property(nonatomic, copy) NSString *lastError;
@property(nonatomic) BOOL agent;
@property(nonatomic) BOOL displaySleeping;
@property(nonatomic) NSTimeInterval nextRecoveryAllowed;
@end

@implementation AppDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    NSStatusBarButton *button = self.item.button;
    button.image = [NSImage imageWithSystemSymbolName:@"slider.horizontal.3" accessibilityDescription:@"Touch Bar 亮度助手"];
    if (!button.image) button.title = @"☼";
    button.toolTip = @"Touch Bar 亮度助手";
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Touch Bar 亮度助手"];
    menu.delegate = self;
    self.status = [menu addItemWithTitle:@"Touch Bar 亮度助手" action:nil keyEquivalent:@""];
    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *calibrate = [menu addItemWithTitle:@"校准亮度…" action:@selector(openPanel:) keyEquivalent:@""];
    calibrate.target = self;
    self.blackHoldItem = [menu addItemWithTitle:@"息屏防闪" action:@selector(toggleBlackHold:) keyEquivalent:@""];
    self.blackHoldItem.target = self;
    self.blackHoldItem.toolTip = @"仅在开盖、主屏亮起且未锁屏时，尝试在触控栏变黑后保持面板通电。关闭可省电。";
    self.blackHoldNote = [menu addItemWithTitle:@"" action:nil keyEquivalent:@""];
    self.recoveryItem = [menu addItemWithTitle:@"恢复黑屏的触控栏…" action:@selector(recoverPanel:) keyEquivalent:@""];
    self.recoveryItem.target = self;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"退出亮度助手" action:@selector(terminate:) keyEquivalent:@"q"];
    self.item.menu = menu;

    NSDistributedNotificationCenter *center = NSDistributedNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(openPanel:) name:ShowPanel object:notificationObject()
     suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    [center addObserver:self selector:@selector(stop:) name:StopApp object:notificationObject()
     suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    if (self.agent && self.engine.usesNativeIdle)
        [center addObserver:self selector:@selector(confirmDevice:) name:CheckOwner object:notificationObject()
         suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    [workspace addObserver:self selector:@selector(sleep:) name:NSWorkspaceScreensDidSleepNotification object:nil];
    [workspace addObserver:self selector:@selector(wake:) name:NSWorkspaceScreensDidWakeNotification object:nil];
    [workspace addObserver:self selector:@selector(sleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [workspace addObserver:self selector:@selector(wake:) name:NSWorkspaceDidWakeNotification object:nil];

    __weak AppDelegate *weakSelf = self;
    self.panel = [[TBPanel alloc] initWithOnPreview:^BOOL(NSInteger nits) {
        NSError *error = nil;
        BOOL ok = [weakSelf.engine previewNits:nits error:&error];
        if (!ok) [weakSelf report:error];
        return ok;
    } onSave:^BOOL(NSInteger nits) {
        NSError *error = nil;
        BOOL ok = [weakSelf.engine saveFloor:nits error:&error];
        if (!ok) [weakSelf report:error];
        return ok;
    } onCancel:^{
        NSError *error = nil;
        if (![weakSelf.engine cancelPreview:&error]) [weakSelf report:error];
    }];
    signal(SIGTERM, SIG_IGN);
    self.terminateSignal = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(self.terminateSignal, ^{ [NSApp terminate:nil]; });
    dispatch_resume(self.terminateSignal);

    [self tick];
    if (!self.agent) [self openPanel:nil];
}

- (void)updateTimerForTransition:(BOOL)transition {
    NSTimeInterval interval = transition ? 0.02 : 0.20;
    if (self.timer && self.timer.timeInterval == interval) return;
    [self.timer invalidate];
    __weak AppDelegate *weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:interval repeats:YES block:^(NSTimer *timer) {
        (void)timer;
        [weakSelf tick];
    }];
    self.timer.tolerance = interval * 0.075;
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
}

- (void)report:(NSError *)error {
    NSString *message = error.localizedDescription ?: @"Touch Bar 暂时无法响应。";
    if ([message isEqualToString:self.lastError]) return;
    NSLog(@"%@", message);
    self.lastError = message;
    if (self.panel.visible) [self.panel showError:message];
}
- (NSNumber *)currentReading {
    if (self.engine.usesNativeIdle) {
        NSNumber *milliNits = [self.engine intelDiagnostics][@"estimatedMilliNits"];
        return milliNits ? @(milliNits.doubleValue / 1000.0) : nil;
    }
    if (self.engine.panelPowerState == 0 || (self.engine.blackHoldEnabled && self.engine.rendererIdle) ||
        (self.engine.panelPowerState < 0 && self.engine.dimmingStep == 4)) return nil;
    return @(self.engine.currentNits);
}
- (void)tick {
    if (self.displaySleeping) return;
    NSError *error = nil;
    BOOL ok = [self.engine tick:&error];
    if (!self.engine.previewing) [self.panel endPreview];
    [self updateTimerForTransition:ok && self.engine.watchingIdleTransition];
    if (self.panel.visible) [self.panel updateCurrent:(ok || self.engine.usesNativeIdle) ? [self currentReading] : nil];
    if (!ok) [self report:error];
    else {
        if (self.lastError && self.panel.visible) [self.panel showError:@""];
        self.lastError = nil;
    }
    // A successful poll or a change to a non-transient error warrants a
    // fresh read. Never steal focus from another app or reopen a closed window.
    if (self.waitingForIntel && !intelRetryable(error) && self.intelNotice.isVisible)
        [self openPanel:self.intelNotice];
}
- (void)sleep:(NSNotification *)note {
    self.displaySleeping = YES;
    [self.timer invalidate];
    self.timer = nil;
    [self.engine suspendForSleep];
}
- (void)wake:(NSNotification *)note { self.displaySleeping = NO; [self tick]; }
- (void)stop:(NSNotification *)note { [NSApp terminate:nil]; }
- (void)confirmDevice:(NSNotification *)note {
    NSString *request = note.userInfo[@"request"];
    if (![request isKindOfClass:NSString.class] || ![[NSUUID alloc] initWithUUIDString:request]) return;
    NSError *error = nil;
    BOOL ready=[self.engine checkCompatibility:&error];
    // Send only a device diagnostic, never a plist error with a file path.
    NSDictionary *reply=ready ? @{@"ready":@YES} : @{@"ready":@NO,
        @"issue":[error.domain isEqual:@"TouchBarIntelHID"] ? error.localizedDescription : @"后台助手暂时无法确认设备状态。"};
    [NSDistributedNotificationCenter.defaultCenter postNotificationName:OwnerReady object:request
                                                               userInfo:reply deliverImmediately:YES];
}
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item != self.blackHoldItem) return YES;
    return self.engine.blackHoldSupported && !self.engine.previewing && self.engine.savedFloor > 0;
}
- (void)toggleBlackHold:(id)sender {
    if (![self validateMenuItem:self.blackHoldItem]) return;
    NSError *error = nil;
    if (![self.engine setBlackHoldEnabled:!self.engine.blackHoldEnabled error:&error]) {
        NSAlert *alert = [NSAlert new];
        alert.messageText = @"未能更改息屏防闪设置";
        alert.informativeText = error.localizedDescription ?: @"请确认触控栏可用后重试。";
        [alert runModal];
        return;
    }
    [self.panel updateBlackHoldEnabled:self.engine.blackHoldEnabled supported:self.engine.blackHoldSupported];
}
- (void)menuNeedsUpdate:(NSMenu *)menu {
    self.recoveryItem.hidden = self.engine.usesNativeIdle;
    self.blackHoldItem.hidden = self.blackHoldNote.hidden = !self.engine.blackHoldSupported;
    self.blackHoldItem.state = self.engine.blackHoldEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    if (self.engine.previewing) self.blackHoldNote.title = @"结束预览后可更改息屏防闪";
    else if (!self.engine.savedFloor) self.blackHoldNote.title = @"请先在“校准亮度”中保存下限";
    else self.blackHoldNote.title = self.engine.blackHoldEnabled
        ? @"关闭可省电，恢复直接息屏" : @"息屏后仍闪白时可开启，可能增加耗电";
    if (self.engine.blackHoldEnabled && self.engine.rendererIdle && self.engine.panelPowerState==0)
        self.status.title = @"面板已断电 · 息屏防闪未确认";
    else if (self.lastError) self.status.title = self.engine.savedFloor ?
        [NSString stringWithFormat:@"下限 %ld 尼特 · 尚未确认生效", (long)self.engine.savedFloor] : @"Touch Bar 暂时不可用";
    else if (self.engine.usesNativeIdle) {
        NSString *condition = [self.engine intelDiagnostics][@"floorStatus"];
        if (!self.engine.savedFloor) self.status.title = @"尚未设置亮度下限";
        else {
            NSString *state = @"等待读取设备";
            if ([condition isEqual:@"verified"]) state = @"估算亮度已达标";
            else if ([condition isEqual:@"below"]) state = @"正在补偿亮度";
            else if ([condition isEqual:@"off"]) state = @"触控栏已息屏";
            else if ([condition isEqual:@"preview"]) state = @"正在预览";
            self.status.title = [NSString stringWithFormat:@"下限 %ld 尼特 · %@", (long)self.engine.savedFloor, state];
        }
    } else if (self.engine.savedFloor) {
        NSString *condition = @"等待读数";
        if (self.engine.previewing) condition = @"正在预览";
        else if (self.engine.panelPowerState == 0) condition = @"已息屏";
        else if (self.engine.blackHoldEnabled && self.engine.rendererIdle)
            condition = self.engine.panelPowerState>0 && self.engine.currentNits>=self.engine.savedFloor
                ? @"图标隐藏 · 驱动亮度达标" : @"图标隐藏 · 等待确认";
        else if (self.engine.panelPowerState > 0) condition = self.engine.currentNits < self.engine.savedFloor
            ? @"面板低于下限" : @"亮度已达标";
        self.status.title = [NSString stringWithFormat:@"下限 %ld 尼特 · %@%@", (long)self.engine.savedFloor, condition,
                             self.engine.directSleepSuspended ? @" · 系统息屏" : @""];
    } else if (self.engine.directSleepSuspended) self.status.title = @"由系统息屏 · 尚未校准亮度";
    else self.status.title = @"直接息屏已启用 · 尚未校准亮度";
}
- (void)recoverPanel:(id)sender {
    if (self.engine.usesNativeIdle || NSProcessInfo.processInfo.systemUptime < self.nextRecoveryAllowed) return;
    NSAlert *alert = [NSAlert new];
    NSError *error = nil;
    if (![self.engine refresh:&error]) { [self report:error]; return; }
    if (self.engine.panelPowerState > 0) {
        alert.messageText = @"触控栏已通电";
        alert.informativeText = [NSString stringWithFormat:@"当前驱动读数为 %ld 尼特。可在“校准亮度”中调整。", (long)self.engine.currentNits];
        [alert runModal];
        return;
    }
    alert.messageText = @"短暂关闭并重新唤醒显示器？";
    alert.informativeText = @"这会让内建和外接屏幕一起熄灭约 5 秒，然后请求唤醒。macOS 可能要求解锁。";
    [alert addButtonWithTitle:@"取消"];
    [alert addButtonWithTitle:@"恢复显示"];
    if ([alert runModal] != NSAlertSecondButtonReturn) return;
    if ([TBDisplayRecovery startWithError:&error]) {
        self.nextRecoveryAllowed = NSProcessInfo.processInfo.systemUptime + 12.0;
    } else {
        [self report:error];
        NSAlert *failure = [NSAlert alertWithError:error];
        [failure runModal];
    }
}
- (void)showIntelNotice:(NSError *)error {
    self.waitingForIntel = intelRetryable(error);
    if (!self.intelNotice) {
        self.intelNotice = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 420, 100)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
        self.intelNotice.releasedWhenClosed = NO;
        self.intelNotice.delegate = self;
        [self.intelNotice center];
    }
    self.intelNotice.title = self.waitingForIntel ? @"正在连接 Touch Bar" : @"无法读取 Touch Bar";
    NSString *message = error.localizedDescription ?: @"触控栏暂时无法响应。";
    if (self.waitingForIntel)
        message = [message stringByAppendingString:@"\n\n连接恢复后会自动打开校准窗口。关闭此窗口可取消等待。"];
    NSTextField *label = [NSTextField wrappingLabelWithString:message];
    CGFloat height = ceil([label.cell cellSizeForBounds:NSMakeRect(0, 0, 380, CGFLOAT_MAX)].height);
    [self.intelNotice setContentSize:NSMakeSize(420, height + 40)];
    label.frame = NSMakeRect(20, 20, 380, height);
    self.intelNotice.contentView.subviews = @[label];
    [NSApp activateIgnoringOtherApps:NO];
    [self.intelNotice makeKeyAndOrderFront:nil];
}
- (void)windowWillClose:(NSNotification *)note {
    if (note.object == self.intelNotice) self.waitingForIntel = NO;
}
- (void)openPanel:(id)sender {
    NSError *error = nil;
    if (![self.engine refresh:&error]) {
        [self report:error];
        if (self.engine.usesNativeIdle) {
            if (!self.panel.visible) [self showIntelNotice:error];
            return;
        }
        [NSApp activateIgnoringOtherApps:YES];
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"暂时无法读取 Touch Bar";
        alert.informativeText = error.localizedDescription ?: @"请在配备 Touch Bar 的 Mac 上打开。";
        [alert runModal];
        return;
    }
    BOOL background = sender && sender==self.intelNotice && !(NSApp.isActive && self.intelNotice.isKeyWindow);
    [self.intelNotice close];
    NSInteger saved = self.engine.savedFloor;
    NSNumber *reading = [self currentReading];
    BOOL awake = reading != nil;
    NSInteger proposed = saved > 0 ? saved : (awake ? reading.integerValue : self.engine.maximumNits / 2);
    if (!self.engine.usesNativeIdle)
        [self.panel updateBlackHoldEnabled:self.engine.blackHoldEnabled supported:self.engine.blackHoldSupported];
    [self.panel showWithMinimum:self.engine.minimumNits maximum:self.engine.maximumNits candidate:proposed
                     savedFloor:saved ? @(saved) : nil current:reading nativeIdle:self.engine.usesNativeIdle
                       activate:!background];
    if (self.lastError) [self.panel showError:self.lastError];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)visible {
    [self openPanel:nil]; return NO;
}
- (void)applicationWillTerminate:(NSNotification *)note {
    [self.timer invalidate];
    NSError *error = nil;
    if (![self.engine restore:&error]) printError(error);
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *mode = argc > 1 ? @(argv[1]) : @"";
        NSError *error = nil;
        if ([mode isEqualToString:@"--delayed-display-wake"]) return [TBDisplayRecovery performDelayedWake];
        BOOL trace=[mode isEqualToString:@"--diagnose"];
        BOOL probe=[mode isEqualToString:@"--install-probe"];
        if (trace || probe || [mode isEqualToString:@"--check"] || [mode isEqualToString:@"--status"]) {
            TBEngine *engine = [[TBEngine alloc] initWithStateDirectory:stateDirectory()];
            NSTimeInterval start=NSProcessInfo.processInfo.systemUptime;
            do { @autoreleasepool {
                NSError *readError=nil;
                NSMutableDictionary *values=[NSMutableDictionary dictionary];
                BOOL ready=(probe || [mode isEqual:@"--check"]) ? checkForInstaller(engine, &readError) : [engine refresh:&readError];
                if (!ready && probe && engine.usesNativeIdle && canDeferToIntelAgent(readError)) return 75;
                if (ready) {
                    [values addEntriesFromDictionary:@{
                        @"backend":engine.usesNativeIdle ? @"intel-hid" : @"corebrightness",
                        @"idlePolicy":engine.usesNativeIdle ? @"guard-dim-native-off" :
                            (engine.blackHoldEnabled ? @"blackHold" : @"direct"),
                        @"floor":@(engine.savedFloor), @"step":@(engine.dimmingStep),
                        @"current":@(engine.currentNits), @"panelPower":@(engine.panelPowerState),
                        @"minimum":@(engine.minimumNits), @"maximum":@(engine.maximumNits)}];
                    [values addEntriesFromDictionary:[engine intelDiagnostics]];
                    NSNumber *configured=[engine configuredMinimumNits];
                    if (configured) values[@"configuredMinimumNits"]=configured;
                    if (engine.blackHoldSupported) values[@"rendererIdle"]=@(engine.rendererIdle);
                    if (engine.blackHoldEnabled && engine.rendererIdle)
                        values[@"blackHoldStatus"]=engine.panelPowerState==0 ? @"unpowered" :
                            (engine.panelPowerState>0 && engine.dimmingStep!=4 && engine.currentNits>=engine.savedFloor
                                ? @"driverVerified" : @"unconfirmed");
                } else if (!trace) { printError(readError); return 1; }
                else values[@"error"]=readError.localizedDescription ?: @"设备读数暂不可用";
                if (trace) values[@"elapsedSeconds"]=@(NSProcessInfo.processInfo.systemUptime-start);
                NSData *data=[NSJSONSerialization dataWithJSONObject:values options:0 error:nil];
                if (!data || fwrite(data.bytes,1,data.length,stdout)!=data.length) return 1;
                puts("");
                fflush(stdout);
                if (trace) [NSThread sleepForTimeInterval:0.5];
            } } while (trace && NSProcessInfo.processInfo.systemUptime-start<90);
            return 0;
        }
        if ([mode isEqualToString:@"--stop"]) return stopOwner();
        if ([mode isEqualToString:@"--confirm-install"]) {
            TBEngine *engine = [[TBEngine alloc] initWithStateDirectory:stateDirectory()];
            return (!engine.usesNativeIdle || confirmIntelAgent(notificationObject())) ? 0 : 1;
        }
        if ([mode isEqualToString:@"--restore"]) {
            int fd = openLock(NO);
            if (fd < 0 && errno != ENOENT) return 1;
            if (fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) != 0) { close(fd); fprintf(stderr,"请先退出亮度助手。\n"); return 1; }
            TBEngine *engine = [[TBEngine alloc] initWithStateDirectory:stateDirectory()];
            BOOL ok = [engine restore:&error];
            if (!ok) printError(error);
            if (fd >= 0) close(fd);
            return ok ? 0 : 1;
        }
        if (mode.length && ![mode hasPrefix:@"-psn_"] && ![mode isEqualToString:@"--agent"] && ![mode isEqualToString:@"--show"]) {
            fprintf(stderr, "Unknown argument: %s\n", argv[1]); return 2;
        }
        BOOL agentMode = [mode isEqualToString:@"--agent"];
        int fd = openLock(YES);
        if (fd < 0) { perror("app-instance.lock"); return 1; }
        if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
            BOOL otherRunning = errno == EWOULDBLOCK;
            if (otherRunning && !agentMode) notifyOwner(ShowPanel);
            close(fd); return otherRunning ? 0 : 1;
        }
        if ([mode isEqualToString:@"--show"]) {
            close(fd);
            return [NSWorkspace.sharedWorkspace openURL:NSBundle.mainBundle.bundleURL] ? 0 : 1;
        }
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        __attribute__((objc_precise_lifetime)) AppDelegate *delegate = [AppDelegate new];
        delegate.agent = agentMode;
        delegate.engine = [[TBEngine alloc] initWithStateDirectory:stateDirectory()];
        NSApp.delegate = delegate;
        [NSApp run];
        close(fd);
        return 0;
    }
}
