#import "NBBrowser.h"
#import "NBController.h"
#import "NBServe.h"
#import "NBFolders.h"
#import "NBNotifier.h"
#import "NBUI.h"

static const int kShareDays[] = { 0, 1, 7, 30 };

static NSString *joinPath(NSString *a, NSString *b) { return [a length] ? [a stringByAppendingPathComponent:b] : b; }
static NSString *freeLocal(NSString *dir, NSString *name) {
  NSString *p = [dir stringByAppendingPathComponent:name], *ext = [name pathExtension], *base = [ext length] ? [name stringByDeletingPathExtension] : name; int n;
  for (n = 2; [[NSFileManager defaultManager] fileExistsAtPath:p] && n < 1000; n++)
    p = [dir stringByAppendingPathComponent:[ext length] ? [NSString stringWithFormat:@"%@ %d.%@", base, n, ext] : [NSString stringWithFormat:@"%@ %d", base, n]];
  return p;
}

/* ---- photo previews ---- */
enum { kRowPx = 64, kPanelPx = 512 };
static BOOL isPhoto(NSDictionary *it) {
  NSString *t = [it objectForKey:@"ctype"], *x;
  if ([[it objectForKey:@"dir"] boolValue] || ![[it objectForKey:@"fileid"] length]) return NO;
  if ([t length]) return [t hasPrefix:@"image/"];
  x = [[[it objectForKey:@"name"] pathExtension] lowercaseString];
  return [[NSArray arrayWithObjects:@"jpg", @"jpeg", @"png", @"gif", @"tif", @"tiff", @"heic", @"webp", @"bmp", nil] containsObject:x];
}
static NSString *thumbDir(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/NextBridge/Thumbs"]; }
static NSString *thumbKey(NSDictionary *it, int px) {   /* a new version (new etag) gets a new preview */
  NSMutableString *e = [NSMutableString string]; NSString *t = [it objectForKey:@"etag"]; unsigned i;
  for (i = 0; i < [t length] && [e length] < 40; i++) { unichar c = [t characterAtIndex:i]; if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) [e appendFormat:@"%C", c]; }
  return [NSString stringWithFormat:@"%@-%@-%d", [it objectForKey:@"fileid"], e, px];
}
static NSString *thumbFile(NSString *key) { return [thumbDir() stringByAppendingPathComponent:[key stringByAppendingString:@".img"]]; }
static NSImage *fitted(NSImage *img, float box) {       /* sized to fit box x box, its shape kept */
  NSImageRep *r = [[img representations] count] ? [[img representations] objectAtIndex:0] : nil;
  float w = r ? [r pixelsWide] : [img size].width, h = r ? [r pixelsHigh] : [img size].height, k;
  if (w <= 0 || h <= 0) return img;
  k = box / (w > h ? w : h); if (k > 1 && box <= 64) k = 1;
  [img setScalesWhenResized:YES]; [img setSize:NSMakeSize(w * k, h * k)];
  return img;
}

/* the list: the space bar opens and closes the Preview panel, like the Finder's Quick Look */
@interface NBBrowserTable : NSTableView
@end
@implementation NBBrowserTable
- (void)keyDown:(NSEvent *)ev {
  if ([[ev charactersIgnoringModifiers] isEqual:@" "] && [[self delegate] respondsToSelector:@selector(togglePreview:)]) { [(id)[self delegate] togglePreview:self]; return; }
  [super keyDown:ev];
}
@end

@interface NBBrowser (Private)
- (void)buttons;
- (void)transferShown;
- (void)get:(NSString *)remote to:(NSString *)local open:(BOOL)openIt size:(long long)size;
- (void)fetch:(NSDictionary *)it into:(NSString *)dir as:(NSString *)local;
- (void)linked:(NSString *)status info:(NSString *)msg;
- (void)listTrash;
- (void)pumpThumbs;
- (void)previewShown;
- (void)thumbDone:(NSDictionary *)r status:(NSString *)status info:(NSString *)msg;
@end

@implementation NBBrowser

- (id)initWithController:(NBController *)c {
  if ((self = [super init])) {
    controller = c;
    nav = [[NBServe alloc] initWithController:c];
    xfer = [[NBServe alloc] initWithController:c];
    thumbs = [[NBServe alloc] initWithController:c];
    thumbImages = [[NSMutableDictionary alloc] init]; thumbFailed = [[NSMutableSet alloc] init];
    items = [[NSMutableArray alloc] init]; incoming = [[NSMutableArray alloc] init]; history = [[NSMutableArray alloc] init];
    path = [@"" retain];
  }
  return self;
}
- (void)dealloc {
  [NSObject cancelPreviousPerformRequestsWithTarget:self];
  [nav stop]; [xfer stop]; [thumbs stop]; [nav release]; [xfer release]; [thumbs release];
  [thumbImages release]; [thumbFailed release]; [previewPanel release];
  [window release]; [items release]; [incoming release]; [history release]; [path release]; [selectAfter release];
  [lastDownloadDir release]; [shareSheet release]; [sharePath release];
  [super dealloc];
}
- (NSWindow *)window { return window; }
- (NSArray *)items { return items; }
- (NSString *)path { return path; }
- (BOOL)loading { return [nav busy]; }
- (BOOL)transferring { return [xfer busy]; }
- (NSTableView *)table { return table; }

