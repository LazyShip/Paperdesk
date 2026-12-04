#import "app.h"
#import "location.h"

static NSURL *activeLibraryFolder;
static BOOL customLibrary;
NSURL *PDCurrentLibraryFolder(void) { return activeLibraryFolder ?: PDLibraryFolder(PDDataDirectory(), NULL); }
#import "translation_math.h"
#import <CommonCrypto/CommonDigest.h>
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <netinet/in.h>
#import <signal.h>
#import <sys/file.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <unistd.h>

static const NSUInteger uploadLimit = 40 * 1024 * 1024;
static int serverSocket = -1;
static int lockFile = -1;
static NSData *passwordDigest;
static const NSTimeInterval sessionLifetime = 7 * 24 * 60 * 60;
static const NSTimeInterval ticketLifetime = 90;
static const NSTimeInterval attemptWindow = 60;
static const NSUInteger attemptLimit = 8;
static NSTimeInterval attemptDeadline;
static NSUInteger failedAttempts;
static NSMutableDictionary<NSString *, NSNumber *> *browserTickets;
static NSMutableDictionary<NSString *, NSDictionary *> *browserSessions;
static NSString * const errorDomain = @"Paperdesk.Server";
NSString * const PDTranslationTargetLanguage = @"简体中文";
static NSString * const PDFFormulaDisplayText = @"〔公式见原版 PDF〕";
static NSString * const cardColumns = @"id, filename, title, title_zh, doi, tags, page_count, ocr_pages, "
    "phase, error, language, created, updated, body_filter_version, retranslate_body_pending, "
    "(SELECT count(*) FROM chunks WHERE paper_id=papers.id) AS total, "
    "(SELECT count(*) FROM chunks WHERE paper_id=papers.id AND translated IS NOT NULL) AS done";
static const char *schema =
    "PRAGMA journal_mode=WAL;"
    "BEGIN IMMEDIATE;"
    "CREATE TABLE IF NOT EXISTS papers ("
    "id INTEGER PRIMARY KEY,digest TEXT UNIQUE NOT NULL,filename TEXT NOT NULL,pdf BLOB NOT NULL,"
    "title TEXT NOT NULL,author TEXT NOT NULL DEFAULT '',doi TEXT NOT NULL DEFAULT '',"
    "tags TEXT NOT NULL DEFAULT '[]',pages TEXT NOT NULL DEFAULT '[]',body TEXT NOT NULL DEFAULT '',"
    "page_count INTEGER NOT NULL DEFAULT 0,ocr_pages INTEGER NOT NULL DEFAULT 0,"
    "blank_pages TEXT NOT NULL DEFAULT '[]',manual INTEGER NOT NULL DEFAULT 0,"
    "phase TEXT NOT NULL DEFAULT 'extract_wait',error TEXT NOT NULL DEFAULT '',"
    "language TEXT NOT NULL DEFAULT '',created INTEGER NOT NULL,updated INTEGER NOT NULL,"
    "body_filter_version INTEGER NOT NULL DEFAULT 0,retranslate_body_pending INTEGER NOT NULL DEFAULT 0);"
    "CREATE INDEX IF NOT EXISTS papers_queue ON papers(phase,id);"
    "CREATE TABLE IF NOT EXISTS paper_id_sequence (singleton INTEGER PRIMARY KEY CHECK(singleton=1),last_id INTEGER NOT NULL);"
    "INSERT OR IGNORE INTO paper_id_sequence(singleton,last_id) VALUES(1,0);"
    "UPDATE paper_id_sequence SET last_id=MAX(last_id,COALESCE((SELECT MAX(id) FROM papers),0)) WHERE singleton=1;"
    "CREATE TABLE IF NOT EXISTS chunks (paper_id INTEGER NOT NULL REFERENCES papers(id) ON DELETE CASCADE,"
    "seq INTEGER NOT NULL,page INTEGER NOT NULL,source TEXT NOT NULL,translated TEXT,region TEXT NOT NULL DEFAULT '',PRIMARY KEY(paper_id,seq));"
    "UPDATE papers SET phase='extract_wait' WHERE phase='extracting';"
    "UPDATE papers SET phase='translate_wait',error='' WHERE phase='translating';";

NSError *PDProblem(NSInteger status, NSString *message) {
    return [NSError errorWithDomain:errorDomain code:status userInfo:@{NSLocalizedDescriptionKey:message}];
}

static BOOL PDFail(NSError **error, NSInteger status, NSString *message) {
    if (error) *error = PDProblem(status, message);
    return NO;
}

static NSString *PDText(id value) {
    return [value isKindOfClass:NSString.class] ? value : @"";
}

