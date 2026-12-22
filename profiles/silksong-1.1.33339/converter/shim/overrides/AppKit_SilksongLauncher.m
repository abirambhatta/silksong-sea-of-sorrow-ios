// Silksong pre-game launcher: shown before the Mac app's launch code runs, so settings and
// save files can be changed while the game has nothing open. Play hands control to the game.
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <dlfcn.h>

extern NSArray<NSString *> *SKPadButtonNames(void) __attribute__((weak_import));
extern NSDictionary<NSString *, NSNumber *> *SKPadDefaultMap(void) __attribute__((weak_import));
extern NSDictionary<NSString *, NSNumber *> *SKPadMap(void) __attribute__((weak_import));
extern GCControllerButtonInput *SKPadButton(GCExtendedGamepad *, NSString *) __attribute__((weak_import));

static BOOL gLauncherActive;
BOOL SKLauncherIsActive(void) { return gLauncherActive; }

static const NSInteger SKSlots = 4;
static const uint8_t SKSaveHeader[] = {0x00,0x01,0x00,0x00,0x00,0xff,0xff,0xff,0xff,0x01,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x06,0x01,0x00,0x00,0x00};

static UIColor *SKIvory(void) { return [UIColor colorWithRed:.93 green:.89 blue:.82 alpha:1]; }
static UIColor *SKGold(void) { return [UIColor colorWithRed:.79 green:.66 blue:.42 alpha:1]; }
static UIColor *SKCrimson(void) { return [UIColor colorWithRed:.62 green:.12 blue:.13 alpha:1]; }
static UIFont *SKSerif(CGFloat size, BOOL bold) {
    return [UIFont fontWithName:bold ? @"Cochin-Bold" : @"Cochin" size:size] ?: [UIFont systemFontOfSize:size weight:bold ? UIFontWeightSemibold : UIFontWeightRegular];
}
static NSAttributedString *SKSpaced(NSString *text, UIFont *font, UIColor *color, CGFloat kern) {
    return [[NSAttributedString alloc] initWithString:text attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: color, NSKernAttributeName: @(kern)}];
}

static NSString *SKResource(NSString *name) {
    NSMutableArray *dirs = [NSMutableArray arrayWithObject:NSBundle.mainBundle.bundlePath];
    Dl_info info = {0};
    if (dladdr((const void *)SKLauncherIsActive, &info) && info.dli_fname)
        [dirs insertObject:[[@(info.dli_fname) stringByDeletingLastPathComponent] stringByDeletingLastPathComponent] atIndex:0];
    for (NSString *d in dirs) {
        NSString *p = [[d stringByAppendingPathComponent:@"SilksongControls"] stringByAppendingPathComponent:name];
        if ([NSFileManager.defaultManager fileExistsAtPath:p]) return p;
    }
    return nil;
}

// Unity's Application.persistentDataPath on a Mac is ~/Library/Application Support/<bundle id>;
// with no store SDK the game keeps its saves in the "default" folder under it.
static NSString *SKSaveDir(void) {
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [[support stringByAppendingPathComponent:NSBundle.mainBundle.bundleIdentifier ?: @"com.example.silksongport"] stringByAppendingPathComponent:@"default"];
}
static NSString *SKSlotPath(NSInteger slot) { return [SKSaveDir() stringByAppendingPathComponent:[NSString stringWithFormat:@"user%ld.dat", (long)slot]]; }
static NSString *SKStamp(void) {
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat = @"yyyyMMdd-HHmmss";
    return [f stringFromDate:NSDate.date];
}
// Never delete a save outright: replaced or removed slots go to default/LauncherBackups.
static BOOL SKBackupSlot(NSInteger slot, NSError **error) {
    NSString *path = SKSlotPath(slot);
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) return YES;
    NSString *dir = [SKSaveDir() stringByAppendingPathComponent:@"LauncherBackups"];
    if (![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    NSString *dest = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"user%ld-%@.dat", (long)slot, SKStamp()]];
    return [NSFileManager.defaultManager moveItemAtPath:path toPath:dest error:error];
}

