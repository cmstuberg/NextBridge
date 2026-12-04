#import "NBFolders.h"
#import "NBController.h"
#import "NBTask.h"
#import "NBUI.h"

NSString *NBSize(long long b) {
  if (b < 0) return @"";
  if (b < 1024) return [NSString stringWithFormat:@"%lld bytes", b];
  if (b < 1024 * 1024) return [NSString stringWithFormat:@"%.0f KB", b / 1024.0];
  if (b < 1024LL * 1024 * 1024) return [NSString stringWithFormat:@"%.1f MB", b / 1048576.0];
  return [NSString stringWithFormat:@"%.1f GB", b / 1073741824.0];
}

@implementation NBFolderPicker

- (id)initWithController:(NBController *)c {
  if ((self = [super init])) { controller = c; roots = [[NSMutableArray alloc] init]; }
  return self;
}
- (void)dealloc { [sheet release]; [roots release]; [selectPath release]; [super dealloc]; }
- (NSWindow *)sheet { return sheet; }
- (int)loading { return loading; }
- (NSOutlineView *)outline { return outline; }

- (void)build {
  NSView *v; NSScrollView *sv; NSTableColumn *c; NSButton *cancel;
  sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 520, 420) styleMask:NSTitledWindowMask backing:NSBackingStoreBuffered defer:YES];
  [sheet setReleasedWhenClosed:NO];
  v = [sheet contentView];
  titleLabel = NBLabel(v, NSMakeRect(20, 380, 480, 20), @"", 13, YES);
  messageLabel = NBWrappingLabel(v, NSMakeRect(20, 334, 480, 42), @"", 11);
  sv = [[[NSScrollView alloc] initWithFrame:NSMakeRect(20, 92, 480, 236)] autorelease];
  [sv setHasVerticalScroller:YES]; [sv setBorderType:NSBezelBorder];
  outline = [[[NSOutlineView alloc] initWithFrame:[[sv contentView] bounds]] autorelease];
  c = [[[NSTableColumn alloc] initWithIdentifier:@"name"] autorelease];
  [[c headerCell] setStringValue:@"Folder in Nextcloud"]; [c setWidth:340]; [c setEditable:NO];
  [outline addTableColumn:c]; [outline setOutlineTableColumn:c];
  c = [[[NSTableColumn alloc] initWithIdentifier:@"size"] autorelease];
  [[c headerCell] setStringValue:@"Size"]; [c setWidth:110]; [c setEditable:NO];
  [[c dataCell] setAlignment:NSRightTextAlignment];
  [outline addTableColumn:c];
  [outline setDataSource:self]; [outline setDelegate:self];
  [outline setTarget:self]; [outline setDoubleAction:@selector(choose:)];
  [sv setDocumentView:outline]; [v addSubview:sv];
  spin = [[[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20, 66, 16, 16)] autorelease];
  [spin setStyle:NSProgressIndicatorSpinningStyle]; [spin setControlSize:NSSmallControlSize]; [spin setDisplayedWhenStopped:NO];
  [v addSubview:spin];
  whereLabel = NBLabel(v, NSMakeRect(42, 66, 458, 16), @"", 11, NO);
  note = NBWrappingLabel(v, NSMakeRect(20, 44, 480, 18), @"", 11);
  [note setTextColor:[NSColor colorWithCalibratedRed:0.7 green:0.1 blue:0.1 alpha:1]];
  newFolderButton = NBButton(v, NSMakeRect(14, 8, 120, 32), U("New Folder" NB_ELLIPSIS), self, @selector(newFolder:));
  cancelButton = cancel = NBButton(v, NSZeroRect, @"Cancel", self, @selector(cancel:));
  chooseButton = NBButton(v, NSZeroRect, @"Choose", self, @selector(choose:));
  NBButtonRow(v, 506, 8, [NSArray arrayWithObjects:cancel, chooseButton, nil]);
  [cancel setKeyEquivalent:@"\033"];
}
- (void)setTitle:(NSString *)t message:(NSString *)m button:(NSString *)b allowTop:(BOOL)top newFolder:(BOOL)nf select:(NSString *)path {
  if (!sheet) [self build];
  [titleLabel setStringValue:t]; [messageLabel setStringValue:m]; [chooseButton setTitle:b];
  NBButtonRow([sheet contentView], 506, 8, [NSArray arrayWithObjects:cancelButton, chooseButton, nil]);
  [cancelButton setKeyEquivalent:@"\033"];
  allowTop = top; [newFolderButton setHidden:!nf];
  [selectPath release]; selectPath = [path copy];
}

