#import "TBPanel.h"
#import <math.h>

static NSTextField *Label(NSString *text, CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *field = [NSTextField labelWithString:text];
    field.font = [NSFont systemFontOfSize:size weight:weight];
    field.textColor = color;
    return field;
}

static NSTextField *Note(NSString *text) {
    NSTextField *field = [NSTextField wrappingLabelWithString:text];
    field.font = [NSFont systemFontOfSize:13];
    field.textColor = NSColor.secondaryLabelColor;
    field.preferredMaxLayoutWidth = 464;
    [field setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                     forOrientation:NSLayoutConstraintOrientationVertical];
    return field;
}

static NSStackView *Stack(NSArray<NSView *> *views, NSUserInterfaceLayoutOrientation direction,
                          NSLayoutAttribute alignment, CGFloat gap) {
    NSStackView *stack = [NSStackView stackViewWithViews:views];
    stack.orientation = direction;
    stack.alignment = alignment;
    stack.spacing = gap;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    return stack;
}

static NSView *Spacer(void) {
    NSView *view = [[NSView alloc] initWithFrame:NSZeroRect];
    [view setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [view setContentCompressionResistancePriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    return view;
}

static NSString *Nits(NSNumber *number) {
    if (!number) return @"—";
    static NSNumberFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSNumberFormatter new];
        formatter.numberStyle = NSNumberFormatterDecimalStyle;
        formatter.maximumFractionDigits = 3;
        formatter.usesGroupingSeparator = NO;
    });
    return [NSString stringWithFormat:@"%@ 尼特", [formatter stringFromNumber:number]];
}

@interface TBPrecisionSlider : NSSlider
@end

@implementation TBPrecisionSlider
- (BOOL)moveOneStep:(NSInteger)delta {
    double value = MAX(self.minValue, MIN(self.maxValue, round(self.doubleValue) + delta));
    if (self.doubleValue != value) {
        self.doubleValue = value;
        [self sendAction:self.action to:self.target];
    }
    return YES;
}
- (void)keyDown:(NSEvent *)event {
    NSString *chars = event.charactersIgnoringModifiers;
    unichar key = chars.length == 1 ? [chars characterAtIndex:0] : 0;
    if (key == NSLeftArrowFunctionKey || key == NSDownArrowFunctionKey) [self moveOneStep:-1];
    else if (key == NSRightArrowFunctionKey || key == NSUpArrowFunctionKey) [self moveOneStep:1];
    else [super keyDown:event];
}
- (BOOL)accessibilityPerformIncrement { return [self moveOneStep:1]; }
- (BOOL)accessibilityPerformDecrement { return [self moveOneStep:-1]; }
@end

@interface TBPanel ()
@property (nonatomic, copy) BOOL (^preview)(NSInteger);
@property (nonatomic, copy) BOOL (^save)(NSInteger);
@property (nonatomic, copy) void (^cancel)(void);
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) TBPrecisionSlider *slider;
@property (nonatomic, strong) NSTextField *selectionLabel, *currentLabel, *savedLabel, *errorLabel;
@property (nonatomic, strong) NSTextField *lowLabel, *highLabel;
@property (nonatomic, strong) NSTextField *policyLabel;
@property (nonatomic, copy) NSString *appleIdlePolicy;
@property (nonatomic, strong) NSButton *minusButton, *plusButton;
@property (nonatomic, strong) NSNumber *previewed;
@property (nonatomic) BOOL sessionActive;
@end

@implementation TBPanel

- (instancetype)initWithOnPreview:(BOOL (^)(NSInteger))preview
                           onSave:(BOOL (^)(NSInteger))save
                         onCancel:(void (^)(void))cancel {
    self = [super init];
    if (self) {
        _preview = [preview copy];
        _save = [save copy];
        _cancel = [cancel copy];
    }
    return self;
}

- (BOOL)visible { return self.window.isVisible; }

