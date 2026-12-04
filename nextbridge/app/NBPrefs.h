/* NBPrefs: NextBridge's Preferences window (built in code, no nib), in tabs so it fits a 768-pixel
 * screen (12" PowerBook, Cube):
 *   Account        signed in as / Sign In... (Nextcloud Login Flow: QR code + link) / Sign Out...,
 *                  At home: Nextcloud's address on the home network (Use / Turn Off),
 *                  open at login
 *   Folders        folders on this Mac kept in step with folders in Nextcloud: Add Folder... (a Mac
 *                  folder, then "the same name in Nextcloud" or one picked with NBFolderPicker),
 *                  Stop Syncing, pause
 *   Finder         all of Nextcloud as a Finder folder (placeholders, downloaded on open), where
 *   Notifications  one switch per note type (NBNotifier), and whether Growl is there
 * Everything that changes something runs the engine (NBTask). 10.4+, manual retain/release. */
#import <Cocoa/Cocoa.h>

@class NBController, NBTask, NBFolderPicker;

@interface NBPrefs : NSObject {
  NBController *controller;            /* not retained */
  NSWindow *window;
  NSTabView *tabs;
  NSTextField *accountLabel, *accountNote, *folderField, *growlNote, *foldersNote;
  NSButton *signButton, *loginCheck, *pauseCheck, *addButton, *removeButton;
  NSButton *mirrorCheck, *mirrorMove;
  NSTextField *homeField, *homeNote;   /* the home route: Nextcloud's address on the home network */
  NSButton *homeButton;
  NSString *homeWhere;                 /* "here" / "away" (the engine's "home"), nil until asked */
  NBTask *homeTask;
  NSTextField *mirrorPlace;
  NSButton *driveCheck, *driveButton;  /* the Nextcloud disk */
  NSPopUpButton *drivePopup;           /* its cache size */
  NSPopUpButton *modePopup;            /* the selected folder: Two-way / Send to Nextcloud only */
  NSString *pendingLocal;              /* the Mac folder being paired */
  NSPopUpButton *expiryPopup;
  NSMutableArray *noteChecks;
  NSTableView *folderTable;
  NBFolderPicker *picker;
  /* the sign-in sheet */
  NSWindow *sheet;
  NSView *formView, *linkView;
  NSTextField *serverField, *sheetError, *linkField, *waitLabel;
  NSImageView *qrView;
  NSProgressIndicator *spinner;
  NSButton *continueButton;
  NBTask *signin;
  BOOL sawError;
}
- (id)initWithController:(NBController *)c;
- (void)show;
- (void)showTab:(NSString *)identifier;     /* "account", "folders", "finder", "notes" */
- (IBAction)mirrorChanged:(id)sender;
- (NSButton *)mirrorCheck;                  /* tests */
- (NSTextField *)homeField;                 /* tests */
- (NSButton *)driveButton;                  /* tests */
- (IBAction)homeChanged:(id)sender;         /* Use / Turn Off */
- (IBAction)beginSignIn:(id)sender;
- (IBAction)addFolder:(id)sender;
- (NSWindow *)window;
- (NBFolderPicker *)picker;
/* tests: the sheet at a step without the engine (link nil = the form) */
- (NSWindow *)sheetShowingLink:(NSString *)link;
- (void)endSheet;
@end
