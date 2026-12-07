#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>
#import <dlfcn.h>
#import <os/log.h>

// CCSupport module provider: seven independent tiles, each running the shortcut
// picked for its slot. The bundle is loaded in Settings and in SpringBoard, so
// nothing here may reference ControlCenterUIKit or Preferences at load time:
// the tile class is built at run time and the picker subclasses PSListController
// through a weak import.

#define SD_DOMAIN "com.shortcutdock.cc"
#define SD_CHANGED_NOTIFICATION "com.shortcutdock.cc/changed"
#define SD_SLOT_COUNT 7

static os_log_t SDPLogger(void) {
    static os_log_t logger;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ logger = os_log_create(SD_DOMAIN, "Provider"); });
    return logger;
}
#define SDPLog(fmt, ...) os_log_with_type(SDPLogger(), OS_LOG_TYPE_DEFAULT, fmt, ##__VA_ARGS__)

@protocol CCSModuleProvider <NSObject>
- (NSUInteger)numberOfProvidedModules;
- (NSString *)identifierForModuleAtIndex:(NSUInteger)index;
- (id)moduleInstanceForModuleIdentifier:(NSString *)identifier;
- (NSString *)displayNameForModuleIdentifier:(NSString *)identifier;
@optional
- (BOOL)providesListControllerForModuleIdentifier:(NSString *)identifier;
- (id)listControllerForModuleIdentifier:(NSString *)identifier;
- (UIImage *)settingsIconForModuleIdentifier:(NSString *)identifier;
@end

static id SDPreference(NSString *key) {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                        CFSTR(SD_DOMAIN));
    return value ? (__bridge_transfer id)value : nil;
}

static NSString *SDSlotName(NSUInteger slot) {
    return slot == 0 ? @"快捷指令面板"
                     : [NSString stringWithFormat:@"快捷指令面板%lu", (unsigned long)slot + 1];
}

static NSString *SDSlotKey(NSUInteger slot) {
    return slot == 0 ? @"SelectedShortcut"
                     : [NSString stringWithFormat:@"SelectedShortcut%lu", (unsigned long)slot + 1];
}

static NSUInteger SDSlotForIdentifier(NSString *identifier) {
    if (![identifier hasPrefix:@"com.shortcutdock.cc.slot"]) {
        return 0;
    }
    NSString *digits = [identifier substringFromIndex:24];
    NSInteger value = digits.integerValue;
    return (NSUInteger)MAX(0, MIN(SD_SLOT_COUNT - 1, value - 1));
}

static NSString *SDIdentifierForSlot(NSUInteger slot) {
    return [NSString stringWithFormat:@"com.shortcutdock.cc.slot%lu", (unsigned long)slot + 1];
}

static NSString *SDSlotShortcut(NSUInteger slot) {
    id value = SDPreference(SDSlotKey(slot));
    if ([value isKindOfClass:NSString.class] && [value length] > 0) {
        return value;
    }
    return nil;
}

static NSDictionary *SDIconEntry(NSString *name) {
    id icons = SDPreference(@"KnownShortcutIcons");
    if (![icons isKindOfClass:NSDictionary.class] || name.length == 0) {
        return nil;
    }
    id entry = icons[name];
    return [entry isKindOfClass:NSDictionary.class] ? entry : nil;
}

static NSString *SDShortcutUUID(NSString *name) {
    id identifiers = SDPreference(@"KnownShortcutIDs");
    if (![identifiers isKindOfClass:NSDictionary.class] || name.length == 0) {
        return nil;
    }
    id identifier = identifiers[name];
    return [identifier isKindOfClass:NSString.class] ? identifier : nil;
}

#pragma mark - Icon