static NSString *PDTrim(NSString *value) {
    return [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSString *PDLimit(NSString *value, NSUInteger length) {
    if (value.length <= length) return value;
    NSRange last = [value rangeOfComposedCharacterSequenceAtIndex:length - 1];
    return [value substringToIndex:NSMaxRange(last) <= length ? length : last.location];
}

static BOOL PDMatches(NSString *value, NSString *pattern) {
    return value && [value rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound;
}

static NSData *PDDigest(NSString *value) {
    NSData *input = [value dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(input.bytes, (CC_LONG)input.length, digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

static BOOL PDCredentialsMatch(NSString *provided, NSData *expected) {
    if (!provided.length || !expected) return NO;
    NSData *digest = PDDigest(provided);
    const uint8_t *received = digest.bytes, *original = expected.bytes;
    unsigned difference = 0;
    for (NSUInteger i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) difference |= received[i] ^ original[i];
    return difference == 0;
}

static NSString *PDRandomToken(void) {
    uint8_t randomness[24];
    arc4random_buf(randomness, sizeof(randomness));
    NSString *base = [[NSData dataWithBytes:randomness length:sizeof(randomness)] base64EncodedStringWithOptions:0];
    return [[base stringByReplacingOccurrencesOfString:@"+" withString:@"-"] stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
}

static NSObject *PDAuthLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSObject new];
        browserTickets = [NSMutableDictionary dictionary];
        browserSessions = [NSMutableDictionary dictionary];
    });
    return lock;
}

static NSTimeInterval PDAuthNow(void) {
    return NSProcessInfo.processInfo.systemUptime;
}

NSString *PDIssueBrowserTicket(void) {
    if (serverSocket < 0) return nil;
    @synchronized (PDAuthLock()) {
        NSTimeInterval now = PDAuthNow();
        for (NSString *token in browserTickets.allKeys) {
            if (browserTickets[token].doubleValue <= now) [browserTickets removeObjectForKey:token];
        }
        if (browserTickets.count >= 32) {
            NSString *oldest = [browserTickets keysSortedByValueUsingSelector:@selector(compare:)].firstObject;
            [browserTickets removeObjectForKey:oldest];
        }
        NSString *token = PDRandomToken();
        browserTickets[token] = @(now + ticketLifetime);
        return token;
    }
}

NSURL *PDDataDirectory(void) {
    const char *custom = getenv("PAPERDESK_DATA");
    NSString *path = custom && *custom ? [[NSString stringWithUTF8String:custom] stringByExpandingTildeInPath]
                                        : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Paperdesk"];
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

NSURL *PDResourceDirectory(void) {
    const char *custom = getenv("PAPERDESK_RESOURCES");
    return custom && *custom ? [NSURL fileURLWithPath:[NSString stringWithUTF8String:custom] isDirectory:YES]
                             : NSBundle.mainBundle.resourceURL;
}

int64_t PDNow(void) {
    return (int64_t)NSDate.date.timeIntervalSince1970;
}

static void PDLogDB(sqlite3 *db, NSError **error) {
    NSLog(@"Paperdesk SQLite: %s", db ? sqlite3_errmsg(db) : "unavailable");
    PDFail(error, 500, @"文献库暂时无法读取或写入。");
}

sqlite3 *PDOpenDatabase(NSError **error) {
    sqlite3 *db = NULL;
    NSURL *url = [PDCurrentLibraryFolder() URLByAppendingPathComponent:@"library.sqlite3"];
    if (!url || sqlite3_open_v2(url.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | (customLibrary ? 0 : SQLITE_OPEN_CREATE), NULL) != SQLITE_OK) {
        PDLogDB(db, error);
        sqlite3_close(db);
        return NULL;
    }
    sqlite3_busy_timeout(db, 15000);
    sqlite3_exec(db, "PRAGMA foreign_keys=ON", NULL, NULL, NULL);
    return db;
}

static sqlite3_stmt *PDStatement(sqlite3 *db, NSString *sql, NSArray *values, NSError **error) {
    sqlite3_stmt *statement = NULL;
    int result = sqlite3_prepare_v2(db, sql.UTF8String, -1, &statement, NULL);
    if (result == SQLITE_OK) {
        for (NSUInteger index = 0; index < values.count && result == SQLITE_OK; index++) {
            id item = values[index];
            int parameter = (int)index + 1;
            if ([item isKindOfClass:NSNumber.class]) result = sqlite3_bind_int64(statement, parameter, [item longLongValue]);
            else if ([item isKindOfClass:NSData.class]) result = sqlite3_bind_blob64(statement, parameter, [item bytes], [item length], SQLITE_TRANSIENT);
            else if (item == NSNull.null) result = sqlite3_bind_null(statement, parameter);
            else {
                NSString *string = PDText(item);
                result = sqlite3_bind_text(statement, parameter, string.UTF8String, (int)[string lengthOfBytesUsingEncoding:NSUTF8StringEncoding], SQLITE_TRANSIENT);
            }
        }
    }
    if (result != SQLITE_OK) {
        PDLogDB(db, error);
        sqlite3_finalize(statement);
        return NULL;
    }
    return statement;
}

BOOL PDExecute(sqlite3 *db, NSString *sql, NSArray *values, NSError **error) {
    sqlite3_stmt *statement = PDStatement(db, sql, values, error);
    if (!statement) return NO;
    int result;
    while ((result = sqlite3_step(statement)) == SQLITE_ROW) {}
    if (result != SQLITE_DONE) PDLogDB(db, error);
    sqlite3_finalize(statement);
    return result == SQLITE_DONE;
}

NSArray<NSDictionary *> *PDQuery(sqlite3 *db, NSString *sql, NSArray *values, NSError **error) {
    sqlite3_stmt *statement = PDStatement(db, sql, values, error);
    if (!statement) return nil;
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    int columns = sqlite3_column_count(statement), result;
    while ((result = sqlite3_step(statement)) == SQLITE_ROW) {
        NSMutableDictionary *row = [NSMutableDictionary dictionaryWithCapacity:(NSUInteger)columns];
        for (int index = 0; index < columns; index++) {
            NSString *key = @(sqlite3_column_name(statement, index));
            id value = NSNull.null;
            switch (sqlite3_column_type(statement, index)) {
                case SQLITE_INTEGER: value = @(sqlite3_column_int64(statement, index)); break;
                case SQLITE_FLOAT: value = @(sqlite3_column_double(statement, index)); break;
                case SQLITE_TEXT:
                    value = [[NSString alloc] initWithBytes:sqlite3_column_text(statement, index)
                                                     length:(NSUInteger)sqlite3_column_bytes(statement, index)
                                                   encoding:NSUTF8StringEncoding] ?: @"";
                    break;
                case SQLITE_BLOB:
                    value = [NSData dataWithBytes:sqlite3_column_blob(statement, index)
                                          length:(NSUInteger)sqlite3_column_bytes(statement, index)];
                    break;
            }
            row[key] = value;
        }
        [rows addObject:row];
    }
    if (result != SQLITE_DONE) PDLogDB(db, error);
    sqlite3_finalize(statement);
    return result == SQLITE_DONE ? rows : nil;
}

static id PDJSONValue(NSString *text, id fallback) {
    if (!text.length) return fallback;
    return [NSJSONSerialization JSONObjectWithData:[text dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL] ?: fallback;
}

static NSString *PDJSONString(id value) {
    return [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:value options:0 error:NULL] encoding:NSUTF8StringEncoding];
}

NSObject *PDTranslationSettingsLock(void) {
    static dispatch_once_t once;
    static NSObject *lock;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

NSDictionary *PDTranslationSettings(NSError **error) {
    NSURL *url = [PDDataDirectory() URLByAppendingPathComponent:@"translation.json"];
    NSData *data = [NSData dataWithContentsOfURL:url];
    id raw = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    if (![raw isKindOfClass:NSDictionary.class] || ![raw[@"enabled"] isKindOfClass:NSNumber.class]
        || CFGetTypeID((__bridge CFTypeRef)raw[@"enabled"]) != CFBooleanGetTypeID()) {
        PDFail(error, 400, @"无法读取翻译配置，请检查服务器设置。");
        return nil;
    }
    if (![raw[@"enabled"] boolValue]) return @{ @"enabled": @NO, @"auto_translate": @NO };
    NSString *base = PDTrim(PDText(raw[@"base_url"]));
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    NSURLComponents *urlParts = [NSURLComponents componentsWithString:base];
    NSString *host = urlParts.host.lowercaseString;
    NSString *scheme = urlParts.scheme.lowercaseString;
    BOOL local = [@[@"127.0.0.1", @"localhost", @"::1", @"[::1]"] containsObject:host ?: @""];
    NSString *key = PDTrim(PDText(raw[@"api_key"]));
    NSString *model = PDTrim(PDText(raw[@"model"]));
    id extra = raw[@"extra_body"] ?: @{};
    if (!host.length || !urlParts.URL || urlParts.user || urlParts.password || urlParts.query || urlParts.fragment
        || !([scheme isEqualToString:@"https"] || ([scheme isEqualToString:@"http"] && local))
        || !model.length
        || ![extra isKindOfClass:NSDictionary.class] || ([raw objectForKey:@"auto_translate"] && ![raw[@"auto_translate"] isKindOfClass:NSNumber.class])
        || ([key length] && !PDMatches(key, @"^[!-~]+$"))) {
        PDFail(error, 400, @"翻译配置有误，请检查 API 地址和模型。");
        return nil;
    }
    if (!local && !key.length) {
        PDFail(error, 400, @"请在翻译设置中填写 API 密钥。");
        return nil;
    }
    for (NSString *protected in @[@"model", @"messages", @"stream", @"max_tokens"]) {
        if (extra[protected]) {
            PDFail(error, 400, @"翻译配置中的附加参数覆盖了内置请求参数。");
            return nil;
        }
    }
    return @{ @"enabled": @YES, @"auto_translate": raw[@"auto_translate"] ?: @YES, @"base_url": base,
              @"api_key": key, @"model": model, @"target_language": PDTranslationTargetLanguage, @"extra_body": extra };
}

static NSMutableDictionary *PDCard(NSDictionary *row) {
    NSMutableDictionary *card = [row mutableCopy];
    card[@"tags"] = PDJSONValue(card[@"tags"], @[]);
    return card;
}

static NSMutableDictionary *PDGetCard(sqlite3 *db, NSNumber *paperID, NSError **error) {
    NSArray *rows = PDQuery(db, [NSString stringWithFormat:@"SELECT %@ FROM papers WHERE id=?", cardColumns], @[paperID], error);
    if (!rows) return nil;
    if (!rows.count) {
        PDFail(error, 404, @"文献不存在。");
        return nil;
    }
    return PDCard(rows.firstObject);
}

static NSDictionary *PDListPapers(sqlite3 *db, NSDictionary<NSString *, NSString *> *query, NSError **error) {
    NSString *term = PDLimit(PDTrim(query[@"q"] ?: @"").lowercaseString, 160);
    NSString *tag = PDLimit(query[@"tag"] ?: @"", 60);
    NSString *offset = query[@"offset"] ?: @"0";
    if (!PDMatches(offset, @"^[0-9]{1,7}$")) {
        PDFail(error, 400, @"页码无效。");
        return nil;
    }
    NSString *sql = [NSString stringWithFormat:@"SELECT %@ FROM papers WHERE "
         "(?='' OR instr(lower(title || ' ' || title_zh || ' ' || doi || ' ' || filename || ' ' || tags),?) > 0 "
         "OR instr(lower(body),?) > 0 OR EXISTS (SELECT 1 FROM chunks "
         "WHERE paper_id=papers.id AND instr(lower(replace(translated,?,?)),?) > 0)) "
         "AND (?='' OR EXISTS (SELECT 1 FROM json_each(papers.tags) WHERE value=?)) "
         "ORDER BY created DESC,id DESC LIMIT 41 OFFSET ?", cardColumns];
    NSArray *rows = PDQuery(db, sql, @[term, term, term, PDPDFFormulaMarker, PDFFormulaDisplayText, term, tag, tag, @(offset.longLongValue)], error);
    if (!rows) return nil;
    NSArray *tagRows = PDQuery(db, @"SELECT DISTINCT json_each.value FROM papers,json_each(papers.tags) ORDER BY 1", @[], error);
    if (!tagRows) return nil;
    NSMutableArray *papers = [NSMutableArray array];
    for (NSUInteger i = 0; i < MIN(rows.count, 40); i++) [papers addObject:PDCard(rows[i])];
    return @{ @"papers": papers, @"more": @(rows.count > 40), @"tags": [tagRows valueForKey:@"value"] };
}

static NSDictionary *PDAddPaper(sqlite3 *db, NSData *pdf, NSString *name, NSError **error) {
    const unsigned char *bytes = pdf.bytes;
    if (pdf.length < 8 || memcmp(bytes, "%PDF-", 5) || bytes[5] < '0' || bytes[5] > '9' || bytes[6] != '.'
        || bytes[7] < '0' || bytes[7] > '9') {
        PDFail(error, 400, @"请选择有效的 PDF 文件。");
        return nil;
    }
    NSString *filename = [[name stringByReplacingOccurrencesOfString:@"\\" withString:@"/"] componentsSeparatedByString:@"/"].lastObject;
    filename = [[filename componentsSeparatedByCharactersInSet:NSCharacterSet.controlCharacterSet] componentsJoinedByString:@""];
    filename = PDTrim(filename);
    if ([filename.lowercaseString hasSuffix:@".pdf"]) filename = [filename substringToIndex:filename.length - 4];
    filename = PDLimit(filename, 180);
    if (!filename.length) filename = @"文献";
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(pdf.bytes, (CC_LONG)pdf.length, hash);
    NSMutableString *digest = [NSMutableString stringWithCapacity:2 * sizeof(hash)];
    for (NSUInteger i = 0; i < sizeof(hash); i++) [digest appendFormat:@"%02x", hash[i]];
    if (!PDExecute(db, @"BEGIN IMMEDIATE", @[], error)) return nil;
    BOOL committed = NO;
    @try {
        NSString *lookup = [NSString stringWithFormat:@"SELECT %@ FROM papers WHERE digest=?", cardColumns];
        NSArray *matches = PDQuery(db, lookup, @[digest], error);
        if (!matches) return nil;
        BOOL duplicate = matches.count > 0;
        if (!duplicate) {
            if (!PDExecute(db, @"UPDATE paper_id_sequence SET last_id=last_id+1 WHERE singleton=1 AND last_id<999999999999999", @[], error)) return nil;
            if (!sqlite3_changes(db)) {
                PDFail(error, 409, @"无法为新文献分配编号。");
                return nil;
            }
            NSNumber *now = @(PDNow());
            if (!PDExecute(db, @"INSERT INTO papers(id,digest,filename,pdf,title,created,updated) "
                              "SELECT last_id,?,?,?,?,?,? FROM paper_id_sequence WHERE singleton=1",
                           @[digest, [filename stringByAppendingString:@".pdf"], pdf, filename, now, now], error)) return nil;
            matches = PDQuery(db, lookup, @[digest], error);
        }
        NSDictionary *row = matches.firstObject;
        if (!row || !PDExecute(db, @"COMMIT", @[], error)) return nil;
        committed = YES;
        return @{ @"paper": PDCard(row), @"duplicate": @(duplicate) };
    } @finally {
        if (!committed) PDExecute(db, @"ROLLBACK", @[], nil);
    }
}

static NSDictionary *PDEditPaper(sqlite3 *db, NSNumber *paperID, NSData *data, NSError **error) {
    id raw = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![raw isKindOfClass:NSDictionary.class]) raw = @{};
    NSString *title = PDTrim(PDText(raw[@"title"]));
    NSString *chineseTitle = PDTrim(PDText(raw[@"title_zh"]));
    NSString *doi = PDTrim(PDText(raw[@"doi"]));
    NSMutableOrderedSet *tags = [NSMutableOrderedSet orderedSet];
    BOOL valid = title.length > 0 && title.length <= 250 && chineseTitle.length <= 500 && doi.length <= 240
        && (!raw[@"title_zh"] || [raw[@"title_zh"] isKindOfClass:NSString.class]) && [raw[@"doi"] isKindOfClass:NSString.class]
        && [raw[@"tags"] isKindOfClass:NSArray.class];
    if (valid) {
        for (id value in raw[@"tags"]) {
            NSString *tag = PDTrim(PDText(value));
            if (![value isKindOfClass:NSString.class] || tag.length > 40) { valid = NO; break; }
            if (tag.length) [tags addObject:tag];
        }
    }
    if (!valid || tags.count > 12) {
        PDFail(error, 400, @"请检查原文标题、中文标题、DOI 和标签。");
        return nil;
    }
    if (!PDExecute(db, @"UPDATE papers SET title_zh=CASE "
                   "WHEN title<>? AND (title_zh=? OR ?=0) THEN '' WHEN ?=1 THEN ? ELSE title_zh END, "
                   "title_retry_at=0, metadata_version=CASE WHEN title<>? THEN 0 ELSE metadata_version END, "
                   "title=?,doi=?,tags=?,manual=1,updated=? WHERE id=?",
                   @[title, chineseTitle, @(raw[@"title_zh"] != nil), @(raw[@"title_zh"] != nil), chineseTitle,
                     title, title, doi, PDJSONString(tags.array), @(PDNow()), paperID], error)) return nil;
    return PDGetCard(db, paperID, error);
}

static NSDictionary *PDDeletePaper(sqlite3 *db, NSNumber *paperID, NSError **error) {
    if (!PDExecute(db, @"DELETE FROM papers WHERE id=?", @[paperID], error)) return nil;
    if (!sqlite3_changes(db)) {
        PDFail(error, 404, @"文献不存在。");
        return nil;
    }
    return @{ @"deleted": @YES };
}

static BOOL PDQueuePaper(sqlite3 *db, NSNumber *paperID, NSString *action, NSError **error) {
    if (!PDExecute(db, @"BEGIN IMMEDIATE", @[], error)) return NO;
    BOOL committed = NO;
    @try {
        NSDictionary *paper = PDGetCard(db, paperID, error);
        if (!paper) return NO;
        NSString *phase = paper[@"phase"];
        if ([action isEqualToString:@"retry"]) {
            if (![phase isEqualToString:@"extract_failed"]) return PDFail(error, 409, @"这份文献当前无需重试提取。");
            if (!PDExecute(db, @"UPDATE papers SET phase='extract_wait',error='',updated=? WHERE id=?", @[@(PDNow()), paperID], error)) return NO;
            committed = PDExecute(db, @"COMMIT", @[], error);
            return committed;
        }
        if (![@[@"ready", @"translate_failed", @"translated"] containsObject:phase]) {
            return PDFail(error, 409, @"文献正在处理，请等待当前任务结束。");
        }
        BOOL retranslate = [action isEqualToString:@"retranslate-body"];
        BOOL legacy = [paper[@"body_filter_version"] integerValue] < PDCurrentBodyFilterVersion;
        BOOL hasTranslation = [paper[@"done"] boolValue];
        if (retranslate && (!legacy || !hasTranslation)) {
            return PDFail(error, 409, @"这份文献没有需要替换的旧版译文。");
        }
        if (!retranslate && legacy && hasTranslation) {
            return PDFail(error, 409, @"旧版译文已保留，请在文献详情中选择「重新翻译正文」。");
        }
        @synchronized (PDTranslationSettingsLock()) {
            NSDictionary *settings = PDTranslationSettings(error);
            if (!settings) return NO;
            if (![settings[@"enabled"] boolValue]) return PDFail(error, 409, @"请先启用翻译 API。");
            NSString *language = settings[@"target_language"];
            BOOL sameLanguage = [language isEqualToString:paper[@"language"]];
            if (!legacy) {
                if (![paper[@"total"] boolValue]) return PDFail(error, 409, @"这份文献没有可翻译的正文。");
                if (sameLanguage && hasTranslation && [phase isEqualToString:@"translated"]) {
                    return PDFail(error, 409, @"这篇文献已完成该语言的翻译。");
                }
                if (!sameLanguage && !PDExecute(db, @"UPDATE chunks SET translated=NULL WHERE paper_id=?", @[paperID], error)) return NO;
            }
            // Legacy geometry is rebuilt by the worker so the old text stays available while local preparation runs.
            if (!PDExecute(db, @"UPDATE papers SET phase='translate_wait',language=?,error='',updated=?,retranslate_body_pending=? WHERE id=?",
                           @[language, @(PDNow()), @(retranslate), paperID], error)) return NO;
            committed = PDExecute(db, @"COMMIT", @[], error);
            return committed;
        }
    } @finally {
        if (!committed) PDExecute(db, @"ROLLBACK", @[], NULL);
    }
}

static BOOL PDWrite(int socketFD, NSData *data) {
    const uint8_t *bytes = data.bytes;
    NSUInteger remaining = data.length;
    while (remaining) {
        ssize_t count = send(socketFD, bytes, remaining, 0);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return NO;
        bytes += count;
        remaining -= (NSUInteger)count;
    }
    return YES;
}

static void PDSendWithHeaders(int socketFD, NSInteger status, NSData *data, NSString *type, NSString *filename, NSString *extra) {
    NSDictionary *reasons = @{@200:@"OK", @201:@"Created", @202:@"Accepted", @303:@"See Other", @400:@"Bad Request",
                               @401:@"Unauthorized", @403:@"Forbidden", @404:@"Not Found", @409:@"Conflict",
                               @413:@"Content Too Large", @415:@"Unsupported Media Type", @417:@"Expectation Failed",
                               @422:@"Unprocessable Content", @429:@"Too Many Requests", @431:@"Request Header Fields Too Large",
                               @500:@"Internal Server Error", @503:@"Service Unavailable"};
    NSMutableString *headers = [NSMutableString stringWithFormat:
        @"HTTP/1.1 %ld %@\r\nContent-Type: %@\r\nContent-Length: %lu\r\nConnection: close\r\nCache-Control: no-store\r\n"
         "X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n"
         "Content-Security-Policy: default-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'\r\n",
        (long)status, reasons[@(status)] ?: @"Error", type, (unsigned long)data.length];
    if (status == 429) [headers appendString:@"Retry-After: 60\r\n"];
    if (filename) {
        NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
        [headers appendFormat:@"Content-Disposition: attachment; filename*=UTF-8''%@\r\n", [filename stringByAddingPercentEncodingWithAllowedCharacters:allowed]];
    }
    if (extra) [headers appendString:extra];
    [headers appendString:@"\r\n"];
    if (PDWrite(socketFD, [headers dataUsingEncoding:NSASCIIStringEncoding])) PDWrite(socketFD, data);
}

static void PDSend(int socketFD, NSInteger status, NSData *data, NSString *type, NSString *filename) {
    PDSendWithHeaders(socketFD, status, data, type, filename, nil);
}

static void PDSendJSONWithHeaders(int socketFD, NSInteger status, id value, NSString *extra) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:value options:0 error:NULL];
    if (!json) {
        status = 500;
        json = [@"{\"error\":\"服务器处理失败。\"}" dataUsingEncoding:NSUTF8StringEncoding];
    }
    PDSendWithHeaders(socketFD, status, json, @"application/json; charset=utf-8", nil, extra);
}

static void PDSendJSON(int socketFD, NSInteger status, id value) {
    PDSendJSONWithHeaders(socketFD, status, value, nil);
}

static void PDSendProblem(int socketFD, NSError *error) {
    if (!error || ![error.domain isEqualToString:errorDomain]) error = PDProblem(500, @"服务器处理失败。");
    PDSendJSON(socketFD, error.code, @{ @"error": error.localizedDescription });
}

static NSData *PDRenderPreview(NSNumber *paperID, NSString *page, NSError **error) {
    FILE *output = tmpfile();
    if (!output) {
        PDFail(error, 500, @"无法打开 PDF 预览。");
        return nil;
    }
    @try {
        NSURL *database = [PDCurrentLibraryFolder() URLByAppendingPathComponent:@"library.sqlite3"];
        NSTask *task = [NSTask new];
        task.executableURL = [PDResourceDirectory() URLByAppendingPathComponent:@"render"];
        task.arguments = @[database.path, paperID.stringValue, page];
        task.standardOutput = [[NSFileHandle alloc] initWithFileDescriptor:fileno(output) closeOnDealloc:NO];
        task.standardError = NSFileHandle.fileHandleWithNullDevice;
        dispatch_semaphore_t finished = dispatch_semaphore_create(0);
        task.terminationHandler = ^(NSTask *completed) { dispatch_semaphore_signal(finished); };
        if (![task launchAndReturnError:NULL]) {
            PDFail(error, 500, @"无法启动 PDF 预览。");
            return nil;
        }
        if (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC))) {
            if (task.running) {
                kill(task.processIdentifier, SIGKILL);
                dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
            }
            PDFail(error, 503, @"PDF 预览超时，请重试。");
            return nil;
        }
        if (task.terminationStatus != 0) {
            switch (task.terminationStatus) {
                case 3: PDFail(error, 404, @"文献不存在。"); break;
                case 4: PDFail(error, 422, @"无法读取此 PDF，文件可能已加密或损坏。"); break;
                case 5: PDFail(error, 404, @"PDF 页码不存在。"); break;
                case 7: PDFail(error, 422, @"只能预览 1 至 500 页的 PDF。"); break;
                default: PDFail(error, 500, @"无法生成此 PDF 预览。"); break;
            }
            return nil;
        }
        struct stat metadata;
        if (fstat(fileno(output), &metadata) != 0 || metadata.st_size <= 0 || metadata.st_size > 16 * 1024 * 1024
            || fseek(output, 0, SEEK_SET) != 0) {
            PDFail(error, 500, @"PDF 预览数据无效。");
            return nil;
        }
        NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)metadata.st_size];
        if (fread(data.mutableBytes, 1, data.length, output) != data.length) {
            PDFail(error, 500, @"无法读取 PDF 预览。");
            return nil;
        }
        return data;
    } @finally {
        fclose(output);
    }
}