// Minimal .zip reader (central directory; stored or deflated) for saves shared as zips.
static uint32_t SKLE32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static uint16_t SKLE16(const uint8_t *p) { return p[0] | p[1] << 8; }
static NSData *SKSaveFromZip(NSData *zip) {
    const uint8_t *b = zip.bytes; NSUInteger n = zip.length;
    if (n < 22) return nil;
    NSInteger eocd = -1;
    for (NSInteger i = n - 22; i >= 0 && i >= (NSInteger)n - 65557; i--) if (SKLE32(b + i) == 0x06054b50) { eocd = i; break; }
    if (eocd < 0) return nil;
    uint16_t count = SKLE16(b + eocd + 10); uint32_t cd = SKLE32(b + eocd + 16);
    NSData *fallback = nil;
    for (uint16_t e = 0; e < count && cd + 46 <= n; e++) {
        const uint8_t *h = b + cd;
        if (SKLE32(h) != 0x02014b50) break;
        uint16_t method = SKLE16(h + 10), nameLen = SKLE16(h + 28), extraLen = SKLE16(h + 30), commentLen = SKLE16(h + 32);
        uint32_t csize = SKLE32(h + 20), usize = SKLE32(h + 24), local = SKLE32(h + 42);
        if (cd + 46 + nameLen > n) break;
        NSString *name = [[NSString alloc] initWithBytes:h + 46 length:nameLen encoding:NSUTF8StringEncoding].lastPathComponent;
        cd += 46 + nameLen + extraLen + commentLen;
        if (![name.pathExtension.lowercaseString isEqualToString:@"dat"] || [name hasPrefix:@"._"] || local + 30 > n) continue;
        NSUInteger start = local + 30 + SKLE16(b + local + 26) + SKLE16(b + local + 28);
        if (start + csize > n || usize > 64u << 20) continue;
        NSData *out = nil;
        if (method == 0) out = [zip subdataWithRange:NSMakeRange(start, csize)];
        else if (method == 8) {
            size_t (*decode)(uint8_t *, size_t, const uint8_t *, size_t, void *, int) = dlsym(dlopen("/usr/lib/libcompression.dylib", RTLD_LAZY), "compression_decode_buffer");
            NSMutableData *buf = [NSMutableData dataWithLength:usize];
            if (decode && decode(buf.mutableBytes, usize, b + start, csize, NULL, 0x205 /* COMPRESSION_ZLIB: raw deflate */) == usize) out = buf;
        }
        if (!out) continue;
        if ([name.lowercaseString hasPrefix:@"user"]) return out;
        if (!fallback) fallback = out;
    }
    return fallback;
}
static BOOL SKLooksLikeSave(NSData *d) {
    return d.length > sizeof SKSaveHeader + 16 && memcmp(d.bytes, SKSaveHeader, sizeof SKSaveHeader) == 0;
}

static NSString *SKActionName(NSInteger key) {
    NSDictionary *names = @{@6: @"Jump", @7: @"Attack", @8: @"Dash", @0: @"Bind", @1: @"Harpoon", @3: @"Skill / Tool", @2: @"Needolin",
                            @48: @"Quick Map", @9: @"Challenge", @34: @"Inventory", @46: @"Map", @53: @"Pause"};
    return names[@(key)] ?: [NSString stringWithFormat:@"Key %ld", (long)key];
}

extern UIView *SKMakeLayoutEditor(CGRect frame, void (^done)(void)) __attribute__((weak_import));

@interface SKLauncher : UIViewController <UIDocumentPickerDelegate>
@property (copy) void (^start)(void);
@property UIStackView *menu;
@property UIView *sheet;
@property UIStackView *body;
@property UILabel *sheetTitle;
@property NSString *page;
@property NSInteger importSlot;
@property UILabel *status;
@property UIImageView *art;
@end

@implementation SKLauncher
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;  // dark menus, pickers and alerts
    UIImageView *art = [[UIImageView alloc] initWithFrame:self.view.bounds];
    art.image = [UIImage imageWithContentsOfFile:SKResource(@"LauncherArt.jpg")];
    art.contentMode = UIViewContentModeScaleAspectFill;
    self.art = art;
    self.view.clipsToBounds = YES;
    [self.view addSubview:art];

    CAGradientLayer *shade = [CAGradientLayer layer];
    shade.colors = @[(id)[UIColor colorWithWhite:0 alpha:.82].CGColor, (id)[UIColor colorWithWhite:0 alpha:.25].CGColor, (id)UIColor.clearColor.CGColor];
    shade.locations = @[@0, @.32, @.55];
    shade.startPoint = CGPointMake(0, .5); shade.endPoint = CGPointMake(1, .5);
    UIView *shadeView = [[UIView alloc] initWithFrame:self.view.bounds];
    shadeView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight; shadeView.userInteractionEnabled = NO;
    shade.frame = CGRectMake(0, 0, 4000, 4000);
    [shadeView.layer addSublayer:shade];
    [self.view addSubview:shadeView];

    self.menu = [UIStackView new];
    self.menu.axis = UILayoutConstraintAxisVertical; self.menu.alignment = UIStackViewAlignmentLeading; self.menu.spacing = 6;
    self.menu.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.menu];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.menu.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:28],
        [self.menu.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor constant:-6]]];

    UIButton *play = [self menuButton:@"PLAY" size:40 action:@selector(play)];
    [play setAttributedTitle:SKSpaced(@"PLAY", SKSerif(40, YES), SKIvory(), 6) forState:UIControlStateNormal];
    [self.menu addArrangedSubview:play];
    UIView *rule = [UIView new]; rule.backgroundColor = SKCrimson();
    rule.translatesAutoresizingMaskIntoConstraints = NO;
    [rule.heightAnchor constraintEqualToConstant:1.5].active = YES; [rule.widthAnchor constraintEqualToConstant:150].active = YES;
    [self.menu addArrangedSubview:rule];
    [self.menu setCustomSpacing:12 afterView:rule];
    [self.menu addArrangedSubview:[self menuButton:@"SETTINGS" size:21 action:@selector(openSettings)]];
    [self.menu addArrangedSubview:[self menuButton:@"CONTROLLER" size:21 action:@selector(openController)]];
    [self.menu addArrangedSubview:[self menuButton:@"SAVES" size:21 action:@selector(openSaves)]];
    [self.menu addArrangedSubview:[self menuButton:@"CREDITS" size:21 action:@selector(openCredits)]];

    UILabel *footer = [UILabel new];
    NSString *version = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"";
    footer.attributedText = SKSpaced([NSString stringWithFormat:@"SEA OF SORROW  ·  %@  ·  iOS PORT", version], SKSerif(12, NO), [SKIvory() colorWithAlphaComponent:.55], 2);
    footer.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:footer];
    self.status = [UILabel new];
    self.status.font = SKSerif(15, NO); self.status.textColor = SKGold(); self.status.numberOfLines = 2;
    self.status.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.status];
    [NSLayoutConstraint activateConstraints:@[
        [footer.leadingAnchor constraintEqualToAnchor:self.menu.leadingAnchor],
        [footer.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-10],
        [self.status.leadingAnchor constraintEqualToAnchor:self.menu.leadingAnchor],
        [self.status.topAnchor constraintEqualToAnchor:self.menu.bottomAnchor constant:18],
        [self.status.widthAnchor constraintLessThanOrEqualToConstant:300]]];
}

