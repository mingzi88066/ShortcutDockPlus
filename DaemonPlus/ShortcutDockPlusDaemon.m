#import <Foundation/Foundation.h>
#import <os/log.h>
#import <notify.h>
#import <sqlite3.h>

// Reads the Shortcuts database and writes the names into the preferences
// domain the settings page and the Control Center provider read. Runs as a
// LaunchDaemon (User: mobile) and on demand with --once.
//
// The settings process and SpringBoard may both be refused the database, so
// the scan lives here; whoever can read it writes the cache.

#ifndef SD_PACKAGE_ID
#define SD_PACKAGE_ID "com.shortcutdock.plus"
#endif
#define SD_DOMAIN SD_PACKAGE_ID
#define SD_KNOWN_KEY "KnownShortcuts"
#define SD_RESCAN_NOTIFICATION SD_PACKAGE_ID "/rescan"
#define SD_CHANGED_NOTIFICATION SD_PACKAGE_ID "/changed"

static os_log_t SDDaemonLogger(void) {
    static os_log_t logger;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ logger = os_log_create(SD_DOMAIN, "Daemon"); });
    return logger;
}
#define DLog(fmt, ...) os_log_with_type(SDDaemonLogger(), OS_LOG_TYPE_DEFAULT, fmt, ##__VA_ARGS__)

static NSArray<NSString *> *SDQuery(sqlite3 *db, NSString *sql) {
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

static NSArray<NSString *> *SDColumnNames(sqlite3 *db, NSString *table) {
    NSMutableArray<NSString *> *columns = [NSMutableArray array];
    sqlite3_stmt *statement = NULL;
    NSString *sql = [NSString stringWithFormat:@"SELECT * FROM \"%@\" LIMIT 0", table];
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &statement, NULL) != SQLITE_OK) {
        return columns;
    }
    int count = sqlite3_column_count(statement);
    for (int index = 0; index < count; index++) {
        const char *name = sqlite3_column_name(statement, index);
        if (name != NULL) {
            [columns addObject:[NSString stringWithUTF8String:name]];
        }
    }
    sqlite3_finalize(statement);
    return columns;
}