static void PDReadPreview(int socketFD, NSNumber *paperID, NSString *page) {
    static dispatch_once_t once;
    static dispatch_semaphore_t workers;
    static NSCache<NSString *, NSData *> *cache;
    dispatch_once(&once, ^{
        workers = dispatch_semaphore_create(3);
        cache = [NSCache new];
        cache.totalCostLimit = 28 * 1024 * 1024;
        cache.countLimit = 48;
    });
    NSString *key = [NSString stringWithFormat:@"%@/%@", paperID, page];
    NSData *data = [cache objectForKey:key];
    if (!data) {
        if (dispatch_semaphore_wait(workers, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC))) {
            PDSendProblem(socketFD, PDProblem(503, @"PDF 正在预览，请稍后重试。"));
            return;
        }
        NSError *error = nil;
        @try {
            data = [cache objectForKey:key] ?: PDRenderPreview(paperID, page, &error);
            if (data) [cache setObject:data forKey:key cost:data.length];
        } @finally {
            dispatch_semaphore_signal(workers);
        }
        if (!data) { PDSendProblem(socketFD, error); return; }
    }
    // A cached page is still private to a live library record.
    NSError *error = nil;
    sqlite3 *db = PDOpenDatabase(&error);
    NSArray *rows = db ? PDQuery(db, @"SELECT id FROM papers WHERE id=?", @[paperID], &error) : nil;
    if (db) sqlite3_close(db);
    if (!rows.count) {
        [cache removeObjectForKey:key];
        PDSendProblem(socketFD, error ?: PDProblem(404, @"文献不存在。"));
        return;
    }
    NSString *type = [page isEqualToString:@"layout"] ? @"application/json; charset=utf-8" : @"image/png";
    PDSend(socketFD, 200, data, type, nil);
}