// Fill the width and crop mostly from the bottom, so the logo at the top of the art stays in view.
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGSize b = self.view.bounds.size, i = self.art.image.size;
    if (i.width <= 0 || i.height <= 0) { self.art.frame = self.view.bounds; return; }
    CGFloat scale = MAX(b.width / i.width, b.height / i.height);
    CGSize s = CGSizeMake(i.width * scale, i.height * scale);
    self.art.frame = CGRectMake((b.width - s.width) / 2, -(s.height - b.height) * .2, s.width, s.height);
}

- (UIButton *)menuButton:(NSString *)title size:(CGFloat)size action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    [b setAttributedTitle:SKSpaced(title, SKSerif(size, NO), SKIvory(), 4) forState:UIControlStateNormal];
    [b setAttributedTitle:SKSpaced(title, SKSerif(size, NO), SKGold(), 4) forState:UIControlStateHighlighted];
    b.contentEdgeInsets = UIEdgeInsetsMake(4, 0, 4, 24);
    b.accessibilityLabel = title.capitalizedString;
    [b setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self bindControllers];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(bindControllers) name:GCControllerDidConnectNotification object:nil];
}

// Controller on the launcher: A = Play (or close a page), B = close a page.
- (void)bindControllers {
    __weak SKLauncher *weak = self;
    for (GCController *c in GCController.controllers) {
        GCExtendedGamepad *p = c.extendedGamepad;
        if (!p) continue;
        p.buttonA.pressedChangedHandler = ^(GCControllerButtonInput *b, float v, BOOL pressed) {
            if (!pressed) return;
            dispatch_async(dispatch_get_main_queue(), ^{ if (weak.sheet) [weak closeSheet]; else [weak play]; });
        };
        p.buttonB.pressedChangedHandler = ^(GCControllerButtonInput *b, float v, BOOL pressed) {
            if (pressed) dispatch_async(dispatch_get_main_queue(), ^{ [weak closeSheet]; });
        };
    }
}
- (void)unbindControllers {
    for (GCController *c in GCController.controllers) {
        c.extendedGamepad.buttonA.pressedChangedHandler = nil;
        c.extendedGamepad.buttonB.pressedChangedHandler = nil;
    }
    [NSNotificationCenter.defaultCenter removeObserver:self name:GCControllerDidConnectNotification object:nil];
}

- (void)play {
    if (!self.start) return;
    void (^start)(void) = self.start;
    self.start = nil;
    [self unbindControllers];
    [self closeSheet];
    self.menu.userInteractionEnabled = NO;
    self.status.text = @"Loading…";
    [NSNotificationCenter.defaultCenter postNotificationName:@"SKSettingsChanged" object:nil];
    // Let "Loading…" draw, run the game's launch code (it blocks the main thread while the
    // engine starts), then fade the launcher out over the game's first frames.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        gLauncherActive = NO;
        NSLog(@"SHIM Silksong launcher: Play");
        start();
        dispatch_async(dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:.45 animations:^{ self.view.alpha = 0; } completion:^(BOOL done) {
                [self.presentingViewController dismissViewControllerAnimated:NO completion:nil];
            }];
        });
    });
}

