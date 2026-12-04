#import "location.h"
#import <sqlite3.h>
#import <sys/stat.h>
#import <stdio.h>
#import <unistd.h>

static BOOL LocationError(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"Paperdesk.Location" code:1
        userInfo:@{NSLocalizedDescriptionKey:message}];
    return NO;
}

static NSURL *LocationFile(NSURL *settings) {
    return [settings URLByAppendingPathComponent:@"library-location"];
}

NSURL *PDCanonicalFolder(NSURL *folder) {
    char path[PATH_MAX];
    if (!realpath(folder.fileSystemRepresentation, path)) return folder;
    return [NSURL fileURLWithFileSystemRepresentation:path isDirectory:YES relativeToURL:nil];
}

NSURL *PDLibraryFolder(NSURL *settings, NSError **error) {
    NSURL *file = LocationFile(settings);
    struct stat info;
    if (lstat(file.fileSystemRepresentation, &info) && errno == ENOENT) return PDCanonicalFolder(settings);
    NSString *path = [NSString stringWithContentsOfURL:file encoding:NSUTF8StringEncoding error:error];
    if (!path) return nil;
    if (!path.isAbsolutePath) {
        LocationError(error, @"无法读取文献库保存位置。");
        return nil;
    }
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

static BOOL CheckDatabase(NSURL *file, const char *pragma, NSString *expected, BOOL readOnly) {
    sqlite3 *db = NULL;
    int mode = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE;
    BOOL success = NO;
    if (sqlite3_open_v2(file.fileSystemRepresentation, &db, mode | SQLITE_OPEN_NOFOLLOW, NULL) == SQLITE_OK) {
        sqlite3_busy_timeout(db, 5000);
        sqlite3_stmt *statement = NULL;
        if (sqlite3_prepare_v2(db, pragma, -1, &statement, NULL) == SQLITE_OK &&
            sqlite3_step(statement) == SQLITE_ROW) {
            const unsigned char *value = sqlite3_column_text(statement, 0);
            success = value && [expected isEqualToString:[NSString stringWithUTF8String:(const char *)value]]
                && sqlite3_step(statement) == SQLITE_DONE;
        }
        sqlite3_finalize(statement);
    }
    sqlite3_close(db);
    return success;
}

BOOL PDPrepareLibraryFile(NSURL *database, NSError **error) {
    if (CheckDatabase(database, "PRAGMA journal_mode=DELETE", @"delete", NO)) return YES;
    return LocationError(error, @"无法读取原文献库，或文献仍被占用。请连接原磁盘并重试。");
}

// Called before workers and the HTTP listener start, under the server's exclusive lock.
BOOL PDMoveLibrary(NSURL *settings, NSURL *folder, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *old = PDLibraryFolder(settings, error);
    if (!old) return NO;
    folder = PDCanonicalFolder(folder);
    if ([folder.path isEqualToString:old.path]) return YES;
    NSURL *source = [old URLByAppendingPathComponent:@"library.sqlite3"];
    NSURL *target = [folder URLByAppendingPathComponent:@"library.sqlite3"];
    for (NSString *suffix in @[@"", @"-wal", @"-shm", @"-journal"]) {
        NSString *name = [target.path stringByAppendingString:suffix];
        struct stat info;
        if (!lstat(name.fileSystemRepresentation, &info))
            return LocationError(error, @"所选文件夹已有文献库文件。请选择其他文件夹。");
        if (errno != ENOENT) return LocationError(error, @"无法访问所选文件夹。请检查磁盘和文件夹权限。");
    }
    if (!PDPrepareLibraryFile(source, error)) return NO;
    // Some SQLite builds retain the shared-memory index after leaving WAL mode.
    // It is disposable once the journal-mode change has completed and the handle is closed.
    NSString *index = [source.path stringByAppendingString:@"-shm"];
    if (unlink(index.fileSystemRepresentation) && errno != ENOENT)
        return LocationError(error, @"无法清理原位置的文献库索引，请检查文件夹权限。");
    NSURL *temp = [folder URLByAppendingPathComponent:[@".paperdesk-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    if (![fm copyItemAtURL:source toURL:temp error:error]) return NO;
    @try {
        if (!CheckDatabase(temp, "PRAGMA integrity_check", @"ok", YES))
            return LocationError(error, @"新位置的文献库未通过完整性检查。");
        if (renamex_np(temp.fileSystemRepresentation, target.fileSystemRepresentation, RENAME_EXCL))
            return LocationError(error, @"无法在所选文件夹保存文献库。");
        BOOL useDefault = [folder.path isEqualToString:PDCanonicalFolder(settings).path];
        BOOL committed = useDefault ? [fm removeItemAtURL:LocationFile(settings) error:error] :
            [folder.path writeToURL:LocationFile(settings) atomically:YES encoding:NSUTF8StringEncoding error:error];
        if (!committed) {
            [fm removeItemAtURL:target error:NULL];
            return NO;
        }
        if (![fm removeItemAtURL:source error:NULL])
            return LocationError(error, @"已切换到新位置，但旧位置的副本未能移除。");
        return YES;
    } @finally {
        [fm removeItemAtURL:temp error:NULL];
    }
}
