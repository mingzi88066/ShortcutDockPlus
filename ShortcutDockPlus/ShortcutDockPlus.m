#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#import <objc/message.h>
#import <objc/runtime.h>
#import <sqlite3.h>
#import <os/log.h>
#import <notify.h>
#import <dlfcn.h>

// ─────────────────────────────────────────────────────────────────────────────
// Shortcut Dock CC 1.1.0
//
// A CCSupport Control Center module (a CCUIToggleModule subclass built into
// this bundle). Tapping the tile opens a panel over Control Center that lists
// the user's shortcuts; tapping one runs it with shortcuts://run-shortcut.
//
// What changed in 1.1.0, and why
// ------------------------------
// 1. The settings page is a real, compiled PSListController subclass now
//    (SDPRootListController). 1.0.0 built the class at run time inside +load,
//    which left CCSupport with nothing to instantiate in Settings, so the
//    module's row never opened. The class is declared weak-imported so the
//    bundle still loads in a process where Preferences is absent; in Settings
//    Preferences is always loaded (CCSupport itself links it).
// 2. The panel is no longer a window at level 100000. Control Center's own
//    windows sit far above that, so the panel opened *under* Control Center
//    and looked like nothing happened. The panel is now hosted in the window
//    scene that currently holds the topmost window (Control Center's while it
//    is open), at a level just above that window, so it is always visible.
// 3. The shortcut list no longer depends on reaching the Shortcuts database
//    from a sandboxed process: names the user enters in the settings page are
//    merged with whatever the database scan manages to read.
// ─────────────────────────────────────────────────────────────────────────────

#ifndef APELIN_BUILD_ID
#define APELIN_BUILD_ID "dev"
#endif

#ifndef SD_PACKAGE_ID
#define SD_PACKAGE_ID "com.shortcutdock.plus"
#endif
#define SD_PACKAGE_ID_NS @SD_PACKAGE_ID
#define SD_CHANGED_NOTIFICATION SD_PACKAGE_ID "/changed"
#define SD_CHANGED_NOTIFICATION_NS @SD_PACKAGE_ID "/changed"
#define SD_RELOAD_NOTIFICATION "com.opa334.ccsupport/ReloadProviders"

#pragma mark - Logging

static os_log_t SDLogger(void) {
    static os_log_t logger = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logger = os_log_create(SD_PACKAGE_ID, "ShortcutDockPlus");
    });
    return logger;
}

#define SDLog(fmt, ...) os_log_with_type(SDLogger(), OS_LOG_TYPE_DEFAULT, fmt, ##__VA_ARGS__)
#define SDLogErr(fmt, ...) os_log_with_type(SDLogger(), OS_LOG_TYPE_ERROR, fmt, ##__VA_ARGS__)

static void SDWriteDebug(NSString *key, NSString *value);

__attribute__((constructor)) static void SDLoadMarker(void) {
    SDLog("ApelinLoaded " APELIN_BUILD_ID);
    SDLog("bundle loaded in %{public}@", NSProcessInfo.processInfo.processName);

    // Records which process loaded this bundle, readable from the domain long
    // after the log line is gone.
    NSString *host = [NSBundle mainBundle].bundleIdentifier
                         ?: NSProcessInfo.processInfo.processName;
    SDWriteDebug([NSString stringWithFormat:@"BundleLoaded_%@", host],
                 [NSDate date].description);
}

#pragma mark - Preferences (weak: absent in SpringBoard without CCSupport)

@class PSSpecifier;

__attribute__((weak_import))
@interface PSListController : UIViewController
- (NSArray *)specifiers;
- (NSMutableArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (void)reloadSpecifiers;
- (id)readPreferenceValue:(PSSpecifier *)specifier;
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier;
@end

__attribute__((weak_import))
@interface PSSpecifier : NSObject
+ (instancetype)preferenceSpecifierNamed:(NSString *)name
                                  target:(id)target
                                     set:(SEL)set
                                     get:(SEL)get
                                  detail:(Class)detail
                                    cell:(long)cell
                                    edit:(Class)edit;
+ (instancetype)groupSpecifierWithName:(NSString *)name;
+ (instancetype)emptyGroupSpecifier;
- (void)setProperty:(id)property forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
@end

enum {
    SDPSCellGroup = 0,
    SDPSCellLinkCell = 1,
    SDPSCellLinkList = 2,
    SDPSCellRadio = 3,
    SDPSCellSwitch = 6,
    SDPSCellEditText = 8,
    SDPSCellButton = 13,
};

static id SDPreference(NSString *key) {
    if (key.length == 0) {
        return nil;
    }
    CFPropertyListRef value =
        CFPreferencesCopyAppValue((__bridge CFStringRef)key, CFSTR(SD_PACKAGE_ID));
    return value ? (__bridge_transfer id)value : nil;
}

static BOOL SDPreferenceBool(NSString *key, BOOL fallback) {
    id value = SDPreference(key);
    return value != nil ? [value boolValue] : fallback;
}

#pragma mark - Shortcut store

static NSTimeInterval const kSDStoreTTL = 60.0;

static NSArray<NSString *> *SDDatabaseCandidates(void) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray arrayWithArray:@[
        @"/var/mobile/Library/Shortcuts/Shortcuts.sqlite",
        @"/private/var/mobile/Library/Shortcuts/Shortcuts.sqlite",
        @"/var/jb/var/mobile/Library/Shortcuts/Shortcuts.sqlite",
    ]];

    NSFileManager *fileManager = NSFileManager.defaultManager;
    NSString *groupRoot = @"/var/mobile/Containers/Shared/AppGroup";
    NSArray<NSString *> *groups =
        [fileManager contentsOfDirectoryAtPath:groupRoot error:NULL];
    for (NSString *group in groups) {
        NSString *path = [[groupRoot stringByAppendingPathComponent:group]
            stringByAppendingPathComponent:@"Library/Shortcuts/Shortcuts.sqlite"];
        if ([fileManager fileExistsAtPath:path]) {
            [candidates addObject:path];
        }
    }
    return candidates;
}

static NSArray<NSString *> *SDStringsFromQuery(sqlite3 *db, NSString *sql) {
    NSMutableArray<NSString *> *rows = [NSMutableArray array];
    sqlite3_stmt *statement = NULL;
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &statement, NULL) != SQLITE_OK) {
        return rows;
    }
    while (sqlite3_step(statement) == SQLITE_ROW) {
        const unsigned char *text = sqlite3_column_text(statement, 0);
        if (text != NULL) {
            [rows addObject:[NSString stringWithUTF8String:(const char *)text]];
        }
    }
    sqlite3_finalize(statement);
    return rows;
}

static NSArray<NSString *> *SDColumnsOfTable(sqlite3 *db, NSString *table) {
    NSString *sql = [NSString stringWithFormat:@"PRAGMA table_info('%@')", table];
    NSMutableArray<NSString *> *columns = [NSMutableArray array];
    sqlite3_stmt *statement = NULL;
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &statement, NULL) != SQLITE_OK) {
        return columns;
    }
    while (sqlite3_step(statement) == SQLITE_ROW) {
        const unsigned char *name = sqlite3_column_text(statement, 1);
        if (name != NULL) {
            [columns addObject:[NSString stringWithUTF8String:(const char *)name]];
        }
    }
    sqlite3_finalize(statement);
    return columns;
}

static sqlite3 *SDOpenDatabase(NSString *path) {
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(path.fileSystemRepresentation, &db,
                        SQLITE_OPEN_READONLY, NULL) == SQLITE_OK) {
        return db;
    }
    if (db != NULL) {
        sqlite3_close(db);
    }
    return NULL;
}