/* ---- the window ---- */
- (void)build {
  NSView *v; NSScrollView *sv; NSTableColumn *c; float W = 700, H = 480;
  window = NBWindow(W, H, @"NextBridge", YES, self);
  [window setMinSize:NSMakeSize(640, 320)];
  v = [window contentView];
  backButton = NBButton(v, NSMakeRect(12, H - 40, 70, 32), U("\xe2\x97\x80 Back"), self, @selector(back:));
  [backButton setAutoresizingMask:NSViewMinYMargin];
  pathPopup = NBPopUp(v, NSMakeRect(86, H - 37, 330, 26), [NSArray array], self, @selector(pathChosen:));
  [pathPopup setAutoresizingMask:NSViewMinYMargin];
  spin = [[[NSProgressIndicator alloc] initWithFrame:NSMakeRect(424, H - 32, 16, 16)] autorelease];
  [spin setStyle:NSProgressIndicatorSpinningStyle]; [spin setControlSize:NSSmallControlSize]; [spin setDisplayedWhenStopped:NO];
  [spin setAutoresizingMask:NSViewMinYMargin]; [v addSubview:spin];
  { NSButton *r = NBButton(v, NSMakeRect(W - 102, H - 40, 90, 32), @"Reload", self, @selector(reload:)); [r setAutoresizingMask:NSViewMinYMargin | NSViewMinXMargin]; }

  sv = [[[NSScrollView alloc] initWithFrame:NSMakeRect(12, 116, W - 24, H - 164)] autorelease];
  [sv setHasVerticalScroller:YES]; [sv setBorderType:NSBezelBorder]; [sv setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
  table = [[[NBBrowserTable alloc] initWithFrame:[[sv contentView] bounds]] autorelease];
  c = [[[NSTableColumn alloc] initWithIdentifier:@"icon"] autorelease];
  { NSImageCell *ic = [[[NSImageCell alloc] init] autorelease]; [ic setImageScaling:NSScaleNone]; [c setDataCell:ic]; } [c setWidth:20]; [c setMinWidth:20]; [c setMaxWidth:20]; [c setEditable:NO];
  [[c headerCell] setStringValue:@""];
  [table addTableColumn:c];
  c = [[[NSTableColumn alloc] initWithIdentifier:@"name"] autorelease];
  [[c headerCell] setStringValue:@"Name"]; [c setWidth:380]; [c setEditable:NO]; [c setResizingMask:NSTableColumnAutoresizingMask]; [table addTableColumn:c];
  c = [[[NSTableColumn alloc] initWithIdentifier:@"size"] autorelease];
  [[c headerCell] setStringValue:@"Size"]; [c setWidth:90]; [c setEditable:NO]; [[c dataCell] setAlignment:NSRightTextAlignment]; [table addTableColumn:c];
  c = [[[NSTableColumn alloc] initWithIdentifier:@"date"] autorelease];
  [[c headerCell] setStringValue:@"Modified"]; [c setWidth:150]; [c setEditable:NO]; [table addTableColumn:c];
  [table setDataSource:self]; [table setDelegate:self];
  [table setAllowsMultipleSelection:YES];
  [table setTarget:self]; [table setDoubleAction:@selector(open:)];
  [table registerForDraggedTypes:[NSArray arrayWithObject:NSFilenamesPboardType]];
  [table setDraggingSourceOperationMask:NSDragOperationCopy forLocal:NO];
  [sv setDocumentView:table]; [v addSubview:sv];

  downloadButton = NBButton(v, NSMakeRect(8, 76, 112, 32), U("Download" NB_ELLIPSIS), self, @selector(download:));
  uploadButton = NBButton(v, NSMakeRect(118, 76, 104, 32), U("Upload" NB_ELLIPSIS), self, @selector(upload:));
  newFolderButton = NBButton(v, NSMakeRect(220, 76, 108, 32), @"New Folder", self, @selector(newFolder:));
  renameButton = NBButton(v, NSMakeRect(326, 76, 100, 32), U("Rename" NB_ELLIPSIS), self, @selector(rename:));
  deleteButton = NBButton(v, NSMakeRect(424, 76, 84, 32), @"Delete", self, @selector(delete:));
  shareButton = NBButton(v, NSMakeRect(506, 76, 120, 32), U("Share Link" NB_ELLIPSIS), self, @selector(share:));
  syncButton = NBButton(v, NSMakeRect(8, 44, 210, 32), U("Sync with a Mac Folder" NB_ELLIPSIS), self, @selector(syncFolder:));
  trashButton = NBButton(v, NSMakeRect(216, 44, 120, 32), @"Deleted Files", self, @selector(showTrash:));
  previewButton = NBButton(v, NSMakeRect(334, 44, 90, 32), @"Preview", self, @selector(togglePreview:));
  restoreButton = NBButton(v, NSMakeRect(8, 76, 100, 32), @"Restore", self, @selector(restore:));
  purgeButton = NBButton(v, NSMakeRect(106, 76, 160, 32), @"Delete Permanently", self, @selector(purge:));
  [restoreButton setHidden:YES]; [purgeButton setHidden:YES];
  statusLabel = NBLabel(v, NSMakeRect(432, 52, W - 444, 16), @"", 11, NO);
  [statusLabel setAutoresizingMask:NSViewWidthSizable];
  xferBar = [[[NSProgressIndicator alloc] initWithFrame:NSMakeRect(14, 14, 200, 14)] autorelease];
  [xferBar setStyle:NSProgressIndicatorBarStyle]; [xferBar setIndeterminate:NO]; [xferBar setDisplayedWhenStopped:NO];
  [v addSubview:xferBar];
  xferLabel = NBLabel(v, NSMakeRect(222, 12, W - 330, 16), @"", 11, NO);
  [xferLabel setAutoresizingMask:NSViewWidthSizable];
  cancelButton = NBButton(v, NSMakeRect(W - 100, 4, 90, 32), @"Cancel", self, @selector(cancelTransfers:));
  [cancelButton setAutoresizingMask:NSViewMinXMargin];
  [window setFrameAutosaveName:@"NextBridgeBrowser"];
  [self buttons];
  [self transferShown];
  [NSThread detachNewThreadSelector:@selector(trimThumbs:) toTarget:[self class] withObject:nil];
}
/* the previews kept on this Mac: up to 200 MB, the oldest go first */
static int byOldest(id a, id b, void *x) { (void)x; return [[a objectAtIndex:0] compare:[b objectAtIndex:0]]; }
+ (void)trimThumbs:(id)x {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init]; NSFileManager *fm = [NSFileManager defaultManager];
  NSString *d = thumbDir(); NSArray *names = [fm directoryContentsAtPath:d]; NSMutableArray *all = [NSMutableArray array];
  unsigned i; long long total = 0; (void)x;
  for (i = 0; i < [names count]; i++) {
    NSString *p = [d stringByAppendingPathComponent:[names objectAtIndex:i]]; NSDictionary *a = [fm fileAttributesAtPath:p traverseLink:NO];
    if (!a) continue;
    total += [a fileSize];
    [all addObject:[NSArray arrayWithObjects:[a fileModificationDate], p, [NSNumber numberWithLongLong:[a fileSize]], nil]];
  }
  if (total > 200LL << 20) {
    [all sortUsingFunction:byOldest context:NULL];
    for (i = 0; i < [all count] && total > 150LL << 20; i++) {
      [fm removeFileAtPath:[[all objectAtIndex:i] objectAtIndex:1] handler:nil];
      total -= NBLongLong([[all objectAtIndex:i] objectAtIndex:2]);
    }
  }
  [pool release];
}

- (void)show {
  if (!window) { [self build]; [self go:@""]; }
  [NSApp activateIgnoringOtherApps:YES];
  [window makeKeyAndOrderFront:nil];
}
- (void)windowWillClose:(NSNotification *)n {
  if ([n object] != window) return;                                  /* (the Preview panel) */
  if (![xfer busy]) [nav stop];                                       /* transfers carry on */
  [previewPanel orderOut:nil]; [thumbs stop]; thumbBusy = NO;
  [thumbImages removeAllObjects]; [thumbFailed removeAllObjects];
}   /* transfers carry on */