/* the folder the answer is: the selected one, or (allowTop) the top */
- (NSString *)chosen {
  int r = [outline selectedRow];
  if (r >= 0) return [[outline itemAtRow:r] objectForKey:@"path"];
  return allowTop ? @"" : nil;
}
- (void)where {
  NSString *p = [self chosen];
  [chooseButton setEnabled:p != nil];
  [whereLabel setStringValue:!p ? @"" : [p length] ? [NSString stringWithFormat:@"Into: %@", p] : @"Into: the top of Nextcloud (select a folder to put it there)"];
}

/* ---- loading ---- */
- (void)load:(NSMutableDictionary *)item {
  NSString *path = item ? [item objectForKey:@"path"] : @"";
  if (![controller engine]) return;
  if (item) [item setObject:[NSNumber numberWithBool:YES] forKey:@"loading"];
  loading++; [spin startAnimation:nil];
  [NBTask run:[controller engine] args:[NSArray arrayWithObjects:@"list-remote", path, nil] input:nil target:self line:NULL
         done:@selector(loaded:) tag:path];
}
- (NSMutableDictionary *)findPath:(NSString *)p in:(NSArray *)list {
  unsigned i;
  for (i = 0; i < [list count]; i++) {
    NSMutableDictionary *d = [list objectAtIndex:i], *f;
    if ([[d objectForKey:@"path"] isEqual:p]) return d;
    if ([d objectForKey:@"kids"] && (f = [self findPath:p in:[d objectForKey:@"kids"]])) return f;
  }
  return nil;
}
- (void)loaded:(NBTask *)t {
  NSDictionary *d = nil; NSString *err = nil; NSMutableArray *kids = [NSMutableArray array]; NSArray *fs; unsigned i;
  NSMutableDictionary *item = [[t tag] length] ? [self findPath:[t tag] in:roots] : nil;
  if (--loading <= 0) { loading = 0; [spin stopAnimation:nil]; }
  if ([t status] == 0)
    d = [NSPropertyListSerialization propertyListFromData:[[t output] dataUsingEncoding:NSUTF8StringEncoding] mutabilityOption:NSPropertyListImmutable format:NULL errorDescription:&err];
  if (![d isKindOfClass:[NSDictionary class]]) { [note setStringValue:[[t errorText] length] ? [t errorText] : @"Couldn't list the folders."]; return; }
  fs = [d objectForKey:@"folders"];
  for (i = 0; i < [fs count]; i++) [kids addObject:[[[fs objectAtIndex:i] mutableCopy] autorelease]];
  if (item) { [item setObject:kids forKey:@"kids"]; [item removeObjectForKey:@"loading"]; [outline reloadItem:item reloadChildren:YES]; [outline expandItem:item]; }
  else {
    [roots setArray:kids]; [outline reloadData];
    if (selectPath) for (i = 0; i < [roots count]; i++)
      if ([[[roots objectAtIndex:i] objectForKey:@"path"] isEqual:selectPath]) { [outline selectRow:i byExtendingSelection:NO]; [outline scrollRowToVisible:i]; }
  }
  [self where];
}

