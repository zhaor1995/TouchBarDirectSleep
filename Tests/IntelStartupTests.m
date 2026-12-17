// Exercise the installer and login-agent handshake across separate processes
// on a private, random notification object. Neither process opens a device.
#define main applicationMain
#import "../Sources/main.m"
#undef main
#import <assert.h>

@interface StubEngine : TBEngine
@property NSUInteger attempts, failures;
@property BOOL permanent;
@end
@implementation StubEngine
- (BOOL)checkCompatibility:(NSError **)error {
    if (++_attempts > _failures) return YES;
    if (error) *error = [NSError errorWithDomain:@"Fixture" code:1
        userInfo:@{@"TBIntelRetryable":@(!_permanent), NSLocalizedDescriptionKey:@"fixture failure"}];
    return NO;
}
@end

static void serve(NSString *recipient) {
    StubEngine *engine = [StubEngine new];
    engine.failures = 2;
    AppDelegate *agent = [AppDelegate new];
    agent.engine = engine;
    NSDistributedNotificationCenter *center = NSDistributedNotificationCenter.defaultCenter;
    [center addObserver:agent selector:@selector(confirmDevice:) name:CheckOwner object:recipient
        suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    NSTimeInterval end = NSProcessInfo.processInfo.systemUptime + 6;
    while (engine.attempts < 3 && NSProcessInfo.processInfo.systemUptime < end)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    [center removeObserver:agent];
    assert(engine.attempts == 3);
}

int main(int argc, char **argv) { @autoreleasepool {
    if (argc == 3) {
        assert(!strcmp(argv[1],"--stub-agent"));
        serve(@(argv[2]));
        return 0;
    }
    StubEngine *probe = [StubEngine new];
    probe.failures = 1;
    assert(checkForInstaller(probe, nil) && probe.attempts == 2);
    probe.attempts = 0;
    probe.permanent = YES;
    NSError *error = nil;
    assert(!checkForInstaller(probe, &error) && error && probe.attempts == 1);

    NSString *recipient = NSUUID.UUID.UUIDString;
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@(argv[0])];
    task.arguments = @[@"--stub-agent", recipient];
    assert([task launchAndReturnError:&error]);
    BOOL ready = confirmIntelAgent(recipient);
    [task waitUntilExit];
    assert(ready && task.terminationStatus == 0);
    puts("Intel installer retry policy and login-agent readiness handshake passed.");
    return 0;
} }