/* ---- selection ---- */
- (NSArray *)selected {
  NSMutableArray *a = [NSMutableArray array]; NSIndexSet *s = [table selectedRowIndexes]; unsigned i;
  for (i = [s firstIndex]; i != NSNotFound; i = [s indexGreaterThanIndex:i]) if (i < [items count]) [a addObject:[items objectAtIndex:i]];
  return a;
}
- (void)buttons {
  int n = [[self selected] count]; BOOL one = n == 1; NSArray *normal;
  unsigned k;
  normal = [NSArray arrayWithObjects:downloadButton, uploadButton, newFolderButton, renameButton, deleteButton, shareButton, syncButton, nil];
  for (k = 0; k < [normal count]; k++) [[normal objectAtIndex:k] setHidden:trash];
  [restoreButton setHidden:!trash]; [purgeButton setHidden:!trash];
  [restoreButton setEnabled:n > 0]; [purgeButton setEnabled:n > 0];
  [trashButton setEnabled:!trash];
  [backButton setEnabled:[history count] > 0];
  [downloadButton setEnabled:n > 0];
  [renameButton setEnabled:one];
  [deleteButton setEnabled:n > 0];
  [shareButton setEnabled:one];
  [syncButton setEnabled:(one && [[[[self selected] objectAtIndex:0] objectForKey:@"dir"] boolValue]) || (!n && [path length])];
  [previewButton setHidden:trash];
  [previewButton setEnabled:one && isPhoto([[self selected] objectAtIndex:0])];
}
- (void)tableViewSelectionDidChange:(NSNotification *)n { (void)n; [self buttons]; [self previewShown]; }

/* ---- listing ---- */
- (void)pathMenu {
  NSArray *parts = [path length] ? [path pathComponents] : [NSArray array]; int i; NSString *acc = @"";
  NSMutableArray *menu = [NSMutableArray array];
  [menu addObject:[NSArray arrayWithObjects:@"Nextcloud", @"", nil]];
  for (i = 0; i < (int)[parts count]; i++) { acc = joinPath(acc, [parts objectAtIndex:i]); [menu addObject:[NSArray arrayWithObjects:[parts objectAtIndex:i], acc, nil]]; }
  [pathPopup removeAllItems];
  for (i = (int)[menu count] - 1; i >= 0; i--) {                     /* the current folder first, like the Finder */
    [pathPopup addItemWithTitle:[[menu objectAtIndex:i] objectAtIndex:0]];
    [[pathPopup lastItem] setRepresentedObject:[[menu objectAtIndex:i] objectAtIndex:1]];
    [[pathPopup lastItem] setImage:[[NSWorkspace sharedWorkspace] iconForFileType:NSFileTypeForHFSTypeCode('fldr')]];
    [[[pathPopup lastItem] image] setSize:NSMakeSize(16, 16)];
  }
  [[pathPopup menu] addItem:[NSMenuItem separatorItem]];
  [pathPopup addItemWithTitle:@"Deleted Files"]; [[pathPopup lastItem] setRepresentedObject:@"\n trash"];
  if (trash) { [pathPopup insertItemWithTitle:@"Deleted Files" atIndex:0]; [[pathPopup itemAtIndex:0] setRepresentedObject:@"\n trash"]; }
  [pathPopup selectItemAtIndex:0];
  if (trash) { [window setTitle:[NSString stringWithFormat:U("Deleted Files " NB_DASH " NextBridge")]]; return; }
  [window setTitle:[NSString stringWithFormat:U("%@ " NB_DASH " NextBridge"), [path length] ? [path lastPathComponent] : @"Nextcloud"]];
}
- (void)list {
  [items removeAllObjects]; [incoming removeAllObjects];
  [table reloadData]; [table deselectAll:nil];
  [statusLabel setStringValue:U("Loading" NB_ELLIPSIS)];
  [spin startAnimation:nil];
  [nav cancelAll];
  [nav send:[NSArray arrayWithObjects:@"LS", path, nil] extra:[NSDictionary dictionaryWithObjectsAndKeys:@"ls", @"kind", path, @"path", nil] target:self];
}
- (void)go:(NSString *)folder {
  if (!window) [self build];
  if (trash) { trash = NO; [history addObject:@"\n trash"]; }
  else if (![folder isEqual:path]) { [history addObject:path]; while ([history count] > 50) [history removeObjectAtIndex:0]; }
  [path release]; path = [folder copy];
  [self pathMenu];
  [self list];
  [self buttons];
}
- (void)showPath:(NSString *)remote {
  [self show];
  [selectAfter release]; selectAfter = [[remote lastPathComponent] copy];
  [self go:[remote stringByDeletingLastPathComponent]];
}
- (void)sharePath:(NSString *)remote { shareAfter = YES; [self showPath:remote]; }
- (void)back:(id)s {
  NSString *p;
  (void)s;
  if (![history count]) return;
  p = [[[history lastObject] retain] autorelease]; [history removeLastObject];
  if ([p isEqual:@"\n trash"]) { trash = YES; [self pathMenu]; [self listTrash]; [self buttons]; return; }
  trash = NO;
  [path release]; path = [p copy];
  [self pathMenu]; [self list]; [self buttons];
}
- (void)pathChosen:(id)s {
  NSString *p = [[pathPopup selectedItem] representedObject]; (void)s;
  if ([p isEqual:@"\n trash"]) { if (!trash) [self showTrash:nil]; return; }
  [self go:p];
}
- (void)reload:(id)s { (void)s; if (trash) [self listTrash]; else [self list]; }

