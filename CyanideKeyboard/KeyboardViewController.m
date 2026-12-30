// Cyanide Keyboard — see KeyboardViewController.h for why this
// extension exists and the credits/license note.

#import "KeyboardViewController.h"

typedef NS_ENUM(NSInteger, CYKBPage) {
    CYKBPageLetters = 0,
    CYKBPageSymbols = 1,
    CYKBPageSymbols2 = 2,
};

@interface CYKBTheme : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong) UIColor *background;
@property (nonatomic, strong) UIColor *key;
@property (nonatomic, strong) UIColor *keyText;
@property (nonatomic, strong) UIColor *specialKey;
@property (nonatomic, strong) UIColor *specialKeyText;
@property (nonatomic, strong) UIColor *accent;
+ (NSArray<CYKBTheme *> *)allThemes;
@end

@implementation CYKBTheme
+ (instancetype)themeNamed:(NSString *)name
                background:(UIColor *)background
                       key:(UIColor *)key
                   keyText:(UIColor *)keyText
                specialKey:(UIColor *)specialKey
            specialKeyText:(UIColor *)specialKeyText
                    accent:(UIColor *)accent {
    CYKBTheme *theme = [[CYKBTheme alloc] init];
    theme.name = name;
    theme.background = background;
    theme.key = key;
    theme.keyText = keyText;
    theme.specialKey = specialKey;
    theme.specialKeyText = specialKeyText;
    theme.accent = accent;
    return theme;
}

+ (UIColor *)rgb:(NSInteger)r g:(NSInteger)g b:(NSInteger)b {
    return [UIColor colorWithRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:1.0];
}

+ (NSArray<CYKBTheme *> *)allThemes {
    static NSArray<CYKBTheme *> *themes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        themes = @[
            [self themeNamed:@"Cyanide"
                  background:[self rgb:8 g:20 b:22]
                         key:[self rgb:18 g:44 b:48]
                     keyText:[UIColor whiteColor]
                  specialKey:[self rgb:10 g:32 b:36]
              specialKeyText:[self rgb:140 g:230 b:220]
                      accent:[self rgb:0 g:200 b:190]],
            [self themeNamed:@"Stock Light"
                  background:[self rgb:209 g:213 b:219]
                         key:[UIColor whiteColor]
                     keyText:[UIColor blackColor]
                  specialKey:[self rgb:172 g:177 b:186]
              specialKeyText:[UIColor blackColor]
                      accent:[UIColor systemBlueColor]],
            [self themeNamed:@"Stock Dark"
                  background:[self rgb:28 g:28 b:30]
                         key:[self rgb:99 g:99 b:102]
                     keyText:[UIColor whiteColor]
                  specialKey:[self rgb:58 g:58 b:60]
              specialKeyText:[UIColor whiteColor]
                      accent:[UIColor systemBlueColor]],
            [self themeNamed:@"Sakura"
                  background:[self rgb:255 g:238 b:244]
                         key:[UIColor whiteColor]
                     keyText:[self rgb:120 g:40 b:70]
                  specialKey:[self rgb:248 g:200 b:218]
              specialKeyText:[self rgb:120 g:40 b:70]
                      accent:[self rgb:230 g:90 b:140]],
            [self themeNamed:@"Midnight"
                  background:[self rgb:10 g:12 b:32]
                         key:[self rgb:30 g:36 b:72]
                     keyText:[self rgb:220 g:228 b:255]
                  specialKey:[self rgb:18 g:22 b:48]
              specialKeyText:[self rgb:160 g:180 b:255]
                      accent:[self rgb:120 g:140 b:255]],
            [self themeNamed:@"Paper"
                  background:[self rgb:240 g:234 b:218]
                         key:[self rgb:252 g:248 b:238]
                     keyText:[self rgb:60 g:50 b:35]
                  specialKey:[self rgb:222 g:212 b:190]
              specialKeyText:[self rgb:60 g:50 b:35]
                      accent:[self rgb:170 g:120 b:60]],
        ];
    });
    return themes;
}
@end