static NSArray<NSString *> *SDReadDatabase(void) {
    NSArray<NSString *> *paths = @[
        @"/var/mobile/Library/Shortcuts/Shortcuts.sqlite",
        @"/private/var/mobile/Library/Shortcuts/Shortcuts.sqlite",
    ];

    for (NSString *path in paths) {
        sqlite3 *db = NULL;
        int rc = sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL);
        if (rc != SQLITE_OK || db == NULL) {
            DLog("open %{public}@ rc=%d err=%{public}s", path, rc,
                 db ? sqlite3_errmsg(db) : "none");
            if (db != NULL) {
                sqlite3_close(db);
            }
            continue;
        }

        NSArray<NSString *> *tables =
            SDQuery(db, @"SELECT name FROM sqlite_master WHERE type = 'table'");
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
        NSMutableDictionary<NSString *, NSString *> *ids = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, NSDictionary *> *icons = [NSMutableDictionary dictionary];
        for (NSString *table in ranked) {
            NSArray<NSString *> *columns = SDColumnNames(db, table);
            if (![columns containsObject:@"ZNAME"]) {
                continue;
            }
            BOOL tombstone = [columns containsObject:@"ZTOMBSTONED"];
            NSString *filter = tombstone ? @" AND (ZTOMBSTONED IS NULL OR ZTOMBSTONED = 0)" : @"";
            if ([columns containsObject:@"ZWORKFLOWID"]) {
                NSString *pairSQL = [NSString
                    stringWithFormat:@"SELECT ZNAME, ZWORKFLOWID FROM '%@' WHERE ZNAME IS NOT NULL "
                                     @"AND LENGTH(ZNAME) > 0%@",
                                     table, filter];
                sqlite3_stmt *statement = NULL;
                if (sqlite3_prepare_v2(db, pairSQL.UTF8String, -1, &statement, NULL) == SQLITE_OK) {
                    while (sqlite3_step(statement) == SQLITE_ROW) {
                        const unsigned char *text = sqlite3_column_text(statement, 0);
                        const unsigned char *identifier = sqlite3_column_text(statement, 1);
                        if (text == NULL || identifier == NULL) {
                            continue;
                        }
                        NSString *name = [[NSString stringWithUTF8String:(const char *)text]
                            stringByTrimmingCharactersInSet:
                                NSCharacterSet.whitespaceAndNewlineCharacterSet];
                        NSString *uuid = [NSString stringWithUTF8String:(const char *)identifier];
                        if (name.length > 0 && uuid.length > 0) {
                            [names addObject:name];
                            ids[name] = uuid;
                        }
                    }
                    sqlite3_finalize(statement);
                }
                continue;
            }
            NSString *sql = [NSString
                stringWithFormat:@"SELECT DISTINCT ZNAME FROM '%@' WHERE ZNAME IS NOT NULL "
                                 @"AND LENGTH(ZNAME) > 0%@",
                                 table, filter];
            for (NSString *raw in SDQuery(db, sql)) {
                NSString *name = [raw stringByTrimmingCharactersInSet:
                                          NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (name.length > 0) {
                    [names addObject:name];
                }
            }
        }
        // Icons: ZSHORTCUT.ZICON -> ZSHORTCUTICON (glyph code point + colour).
        if ([tables containsObject:@"ZSHORTCUT"] && [tables containsObject:@"ZSHORTCUTICON"]) {
            NSString *iconSQL = @"SELECT s.ZNAME, i.ZGLYPHNUMBER, i.ZBACKGROUNDCOLORVALUE "
                                 "FROM ZSHORTCUT s JOIN ZSHORTCUTICON i ON s.ZICON = i.Z_PK "
                                 "WHERE s.ZNAME IS NOT NULL AND i.ZGLYPHNUMBER IS NOT NULL";
            sqlite3_stmt *statement = NULL;
            if (sqlite3_prepare_v2(db, iconSQL.UTF8String, -1, &statement, NULL) == SQLITE_OK) {
                while (sqlite3_step(statement) == SQLITE_ROW) {
                    const unsigned char *text = sqlite3_column_text(statement, 0);
                    if (text == NULL) {
                        continue;
                    }
                    NSString *name = [NSString stringWithUTF8String:(const char *)text];
                    long long glyph = sqlite3_column_int64(statement, 1);
                    long long background = sqlite3_column_int64(statement, 2);
                    if (name.length > 0) {
                        icons[name] = @{ @"glyph": @(glyph), @"bg": @(background) };
                    }
                }
                sqlite3_finalize(statement);
            }
        }

        sqlite3_close(db);
        BOOL hasIcons = icons.count > 0;
        if (ids.count > 0) {
            CFPreferencesSetAppValue(CFSTR("KnownShortcutIDs"),
                                     (__bridge CFPropertyListRef)ids, CFSTR(SD_DOMAIN));
            CFPreferencesAppSynchronize(CFSTR(SD_DOMAIN));
            DLog("cached %lu name->uuid pairs", (unsigned long)ids.count);
        }

        if (hasIcons) {
            CFPreferencesSetAppValue(CFSTR("KnownShortcutIcons"),
                                     (__bridge CFPropertyListRef)icons, CFSTR(SD_DOMAIN));
            CFPreferencesAppSynchronize(CFSTR(SD_DOMAIN));
            DLog("cached %lu shortcut icons", (unsigned long)icons.count);
        }

        DLog("db %{public}@ tables=%lu names=%lu", path, (unsigned long)tables.count,
             (unsigned long)names.count);
        if (names.count == 0) {
            DLog("tables: %{public}@", [tables componentsJoinedByString:@" | "]);
            for (NSString *table in tables) {
                if ([table isEqualToString:@"ZSHORTCUT"] ||
                    [table isEqualToString:@"ZLIBRARY"]) {
                    NSArray<NSString *> *columns = SDColumnNames(db, table);
                    DLog("columns %{public}@: %{public}@", table,
                         [columns componentsJoinedByString:@","]);
                }
            }
        }
        if (names.count > 0) {
            return [names.array sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
        }
    }
    return @[];
}

static void SDScanOnce(void) {
    NSArray<NSString *> *names = SDReadDatabase();
    if (names.count == 0) {
        DLog("scan found nothing; cache left as it is");
        return;
    }
    CFPreferencesSetAppValue(CFSTR(SD_KNOWN_KEY), (__bridge CFPropertyListRef)names,
                             CFSTR(SD_DOMAIN));
    CFPreferencesAppSynchronize(CFSTR(SD_DOMAIN));
    notify_post(SD_CHANGED_NOTIFICATION);
    DLog("cached %lu shortcut names", (unsigned long)names.count);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        DLog("daemon start (uid=%d argc=%d)", (int)getuid(), argc);
        SDScanOnce();

        BOOL once = NO;
        for (int index = 1; index < argc; index++) {
            if (strcmp(argv[index], "--once") == 0) {
                once = YES;
            }
        }
        if (once) {
            return 0;
        }

        int token = 0;
        notify_register_dispatch(SD_RESCAN_NOTIFICATION, &token, dispatch_get_main_queue(),
                                 ^(int tid) {
                                   DLog("rescan requested");
                                   SDScanOnce();
                                 });
        dispatch_main();
    }
    return 0;
}