static int byDeleted(id a, id b, void *x) {             /* newest first */
  long ta = [[a objectForKey:@"mtime"] longValue], tb = [[b objectForKey:@"mtime"] longValue]; (void)x;
  return ta > tb ? NSOrderedAscending : ta < tb ? NSOrderedDescending : NSOrderedSame;
}
static int byName(id a, id b, void *x) {
  int da = [[a objectForKey:@"dir"] boolValue], db = [[b objectForKey:@"dir"] boolValue]; (void)x;
  if (da != db) return da ? NSOrderedAscending : NSOrderedDescending;
  return [[a objectForKey:@"name"] localizedCaseInsensitiveCompare:[b objectForKey:@"name"]];
}
- (void)listed:(NSDictionary *)r status:(NSString *)status info:(NSArray *)f {
  unsigned i; long long total = 0; int files = 0, dirs = 0;
  [spin stopAnimation:nil];
  if ([[r objectForKey:@"kind"] isEqual:@"trash"] != trash) return;   /* (moved on meanwhile) */
  if (!trash && ![[r objectForKey:@"path"] isEqual:path]) return;
  if (![status isEqual:@"OK"]) { [statusLabel setStringValue:[f count] ? [f objectAtIndex:0] : @"Couldn't list this folder."]; return; }
  [items setArray:[incoming sortedArrayUsingFunction:trash ? byDeleted : byName context:NULL]];
  [[[table tableColumnWithIdentifier:@"date"] headerCell] setStringValue:trash ? @"Deleted" : @"Modified"];
  [[table headerView] setNeedsDisplay:YES];
  [incoming removeAllObjects];
  photoRows = NO;
  for (i = 0; i < [items count] && !photoRows; i++) if (isPhoto([items objectAtIndex:i])) photoRows = YES;
  { NSTableColumn *ic = [table tableColumnWithIdentifier:@"icon"]; float w = photoRows ? 40 : 20;
    [table setRowHeight:photoRows ? 36 : 17];
    [ic setMinWidth:w]; [ic setMaxWidth:w]; [ic setWidth:w]; }
  [table reloadData];
  for (i = 0; i < [items count]; i++) {
    NSDictionary *it = [items objectAtIndex:i];
    if ([[it objectForKey:@"dir"] boolValue]) dirs++; else files++;
    total += [[it objectForKey:@"size"] longLongValue];
    if (selectAfter && [[it objectForKey:@"name"] isEqual:selectAfter]) { [table selectRow:i byExtendingSelection:NO]; [table scrollRowToVisible:i]; }
  }
  [selectAfter release]; selectAfter = nil;
  if (shareAfter) { shareAfter = NO; if ([table selectedRow] >= 0) [self performSelector:@selector(share:) withObject:nil afterDelay:0]; }
  [statusLabel setStringValue:trash ? [NSString stringWithFormat:@"%u deleted items, %@ (kept for a while)", (unsigned)[items count], NBSize(total)]
                                   : [NSString stringWithFormat:@"%d folders, %d files, %@", dirs, files, NBSize(total)]];
  [self buttons];
}

/* ---- the table ---- */
- (int)numberOfRowsInTableView:(NSTableView *)t { (void)t; return (int)[items count]; }
- (id)tableView:(NSTableView *)t objectValueForTableColumn:(NSTableColumn *)c row:(int)r {
  NSDictionary *it = [items objectAtIndex:(unsigned)r]; NSString *k = [c identifier]; (void)t;
  if ([k isEqual:@"icon"]) {
    NSImage *img = [self thumbnailForRow:r];
    if (img) return img;
    if (!trash && isPhoto(it) && ![thumbFailed containsObject:thumbKey(it, kRowPx)] && !thumbPumpQueued) {
      thumbPumpQueued = YES; [self performSelector:@selector(pumpThumbs) withObject:nil afterDelay:0.05];
    }
    img = [[[[NSWorkspace sharedWorkspace] iconForFileType:[[it objectForKey:@"dir"] boolValue] ? NSFileTypeForHFSTypeCode('fldr') : [[it objectForKey:@"name"] pathExtension]] copy] autorelease];
    [img setScalesWhenResized:YES];
    [img setSize:photoRows ? NSMakeSize(32, 32) : NSMakeSize(16, 16)];
    return img;
  }
  if ([k isEqual:@"name"]) {
    if ([it objectForKey:@"original"]) {
      NSString *from = [[it objectForKey:@"original"] stringByDeletingLastPathComponent];
      return [NSString stringWithFormat:@"%@   (from %@)", [it objectForKey:@"name"], [from length] ? from : @"the top"];
    }
    return [it objectForKey:@"name"];
  }
  if ([k isEqual:@"size"]) return [[it objectForKey:@"dir"] boolValue] && [[it objectForKey:@"size"] longLongValue] <= 0 ? @"" : NBSize([[it objectForKey:@"size"] longLongValue]);
  { long t2 = [[it objectForKey:@"mtime"] longValue];
    return t2 ? NBShortTime(t2) : @""; }
}
- (void)open:(id)s {
  NSDictionary *it; int r = [table clickedRow]; (void)s;
  if (r < 0 || r >= (int)[items count] || trash) return;
  it = [items objectAtIndex:(unsigned)r];
  if ([[it objectForKey:@"dir"] boolValue]) { [self go:[it objectForKey:@"path"]]; return; }
  { NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir attributes:nil];
    [self get:[it objectForKey:@"path"] to:freeLocal(dir, [it objectForKey:@"name"]) open:YES size:[[it objectForKey:@"size"] longLongValue]]; }
}

/* drag out: file promises, fetched into the folder they're dropped in */
- (BOOL)tableView:(NSTableView *)t writeRowsWithIndexes:(NSIndexSet *)rows toPasteboard:(NSPasteboard *)pb {
  NSMutableArray *types = [NSMutableArray array]; unsigned i; (void)t;
  for (i = [rows firstIndex]; i != NSNotFound; i = [rows indexGreaterThanIndex:i]) {
    NSDictionary *it = [items objectAtIndex:i];
    [types addObject:[[it objectForKey:@"dir"] boolValue] ? NSFileTypeForHFSTypeCode('fldr') : ([[[it objectForKey:@"name"] pathExtension] length] ? [[it objectForKey:@"name"] pathExtension] : @"")];
  }
  [pb declareTypes:[NSArray arrayWithObject:NSFilesPromisePboardType] owner:self];
  [pb setPropertyList:types forType:NSFilesPromisePboardType];
  return YES;
}
- (NSArray *)tableView:(NSTableView *)t namesOfPromisedFilesDroppedAtDestination:(NSURL *)dest forDraggedRowsWithIndexes:(NSIndexSet *)rows {
  NSMutableArray *names = [NSMutableArray array]; unsigned i; (void)t;
  for (i = [rows firstIndex]; i != NSNotFound; i = [rows indexGreaterThanIndex:i]) {
    NSDictionary *it = [items objectAtIndex:i]; NSString *to = freeLocal([dest path], [it objectForKey:@"name"]);
    [names addObject:[to lastPathComponent]];
    [self fetch:it into:[dest path] as:to];
  }
  return names;
}
/* drag in: uploads (onto a folder row: into that folder) */
- (NSDragOperation)tableView:(NSTableView *)t validateDrop:(id <NSDraggingInfo>)info proposedRow:(int)row proposedDropOperation:(NSTableViewDropOperation)op {
  if ([info draggingSource] == table || ![[[info draggingPasteboard] types] containsObject:NSFilenamesPboardType]) return NSDragOperationNone;
  if (row >= 0 && row < (int)[items count] && op == NSTableViewDropOn && [[[items objectAtIndex:(unsigned)row] objectForKey:@"dir"] boolValue]) return NSDragOperationCopy;
  [t setDropRow:-1 dropOperation:NSTableViewDropOn];
  return NSDragOperationCopy;
}
- (BOOL)tableView:(NSTableView *)t acceptDrop:(id <NSDraggingInfo>)info row:(int)row dropOperation:(NSTableViewDropOperation)op {
  NSArray *files = [[info draggingPasteboard] propertyListForType:NSFilenamesPboardType]; NSString *into = path; (void)t;
  if (row >= 0 && row < (int)[items count] && op == NSTableViewDropOn && [[[items objectAtIndex:(unsigned)row] objectForKey:@"dir"] boolValue])
    into = [[items objectAtIndex:(unsigned)row] objectForKey:@"path"];
  if (![files count]) return NO;
  [self uploadPaths:files into:into];
  return YES;
}

