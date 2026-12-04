#import <Foundation/Foundation.h>

NSURL *PDCanonicalFolder(NSURL *folder);
NSURL *PDLibraryFolder(NSURL *settings, NSError **error);
BOOL PDMoveLibrary(NSURL *settings, NSURL *folder, NSError **error);
BOOL PDPrepareLibraryFile(NSURL *database, NSError **error);
