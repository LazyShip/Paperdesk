#import <AppKit/AppKit.h>
#import "location.h"
#import <errno.h>
#import <fcntl.h>
#import <libproc.h>
#import <limits.h>
#import <signal.h>
#import <sqlite3.h>
#import <sys/event.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

static NSString *const BundleIdentifier = @"local.paperdesk.app";

static NSURL *PathURL(const char *argument) {
    NSString *path = [NSString stringWithUTF8String:argument];
    if (![path hasPrefix:@"/"]) return nil;
    return [NSURL fileURLWithPath:path.stringByStandardizingPath isDirectory:YES];
}

static NSURL *DefaultDataURL(void) {
#ifdef PAPERDESK_UNINSTALL_TEST
    NSString *root = NSProcessInfo.processInfo.environment[@"PAPERDESK_TEST_UNINSTALL_ROOT"];
    if (![root hasPrefix:@"/"]) return nil;
    return [[NSURL fileURLWithPath:root isDirectory:YES] URLByAppendingPathComponent:@"Paperdesk" isDirectory:YES];
#else
    return [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Paperdesk"] isDirectory:YES];
#endif
}

static BOOL DirectoryInfo(NSURL *url, BOOL *exists) {
    struct stat attributes;
    if (lstat(url.fileSystemRepresentation, &attributes) == -1) {
        *exists = NO;
        return errno == ENOENT;
    }
    *exists = YES;
    return S_ISDIR(attributes.st_mode);
}

static BOOL ProcessExited(pid_t pid) {
    return kill(pid, 0) == -1 && errno == ESRCH;
}

static BOOL WaitForApp(pid_t pid, NSURL *app) {
    if (ProcessExited(pid)) return YES;
    char value[PROC_PIDPATHINFO_MAXSIZE];
    int result = proc_pidpath(pid, value, sizeof(value));
    if (result <= 0) return ProcessExited(pid);
    NSURL *expected = [app URLByAppendingPathComponent:@"Contents/MacOS/Paperdesk"];
    if (![PathURL(value).URLByResolvingSymlinksInPath.path isEqualToString:expected.URLByResolvingSymlinksInPath.path]) return NO;

    int events = kqueue();
    if (events == -1) return NO;
    struct kevent watch, event;
    EV_SET(&watch, (uintptr_t)pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    struct timespec timeout = {.tv_sec=25};
    result = kevent(events, &watch, 1, &event, 1, &timeout);
    close(events);
    return (result == 1 && !(event.flags & EV_ERROR) && (event.fflags & NOTE_EXIT)) || ProcessExited(pid);
}

static int LockData(NSURL *data, BOOL *exists) {
    if (!DirectoryInfo(data, exists)) return -2;
    if (!*exists) return -1;
    int directory = open(data.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (directory < 0) return -2;
    int lock = openat(directory, "server.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    close(directory);
    if (lock < 0) return -2;
    struct stat attributes;
    if (fstat(lock, &attributes) != 0 || !S_ISREG(attributes.st_mode) || flock(lock, LOCK_EX | LOCK_NB) != 0) {
        close(lock);
        return -2;
    }
    return lock;
}

static NSURL *Recycle(NSURL *item, BOOL application) {
#ifdef PAPERDESK_UNINSTALL_TEST
    NSString *failure = NSProcessInfo.processInfo.environment[@"PAPERDESK_TEST_UNINSTALL_FAIL"];
    if ((application && [failure isEqualToString:@"app"]) ||
        (!application && [@[@"data", @"data-and-restore"] containsObject:failure ?: @""])) return nil;
    NSURL *trash = [DefaultDataURL().URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Trash" isDirectory:YES];
    NSURL *destination = [trash URLByAppendingPathComponent:item.lastPathComponent isDirectory:YES];
    if ([NSFileManager.defaultManager fileExistsAtPath:destination.path]) {
        destination = [trash URLByAppendingPathComponent:[NSString stringWithFormat:@"%@ %@", item.lastPathComponent, NSUUID.UUID.UUIDString]];
    }
    return [NSFileManager.defaultManager moveItemAtURL:item toURL:destination error:NULL] ? destination : nil;
#else
    NSURL *directDestination = nil;
    if ([NSFileManager.defaultManager trashItemAtURL:item resultingItemURL:&directDestination error:NULL]) {
        return directDestination;
    }
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    __block NSURL *destination = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSWorkspace.sharedWorkspace recycleURLs:@[item] completionHandler:^(NSDictionary<NSURL *, NSURL *> *items, NSError *error) {
            destination = items[item];
            dispatch_semaphore_signal(finished);
        }];
    });
    dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
    return destination;
#endif
}

static BOOL RestoreApp(NSURL *from, NSURL *app) {
#ifdef PAPERDESK_UNINSTALL_TEST
    if ([NSProcessInfo.processInfo.environment[@"PAPERDESK_TEST_UNINSTALL_FAIL"] isEqualToString:@"data-and-restore"]) return NO;
#endif
    return [NSFileManager.defaultManager moveItemAtURL:from toURL:app error:NULL];
}

static NSURL *UserLibraryURL(void) {
#ifdef PAPERDESK_UNINSTALL_TEST
    return [DefaultDataURL().URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Library" isDirectory:YES];
#else
    return [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library"] isDirectory:YES];
#endif
}

static BOOL RemoveUserSettings(void) {
    NSURL *library = UserLibraryURL();
    BOOL exists = NO;
    if (!DirectoryInfo(library, &exists)) return NO;
    if (!exists) return YES;

    NSURL *preferences = [library URLByAppendingPathComponent:@"Preferences" isDirectory:YES];
    BOOL safePreferences = DirectoryInfo(preferences, &exists);
    BOOL complete = safePreferences;
#ifndef PAPERDESK_UNINSTALL_TEST
    if (safePreferences) {
        CFStringRef domain = (__bridge CFStringRef)BundleIdentifier;
        const CFStringRef hosts[] = { kCFPreferencesAnyHost, kCFPreferencesCurrentHost };
        for (NSUInteger index = 0; index < sizeof(hosts) / sizeof(hosts[0]); index++) {
            CFStringRef host = hosts[index];
            CFArrayRef keys = CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, host);
            if (keys) {
                if (CFArrayGetCount(keys)) {
                    CFPreferencesSetMultiple(NULL, keys, domain, kCFPreferencesCurrentUser, host);
                    if (!CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, host)) complete = NO;
                }
                CFRelease(keys);
            }
        }
    }
#endif

    NSDictionary<NSString *, NSArray<NSString *> *> *owned = @{
        @"Preferences": @[[BundleIdentifier stringByAppendingPathExtension:@"plist"]],
        @"Caches": @[BundleIdentifier],
        @"Saved Application State": @[[BundleIdentifier stringByAppendingPathExtension:@"savedState"]],
        @"HTTPStorages": @[BundleIdentifier, [BundleIdentifier stringByAppendingPathExtension:@"binarycookies"]],
        @"WebKit": @[BundleIdentifier],
    };
    for (NSString *category in owned) {
        NSURL *parent = [library URLByAppendingPathComponent:category isDirectory:YES];
        if (!DirectoryInfo(parent, &exists)) { complete = NO; continue; }
        if (!exists) continue;
        for (NSString *name in owned[category]) {
            NSURL *item = [parent URLByAppendingPathComponent:name];
            struct stat attributes;
            if (lstat(item.fileSystemRepresentation, &attributes) != 0) {
                if (errno != ENOENT) complete = NO;
                continue;
            }
            if (S_ISLNK(attributes.st_mode)) {
                if (unlink(item.fileSystemRepresentation) != 0) complete = NO;
            } else if (![NSFileManager.defaultManager removeItemAtURL:item error:NULL]) {
                complete = NO;
            }
        }
    }
    return complete;
}

static BOOL RemoveDataFile(int directory, const char *name) {
    return unlinkat(directory, name, 0) == 0 || errno == ENOENT;
}

static BOOL RemoveEmptyLibrary(int directory, NSURL *data, BOOL *removed) {
    *removed = NO;
    const char *files[] = {"library.sqlite3-wal", "library.sqlite3-shm", "library.sqlite3-journal", "library.sqlite3"};
    struct stat attributes;
    BOOL hasDatabase = NO;
    BOOL hasRecoveryData = NO;
    for (NSUInteger index = 0; index < sizeof(files) / sizeof(files[0]); index++) {
        if (fstatat(directory, files[index], &attributes, AT_SYMLINK_NOFOLLOW) != 0) {
            if (errno == ENOENT) continue;
            return YES;
        }
        if (!S_ISREG(attributes.st_mode)) return YES;
        if (index == 3) hasDatabase = YES;
        if ((index == 0 || index == 2) && attributes.st_size > 0) hasRecoveryData = YES;
    }

    if (hasDatabase) {
        NSURL *path = [data URLByAppendingPathComponent:@"library.sqlite3" isDirectory:NO];
        sqlite3 *db = NULL;
        int status = sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, NULL);
        BOOL empty = NO;
        BOOL ready = YES;
        if (status == SQLITE_OK) {
            sqlite3_stmt *query = NULL;
            status = sqlite3_prepare_v2(db,
                "SELECT NOT EXISTS(SELECT 1 FROM papers) AND NOT EXISTS(SELECT 1 FROM chunks) "
                "AND NOT EXISTS(SELECT 1 FROM sqlite_master WHERE type IN ('table', 'view', 'trigger') "
                "AND name NOT IN ('papers', 'chunks', 'paper_id_sequence', 'sqlite_sequence', 'sqlite_stat1', 'sqlite_stat4'))",
                -1, &query, NULL);
            empty = status == SQLITE_OK && sqlite3_step(query) == SQLITE_ROW && sqlite3_column_int(query, 0) == 1;
            sqlite3_finalize(query);
            if (empty) ready = sqlite3_wal_checkpoint_v2(db, NULL, SQLITE_CHECKPOINT_TRUNCATE, NULL, NULL) == SQLITE_OK;
        }
        if (db && sqlite3_close(db) != SQLITE_OK) ready = NO;
        if (!empty) return YES;
        if (!ready) return NO;
    } else if (hasRecoveryData) {
        return YES;
    }

    for (NSUInteger index = 0; index < sizeof(files) / sizeof(files[0]); index++) {
        if (!RemoveDataFile(directory, files[index])) return NO;
    }
    *removed = YES;
    return YES;
}

static NSString *ResetLocalSettings(NSURL *app, NSURL *data, pid_t pid) {
    if (!WaitForApp(pid, app)) return @"阅档尚未退出。请关闭其他阅档窗口后重试。";
    BOOL exists = NO;
    int lock = LockData(data, &exists);
    if (lock == -2) return @"资料目录无法安全清理，或仍有阅档进程在使用它。请关闭其他阅档实例后重试。";
    int directory = -1;
    @try {
        BOOL complete = YES;
        BOOL removedLibrary = NO;
        if (exists) {
            directory = open(data.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (directory < 0) return @"无法打开阅档资料目录。请检查权限后重试。";
            for (NSString *name in @[@"translation.json", @"password.txt", @"server.log"]) {
                if (!RemoveDataFile(directory, name.fileSystemRepresentation)) complete = NO;
            }
            NSURL *folder = PDLibraryFolder(data, NULL);
            BOOL custom = folder && ![folder.path isEqualToString:PDCanonicalFolder(data).path];
            if (custom) {
                int external = open(folder.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
                if (external >= 0) {
                    struct stat info;
                    if (fstatat(external, "library.sqlite3", &info, AT_SYMLINK_NOFOLLOW) == 0 &&
                        !RemoveEmptyLibrary(external, folder, &removedLibrary)) complete = NO;
                    close(external);
                }
                if (removedLibrary && !RemoveDataFile(directory, "library-location")) complete = NO;
            } else if (folder && !RemoveEmptyLibrary(directory, data, &removedLibrary)) complete = NO;
        }
        if (!RemoveUserSettings()) complete = NO;
        if (removedLibrary && complete) {
            if (!RemoveDataFile(directory, "server.lock")) complete = NO;
            if (rmdir(data.fileSystemRepresentation) != 0 && errno != ENOTEMPTY && errno != ENOENT) complete = NO;
        }
        return complete ? nil : @"部分本机设置未能清除。请检查资料目录的权限后重试。";
    } @finally {
        if (directory >= 0) close(directory);
        if (lock >= 0) close(lock);
    }
}

static NSString *Uninstall(NSURL *app, NSURL *data, pid_t pid) {
    if (!WaitForApp(pid, app)) return @"阅档尚未退出。请关闭阅档后重试。";
    BOOL exists = NO;
    if (!DirectoryInfo(app, &exists) || !exists) return @"找不到要卸载的阅档。";
    int lock = LockData(data, &exists);
    if (lock == -2) return @"资料目录无法安全移除，或有阅档进程正在使用它。App 和资料已保留。";
    @try {
        NSURL *folder = exists ? PDLibraryFolder(data, NULL) : nil;
        if (exists && !folder) return @"无法读取文献库位置，请检查后再卸载。";
        NSURL *external = nil;
        if (folder && ![folder.path isEqualToString:PDCanonicalFolder(data).path]) {
            external = [folder URLByAppendingPathComponent:@"library.sqlite3"];
            if (!PDPrepareLibraryFile(external, NULL)) return @"无法访问所选文件夹中的文献库，请连接磁盘后再卸载。";
        }
        NSURL *trashedApp = Recycle(app, YES);
        if (!trashedApp) return @"无法把阅档移到废纸篓。本机文献库仍在原位。";
        NSURL *trashedLibrary = external ? Recycle(external, NO) : nil;
        if (external && !trashedLibrary) {
            RestoreApp(trashedApp, app);
            return @"无法把自选位置的文献库移到废纸篓。";
        }
        if (exists && !Recycle(data, NO)) {
            if (trashedLibrary && ![NSFileManager.defaultManager moveItemAtURL:trashedLibrary toURL:external error:NULL]) {
                RestoreApp(trashedApp, app);
                return @"卸载未完成。请从废纸篓恢复文献库文件。";
            }
            if (RestoreApp(trashedApp, app)) return @"无法把本机文献库移到废纸篓。阅档已放回原位，资料仍在原位。";
            return @"阅档已移到废纸篓。本机文献库仍在原位，可以从废纸篓恢复阅档后重试。";
        }
#ifndef PAPERDESK_UNINSTALL_TEST
        [NSUserDefaults.standardUserDefaults removePersistentDomainForName:BundleIdentifier];
#endif
        return nil;
    } @finally {
        if (lock >= 0) close(lock);
    }
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        BOOL reset = argc == 9 && strcmp(argv[7], "--cleanup") == 0 && strcmp(argv[8], "settings") == 0;
        if ((!reset && argc != 7) || strcmp(argv[1], "--app") != 0 || strcmp(argv[3], "--data") != 0 || strcmp(argv[5], "--pid") != 0) return 2;
        errno = 0;
        char *end = NULL;
        long parent = strtol(argv[6], &end, 10);
        if (errno || end == argv[6] || *end || parent < 2 || parent > INT_MAX || parent == getpid()) return 2;

        NSURL *app = PathURL(argv[2]);
        NSURL *data = PathURL(argv[4]);
        NSURL *own = NSProcessInfo.processInfo.arguments.firstObject ?
            PathURL(NSProcessInfo.processInfo.arguments.firstObject.fileSystemRepresentation).URLByResolvingSymlinksInPath : nil;
        NSURL *bundle = own.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
        NSURL *resources = [bundle URLByAppendingPathComponent:@"Contents/Resources/uninstall"];
        if (![data.path isEqualToString:DefaultDataURL().path] || ![app.URLByResolvingSymlinksInPath.path isEqualToString:bundle.path]
            || ![own.path isEqualToString:resources.path] || ![app.pathExtension.lowercaseString isEqualToString:@"app"]
            || ![[NSBundle bundleWithURL:bundle].bundleIdentifier isEqualToString:BundleIdentifier]) return 2;
        app = bundle;
#ifdef PAPERDESK_UNINSTALL_TEST
        if (![app.path isEqualToString:[DefaultDataURL().URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Paperdesk.app"].path]) return 2;
        NSString *failure = reset ? ResetLocalSettings(app, data, (pid_t)parent) : Uninstall(app, data, (pid_t)parent);
        if (failure) fprintf(stderr, "%s\n", failure.UTF8String);
        return failure ? 1 : 0;
#else
        NSApplication *application = NSApplication.sharedApplication;
        [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                NSString *failure = reset ? ResetLocalSettings(app, data, (pid_t)parent) : Uninstall(app, data, (pid_t)parent);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (failure) {
                        [application activateIgnoringOtherApps:YES];
                        NSAlert *alert = [NSAlert new];
                        alert.alertStyle = NSAlertStyleWarning;
                        alert.messageText = reset ? @"设置清理未完成" : @"卸载未完成";
                        alert.informativeText = failure;
                        [alert addButtonWithTitle:@"好"];
                        [alert runModal];
                    }
                    exit(failure ? 1 : 0);
                });
            }
        });
        [application run];
        return 1;
#endif
    }
}