/* ---- transfers ---- */
- (void)transferShown {
  NSDictionary *c = [xfer current]; BOOL busy = [xfer busy];
  [cancelButton setHidden:!busy];
  if (!busy) {
    [xferBar stopAnimation:nil]; [xferBar setHidden:YES];
    [xferLabel setStringValue:xferDone || xferFailed ? [NSString stringWithFormat:@"%d done%@", xferDone, xferFailed ? [NSString stringWithFormat:@", %d didn't work", xferFailed] : @""] : @""];
    return;
  }
  [xferBar setHidden:NO];
  [xferLabel setStringValue:[NSString stringWithFormat:@"%@ %@%@", [[c objectForKey:@"kind"] isEqual:@"put"] ? @"Uploading" : @"Downloading",
                            c ? [c objectForKey:@"name"] : @"", [xfer waiting] ? [NSString stringWithFormat:@" (%u more)", [xfer waiting]] : @""]];
}
- (void)get:(NSString *)remote to:(NSString *)local open:(BOOL)openIt size:(long long)size {
  if (![xfer busy]) xferDone = xferFailed = 0;
  [xfer send:[NSArray arrayWithObjects:@"GET", remote, local, nil]
       extra:[NSDictionary dictionaryWithObjectsAndKeys:@"get", @"kind", [local lastPathComponent], @"name", local, @"local",
              [NSNumber numberWithBool:openIt], @"open", [NSNumber numberWithLongLong:size], @"size", nil] target:self];
  [self transferShown];
}
/* a file, or a folder whole (listed on the transfer line, so it comes down in order) */
- (void)fetch:(NSDictionary *)it into:(NSString *)dir as:(NSString *)local {
  if (![[it objectForKey:@"dir"] boolValue]) { [self get:[it objectForKey:@"path"] to:local open:NO size:[[it objectForKey:@"size"] longLongValue]]; return; }
  [[NSFileManager defaultManager] createDirectoryAtPath:local attributes:nil];
  [xfer send:[NSArray arrayWithObjects:@"LS", [it objectForKey:@"path"], nil]
       extra:[NSDictionary dictionaryWithObjectsAndKeys:@"tree", @"kind", [it objectForKey:@"path"], @"path", local, @"local",
              [it objectForKey:@"name"], @"name", [NSMutableArray array], @"kids", nil] target:self];
  [self transferShown];
}
- (void)uploadPaths:(NSArray *)local into:(NSString *)folder {
  unsigned i;
  if (![xfer busy]) xferDone = xferFailed = 0;
  for (i = 0; i < [local count]; i++)
    [xfer send:[NSArray arrayWithObjects:@"PUT", [local objectAtIndex:i], folder ? folder : @"", @"ask", nil]
         extra:[NSDictionary dictionaryWithObjectsAndKeys:@"put", @"kind", [[local objectAtIndex:i] lastPathComponent], @"name",
                [local objectAtIndex:i], @"local", folder ? folder : @"", @"folder", nil] target:self];
  [self transferShown];
}
- (void)cancelTransfers:(id)s { (void)s; [xfer cancelAll]; }

- (void)serve:(NBServe *)s item:(NSArray *)f request:(NSDictionary *)r {
  NSDictionary *it;
  if ([f count] < 5) return;
  if ([[r objectForKey:@"kind"] isEqual:@"trash"] && [f count] >= 6) {
    [incoming addObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithBool:[[f objectAtIndex:0] isEqual:@"1"]], @"dir",
      [NSNumber numberWithLongLong:NBLongLong([f objectAtIndex:1])], @"size", [NSNumber numberWithLong:[[f objectAtIndex:2] intValue]], @"mtime",
      [f objectAtIndex:3], @"href", [f objectAtIndex:4], @"name", [f objectAtIndex:5], @"original", nil]];
    return;
  }
  it = [NSDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithBool:[[f objectAtIndex:0] isEqual:@"1"]], @"dir",
        [NSNumber numberWithLongLong:NBLongLong([f objectAtIndex:1])], @"size", [NSNumber numberWithLong:[[f objectAtIndex:2] intValue]], @"mtime",
        [f objectAtIndex:3], @"fileid", [f objectAtIndex:4], @"name", joinPath([r objectForKey:@"path"], [f objectAtIndex:4]), @"path",
        [f count] > 5 ? [f objectAtIndex:5] : @"", @"etag", [f count] > 6 ? [f objectAtIndex:6] : @"", @"ctype", nil];
  if (s == nav) [incoming addObject:it];
  else [[r objectForKey:@"kids"] addObject:it];
}
- (void)serve:(NBServe *)s progress:(long long)done of:(long long)total request:(NSDictionary *)r {
  (void)s; (void)r;
  if (total > 0) { [xferBar setMaxValue:(double)total]; [xferBar setDoubleValue:(double)done]; }
  [self transferShown];
}
- (void)errorAlert:(NSString *)what info:(NSString *)msg {
  NSAlert *a = [NSAlert alertWithMessageText:what defaultButton:@"OK" alternateButton:nil otherButton:nil informativeTextWithFormat:@"%@", msg ? msg : @""];
  if ([window isVisible] && ![window attachedSheet]) [a beginSheetModalForWindow:window modalDelegate:nil didEndSelector:NULL contextInfo:NULL];
  else { [NSApp activateIgnoringOtherApps:YES]; [a runModal]; }
}
- (void)serve:(NBServe *)s done:(NSString *)status info:(NSArray *)f request:(NSDictionary *)r {
  NSString *kind = [r objectForKey:@"kind"], *msg = [f count] ? [f objectAtIndex:0] : @"";
  if (s == thumbs) { [self thumbDone:r status:status info:msg]; return; }
  if (s == nav) {
    if ([kind isEqual:@"ls"] || [kind isEqual:@"trash"]) [self listed:r status:status info:f];
    else if ([kind isEqual:@"restore"] || [kind isEqual:@"purge"]) {
      if (![status isEqual:@"OK"]) [self errorAlert:[kind isEqual:@"restore"] ? @"That didn't come back." : @"That couldn't be deleted." info:msg];
      if (![nav waiting]) [self listTrash];
    }
    else if ([kind isEqual:@"link"]) [self linked:status info:msg];
    else if (![status isEqual:@"OK"]) { [self errorAlert:@"That didn't work." info:msg]; [self list]; }
    else { [selectAfter release]; selectAfter = [[r objectForKey:@"select"] copy]; [self list]; }
    return;
  }
  /* transfers */
  if ([kind isEqual:@"tree"]) {
    NSArray *kids = [r objectForKey:@"kids"]; unsigned i;
    if (![status isEqual:@"OK"]) { xferFailed++; [self errorAlert:[NSString stringWithFormat:@"%@ didn't download.", [r objectForKey:@"name"]] info:msg]; }
    for (i = 0; i < [kids count]; i++) {
      NSDictionary *k = [kids objectAtIndex:i];
      [self fetch:k into:[r objectForKey:@"local"] as:[[r objectForKey:@"local"] stringByAppendingPathComponent:[k objectForKey:@"name"]]];
    }
  } else if ([status isEqual:@"EXISTS"]) {
    int c;
    [NSApp activateIgnoringOtherApps:YES];
    c = NSRunAlertPanel([NSString stringWithFormat:@"\"%@\" is already there.", [r objectForKey:@"name"]],
                        @"Replace it, keep both (the new one gets a number), or skip this one?", @"Keep Both", @"Skip", @"Replace");
    if (c != NSAlertAlternateReturn)
      [xfer send:[NSArray arrayWithObjects:@"PUT", [r objectForKey:@"local"], [r objectForKey:@"folder"], c == NSAlertDefaultReturn ? @"keep" : @"replace", nil]
           extra:[NSDictionary dictionaryWithObjectsAndKeys:@"put", @"kind", [r objectForKey:@"name"], @"name", [r objectForKey:@"local"], @"local", [r objectForKey:@"folder"], @"folder", nil] target:self];
  } else if (![status isEqual:@"OK"]) {
    if (![msg isEqual:@"cancelled"]) {
      xferFailed++;
      [self errorAlert:[NSString stringWithFormat:@"%@ didn't %@.", [r objectForKey:@"name"], [kind isEqual:@"put"] ? @"upload" : @"download"] info:msg];
    }
  } else {
    xferDone++;
    if ([kind isEqual:@"put"]) {
      [controller uploaded:msg];
      if ([[r objectForKey:@"folder"] isEqual:path] && [window isVisible]) { [selectAfter release]; selectAfter = [[msg lastPathComponent] copy]; [self list]; }
    }
    if ([kind isEqual:@"get"] && [[r objectForKey:@"open"] boolValue]) [[NSWorkspace sharedWorkspace] openFile:[r objectForKey:@"local"]];
  }
  [self transferShown];
}

