// Reuse the same in-memory devices, leaving the real application's main,
// installer retry loop, model routing, HID decoder and DFR checks intact.
#define main discoveryUnitTests
#define IOHIDManagerCopyDevices fixtureDevices
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wreturn-type" // Renamed unit-test main has an implicit return.
#import "IntelDiscoveryTests.m"
#pragma clang diagnostic pop
#undef IOHIDManagerCopyDevices
#undef main
#import <IOKit/hid/IOHIDTransaction.h>
#import <dlfcn.h>
#import <sys/sysctl.h>

static BOOL scenario(NSString *name) {
    return [NSProcessInfo.processInfo.environment[@"TB_SCENARIO"] isEqual:name];
}

// The runner redirects only the test build's calls, not those of system libraries.
NSArray<NSString *> *NSSearchPathForDirectoriesInDomains(NSSearchPathDirectory directory,
        NSSearchPathDomainMask domain, BOOL expand) {
    assert(directory == NSApplicationSupportDirectory && domain == NSUserDomainMask && expand);
    NSString *root = NSProcessInfo.processInfo.environment[@"TB_TEST_ROOT"];
    assert(root.isAbsolutePath);
    return @[root];
}

int sysctlbyname(const char *name, void *value, size_t *size, void *newValue, size_t newSize) {
    assert(!strcmp(name, "hw.model") && !newValue && !newSize);
    const char *model = getenv("TB_MODEL");
    assert(model && value && *size > strlen(model));
    *size = strlen(model) + 1;
    memcpy(value, model, *size);

    FakeCollection *bar = collection(0xff12, 1);
    if (scenario(@"denied")) bar.openResult = kIOReturnNotPermitted;
    if (scenario(@"malformed")) bar.badReport = 1;
    candidates = @[collection(scenario(@"ambiguous") ? 0xff12 : 0xff13, 1), bar];
    return 0;
}

CFSetRef IOHIDManagerCopyDevices(IOHIDManagerRef manager) {
    static unsigned attempts;
    assert(candidates.count);
    if (scenario(@"delayed") && attempts++ < 2) return NULL;
    return fixtureDevices(manager);
}

// A read-only CLI probe needs no firmware curve transaction.
CFArrayRef IOHIDDeviceCopyMatchingElements(IOHIDDeviceRef device, CFDictionaryRef match,
                                            IOOptionBits options) {
    (void)device; (void)match; (void)options;
    abort();
}
IOHIDTransactionRef IOHIDTransactionCreate(CFAllocatorRef allocator, IOHIDDeviceRef device,
        IOHIDTransactionDirectionType direction, IOOptionBits options) {
    (void)allocator; (void)device; (void)direction; (void)options;
    abort();
}

@interface FixtureDFR : NSObject
@end
@implementation FixtureDFR
- (long long)getDimmingStep { return scenario(@"zero") ? 0 : scenario(@"off") ? 4 : 1; }
- (BOOL)dimToStep:(long long)step withPeriod:(float)period andCoefficient:(float)factor {
    (void)step; (void)period; (void)factor;
    abort(); // --check and --status must be read-only.
}
@end

void *dlopen(const char *path, int mode) {
    (void)mode;
    assert(path && strstr(path, "/DFRBrightness.framework/"));
    return scenario(@"missing") ? NULL : (void *)1;
}

Class NSClassFromString(NSString *name) {
    assert([name isEqual:@"DFRBrightnessClient"]);
    return scenario(@"missing") ? Nil : FixtureDFR.class;
}

// The agent uses its real NSApplication run loop, delegate and IPC. Suppress
// its visible status item inside the fixture process, and make the display
// unavailable so even an unexpected engine poll cannot reach the lid sensor.
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#import <unistd.h>

static NSStatusBar *noStatusBar(id receiver, SEL selector) {
    (void)receiver; (void)selector;
    return nil;
}

// Run real window construction and layout without activating the test app or
// putting its windows on the user's screen. Record only our own test windows.
static void noActivate(id receiver, SEL selector, BOOL activate) {
    (void)receiver; (void)selector; (void)activate;
}
static __weak NSWindow *fakeNotice;
static BOOL (*originalVisible)(id, SEL);
static BOOL fixtureVisible(NSWindow *window, SEL selector) {
    return window==fakeNotice || originalVisible(window, selector);
}
static void inspectWindow(NSWindow *window, SEL selector, id sender) {
    (void)selector; (void)sender;
    NSString *root=NSProcessInfo.processInfo.environment[@"TB_TEST_ROOT"];
    assert(root.isAbsolutePath);
    NSString *file=nil;
    if ([window.title isEqual:@"正在连接 Touch Bar"]) {
        fakeNotice=window;
        file=@"waiting";
    } else {
        assert([window.title isEqual:@"Touch Bar 亮度校准"]);
        NSSlider *slider=[(id)window.delegate valueForKey:@"slider"];
        assert(slider.minValue==12 && slider.maxValue==357 && slider.integerValue==137);
        file=@"panel";
    }
    assert([window.title writeToFile:[root stringByAppendingPathComponent:file]
                              atomically:YES encoding:NSUTF8StringEncoding error:nil]);
}
@interface HeadlessAgent : NSObject
@end
@implementation HeadlessAgent
+ (void)load {
    Method method = class_getClassMethod(NSStatusBar.class, @selector(systemStatusBar));
    assert(method);
    method_setImplementation(method, (IMP)noStatusBar);
    method_setImplementation(class_getInstanceMethod(NSApplication.class,@selector(activateIgnoringOtherApps:)),(IMP)noActivate);
    method_setImplementation(class_getInstanceMethod(NSWindow.class,@selector(makeKeyAndOrderFront:)),(IMP)inspectWindow);
    method_setImplementation(class_getInstanceMethod(NSWindow.class,@selector(orderBack:)),(IMP)inspectWindow);
    originalVisible=(void *)method_setImplementation(class_getInstanceMethod(NSWindow.class,@selector(isVisible)),(IMP)fixtureVisible);
}
@end

uid_t getuid(void) {
    const char *key = getenv("TB_NOTIFICATION_ID");
    assert(key && *key);
    return 0x80000000u | (uint32_t)strtoul(key, NULL, 10);
}

CGDirectDisplayID CGMainDisplayID(void) { return 0; }
boolean_t CGDisplayIsAsleep(CGDirectDisplayID display) {
    assert(display == 0);
    return 1;
}