static NSArray<NSString *> *SDReadNamesFromDatabase(NSString *path) {
    sqlite3 *db = SDOpenDatabase(path);
    if (db == NULL) {
        SDLog("cannot open %{public}@", path);
        return @[];
    }

    NSArray<NSString *> *tables =
        SDStringsFromQuery(db, @"SELECT name FROM sqlite_master WHERE type = 'table'");

    NSMutableArray<NSString *> *ranked = [NSMutableArray array];
    for (NSString *table in tables) {
        NSString *upper = table.uppercaseString;
        if ([upper containsString:@"SHORTCUT"]) {
            [ranked insertObject:table atIndex:0];
        } else if ([upper containsString:@"WORKFLOW"]) {
            [ranked addObject:table];
        }
    }

    NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
    for (NSString *table in ranked) {
        NSArray<NSString *> *columns = SDColumnsOfTable(db, table);
        if (![columns containsObject:@"ZNAME"]) {
            continue;
        }
        BOOL hasTombstone = [columns containsObject:@"ZTOMBSTONE"];
        NSString *sql = [NSString
            stringWithFormat:@"SELECT DISTINCT ZNAME FROM '%@' WHERE ZNAME IS "
                             @"NOT NULL AND LENGTH(ZNAME) > 0%@",
                             table,
                             hasTombstone
                                 ? @" AND (ZTOMBSTONE IS NULL OR ZTOMBSTONE = 0)"
                                 : @""];
        for (NSString *raw in SDStringsFromQuery(db, sql)) {
            NSString *name = [raw
                stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (name.length > 0) {
                [names addObject:name];
            }
        }
        if (names.count > 0) {
            break;
        }
    }

    sqlite3_close(db);
    return names.array;
}

static NSArray<NSString *> *SDDatabaseShortcutNames(BOOL forceReload) {
    static NSArray<NSString *> *cache = nil;
    static NSDate *stamp = nil;

    if (!forceReload && cache != nil &&
        [stamp timeIntervalSinceNow] > -kSDStoreTTL) {
        return cache;
    }

    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (NSString *path in SDDatabaseCandidates()) {
        if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
            continue;
        }
        NSArray<NSString *> *names = SDReadNamesFromDatabase(path);
        if (names.count > 0) {
            SDLog("%lu shortcuts from %{public}@", (unsigned long)names.count, path);
            [result addObjectsFromArray:names];
            break;
        }
    }
    cache = result.copy;
    stamp = [NSDate date];
    return cache;
}

// Names typed into the settings page: one per line (a comma also separates).
static NSArray<NSString *> *SDManualShortcutNames(void) {
    id raw = SDPreference(@"ExtraShortcuts");
    if (![raw isKindOfClass:NSString.class]) {
        return @[];
    }
    NSString *text = (NSString *)raw;
    NSCharacterSet *separators =
        [NSCharacterSet characterSetWithCharactersInString:@",，;；\n\r\t"];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *piece in [text componentsSeparatedByCharactersInSet:separators]) {
        NSString *name = [piece
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (name.length > 0) {
            [names addObject:name];
        }
    }
    return names;
}

// Database names first, then the manual ones, deduplicated by name.
static NSArray<NSString *> *SDShortcutNames(BOOL forceReload) {
    NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
    [names addObjectsFromArray:SDDatabaseShortcutNames(forceReload)];
    [names addObjectsFromArray:SDManualShortcutNames()];
    return [names.array sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
}

// The one shortcut the tile runs, chosen in the settings page.
static NSString *SDSelectedShortcut(void) {
    id value = SDPreference(@"SelectedShortcut");
    if ([value isKindOfClass:NSString.class] && [(NSString *)value length] > 0) {
        return (NSString *)value;
    }
    return nil;
}

#pragma mark - Palette

static UIColor *SDHueForName(NSString *name) {
    uint32_t hash = 2166136261u;
    for (NSUInteger index = 0; index < name.length; index++) {
        hash = (hash ^ (uint32_t)[name characterAtIndex:index]) * 16777619u;
    }
    CGFloat hue = (CGFloat)(hash % 360u) / 360.0;
    CGFloat saturation = 0.58 + (CGFloat)((hash >> 7) % 18u) / 100.0;
    return [UIColor colorWithHue:hue saturation:saturation brightness:0.95 alpha:1.0];
}

static UIColor *SDDarker(UIColor *color, CGFloat delta) {
    CGFloat hue = 0.0, saturation = 0.0, brightness = 0.0, alpha = 1.0;
    if (![color getHue:&hue saturation:&saturation brightness:&brightness alpha:&alpha]) {
        return color;
    }
    return [UIColor colorWithHue:hue
                      saturation:MIN(1.0, saturation + 0.05)
                      brightness:MAX(0.0, brightness - delta)
                           alpha:alpha];
}

#pragma mark - Running a shortcut

static void SDRunShortcut(NSString *name, id context);
static NSArray<NSString *> *SDKnownShortcutNames(void);

// Set by -setContentModuleContext: when Control Center hands the module its
// context, and what the module uses to launch the shortcut.
static id SDModuleContext = nil;

#pragma mark - Grid cell

static CGFloat const kSDCellHeight = 100.0;
static CGFloat const kSDBubble = 56.0;

@interface SDPTileCell : UICollectionViewCell
- (void)bindName:(NSString *)name showCaptions:(BOOL)showCaptions;
@end

@implementation SDPTileCell {
    UIView *_bubble;
    CAGradientLayer *_gradient;
    UILabel *_initial;
    UILabel *_caption;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _bubble = [[UIView alloc] initWithFrame:CGRectZero];
        _bubble.userInteractionEnabled = NO;
        _bubble.clipsToBounds = YES;
        _bubble.layer.cornerRadius = kSDBubble * 0.5;
        _bubble.layer.cornerCurve = kCACornerCurveContinuous;

        _gradient = [CAGradientLayer layer];
        _gradient.startPoint = CGPointMake(0.1, 0.0);
        _gradient.endPoint = CGPointMake(0.9, 1.0);
        [_bubble.layer addSublayer:_gradient];

        _initial = [[UILabel alloc] initWithFrame:CGRectZero];
        _initial.font = [UIFont systemFontOfSize:23.0 weight:UIFontWeightBold];
        _initial.textColor = UIColor.whiteColor;
        _initial.textAlignment = NSTextAlignmentCenter;
        [_bubble addSubview:_initial];

        _caption = [[UILabel alloc] initWithFrame:CGRectZero];
        _caption.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
        _caption.textColor = UIColor.labelColor;
        _caption.textAlignment = NSTextAlignmentCenter;
        _caption.numberOfLines = 2;
        _caption.lineBreakMode = NSLineBreakByTruncatingTail;

        [self.contentView addSubview:_bubble];
        [self.contentView addSubview:_caption];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.contentView.bounds);
    _bubble.frame = CGRectMake((width - kSDBubble) * 0.5, 0.0, kSDBubble, kSDBubble);
    _gradient.frame = _bubble.bounds;
    _initial.frame = _bubble.bounds;
    _caption.frame = CGRectMake(-2.0, kSDBubble + 6.0, width + 4.0, 32.0);
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.contentView.alpha = 1.0;
    self.contentView.transform = CGAffineTransformIdentity;
}

- (void)bindName:(NSString *)name showCaptions:(BOOL)showCaptions {
    _caption.hidden = !showCaptions;
    _caption.text = name;
    _initial.text = name.length > 0 ? [[name substringToIndex:1] uppercaseString] : @"•";
    UIColor *base = SDHueForName(name);
    _gradient.colors = @[ (id)base.CGColor, (id)SDDarker(base, 0.24).CGColor ];
    _gradient.locations = @[ @0.0, @1.0 ];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.14
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
                       self.contentView.alpha = highlighted ? 0.75 : 1.0;
                       self.contentView.transform =
                           highlighted ? CGAffineTransformMakeScale(0.92, 0.92)
                                       : CGAffineTransformIdentity;
                     }
                     completion:nil];
}

@end

#pragma mark - Panel controller

@interface SDPPanelController
    : UIViewController <UICollectionViewDataSource, UICollectionViewDelegate>
@property (nonatomic, copy) void (^onPick)(NSString *name);
@property (nonatomic, copy) void (^onClose)(void);
- (void)reloadNow;
@end