/* ---- photo previews ---- */
- (BOOL)photoRows { return photoRows; }
- (NSPanel *)previewPanel { return previewPanel; }
- (NSImage *)cachedThumb:(NSString *)key box:(float)box {   /* from memory, or the file kept on this Mac */
  NSImage *img = [thumbImages objectForKey:key]; NSString *p; NSDictionary *a;
  if (img || [thumbFailed containsObject:key]) return img;
  p = thumbFile(key);
  if (!(a = [[NSFileManager defaultManager] fileAttributesAtPath:p traverseLink:NO])) return nil;
  if ([a fileSize] == 0 || !(img = [[[NSImage alloc] initWithContentsOfFile:p] autorelease]) || ![[img representations] count]) {
    [thumbFailed addObject:key]; return nil;                         /* (an empty file: Nextcloud has none) */
  }
  if ([thumbImages count] > 800) [thumbImages removeAllObjects];
  [thumbImages setObject:fitted(img, box) forKey:key];
  return img;
}
- (NSImage *)thumbnailForRow:(int)row {
  NSDictionary *it = row >= 0 && row < (int)[items count] ? [items objectAtIndex:(unsigned)row] : nil;
  if (!it || trash || !isPhoto(it)) return nil;
  return [self cachedThumb:thumbKey(it, kRowPx) box:32];
}
/* one at a time: the Preview panel's photo first, then the rows in view (so scrolling past a
 * thousand photos doesn't queue a thousand requests) */
- (BOOL)wantThumb:(NSDictionary *)it px:(int)px {
  NSString *key = thumbKey(it, px);
  if ([self cachedThumb:key box:px == kRowPx ? 32 : px] || [thumbFailed containsObject:key]) return NO;
  [[NSFileManager defaultManager] createDirectoryAtPath:[thumbDir() stringByDeletingLastPathComponent] attributes:nil];
  [[NSFileManager defaultManager] createDirectoryAtPath:thumbDir() attributes:nil];
  thumbBusy = YES;
  [thumbs send:[NSArray arrayWithObjects:@"THUMB", [it objectForKey:@"fileid"], [NSString stringWithFormat:@"%d", px], thumbFile(key), nil]
         extra:[NSDictionary dictionaryWithObjectsAndKeys:@"thumb", @"kind", key, @"key", [it objectForKey:@"fileid"], @"fileid",
                [NSNumber numberWithInt:px], @"px", nil] target:self];
  return YES;
}
- (void)pumpThumbs {
  NSRange rr; unsigned i; NSArray *sel;
  thumbPumpQueued = NO;
  if (thumbBusy || !window || ![window isVisible] || trash) return;
  sel = [self selected];
  if ([previewPanel isVisible] && [sel count] == 1 && isPhoto([sel objectAtIndex:0]) && [self wantThumb:[sel objectAtIndex:0] px:kPanelPx]) return;
  rr = [table rowsInRect:[table visibleRect]];
  for (i = rr.location; i < NSMaxRange(rr) && i < [items count]; i++) {
    NSDictionary *it = [items objectAtIndex:i];
    if (!isPhoto(it)) continue;
    if ([self cachedThumb:thumbKey(it, kRowPx) box:32]) { [table setNeedsDisplayInRect:[table rectOfRow:(int)i]]; continue; }
    if ([self wantThumb:it px:kRowPx]) return;
  }
}
- (void)thumbDone:(NSDictionary *)r status:(NSString *)status info:(NSString *)msg {
  NSString *key = [r objectForKey:@"key"]; unsigned i;
  thumbBusy = NO;
  if (![status isEqual:@"OK"]) {
    [thumbFailed addObject:key];                                      /* not again while the window's open */
    if ([msg isEqual:@"no preview"]) [[NSData data] writeToFile:thumbFile(key) atomically:NO];   /* nor next time */
  } else {
    [thumbImages removeObjectForKey:key];
    for (i = 0; i < [items count]; i++)
      if ([[[items objectAtIndex:i] objectForKey:@"fileid"] isEqual:[r objectForKey:@"fileid"]]) [table setNeedsDisplayInRect:[table rectOfRow:(int)i]];
    if ([[r objectForKey:@"px"] intValue] == kPanelPx) [self previewShown];
  }
  [self pumpThumbs];
}

