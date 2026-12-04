/* NBFolderPicker: choose a folder in Nextcloud. The server's folders as an outline with their sizes
 * (loaded from the engine's list-remote as you open them), New Folder..., and the choice goes to a
 * target. Two uses: where uploads go (its own window: a drop on the menu-bar icon has no window to
 * hang a sheet on; "allowTop" lets the top of Nextcloud be the answer), and the Nextcloud side of a
 * synced folder (a sheet on Preferences). 10.4+, manual retain/release. */
#import <Cocoa/Cocoa.h>

@class NBController, NBTask;

NSString *NBSize(long long bytes);       /* "12 KB", "3.4 MB", "1.2 GB" */

@interface NBFolderPicker : NSObject {
  NBController *controller;              /* not retained */
  NSWindow *sheet, *parent;
  NSOutlineView *outline;
  NSMutableArray *roots;                 /* {name, path, size, kids (array; absent = not loaded)} */
  NSTextField *titleLabel, *messageLabel, *note, *whereLabel;
  NSButton *chooseButton, *newFolderButton, *cancelButton;
  NSProgressIndicator *spin;
  NSString *selectPath;                  /* select this (top-level) folder once listed */
  id target; SEL doneSel;                /* -picked:(NSString *)path, or nil (cancelled) */
  int loading;
  BOOL allowTop;
}
- (id)initWithController:(NBController *)c;
- (void)setTitle:(NSString *)t message:(NSString *)m button:(NSString *)b allowTop:(BOOL)top newFolder:(BOOL)nf select:(NSString *)path;
/* w nil: a window of its own */
- (void)beginForWindow:(NSWindow *)w target:(id)t done:(SEL)sel;
- (NSWindow *)sheet;
- (int)loading;                          /* tests: lists still coming */
- (NSOutlineView *)outline;
- (void)choose:(id)sender;
@end