@interface KeyboardViewController ()
@property (nonatomic, strong) UIStackView *rootStack;
@property (nonatomic, assign) CYKBPage page;
@property (nonatomic, assign) BOOL shifted;
@property (nonatomic, assign) BOOL capsLocked;
@property (nonatomic, assign) BOOL emojiBarVisible;
@property (nonatomic, assign) NSInteger themeIndex;
@property (nonatomic, strong) NSTimer *deleteTimer;
@property (nonatomic, assign) CGFloat spaceSwipeAccumulator;
@end

@implementation KeyboardViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.themeIndex = [[NSUserDefaults standardUserDefaults] integerForKey:@"CYKBThemeIndex"];
    if (self.themeIndex < 0 || self.themeIndex >= (NSInteger)[CYKBTheme allThemes].count) {
        self.themeIndex = 0;
    }
    self.emojiBarVisible = [[NSUserDefaults standardUserDefaults] boolForKey:@"CYKBEmojiBar"];
    [self rebuild];
}

- (CYKBTheme *)theme {
    return [[CYKBTheme allThemes] objectAtIndex:(NSUInteger)self.themeIndex];
}

- (void)rebuild {
    [self.rootStack removeFromSuperview];
    CYKBTheme *theme = self.theme;
    self.view.backgroundColor = theme.background;
    if ([self.inputView isKindOfClass:[UIInputView class]]) {
        ((UIInputView *)self.inputView).allowsSelfSizing = YES;
    }

    UIStackView *root = [[UIStackView alloc] init];
    root.axis = UILayoutConstraintAxisVertical;
    root.spacing = 6;
    root.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:4],
        [root.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-4],
        [root.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:6],
        [root.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-6],
    ]];
    self.rootStack = root;

    [root addArrangedSubview:[self utilityRow]];
    if (self.emojiBarVisible) {
        [root addArrangedSubview:[self emojiRow]];
    }
    for (NSArray<NSString *> *row in [self keyRows]) {
        [root addArrangedSubview:[self rowWithKeys:row]];
    }
    [root addArrangedSubview:[self bottomRow]];
}

// MARK: - Rows

- (NSArray<NSArray<NSString *> *> *)keyRows {
    switch (self.page) {
        case CYKBPageSymbols:
            return @[
                @[@"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9", @"0"],
                @[@"-", @"/", @":", @";", @"(", @")", @"$", @"&", @"@", @"\""],
                @[@"#+=|page2", @".", @",", @"?", @"!", @"'", @"⌫|delete"],
            ];
        case CYKBPageSymbols2:
            return @[
                @[@"[", @"]", @"{", @"}", @"#", @"%", @"^", @"*", @"+", @"="],
                @[@"_", @"\\", @"|", @"~", @"<", @">", @"€", @"£", @"¥", @"•"],
                @[@"123|page1", @".", @",", @"?", @"!", @"'", @"⌫|delete"],
            ];
        case CYKBPageLetters:
        default: {
            BOOL upper = self.shifted || self.capsLocked;
            NSMutableArray<NSArray<NSString *> *> *rows = [NSMutableArray array];
            for (NSString *letters in @[@"qwertyuiop", @"asdfghjkl"]) {
                NSMutableArray<NSString *> *row = [NSMutableArray array];
                for (NSUInteger i = 0; i < letters.length; i++) {
                    NSString *ch = [letters substringWithRange:NSMakeRange(i, 1)];
                    [row addObject:upper ? ch.uppercaseString : ch];
                }
                [rows addObject:row];
            }
            NSMutableArray<NSString *> *third = [NSMutableArray array];
            [third addObject:self.capsLocked ? @"⇪|shift" : @"⇧|shift"];
            for (NSUInteger i = 0; i < @"zxcvbnm".length; i++) {
                NSString *ch = [@"zxcvbnm" substringWithRange:NSMakeRange(i, 1)];
                [third addObject:upper ? ch.uppercaseString : ch];
            }
            [third addObject:@"⌫|delete"];
            [rows addObject:third];
            return rows;
        }
    }
}