@implementation SDPPanelController {
    UIView *_dim;
    UIView *_panel;
    UIVisualEffectView *_blur;
    UILabel *_titleLabel;
    UIButton *_reloadButton;
    UIButton *_closeButton;
    UICollectionView *_grid;
    UICollectionViewFlowLayout *_layout;
    UIView *_emptyBox;
    UILabel *_emptyLabel;
    UIActivityIndicatorView *_spinner;

    NSArray<NSString *> *_names;
    BOOL _loading;
    BOOL _showCaptions;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _names = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    _showCaptions = SDPreferenceBool(@"ShowNames", YES);

    _dim = [[UIView alloc] initWithFrame:CGRectZero];
    _dim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    _dim.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    UITapGestureRecognizer *tap =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(closeTapped)];
    [_dim addGestureRecognizer:tap];
    [self.view addSubview:_dim];

    _panel = [[UIView alloc] initWithFrame:CGRectZero];
    _panel.clipsToBounds = YES;
    _panel.layer.cornerRadius = 22.0;
    _panel.layer.cornerCurve = kCACornerCurveContinuous;
    [self.view addSubview:_panel];

    _blur = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial]];
    _blur.clipsToBounds = YES;
    _blur.layer.cornerRadius = 22.0;
    _blur.layer.cornerCurve = kCACornerCurveContinuous;
    [_panel addSubview:_blur];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.text = @"快捷指令";
    _titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
    _titleLabel.textColor = UIColor.labelColor;
    [_panel addSubview:_titleLabel];

    _reloadButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_reloadButton setImage:[UIImage systemImageNamed:@"arrow.clockwise"]
                   forState:UIControlStateNormal];
    _reloadButton.tintColor = UIColor.secondaryLabelColor;
    [_reloadButton addTarget:self
                      action:@selector(reloadTapped)
            forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_reloadButton];

    _closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_closeButton setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
                  forState:UIControlStateNormal];
    _closeButton.tintColor = UIColor.secondaryLabelColor;
    [_closeButton addTarget:self
                     action:@selector(closeTapped)
           forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_closeButton];

    _layout = [[UICollectionViewFlowLayout alloc] init];
    _layout.sectionInset = UIEdgeInsetsZero;

    _grid = [[UICollectionView alloc] initWithFrame:CGRectZero
                               collectionViewLayout:_layout];
    _grid.backgroundColor = UIColor.clearColor;
    _grid.showsVerticalScrollIndicator = NO;
    _grid.alwaysBounceVertical = YES;
    _grid.dataSource = self;
    _grid.delegate = self;
    [_grid registerClass:[SDPTileCell class] forCellWithReuseIdentifier:@"SDPTileCell"];
    [_panel addSubview:_grid];

    _emptyBox = [[UIView alloc] initWithFrame:CGRectZero];
    _emptyBox.hidden = YES;
    [_panel addSubview:_emptyBox];

    _spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.hidesWhenStopped = YES;
    [_emptyBox addSubview:_spinner];

    _emptyLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _emptyLabel.font = [UIFont systemFontOfSize:13.0];
    _emptyLabel.textColor = UIColor.secondaryLabelColor;
    _emptyLabel.textAlignment = NSTextAlignmentCenter;
    _emptyLabel.numberOfLines = 0;
    [_emptyBox addSubview:_emptyLabel];

    [self loadForceReload:NO];
    SDLog("panel ready");
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    CGRect bounds = self.view.bounds;
    _dim.frame = bounds;

    CGFloat width = MIN(CGRectGetWidth(bounds) - 32.0, 380.0);
    CGFloat height = MIN(CGRectGetHeight(bounds) - 170.0, 500.0);
    if (height < 300.0) {
        height = MAX(240.0, CGRectGetHeight(bounds) - 40.0);
    }
    _panel.frame = CGRectMake((CGRectGetWidth(bounds) - width) * 0.5,
                              (CGRectGetHeight(bounds) - height) * 0.5, width, height);
    _blur.frame = _panel.bounds;

    CGFloat pad = 18.0;
    CGFloat panelWidth = CGRectGetWidth(_panel.bounds);
    _titleLabel.frame = CGRectMake(pad, 14.0, panelWidth - pad * 3.0 - 64.0, 36.0);
    _reloadButton.frame = CGRectMake(panelWidth - pad - 60.0, 17.0, 30.0, 30.0);
    _closeButton.frame = CGRectMake(panelWidth - pad - 30.0, 17.0, 30.0, 30.0);

    CGFloat gridTop = 60.0;
    CGRect gridFrame = CGRectMake(pad, gridTop, panelWidth - pad * 2.0,
                                  MAX(0.0, CGRectGetHeight(_panel.bounds) - gridTop - 12.0));
    _grid.frame = gridFrame;

    CGFloat spacing = 8.0;
    CGFloat columns = 3.0;
    CGFloat itemWidth =
        floor((CGRectGetWidth(gridFrame) - spacing * (columns - 1.0)) / columns);
    if (itemWidth > 0.0) {
        _layout.itemSize = CGSizeMake(itemWidth, kSDCellHeight);
        _layout.minimumInteritemSpacing = spacing;
        _layout.minimumLineSpacing = 4.0;
    }

    _emptyBox.frame = gridFrame;
    _spinner.center = CGPointMake(CGRectGetMidX(_emptyBox.bounds), 22.0);
    _emptyLabel.frame = CGRectMake(12.0, 48.0,
                                   CGRectGetWidth(_emptyBox.bounds) - 24.0, 96.0);
}

#pragma mark Data

- (void)loadForceReload:(BOOL)force {
    if (_loading) {
        return;
    }
    _loading = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      NSArray<NSString *> *names = SDShortcutNames(force);
      dispatch_async(dispatch_get_main_queue(), ^{
        self->_loading = NO;
        [self applyNames:names];
      });
    });
}

- (void)applyNames:(NSArray<NSString *> *)names {
    _names = names ?: @[];
    [_spinner stopAnimating];

    _titleLabel.text = _names.count > 0
        ? [NSString stringWithFormat:@"快捷指令 · %lu", (unsigned long)_names.count]
        : @"快捷指令";

    if (_names.count == 0) {
        _grid.hidden = YES;
        _emptyBox.hidden = NO;
        _emptyLabel.text = @"没读到快捷指令。\n在「设置 › 控制中心 › 快捷指令面板」里\n手动填几个快捷指令的名字，再点右上角刷新。";
    } else {
        _emptyBox.hidden = YES;
        _grid.hidden = NO;
        [_grid reloadData];
    }
}

#pragma mark Actions

- (void)reloadTapped {
    _grid.hidden = YES;
    _emptyBox.hidden = NO;
    _emptyLabel.text = @"正在读取快捷指令…";
    [_spinner startAnimating];
    _loading = NO;
    [self loadForceReload:YES];
    SDLog("panel reload");
}

- (void)reloadNow {
    [self reloadTapped];
}

- (void)closeTapped {
    if (self.onClose) {
        self.onClose();
    }
}

#pragma mark Grid

- (NSInteger)collectionView:(UICollectionView *)collectionView
     numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)_names.count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    SDPTileCell *tile = (SDPTileCell *)[collectionView
        dequeueReusableCellWithReuseIdentifier:@"SDPTileCell"
                                  forIndexPath:indexPath];
    [tile bindName:_names[(NSUInteger)indexPath.item] showCaptions:_showCaptions];
    return tile;
}

- (void)collectionView:(UICollectionView *)collectionView
    didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    [collectionView deselectItemAtIndexPath:indexPath animated:NO];
    if ((NSUInteger)indexPath.item >= _names.count) {
        return;
    }
    if (self.onPick) {
        self.onPick(_names[(NSUInteger)indexPath.item]);
    }
}

@end

#pragma mark - Panel window

static UIWindow *SDPanelWindow = nil;
static NSTimeInterval SDLastOpen = 0.0;

static void SDClosePanel(void) {
    if (SDPanelWindow == nil) {
        return;
    }
    SDLog("panel closed");
    UIWindow *window = SDPanelWindow;
    SDPanelWindow = nil;
    window.hidden = YES;
    window.rootViewController = nil;
}

// The panel goes into the scene that holds the topmost window (Control
// Center's while Control Center is open, the home screen otherwise), at a
// level just above it: nothing in that scene can then cover it.
static UIWindowScene *SDPickScene(CGFloat *outLevel) {
    UIWindowScene *bestScene = nil;
    NSInteger bestState = -1;
    CGFloat bestLevel = -1.0;

    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        CGFloat level = 0.0;
        NSMutableString *roots = [NSMutableString string];
        for (UIWindow *window in windowScene.windows) {
            if (window.windowLevel > level) {
                level = window.windowLevel;
            }
            [roots appendFormat:@"%@/%.0f ", NSStringFromClass(window.rootViewController.class),
                                       (double)window.windowLevel];
        }

        NSInteger state = 0;
        switch (windowScene.activationState) {
        case UISceneActivationStateForegroundActive:
            state = 2;
            break;
        case UISceneActivationStateForegroundInactive:
            state = 1;
            break;
        default:
            state = 0;
            break;
        }

        SDLog("scene %{public}@ state=%ld level=%.0f windows=[%{public}@]",
              NSStringFromClass(windowScene.class), (long)state, (double)level, roots);

        if (state > bestState || (state == bestState && level > bestLevel)) {
            bestScene = windowScene;
            bestState = state;
            bestLevel = level;
        }
    }

    if (outLevel != NULL) {
        *outLevel = MAX(bestLevel, 1000.0);
    }
    return bestScene;
}

