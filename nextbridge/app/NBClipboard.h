/* NBClipboard: the shared clipboard, on demand (board e56, slice 5). Nothing watches the
 * pasteboard and nothing polls the server: the menu's Clipboard submenu has Send Clipboard (what's
 * copied now goes up) and the latest items from every Mac (choose one: it's on this Mac's clipboard).
 * The list is fetched when NextBridge's menu opens and fills in while it's open.
 *
 * Items are plain files in "NextBridge Clipboard" at the top of Nextcloud, so the phone's Nextcloud
 * app can open them (and a text file put there from the phone shows up too):
 *   "2026-12-03 16.30.12 (Cube) first words of it.txt"   text (.rtf when it was styled text)
 *   "2026-12-03 16.31.40 (Cube) Picture 640x480.png"    a picture
 * Up to 10 MB. Only the newest 20 sent from Macs are kept (older ones go to Nextcloud's trash).
 * What a password manager marks private (org.nspasteboard.ConcealedType / TransientType) is never
 * sent. The folder: NEXTBRIDGE_CLIPBOARD_FOLDER overrides it (tests). 10.4+, manual retain/release. */
#import <Cocoa/Cocoa.h>

@class NBController, NBServe;

#define NB_CLIP_MAX_BYTES (10 * 1024 * 1024)
#define NB_CLIP_KEEP 20

@interface NBClipboard : NSObject {
  NBController *controller;            /* not retained */
  NBServe *serve;
  NSMutableArray *items, *incoming;    /* {name, size, mtime, from, words, ext}, newest first */
  NSString *problem;                   /* the last list or send failure, or nil */
  NSString *sent;                      /* "Sent ..." for a while after a send */
  NSDate *sentAt, *listedAt;
  NSMenu *shown;                       /* the submenu last opened (filled again as replies come) */
  BOOL listing, madeFolder;
  int taking;                          /* items being fetched onto the clipboard */
}
- (id)initWithController:(NBController *)c;
- (NSString *)folder;
- (void)refresh;                       /* fetch the list (no more than every few seconds) */
- (void)refreshNow;
- (NSString *)send;                    /* nil when it went off; otherwise why not (also shown) */
- (NSString *)whatsCopied;             /* nil when there's something sendable; otherwise why not */
- (void)take:(NSDictionary *)item;     /* onto this Mac's clipboard */
- (NSArray *)items;
- (BOOL)busy;
- (NSMenu *)menu;                      /* the Clipboard submenu (filled when it opens) */
- (void)menuNeedsUpdate:(NSMenu *)m;   /* (its delegate method; tests call it too) */
- (void)stop;
@end