/* the Preview panel: the selected photo, larger; it follows the selection */
- (void)buildPreview {
  NSView *v;
  previewPanel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 420, 440)
                                            styleMask:NSTitledWindowMask | NSClosableWindowMask | NSResizableWindowMask | NSUtilityWindowMask
                                              backing:NSBackingStoreBuffered defer:YES];
  [previewPanel setFloatingPanel:YES]; [previewPanel setHidesOnDeactivate:YES]; [previewPanel setBecomesKeyOnlyIfNeeded:YES];
  [previewPanel setMinSize:NSMakeSize(200, 200)]; [previewPanel setDelegate:self];
  v = [previewPanel contentView];
  previewView = [[[NSImageView alloc] initWithFrame:NSMakeRect(10, 30, 400, 400)] autorelease];
  [previewView setImageScaling:NSScaleProportionally]; [previewView setImageFrameStyle:NSImageFrameNone];
  [previewView setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
  [v addSubview:previewView];
  previewNote = NBLabel(v, NSMakeRect(10, 8, 400, 16), @"", 11, NO);
  [previewNote setAlignment:NSCenterTextAlignment]; [previewNote setAutoresizingMask:NSViewWidthSizable];
  { NSRect f = [window frame]; [previewPanel setFrameTopLeftPoint:NSMakePoint(NSMaxX(f) + 8, NSMaxY(f))]; }
  [previewPanel setFrameAutosaveName:@"NextBridgePreview"];
}
- (void)previewShown {
  NSArray *sel; NSDictionary *it; NSImage *img;
  if (![previewPanel isVisible]) return;
  sel = [self selected]; it = [sel count] == 1 ? [sel objectAtIndex:0] : nil;
  if (!it || trash || !isPhoto(it)) {
    [previewView setImage:nil]; [previewPanel setTitle:@"Preview"];
    [previewNote setStringValue:[sel count] > 1 ? @"Several items selected" : @"Select a photo to see it here."];
    return;
  }
  [previewPanel setTitle:[it objectForKey:@"name"]];
  if ((img = [self cachedThumb:thumbKey(it, kPanelPx) box:kPanelPx])) { [previewView setImage:img]; [previewNote setStringValue:NBSize([[it objectForKey:@"size"] longLongValue])]; return; }
  [previewView setImage:[self thumbnailForRow:(int)[items indexOfObject:it]]];       /* the small one, meanwhile */
  [previewNote setStringValue:[thumbFailed containsObject:thumbKey(it, kPanelPx)] ? @"Nextcloud has no preview of this one." : U("Getting the preview" NB_ELLIPSIS)];
  [self pumpThumbs];
}
- (void)togglePreview:(id)s {
  (void)s;
  if ([previewPanel isVisible]) { [previewPanel orderOut:nil]; return; }
  if (trash) return;
  if (!previewPanel) [self buildPreview];
  [previewPanel orderFront:nil];
  [self previewShown];
}

- (void)downloadItems:(NSArray *)list to:(NSString *)dir {
  unsigned i;
  for (i = 0; i < [list count]; i++) { NSDictionary *it = [list objectAtIndex:i]; [self fetch:it into:dir as:freeLocal(dir, [it objectForKey:@"name"])]; }
}
- (NSString *)shareLinkText { return [shareLink stringValue]; }
- (NSWindow *)shareSheet { return shareSheet; }

/* ---- Deleted Files ---- */
- (BOOL)inTrash { return trash; }
- (void)listTrash {
  [items removeAllObjects]; [incoming removeAllObjects];
  [table reloadData]; [table deselectAll:nil];
  [statusLabel setStringValue:U("Loading" NB_ELLIPSIS)];
  [spin startAnimation:nil];
  [nav cancelAll];
  [nav send:[NSArray arrayWithObject:@"TRASH"] extra:[NSDictionary dictionaryWithObject:@"trash" forKey:@"kind"] target:self];
}
- (void)showTrash:(id)s {
  (void)s;
  [self show];
  if (!trash) { [history addObject:path]; trash = YES; }
  [self pathMenu]; [self listTrash]; [self buttons];
}
- (void)restore:(id)s {
  NSArray *sel = [self selected]; unsigned i; (void)s;
  for (i = 0; i < [sel count]; i++)
    [nav send:[NSArray arrayWithObjects:@"RESTORE", [[sel objectAtIndex:i] objectForKey:@"href"], nil] extra:[NSDictionary dictionaryWithObject:@"restore" forKey:@"kind"] target:self];
}
- (void)purge:(id)s {
  NSArray *sel = [self selected]; unsigned i; (void)s;
  if (![sel count]) return;
  if (NSRunAlertPanel([sel count] == 1 ? [NSString stringWithFormat:@"Delete \"%@\" permanently?", [[sel objectAtIndex:0] objectForKey:@"name"]]
                                       : [NSString stringWithFormat:@"Delete %u items permanently?", (unsigned)[sel count]],
                      @"They can't be brought back afterwards.", @"Delete Permanently", @"Cancel", nil) != NSAlertDefaultReturn) return;
  for (i = 0; i < [sel count]; i++)
    [nav send:[NSArray arrayWithObjects:@"PURGE", [[sel objectAtIndex:i] objectForKey:@"href"], nil] extra:[NSDictionary dictionaryWithObject:@"purge" forKey:@"kind"] target:self];
}