// Key spec: "title" inserts title; "title|action" runs an action.
- (UIStackView *)rowWithKeys:(NSArray<NSString *> *)keys {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 5;
    row.distribution = UIStackViewDistributionFillEqually;
    for (NSString *spec in keys) {
        NSArray<NSString *> *parts = [spec componentsSeparatedByString:@"|"];
        NSString *title = parts.firstObject;
        NSString *action = parts.count > 1 ? [parts objectAtIndex:1] : nil;
        BOOL special = action != nil;
        UIButton *button = [self keyButtonWithTitle:title special:special];
        if ([action isEqualToString:@"shift"]) {
            [button addTarget:self action:@selector(shiftTapped) forControlEvents:UIControlEventTouchUpInside];
            UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(shiftDoubleTapped)];
            doubleTap.numberOfTapsRequired = 2;
            [button addGestureRecognizer:doubleTap];
            if (self.shifted || self.capsLocked) {
                button.backgroundColor = self.theme.accent;
            }
        } else if ([action isEqualToString:@"delete"]) {
            [button addTarget:self action:@selector(deleteTapped) forControlEvents:UIControlEventTouchUpInside];
            UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(deleteHeld:)];
            hold.minimumPressDuration = 0.35;
            [button addGestureRecognizer:hold];
            UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(deleteWordSwiped)];
            swipe.direction = UISwipeGestureRecognizerDirectionLeft;
            [button addGestureRecognizer:swipe];
        } else if ([action isEqualToString:@"page1"]) {
            [button addTarget:self action:@selector(symbolsPageTapped) forControlEvents:UIControlEventTouchUpInside];
        } else if ([action isEqualToString:@"page2"]) {
            [button addTarget:self action:@selector(symbols2PageTapped) forControlEvents:UIControlEventTouchUpInside];
        } else {
            button.accessibilityIdentifier = title;
            [button addTarget:self action:@selector(characterTapped:) forControlEvents:UIControlEventTouchUpInside];
        }
        [button.heightAnchor constraintEqualToConstant:46].active = YES;
        [row addArrangedSubview:button];
    }
    return row;
}

- (UIStackView *)utilityRow {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 5;
    row.distribution = UIStackViewDistributionFillEqually;

    // Extra keys the stock keyboard does not offer in one place:
    // theme cycle, emoji bar, cursor arrows, tab, paste, dismiss.
    NSArray<NSArray<NSString *> *> *items = @[
        @[@"🎨", @"theme"],
        @[@"😀", @"emoji"],
        @[@"←", @"cursorLeft"],
        @[@"→", @"cursorRight"],
        @[@"⇥", @"tab"],
        @[@"⎘", @"paste"],
        @[@"⌄", @"dismiss"],
    ];
    if (self.needsInputModeSwitchKey) {
        items = [@[@[@"🌐", @"nextKeyboard"]] arrayByAddingObjectsFromArray:items];
    }
    for (NSArray<NSString *> *item in items) {
        UIButton *button = [self keyButtonWithTitle:[item objectAtIndex:0] special:YES];
        button.accessibilityLabel = [item objectAtIndex:1];
        SEL selector = NSSelectorFromString([[item objectAtIndex:1] stringByAppendingString:@"Tapped"]);
        [button addTarget:self action:selector forControlEvents:UIControlEventTouchUpInside];
        [button.heightAnchor constraintEqualToConstant:36].active = YES;
        [row addArrangedSubview:button];
    }
    return row;
}

- (UIScrollView *)emojiRow {
    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.showsHorizontalScrollIndicator = NO;
    [scroll.heightAnchor constraintEqualToConstant:40].active = YES;
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 4;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [row.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [row.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [row.heightAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.heightAnchor],
    ]];
    NSArray<NSString *> *emoji = @[@"😀", @"😂", @"🥹", @"😍", @"🤔", @"😴", @"🔥", @"✨",
                                   @"👍", @"🙏", @"💯", @"🎉", @"❤️", @"👀", @"🫡", @"🐱"];
    for (NSString *symbol in emoji) {
        UIButton *button = [self keyButtonWithTitle:symbol special:NO];
        button.accessibilityIdentifier = symbol;
        [button addTarget:self action:@selector(characterTapped:) forControlEvents:UIControlEventTouchUpInside];
        [button.widthAnchor constraintEqualToConstant:44].active = YES;
        [row addArrangedSubview:button];
    }
    return scroll;
}

