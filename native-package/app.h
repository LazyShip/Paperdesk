#import <Foundation/Foundation.h>
#import <sqlite3.h>

NS_ASSUME_NONNULL_BEGIN

NSURL *PDDataDirectory(void);
NSURL *PDResourceDirectory(void);
NSURL * _Nullable PDCurrentLibraryFolder(void);
BOOL PDStartServer(NSError * _Nullable * _Nullable error);
NSString * _Nullable PDIssueBrowserTicket(void);
void PDStartWorkers(void);
NSError *PDProblem(NSInteger status, NSString *message);
NSDictionary * _Nullable PDReidentifyPaperTitle(sqlite3 *db, NSNumber *paperID, NSError * _Nullable * _Nullable error);
BOOL PDBackupLibrary(NSURL *destination, NSError * _Nullable * _Nullable error);
BOOL PDClearLibrary(NSError * _Nullable * _Nullable error);
int64_t PDNow(void);
sqlite3 * _Nullable PDOpenDatabase(NSError * _Nullable * _Nullable error);
NSDictionary * _Nullable PDTranslationSettings(NSError * _Nullable * _Nullable error);
extern NSString * const PDTranslationTargetLanguage;
extern const NSInteger PDCurrentBodyFilterVersion;
NSDictionary * _Nullable PDTranslationRegion(id _Nullable metadata);
NSObject *PDTranslationSettingsLock(void);
NSArray<NSDictionary *> * _Nullable PDQuery(sqlite3 *db, NSString *sql, NSArray *values, NSError * _Nullable * _Nullable error);
BOOL PDExecute(sqlite3 *db, NSString *sql, NSArray *values, NSError * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END