static void PDReadPaper(int socketFD, sqlite3 *db, NSNumber *paperID, NSString *action) {
    NSError *error = nil;
    if (!PDExecute(db, @"BEGIN", @[], &error)) { PDSendProblem(socketFD, error); return; }
    NSMutableDictionary *paper = PDGetCard(db, paperID, &error);
    if (!paper) { PDSendProblem(socketFD, error); return; }
    if ([action isEqualToString:@"pdf"]) {
        NSData *pdf = PDQuery(db, @"SELECT pdf FROM papers WHERE id=?", @[paperID], &error).firstObject[@"pdf"];
        if (!pdf) { PDSendProblem(socketFD, error); return; }
        if (!PDExecute(db, @"COMMIT", @[], &error)) { PDSendProblem(socketFD, error); return; }
        PDSend(socketFD, 200, pdf, @"application/pdf", paper[@"filename"]);
        return;
    }
    BOOL download = [action isEqualToString:@"translation"];
    BOOL savedLegacy = [paper[@"retranslate_body_pending"] boolValue] && [paper[@"done"] boolValue] &&
        [paper[@"done"] isEqual:paper[@"total"]] && [paper[@"body_filter_version"] integerValue] < PDCurrentBodyFilterVersion;
    if (download && !savedLegacy && ![paper[@"phase"] isEqualToString:@"translated"]) {
        PDSendProblem(socketFD, PDProblem(409, @"译文完成后即可下载。"));
        return;
    }
    NSDictionary *row = PDQuery(db, @"SELECT pages,blank_pages FROM papers WHERE id=?", @[paperID], &error).firstObject;
    NSArray *parts = PDQuery(db, @"SELECT page,translated,region FROM chunks WHERE paper_id=? ORDER BY seq",
                            @[paperID], &error);
    if (!row || !parts || !PDExecute(db, @"COMMIT", @[], &error)) { PDSendProblem(socketFD, error); return; }
    NSMutableDictionary<NSString *, NSMutableArray *> *translations = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray *> *layoutTranslations = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *incompletePages = [NSMutableSet set];
    NSMutableArray *order = [NSMutableArray array];
    NSMutableDictionary<NSArray *, NSMutableString *> *savedNotes = [NSMutableDictionary dictionary];
    for (NSDictionary *part in parts) {
        NSString *page = [part[@"page"] stringValue];
        NSString *text = PDText(part[@"translated"]);
        if (!text.length) {
            [incompletePages addObject:page];
            continue;
        }
        NSString *regionJSON = PDText(part[@"region"]);
        id metadata = regionJSON.length ? PDJSONValue(regionJSON, @{}) : nil;
        BOOL tableCell = [metadata isKindOfClass:NSDictionary.class] && [metadata[@"role"] isEqual:@"table_cell"];
        NSString *noteGroup = tableCell ? PDText(metadata[@"note_group"]) : @"";
        if (!tableCell || noteGroup.length) {
            if (!translations[page]) {
                translations[page] = [NSMutableArray array];
                [order addObject:page];
            }
            if (noteGroup.length) {
                NSArray *key = @[page,noteGroup];
                NSMutableString *note = savedNotes[key];
                if (!note) {
                    savedNotes[key] = note = [NSMutableString string];
                    [translations[page] addObject:note];
                }
                for (NSString *s in @[PDText(metadata[@"note_before"]),text,PDText(metadata[@"note_after"])]) {
                    if (!s.length) continue;
                    if (note.length) [note appendString:@" "];
                    [note appendString:s];
                }
            } else [translations[page] addObject:text];
        }
        if (!download && regionJSON.length) {
            NSMutableDictionary *region = [PDTranslationRegion(metadata) mutableCopy];
            if (!region) {
                [incompletePages addObject:page];
                continue;
            }
            region[@"text"] = text;
            if (!layoutTranslations[page]) layoutTranslations[page] = [NSMutableArray array];
            [layoutTranslations[page] addObject:region];
        }
    }
    [layoutTranslations removeObjectsForKeys:incompletePages.allObjects];
    if (download) {
        NSMutableArray *lines = [NSMutableArray arrayWithArray:@[paper[@"title"], [@"译文 · " stringByAppendingString:paper[@"language"]]]];
        for (NSString *page in order) {
            [lines addObject:[NSString stringWithFormat:@"第 %@ 页", page]];
            [lines addObject:[[translations[page] componentsJoinedByString:@"\n\n"]
                                stringByReplacingOccurrencesOfString:PDPDFFormulaMarker withString:PDFFormulaDisplayText]];
        }
        NSString *text = [[lines componentsJoinedByString:@"\n\n"] stringByAppendingString:@"\n"];
        NSString *filename = [PDLimit(paper[@"title"], 120) stringByAppendingString:@" - 译文.txt"];
        filename = [[filename componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/\\"]] componentsJoinedByString:@"_"];
        PDSend(socketFD, 200, [text dataUsingEncoding:NSUTF8StringEncoding], @"text/plain; charset=utf-8", filename);
        return;
    }
    paper[@"pages"] = PDJSONValue(row[@"pages"], @[]);
    paper[@"blank_pages"] = PDJSONValue(row[@"blank_pages"], @[]);
    paper[@"translations"] = translations;
    paper[@"layout_translations"] = layoutTranslations;
    PDSendJSON(socketFD, 200, paper);
}

static NSString *PDLine(FILE *input, NSUInteger *size) {
    char line[8192];
    if (!fgets(line, sizeof(line), input)) return nil;
    size_t count = strlen(line);
    if (count < 2 || line[count-2] != '\r' || line[count-1] != '\n') return nil;
    if (size) *size += count;
    NSString *text = [[NSString alloc] initWithBytes:line length:count - 2 encoding:NSISOLatin1StringEncoding];
    return [text rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location == NSNotFound ? text : nil;
}

static NSData *PDReadBody(int socketFD, FILE *input, NSDictionary *headers, NSUInteger limit, NSError **error) {
    NSString *contentLength = headers[@"content-length"];
    NSString *encoding = [headers[@"transfer-encoding"] lowercaseString];
    NSString *expect = [headers[@"expect"] lowercaseString];
    BOOL chunked = [encoding isEqualToString:@"chunked"];
    if ((encoding && !chunked) || (chunked && contentLength) || (contentLength && !PDMatches(contentLength, @"^[0-9]{1,12}$"))) {
        PDFail(error, 400, @"请求长度无效。");
        return nil;
    }
    unsigned long long size = contentLength.longLongValue;
    if ((!chunked && !size) || size > limit) {
        PDFail(error, size > limit ? 413 : 400, size > limit ? @"文件或请求超过大小上限。" : @"请求没有内容。");
        return nil;
    }
    if (expect) {
        if (![expect isEqualToString:@"100-continue"]) {
            PDFail(error, 417, @"无法满足上传请求。");
            return nil;
        }
        PDWrite(socketFD, [@"HTTP/1.1 100 Continue\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding]);
    }
    if (!chunked) {
        NSMutableData *body = [NSMutableData dataWithLength:(NSUInteger)size];
        if (fread(body.mutableBytes, 1, body.length, input) == body.length) return body;
        PDFail(error, 400, @"上传中断，请重试。");
        return nil;
    }
    NSMutableData *body = [NSMutableData data];
    NSUInteger framingBytes = 0;
    while (framingBytes < 128 * 1024) {
        NSString *line = PDLine(input, &framingBytes);
        NSString *hex = [[line componentsSeparatedByString:@";"] firstObject];
        if (!hex || !PDMatches(hex, @"^[0-9A-Fa-f]{1,12}$")) break;
        unsigned long long count = strtoull(hex.UTF8String, NULL, 16);
        if (count > limit - body.length) {
            PDFail(error, 413, @"文件或请求超过大小上限。");
            return nil;
        }
        if (!count) {
            NSString *trailer;
            do { trailer = PDLine(input, &framingBytes); }
            while (trailer.length && framingBytes < 128 * 1024);
            if (trailer && !trailer.length && body.length) return body;
            break;
        }
        NSUInteger previous = body.length;
        body.length += (NSUInteger)count;
        if (fread((uint8_t *)body.mutableBytes + previous, 1, (NSUInteger)count, input) != (NSUInteger)count
            || fgetc(input) != '\r' || fgetc(input) != '\n') break;
    }
    PDFail(error, 400, @"上传中断，请重试。");
    return nil;
}

static BOOL PDSecureRequest(NSString *host, NSDictionary *headers) {
    NSString *name = [host componentsSeparatedByString:@":"].firstObject;
    return [name hasSuffix:@".ts.net"] || [[headers[@"x-forwarded-proto"] lowercaseString] isEqualToString:@"https"];
}

static NSString *PDSessionValue(NSString *cookies) {
    for (NSString *field in [cookies componentsSeparatedByString:@";"]) {
        NSString *pair = PDTrim(field);
        NSString *prefix = @"paperdesk_session=";
        if (![pair hasPrefix:prefix]) continue;
        NSString *value = [pair substringFromIndex:prefix.length];
        if (PDMatches(value, @"^[0-9A-Za-z_-]{32}$")) return value;
    }
    return nil;
}

static BOOL PDSessionValid(NSString *token, NSString *scope) {
    if (!token) return NO;
    @synchronized (PDAuthLock()) {
        NSDictionary *session = browserSessions[token];
        if (!session) return NO;
        if ([session[@"expires"] doubleValue] <= PDAuthNow()) {
            [browserSessions removeObjectForKey:token];
            return NO;
        }
        return [session[@"scope"] isEqualToString:scope];
    }
}

static NSInteger PDCheckPassword(NSString *value) {
    @synchronized (PDAuthLock()) {
        NSTimeInterval now = PDAuthNow();
        if (attemptDeadline <= now) {
            attemptDeadline = now + attemptWindow;
            failedAttempts = 0;
        }
        if (failedAttempts >= attemptLimit) return 429;
        if (PDCredentialsMatch(value, passwordDigest)) {
            failedAttempts = 0;
            return 200;
        }
        failedAttempts++;
        return 401;
    }
}

static NSString *PDNewSession(NSString *scope, NSString *previous) {
    @synchronized (PDAuthLock()) {
        NSTimeInterval now = PDAuthNow();
        for (NSString *token in browserSessions.allKeys) {
            if ([browserSessions[token][@"expires"] doubleValue] <= now) [browserSessions removeObjectForKey:token];
        }
        if (previous && [browserSessions[previous][@"scope"] isEqualToString:scope]) {
            [browserSessions removeObjectForKey:previous];
        }
        if (browserSessions.count >= 64) {
            NSString *oldest = [browserSessions keysSortedByValueUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [a[@"expires"] compare:b[@"expires"]];
            }].firstObject;
            [browserSessions removeObjectForKey:oldest];
        }
        NSString *token = PDRandomToken();
        browserSessions[token] = @{@"scope": scope, @"expires": @(now + sessionLifetime)};
        return token;
    }
}

static NSString *PDCookieHeader(NSString *value, NSTimeInterval lifetime, BOOL secure) {
    return [NSString stringWithFormat:@"Set-Cookie: paperdesk_session=%@; Path=/; HttpOnly; SameSite=Strict; Max-Age=%.0f%@\r\n",
            value, lifetime, secure ? @"; Secure" : @""];
}

static void PDSessionLogin(int socketFD, FILE *input, NSDictionary *headers, NSString *scope, BOOL secure, NSString *previous) {
    NSString *type = PDTrim([[headers[@"content-type"] componentsSeparatedByString:@";"] firstObject] ?: @"").lowercaseString;
    if (![type isEqualToString:@"application/json"]) {
        PDSendProblem(socketFD, PDProblem(415, @"无法读取登录信息。"));
        return;
    }
    NSError *error = nil;
    NSData *body = PDReadBody(socketFD, input, headers, 4096, &error);
    if (!body) { PDSendProblem(socketFD, error); return; }
    id fields = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
    if (![fields isKindOfClass:NSDictionary.class] || [fields count] != 1) {
        PDSendProblem(socketFD, PDProblem(400, @"无法读取登录信息。"));
        return;
    }
    NSString *password = PDText(fields[@"password"]);
    NSString *ticket = PDText(fields[@"ticket"]);
    if (password.length) {
        NSInteger outcome = PDCheckPassword(password);
        if (outcome != 200) {
            PDSendProblem(socketFD, PDProblem(outcome, outcome == 429 ? @"尝试次数过多，请稍等一分钟再试。" : @"密码不正确，请再试一次。"));
            return;
        }
    } else if (ticket.length) {
        BOOL redeemed = NO;
        if (!secure && PDMatches(ticket, @"^[0-9A-Za-z_-]{32}$")) {
            @synchronized (PDAuthLock()) {
                redeemed = browserTickets[ticket].doubleValue > PDAuthNow();
                [browserTickets removeObjectForKey:ticket];
            }
        }
        if (!redeemed) {
            PDSendProblem(socketFD, PDProblem(401, @"快捷登录已过期。请从阅档重新打开文献库。"));
            return;
        }
    } else {
        PDSendProblem(socketFD, PDProblem(400, @"请输入访问密码。"));
        return;
    }
    NSString *session = PDNewSession(scope, previous);
    PDSendJSONWithHeaders(socketFD, 200, @{@"ok": @YES}, PDCookieHeader(session, sessionLifetime, secure));
}

static void PDSessionLogout(int socketFD, NSString *token, NSString *scope, BOOL secure) {
    if (token) {
        @synchronized (PDAuthLock()) {
            if ([browserSessions[token][@"scope"] isEqualToString:scope]) [browserSessions removeObjectForKey:token];
        }
    }
    PDSendJSONWithHeaders(socketFD, 200, @{@"ok": @YES}, PDCookieHeader(@"", 0, secure));
}

static void PDSendResource(int socketFD, NSArray<NSString *> *resource) {
    NSURL *file = [[PDResourceDirectory() URLByAppendingPathComponent:@"web" isDirectory:YES] URLByAppendingPathComponent:resource[0]];
    NSData *body = [NSData dataWithContentsOfURL:file];
    if (body) PDSend(socketFD, 200, body, [resource[1] stringByAppendingString:@"; charset=utf-8"], nil);
    else PDSendProblem(socketFD, PDProblem(500, @"网页资源缺失，请重新安装阅档。"));
}

static NSDictionary *PDSettingsResponse(void) {
    NSError *error = nil;
    NSDictionary *settings = PDTranslationSettings(&error);
    NSMutableDictionary *response = [@{ @"enabled": @NO, @"limit_mb": @(uploadLimit / (1024 * 1024)),
                                        @"translation_body_version": @(PDCurrentBodyFilterVersion) } mutableCopy];
    if (error) response[@"error"] = error.localizedDescription;
    if ([settings[@"enabled"] boolValue]) {
        response[@"enabled"] = @YES;
        response[@"language"] = settings[@"target_language"];
        response[@"auto"] = settings[@"auto_translate"];
    }
    return response;
}

static void PDRoute(int socketFD, FILE *input, NSString *method, NSString *target, NSDictionary *headers) {
    NSString *host = [headers[@"host"] lowercaseString];
    if (!host || !PDMatches(host, @"^(?:localhost|127\\.0\\.0\\.1|[a-z0-9][a-z0-9.-]*\\.ts\\.net)(?::[0-9]+)?$")) {
        PDSendProblem(socketFD, PDProblem(403, @"此主机名不可用。"));
        return;
    }
    BOOL get = [method isEqualToString:@"GET"];
    BOOL post = [method isEqualToString:@"POST"];
    BOOL patch = [method isEqualToString:@"PATCH"];
    BOOL remove = [method isEqualToString:@"DELETE"];
    NSString *site = [headers[@"sec-fetch-site"] lowercaseString];
    if (!get && (![headers[@"x-paperdesk"] isEqualToString:@"1"] ||
                 (site && ![site isEqualToString:@"same-origin"] && ![site isEqualToString:@"none"]))) {
        PDSendProblem(socketFD, PDProblem(403, @"请求来源无效。"));
        return;
    }
    NSURLComponents *url = [NSURLComponents componentsWithString:target];
    if (!url || url.host || ![target hasPrefix:@"/"] || url.fragment) {
        PDSendProblem(socketFD, PDProblem(400, @"请求地址无效。"));
        return;
    }
    NSString *path = url.path ?: @"";
    NSDictionary *publicResources = @{@"/login": @[@"login.html", @"text/html"], @"/login.css": @[@"login.css", @"text/css"],
                                       @"/login.js": @[@"login.js", @"text/javascript"]};
    if (get && publicResources[path]) {
        PDSendResource(socketFD, publicResources[path]);
        return;
    }
    BOOL secure = PDSecureRequest(host, headers);
    NSString *scope = [NSString stringWithFormat:@"%@://%@", secure ? @"https" : @"http", host];
    NSString *token = PDSessionValue(headers[@"cookie"]);
    if (post && [path isEqualToString:@"/api/session"]) {
        PDSessionLogin(socketFD, input, headers, scope, secure, token);
        return;
    }
    if (post && [path isEqualToString:@"/api/session/logout"]) {
        PDSessionLogout(socketFD, token, scope, secure);
        return;
    }
    if (!PDSessionValid(token, scope)) {
        if (get && [path isEqualToString:@"/"]) {
            PDSendWithHeaders(socketFD, 303, [NSData data], @"text/plain; charset=utf-8", nil, @"Location: /login\r\n");
        } else {
            PDSendProblem(socketFD, PDProblem(401, @"请先登录文献库。"));
        }
        return;
    }
    NSDictionary *resources = @{@"/": @[@"index.html", @"text/html"], @"/app.js": @[@"app.js", @"text/javascript"],
                                 @"/style.css": @[@"style.css", @"text/css"]};
    NSArray *resource = resources[path];
    if (get && resource) {
        PDSendResource(socketFD, resource);
        return;
    }
    if (get && [path isEqualToString:@"/api/settings"]) {
        PDSendJSON(socketFD, 200, PDSettingsResponse());
        return;
    }
    BOOL collection = [path isEqualToString:@"/api/papers"];
    NSArray *pathParts = [path componentsSeparatedByString:@"/"];
    NSString *detail = pathParts.count > 3 ? pathParts[3] : nil;
    NSString *action = pathParts.count == 5 ? pathParts[4] : @"";
    BOOL paperPath = detail && [pathParts[1] isEqualToString:@"api"] && [pathParts[2] isEqualToString:@"papers"]
        && PDMatches(detail, @"^[1-9][0-9]{0,14}$");
    if (get && paperPath) {
        if ([action isEqualToString:@"layout"]) {
            PDReadPreview(socketFD, @(detail.longLongValue), @"layout");
            return;
        }
        if (pathParts.count == 6 && [pathParts[4] isEqualToString:@"pages"]
            && PDMatches(pathParts[5], @"^[1-9][0-9]{0,2}\\.png$") && [pathParts[5] integerValue] <= 500) {
            NSString *page = [pathParts[5] stringByDeletingPathExtension];
            PDReadPreview(socketFD, @(detail.longLongValue), page);
            return;
        }
    }
    BOOL validDetail = paperPath && (pathParts.count == 4 || [@[@"pdf", @"translation", @"retry", @"identify-title", @"retranslate-body"] containsObject:action]);
    if ((!collection || (!get && !post)) && !validDetail) {
        PDSendProblem(socketFD, PDProblem(404, @"页面不存在。"));
        return;
    }
    NSError *error = nil;
    NSData *body = nil;
    if (collection && post) {
        NSString *type = PDTrim([[headers[@"content-type"] componentsSeparatedByString:@";"] firstObject] ?: @"").lowercaseString;
        if (![type isEqualToString:@"application/pdf"]) {
            PDSendProblem(socketFD, PDProblem(415, @"请选择 PDF 文件。"));
            return;
        }
        body = PDReadBody(socketFD, input, headers, uploadLimit, &error);
    } else if (validDetail && patch && !action.length) {
        body = PDReadBody(socketFD, input, headers, 8192, &error);
    }
    if (error) { PDSendProblem(socketFD, error); return; }
    sqlite3 *db = PDOpenDatabase(&error);
    if (!db) { PDSendProblem(socketFD, error); return; }
    NSDictionary *result = nil;
    NSInteger responseCode = 200;
    NSNumber *paperID = @(detail.longLongValue);
    if (collection && get) {
        NSMutableDictionary *query = [NSMutableDictionary dictionary];
        url.percentEncodedQuery = [url.percentEncodedQuery stringByReplacingOccurrencesOfString:@"+" withString:@"%20"];
        for (NSURLQueryItem *item in url.queryItems) if (!query[item.name] && item.value) query[item.name] = item.value;
        result = PDListPapers(db, query, &error);
    } else if (collection && post) {
        NSString *name = [headers[@"x-filename"] stringByRemovingPercentEncoding] ?: @"文献.pdf";
        result = PDAddPaper(db, body, name, &error);
        responseCode = [result[@"duplicate"] boolValue] ? 200 : 201;
    } else if (validDetail && get && (!action.length || [@[@"pdf", @"translation"] containsObject:action])) {
        PDReadPaper(socketFD, db, paperID, action);
        sqlite3_close(db);
        return;
    } else if (validDetail && patch && !action.length) {
        result = PDEditPaper(db, paperID, body, &error);
    } else if (validDetail && remove && !action.length) {
        result = PDDeletePaper(db, paperID, &error);
    } else if (validDetail && post && [action isEqualToString:@"identify-title"]) {
        result = PDReidentifyPaperTitle(db, paperID, &error);
    } else if (validDetail && post && [@[@"translation", @"retry", @"retranslate-body"] containsObject:action]) {
        if (PDQueuePaper(db, paperID, action, &error)) {
            result = @{ @"queued": @YES };
            responseCode = 202;
        }
    } else {
        error = PDProblem(404, @"页面不存在。");
    }
    sqlite3_close(db);
    if (result) PDSendJSON(socketFD, responseCode, result);
    else PDSendProblem(socketFD, error);
}

static void PDHandleConnection(int socketFD) {
    int inputFD = fcntl(socketFD, F_DUPFD_CLOEXEC, 0);
    FILE *input = inputFD < 0 ? NULL : fdopen(inputFD, "rb");
    if (!input) { if (inputFD >= 0) close(inputFD); return; }
    @try {
        NSUInteger size = 0;
        NSString *request = PDLine(input, &size);
        if (!request.length) return;
        NSArray *first = [request componentsSeparatedByString:@" "];
        if (first.count != 3 || !PDMatches(first[0], @"^[A-Z]+$") || ![@[@"HTTP/1.0", @"HTTP/1.1"] containsObject:first[2]]) {
            PDSendProblem(socketFD, PDProblem(400, @"HTTP 请求无效。"));
            return;
        }
        NSMutableDictionary *headers = [NSMutableDictionary dictionary];
        for (;;) {
            NSString *line = PDLine(input, &size);
            if (!line || size > 24 * 1024) {
                PDSendProblem(socketFD, PDProblem(431, @"请求头过大或无效。"));
                return;
            }
            if (!line.length) break;
            NSRange divider = [line rangeOfString:@":"];
            NSString *name = divider.location == NSNotFound ? @"" : [[line substringToIndex:divider.location] lowercaseString];
            if (!PDMatches(name, @"^[!#$%&'*+.^_`|~0-9a-z-]+$") || headers[name]) {
                PDSendProblem(socketFD, PDProblem(400, @"HTTP 请求头无效。"));
                return;
            }
            headers[name] = PDTrim([line substringFromIndex:NSMaxRange(divider)]);
        }
        PDRoute(socketFD, input, first[0], first[1], headers);
    } @catch (NSException *exception) {
        NSLog(@"Paperdesk HTTP handler failed: %@", exception.name);
        PDSendProblem(socketFD, PDProblem(500, @"服务器处理失败。"));
    } @finally {
        fclose(input);
    }
}

static BOOL PDSetupFiles(NSError **error) {
    NSURL *directory = PDDataDirectory();
    NSURL *passwordFile = [directory URLByAppendingPathComponent:@"password.txt"];
    if (![NSFileManager.defaultManager fileExistsAtPath:passwordFile.path]) {
        NSString *password = PDRandomToken();
        if (![[password stringByAppendingString:@"\n"] writeToURL:passwordFile atomically:YES encoding:NSUTF8StringEncoding error:error]) return NO;
        chmod(passwordFile.fileSystemRepresentation, 0600);
    }
    NSString *password = [NSString stringWithContentsOfURL:passwordFile encoding:NSUTF8StringEncoding error:error];
    if (!password) return NO;
    password = PDTrim(password);
    if (password.length < 16 || !PDMatches(password, @"^[!-~]+$")) return PDFail(error, 400, @"密码文件须包含至少 16 个可打印 ASCII 字符。");
    passwordDigest = PDDigest(password);
    NSURL *settings = [directory URLByAppendingPathComponent:@"translation.json"];
    if (![NSFileManager.defaultManager fileExistsAtPath:settings.path]) {
        NSURL *example = [PDResourceDirectory() URLByAppendingPathComponent:@"translation.example.json"];
        NSData *sample = [NSData dataWithContentsOfURL:example options:0 error:error];
        if (!sample || ![sample writeToURL:settings options:NSDataWritingAtomic error:error]) return NO;
        chmod(settings.fileSystemRepresentation, 0600);
    }
    return YES;
}

static BOOL PDInitializeSchema(sqlite3 *db, NSError **error) {
    BOOL committed = NO;
    @try {
        if (sqlite3_exec(db, schema, NULL, NULL, NULL) != SQLITE_OK) {
            PDLogDB(db, error);
            return NO;
        }
        NSArray *papers = [PDQuery(db, @"PRAGMA table_info(papers)", @[], error) valueForKey:@"name"];
        if (!papers) return NO;
        if (![papers containsObject:@"body_filter_version"] &&
            !PDExecute(db, @"ALTER TABLE papers ADD COLUMN body_filter_version INTEGER NOT NULL DEFAULT 0", @[], error)) return NO;
        if (![papers containsObject:@"retranslate_body_pending"] &&
            !PDExecute(db, @"ALTER TABLE papers ADD COLUMN retranslate_body_pending INTEGER NOT NULL DEFAULT 0", @[], error)) return NO;
        if (![papers containsObject:@"title_zh"] &&
            !PDExecute(db, @"ALTER TABLE papers ADD COLUMN title_zh TEXT NOT NULL DEFAULT ''", @[], error)) return NO;
        if (![papers containsObject:@"metadata_version"] &&
            !PDExecute(db, @"ALTER TABLE papers ADD COLUMN metadata_version INTEGER NOT NULL DEFAULT 0", @[], error)) return NO;
        if (![papers containsObject:@"title_retry_at"] &&
            !PDExecute(db, @"ALTER TABLE papers ADD COLUMN title_retry_at INTEGER NOT NULL DEFAULT 0", @[], error)) return NO;
        NSArray *chunks = [PDQuery(db, @"PRAGMA table_info(chunks)", @[], error) valueForKey:@"name"];
        if (!chunks) return NO;
        if (![chunks containsObject:@"region"] &&
            !PDExecute(db, @"ALTER TABLE chunks ADD COLUMN region TEXT NOT NULL DEFAULT ''", @[], error)) return NO;
        // Releases before batch recovery saved this exact, now recoverable failure as a terminal pause.
        NSString *legacyMarkerError = @"翻译 API 没有完整保留版面段落标记，本组译文未保存。可点击「继续翻译」重试。";
        NSDictionary *settings = PDTranslationSettings(nil);
        if ([settings[@"auto_translate"] boolValue] &&
            !PDExecute(db, @"UPDATE papers SET phase='translate_wait',error='',updated=? "
                       "WHERE phase='translate_failed' AND error=? AND language=? "
                       "AND (body_filter_version>=? OR NOT EXISTS "
                       "(SELECT 1 FROM chunks WHERE paper_id=papers.id AND translated IS NOT NULL)) "
                       "AND EXISTS (SELECT 1 FROM chunks WHERE paper_id=papers.id AND translated IS NULL)",
                       @[@(PDNow()), legacyMarkerError, PDTranslationTargetLanguage, @(PDCurrentBodyFilterVersion)], error)) return NO;
        committed = PDExecute(db, @"COMMIT", @[], error);
        return committed;
    } @finally {
        if (!committed && !sqlite3_get_autocommit(db)) PDExecute(db, @"ROLLBACK", @[], NULL);
    }
}

BOOL PDStartServer(NSError **error) {
    if (serverSocket >= 0) return YES;
    NSString *portText = NSProcessInfo.processInfo.environment[@"PAPERDESK_PORT"] ?: @"9040";
    int port = portText.intValue;
    if (!PDMatches(portText, @"^[0-9]{1,5}$") || port < 1 || port > 65535) return PDFail(error, 400, @"服务端口无效。");
    umask(0077);
    NSURL *directory = PDDataDirectory();
    if (![NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES
                                                attributes:@{NSFilePosixPermissions:@0700} error:error]) return NO;
    NSURL *lock = [directory URLByAppendingPathComponent:@"server.lock"];
    int lockFD = open(lock.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (lockFD < 0) return PDFail(error, 500, @"无法锁定文献库目录，请检查权限。");
    if (flock(lockFD, LOCK_EX | LOCK_NB) == -1) {
        close(lockFD);
        return PDFail(error, 409, @"此文献库已在运行。若旧版服务仍在运行，请先退出。");
    }
    static BOOL moveAttempted;
    NSArray *args = NSProcessInfo.processInfo.arguments;
    NSUInteger move = [args indexOfObject:@"--move-library"];
    if (!moveAttempted && move != NSNotFound && move + 1 < args.count) {
        moveAttempted = YES;
        NSURL *destination = [NSURL fileURLWithPath:args[move + 1] isDirectory:YES];
        if (!PDMoveLibrary(directory, destination, error)) { close(lockFD); return NO; }
    }
    activeLibraryFolder = PDLibraryFolder(directory, error);
    if (!activeLibraryFolder) { close(lockFD); return NO; }
    customLibrary = ![activeLibraryFolder.path isEqualToString:PDCanonicalFolder(directory).path];
    if (customLibrary && ![NSFileManager.defaultManager fileExistsAtPath:
            [activeLibraryFolder URLByAppendingPathComponent:@"library.sqlite3"].path]) {
        close(lockFD);
        return PDFail(error, 404, @"找不到文献库。请连接保存文献的磁盘，再点重试。");
    }
    if (!PDSetupFiles(error)) { close(lockFD); return NO; }
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (listener == -1) {
        close(lockFD);
        return PDFail(error, 500, @"无法创建本地文献库服务。");
    }
    int enabled = 1;
    fcntl(listener, F_SETFD, FD_CLOEXEC);
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &enabled, sizeof(enabled));
    const struct sockaddr_in address = { .sin_len=sizeof(struct sockaddr_in), .sin_family=AF_INET,
        .sin_port=htons((uint16_t)port), .sin_addr={ .s_addr=htonl(INADDR_LOOPBACK) } };
    if (bind(listener, (const struct sockaddr *)&address, sizeof(address)) == -1 || listen(listener, 16) == -1) {
        int reason = errno;
        close(listener);
        close(lockFD);
        return PDFail(error, reason == EADDRINUSE ? 409 : 500, reason == EADDRINUSE ?
            [NSString stringWithFormat:@"本机端口 %d 已被占用，请退出占用端口的服务后重试。", port] : @"无法启动本地文献库服务。");
    }
    sqlite3 *db = PDOpenDatabase(error);
    BOOL ready = db && PDInitializeSchema(db, error);
    if (db) sqlite3_close(db);
    if (!ready) { close(listener); close(lockFD); return NO; }
    serverSocket = listener;
    lockFile = lockFD;
    dispatch_semaphore_t clients = dispatch_semaphore_create(10);
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    dispatch_async(queue, ^{
        while (YES) {
            int client = accept(listener, NULL, NULL);
            if (client < 0) {
                if (errno == EINTR) continue;
                NSLog(@"Paperdesk accept failed: %d", errno);
                break;
            }
            if (dispatch_semaphore_wait(clients, DISPATCH_TIME_NOW)) { close(client); continue; }
            struct timeval timeout = { .tv_sec=45, .tv_usec=0 };
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));
            fcntl(client, F_SETFD, FD_CLOEXEC);
            dispatch_async(queue, ^{
                @autoreleasepool { PDHandleConnection(client); }
                close(client);
                dispatch_semaphore_signal(clients);
            });
        }
    });
    PDStartWorkers();
    return YES;
}
