/* NBUITest: drives the real app (--uitest DIR), run by test/uitest.sh in the GUI session after it
 * signed the engine in to the test account (test support folder + test secrets) and made the
 * server folder $NEXTBRIDGE_UITEST_FOLDER. Snapshots and menu dumps go to DIR. It goes through what
 * a person does: the menu, the window (browse, open a folder), an upload by "where should it go?",
 * Share Link, a download, pairing a Mac folder with the Nextcloud folder, settings, signing out.
 * The last line says "uitest [slice]: N checks, M failed"; the exit status too. */
#import "NBController.h"
#import "NBDrive.h"
#import "NBPrefs.h"
#import "NBBrowser.h"
#import "NBClipboard.h"
#import "NBFolders.h"
#import "NBLoginItem.h"
#import "NBUI.h"
#include <stdio.h>
#include <stdlib.h>

@interface NBController (UITestPrivate)
- (void)rebuildMenu;
- (BOOL)signedIn;
- (void)getURL:(NSAppleEventDescriptor *)ev withReplyEvent:(NSAppleEventDescriptor *)reply;
- (void)application:(NSApplication *)app openFiles:(NSArray *)paths;
- (NSAppleEventDescriptor *)uiURL:(NSString *)u;
@end

static int checks, fails, step;
static double waited;
static BOOL mirrorPassed;
#define CHECK(c, what) do { checks++; if (c) printf("  ok   %s\n", what); else { fails++; printf("  FAIL %s\n", what); } fflush(stdout); } while (0)

/* drawn where a person can see it: inside its window's content area */
static BOOL onScreen(NSView *v) {
  NSView *top = [[v window] contentView]; NSRect r;
  if (!top) return YES;
  r = [v convertRect:[v bounds] toView:top];
  return r.size.width > 0 && r.size.height > 0 && NSContainsRect([top bounds], r);
}
static NSView *findText(NSView *v, NSString *needle) {
  NSArray *s = [v subviews]; unsigned i;
  if (([v isKindOfClass:[NSTextField class]] || [v isKindOfClass:[NSButton class]]) && !onScreen(v)) return nil;
  if ([v isKindOfClass:[NSTextField class]] && [[(NSTextField *)v stringValue] rangeOfString:needle].location != NSNotFound) return v;
  if ([v isKindOfClass:[NSButton class]] && [[(NSButton *)v title] rangeOfString:needle].location != NSNotFound) return v;
  for (i = 0; i < [s count]; i++) { NSView *f = findText([s objectAtIndex:i], needle); if (f) return f; }
  return nil;
}
static NSImageView *findImage(NSView *v) {
  NSArray *s = [v subviews]; unsigned i;
  if ([v isKindOfClass:[NSImageView class]] && [(NSImageView *)v image]) return (NSImageView *)v;
  for (i = 0; i < [s count]; i++) { NSImageView *f = findImage([s objectAtIndex:i]); if (f) return f; }
  return nil;
}
static int rowNamed(NSArray *items, NSString *name) {
  unsigned i; for (i = 0; i < [items count]; i++) if ([[[items objectAtIndex:i] objectForKey:@"name"] isEqual:name]) return (int)i; return -1;
}

@implementation NBController (UITest)

- (NSString *)menuText {
  NSMutableString *t = [NSMutableString string]; int i;
  [self rebuildMenu];
  for (i = 0; i < [menu numberOfItems]; i++) {
    NSMenuItem *m = [menu itemAtIndex:i];
    if ([m isSeparatorItem]) [t appendString:@"----\n"];
    else if (![m isAlternate]) [t appendFormat:@"%@%@%@\n", [m indentationLevel] ? @"  " : @"", [m title], [m isEnabled] ? @"" : @"  (disabled)"];
  }
  return t;
}
- (NSString *)snap:(NSString *)name { return [uiTestDir stringByAppendingPathComponent:name]; }