// MARK: pages
- (void)openSheet:(NSString *)title {
    [self.sheet removeFromSuperview];
    UIVisualEffectView *sheet = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    sheet.backgroundColor = [UIColor colorWithWhite:0 alpha:.55];
    sheet.layer.cornerRadius = 20; sheet.clipsToBounds = YES;
    sheet.layer.borderWidth = 1; sheet.layer.borderColor = [SKGold() colorWithAlphaComponent:.35].CGColor;
    sheet.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:sheet];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [sheet.leadingAnchor constraintEqualToAnchor:self.menu.trailingAnchor constant:28],
        [sheet.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [sheet.topAnchor constraintEqualToAnchor:safe.topAnchor constant:14],
        [sheet.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-14]]];
    self.sheet = sheet;

    UILabel *header = [UILabel new];
    header.attributedText = SKSpaced(title.uppercaseString, SKSerif(22, YES), SKIvory(), 4);
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    close.tintColor = SKIvory(); close.accessibilityLabel = @"Close";
    [close addTarget:self action:@selector(closeSheet) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *top = [[UIStackView alloc] initWithArrangedSubviews:@[header, [UIView new], close]];
    top.translatesAutoresizingMaskIntoConstraints = NO;
    [sheet.contentView addSubview:top];

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO; scroll.alwaysBounceVertical = YES;
    [sheet.contentView addSubview:scroll];
    self.body = [UIStackView new];
    self.body.axis = UILayoutConstraintAxisVertical; self.body.spacing = 10;
    self.body.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:self.body];
    UIView *c = sheet.contentView;
    [NSLayoutConstraint activateConstraints:@[
        [top.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:22],
        [top.trailingAnchor constraintEqualToAnchor:c.trailingAnchor constant:-16],
        [top.topAnchor constraintEqualToAnchor:c.topAnchor constant:14],
        [close.widthAnchor constraintEqualToConstant:36], [close.heightAnchor constraintEqualToConstant:36],
        [scroll.leadingAnchor constraintEqualToAnchor:c.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:c.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:top.bottomAnchor constant:6],
        [scroll.bottomAnchor constraintEqualToAnchor:c.bottomAnchor],
        [self.body.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:22],
        [self.body.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-22],
        [self.body.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:4],
        [self.body.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-18],
        [self.body.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-44]]];
}
- (void)closeSheet {
    [self.sheet removeFromSuperview];
    self.sheet = nil; self.page = nil;
}
- (void)reloadPage {
    NSString *page = self.page;
    CGPoint offset = [(UIScrollView *)self.body.superview contentOffset];
    if ([page isEqualToString:@"settings"]) [self openSettings];
    else if ([page isEqualToString:@"controller"]) [self openController];
    else if ([page isEqualToString:@"saves"]) [self openSaves];
    else if ([page isEqualToString:@"credits"]) [self openCredits];
    [self.view layoutIfNeeded];
    [(UIScrollView *)self.body.superview setContentOffset:offset];
}

