#import "TBDisplayRecovery.h"
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <crt_externs.h>
#import <errno.h>
#import <signal.h>
#import <spawn.h>
#import <sys/wait.h>
#import <unistd.h>

static BOOL recoveryInProgress;

static BOOL failure(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"TouchBarDisplayRecovery" code:1
                                        userInfo:@{NSLocalizedDescriptionKey:message}];
    return NO;
}

static int launchWakeHelper(pid_t *pid) {
    const char *path = NSBundle.mainBundle.executableURL.fileSystemRepresentation;
    if (!path) return ENOENT;
    posix_spawnattr_t attrs;
    int result = posix_spawnattr_init(&attrs);
    if (result) return result;
    // Own session and no inherited hardware-ownership lock or pipes. The wake
    // must still run if the user quits the UI during the display cycle.
    result = posix_spawnattr_setflags(&attrs, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);
    if (!result) {
        char *argv[] = {(char *)path, "--delayed-display-wake", NULL};
        result = posix_spawn(pid, path, NULL, &attrs, argv, *_NSGetEnviron());
    }
    posix_spawnattr_destroy(&attrs);
    return result;
}

static void reap(pid_t pid) {
    while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
}

@implementation TBDisplayRecovery
+ (BOOL)startWithError:(NSError **)error {
    if (recoveryInProgress) return failure(error, @"正在恢复显示器，请稍候。");
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    uint32_t count = 0;
    if (![session[(__bridge NSString *)kCGSessionOnConsoleKey] boolValue] ||
        CGGetOnlineDisplayList(0, NULL, &count) != kCGErrorSuccess || count == 0)
        return failure(error, @"当前没有可用的本地桌面显示器。");

    pid_t helper = 0;
    if (launchWakeHelper(&helper) != 0)
        return failure(error, @"无法安排显示器唤醒，恢复未开始。");
    recoveryInProgress = YES;

    NSTask *sleepTask = [[NSTask alloc] init];
    sleepTask.executableURL = [NSURL fileURLWithPath:@"/usr/bin/pmset"];
    sleepTask.arguments = @[@"displaysleepnow"];
    NSError *launchError = nil;
    BOOL launched = [sleepTask launchAndReturnError:&launchError];
    if (launched) [sleepTask waitUntilExit];
    if (!launched || sleepTask.terminationReason != NSTaskTerminationReasonExit ||
        sleepTask.terminationStatus != 0) {
        kill(helper, SIGTERM);
        reap(helper);
        recoveryInProgress = NO;
        if (launchError && error) { *error = launchError; return NO; }
        return failure(error, @"系统未接受显示器息屏请求。");
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        reap(helper);
        dispatch_async(dispatch_get_main_queue(), ^{ recoveryInProgress = NO; });
    });
    return YES;
}

+ (int)performDelayedWake {
    [NSThread sleepForTimeInterval:5];
    IOPMAssertionID assertion = kIOPMNullAssertionID;
    IOReturn result = IOPMAssertionDeclareUserActivity(CFSTR("Touch Bar display recovery"),
                                                      kIOPMUserActiveLocal, &assertion);
    if (result != kIOReturnSuccess) return 1;
    [NSThread sleepForTimeInterval:2];
    return IOPMAssertionRelease(assertion) == kIOReturnSuccess ? 0 : 1;
}
@end