- (UIStackView *)bottomRow {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 5;

    UIButton *page = [self keyButtonWithTitle:(self.page == CYKBPageLetters ? @"123" : @"ABC") special:YES];
    [page addTarget:self action:@selector(pageToggleTapped) forControlEvents:UIControlEventTouchUpInside];

    UIButton *space = [self keyButtonWithTitle:self.theme.name special:NO];
    space.titleLabel.font = [UIFont systemFontOfSize:13];
    [space addTarget:self action:@selector(spaceTapped) forControlEvents:UIControlEventTouchUpInside];
    // SwipeSelection-style gesture: drag on the space bar to move
    // the cursor, one character per ~8pt.
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(spacePanned:)];
    [space addGestureRecognizer:pan];

    UIButton *period = [self keyButtonWithTitle:@"." special:NO];
    period.accessibilityIdentifier = @".";
    [period addTarget:self action:@selector(characterTapped:) forControlEvents:UIControlEventTouchUpInside];

    UIButton *returnKey = [self keyButtonWithTitle:[self returnKeyTitle] special:YES];
    [returnKey addTarget:self action:@selector(returnTapped) forControlEvents:UIControlEventTouchUpInside];

    for (UIButton *button in @[page, space, period, returnKey]) {
        [button.heightAnchor constraintEqualToConstant:46].active = YES;
        [row addArrangedSubview:button];
    }
    [page.widthAnchor constraintEqualToAnchor:row.widthAnchor multiplier:0.16].active = YES;
    [period.widthAnchor constraintEqualToAnchor:row.widthAnchor multiplier:0.10].active = YES;
    [returnKey.widthAnchor constraintEqualToAnchor:row.widthAnchor multiplier:0.24].active = YES;
    return row;
}

- (NSString *)returnKeyTitle {
    switch (self.textDocumentProxy.returnKeyType) {
        case UIReturnKeyGo: return @"Go";
        case UIReturnKeySearch: return @"Search";
        case UIReturnKeySend: return @"Send";
        case UIReturnKeyDone: return @"Done";
        case UIReturnKeyNext: return @"Next";
        case UIReturnKeyJoin: return @"Join";
        case UIReturnKeyRoute: return @"Route";
        case UIReturnKeyEmergencyCall: return @"Call";
        case UIReturnKeyContinue: return @"Continue";
        case UIReturnKeyDefault:
        default: return @"return";
    }
}

- (UIButton *)keyButtonWithTitle:(NSString *)title special:(BOOL)special {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    CYKBTheme *theme = self.theme;
    button.backgroundColor = special ? theme.specialKey : theme.key;
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:(special ? theme.specialKeyText : theme.keyText)
                 forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:20];
    button.layer.cornerRadius = 6;
    button.layer.shadowColor = [UIColor blackColor].CGColor;
    button.layer.shadowOpacity = 0.25;
    button.layer.shadowOffset = CGSizeMake(0, 1);
    button.layer.shadowRadius = 0;
    return button;
}

// MARK: - Actions

- (void)characterTapped:(UIButton *)sender {
    [self.textDocumentProxy insertText:sender.accessibilityIdentifier ?: @""];
    if (self.shifted && !self.capsLocked) {
        self.shifted = NO;
        [self rebuild];
    }
}

- (void)shiftTapped {
    if (self.capsLocked) {
        self.capsLocked = NO;
        self.shifted = NO;
    } else {
        self.shifted = !self.shifted;
    }
    [self rebuild];
}

- (void)shiftDoubleTapped {
    self.capsLocked = YES;
    self.shifted = NO;
    [self rebuild];
}