static void SDOpenPanel(id context) {
    if (SDPanelWindow != nil) {
        SDClosePanel();
        return;
    }

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - SDLastOpen < 0.6) {
        SDLog("panel open ignored (debounce)");
        return;
    }
    SDLastOpen = now;

    CGFloat level = 0.0;
    UIWindowScene *scene = SDPickScene(&level);
    if (scene == nil) {
        SDLogErr("no window scene, cannot show the panel");
        return;
    }

    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    window.windowLevel = level + 100.0;
    window.frame = scene.coordinateSpace.bounds;
    window.backgroundColor = UIColor.clearColor;

    SDPPanelController *panel = [[SDPPanelController alloc] init];
    panel.onClose = ^{
      SDClosePanel();
    };
    panel.onPick = ^(NSString *name) {
      SDLog("picked %{public}@", name);
      SDClosePanel();
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), ^{
                       SDRunShortcut(name, context);
                     });
    };

    window.rootViewController = panel;
    window.hidden = NO;

    SDPanelWindow = window;

    SDLog("panel shown: scene=%{public}@ level=%.0f frame=%.0fx%.0f",
          NSStringFromClass(scene.class), (double)window.windowLevel,
          (double)CGRectGetWidth(window.frame), (double)CGRectGetHeight(window.frame));

    panel.view.alpha = 0.0;
    [UIView animateWithDuration:0.2
                     animations:^{
                       panel.view.alpha = 1.0;
                     }];
}

#pragma mark - Running a shortcut

static void SDOpenURLThroughWorkspace(NSURL *url) {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (workspaceClass == Nil) {
        return;
    }
    id workspace =
        ((id(*)(id, SEL))objc_msgSend)(workspaceClass,
                                       NSSelectorFromString(@"defaultWorkspace"));
    SEL openSelector = NSSelectorFromString(@"openURL:");
    if (workspace != nil && [workspace respondsToSelector:openSelector]) {
        ((BOOL(*)(id, SEL, id))objc_msgSend)(workspace, openSelector, url);
        SDLog("opened via LSApplicationWorkspace");
    }
}

static void SDWriteDebug(NSString *key, NSString *value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)value,
                             CFSTR(SD_PACKAGE_ID));
    CFPreferencesAppSynchronize(CFSTR(SD_PACKAGE_ID));
}

// Runs the shortcut inside SpringBoard, with no jump into the Shortcuts app:
// WorkflowKit's springboard runner client takes the workflow's UUID.
static id SDRunnerClient = nil;

static NSString *SDShortcutUUID(NSString *name) {
    id dictionary = SDPreference(@"KnownShortcutIDs");
    if (![dictionary isKindOfClass:NSDictionary.class] || name.length == 0) {
        return nil;
    }
    id identifier = dictionary[name];
    return [identifier isKindOfClass:NSString.class] ? identifier : nil;
}

static BOOL SDRunThroughWorkflowKit(NSString *name, NSString *identifier) {
    NSMutableString *trace = [NSMutableString stringWithFormat:@"enter name=%@ uuid=%@",
                                                       name ?: @"(nil)",
                                                       identifier ?: @"nil"];
    SDWriteDebug(@"LastRun", trace);
    if (identifier.length == 0) {
        return NO;
    }

    static void *workflowKit = NULL;
    if (workflowKit == NULL) {
        workflowKit = dlopen("/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit",
                             RTLD_LAZY);
    }
    [trace appendFormat:@" dlopen=%@", workflowKit ? @"ok" : @"fail"];
    SDWriteDebug(@"LastRun", trace);
    if (workflowKit == NULL) {
        SDWriteDebug(@"LastRunError", [NSString stringWithUTF8String:dlerror() ?: "dlopen failed"]);
        return NO;
    }

    Class clientClass = NSClassFromString(@"WFSpringBoardWorkflowRunnerClient");
    [trace appendFormat:@" class=%@", clientClass ? @"ok" : @"fail"];
    SDWriteDebug(@"LastRun", trace);
    if (clientClass == Nil) {
        SDWriteDebug(@"LastRunError", @"WFSpringBoardWorkflowRunnerClient missing");
        return NO;
    }

    @try {
        id client = ((id(*)(id, SEL))objc_msgSend)(clientClass, @selector(alloc));
        client = ((id(*)(id, SEL, id))objc_msgSend)(client,
                                                    @selector(initWithWorkflowIdentifier:),
                                                    identifier);
        if (client == nil) {
            SDWriteDebug(@"LastRunError", @"initWithWorkflowIdentifier: returned nil");
            return NO;
        }
        [trace appendString:@" client=ok"];
        SDWriteDebug(@"LastRun", trace);
        SEL start = @selector(start);
        if (![client respondsToSelector:start]) {
            SDWriteDebug(@"LastRunError", @"client has no -start");
            return NO;
        }
        SDRunnerClient = client;
        ((void (*)(id, SEL))objc_msgSend)(client, start);
        [trace appendString:@" started"];
        SDWriteDebug(@"LastRun", trace);
        SDLog("running via WorkflowKit: %{public}@", name);
        return YES;
    } @catch (NSException *exception) {
        SDWriteDebug(@"LastRunError",
                     [NSString stringWithFormat:@"exception %@: %@",
                                                exception.name ?: @"?",
                                                exception.reason ?: @"?"]);
        return NO;
    }
}


static NSMutableDictionary<NSString *, UIImage *> *SDIconCache = nil;
static UIImage *SDShortcutIconForSelection(CGFloat size);

static UIImage *SDSelectedShortcutIcon(CGFloat size) {
    NSString *name = SDSelectedShortcut();
    if (name.length == 0) {
        return nil;
    }
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
      SDIconCache = [NSMutableDictionary dictionary];
      int token = 0;
      notify_register_dispatch(SD_CHANGED_NOTIFICATION, &token, dispatch_get_main_queue(),
                               ^(int tid) {
                                 [SDIconCache removeAllObjects];
                               });
    });
    UIImage *cached = SDIconCache[name];
    if (cached != nil) {
        return cached;
    }
    UIImage *rendered = SDShortcutIconForSelection(size);
    if (rendered != nil) {
        SDIconCache[name] = rendered;
    }
    return rendered;
}

// Renders the selected shortcut's own icon through WorkflowKit's icon drawer.
static void SDDumpIconImage(UIImage *image) {
    if (image == nil) {
        return;
    }
    @try {
        NSData *png = UIImagePNGRepresentation(image);
        if (png != nil) {
            [png writeToFile:@"/var/mobile/Library/Preferences/" @SD_PACKAGE_ID ".icon.png"
                   atomically:YES];
        }
    } @catch (__unused NSException *exception) {
    }
}