/* ---- buttons ---- */
- (void)download:(id)s {
  NSOpenPanel *p = [NSOpenPanel openPanel]; NSArray *sel = [self selected]; unsigned i; (void)s;
  [p setCanChooseFiles:NO]; [p setCanChooseDirectories:YES]; [p setCanCreateDirectories:YES];
  [p setPrompt:@"Download Here"]; [p setMessage:[NSString stringWithFormat:@"Where should the %u selected item%s go?", (unsigned)[sel count], [sel count] == 1 ? "" : "s"]];
  if ([p runModalForDirectory:lastDownloadDir ? lastDownloadDir : [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"] file:nil types:nil] != NSOKButton) return;
  [lastDownloadDir release]; lastDownloadDir = [[p filename] copy];
  for (i = 0; i < [sel count]; i++) { NSDictionary *it = [sel objectAtIndex:i]; [self fetch:it into:lastDownloadDir as:freeLocal(lastDownloadDir, [it objectForKey:@"name"])]; }
}
- (void)upload:(id)s {
  NSOpenPanel *p = [NSOpenPanel openPanel]; (void)s;
  [p setCanChooseFiles:YES]; [p setCanChooseDirectories:YES]; [p setAllowsMultipleSelection:YES];
  [p setPrompt:@"Upload"]; [p setMessage:[NSString stringWithFormat:@"Upload into \"%@\"", [path length] ? [path lastPathComponent] : @"Nextcloud"]];
  if ([p runModalForTypes:nil] == NSOKButton) [self uploadPaths:[p filenames] into:path];
}
- (NSString *)ask:(NSString *)title value:(NSString *)value button:(NSString *)button {
  value = NBAskText(title, value, button);
  if (!value) return nil;
  if (![value length] || [value rangeOfString:@"/"].location != NSNotFound) { NSBeep(); return nil; }
  return value;
}
- (void)newFolder:(id)s {
  NSString *n = [self ask:[NSString stringWithFormat:@"New folder in \"%@\":", [path length] ? [path lastPathComponent] : @"Nextcloud"] value:@"New Folder" button:@"Create"];
  (void)s;
  if (n) [nav send:[NSArray arrayWithObjects:@"MKDIR", joinPath(path, n), nil] extra:[NSDictionary dictionaryWithObjectsAndKeys:@"mkdir", @"kind", n, @"select", nil] target:self];
}
- (void)rename:(id)s {
  NSDictionary *it = [[self selected] lastObject]; NSString *n; (void)s;
  if (!it || !(n = [self ask:@"New name:" value:[it objectForKey:@"name"] button:@"Rename"]) || [n isEqual:[it objectForKey:@"name"]]) return;
  [nav send:[NSArray arrayWithObjects:@"MOVE", [it objectForKey:@"path"], joinPath(path, n), nil] extra:[NSDictionary dictionaryWithObjectsAndKeys:@"move", @"kind", n, @"select", nil] target:self];
}
- (void)delete:(id)s {
  NSArray *sel = [self selected]; unsigned i; (void)s;
  if (![sel count]) return;
  if (NSRunAlertPanel([sel count] == 1 ? [NSString stringWithFormat:@"Delete \"%@\"?", [[sel objectAtIndex:0] objectForKey:@"name"]] : [NSString stringWithFormat:@"Delete %u items?", (unsigned)[sel count]],
                      @"It goes into Nextcloud's trash, where you can get it back for a while (in Nextcloud's Deleted files).", @"Delete", @"Cancel", nil) != NSAlertDefaultReturn) return;
  for (i = 0; i < [sel count]; i++)
    [nav send:[NSArray arrayWithObjects:@"DELETE", [[sel objectAtIndex:i] objectForKey:@"path"], nil] extra:[NSDictionary dictionaryWithObject:@"delete" forKey:@"kind"] target:self];
}
- (void)syncFolder:(id)s {
  NSDictionary *it = [[self selected] lastObject]; (void)s;
  [controller syncRemoteFolder:it ? [it objectForKey:@"path"] : path];
}

/* ---- Share Link ---- */
- (void)buildShare {
  NSView *v; NSButton *b;
  shareSheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 460, 250) styleMask:NSTitledWindowMask backing:NSBackingStoreBuffered defer:YES];
  v = [shareSheet contentView];
  shareTitle = NBLabel(v, NSMakeRect(20, 210, 420, 20), @"", 13, YES);
  NBWrappingLabel(v, NSMakeRect(20, 172, 420, 32), @"Anyone with the link can open it, without a Nextcloud account. You can remove the link in Nextcloud's sharing settings.", 11);
  NBFormLabel(v, NSMakeRect(20, 140, 100, 18), @"Link expires:");
  sharePopup = NBPopUp(v, NSMakeRect(124, 135, 160, 26), [NSArray arrayWithObjects:@"Never", @"After 1 day", @"After 7 days", @"After 30 days", nil], nil, NULL);
  NBFormLabel(v, NSMakeRect(20, 108, 100, 18), @"Password:");
  sharePassword = NBField(v, NSMakeRect(127, 105, 200, 22), YES);
  NBLabel(v, NSMakeRect(334, 108, 110, 18), @"(optional)", 11, NO);
  shareLink = NBField(v, NSMakeRect(20, 68, 420, 22), NO);
  [shareLink setEditable:NO]; [shareLink setSelectable:YES];
  shareError = NBWrappingLabel(v, NSMakeRect(20, 48, 420, 18), @"", 11);
  [shareError setTextColor:[NSColor colorWithCalibratedRed:0.7 green:0.1 blue:0.1 alpha:1]];
  b = NBButton(v, NSZeroRect, @"Done", self, @selector(shareDone:));
  shareMake = NBButton(v, NSZeroRect, @"Make Link", self, @selector(makeLink:));
  NBButtonRow(v, 446, 10, [NSArray arrayWithObjects:b, shareMake, nil]);
  [b setKeyEquivalent:@"\033"];
}
- (void)share:(id)s {
  NSDictionary *it = [[self selected] lastObject]; (void)s;
  if (!it) return;
  if (!shareSheet) [self buildShare];
  [sharePath release]; sharePath = [[it objectForKey:@"path"] copy];
  [shareTitle setStringValue:[NSString stringWithFormat:@"Share \"%@\" with a link", [it objectForKey:@"name"]]];
  [shareLink setStringValue:@""]; [shareError setStringValue:@""]; [sharePassword setStringValue:@""];
  [shareError setTextColor:[NSColor colorWithCalibratedRed:0.7 green:0.1 blue:0.1 alpha:1]];
  [sharePopup selectItemAtIndex:0]; [shareMake setEnabled:YES];
  [NSApp beginSheet:shareSheet modalForWindow:window modalDelegate:self didEndSelector:@selector(shareEnded:code:context:) contextInfo:NULL];
}
- (void)shareEnded:(NSWindow *)w code:(int)c context:(void *)x { (void)c; (void)x; [w orderOut:nil]; }
- (void)shareDone:(id)s { (void)s; [NSApp endSheet:shareSheet]; }
- (void)makeLink:(id)s {
  int k = [sharePopup indexOfSelectedItem]; (void)s;
  [shareMake setEnabled:NO]; [shareError setStringValue:@""]; [shareLink setStringValue:U("Making the link" NB_ELLIPSIS)];
  [nav send:[NSArray arrayWithObjects:@"LINK", sharePath, [NSString stringWithFormat:@"%d", k >= 0 && k < 4 ? kShareDays[k] : 0], [sharePassword stringValue], nil]
      extra:[NSDictionary dictionaryWithObject:@"link" forKey:@"kind"] target:self];
}
- (void)linked:(NSString *)status info:(NSString *)msg {
  [shareMake setEnabled:YES];
  if (![status isEqual:@"OK"]) { [shareLink setStringValue:@""]; [shareError setStringValue:msg]; return; }
  [shareLink setStringValue:msg];
  { NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil]; [pb setString:msg forType:NSStringPboardType]; }
  [shareError setTextColor:[NSColor disabledControlTextColor]];
  [shareError setStringValue:@"The link is on the clipboard."];
  [[controller notifier] note:NBNoteLinkReady title:@"Link copied" text:[NSString stringWithFormat:@"%@: the link is on the clipboard.", [sharePath lastPathComponent]]];
}
@end