static UIImage *SDSlotIcon(NSUInteger slot) {
    NSString *name = SDSlotShortcut(slot);
    NSDictionary *entry = SDIconEntry(name);
    long long glyph = [entry[@"glyph"] longLongValue];
    long long background = [entry[@"bg"] longLongValue];
    if (glyph <= 0) {
        return nil;
    }
    dlopen("/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit", RTLD_LAZY);
    @try {
        Class iconClass = NSClassFromString(@"WFWorkflowIcon");
        Class drawerClass = NSClassFromString(@"WFWorkflowIconDrawer");
        if (iconClass == Nil || drawerClass == Nil) {
            return nil;
        }
        id wfIcon = ((id(*)(id, SEL, long long, unsigned short, id))objc_msgSend)(
            ((id(*)(id, SEL))objc_msgSend)(iconClass, @selector(alloc)),
            NSSelectorFromString(@"initWithBackgroundColorValue:glyphCharacter:customImageData:"),
            background, (unsigned short)glyph, nil);
        id drawer = ((id(*)(id, SEL, id))objc_msgSend)(
            ((id(*)(id, SEL))objc_msgSend)(drawerClass, @selector(alloc)),
            NSSelectorFromString(@"initWithIcon:"), wfIcon);
        SEL imageSelector = NSSelectorFromString(@"imageWithSize:scale:");
        if (drawer == nil || ![drawer respondsToSelector:imageSelector]) {
            return nil;
        }
        id rendered = ((id(*)(id, SEL, CGSize, double))objc_msgSend)(
            drawer, imageSelector, CGSizeMake(180.0, 180.0), 3.0);
        CGImageRef cgImage = NULL;
        if ([rendered respondsToSelector:@selector(CGImage)]) {
            cgImage = ((CGImageRef(*)(id, SEL))objc_msgSend)(rendered, @selector(CGImage));
        }
        if (cgImage == NULL) {
            return nil;
        }
        UIImage *image = [UIImage imageWithCGImage:cgImage scale:3.0
                                       orientation:UIImageOrientationUp];
        return [image imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    } @catch (__unused NSException *exception) {
        SDPLog("icon render failed: %{public}@", exception.reason);
    }
    return nil;
}

#pragma mark - Running

static id SDRunnerClient = nil;

static void SDRunSlot(NSUInteger slot, id context) {
    NSString *name = SDSlotShortcut(slot);
    if (name.length == 0) {
        SDPLog("slot %lu has no shortcut", (unsigned long)slot);
        return;
    }
    dlopen("/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit", RTLD_LAZY);
    NSString *identifier = SDShortcutUUID(name);
    @try {
        Class clientClass = NSClassFromString(@"WFSpringBoardWorkflowRunnerClient");
        if (clientClass != Nil && identifier.length > 0) {
            id client = ((id(*)(id, SEL, id))objc_msgSend)(
                ((id(*)(id, SEL))objc_msgSend)(clientClass, @selector(alloc)),
                NSSelectorFromString(@"initWithWorkflowIdentifier:"), identifier);
            if (client != nil) {
                SDRunnerClient = client;
                ((void(*)(id, SEL))objc_msgSend)(client, @selector(start));
                SDPLog("slot %lu ran %{public}@", (unsigned long)slot, name);
                return;
            }
        }
    } @catch (__unused NSException *exception) {
        SDPLog("run failed: %{public}@", exception.reason);
    }

    NSURLComponents *components =
        [NSURLComponents componentsWithString:@"shortcuts://run-shortcut"];
    components.queryItems = @[ [NSURLQueryItem queryItemWithName:@"name" value:name] ];
    NSURL *url = components.URL;
    if (url != nil && context != nil &&
        [context respondsToSelector:NSSelectorFromString(@"openURL:completionHandler:")]) {
        ((void(*)(id, SEL, id, id))objc_msgSend)(context,
                                                 NSSelectorFromString(@"openURL:completionHandler:"),
                                                 url, ^(BOOL ok) {
                                                 });
    }
}

#pragma mark - Tile

static char kSDSlotKey;

static void SDKVCDebug(NSString *key) {
    @try {
        CFPreferencesSetAppValue(CFSTR("KVCKey"), (__bridge CFPropertyListRef)key,
                                 CFSTR(SD_DOMAIN));
        CFPreferencesAppSynchronize(CFSTR(SD_DOMAIN));
    } @catch (__unused NSException *exception) {
    }
}

// Control Center sets properties on the module by KVC; a run-time class has no
// declared accessors for them, and an unknown key would abort SpringBoard.
static void SDTileSetValue(id self, SEL command, id value, NSString *key) {
    @try {
        struct objc_super superInfo = { self, class_getSuperclass(object_getClass(self)) };
        ((void (*)(struct objc_super *, SEL, id, id))objc_msgSendSuper)(&superInfo, command,
                                                                       value, key);
    } @catch (NSException *exception) {
        SDKVCDebug(key);
    }
}

static id SDTileValue(id self, SEL command, NSString *key) {
    @try {
        struct objc_super superInfo = { self, class_getSuperclass(object_getClass(self)) };
        return ((id(*)(struct objc_super *, SEL, id))objc_msgSendSuper)(&superInfo, command, key);
    } @catch (NSException *exception) {
        SDKVCDebug(key);
        return nil;
    }
}

static void SDTileSetUndefined(id self, SEL command, id value, NSString *key) {
    SDKVCDebug(key);
}

static id SDTileValueUndefined(id self, SEL command, NSString *key) {
    SDKVCDebug(key);
    return nil;
}

static id SDTileModuleContext(id self, SEL command) {
    struct objc_super superInfo = { self, class_getSuperclass(object_getClass(self)) };
    return ((id(*)(struct objc_super *, SEL))objc_msgSendSuper)(&superInfo, command);
}

static id SDTileContentForContext(id self, SEL command, id context) {
    return nil;
}

static BOOL SDTileIsSelected(id self, SEL command) {
    return NO;
}

static void SDTileSetSelected(id self, SEL command, BOOL selected) {
    NSUInteger slot = (NSUInteger)[objc_getAssociatedObject(self, &kSDSlotKey) integerValue];
    SDRunSlot(slot, [self valueForKey:@"moduleContext"]);
}

static void SDTileSetContext(id self, SEL command, id context) {
    if (context != nil) {
        [self setValue:context forKey:@"moduleContext"];
    }
}

static UIImage *SDTileIconGlyph(id self, SEL command) {
    NSUInteger slot = (NSUInteger)[objc_getAssociatedObject(self, &kSDSlotKey) integerValue];
    UIImage *icon = SDSlotIcon(slot);
    if (icon != nil) {
        return icon;
    }
    return [UIImage systemImageNamed:@"bolt.fill"];
}

static Class SDTileClass(void) {
    static Class cls = Nil;
    if (cls != Nil) {
        return cls;
    }
    Class base = NSClassFromString(@"CCUIToggleModule");
    if (base == Nil) {
        return Nil;
    }
    cls = objc_allocateClassPair(base, "SDProviderTile", 0);
    if (cls == Nil) {
        return Nil;
    }
    class_addMethod(cls, @selector(isSelected), (IMP)SDTileIsSelected, "B@:");
    class_addMethod(cls, @selector(setSelected:), (IMP)SDTileSetSelected, "v@:B");
    class_addMethod(cls, @selector(iconGlyph), (IMP)SDTileIconGlyph, "@@:");
    class_addMethod(cls, @selector(setContentModuleContext:), (IMP)SDTileSetContext, "v@:@");
    class_addMethod(cls, @selector(setValue:forKey:), (IMP)SDTileSetValue, "v@:@@");
    class_addMethod(cls, @selector(valueForKey:), (IMP)SDTileValue, "@@:@");
    class_addMethod(cls, @selector(setValue:forUndefinedKey:), (IMP)SDTileSetUndefined, "v@:@@");
    class_addMethod(cls, @selector(valueForUndefinedKey:), (IMP)SDTileValueUndefined, "@@:@");
    class_addMethod(cls, @selector(contentModuleContext), (IMP)SDTileModuleContext, "@@:");
    class_addMethod(cls, @selector(contentViewControllerForContext:), (IMP)SDTileContentForContext, "@@:@");
    objc_registerClassPair(cls);
    return cls;
}

#pragma mark - Picker (per slot)

__attribute__((weak_import))
@interface PSListController : UIViewController
- (NSArray *)specifiers;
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
- (void)setProperty:(id)property forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
@end

@interface SDProviderPicker : PSListController
- (instancetype)initForSlot:(NSUInteger)slot;
@end

@implementation SDProviderPicker {
    NSUInteger _slot;
}

- (instancetype)initForSlot:(NSUInteger)slot {
    self = [super init];
    if (self) {
        _slot = slot;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = SDSlotName(_slot);
    NSMutableArray *rows = [[self specifiers] mutableCopy];
    SEL setter = NSSelectorFromString(@"setSpecifiers:");
    if ([self respondsToSelector:setter]) {
        ((void(*)(id, SEL, id))objc_msgSend)(self, setter, rows);
    } else {
        [self setValue:rows forKey:@"_specifiers"];
    }
}

- (NSArray *)specifiers {
    NSMutableArray *rows = [NSMutableArray array];
    if (NSClassFromString(@"PSSpecifier") == Nil) {
        return rows;
    }
    NSString *current = SDSlotShortcut(_slot);
    id known = SDPreference(@"KnownShortcuts");
    for (NSString *name in ([known isKindOfClass:NSArray.class] ? known : @[])) {
        NSString *title = [name isEqualToString:current]
                              ? [NSString stringWithFormat:@"✓ %@", name]
                              : name;
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:title
                                                          target:self
                                                             set:NULL
                                                             get:NULL
                                                          detail:Nil
                                                            cell:13
                                                            edit:Nil];
        [row setProperty:name forKey:@"value"];
        [row setProperty:name forKey:@"id"];
        [rows addObject:row];
    }
    return rows;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    NSArray *rows = [self specifiers];
    if ((NSUInteger)indexPath.row >= rows.count) {
        return;
    }
    NSString *name = [rows[(NSUInteger)indexPath.row] propertyForKey:@"value"];
    if (name.length == 0) {
        return;
    }
    CFPreferencesSetAppValue((__bridge CFStringRef)SDSlotKey(_slot),
                             (__bridge CFPropertyListRef)name, CFSTR(SD_DOMAIN));
    CFPreferencesAppSynchronize(CFSTR(SD_DOMAIN));
    notify_post(SD_CHANGED_NOTIFICATION);
    notify_post("com.opa334.ccsupport/ReloadProviders");
    [tableView reloadData];
}

@end

#pragma mark - Provider

@interface ShortcutProvider : NSObject <CCSModuleProvider>
@end

@implementation ShortcutProvider

+ (void)load {
    SDPLog("provider loaded in %{public}@", NSProcessInfo.processInfo.processName);
}

- (NSUInteger)numberOfProvidedModules {
    return SD_SLOT_COUNT;
}

- (NSString *)identifierForModuleAtIndex:(NSUInteger)index {
    return SDIdentifierForSlot(index);
}

- (NSString *)displayNameForModuleIdentifier:(NSString *)identifier {
    return SDSlotName(SDSlotForIdentifier(identifier));
}

- (id)moduleInstanceForModuleIdentifier:(NSString *)identifier {
    NSUInteger slot = SDSlotForIdentifier(identifier);
    Class tileClass = SDTileClass();
    if (tileClass == Nil) {
        SDPLog("CCUIToggleModule unavailable; no tile for %{public}@", identifier);
        return nil;
    }
    id tile = ((id(*)(id, SEL))objc_msgSend)(tileClass, @selector(alloc));
    tile = ((id(*)(id, SEL))objc_msgSend)(tile, @selector(init));
    objc_setAssociatedObject(tile, &kSDSlotKey, @(slot), OBJC_ASSOCIATION_RETAIN);
    return tile;
}

- (BOOL)providesListControllerForModuleIdentifier:(NSString *)identifier {
    return YES;
}

- (id)listControllerForModuleIdentifier:(NSString *)identifier {
    if (NSClassFromString(@"PSSpecifier") == Nil) {
        return nil;
    }
    return [[SDProviderPicker alloc] initForSlot:SDSlotForIdentifier(identifier)];
}

- (UIImage *)settingsIconForModuleIdentifier:(NSString *)identifier {
    return SDSlotIcon(SDSlotForIdentifier(identifier)) ?: [UIImage systemImageNamed:@"bolt.fill"];
}

@end