static UIImage *SDShortcutIconForSelection(CGFloat size) {
    NSString *name = SDSelectedShortcut();
    id icons = SDPreference(@"KnownShortcutIcons");
    if (name.length == 0 || ![icons isKindOfClass:NSDictionary.class]) {
        return nil;
    }
    NSDictionary *entry = icons[name];
    if (![entry isKindOfClass:NSDictionary.class]) {
        return nil;
    }
    long long glyph = [entry[@"glyph"] longLongValue];
    long long background = [entry[@"bg"] longLongValue];
    SDWriteDebug(@"IconRender", [NSString stringWithFormat:@"glyph=%lld bg=%lld name=%@",
                                                           glyph, background, name]);
    if (glyph <= 0) {
        return nil;
    }

    static void *workflowKit = NULL;
    if (workflowKit == NULL) {
        workflowKit = dlopen("/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit",
                             RTLD_LAZY);
    }

    UIImage *image = nil;
    @try {
        Class iconClass = NSClassFromString(@"WFWorkflowIcon");
        Class drawerClass = NSClassFromString(@"WFWorkflowIconDrawer");
        if (iconClass != Nil && drawerClass != Nil) {
            id wfIcon = ((id(*)(id, SEL, long long, unsigned short, id))objc_msgSend)(
                ((id(*)(id, SEL))objc_msgSend)(iconClass, @selector(alloc)),
                NSSelectorFromString(@"initWithBackgroundColorValue:glyphCharacter:customImageData:"),
                background, (unsigned short)glyph, nil);
            id drawer = nil;
            if (wfIcon != nil) {
                drawer = ((id(*)(id, SEL, id))objc_msgSend)(
                    ((id(*)(id, SEL))objc_msgSend)(drawerClass, @selector(alloc)),
                    NSSelectorFromString(@"initWithIcon:"), wfIcon);
            }
            if (drawer == nil) {
                drawer = ((id(*)(id, SEL))objc_msgSend)(
                    ((id(*)(id, SEL))objc_msgSend)(drawerClass, @selector(alloc)), @selector(init));
                SEL setGlyph = NSSelectorFromString(@"setGlyphCharacter:");
                if ([drawer respondsToSelector:setGlyph]) {
                    ((void(*)(id, SEL, unsigned short))objc_msgSend)(drawer, setGlyph,
                                                                    (unsigned short)glyph);
                }
            }
            SEL imageSelector = NSSelectorFromString(@"imageWithSize:scale:");
            if ([drawer respondsToSelector:imageSelector]) {
                id rendered = ((id(*)(id, SEL, CGSize, double))objc_msgSend)(
                    drawer, imageSelector, CGSizeMake(180.0, 180.0), 3.0);
                if ([rendered isKindOfClass:UIImage.class]) {
                    image = rendered;
                } else {
                    CGImageRef cgImage = NULL;
                    if ([rendered respondsToSelector:@selector(CGImage)]) {
                        cgImage = ((CGImageRef(*)(id, SEL))objc_msgSend)(rendered,
                                                                        @selector(CGImage));
                    }
                    if (cgImage != NULL) {
                        image = [UIImage imageWithCGImage:cgImage scale:3.0
                                               orientation:UIImageOrientationUp];
                    } else if ([rendered respondsToSelector:@selector(data)]) {
                        NSData *data = ((id(*)(id, SEL))objc_msgSend)(rendered, @selector(data));
                        if ([data isKindOfClass:NSData.class] && data.length > 0) {
                            image = [UIImage imageWithData:data scale:3.0];
                        }
                    }
                }
            }
        }
    } @catch (__unused NSException *exception) {
        SDLogErr("icon rendering failed: %{public}@", exception.reason);
    }


    SDDumpIconImage(image);
    return image;
}

// The tile has two entry points (its own tap gesture and the module's
// -setSelected:); one tap must run the shortcut once.
static NSTimeInterval gSDLastRunTime = 0;
static NSString *gSDLastRunName = nil;

static void SDRunShortcut(NSString *name, id context) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (gSDLastRunName != nil && [gSDLastRunName isEqualToString:name] &&
        (now - gSDLastRunTime) < 1.5) {
        SDLog("run ignored (debounce) %{public}@", name);
        return;
    }
    gSDLastRunTime = now;
    gSDLastRunName = [name copy];
    if (name.length == 0) {
        NSArray<NSString *> *known = SDKnownShortcutNames();
        name = known.firstObject;
    }
    SDWriteDebug(@"LastTap",
                 [NSString stringWithFormat:@"%@ name=%@",
                                            [NSDate date].description,
                                            name ?: @"(nil)"]);
    if (name.length == 0) {
        SDWriteDebug(@"LastOpenError", @"no shortcut name");
        return;
    }

    // Preferred: run it in place through WorkflowKit. The URL path stays as the
    // fallback for a shortcut without a cached UUID.
    if (SDRunThroughWorkflowKit(name, SDShortcutUUID(name))) {
        return;
    }
    NSURLComponents *components =
        [NSURLComponents componentsWithString:@"shortcuts://run-shortcut"];
    if (components == nil) {
        SDWriteDebug(@"LastOpenError", @"no url components");
        return;
    }
    components.queryItems = @[ [NSURLQueryItem queryItemWithName:@"name" value:name] ];
    NSURL *url = components.URL;
    if (url == nil) {
        SDWriteDebug(@"LastOpenError", @"no url");
        return;
    }
    SDLog("run %{public}@", name);

    SEL opener = NSSelectorFromString(@"openURL:completionHandler:");
    if (context != nil && [context respondsToSelector:opener]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(context, opener, url, ^(BOOL ok) {
          SDLog("context open ok=%d", (int)ok);
          if (!ok) {
              SDOpenURLThroughWorkspace(url);
          }
        });
        return;
    }

    // SpringBoard: LSApplicationWorkspace launches the Shortcuts app directly;
    // UIApplication's openURL: answers NO for a URL no scene handles.
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    id workspace = workspaceClass ? ((id(*)(id, SEL))objc_msgSend)(
        workspaceClass, NSSelectorFromString(@"defaultWorkspace")) : nil;
    SEL workspaceOpener = NSSelectorFromString(@"openURL:");
    if (workspace != nil && [workspace respondsToSelector:workspaceOpener]) {
        BOOL ok = ((BOOL(*)(id, SEL, id))objc_msgSend)(workspace, workspaceOpener, url);
        SDWriteDebug(@"LastOpenError",
                     ok ? @"workspace ok" : @"workspace refused");
        if (ok) {
            return;
        }
    }

    UIApplication *app = UIApplication.sharedApplication;
    SEL appOpener = NSSelectorFromString(@"openURL:options:completionHandler:");
    if ([app respondsToSelector:appOpener]) {
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(
            app, appOpener, url, @{}, ^(BOOL ok) {
              SDLog("app open ok=%d", (int)ok);
              SDWriteDebug(@"LastOpenError", ok ? @"app ok" : @"app refused");
              if (!ok) {
                  SDOpenURLThroughWorkspace(url);
              }
            });
        return;
    }

    SDWriteDebug(@"LastOpenError", @"no opener available");
    SDOpenURLThroughWorkspace(url);
}

// A tile tap: run the shortcut the settings page currently has selected.
static void SDTileRunSelected(id context) {
    NSString *name = SDSelectedShortcut();
    if (name.length == 0) {
        SDLogErr("tile tapped with no shortcut selected in settings");
        return;
    }
    SDRunShortcut(name, context);
}

#pragma mark - Settings page

// A compiled PSListController subclass: CCSupport instantiates it by the name
// in Info.plist (CCSPreferencesRootListController) once Settings has loaded
// this bundle, so it has to exist as a real class in the binary.

static NSArray<NSString *> *SDKnownShortcutNames(void) {
    id value = SDPreference(@"KnownShortcuts");
    return [value isKindOfClass:NSArray.class] ? (NSArray<NSString *> *)value : @[];
}

@interface SDPRootListController : PSListController
@end

// A button row's action: PSSpecifier has -setButtonAction:; when it does not,
// the string property is what PSListController's plist loader would leave.
@interface SDPShortcutPickerController : PSListController
@end

@implementation SDPShortcutPickerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"快捷指令";
    NSMutableArray *installed = [[self specifiers] mutableCopy];
    if ([self respondsToSelector:@selector(setSpecifiers:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(self, @selector(setSpecifiers:), installed);
    } else {
        [self setValue:installed forKey:@"_specifiers"];
    }
    @try {
        UITableView *table = [self valueForKey:@"table"];
        if ([table isKindOfClass:UITableView.class]) {
            [table reloadData];
        }
    } @catch (__unused NSException *exception) {
    }
    SDLog("picker loaded with %lu rows", (unsigned long)installed.count);

    NSInteger tableRows = -1;
    @try {
        UITableView *table = [self valueForKey:@"table"];
        if ([table isKindOfClass:UITableView.class]) {
            tableRows = [table numberOfRowsInSection:0];
        }
    } @catch (__unused NSException *exception) {
    }
    SDWriteDebug(@"PickerDebug",
                 [NSString stringWithFormat:@"rows=%lu set=%d table=%ld detail=%@",
                                            (unsigned long)installed.count,
                                            (int)[self respondsToSelector:@selector(setSpecifiers:)],
                                            (long)tableRows,
                                            NSStringFromClass(self.class)]);
}

- (NSArray *)specifiers {
    NSMutableArray *rows = [NSMutableArray array];
    if (NSClassFromString(@"PSSpecifier") == Nil) {
        return rows;
    }
    for (NSString *name in SDKnownShortcutNames()) {
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:name
                                                          target:self
                                                             set:@selector(setPreferenceValue:specifier:)
                                                             get:@selector(readPreferenceValue:)
                                                          detail:Nil
                                                            cell:SDPSCellRadio
                                                            edit:Nil];
        [row setProperty:@"SelectedShortcut" forKey:@"key"];
        [row setProperty:name forKey:@"value"];
        [row setProperty:SD_PACKAGE_ID_NS forKey:@"defaults"];
        [rows addObject:row];
    }
    return rows;
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    return SDSelectedShortcut() ?: @"";
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *name = [specifier propertyForKey:@"value"];
    if (name.length == 0) {
        return;
    }
    CFPreferencesSetAppValue(CFSTR("SelectedShortcut"), (__bridge CFPropertyListRef)name,
                             CFSTR(SD_PACKAGE_ID));
    CFPreferencesAppSynchronize(CFSTR(SD_PACKAGE_ID));
    notify_post(SD_CHANGED_NOTIFICATION);
    SDLog("shortcut selected: %{public}@", name);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                     [self.navigationController popViewControllerAnimated:YES];
                   });
}