- (void)snapIcons {
  NSImage *all = [[[NSImage alloc] initWithSize:NSMakeSize(26 * 7 + 6 * 8, 22 + 8)] autorelease]; int k;
  BOOL hl[7] = { NO, NO, YES, NO, NO, NO, YES }, fd[7] = { NO, YES, NO, NO, NO, NO, NO }, dn[7] = { NO, NO, NO, NO, YES, NO, NO }, at[7] = { NO, NO, NO, NO, NO, YES, YES };
  double pr[7] = { -1, -1, -1, 0.4, -1, -1, -1 };
  NSBitmapImageRep *rep;
  [all lockFocus];
  [[NSColor colorWithCalibratedWhite:0.93 alpha:1] set]; NSRectFill(NSMakeRect(0, 0, [all size].width, [all size].height));
  for (k = 0; k < 7; k++)
    [[NBStatusView iconHighlighted:hl[k] faded:fd[k] progress:pr[k] done:dn[k] attention:at[k]]
      drawAtPoint:NSMakePoint(6 + k * 32, 4) fromRect:NSZeroRect operation:NSCompositeSourceOver fraction:1];
  rep = [[[NSBitmapImageRep alloc] initWithFocusedViewRect:NSMakeRect(0, 0, [all size].width, [all size].height)] autorelease];
  [all unlockFocus];
  [[rep representationUsingType:NSPNGFileType properties:[NSDictionary dictionary]] writeToFile:[self snap:@"icons.png"] atomically:YES];
}

- (void)finishUITest {
  printf("uitest [%s]: %d checks, %d failed\n", PPC_SLICE, checks, fails); fflush(stdout);
  exit(fails ? 1 : 0);
}

