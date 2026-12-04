/* NBBrowser: NextBridge's window onto the whole Nextcloud (no web browser on 10.4/10.5 can open
 * Nextcloud; this is how its files are reached). A folder at a time, like a Finder list:
 *   open folders (double-click), back, a path menu to jump up, reload
 *   download: double-click a file (into ~/Downloads, then opened), Download... (anywhere; folders
 *     come down whole), or drag items to the Finder
 *   upload: Upload..., or drag files and folders in (onto a folder row: into that folder)
 *   New Folder, Rename..., Delete (into Nextcloud's trash), Share Link... (expiry, password; the link
 *   is copied), Sync with a Mac Folder... (the selected or current folder)
 *   Deleted Files: Nextcloud's trash (from anywhere): where each item was, when; Restore, Delete
 *   Permanently
 *   Photos: Nextcloud's own previews as the row icons (rows grow taller in a folder with photos),
 *     fetched one at a time for the rows in view, kept in ~/Library/Caches/NextBridge/Thumbs; a
 *     larger one in the Preview panel (Preview, or the space bar), which follows the selection
 * Three engine sessions (NBServe): one for looking around, one for transfers (with a progress bar and
 * Cancel), one for previews. 10.4+, manual retain/release. */
#import <Cocoa/Cocoa.h>

@class NBController, NBServe;

@interface NBBrowser : NSObject {
  NBController *controller;            /* not retained */
  NSWindow *window;
  NSTableView *table;
  NSPopUpButton *pathPopup;
  NSButton *backButton, *downloadButton, *uploadButton, *newFolderButton, *renameButton, *deleteButton, *shareButton, *syncButton, *cancelButton;
  NSTextField *statusLabel, *xferLabel;
  NSProgressIndicator *xferBar, *spin;
  NBServe *nav, *xfer;
  NSString *path;                      /* the folder shown ("" = the top) */
  NSMutableArray *items, *incoming, *history;
  NSString *selectAfter;               /* select this name once listed */
  NSString *lastDownloadDir;
  /* the share sheet */
  NSWindow *shareSheet;
  NSPopUpButton *sharePopup;
  NSTextField *sharePassword, *shareLink, *shareTitle, *shareError;
  NSButton *shareMake;
  NSString *sharePath;
  int xferDone, xferFailed;
  BOOL trash;                          /* showing Nextcloud's Deleted files */
  NSButton *trashButton, *restoreButton, *purgeButton;
  BOOL shareAfter;                     /* open the share sheet once selectAfter is listed */
  /* photo previews */
  NBServe *thumbs;
  NSMutableDictionary *thumbImages;    /* key (fileid-etag-px) -> NSImage */
  NSMutableSet *thumbFailed;           /* keys Nextcloud has no preview for (or that failed this time) */
  BOOL thumbBusy, thumbPumpQueued, photoRows;
  NSPanel *previewPanel;
  NSImageView *previewView;
  NSTextField *previewNote;
  NSButton *previewButton;
}
- (id)initWithController:(NBController *)c;
- (void)show;
- (void)showPath:(NSString *)remote;   /* opens its folder and selects it */
- (void)sharePath:(NSString *)remote;  /* the same, then the share sheet (the Finder's Share Link...) */
- (void)uploadPaths:(NSArray *)local into:(NSString *)folder;   /* also used for drops on the icon */
- (NSWindow *)window;
- (NSArray *)items;                    /* tests */
- (NSString *)path;
- (BOOL)loading;
- (BOOL)transferring;
- (NSTableView *)table;
- (void)go:(NSString *)folder;
- (void)showTrash:(id)sender;        /* Nextcloud's Deleted files: Restore, Delete Permanently */
- (BOOL)inTrash;
- (void)restore:(id)sender;
- (void)downloadItems:(NSArray *)list to:(NSString *)dir;   /* items as in -items */
- (NSString *)shareLinkText;        /* tests: the share sheet's link */
- (void)share:(id)sender;
- (void)makeLink:(id)sender;
- (void)shareDone:(id)sender;
- (NSWindow *)shareSheet;
- (void)togglePreview:(id)sender;   /* the Preview panel (also the space bar in the list) */
- (NSPanel *)previewPanel;
- (NSImage *)thumbnailForRow:(int)row;   /* tests: the row's photo preview, once it's here */
- (BOOL)photoRows;
@end