@end

static void SDSetButtonAction(PSSpecifier *specifier, SEL action) {
    SEL setter = NSSelectorFromString(@"setButtonAction:");
    if ([specifier respondsToSelector:setter]) {
        ((void (*)(id, SEL, SEL))objc_msgSend)(specifier, setter, action);
        return;
    }
    [specifier setProperty:NSStringFromSelector(action) forKey:@"action"];
}

@implementation SDPRootListController {
    NSMutableArray *_rows;
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    id value = SDPreference(key);
    if (value != nil) {
        return value;
    }
    return [specifier propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    // A radio row carries the shortcut name in "value"; a switch row carries
    // its boolean. Both land under "key".
    NSString *name = [specifier propertyForKey:@"value"];
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) {
        return;
    }
    id stored = [name isKindOfClass:NSString.class] ? name : value;
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)stored,
                             CFSTR(SD_PACKAGE_ID));
    CFPreferencesAppSynchronize(CFSTR(SD_PACKAGE_ID));
    notify_post(SD_CHANGED_NOTIFICATION);
    // CCSupport rebuilds its module list on this name, so a ticked shortcut
    // shows up under Settings > Control Center without a respring.
    notify_post(SD_RELOAD_NOTIFICATION);
    SDLog("setting %{public}@ written: %{public}@", key, [stored description]);
    if ([key isEqualToString:@"SelectedShortcut"]) {
        _rows = nil;
        [self reloadSpecifiers];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"快捷指令面板";

    // CCSupport creates this controller with -init and no specifier, so
    // PSListController never installs what -specifiers returns: the table then
    // renders an empty page. Hand the rows to the framework directly.
    NSArray *rows = [self specifiers];
    NSMutableArray *installed = [rows mutableCopy];
    if ([self respondsToSelector:@selector(setSpecifiers:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(self, @selector(setSpecifiers:), installed);
    } else {
        [self setValue:installed forKey:@"_specifiers"];
    }
    @try {
        UITableView *table = [self valueForKey:@"table"];
        if ([table isKindOfClass:UITableView.class]) {
            [table reloadData];
        }
    } @catch (__unused NSException *exception) {
    }

    SDLog("settings page loaded, installed %lu rows", (unsigned long)installed.count);
}

// Records what the framework actually holds, so a blank page can be told
// apart from an empty _specifiers array without a live log.
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];

    NSUInteger specifierCount = 0;
    @try {
        NSArray *loaded = [self valueForKey:@"_specifiers"];
        specifierCount = loaded.count;
    } @catch (__unused NSException *exception) {
    }

    NSInteger tableRows = -1;
    NSInteger sections = -1;
    @try {
        UITableView *table = [self valueForKey:@"table"];
        if ([table isKindOfClass:UITableView.class]) {
            tableRows = [table numberOfRowsInSection:0];
            sections = [table numberOfSections];
        }
    } @catch (__unused NSException *exception) {
    }

    id knownValue = SDPreference(@"KnownShortcuts");
    NSUInteger known = [knownValue isKindOfClass:NSArray.class]
                           ? [(NSArray *)knownValue count]
                           : 0;
    NSString *debug = [NSString stringWithFormat:@"rows=%lu table=%ld sections=%ld known=%lu",
                                                 (unsigned long)specifierCount,
                                                 (long)tableRows, (long)sections,
                                                 (unsigned long)known];
    SDLog("settings view appeared: %{public}@", debug);

    // What the navigation stack holds right now: a blank pushed page shows up
    // by class name here.
    NSMutableArray<NSString *> *stack = [NSMutableArray array];
    for (UIViewController *controller in self.navigationController.viewControllers) {
        [stack addObject:NSStringFromClass(controller.class) ?: @"?"];
    }
    SDWriteDebug(@"NavStack", [stack componentsJoinedByString:@","]);
    CFPreferencesSetAppValue(CFSTR("SettingsDebug"), (__bridge CFPropertyListRef)debug,
                             CFSTR(SD_PACKAGE_ID));
    CFPreferencesAppSynchronize(CFSTR(SD_PACKAGE_ID));
}

- (NSArray *)specifiers {
    // Rebuilt on every call: the cached names arrive from the daemon while
    // Settings is already running.

    NSMutableArray *rows = [NSMutableArray array];
    if (NSClassFromString(@"PSSpecifier") == Nil) {
        SDLogErr("Preferences framework absent: settings page has no rows");
        _rows = rows;
        return _rows;
    }
    SEL getter = @selector(readPreferenceValue:);
    SEL setter = @selector(setPreferenceValue:specifier:);

    NSArray *plistRows = [self loadSpecifiersFromPlistName:@"Root" target:self];
    if (plistRows.count > 0) {
        [rows addObjectsFromArray:plistRows];
    } else {
        SDLogErr("Root.plist produced no rows");
    }

    // The names come from the preferences domain: the provider bundle, which
    // runs inside SpringBoard, is the only part of this package that can read
    // the Shortcuts database, and it writes them here (KnownShortcuts).
    id knownValue = SDPreference(@"KnownShortcuts");
    NSArray<NSString *> *knownNames =
        [knownValue isKindOfClass:NSArray.class] ? (NSArray<NSString *> *)knownValue : @[];

    NSString *status;
    if (knownNames.count > 0) {
        NSString *current = SDSelectedShortcut();
        status = current != nil
                     ? [NSString stringWithFormat:@"当前：%@（共 %lu 条）",
                                                  current, (unsigned long)knownNames.count]
                     : [NSString stringWithFormat:@"还没选，下面是全部 %lu 条。",
                                                  (unsigned long)knownNames.count];
    } else {
        status = @"还没读到快捷指令名单。先打开一次控制中心（让 SpringBoard 读一次库），"
                 @"再回到这里点「刷新名单」。";
    }
    PSSpecifier *statusGroup = [PSSpecifier groupSpecifierWithName:@"快捷指令"];
    [statusGroup setProperty:status forKey:@"footerText"];
    [rows addObject:statusGroup];

    PSSpecifier *listGroup = [PSSpecifier groupSpecifierWithName:@"磁贴运行的快捷指令"];
    [listGroup setProperty:@"选一条；控制中心那个磁贴点一下就直接运行它。"
                      forKey:@"footerText"];
    [rows addObject:listGroup];

    if (knownNames.count > 0) {
        // The selected one first, then the rest, so the current choice is at
        // the top of a long list.
        NSString *current = SDSelectedShortcut();
        NSMutableArray<NSString *> *ordered = [NSMutableArray array];
        if (current != nil && [knownNames containsObject:current]) {
            [ordered addObject:current];
        }
        for (NSString *name in knownNames) {
            if (![name isEqualToString:current]) {
                [ordered addObject:name];
            }
        }
        for (NSString *name in ordered) {
            BOOL isCurrent = [name isEqualToString:current];
            PSSpecifier *row = [PSSpecifier
                preferenceSpecifierNamed:isCurrent
                                           ? [NSString stringWithFormat:@"✓ %@", name]
                                           : name
                                  target:self
                                     set:NULL
                                     get:NULL
                                  detail:Nil
                                    cell:SDPSCellButton
                                    edit:Nil];
            [row setProperty:@"SelectedShortcut" forKey:@"key"];
            [row setProperty:name forKey:@"value"];
            [row setProperty:name forKey:@"id"];
            [row setProperty:self forKey:@"target"];
            [row setProperty:SD_PACKAGE_ID_NS forKey:@"defaults"];
            [row setProperty:@YES forKey:@"enabled"];
            [row setProperty:nil forKey:@"detail"];
            SDSetButtonAction(row, @selector(shortcutRowTapped:));
            [rows addObject:row];
        }
        SDWriteDebug(@"RootChoiceDetail",
                     [NSString stringWithFormat:@"inline radios=%lu",
                                                (unsigned long)ordered.count]);
    }

    [rows addObject:[PSSpecifier emptyGroupSpecifier]];

    PSSpecifier *preview = [PSSpecifier preferenceSpecifierNamed:@"预览面板"
                                                          target:self
                                                             set:NULL
                                                             get:NULL
                                                          detail:Nil
                                                            cell:SDPSCellButton
                                                            edit:Nil];
    [preview setProperty:@"previewTapped" forKey:@"id"];
    [preview setProperty:@YES forKey:@"enabled"];
    SDSetButtonAction(preview, @selector(previewTapped));
    [rows addObject:preview];

    PSSpecifier *reload = [PSSpecifier preferenceSpecifierNamed:@"刷新名单"
                                                         target:self
                                                            set:NULL
                                                            get:NULL
                                                         detail:Nil
                                                           cell:SDPSCellButton
                                                           edit:Nil];
    [reload setProperty:@"reloadTapped" forKey:@"id"];
    [reload setProperty:@YES forKey:@"enabled"];
    SDSetButtonAction(reload, @selector(reloadTapped));
    [rows addObject:reload];

    PSSpecifier *openApp = [PSSpecifier preferenceSpecifierNamed:@"打开「快捷指令」App"
                                                          target:self
                                                             set:NULL
                                                             get:NULL
                                                          detail:Nil
                                                            cell:SDPSCellButton
                                                            edit:Nil];
    [openApp setProperty:@"openShortcutsTapped" forKey:@"id"];
    [openApp setProperty:@YES forKey:@"enabled"];
    SDSetButtonAction(openApp, @selector(openShortcutsTapped));
    [rows addObject:openApp];

    _rows = rows;
    SDLog("specifiers built: rows=%lu known=%lu", (unsigned long)rows.count,
          (unsigned long)knownNames.count);
    // Visible to `icli prefs read com.shortcutdock.cc` even when the log is
    // gone, so the settings side can be checked without a live listener.
    NSString *debug = [NSString stringWithFormat:@"rows=%lu known=%lu",
                                                 (unsigned long)rows.count,
                                                 (unsigned long)knownNames.count];
    CFPreferencesSetAppValue(CFSTR("SettingsDebug"), (__bridge CFPropertyListRef)debug,
                             CFSTR(SD_PACKAGE_ID));
    CFPreferencesAppSynchronize(CFSTR(SD_PACKAGE_ID));
    return _rows;
}