- (void)deleteTapped {
    [self.textDocumentProxy deleteBackward];
}

- (void)deleteHeld:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        self.deleteTimer = [NSTimer scheduledTimerWithTimeInterval:0.08
                                                              target:self
                                                            selector:@selector(deleteTapped)
                                                            userInfo:nil
                                                             repeats:YES];
    } else if (gesture.state == UIGestureRecognizerStateEnded ||
               gesture.state == UIGestureRecognizerStateCancelled ||
               gesture.state == UIGestureRecognizerStateFailed) {
        [self.deleteTimer invalidate];
        self.deleteTimer = nil;
    }
}

// Swipe left on delete removes the previous word.
- (void)deleteWordSwiped {
    NSString *before = self.textDocumentProxy.documentContextBeforeInput;
    if (before.length == 0) {
        return;
    }
    NSUInteger i = before.length;
    while (i > 0 && [NSCharacterSet.whitespaceCharacterSet characterIsMember:[before characterAtIndex:i - 1]]) {
        i--;
    }
    while (i > 0 && ![NSCharacterSet.whitespaceCharacterSet characterIsMember:[before characterAtIndex:i - 1]]) {
        i--;
    }
    NSUInteger count = before.length - i;
    for (NSUInteger n = 0; n < count; n++) {
        [self.textDocumentProxy deleteBackward];
    }
}

- (void)spaceTapped {
    [self.textDocumentProxy insertText:@" "];
}

- (void)spacePanned:(UIPanGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        self.spaceSwipeAccumulator = 0;
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        CGFloat dx = [gesture translationInView:self.view].x;
        CGFloat delta = dx - self.spaceSwipeAccumulator;
        NSInteger steps = (NSInteger)(delta / 8.0);
        if (steps != 0) {
            [self.textDocumentProxy adjustTextPositionByCharacterOffset:steps];
            self.spaceSwipeAccumulator += steps * 8.0;
        }
    }
}

- (void)returnTapped {
    [self.textDocumentProxy insertText:@"\n"];
}

- (void)pageToggleTapped {
    self.page = (self.page == CYKBPageLetters) ? CYKBPageSymbols : CYKBPageLetters;
    [self rebuild];
}

- (void)symbolsPageTapped {
    self.page = CYKBPageSymbols;
    [self rebuild];
}

- (void)symbols2PageTapped {
    self.page = CYKBPageSymbols2;
    [self rebuild];
}

- (void)themeTapped {
    self.themeIndex = (self.themeIndex + 1) % (NSInteger)[CYKBTheme allThemes].count;
    [[NSUserDefaults standardUserDefaults] setInteger:self.themeIndex forKey:@"CYKBThemeIndex"];
    [self rebuild];
}

- (void)emojiTapped {
    self.emojiBarVisible = !self.emojiBarVisible;
    [[NSUserDefaults standardUserDefaults] setBool:self.emojiBarVisible forKey:@"CYKBEmojiBar"];
    [self rebuild];
}

- (void)cursorLeftTapped {
    [self.textDocumentProxy adjustTextPositionByCharacterOffset:-1];
}

- (void)cursorRightTapped {
    [self.textDocumentProxy adjustTextPositionByCharacterOffset:1];
}

- (void)tabTapped {
    [self.textDocumentProxy insertText:@"\t"];
}

- (void)pasteTapped {
    // Requires Full Access; without it the pasteboard reads empty.
    NSString *text = [UIPasteboard generalPasteboard].string;
    if (text.length > 0) {
        [self.textDocumentProxy insertText:text];
    }
}

- (void)dismissTapped {
    [self dismissKeyboard];
}

- (void)nextKeyboardTapped {
    [self advanceToNextInputMode];
}

- (void)textWillChange:(id<UITextInput>)textInput {
    [super textWillChange:textInput];
}

- (void)textDidChange:(id<UITextInput>)textInput {
    [super textDidChange:textInput];
    // Return-key label and globe-key presence can change per field.
    [self rebuild];
}

@end