/* ---- the outline ---- */
- (NSArray *)kidsOf:(id)item { return item ? [item objectForKey:@"kids"] : roots; }
- (int)outlineView:(NSOutlineView *)o numberOfChildrenOfItem:(id)item { (void)o; return (int)[[self kidsOf:item] count]; }
- (id)outlineView:(NSOutlineView *)o child:(int)i ofItem:(id)item { (void)o; return [[self kidsOf:item] objectAtIndex:(unsigned)i]; }
- (BOOL)outlineView:(NSOutlineView *)o isItemExpandable:(id)item {
  (void)o; return ![item objectForKey:@"kids"] || [[item objectForKey:@"kids"] count] > 0;
}
- (id)outlineView:(NSOutlineView *)o objectValueForTableColumn:(NSTableColumn *)c byItem:(id)item {
  (void)o;
  if ([[c identifier] isEqual:@"size"]) return NBSize(NBLongLong([item objectForKey:@"size"]));
  return [item objectForKey:@"loading"] ? [[item objectForKey:@"name"] stringByAppendingString:U(" " NB_ELLIPSIS)] : [item objectForKey:@"name"];
}
- (BOOL)outlineView:(NSOutlineView *)o shouldExpandItem:(id)item {
  (void)o;
  if (![item objectForKey:@"kids"] && ![item objectForKey:@"loading"]) { [self load:item]; return NO; }   /* opens when loaded */
  return YES;
}
- (void)outlineViewSelectionDidChange:(NSNotification *)n { (void)n; [note setStringValue:@""]; [self where]; }

/* ---- new folder ---- */
- (void)made:(NBTask *)t {
  NSString *p = [t tag];
  if ([t status]) { [note setStringValue:[t errorText]]; return; }
  [selectPath release]; selectPath = [p copy];
  if ([[p stringByDeletingLastPathComponent] length]) {         /* inside an open folder: reload that */
    NSMutableDictionary *parentItem = [self findPath:[p stringByDeletingLastPathComponent] in:roots];
    if (parentItem) { [parentItem removeObjectForKey:@"kids"]; [self load:parentItem]; return; }
  }
  [roots removeAllObjects]; [outline reloadData]; [self load:nil];
}
- (void)newFolder:(id)s {
  NSString *in = [self chosen] ? [self chosen] : @"", *name;
  (void)s;
  name = NBAskText([NSString stringWithFormat:@"New folder in %@:", [in length] ? [NSString stringWithFormat:@"\"%@\"", [in lastPathComponent]] : @"the top of Nextcloud"],
                   @"New Folder", @"Create");
  if (!name) return;
  if (![name length] || [name rangeOfString:@"/"].location != NSNotFound) { NSBeep(); return; }
  name = [in length] ? [in stringByAppendingPathComponent:name] : name;
  [NBTask run:[controller engine] args:[NSArray arrayWithObjects:@"-p", @"mkdir", name, nil] input:nil target:self line:NULL done:@selector(made:) tag:name];
}

/* ---- in and out ---- */
- (void)beginForWindow:(NSWindow *)w target:(id)t done:(SEL)sel {
  if (!sheet) [self build];
  parent = w; target = t; doneSel = sel;
  [note setStringValue:@""];
  [roots removeAllObjects]; [outline reloadData];
  [self where];
  [self load:nil];
  if (w) [NSApp beginSheet:sheet modalForWindow:w modalDelegate:self didEndSelector:@selector(ended:code:context:) contextInfo:NULL];
  else { [sheet center]; [NSApp activateIgnoringOtherApps:YES]; [sheet makeKeyAndOrderFront:nil]; }
}
- (void)ended:(NSWindow *)w code:(int)c context:(void *)x { (void)c; (void)x; [w orderOut:nil]; }
- (void)finish:(NSString *)path {
  if (parent) { if ([sheet isVisible]) [NSApp endSheet:sheet]; }
  else [sheet orderOut:nil];
  if (target && doneSel) [target performSelector:doneSel withObject:path];
}
- (void)cancel:(id)s { (void)s; [self finish:nil]; }
- (void)choose:(id)s { NSString *p = [self chosen]; (void)s; if (p) [self finish:p]; }
@end