- (void)previewTapped {
    SDLog("settings preview tapped");
    SDOpenPanel(nil);
}

- (void)reloadTapped {
    SDLog("settings reload tapped");
    // Ask the daemon to read the database again, then rebuild the rows.
    notify_post(SD_PACKAGE_ID "/rescan");
    _rows = nil;
    [self reloadSpecifiers];
}

// Never push a child pane: every row acts in place.
- (id)controllerForSpecifier:(PSSpecifier *)specifier {
    SDWriteDebug(@"PushAttempt",
                 [NSString stringWithFormat:@"%@", [specifier propertyForKey:@"id"] ?: @"?"]);
    return nil;
}

// A PSButtonCell's action: it runs this and never pushes.
- (void)shortcutRowTapped:(PSSpecifier *)sender {
    NSString *name = [sender propertyForKey:@"value"];
    if (![name isKindOfClass:NSString.class] || name.length == 0) {
        return;
    }
    CFPreferencesSetAppValue(CFSTR("SelectedShortcut"), (__bridge CFPropertyListRef)name,
                             CFSTR(SD_PACKAGE_ID));
    CFPreferencesAppSynchronize(CFSTR(SD_PACKAGE_ID));
    notify_post(SD_CHANGED_NOTIFICATION);
    SDWriteDebug(@"SelectedBy", name);
    SDLog("shortcut selected: %{public}@", name);

    _rows = nil;
    NSArray *fresh = [self specifiers];
    if ([self respondsToSelector:NSSelectorFromString(@"setSpecifiers:")]) {
        ((void (*)(id, SEL, id))objc_msgSend)(self, @selector(setSpecifiers:),
                                              [fresh mutableCopy]);
    } else {
        [self setValue:[fresh mutableCopy] forKey:@"_specifiers"];
    }
    @try {
        UITableView *table = [self valueForKey:@"table"];
        if ([table isKindOfClass:UITableView.class]) {
            [table reloadData];
        }
    } @catch (__unused NSException *exception) {
    }

    NSString *firstTitle = @"?";
    if (_rows.count > 0) {
        firstTitle = [_rows.firstObject propertyForKey:@"label"]
                         ?: [_rows.firstObject propertyForKey:@"name"]
                         ?: @"?";
    }
    SDWriteDebug(@"ListDebug",
                 [NSString stringWithFormat:@"rows=%lu first=%@ selected=%@",
                                            (unsigned long)_rows.count, firstTitle,
                                            name]);
}

- (void)tableView:(UITableView *)tableView
    didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    SDWriteDebug(@"DidSelect",
                 [NSString stringWithFormat:@"row=%ld section=%ld",
                                            (long)indexPath.row, (long)indexPath.section]);

    PSSpecifier *specifier = nil;
    SEL lookup = NSSelectorFromString(@"specifierAtIndexPath:");
    if ([self respondsToSelector:lookup]) {
        specifier = ((id(*)(id, SEL, id))objc_msgSend)(self, lookup, indexPath);
    }
    if (specifier == nil && (NSUInteger)indexPath.row < _rows.count) {
        specifier = _rows[(NSUInteger)indexPath.row];
    }
    NSString *name = [specifier propertyForKey:@"value"];
    NSString *key = [specifier propertyForKey:@"key"];
    if ([key isEqualToString:@"SelectedShortcut"] && [name isKindOfClass:NSString.class] &&
        name.length > 0) {
        CFPreferencesSetAppValue(CFSTR("SelectedShortcut"), (__bridge CFPropertyListRef)name,
                                 CFSTR(SD_PACKAGE_ID));
        CFPreferencesAppSynchronize(CFSTR(SD_PACKAGE_ID));
        notify_post(SD_CHANGED_NOTIFICATION);
        SDWriteDebug(@"SelectedBy", name);
        SDLog("shortcut selected: %{public}@", name);
        [self rebuildRowsAndReloadTable];
    }

    [tableView deselectRowAtIndexPath:indexPath animated:NO];
}

// Rebuilds the row array and reloads the real table, marking the choice.
- (void)rebuildRowsAndReloadTable {
    _rows = nil;
    NSArray *fresh = [self specifiers];
    if ([self respondsToSelector:NSSelectorFromString(@"setSpecifiers:")]) {
        ((void (*)(id, SEL, id))objc_msgSend)(self, @selector(setSpecifiers:),
                                              [fresh mutableCopy]);
    } else {
        [self setValue:[fresh mutableCopy] forKey:@"_specifiers"];
    }
    @try {
        UITableView *table = [self valueForKey:@"table"];
        if ([table isKindOfClass:UITableView.class]) {
            [table reloadData];
        }
    } @catch (__unused NSException *exception) {
    }

    NSString *firstTitle = @"?";
    if (_rows.count > 0) {
        firstTitle = [_rows.firstObject propertyForKey:@"label"]
                         ?: [_rows.firstObject propertyForKey:@"name"]
                         ?: @"?";
    }
    SDWriteDebug(@"ListDebug",
                 [NSString stringWithFormat:@"rows=%lu first=%@ selected=%@",
                                            (unsigned long)_rows.count, firstTitle,
                                            SDSelectedShortcut() ?: @"nil"]);
}

// The framework's only way into a child pane; record it and refuse it.
- (void)pushController:(UIViewController *)controller {
    SDWriteDebug(@"PushCalled", NSStringFromClass(controller.class) ?: @"?");
    return;
}

- (void)openShortcutsTapped {
    UIApplication *app = UIApplication.sharedApplication;
    NSURL *url = [NSURL URLWithString:@"shortcuts://"];
    if ([app respondsToSelector:@selector(openURL:options:completionHandler:)]) {
        [app openURL:url options:@{} completionHandler:nil];
    }
}

@end

#pragma mark - Tile content (a real control inside the tile)

@interface SDPTileButtonController : UIViewController
@end