- (void)updateBlackHoldEnabled:(BOOL)enabled supported:(BOOL)supported {
    NSString *policy = @"保存后，助手会控制亮度，在闲置约 50 秒内直接息屏。退出时恢复原亮度设置。";
    if (supported && enabled) {
        policy = @"已开启息屏防闪。闲置时，系统会按原定时间隐藏图标。仅在开盖、主屏亮起且未锁屏时，"
                  @"助手会尝试让面板保持通电。此功能可能增加耗电，可在菜单栏关闭。";
    } else if (supported) {
        policy = [policy stringByAppendingString:@"若息屏后仍闪白，可在菜单栏开启“息屏防闪”。"];
    }
    self.appleIdlePolicy = policy;
    if (self.policyLabel && ![self.policyLabel.stringValue isEqualToString:policy]) {
        self.policyLabel.stringValue = policy;
        if (self.sessionActive) [self fitWindow];
    }
}

- (NSButton *)stepButton:(NSString *)symbol label:(NSString *)title action:(SEL)action {
    NSButton *button = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:symbol
                                                            accessibilityDescription:title]
                                          target:self action:action];
    button.bezelStyle = NSBezelStyleRounded;
    button.toolTip = title;
    [button setAccessibilityLabel:title];
    [button.widthAnchor constraintEqualToConstant:36].active = YES;
    return button;
}