- (void)section:(NSString *)title {
    UILabel *l = [UILabel new];
    l.attributedText = SKSpaced(title.uppercaseString, SKSerif(13, YES), SKGold(), 3);
    [self.body addArrangedSubview:l];
    [self.body setCustomSpacing:4 afterView:l];
    if (self.body.arrangedSubviews.count > 1) [self.body setCustomSpacing:22 afterView:self.body.arrangedSubviews[self.body.arrangedSubviews.count - 2]];
}
- (void)note:(NSString *)text {
    UILabel *l = [UILabel new];
    l.text = text; l.numberOfLines = 0;
    l.font = [UIFont systemFontOfSize:13]; l.textColor = [SKIvory() colorWithAlphaComponent:.65];
    [self.body addArrangedSubview:l];
}
- (UIView *)row:(NSString *)title detail:(NSString *)detail control:(UIView *)control {
    UILabel *t = [UILabel new];
    t.text = title; t.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium]; t.textColor = SKIvory();
    UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[t]];
    labels.axis = UILayoutConstraintAxisVertical; labels.spacing = 2;
    if (detail.length) {
        UILabel *d = [UILabel new];
        d.text = detail; d.numberOfLines = 0; d.font = [UIFont systemFontOfSize:12.5]; d.textColor = [SKIvory() colorWithAlphaComponent:.55];
        [labels addArrangedSubview:d];
    }
    [labels setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [control setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [control setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:control ? @[labels, control] : @[labels]];
    row.alignment = UIStackViewAlignmentCenter; row.spacing = 14;
    row.layoutMargins = UIEdgeInsetsMake(10, 14, 10, 14); row.layoutMarginsRelativeArrangement = YES;
    row.backgroundColor = [UIColor colorWithWhite:1 alpha:.06]; row.layer.cornerRadius = 12;
    [self.body addArrangedSubview:row];
    return row;
}
- (UISegmentedControl *)segments:(NSArray *)items selected:(NSInteger)index key:(NSString *)key {
    UISegmentedControl *s = [[UISegmentedControl alloc] initWithItems:items];
    s.selectedSegmentIndex = index;
    s.selectedSegmentTintColor = SKCrimson();
    s.backgroundColor = [UIColor colorWithWhite:1 alpha:.08];
    [s setTitleTextAttributes:@{NSForegroundColorAttributeName: [SKIvory() colorWithAlphaComponent:.8], NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightMedium]} forState:UIControlStateNormal];
    [s setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.whiteColor, NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold]} forState:UIControlStateSelected];
    s.accessibilityIdentifier = key;
    [s addTarget:self action:@selector(segmentChanged:) forControlEvents:UIControlEventValueChanged];
    return s;
}
- (UISwitch *)toggle:(NSString *)key {
    UISwitch *s = [UISwitch new];
    s.on = [NSUserDefaults.standardUserDefaults boolForKey:key];
    s.onTintColor = SKCrimson();
    s.backgroundColor = [UIColor colorWithWhite:1 alpha:.22];  // the off track is invisible on a dark panel otherwise
    s.layer.cornerRadius = s.intrinsicContentSize.height / 2;
    s.clipsToBounds = YES;
    s.accessibilityIdentifier = key;
    [s addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    return s;
}
- (UIButton *)pill:(NSString *)title action:(SEL)action tag:(NSInteger)tag {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    b.tintColor = SKIvory();
    b.backgroundColor = [UIColor colorWithWhite:1 alpha:.1];
    b.layer.cornerRadius = 9; b.layer.borderWidth = 1; b.layer.borderColor = [SKGold() colorWithAlphaComponent:.4].CGColor;
    b.contentEdgeInsets = UIEdgeInsetsMake(7, 13, 7, 13);
    b.tag = tag;
    if (action) [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (void)changed {
    [NSNotificationCenter.defaultCenter postNotificationName:@"SKSettingsChanged" object:nil];
}

// MARK: settings
- (void)openSettings {
    [self openSheet:@"Settings"]; self.page = @"settings";
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [self section:@"Display"];
    NSInteger fps = [d integerForKey:@"SKTargetFPS"];
    UISegmentedControl *rate = [self segments:@[@"30 Hz", @"60 Hz", @"120 Hz"] selected:fps == 120 ? 2 : fps == 30 ? 0 : 1 key:@"SKTargetFPS"];
    if (UIScreen.mainScreen.maximumFramesPerSecond < 120) [rate setEnabled:NO forSegmentAtIndex:2];
    [self row:@"Frame rate" detail:@"30 Hz saves battery and heat; 120 Hz needs a ProMotion screen." control:rate];
    double rs = [d doubleForKey:@"SKRenderScale"]; NSArray *scales = @[@1, @.85, @.7, @.5];
    NSInteger ri = 0; for (NSInteger i = 1; i < 4; i++) if (fabs(rs - [scales[i] doubleValue]) < .01) ri = i;
    UISegmentedControl *res = [self segments:@[@"Native", @"85%", @"70%", @"50%"] selected:ri key:@"SKRenderScale"];
    [self row:@"Resolution" detail:[self resolutionDetail] control:res];
    [self row:@"Show FPS counter" detail:@"Frames actually shown on screen, top right." control:[self toggle:@"SKShowFPS"]];

    [self section:@"Touch controls"];
    [self row:@"Input" detail:@"Controller only hides the on-screen buttons." control:[self segments:@[@"Touch + pad", @"Pad only", @"Touch only"] selected:[d integerForKey:@"SKInputMode"] key:@"SKInputMode"]];
    [self row:@"Button layout" detail:nil control:[self segments:@[@"Right hand", @"Left hand", @"Compact"] selected:[d integerForKey:@"SKLayout"] key:@"SKLayout"]];
    [self row:@"Start in" detail:@"Menu mode shows OK / Back; Play mode shows the combat buttons. In game, the MENU / PLAY button switches between them." control:[self segments:@[@"Menu", @"Play"] selected:[d boolForKey:@"SKGameplayControls"] key:@"SKGameplayControls"]];
    [self row:@"Customize buttons" detail:@"Move, resize, fade or hide each touch button, for both Menu and Play." control:[self pill:@"Edit" action:@selector(editLayout) tag:0]];
    [self row:@"Hide MENU / PLAY button" detail:@"It stays tappable in its spot, just nearly invisible." control:[self toggle:@"SKHideOptions"]];
    [self row:@"Button positions" detail:@"Undo any moved, resized or hidden touch buttons." control:[self pill:@"Reset" action:@selector(resetLayout) tag:0]];
    [self note:@"The game's own menu still has its options (language, audio, brightness and more)."];
}
- (void)segmentChanged:(UISegmentedControl *)s {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *key = s.accessibilityIdentifier;
    if ([key isEqualToString:@"SKTargetFPS"]) [d setInteger:s.selectedSegmentIndex == 2 ? 120 : s.selectedSegmentIndex == 0 ? 30 : 60 forKey:key];
    else if ([key isEqualToString:@"SKRenderScale"]) {
        double v = [@[@1, @.85, @.7, @.5][s.selectedSegmentIndex] doubleValue];
        if (v >= 1) [d removeObjectForKey:key]; else [d setDouble:v forKey:key];
        CGSize px = [self renderPixels];  // Unity's saved screen size must match the new display size
        [d setInteger:(NSInteger)px.width forKey:@"Screenmanager Resolution Width"];
        [d setInteger:(NSInteger)px.height forKey:@"Screenmanager Resolution Height"];
        [self updateResolutionLabelsIn:self.body];
    }
    else if ([key isEqualToString:@"SKGameplayControls"]) [d setBool:s.selectedSegmentIndex == 1 forKey:key];
    else [d setInteger:s.selectedSegmentIndex forKey:key];
    [self changed];
}
- (CGSize)renderPixels {
    CGSize n = UIScreen.mainScreen.nativeBounds.size; if (n.height > n.width) n = CGSizeMake(n.height, n.width);
    double v = [NSUserDefaults.standardUserDefaults doubleForKey:@"SKRenderScale"]; if (!(v >= .4 && v < 1)) return n;
    return CGSizeMake(2 * round(n.width * v / 2), 2 * round(n.height * v / 2));
}
- (NSString *)resolutionDetail {
    CGSize px = [self renderPixels];
    return [NSString stringWithFormat:@"Renders %.0f × %.0f, scaled to fill the screen. Lower is faster and cooler.", px.width, px.height];
}
- (void)updateResolutionLabelsIn:(UIView *)v {
    if ([v isKindOfClass:UILabel.class] && [((UILabel *)v).text hasPrefix:@"Renders "]) ((UILabel *)v).text = [self resolutionDetail];
    for (UIView *c in v.subviews) [self updateResolutionLabelsIn:c];
}
- (void)toggleChanged:(UISwitch *)s {
    [NSUserDefaults.standardUserDefaults setBool:s.on forKey:s.accessibilityIdentifier];
    [self changed];
}
- (void)editLayout {
    if (!SKMakeLayoutEditor) return;
    UIViewController *vc = [UIViewController new];
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    vc.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    vc.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    UIImageView *bg = [[UIImageView alloc] initWithFrame:vc.view.bounds];
    bg.image = self.art.image; bg.contentMode = UIViewContentModeScaleAspectFill; bg.clipsToBounds = YES;
    bg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    UIView *dim = [[UIView alloc] initWithFrame:bg.bounds]; dim.backgroundColor = [UIColor colorWithWhite:0 alpha:.55];
    dim.autoresizingMask = bg.autoresizingMask; [bg addSubview:dim];
    [vc.view addSubview:bg];
    __weak UIViewController *weakVC = vc; __weak SKLauncher *weakSelf = self;
    UIView *editor = SKMakeLayoutEditor(vc.view.bounds, ^{
        [weakVC dismissViewControllerAnimated:YES completion:nil];
        [weakSelf changed];
    });
    [vc.view addSubview:editor];
    [self presentViewController:vc animated:YES completion:nil];
}
- (void)resetLayout {
    [self confirm:@"Reset button positions?" message:@"Every touch button goes back to its default place, size and opacity." action:@"Reset" destructive:YES then:^{
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"SKCustomLayoutsV1"];
        [self changed];
        self.status.text = @"Touch buttons reset.";
    }];
}

// MARK: controller
- (GCExtendedGamepad *)pad {
    for (GCController *c in GCController.controllers) if (c.extendedGamepad) return c.extendedGamepad;
    return nil;
}
- (NSString *)buttonLabel:(NSString *)name {
    GCExtendedGamepad *p = self.pad;
    NSString *label = p && SKPadButton ? SKPadButton(p, name).localizedName : nil;
    // The connected pad's own names ("Cross", "R2"); the Xbox-style name when none is connected.
    if ([label hasSuffix:@" Button"]) label = [label substringToIndex:label.length - 7];
    return label.length ? label : name;
}
- (void)openController {
    [self openSheet:@"Controller"]; self.page = @"controller";
    if (!SKPadMap || !SKPadButtonNames) { [self note:@"Controller mapping is not available in this build."]; return; }
    GCController *c = GCController.controllers.firstObject;
    [self note:c ? [NSString stringWithFormat:@"Connected: %@", c.vendorName ?: @"controller"] : @"No controller connected. You can still set the buttons now; button names show once one connects."];
    [self section:@"Gameplay buttons"];
    [self note:@"Used while the touch controls are in Play mode. Tap a button to change it."];
    NSDictionary *map = SKPadMap();
    NSArray *actions = @[@6, @7, @8, @0, @1, @3, @2, @48, @9, @34, @46];
    for (NSNumber *action in actions) {
        NSArray *bound = [[map allKeysForObject:action] sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [@([SKPadButtonNames() indexOfObject:a]) compare:@([SKPadButtonNames() indexOfObject:b])];
        }];
        NSMutableArray *labels = [NSMutableArray new];
        for (NSString *b in bound) [labels addObject:[self buttonLabel:b]];
        UIButton *pick = [self pill:labels.count ? [labels componentsJoinedByString:@" · "] : @"Not set" action:nil tag:action.integerValue];
        NSMutableArray *items = [NSMutableArray new];
        for (NSString *name in SKPadButtonNames()) {
            NSNumber *current = map[name];
            NSString *subtitle = current && ![current isEqual:action] ? [NSString stringWithFormat:@"now %@", SKActionName(current.integerValue)] : nil;
            UIAction *a = [UIAction actionWithTitle:[self buttonLabel:name] image:nil identifier:nil handler:^(UIAction *x) { [self assign:name to:action]; }];
            if (subtitle) a.subtitle = subtitle;
            if ([current isEqual:action]) a.state = UIMenuElementStateOn;
            [items addObject:a];
        }
        [items addObject:[UIAction actionWithTitle:@"Not set" image:nil identifier:nil handler:^(UIAction *x) { [self assign:nil to:action]; }]];
        pick.menu = [UIMenu menuWithTitle:[NSString stringWithFormat:@"%@ button", SKActionName(action.integerValue)] children:items];
        pick.showsMenuAsPrimaryAction = YES;
        [self row:SKActionName(action.integerValue) detail:nil control:pick];
    }
    [self section:@"Always"];
    [self note:@"Menus: A = confirm, B = back.  Menu button = pause.  Options / touchpad = inventory.  D-pad and left stick = move."];
    [self row:@"Default buttons" detail:@"Put every gameplay button back to the standard layout." control:[self pill:@"Reset" action:@selector(resetPad) tag:0]];
}
- (void)savePad:(NSDictionary *)map {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (map) [d setObject:map forKey:@"SKPadMapV1"]; else [d removeObjectForKey:@"SKPadMapV1"];
    [d setInteger:[d integerForKey:@"SKPadMapStamp"] + 1 forKey:@"SKPadMapStamp"];
    [self changed];
    [self reloadPage];
}
// One button per action and one action per button: the action's old button is freed, and the
// chosen button leaves whatever action it had.
- (void)assign:(NSString *)button to:(NSNumber *)action {
    NSMutableDictionary *map = [SKPadMap() mutableCopy];
    for (NSString *b in [map allKeysForObject:action]) [map removeObjectForKey:b];
    if (button) map[button] = action;
    [self savePad:map];
}
- (void)resetPad {
    [self confirm:@"Reset controller buttons?" message:nil action:@"Reset" destructive:YES then:^{ [self savePad:nil]; }];
}

// MARK: saves
- (void)openSaves {
    [self openSheet:@"Saves"]; self.page = @"saves";
    [self note:@"Import a Silksong save (user1.dat … user4.dat, or a .zip holding one) from Files. PC and Mac saves from Steam or GOG work. A save you replace or delete is moved to Backups, never erased."];
    NSDateFormatter *f = [NSDateFormatter new];
    [f setLocalizedDateFormatFromTemplate:@"d MMM y HH:mm"];
    for (NSInteger slot = 1; slot <= SKSlots; slot++) {
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:SKSlotPath(slot) error:nil];
        NSString *detail = attrs ? [NSString stringWithFormat:@"%@  ·  %@", [NSByteCountFormatter stringFromByteCount:attrs.fileSize countStyle:NSByteCountFormatterCountStyleFile], [f stringFromDate:attrs.fileModificationDate]] : @"Empty";
        UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[
            [self pill:@"Import" action:@selector(importSlot:) tag:slot],
            [self pill:@"Export" action:@selector(exportSlot:) tag:slot],
            [self pill:@"Delete" action:@selector(deleteSlot:) tag:slot]]];
        buttons.spacing = 8;
        for (UIButton *b in buttons.arrangedSubviews) [b.widthAnchor constraintEqualToConstant:84].active = YES;
        for (UIButton *b in buttons.arrangedSubviews) if (b != buttons.arrangedSubviews.firstObject) { b.enabled = attrs != nil; b.alpha = attrs ? 1 : .35; }
        [self row:[NSString stringWithFormat:@"Slot %ld", (long)slot] detail:detail control:buttons];
    }
    NSString *backups = [SKSaveDir() stringByAppendingPathComponent:@"LauncherBackups"];
    NSUInteger count = [NSFileManager.defaultManager contentsOfDirectoryAtPath:backups error:nil].count;
    if (count) [self row:@"Backups" detail:[NSString stringWithFormat:@"%lu older save file%@ kept from replaced or deleted slots.", (unsigned long)count, count == 1 ? @"" : @"s"] control:[self pill:@"Export" action:@selector(exportBackups:) tag:0]];
}
static NSString *const SKRepoURL = @"https://github.com/huzaifahshahid71-ops/HOLLOW-KNIGHT-GAMES-IOS";
- (void)openCredits {
    [self openSheet:@"Credits"]; self.page = @"credits";
    [self section:@"iOS port"];
    [self row:@"HOLLOW KNIGHT GAMES IOS" detail:@"Open-source builder that made this app, by huzaifahshahid71-ops. Source, updates and issue reports on GitHub." control:[self pill:@"GitHub" action:@selector(openRepo) tag:0]];
    [self note:@"github.com/huzaifahshahid71-ops/HOLLOW-KNIGHT-GAMES-IOS"];
    [self section:@"Game"];
    [self row:@"Hollow Knight: Silksong" detail:@"© Team Cherry. All game content, art, music and story belong to Team Cherry. This unofficial port is not made or endorsed by Team Cherry; it is built from your own copy of the game." control:nil];
}
// Opens the repo in an in-app Safari sheet: LiveContainer can intercept openURL, so it is only the fallback.
- (void)openRepo {
    NSURL *url = [NSURL URLWithString:SKRepoURL];
    dlopen("/System/Library/Frameworks/SafariServices.framework/SafariServices", RTLD_LAZY);
    Class safari = NSClassFromString(@"SFSafariViewController");
    if (safari) { UIViewController *vc = [[safari alloc] initWithURL:url]; vc.modalPresentationStyle = UIModalPresentationFullScreen; [self presentViewController:vc animated:YES completion:nil]; return; }
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL ok) {
        if (!ok) { UIPasteboard.generalPasteboard.string = SKRepoURL; [self alert:@"Link copied" message:@"Couldn't open the browser here, so the GitHub link was copied. Paste it into Safari."]; }
    }];
}
- (void)importSlot:(UIButton *)b {
    self.importSlot = b.tag;
    Class utType = NSClassFromString(@"UTType");  // looked up at run time: the shim does not link UniformTypeIdentifiers
    NSArray *types = @[[utType typeWithIdentifier:@"public.data"], [utType typeWithIdentifier:@"public.zip-archive"]];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (data.length > 4 && memcmp(data.bytes, "PK\3\4", 4) == 0) data = SKSaveFromZip(data);
    if (!SKLooksLikeSave(data)) {
        [self alert:@"That isn't a Silksong save" message:@"Pick a userN.dat file from a Silksong save folder (or a .zip holding one)."];
        return;
    }
    NSInteger slot = self.importSlot;
    void (^write)(void) = ^{
        NSError *error = nil;
        [NSFileManager.defaultManager createDirectoryAtPath:SKSaveDir() withIntermediateDirectories:YES attributes:nil error:nil];
        if (!SKBackupSlot(slot, &error) || ![data writeToFile:SKSlotPath(slot) options:NSDataWritingAtomic error:&error]) {
            [self alert:@"Import failed" message:error.localizedDescription];
            return;
        }
        NSLog(@"SHIM Silksong launcher imported %lu bytes into slot %ld", (unsigned long)data.length, (long)slot);
        self.status.text = [NSString stringWithFormat:@"Save imported into slot %ld.", (long)slot];
        [self reloadPage];
    };
    if ([NSFileManager.defaultManager fileExistsAtPath:SKSlotPath(slot)])
        [self confirm:[NSString stringWithFormat:@"Replace slot %ld?", (long)slot] message:@"The current save in this slot is moved to Backups." action:@"Replace" destructive:YES then:write];
    else write();
}
- (void)share:(NSArray<NSURL *> *)urls from:(UIView *)source {
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:urls applicationActivities:nil];
    share.popoverPresentationController.sourceView = source;
    share.popoverPresentationController.sourceRect = source.bounds;
    [self presentViewController:share animated:YES completion:nil];
}
- (void)exportSlot:(UIButton *)b {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"SilksongExport"];
    [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    // Keep the game's own file name so the copy can go straight into another save folder.
    NSString *dest = [dir stringByAppendingPathComponent:SKSlotPath(b.tag).lastPathComponent];
    NSError *error = nil;
    if (![NSFileManager.defaultManager copyItemAtPath:SKSlotPath(b.tag) toPath:dest error:&error]) { [self alert:@"Export failed" message:error.localizedDescription]; return; }
    [self share:@[[NSURL fileURLWithPath:dest]] from:b];
}
- (void)exportBackups:(UIButton *)b {
    NSString *dir = [SKSaveDir() stringByAppendingPathComponent:@"LauncherBackups"];
    NSMutableArray *urls = [NSMutableArray new];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) [urls addObject:[NSURL fileURLWithPath:[dir stringByAppendingPathComponent:name]]];
    if (urls.count) [self share:urls from:b];
}
- (void)deleteSlot:(UIButton *)b {
    NSInteger slot = b.tag;
    [self confirm:[NSString stringWithFormat:@"Delete slot %ld?", (long)slot] message:@"The save is moved to Backups, so it can still be exported later." action:@"Delete" destructive:YES then:^{
        NSError *error = nil;
        if (!SKBackupSlot(slot, &error)) { [self alert:@"Delete failed" message:error.localizedDescription]; return; }
        self.status.text = [NSString stringWithFormat:@"Slot %ld moved to Backups.", (long)slot];
        [self reloadPage];
    }];
}

// MARK: alerts
- (void)alert:(NSString *)title message:(NSString *)message {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)confirm:(NSString *)title message:(NSString *)message action:(NSString *)action destructive:(BOOL)destructive then:(void (^)(void))then {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:action style:destructive ? UIAlertActionStyleDestructive : UIAlertActionStyleDefault handler:^(UIAlertAction *x) { then(); }]];
    [self presentViewController:a animated:YES completion:nil];
}
@end

// Called by the AppKit shim's scene delegate in place of running the Mac launch code directly.
__attribute__((visibility("default"))) void ShimPresentLauncher(UIViewController *root, void (^start)(void)) {
    if ([NSBundle.mainBundle.infoDictionary[@"SKSkipLauncher"] boolValue]) { start(); return; }
    gLauncherActive = YES;
    SKLauncher *launcher = [SKLauncher new];
    launcher.start = start;
    // Over-full-screen keeps the game's root view in the window underneath (its Metal layer).
    launcher.modalPresentationStyle = UIModalPresentationOverFullScreen;
    [root presentViewController:launcher animated:NO completion:nil];
    NSLog(@"SHIM Silksong launcher shown");
}
