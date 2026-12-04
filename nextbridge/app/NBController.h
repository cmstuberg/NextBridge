/* NBController: the NextBridge app (menu-bar only, LSUIElement). It owns the menu-bar icon and its
 * menu, the window onto Nextcloud (NBBrowser), uploads from the icon, and the synced folders'
 * status; it runs the engine (NBTask, NBServe) for anything that talks to Nextcloud: the copy in
 * ~/Library/Application Support/NextBridge, kept current from the app's Resources, so the Keychain
 * item the engine makes stays its own.
 *
 * The menu: Browse Nextcloud..., Upload Files..., Clipboard (NBClipboard), the synced folders (status, Sync Now, Pause, the
 * delete question, recent changes), recent uploads, Preferences.
 * Settings (NSUserDefaults): LastUploadFolder, "Notify <type>" (NBNotifier). 10.4+, manual
 * retain/release. */
#import <Cocoa/Cocoa.h>
#import "NBStatusView.h"
#import "NBNotifier.h"
#import "NBTask.h"

@class NBPrefs, NBBrowser, NBFolderPicker, NBDrive, NBClipboard;

@interface NBController : NSObject {
  NSStatusItem *item;
  NBStatusView *view;
  NSMenu *menu;
  NBNotifier *notifier;
  NBPrefs *prefs;
  NBBrowser *browser;
  NBFolderPicker *uploadPicker;
  NSArray *pendingUploads;           /* dropped, waiting for a place in Nextcloud */
  NSString *supportDir, *engine;
  NSDictionary *account;             /* the engine's status: signedIn, user, server */
  NSMutableArray *recent;            /* uploads {name, remote, date}, newest first */
  NSString *uiTestDir;
  NSDictionary *folders;             /* the engine's "folders": folders [{local, remote}], paused, installed */
  NSDictionary *syncStatus;          /* the agent's status.plist */
  int lastEvent;                     /* agent events already shown */
  BOOL engineReplaced;               /* a new engine was copied in: restart the agent with it */
  NSMutableArray *fetching;          /* placeholders downloading, to open when done */
  BOOL pluginChecked;
  NBDrive *drive;                    /* the Nextcloud disk */
  BOOL driveTried;                   /* connected at launch already (DriveAtLaunch) */
  NBClipboard *clipboard;            /* the shared clipboard (the menu's Clipboard submenu) */
}
- (void)setUITestDir:(NSString *)d;
- (NSString *)engine;                /* nil if it can't be installed */
- (NSDictionary *)account;
- (void)refreshStatus;               /* asks the engine; menu and Preferences follow */
- (IBAction)showPrefs:(id)sender;
- (IBAction)browse:(id)sender;
- (NBNotifier *)notifier;
- (NBBrowser *)browser;
- (NSDictionary *)folders;
- (NSDictionary *)syncStatus;
- (void)refreshFolders;              /* asks the engine; installs the agent when there's something to sync */
- (NSString *)describeFolder:(NSString *)remote;   /* "Synced 2 minutes ago", "30 deletes wait", ... */
- (void)uploadFiles:(NSArray *)paths;              /* asks where in Nextcloud, then uploads */
- (void)uploaded:(NSString *)remote;               /* an upload finished (the window tells) */
- (void)syncRemoteFolder:(NSString *)remote;       /* asks for a Mac folder to pair it with */
- (void)addPairLocal:(NSString *)local remote:(NSString *)remote window:(NSWindow *)w;   /* asks two-way or send, then the engine's add-folder */
- (NSString *)mirrorDir;              /* Nextcloud in the Finder, or nil when it's off */
- (NSString *)remoteForLocal:(NSString *)path;   /* a path in the mirror or a synced folder -> its Nextcloud path */
- (void)openPlaceholders:(NSArray *)paths open:(BOOL)open;   /* Download Now (and open) */
- (void)freePaths:(NSArray *)paths;
- (NSArray *)fetching;
- (void)installFinderPlugin;           /* into ~/Library/Contextual Menu Items, when newer */
- (NBDrive *)drive;
- (NBClipboard *)clipboard;
@end

extern NSString *const NBAccountChangedNotification;
extern NSString *const NBSyncChangedNotification;   /* folders or the agent's status changed */