- (void)buildWindowWithNativeIdle:(BOOL)nativeIdle {
    CGFloat width = 520;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, width, 480)
                                         styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                   NSWindowStyleMaskMiniaturizable
                                           backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Touch Bar 亮度校准";
    self.window.releasedWhenClosed = NO;
    self.window.delegate = self;

    NSTextField *title = Label(@"校准最低稳定亮度", 23, NSFontWeightSemibold, NSColor.labelColor);
    NSTextField *instruction = Note(@"向左调低亮度，每档观察几秒。如果看到触控栏闪白，向右调高到画面稳定。");
    NSStackView *intro = Stack(@[title, instruction], NSUserInterfaceLayoutOrientationVertical,
                               NSLayoutAttributeLeading, 6);

    NSBox *card = [NSBox new];
    card.boxType = NSBoxCustom;
    card.titlePosition = NSNoTitle;
    card.borderWidth = 1;
    card.borderColor = NSColor.separatorColor;
    card.fillColor = NSColor.controlBackgroundColor;
    card.cornerRadius = 10;
    card.contentViewMargins = NSZeroSize;
    NSView *inside = card.contentView;

    NSTextField *sliderTitle = Label(@"预览亮度", 14, NSFontWeightSemibold, NSColor.labelColor);
    self.selectionLabel = Label(@"—", 23, NSFontWeightSemibold, NSColor.labelColor);
    self.selectionLabel.font = [NSFont monospacedDigitSystemFontOfSize:23 weight:NSFontWeightSemibold];
    NSStackView *levelRow = Stack(@[sliderTitle, Spacer(), self.selectionLabel],
                                  NSUserInterfaceLayoutOrientationHorizontal, NSLayoutAttributeCenterY, 8);
    self.minusButton = [self stepButton:@"minus" label:@"降低 1 尼特" action:@selector(lower:)];
    self.plusButton = [self stepButton:@"plus" label:@"提高 1 尼特" action:@selector(raise:)];
    self.slider = [TBPrecisionSlider new];
    self.slider.continuous = YES;
    self.slider.target = self;
    self.slider.action = @selector(change:);
    self.slider.toolTip = @"使用左右方向键可微调 1 尼特";
    [self.slider setAccessibilityLabel:@"Touch Bar 预览亮度，单位为尼特"];
    [self.slider setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *sliderRow = Stack(@[self.minusButton, self.slider, self.plusButton],
                                   NSUserInterfaceLayoutOrientationHorizontal, NSLayoutAttributeCenterY, 10);
    self.lowLabel = Label(@"", 11, NSFontWeightRegular, NSColor.secondaryLabelColor);
    self.highLabel = Label(@"", 11, NSFontWeightRegular, NSColor.secondaryLabelColor);
    NSStackView *range = Stack(@[self.lowLabel, Spacer(), self.highLabel],
                                NSUserInterfaceLayoutOrientationHorizontal, NSLayoutAttributeCenterY, 0);
    for (NSView *row in @[levelRow, sliderRow, range]) {
        [inside addSubview:row];
        [row.leadingAnchor constraintEqualToAnchor:inside.leadingAnchor constant:16].active = YES;
        [row.trailingAnchor constraintEqualToAnchor:inside.trailingAnchor constant:-16].active = YES;
    }
    [levelRow.topAnchor constraintEqualToAnchor:inside.topAnchor constant:13].active = YES;
    [sliderRow.topAnchor constraintEqualToAnchor:levelRow.bottomAnchor constant:8].active = YES;
    [range.topAnchor constraintEqualToAnchor:sliderRow.bottomAnchor constant:5].active = YES;
    [range.bottomAnchor constraintEqualToAnchor:inside.bottomAnchor constant:-12].active = YES;

    self.currentLabel = Label(@"—", 15, NSFontWeightMedium, NSColor.labelColor);
    self.savedLabel = Label(@"尚未设置", 15, NSFontWeightMedium, NSColor.labelColor);
    NSStackView *current = Stack(@[Label(nativeIdle ? @"调暗后估算亮度" : @"当前系统读数", 12, NSFontWeightRegular, NSColor.secondaryLabelColor), self.currentLabel],
                                 NSUserInterfaceLayoutOrientationVertical, NSLayoutAttributeLeading, 3);
    NSStackView *saved = Stack(@[Label(@"已保存下限", 12, NSFontWeightRegular, NSColor.secondaryLabelColor), self.savedLabel],
                               NSUserInterfaceLayoutOrientationVertical, NSLayoutAttributeLeading, 3);
    NSStackView *metrics = Stack(@[current, saved], NSUserInterfaceLayoutOrientationHorizontal, NSLayoutAttributeTop, 12);
    metrics.distribution = NSStackViewDistributionFillEqually;
    if (!nativeIdle && !self.appleIdlePolicy) [self updateBlackHoldEnabled:NO supported:NO];
    self.policyLabel = Note(nativeIdle
        ? @"保存后，助手按设备亮度和系统调暗系数守住下限。高于下限可以继续调暗，息屏和唤醒由 macOS 控制。"
        : self.appleIdlePolicy);
    self.errorLabel = Note(@"");
    self.errorLabel.textColor = NSColor.systemRedColor;
    self.errorLabel.hidden = YES;

    NSBox *divider = [NSBox new];
    divider.boxType = NSBoxSeparator;
    NSButton *dismiss = [NSButton buttonWithTitle:@"取消" target:self action:@selector(dismiss:)];
    dismiss.keyEquivalent = @"\e";
    NSButton *confirm = [NSButton buttonWithTitle:@"保存下限" target:self action:@selector(confirm:)];
    confirm.keyEquivalent = @"\r";
    NSStackView *buttons = Stack(@[Spacer(), dismiss, confirm], NSUserInterfaceLayoutOrientationHorizontal,
                                 NSLayoutAttributeCenterY, 8);
    NSStackView *body = Stack(@[intro, card, metrics, self.policyLabel, self.errorLabel, divider, buttons],
                               NSUserInterfaceLayoutOrientationVertical, NSLayoutAttributeLeading, 16);
    NSView *content = self.window.contentView;
    [content addSubview:body];
    [NSLayoutConstraint activateConstraints:@[
        [body.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24],
        [body.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],
        [body.topAnchor constraintEqualToAnchor:content.topAnchor constant:20],
        [body.bottomAnchor constraintLessThanOrEqualToAnchor:content.bottomAnchor constant:-16],
        [instruction.widthAnchor constraintEqualToAnchor:intro.widthAnchor],
    ]];
    for (NSView *v in @[intro, card, metrics, self.policyLabel, self.errorLabel, divider, buttons]) {
        [v.widthAnchor constraintEqualToAnchor:body.widthAnchor].active = YES;
    }
    self.window.initialFirstResponder = self.slider;
    [self.window center];
}