- (BOOL)uiStep {
  NSString *T = [NSString stringWithUTF8String:getenv("NEXTBRIDGE_UITEST_FOLDER") ? getenv("NEXTBRIDGE_UITEST_FOLDER") : ""];
  NSString *file = [self snap:@"uitest note.txt"], *mac = [self snap:@"Mac Folder"];
  switch (step) {
  case 0:
    if (!account) return NO;
    CHECK([self signedIn], "signed in (by the test script) and the app sees it");
    CHECK([item view] == view, "the icon is in the menu bar");
    [self snapIcons];
    return YES;
  case 1: {   /* Preferences */
    NSView *v;
    [self showPrefs:nil];
    v = [[prefs window] contentView];
    [prefs showTab:@"account"]; NBSnapshot(v, [self snap:@"prefs-account.png"]);
    CHECK(findText(v, @"Signed in as claude") != nil, "Preferences > Account: \"Signed in as claude\"");
    CHECK(findText(v, @"At home:") && onScreen([prefs homeField]) && [[prefs homeField] isEnabled] && findText(v, @"Plain HTTP"),
          "Preferences > Account: At home (an address on the home network), with what it does");
    CHECK(findText(v, @"Open NextBridge when I log in") != nil, "(and General still fits below it)");
    [prefs showTab:@"notes"]; NBSnapshot(v, [self snap:@"prefs-notes.png"]);
    CHECK(findText(v, @"A sync starts") != nil && findText(v, @"Growl") != nil, "Preferences > Notifications");
    [prefs showTab:@"folders"]; NBSnapshot(v, [self snap:@"prefs-folders-empty.png"]);
    CHECK(findText(v, @"Folders on this Mac kept in step") != nil, "Preferences > Folders (none yet)");
    [[prefs window] orderOut:nil];
    return YES; }
  case 2: {   /* the sign-in sheet's two steps, without the engine */
    NSWindow *s = [prefs sheetShowingLink:nil];
    [s orderFront:nil];
    NBSnapshot([s contentView], [self snap:@"signin-form.png"]);
    CHECK(findText([s contentView], @"Type your Nextcloud") != nil, "sign-in sheet: the address form");
    [prefs sheetShowingLink:@"https://cloud.example.org/index.php/login/v2/flow/0123456789abcdef0123456789abcdef"];
    NBSnapshot([s contentView], [self snap:@"signin-link.png"]);
    CHECK(findImage([s contentView]) != nil, "sign-in sheet: a QR code for the link");
    [s orderOut:nil];
    return YES; }
  case 3: {   /* the menu; the window */
    NSString *m = [self menuText];
    [m writeToFile:[self snap:@"menu-before.txt"] atomically:YES];
    CHECK([m rangeOfString:U("Browse Nextcloud" NB_ELLIPSIS)].location == 0, "menu: Browse Nextcloud... comes first");
    CHECK([m rangeOfString:U("Upload Files" NB_ELLIPSIS)].location != NSNotFound, "menu: Upload Files...");
    CHECK([m rangeOfString:U("Sync a Folder on This Mac" NB_ELLIPSIS)].location != NSNotFound, "menu: Sync a Folder on This Mac...");
    [self browse:nil];
    return YES; }
  case 4: {   /* the top of Nextcloud */
    int r;
    if ([browser loading] || ![[browser items] count]) return NO;
    NBSnapshot([[browser window] contentView], [self snap:@"browser-top.png"]);
    r = rowNamed([browser items], T);
    CHECK(r >= 0, "the window lists the top of Nextcloud (the test folder among it)");
    CHECK(findText([[browser window] contentView], @"folders,") != nil, "and says what's there");
    [browser go:T];
    return YES; }
  case 5: {   /* upload through "where should it go?" */
    int r; NBFolderPicker *p;
    if ([browser loading]) return NO;
    if (!uploadPicker) {
      [@"hello from the NextBridge UI test\n" writeToFile:file atomically:YES];
      [self uploadFiles:[NSArray arrayWithObject:file]];
      return NO;
    }
    p = uploadPicker;
    if ([p loading] || ![[p outline] numberOfRows]) return NO;
    NBSnapshot([[p sheet] contentView], [self snap:@"upload-picker.png"]);
    CHECK([[p sheet] isVisible], "a drop asks where in Nextcloud it should go (its own window)");
    for (r = 0; r < [[p outline] numberOfRows]; r++) if ([[[[p outline] itemAtRow:r] objectForKey:@"name"] isEqual:T]) break;
    CHECK(r < [[p outline] numberOfRows], "the picker lists the server's folders");
    [[p outline] selectRow:r byExtendingSelection:NO];
    [p choose:nil];
    CHECK([browser transferring], "choosing a folder starts the upload");
    return YES; }
  case 6: {   /* it arrives; Share Link */
    int r;
    if ([browser transferring] || [browser loading]) return NO;
    r = rowNamed([browser items], @"uitest note.txt");
    if (r < 0 && waited < 10) return NO;
    CHECK(r >= 0, "the uploaded file shows in the window (the folder chosen, not \"Shared Links\")");
    CHECK([recent count] && [[[recent objectAtIndex:0] objectForKey:@"remote"] isEqual:[T stringByAppendingPathComponent:@"uitest note.txt"]], "menu: under Recent Uploads");
    CHECK([[[NSUserDefaults standardUserDefaults] stringForKey:@"LastUploadFolder"] isEqual:T], "the folder is remembered for next time");
    if (r < 0) return YES;
    [[browser table] selectRow:r byExtendingSelection:NO];
    NBSnapshot([[browser window] contentView], [self snap:@"browser-folder.png"]);
    [browser share:nil];
    [browser makeLink:nil];
    return YES; }
  case 7: {
    NSString *pb; int r;
    if ([[browser shareLinkText] rangeOfString:@"/s/"].location == NSNotFound && waited < 30) return NO;
    pb = [[NSPasteboard generalPasteboard] stringForType:NSStringPboardType];
    NBSnapshot([[browser shareSheet] contentView], [self snap:@"share-sheet.png"]);
    CHECK([[browser shareLinkText] rangeOfString:@"/s/"].location != NSNotFound, "Share Link on a selected file makes a link");
    CHECK([pb isEqual:[browser shareLinkText]], "and it's on the clipboard");
    [browser shareDone:nil];
    r = rowNamed([browser items], @"uitest note.txt");
    if (r >= 0) {
      NSString *dl = [self snap:@"downloads"];
      [[NSFileManager defaultManager] createDirectoryAtPath:dl attributes:nil];
      [browser downloadItems:[NSArray arrayWithObject:[[browser items] objectAtIndex:(unsigned)r]] to:dl];
    }
    return YES; }
  case 8: {   /* the download; pair a Mac folder with the test folder */
    NSString *got = [[self snap:@"downloads"] stringByAppendingPathComponent:@"uitest note.txt"];
    if ([browser transferring]) return NO;
    CHECK([[NSString stringWithContentsOfFile:got] isEqual:@"hello from the NextBridge UI test\n"], "Download: the same bytes, where asked");
    [[NSFileManager defaultManager] createDirectoryAtPath:mac attributes:nil];
    [@"made on the Mac\n" writeToFile:[mac stringByAppendingPathComponent:@"mac.txt"] atomically:YES];
    [self addPairLocal:mac remote:T window:nil];
    return YES; }
  case 9: {   /* Deleted Files: the file the test script deleted, restored */
    NSString *gone = [NSString stringWithUTF8String:getenv("NEXTBRIDGE_UITEST_TRASHED") ? getenv("NEXTBRIDGE_UITEST_TRASHED") : ""]; unsigned i; int r = -1;
    if (![browser inTrash]) { [browser showTrash:nil]; return NO; }
    if ([browser loading]) return NO;
    for (i = 0; i < [[browser items] count]; i++) if ([[[[browser items] objectAtIndex:i] objectForKey:@"original"] isEqual:[T stringByAppendingPathComponent:gone]]) r = (int)i;
    NBSnapshot([[browser window] contentView], [self snap:@"browser-trash.png"]);
    CHECK(r >= 0, "Deleted Files lists what was deleted, with where it was");
    CHECK(findText([[browser window] contentView], @"Delete Permanently") != nil, "with Restore and Delete Permanently");
    if (r < 0) { step++; return YES; }
    [[browser table] selectRow:r byExtendingSelection:NO];
    [browser restore:nil];
    return YES; }
  case 10: {
    if ([browser loading]) return NO;
    if ([browser inTrash]) { [browser go:T]; return NO; }
    if (rowNamed([browser items], [NSString stringWithUTF8String:getenv("NEXTBRIDGE_UITEST_TRASHED") ? getenv("NEXTBRIDGE_UITEST_TRASHED") : ""]) < 0 && waited < 10) { [browser go:T]; return NO; }
    CHECK(rowNamed([browser items], [NSString stringWithUTF8String:getenv("NEXTBRIDGE_UITEST_TRASHED") ? getenv("NEXTBRIDGE_UITEST_TRASHED") : ""]) >= 0, "Restore puts it back where it was");
    return YES; }
  case 11: {  /* photos: Nextcloud's previews in the rows, a larger one in the Preview panel */
    NSString *ph = [NSString stringWithUTF8String:getenv("NEXTBRIDGE_UITEST_PHOTOS") ? getenv("NEXTBRIDGE_UITEST_PHOTOS") : ""]; int r;
    if (![[browser path] isEqual:ph]) { [browser go:ph]; return NO; }
    if ([browser loading]) return NO;
    r = rowNamed([browser items], @"photo.jpg");
    if (r >= 0 && ![browser thumbnailForRow:r] && waited < 30) return NO;
    NBSnapshot([[browser window] contentView], [self snap:@"browser-photos.png"]);
    CHECK([browser photoRows] && [[browser table] rowHeight] > 30, "a folder with photos: taller rows");
    CHECK(r >= 0 && [browser thumbnailForRow:r] != nil, "the photo's row shows Nextcloud's preview of it");
    CHECK([browser thumbnailForRow:rowNamed([browser items], @"data.bin")] == nil, "a file that isn't a photo keeps its icon");
    if (r < 0) { step++; return YES; }
    [[browser table] selectRow:r byExtendingSelection:NO];
    [[browser window] makeFirstResponder:[browser table]];
    [[browser table] keyDown:[NSEvent keyEventWithType:NSKeyDown location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:[[browser window] windowNumber]
                                               context:nil characters:@" " charactersIgnoringModifiers:@" " isARepeat:NO keyCode:49]];
    return YES; }
  case 12: {
    NSImageView *iv = [browser previewPanel] ? findImage([[browser previewPanel] contentView]) : nil;
    NSImageRep *rep = [[iv image] representations] && [[[iv image] representations] count] ? [[[iv image] representations] objectAtIndex:0] : nil;
    if ((!rep || [rep pixelsWide] <= 64) && waited < 30) return NO;
    if ([browser previewPanel]) NBSnapshot([[browser previewPanel] contentView], [self snap:@"preview-panel.png"]);
    CHECK([[browser previewPanel] isVisible], "the space bar opens the Preview panel");
    CHECK(rep && [rep pixelsWide] > 64 && [[[browser previewPanel] title] isEqual:@"photo.jpg"], "it shows the selected photo, larger");
    [browser togglePreview:nil];
    CHECK(![[browser previewPanel] isVisible], "and Preview closes it again");
    [browser go:T];
    return YES; }
  case 13: {  /* the shared clipboard: a private item is refused; text goes up */
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb declareTypes:[NSArray arrayWithObjects:NSStringPboardType, @"org.nspasteboard.ConcealedType", nil] owner:nil];
    [pb setString:@"secret password" forType:NSStringPboardType];
    CHECK([clipboard send] != nil && ![clipboard busy], "Send Clipboard refuses what a password manager marks private");
    [pb declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
    [pb setString:U("NextBridge clipboard test: h\xc3\xa9llo\nsecond line") forType:NSStringPboardType];
    CHECK([clipboard send] == nil, "Send Clipboard: text goes up");
    return YES; }
  case 14: {
    NSDictionary *it; NSMenu *m; unsigned k; BOOL listed = NO;
    if ([clipboard busy] || (![[clipboard items] count] && waited < 20)) return NO;
    it = [[clipboard items] count] ? [[clipboard items] objectAtIndex:0] : nil;
    CHECK(it && [[it objectForKey:@"words"] hasPrefix:U("NextBridge clipboard test h\xc3\xa9llo second")] && [[it objectForKey:@"ext"] isEqual:@"txt"] &&
          [[it objectForKey:@"from"] length], "it's listed: its first words, from this Mac");
    m = [clipboard menu]; [clipboard menuNeedsUpdate:m];
    for (k = 0; k < (unsigned)[m numberOfItems]; k++) if ([[[m itemAtIndex:k] title] rangeOfString:@"NextBridge clipboard test"].location != NSNotFound && [[m itemAtIndex:k] isEnabled]) listed = YES;
    [[[m itemArray] valueForKey:@"title"] writeToFile:[self snap:@"clipboard-menu.plist"] atomically:YES];
    CHECK([[[m itemAtIndex:0] title] isEqual:@"Send Clipboard"] && listed, "the Clipboard menu: Send Clipboard, and the item to choose");
    [[NSPasteboard generalPasteboard] declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
    [[NSPasteboard generalPasteboard] setString:@"something else" forType:NSStringPboardType];
    if (it) [clipboard take:it];
    return YES; }
  case 15: {  /* taken back; then a picture */
    NSPasteboard *pb = [NSPasteboard generalPasteboard]; NSImage *img; NSBitmapImageRep *rep;
    if ([clipboard busy]) return NO;
    CHECK([[pb stringForType:NSStringPboardType] isEqual:U("NextBridge clipboard test: h\xc3\xa9llo\nsecond line")], "choosing it puts the same text on the clipboard");
    rep = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:40 pixelsHigh:30 bitsPerSample:8 samplesPerPixel:3 hasAlpha:NO isPlanar:NO
                                               colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0] autorelease];
    memset([rep bitmapData], 0x80, [rep bytesPerRow] * 30);
    img = [[[NSImage alloc] initWithSize:NSMakeSize(40, 30)] autorelease]; [img addRepresentation:rep];
    [pb declareTypes:[NSArray arrayWithObject:NSTIFFPboardType] owner:nil];
    [pb setData:[img TIFFRepresentation] forType:NSTIFFPboardType];
    CHECK([clipboard send] == nil, "a picture goes up");
    return YES; }
  case 16: {
    NSDictionary *it;
    if ([clipboard busy]) return NO;
    it = [[clipboard items] count] ? [[clipboard items] objectAtIndex:0] : nil;
    if (it && ![[it objectForKey:@"ext"] isEqual:@"png"] && waited < 20) { [clipboard refreshNow]; return NO; }
    CHECK(it && [[it objectForKey:@"ext"] isEqual:@"png"] && [[it objectForKey:@"words"] isEqual:@"Picture 40x30"], "listed as a picture (40x30), newest first");
    [[NSPasteboard generalPasteboard] declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
    [[NSPasteboard generalPasteboard] setString:@"something else" forType:NSStringPboardType];
    if (it) [clipboard take:it];
    return YES; }
  case 17: {
    NSPasteboard *pb = [NSPasteboard generalPasteboard]; NSBitmapImageRep *rep;
    if ([clipboard busy]) return NO;
    rep = [[pb types] containsObject:NSTIFFPboardType] ? [NSBitmapImageRep imageRepWithData:[pb dataForType:NSTIFFPboardType]] : nil;
    CHECK(rep && [rep pixelsWide] == 40 && [rep pixelsHigh] == 30, "choosing it puts the picture on the clipboard");
    return YES; }
  case 18: {
    NSView *v; NSString *m;
    if (![[folders objectForKey:@"folders"] count]) { if ((int)(waited * 2) % 4 == 0) [self refreshFolders]; return NO; }
    CHECK([[[[folders objectForKey:@"folders"] objectAtIndex:0] objectForKey:@"local"] isEqual:mac] &&
          [[[[folders objectForKey:@"folders"] objectAtIndex:0] objectForKey:@"remote"] isEqual:T], "the Mac folder is paired with the Nextcloud folder");
    [self showPrefs:nil]; [prefs showTab:@"folders"];
    v = [[prefs window] contentView]; [v display];
    NBSnapshot(v, [self snap:@"prefs-folders.png"]);
    m = [self menuText];
    [m writeToFile:[self snap:@"menu-syncing.txt"] atomically:YES];
    CHECK([m rangeOfString:@"Sync Now"].location != NSNotFound && [m rangeOfString:@"Synced Folders"].location != NSNotFound, "menu: Sync Now, Synced Folders");
    [[prefs window] orderOut:nil];
    return YES; }
  case 19:    /* Nextcloud in the Finder: on, one pass (no agent in this test) */
    [NBTask run:engine args:[NSArray arrayWithObjects:@"-p", @"mirror", @"on", [self snap:@"NC"], nil] input:nil target:self line:NULL done:@selector(uiMirrorOn:) tag:@"mirror"];
    return YES;
  case 20: {
    NSView *v; NSString *rd = [[self snap:@"NC"] stringByAppendingPathComponent:@"Readme.md"], *ln = [[self snap:@"NC"] stringByAppendingPathComponent:T];
    NSDictionary *a = [[NSFileManager defaultManager] fileAttributesAtPath:rd traverseLink:NO];
    if (![self mirrorDir] || !mirrorPassed) return NO;
    CHECK([[a objectForKey:NSFileHFSTypeCode] unsignedLongValue] == 'NBph' && [a fileSize] == 0, "the mirror: Nextcloud's files as placeholders");
    CHECK([[[NSFileManager defaultManager] pathContentOfSymbolicLinkAtPath:ln] isEqual:mac], "the synced folder: a link to its Mac folder");
    CHECK([[self remoteForLocal:rd] isEqual:@"Readme.md"] && [[self remoteForLocal:[mac stringByAppendingPathComponent:@"x.txt"]] isEqual:[T stringByAppendingPathComponent:@"x.txt"]],
          "Mac paths map to Nextcloud paths (the mirror and synced folders)");
    [self showPrefs:nil]; [prefs showTab:@"finder"];
    v = [[prefs window] contentView]; [v display];
    NBSnapshot(v, [self snap:@"prefs-finder.png"]);
    CHECK([[prefs mirrorCheck] state] == NSOnState && findText(v, [[self snap:@"NC"] stringByAbbreviatingWithTildeInPath]) != nil, "Preferences > Finder: on, and where");
    [[prefs window] orderOut:nil];
    CHECK([[self menuText] rangeOfString:@"Open Nextcloud in the Finder"].location != NSNotFound, "menu: Open Nextcloud in the Finder");
    setenv("NEXTBRIDGE_CM_DIR", [[self snap:@"CMI"] fileSystemRepresentation], 1);
    [self installFinderPlugin];
    CHECK([[NSFileManager defaultManager] fileExistsAtPath:[self snap:@"CMI/NextBridge.plugin/Contents/MacOS/NBFinder"]], "the Finder plugin installs into Contextual Menu Items");
    [self application:NSApp openFiles:[NSArray arrayWithObject:rd]];        /* the Finder's double-click */
    CHECK([fetching containsObject:rd], "opening a placeholder downloads it");
    return YES; }
  case 21: {
    NSString *rd = [[self snap:@"NC"] stringByAppendingPathComponent:@"Readme.md"];
    NSDictionary *a = [[NSFileManager defaultManager] fileAttributesAtPath:rd traverseLink:NO];
    if ([fetching count]) return NO;
    CHECK([a fileSize] > 0 && [[a objectForKey:NSFileHFSTypeCode] unsignedLongValue] != 'NBph', "the real file is there, the placeholder type gone");
    [self getURL:[self uiURL:[@"nextbridge://free?path=" stringByAppendingString:[rd stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding]]] withReplyEvent:nil];
    return YES; }
  case 22: {
    NSString *rd = [[self snap:@"NC"] stringByAppendingPathComponent:@"Readme.md"]; int r;
    NSDictionary *a = [[NSFileManager defaultManager] fileAttributesAtPath:rd traverseLink:NO];
    if (!(r = ([a fileSize] == 0 && [[a objectForKey:NSFileHFSTypeCode] unsignedLongValue] == 'NBph'))) { if (waited < 30) return NO; }
    CHECK(r, "nextbridge://free (the right-click item): a placeholder again");
    [self getURL:[self uiURL:[@"nextbridge://show?path=" stringByAppendingString:[rd stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding]]] withReplyEvent:nil];
    return YES; }
  case 23: {
    int r = [[browser table] selectedRow];
    if ([browser loading] || r < 0) { if (waited < 30) return NO; }
    CHECK(r >= 0 && [[[[browser items] objectAtIndex:r] objectForKey:@"name"] isEqual:@"Readme.md"] && [[browser path] isEqual:@""],
          "nextbridge://show: the window, at the file");
    [[browser window] orderOut:nil];
    [NBTask run:engine args:[NSArray arrayWithObjects:@"-p", @"mirror", @"off", nil] input:nil target:self line:NULL done:@selector(uiMirrorOff:) tag:@"mirror"];
    return YES; }
  case 24:    /* the Nextcloud disk */
    [drive connect];
    return YES;
  case 25: {
    NSView *v; NSString *mp = [drive path], *f = [[mp stringByAppendingPathComponent:T] stringByAppendingPathComponent:@"from-the-disk.txt"];
    if ([drive busy] || (![drive connected] && ![drive problem])) return NO;
    CHECK([drive connected] && [[mp lastPathComponent] hasPrefix:@"Nextcloud"],
          "the Nextcloud disk connects (a volume named Nextcloud)");
    if (![drive connected]) { printf("       (%s)\n", [[drive problem] UTF8String]); [self finishUITest]; return YES; }
    CHECK([[NSFileManager defaultManager] fileExistsAtPath:[mp stringByAppendingPathComponent:@"Readme.md"]] &&
          [[NSFileManager defaultManager] fileExistsAtPath:[mp stringByAppendingPathComponent:T]], "it shows Nextcloud's files and folders");
    CHECK([@"written on the Nextcloud disk\n" writeToFile:f atomically:NO] &&
          [[NSString stringWithContentsOfFile:f] isEqual:@"written on the Nextcloud disk\n"], "a file written on it reads back");
    CHECK([[self menuText] rangeOfString:@"Eject Nextcloud Disk"].location != NSNotFound, "menu: Open / Eject Nextcloud Disk");
    [self showPrefs:nil]; [prefs showTab:@"finder"];
    v = [[prefs window] contentView]; [v display];
    NBSnapshot(v, [self snap:@"prefs-finder-disk.png"]);
    CHECK([[[prefs driveButton] title] isEqual:@"Eject"] && onScreen([prefs driveButton]) && findText(v, @"Connect it when NextBridge opens"),
          "Preferences > Finder: the Nextcloud disk (Eject, at launch, cache size)");
    [[prefs window] orderOut:nil];
    [drive eject];
    return YES; }
  case 26:
    if ([drive busy]) return NO;
    CHECK(![drive connected] && ![drive path], "Eject: the disk goes");
    [self browse:nil]; [browser go:T];
    return YES;
  case 27:
    if ([browser loading] || (rowNamed([browser items], @"from-the-disk.txt") < 0 && waited < 10)) return NO;
    CHECK(rowNamed([browser items], @"from-the-disk.txt") >= 0 && rowNamed([browser items], @"._from-the-disk.txt") < 0,
          "and the file written on it is in Nextcloud (its ._ file isn't)");
    [[browser window] orderOut:nil];
    return YES;
  case 28: {  /* settings */
    NSString *app = [[NSBundle mainBundle] bundlePath];
    [NBNotifier setEnabled:NO forType:NBNoteLinkReady];
    CHECK(![NBNotifier isEnabled:NBNoteLinkReady] && [NBNotifier isEnabled:NBNoteFailed], "notes switch off one type at a time");
    [NBNotifier setEnabled:YES forType:NBNoteLinkReady];
    [NBLoginItem setEnabled:YES forPath:app];
    CHECK([NBLoginItem isEnabledForPath:app], "open at login: on (test login domain)");
    [NBLoginItem setEnabled:NO forPath:app];
    [account release]; account = nil;
    [NBTask run:engine args:[NSArray arrayWithObjects:@"-p", @"remove", nil] input:nil target:self line:NULL done:@selector(uiSignedOut:) tag:@"remove"];
    return YES; }
  case 29: {
    NSView *v;
    if (!account) return NO;
    CHECK(![self signedIn], "signed out");
    [self showPrefs:nil]; [prefs showTab:@"account"];
    v = [[prefs window] contentView]; [v display];
    NBSnapshot(v, [self snap:@"prefs-signedout.png"]);
    CHECK(findText(v, @"Not signed in") != nil, "Preferences: \"Not signed in\"");
    CHECK([[self menuText] rangeOfString:U("Sign In" NB_ELLIPSIS)].location != NSNotFound, "menu: Sign In...");
    return YES; }
  }
  [self finishUITest];
  return YES;
}
- (void)uiSignedOut:(NBTask *)t { (void)t; [self refreshStatus]; }
- (void)uiMirrorOn:(NBTask *)t {
  if ([t status]) { CHECK(NO, "mirror on"); [self finishUITest]; }
  [NBTask run:engine args:[NSArray arrayWithObjects:@"-p", @"mirror-sync", nil] input:nil target:self line:NULL done:@selector(uiMirrorPass:) tag:@"mirror"];
}
- (void)uiMirrorPass:(NBTask *)t { if ([t status]) printf("  (mirror-sync: %s)\n", [[t errorText] UTF8String]); mirrorPassed = YES; [self refreshFolders]; }
- (void)uiMirrorOff:(NBTask *)t { (void)t; [self refreshFolders]; }
- (NSAppleEventDescriptor *)uiURL:(NSString *)u {
  NSAppleEventDescriptor *ev = [NSAppleEventDescriptor appleEventWithEventClass:kInternetEventClass eventID:kAEGetURL targetDescriptor:nil
                                                                       returnID:kAutoGenerateReturnID transactionID:kAnyTransactionID];
  [ev setParamDescriptor:[NSAppleEventDescriptor descriptorWithString:u] forKeyword:keyDirectObject];
  return ev;
}

- (void)uiTick {
  if ([self uiStep]) { step++; waited = 0; }
  else if ((waited += 0.5) > 180) { CHECK(NO, "a step timed out"); [self finishUITest]; }
  [self performSelector:@selector(uiTick) withObject:nil afterDelay:0.5];
}
- (void)runUITest {
  printf("uitest: %s\n", [uiTestDir UTF8String]); fflush(stdout);
  [self uiTick];
}
@end