@implementation SDPTileButtonController {
    UIView *_plate;
    UIImageView *_icon;
    UILabel *_caption;
    UIButton *_hit;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

    _plate = [[UIView alloc] initWithFrame:CGRectZero];
    _plate.userInteractionEnabled = NO;
    _plate.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    _plate.layer.cornerRadius = 16.0;
    _plate.layer.cornerCurve = kCACornerCurveContinuous;
    [self.view addSubview:_plate];

    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:27.0
                                                        weight:UIImageSymbolWeightSemibold];
    UIImage *glyph = [UIImage systemImageNamed:@"bolt.fill" withConfiguration:configuration];
    _icon = [[UIImageView alloc]
        initWithImage:[glyph imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    _icon.contentMode = UIViewContentModeScaleAspectFit;
    _icon.tintColor = UIColor.whiteColor;
    _icon.userInteractionEnabled = NO;
    [self.view addSubview:_icon];

    _caption = [[UILabel alloc] initWithFrame:CGRectZero];
    _caption.text = @"快捷指令";
    _caption.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
    _caption.textColor = [UIColor colorWithWhite:1.0 alpha:0.9];
    _caption.textAlignment = NSTextAlignmentCenter;
    _caption.userInteractionEnabled = NO;
    [self.view addSubview:_caption];

    _hit = [UIButton buttonWithType:UIButtonTypeCustom];
    _hit.backgroundColor = UIColor.clearColor;
    _hit.adjustsImageWhenHighlighted = NO;
    [_hit addTarget:self
             action:@selector(tapped)
   forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_hit];

    // The tile's own view may swallow the touch before the button sees it;
    // a gesture on the controller's view catches it either way.
    self.view.userInteractionEnabled = YES;
    UITapGestureRecognizer *gesture =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapped)];
    gesture.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:gesture];

    SDLog("tile ready");
    [self refreshIcon];

    // The selected shortcut can change while the tile is on screen.
    static int changeToken = 0;
    if (changeToken == 0) {
        notify_register_dispatch(SD_CHANGED_NOTIFICATION, &changeToken,
                                 dispatch_get_main_queue(), ^(int token) {
                                   [self refreshIcon];
                                 });
    }
}

- (void)refreshIcon {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
          [self refreshIcon];
        });
        return;
    }
    UIImageView *iconView = _icon;
    if (iconView == nil) {
        return;
    }

    UIImage *custom = nil;
    @try {
        custom = SDShortcutIconForSelection(30.0);
    } @catch (__unused NSException *exception) {
        custom = nil;
    }
    if ([custom isKindOfClass:UIImage.class]) {
        iconView.image = custom;
        iconView.tintColor = nil;
        SDLog("tile icon rendered for the selected shortcut");
        return;
    }
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:27.0
                                                        weight:UIImageSymbolWeightSemibold];
    UIImage *glyph = [UIImage systemImageNamed:@"bolt.fill" withConfiguration:configuration];
    iconView.image = [glyph imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    iconView.tintColor = UIColor.whiteColor;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    CGRect bounds = self.view.bounds;
    CGFloat width = CGRectGetWidth(bounds);
    CGFloat height = CGRectGetHeight(bounds);
    CGFloat side = MIN(width, height);

    _hit.frame = bounds;
    _plate.frame = bounds;
    _plate.layer.cornerRadius = side * 0.30;

    BOOL compact = side < 82.0;
    CGFloat iconSide = compact ? side * 0.40 : MIN(30.0, side * 0.28);
    CGFloat centerY = compact ? height * 0.5 : height * 0.42;
    _icon.frame = CGRectMake((width - iconSide) * 0.5, centerY - iconSide * 0.5,
                             iconSide, iconSide);

    _caption.hidden = compact;
    _caption.frame = CGRectMake(0.0, CGRectGetMaxY(_icon.frame) + 3.0, width, 13.0);
}

- (BOOL)isSelected {
    return NO;
}

- (void)tapped {
    SDLog("tile control tapped");
    SDWriteDebug(@"LastTap", @"tile control tapped");
    if (SDPreferenceBool(@"Haptics", YES)) {
        UIImpactFeedbackGenerator *generator =
            [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [generator impactOccurred];
    }
    SDTileRunSelected(SDModuleContext);
}

@end

#pragma mark - Module

@interface CCUIContentModuleContext : NSObject
- (void)openURL:(NSURL *)url completionHandler:(void (^)(BOOL success))handler;
@end

@interface CCUIToggleModule : NSObject
- (BOOL)isSelected;
- (void)setSelected:(BOOL)selected;
- (void)refreshState;
- (UIImage *)iconGlyph;
- (UIColor *)selectedColor;
- (UIViewController *)contentViewController;
- (void)setContentModuleContext:(id)context;
- (void)refreshState;
- (void)refreshStateAnimated:(BOOL)animated;
- (void)activate;
- (id)contentViewControllerForContext:(id)context;
@end

@interface ShortcutDockPlus : CCUIToggleModule
@end

@implementation ShortcutDockPlus {
    SDPTileButtonController *_tileController;
}

- (BOOL)isSelected {
    return NO;
}

// The tile's own tap callback. This is the primary path; the control inside
// the tile is the second one, so a change in Control Center internals cannot
// make the module inert.
// Any of these may be what Control Center's tap path reaches. Each one records
// itself, so the domain says which callback a tap actually fires.
static void SDCallSuperVoid(id self, SEL command) {
    Class superClass = class_getSuperclass(object_getClass(self));
    if (superClass == Nil || !class_respondsToSelector(superClass, command)) {
        return;
    }
    struct objc_super superInfo = { self, superClass };
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&superInfo, command);
}

- (void)refreshState {
    SDWriteDebug(@"LastTap", @"refreshState");
    SDCallSuperVoid(self, _cmd);
}

- (void)refreshStateAnimated:(BOOL)animated {
    SDWriteDebug(@"LastTap", @"refreshStateAnimated:");
    Class superClass = class_getSuperclass(object_getClass(self));
    if (superClass != Nil && class_respondsToSelector(superClass, _cmd)) {
        struct objc_super superInfo = { self, superClass };
        ((void (*)(struct objc_super *, SEL, BOOL))objc_msgSendSuper)(&superInfo, _cmd, animated);
    }
}

- (void)activate {
    SDWriteDebug(@"LastTap", @"activate");
    SDCallSuperVoid(self, _cmd);
}

- (id)contentViewControllerForContext:(id)context {
    SDWriteDebug(@"LastTap", @"contentViewControllerForContext:");
    return [self contentViewController];
}

- (void)setSelected:(BOOL)selected {
    SDLog("toggle tapped (selected=%d)", (int)selected);
    if (SDPreferenceBool(@"Haptics", YES)) {
        UIImpactFeedbackGenerator *generator =
            [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [generator impactOccurred];
    }
    SDTileRunSelected(SDModuleContext);
    [self refreshState];
}

- (UIViewController *)contentViewController {
    if (_tileController == nil) {
        _tileController = [[SDPTileButtonController alloc] init];
        SDLog("tile controller created");
    }
    return _tileController;
}

- (void)setContentModuleContext:(id)context {
    SDModuleContext = context;
    SDLog("module context: %{public}@", NSStringFromClass([context class]));
}

- (UIImage *)iconGlyph {
    // Control Center draws the module's glyph, not its content view, so the
    // selected shortcut's own icon has to be handed to it here.
    UIImage *shortcutIcon = SDSelectedShortcutIcon(180.0);
    SDWriteDebug(@"IconGlyph", [NSString stringWithFormat:@"called cls=%@", shortcutIcon ? NSStringFromClass(shortcutIcon.class) : @"nil"]);
    if (shortcutIcon != nil) {
        return [shortcutIcon imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    }
    UIImage *glyph = [UIImage imageNamed:@"Icon"
                                inBundle:[NSBundle bundleForClass:self.class]
           compatibleWithTraitCollection:nil];
    if (glyph == nil) {
        glyph = [UIImage systemImageNamed:@"bolt.fill"];
    }
    return [glyph imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

- (UIImage *)selectedIconGlyph {
    UIImage *shortcutIcon = SDSelectedShortcutIcon(180.0);
    if (shortcutIcon != nil) {
        return [shortcutIcon imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    }
    return [self iconGlyph];
}

- (UIColor *)selectedColor {
    return [UIColor colorWithRed:1.0 green:0.45 blue:0.35 alpha:1.0];
}

@end