- (void)fitWindow {
    [self.window.contentView layoutSubtreeIfNeeded];
    CGFloat bottomSpace = 20;
    NSView *body = self.window.contentView.subviews.firstObject;
    NSSize size = NSMakeSize(520, ceil(body.fittingSize.height) + 20 + bottomSpace);
    NSRect old = self.window.frame;
    NSRect frame = [self.window frameRectForContentRect:NSMakeRect(0, 0, size.width, size.height)];
    frame.origin = NSMakePoint(NSMinX(old), NSMaxY(old) - frame.size.height);
    [self.window setFrame:frame display:YES];
}

- (void)showWithMinimum:(NSInteger)minimum
                maximum:(NSInteger)maximum
              candidate:(NSInteger)candidate
             savedFloor:(NSNumber *)savedFloor
                current:(NSNumber *)current
             nativeIdle:(BOOL)nativeIdle
               activate:(BOOL)activate {
    if (!self.window) [self buildWindowWithNativeIdle:nativeIdle];
    if (!self.sessionActive) {
        self.slider.minValue = minimum;
        self.slider.maxValue = MAX(minimum, maximum);
        self.slider.integerValue = MIN(MAX(candidate, minimum), (NSInteger)self.slider.maxValue);
        self.lowLabel.stringValue = Nits(@(minimum));
        self.highLabel.stringValue = Nits(@((NSInteger)self.slider.maxValue));
        self.savedLabel.stringValue = savedFloor ? Nits(savedFloor) : @"尚未设置";
        self.previewed = nil;
        self.errorLabel.stringValue = @"";
        self.errorLabel.hidden = YES;
        self.sessionActive = YES;
        [self updateSelection];
        [self fitWindow];
    }
    [self updateCurrent:current];
    if (!activate) {
        [self.window orderBack:nil];
        return;
    }
    [NSApp activateIgnoringOtherApps:YES];
    [self.window deminiaturize:nil];
    [self.window makeKeyAndOrderFront:nil];
}

- (void)endPreview {
    if (!self.previewed) return;
    self.previewed = nil;
    if (self.sessionActive && self.errorLabel.isHidden)
        [self showError:@"预览已结束。拖动滑块可重新预览。"];
}

- (void)updateCurrent:(NSNumber *)current {
    NSString *newText = Nits(current);
    if (![self.currentLabel.stringValue isEqualToString:newText]) self.currentLabel.stringValue = newText;
}

- (void)showError:(NSString *)message {
    if (!self.window) return;
    self.errorLabel.stringValue = message;
    self.errorLabel.hidden = message.length == 0;
    [self fitWindow];
}

- (void)updateSelection {
    NSInteger nits = lround(self.slider.doubleValue);
    self.selectionLabel.stringValue = Nits(@(nits));
    self.minusButton.enabled = nits > self.slider.minValue;
    self.plusButton.enabled = nits < self.slider.maxValue;
}

- (void)change:(id)sender {
    if (!self.sessionActive) return;
    NSInteger nits = lround(self.slider.doubleValue);
    [self updateSelection];
    if ([self.previewed isEqualToNumber:@(nits)]) return;
    BOOL didPreview = self.preview(nits);
    if (didPreview) {
        self.previewed = @(nits);
        if (!self.errorLabel.isHidden) [self showError:@""];
    } else {
        self.previewed = nil;
        if (self.errorLabel.isHidden) [self showError:@"无法预览亮度。请唤亮触控栏后再试。"];
    }
}

- (void)lower:(id)sender { [self.slider moveOneStep:-1]; }
- (void)raise:(id)sender { [self.slider moveOneStep:1]; }

- (void)confirm:(id)sender {
    if (!self.sessionActive) return;
    if (self.save(lround(self.slider.doubleValue))) {
        self.sessionActive = NO;
        [self.window close];
    } else if (self.errorLabel.isHidden) {
        [self showError:@"最低亮度未能保存。请检查触控栏状态后再试。"];
    }
}
- (void)dismiss:(id)sender { [self close]; }
- (void)close {
    if (self.sessionActive) {
        [self cancelSession];
        [self.window close];
    }
}
- (void)windowWillClose:(NSNotification *)notification {
    [self cancelSession];
}
- (void)cancelSession {
    if (self.sessionActive) {
        self.sessionActive = NO;
        self.cancel();
    }
    self.previewed = nil;
}
@end
