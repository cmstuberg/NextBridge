#import "NBPrefs.h"
#import "NBController.h"
#import "NBDrive.h"
#import "NBNotifier.h"
#import "NBLoginItem.h"
#import "NBFolders.h"
#import "NBTask.h"
#import "NBUI.h"

NSImage *NBQRImage(NSString *text, float side);

#define WIDTH 560.0
#define HEIGHT 420.0
#define COL 150.0            /* where the values start, inside a tab */

static const int kDays[] = { 0, 1, 7, 30 };

static NSTextField *small(NSView *v, NSRect f, NSString *t) {
  NSTextField *l = NBWrappingLabel(v, f, t, 11);
  [l setTextColor:[NSColor disabledControlTextColor]];
  return l;
}

@interface NBPrefs (Private)
- (void)engine:(NSArray *)args done:(SEL)sel tag:(NSString *)tag;
- (void)changed:(NBTask *)t;
- (void)homeAsk;
- (void)refresh;
@end

@implementation NBPrefs

- (id)initWithController:(NBController *)c {
  if ((self = [super init])) {
    controller = c;
    noteChecks = [[NSMutableArray alloc] init];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(accountChanged:) name:NBAccountChangedNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(accountChanged:) name:NBSyncChangedNotification object:nil];
  }
  return self;
}
- (void)dealloc {
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  [homeWhere release]; [homeTask release];
  [window release]; [sheet release]; [noteChecks release]; [formView release]; [linkView release]; [picker release];
  [super dealloc];
}
- (NSWindow *)window { return window; }
- (NSTextField *)homeField { return homeField; }
- (NBFolderPicker *)picker { return picker; }

/* ---- the window ---- */
- (NSView *)tab:(NSString *)ident label:(NSString *)label {
  NSTabViewItem *t = [[[NSTabViewItem alloc] initWithIdentifier:ident] autorelease];
  /* a view sized like the tab's content area now: a new item's own view has no size until shown,
   * and everything below is laid out from its height */
  NSView *v = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, [tabs contentRect].size.width, [tabs contentRect].size.height)] autorelease];
  [t setLabel:label];
  [t setView:v];
  [tabs addTabViewItem:t];
  return v;
}
- (void)buildAccount:(NSView *)v {
  float y = [v bounds].size.height - 40;
  NBFormLabel(v, NSMakeRect(10, y, COL - 18, 18), @"Account:");
  accountLabel = NBLabel(v, NSMakeRect(COL, y, WIDTH - COL - 60, 18), @"", 13, NO);
  accountNote = small(v, NSMakeRect(COL, y - 32, WIDTH - COL - 60, 30), @"");
  signButton = NBButton(v, NSMakeRect(COL - 6, y - 66, 120, 32), U("Sign In" NB_ELLIPSIS), self, @selector(signInOrOut:));
  y -= 106;
  NBFormLabel(v, NSMakeRect(10, y, COL - 18, 18), @"At home:");
  homeField = [[[NSTextField alloc] initWithFrame:NSMakeRect(COL, y - 2, 170, 22)] autorelease];
  [[homeField cell] setPlaceholderString:@"192.168.7.10:11000"];
  [v addSubview:homeField];
  homeButton = NBButton(v, NSMakeRect(COL + 176, y - 7, 100, 32), @"Use", self, @selector(homeChanged:));
  homeNote = small(v, NSMakeRect(COL, y - 60, WIDTH - COL - 60, 54), @"");
  y -= 96;
  NBFormLabel(v, NSMakeRect(10, y, COL - 18, 18), @"General:");
  loginCheck = NBCheckbox(v, NSMakeRect(COL - 2, y - 1, WIDTH - COL - 60, 20), @"Open NextBridge when I log in", self, @selector(loginChanged:));
  small(v, NSMakeRect(COL, y - 36, WIDTH - COL - 60, 30), @"Synced folders keep syncing in the background even when the NextBridge menu isn't open.");
  small(v, NSMakeRect(10, 10, 300, 16), [NSString stringWithFormat:@"NextBridge %s", NEXTBRIDGE_VERSION]);
}
- (void)buildFolders:(NSView *)v {
  NSScrollView *sv; NSTableColumn *c; float top = [v bounds].size.height, w = [v bounds].size.width - 32;
  NBLabel(v, NSMakeRect(16, top - 30, w, 18), @"Folders on this Mac kept in step with folders in Nextcloud:", 13, NO);
  sv = [[[NSScrollView alloc] initWithFrame:NSMakeRect(16, top - 210, w, 174)] autorelease];
  [sv setHasVerticalScroller:YES]; [sv setBorderType:NSBezelBorder];
  folderTable = [[[NSTableView alloc] initWithFrame:[[sv contentView] bounds]] autorelease];
  c = [[[NSTableColumn alloc] initWithIdentifier:@"local"] autorelease];
  [[c headerCell] setStringValue:@"On this Mac"]; [c setWidth:150]; [c setEditable:NO]; [folderTable addTableColumn:c];
  c = [[[NSTableColumn alloc] initWithIdentifier:@"remote"] autorelease];
  [[c headerCell] setStringValue:@"In Nextcloud"]; [c setWidth:110]; [c setEditable:NO]; [folderTable addTableColumn:c];
  c = [[[NSTableColumn alloc] initWithIdentifier:@"mode"] autorelease];
  [[c headerCell] setStringValue:@"How"]; [c setWidth:70]; [c setEditable:NO]; [folderTable addTableColumn:c];
  c = [[[NSTableColumn alloc] initWithIdentifier:@"status"] autorelease];
  [[c headerCell] setStringValue:@"Status"]; [c setWidth:w - 360]; [c setEditable:NO]; [folderTable addTableColumn:c];
  [folderTable setDataSource:self]; [folderTable setDelegate:self];
  [sv setDocumentView:folderTable]; [v addSubview:sv];
  addButton = NBButton(v, NSMakeRect(10, top - 246, 140, 32), U("Add Folder" NB_ELLIPSIS), self, @selector(addFolder:));
  removeButton = NBButton(v, NSMakeRect(148, top - 246, 130, 32), @"Stop Syncing", self, @selector(removeFolder:));
  modePopup = NBPopUp(v, NSMakeRect(284, top - 243, w - 270, 26), [NSArray arrayWithObjects:@"Two-way sync", @"Send to Nextcloud only", nil], self, @selector(modeChanged:));
  foldersNote = small(v, NSMakeRect(16, top - 296, w, 42),
    @"Two-way: changes and deletes go both ways. Send only: this Mac's files go up; deleting here frees space and "
     "Nextcloud keeps the file; nothing comes down. Deleted files are in Browse Nextcloud > Deleted Files.");
  pauseCheck = NBCheckbox(v, NSMakeRect(14, top - 326, 300, 20), @"Pause syncing", self, @selector(pauseChanged:));
}
- (void)buildFinder:(NSView *)v {
  float top = [v frame].size.height, w = [v frame].size.width - 32;
  mirrorCheck = NBCheckbox(v, NSMakeRect(14, top - 34, w, 20), @"Show all of Nextcloud in the Finder", self, @selector(mirrorChanged:));
  small(v, NSMakeRect(34, top - 112, w - 20, 74),
        U("Every file appears in a Finder folder but takes no space until you open it: double-click a file and NextBridge downloads it, then opens it in its usual app. "
          "To make it a placeholder again, right-click it and choose Free Up Space under NextBridge (Nextcloud keeps it). Folders you sync appear in it as links."));
  NBFormLabel(v, NSMakeRect(10, top - 140, 110, 18), @"Location:");
  mirrorPlace = NBLabel(v, NSMakeRect(126, top - 140, w - 230, 18), @"", 13, NO);
  [[mirrorPlace cell] setLineBreakMode:NSLineBreakByTruncatingMiddle];
  mirrorMove = NBButton(v, NSMakeRect(w - 100, top - 148, 120, 32), U("Change" NB_ELLIPSIS), self, @selector(mirrorMove:));
  small(v, NSMakeRect(126, top - 196, w - 110, 44),
        U("Downloaded files count against this Mac's disk; free them when you're done. Changes you make to downloaded files go back to Nextcloud."));
  { NSBox *b = [[[NSBox alloc] initWithFrame:NSMakeRect(14, top - 206, w, 1)] autorelease]; int k;
    static const int mbs[] = { 1024, 2048, 5120, 10240, 20480 };
    [b setBoxType:NSBoxSeparator]; [v addSubview:b];
    NBFormLabel(v, NSMakeRect(10, top - 234, 110, 18), @"Nextcloud disk:");
    driveButton = NBButton(v, NSMakeRect(120, top - 242, 130, 32), @"Connect", self, @selector(driveToggle:));
    driveCheck = NBCheckbox(v, NSMakeRect(126, top - 268, w - 120, 20), @"Connect it when NextBridge opens", self, @selector(driveAtLaunch:));
    NBFormLabel(v, NSMakeRect(10, top - 296, 110, 18), @"Keep up to:");
    drivePopup = [[[NSPopUpButton alloc] initWithFrame:NSMakeRect(122, top - 302, 110, 26) pullsDown:NO] autorelease];
    for (k = 0; k < 5; k++) { [drivePopup addItemWithTitle:[NSString stringWithFormat:@"%d GB", mbs[k] / 1024]]; [[drivePopup lastItem] setTag:mbs[k]]; }
    [drivePopup setTarget:self]; [drivePopup setAction:@selector(driveCache:)]; [v addSubview:drivePopup];
    NBLabel(v, NSMakeRect(238, top - 296, w - 230, 18), @"of opened files on this Mac", 13, NO);
    small(v, NSMakeRect(126, top - 352, w - 110, 46),
          U("All of Nextcloud as a disk, for apps that open files in place (Lightroom, for one). Changes go straight to Nextcloud; "
            "files you open are kept on this Mac, so opening them again is quick.")); }
}
- (void)driveToggle:(id)s { (void)s; if ([[controller drive] connected]) [[controller drive] eject]; else [[controller drive] connect]; [self refresh]; }
- (void)driveAtLaunch:(id)s { (void)s; [[NSUserDefaults standardUserDefaults] setBool:[driveCheck state] == NSOnState forKey:@"DriveAtLaunch"]; [[NSUserDefaults standardUserDefaults] synchronize]; }
- (void)driveCache:(id)s { (void)s; [[NSUserDefaults standardUserDefaults] setInteger:[[drivePopup selectedItem] tag] forKey:@"DriveCacheMB"]; [[NSUserDefaults standardUserDefaults] synchronize]; }
- (NSButton *)driveButton { return driveButton; }
- (NSButton *)mirrorCheck { return mirrorCheck; }
- (void)mirrorChanged:(id)s {
  (void)s;
  if ([mirrorCheck state] == NSOnState) { [self engine:[NSArray arrayWithObjects:@"-p", @"mirror", @"on", nil] done:@selector(changed:) tag:@"mirror"]; return; }
  if (NSRunAlertPanel(@"Take Nextcloud out of the Finder?", @"Its placeholders go from this Mac. Files you downloaded stay where they are. Nothing changes in Nextcloud.",
                      @"Take It Out", @"Cancel", nil) == NSAlertDefaultReturn)
    [self engine:[NSArray arrayWithObjects:@"-p", @"mirror", @"off", nil] done:@selector(changed:) tag:@"mirror"];
  else [mirrorCheck setState:NSOnState];
}
- (void)mirrorMove:(id)s {
  NSOpenPanel *p = [NSOpenPanel openPanel]; (void)s;
  [p setCanChooseDirectories:YES]; [p setCanChooseFiles:NO]; [p setCanCreateDirectories:YES];
  [p setPrompt:@"Choose"]; [p setTitle:@"Where should the Nextcloud folder go?"];
  if ([p runModalForDirectory:NSHomeDirectory() file:nil types:nil] != NSOKButton) return;
  [self engine:[NSArray arrayWithObjects:@"-p", @"mirror", @"on", [[[p filenames] objectAtIndex:0] stringByAppendingPathComponent:@"Nextcloud"], nil]
          done:@selector(changed:) tag:@"mirror"];
}
- (void)buildLinks:(NSView *)v {
  float y = [v bounds].size.height - 40;
  NBFormLabel(v, NSMakeRect(10, y, COL - 18, 18), @"Links go into:");
  folderField = NBField(v, NSMakeRect(COL, y - 3, 200, 22), NO);
  [[folderField cell] setPlaceholderString:@"Shared Links"];
  [folderField setTarget:self]; [folderField setAction:@selector(folderChanged:)]; [folderField setDelegate:self];
  NBLabel(v, NSMakeRect(COL + 206, y, 150, 18), @"in your Nextcloud files", 13, NO);
  y -= 32;
  NBFormLabel(v, NSMakeRect(10, y, COL - 18, 18), @"Links expire:");
  expiryPopup = NBPopUp(v, NSMakeRect(COL - 3, y - 5, 160, 26),
                        [NSArray arrayWithObjects:@"Never", @"After 1 day", @"After 7 days", @"After 30 days", nil], self, @selector(expiryChanged:));
  small(v, NSMakeRect(COL, y - 52, WIDTH - COL - 60, 44),
        @"Drop a file or folder on NextBridge's menu-bar icon: it goes into this folder and you get a public link on the clipboard.");
}
- (void)buildNotes:(NSView *)v {
  NSArray *types = [NBNotifier allTypes]; unsigned i; float y = [v bounds].size.height - 36;
  NBLabel(v, NSMakeRect(16, y + 4, WIDTH - 72, 18), @"Show a note when:", 13, NO);
  y -= 22;
  for (i = 0; i < [types count]; i++) {
    NSString *t = [types objectAtIndex:i];
    NSButton *b = NBCheckbox(v, NSMakeRect(30, y, WIDTH - 100, 20), [NBNotifier describe:t], self, @selector(noteChanged:));
    [[b cell] setRepresentedObject:t];
    [noteChecks addObject:b];
    y -= 24;
  }
  growlNote = small(v, NSMakeRect(16, y - 26, WIDTH - 72, 30), @"");
}
- (void)build {
  NSView *v;
  window = NBWindow(WIDTH, HEIGHT, @"NextBridge Preferences", NO, self);
  v = [window contentView];
  tabs = [[[NSTabView alloc] initWithFrame:NSMakeRect(12, 10, WIDTH - 24, HEIGHT - 20)] autorelease];
  [v addSubview:tabs];
  [self buildAccount:[self tab:@"account" label:@"Account"]];
  [self buildFolders:[self tab:@"folders" label:@"Folders"]];
  [self buildFinder:[self tab:@"finder" label:@"Finder"]];
  [self buildNotes:[self tab:@"notes" label:@"Notifications"]];
  [window setFrameAutosaveName:@"NextBridgePrefs"];
}

- (void)refresh {
  NSDictionary *a = [controller account], *f = [controller folders]; NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
  unsigned i; int days, k; NBNotifier *n = [controller notifier]; BOOL signedIn = [[a objectForKey:@"signedIn"] boolValue];
  if (signedIn) {
    [accountLabel setStringValue:[NSString stringWithFormat:@"Signed in as %@", [a objectForKey:@"user"]]];
    [accountNote setStringValue:[NSString stringWithFormat:@"On %@. %@", [a objectForKey:@"server"],
      [[a objectForKey:@"method"] isEqual:@"nextcloud"] ? @"NextBridge has its own app password there; Sign Out revokes it." : @"With an app password you gave it."]];
    [signButton setTitle:U("Sign Out" NB_ELLIPSIS)];
  } else {
    [accountLabel setStringValue:a ? @"Not signed in" : U("Checking" NB_ELLIPSIS)];
    [accountNote setStringValue:@"Sign in with your Nextcloud's address. You'll get a link to open on your phone or any computer."];
    [signButton setTitle:U("Sign In" NB_ELLIPSIS)];
  }
  [signButton setEnabled:a != nil && !signin];
  { NSString *home = [a objectForKey:@"home"];
    if (homeTask) ;                                     /* (checking: the note says so) */
    else if ([home length]) {
      BOOL here = [homeWhere isEqual:@"here"] || [[[controller syncStatus] objectForKey:@"route"] isEqual:@"home"];
      [homeField setStringValue:home]; [homeField setEnabled:NO];
      [homeButton setTitle:@"Turn Off"];
      [homeNote setStringValue:[NSString stringWithFormat:@"%@ NextBridge uses this address on your home network and the server's usual address everywhere else. "
        "On the home network it's plain HTTP.", !homeWhere && !here ? @"" : here ? @"On your home network now:" : @"Not on your home network now."]];
      if (!homeWhere) [self homeAsk];
    } else {
      [homeField setEnabled:signedIn]; [homeButton setTitle:@"Use"];
      [homeNote setStringValue:@"If your Nextcloud also answers on your home network (e.g. Nextcloud AIO behind a tunnel: the server's IP "
        "and port 11000), NextBridge goes straight there when this Mac is home, much faster. Plain HTTP, home network only."];
    }
    [homeButton setEnabled:signedIn && !homeTask]; }
  [folderTable reloadData];
  [addButton setEnabled:signedIn];
  [removeButton setEnabled:[folderTable selectedRow] >= 0];
  [modePopup setEnabled:[folderTable selectedRow] >= 0];
  [pauseCheck setState:[[f objectForKey:@"paused"] boolValue] ? NSOnState : NSOffState];
  [pauseCheck setEnabled:[[f objectForKey:@"folders"] count] > 0];
  { NSDictionary *m = [f objectForKey:@"mirror"]; BOOL on = [[m objectForKey:@"enabled"] boolValue];
    [mirrorCheck setState:on ? NSOnState : NSOffState]; [mirrorCheck setEnabled:signedIn];
    [mirrorPlace setStringValue:on ? [[m objectForKey:@"local"] stringByAbbreviatingWithTildeInPath] : @"Off"];
    [mirrorMove setEnabled:on]; }
  { NBDrive *d = [controller drive]; int mb = [ud integerForKey:@"DriveCacheMB"];
    [driveButton setTitle:[d connected] ? @"Eject" : [d busy] ? U("Connecting" NB_ELLIPSIS) : @"Connect"];
    [driveButton setEnabled:signedIn && ![d busy]];
    [driveCheck setState:[ud boolForKey:@"DriveAtLaunch"] ? NSOnState : NSOffState];
    if (![drivePopup selectItemWithTag:mb > 0 ? mb : 2048]) [drivePopup selectItemWithTag:2048]; }
  [folderField setStringValue:[ud stringForKey:@"LinksFolder"] ? [ud stringForKey:@"LinksFolder"] : @""];
  days = [ud integerForKey:@"LinkDays"];
  for (k = 0; k < 4; k++) if (kDays[k] == days) [expiryPopup selectItemAtIndex:k];
  for (i = 0; i < [noteChecks count]; i++) {
    NSButton *b = [noteChecks objectAtIndex:i];
    [b setState:[NBNotifier isEnabled:[[b cell] representedObject]] ? NSOnState : NSOffState];
  }
  [growlNote setStringValue:[n isGrowlRunning] ? @"Shown with Growl; set how each one looks in Growl's preferences."
                          : [n isGrowlInstalled] ? @"Growl isn't running, so NextBridge shows these in its menu instead."
                          : @"Growl isn't installed, so NextBridge shows these in its menu instead."];
  [loginCheck setState:[NBLoginItem isEnabledForPath:[[NSBundle mainBundle] bundlePath]] ? NSOnState : NSOffState];
}

- (void)show {
  if (!window) [self build];
  [self refresh];
  [NSApp activateIgnoringOtherApps:YES];
  [window makeKeyAndOrderFront:nil];
}
- (void)showTab:(NSString *)ident { if (!window) [self build]; [tabs selectTabViewItemWithIdentifier:ident]; }
- (void)accountChanged:(NSNotification *)n { (void)n; if (window) [self refresh]; }

/* ---- the folder table ---- */
- (NSArray *)folderList { return [[controller folders] objectForKey:@"folders"]; }
- (int)numberOfRowsInTableView:(NSTableView *)t { (void)t; return (int)[[self folderList] count]; }
- (id)tableView:(NSTableView *)t objectValueForTableColumn:(NSTableColumn *)c row:(int)r {
  NSDictionary *f = [[self folderList] objectAtIndex:(unsigned)r]; (void)t;
  if ([[c identifier] isEqual:@"local"]) return [[f objectForKey:@"local"] stringByAbbreviatingWithTildeInPath];
  if ([[c identifier] isEqual:@"remote"]) return [f objectForKey:@"remote"];
  if ([[c identifier] isEqual:@"mode"]) return [[f objectForKey:@"mode"] isEqual:@"send"] ? @"Send only" : @"Two-way";
  return [controller describeFolder:[f objectForKey:@"remote"]];
}
- (void)tableViewSelectionDidChange:(NSNotification *)n {
  int r = [folderTable selectedRow]; (void)n;
  [removeButton setEnabled:r >= 0]; [modePopup setEnabled:r >= 0];
  if (r >= 0) [modePopup selectItemAtIndex:[[[[self folderList] objectAtIndex:(unsigned)r] objectForKey:@"mode"] isEqual:@"send"] ? 1 : 0];
}
- (void)modeChanged:(id)s {
  int r = [folderTable selectedRow]; (void)s;
  if (r < 0) return;
  [self engine:[NSArray arrayWithObjects:@"-p", @"set-mode", [[[self folderList] objectAtIndex:(unsigned)r] objectForKey:@"local"],
                [modePopup indexOfSelectedItem] == 1 ? @"send" : @"two-way", nil] done:@selector(changed:) tag:@"mode"];
}

/* ---- folder actions (the engine does them) ---- */
- (void)engine:(NSArray *)args done:(SEL)sel tag:(NSString *)tag {
  if (![controller engine]) return;
  [NBTask run:[controller engine] args:args input:nil target:self line:NULL done:sel tag:tag];
}
- (void)changed:(NBTask *)t {
  if ([t status]) {
    NSAlert *a = [NSAlert alertWithMessageText:@"That didn't work." defaultButton:@"OK" alternateButton:nil otherButton:nil informativeTextWithFormat:@"%@", [t errorText]];
    [a beginSheetModalForWindow:window modalDelegate:nil didEndSelector:NULL contextInfo:NULL];
  }
  [controller refreshFolders];
}
/* Add Folder: a folder on this Mac first, then its partner in Nextcloud */
static long long localSize(NSString *p, int *files) {
  NSDirectoryEnumerator *e = [[NSFileManager defaultManager] enumeratorAtPath:p]; NSString *f; long long n = 0;
  while ((f = [e nextObject])) if ([[[e fileAttributes] fileType] isEqualToString:NSFileTypeRegular]) { n += [[e fileAttributes] fileSize]; (*files)++; }
  return n;
}
- (IBAction)addFolder:(id)s {
  NSOpenPanel *p = [NSOpenPanel openPanel]; NSString *local, *name; long long size; int files = 0, c;
  (void)s;
  [self show]; [self showTab:@"folders"];
  [p setCanChooseFiles:NO]; [p setCanChooseDirectories:YES]; [p setCanCreateDirectories:YES];
  [p setPrompt:@"Choose"]; [p setMessage:@"Choose a folder on this Mac to keep in step with Nextcloud (for example Documents)."];
  if ([p runModalForDirectory:NSHomeDirectory() file:nil types:nil] != NSOKButton) return;
  local = [p filename]; name = [[local lastPathComponent] precomposedStringWithCanonicalMapping];
  size = localSize(local, &files);
  if (size > 2LL * 1024 * 1024 * 1024 &&
      NSRunAlertPanel([NSString stringWithFormat:@"\"%@\" holds %@ (%d files).", name, NBSize(size), files],
                      @"All of it goes up to Nextcloud, which takes a while. Sync it anyway?", @"Sync It", @"Cancel", nil) != NSAlertDefaultReturn) return;
  c = NSRunAlertPanel([NSString stringWithFormat:@"Keep \"%@\" in step with which folder in Nextcloud?", name],
                      [NSString stringWithFormat:@"The same name, \"%@\", at the top of your Nextcloud is usual (it's made if it isn't there). The two merge: what's only on one side is copied to the other.", name],
                      [NSString stringWithFormat:@"\"%@\" in Nextcloud", name], @"Cancel", U("Choose Another" NB_ELLIPSIS));
  if (c == NSAlertDefaultReturn) [controller addPairLocal:local remote:name window:window];
  else if (c == NSAlertOtherReturn) {
    [pendingLocal release]; pendingLocal = [local copy];
    if (!picker) picker = [[NBFolderPicker alloc] initWithController:controller];
    [picker setTitle:[NSString stringWithFormat:@"Keep \"%@\" in step with:", name]
             message:@"Pick the folder in Nextcloud (or make a new one). Both keep their files; changes go both ways."
              button:@"Sync With This" allowTop:NO newFolder:YES select:name];
    [picker beginForWindow:window target:self done:@selector(picked:)];
  }
}
- (void)picked:(NSString *)path {
  if (path && pendingLocal) [controller addPairLocal:pendingLocal remote:path window:window];
  [pendingLocal release]; pendingLocal = nil;
}
- (void)removeFolder:(id)s {
  int r = [folderTable selectedRow]; NSDictionary *f; NSAlert *a;
  (void)s;
  if (r < 0) return;
  f = [[self folderList] objectAtIndex:(unsigned)r];
  a = [[NSAlert alloc] init];                              /* released when it ends */
  [a setMessageText:[NSString stringWithFormat:@"Stop syncing \"%@\"?", [[f objectForKey:@"local"] lastPathComponent]]];
  [a setInformativeText:[NSString stringWithFormat:@"Nothing is deleted: %@ stays on this Mac and \"%@\" stays in Nextcloud. They just aren't kept in step any more.",
                         [[f objectForKey:@"local"] stringByAbbreviatingWithTildeInPath], [f objectForKey:@"remote"]]];
  [a addButtonWithTitle:@"Stop Syncing"]; [a addButtonWithTitle:@"Cancel"];
  [a beginSheetModalForWindow:window modalDelegate:self didEndSelector:@selector(removeAnswered:code:context:) contextInfo:[[f objectForKey:@"local"] retain]];
}
- (void)removeAnswered:(NSAlert *)a code:(int)code context:(void *)x {
  NSString *local = x;
  [a autorelease]; [local autorelease];
  if (code == NSAlertFirstButtonReturn) [self engine:[NSArray arrayWithObjects:@"-p", @"remove-folder", local, nil] done:@selector(changed:) tag:@"remove"];
}
- (void)pauseChanged:(id)s {
  (void)s;
  [self engine:[NSArray arrayWithObject:[pauseCheck state] == NSOnState ? @"pause" : @"resume"] done:@selector(changed:) tag:@"pause"];
}

/* ---- settings ---- */
- (void)folderChanged:(id)s {
  NSString *f = [[folderField stringValue] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
  (void)s;
  while ([f hasPrefix:@"/"]) f = [f substringFromIndex:1];
  while ([f hasSuffix:@"/"]) f = [f substringToIndex:[f length] - 1];
  if ([f length]) [[NSUserDefaults standardUserDefaults] setObject:f forKey:@"LinksFolder"];
  else [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"LinksFolder"];
  [[NSUserDefaults standardUserDefaults] synchronize];
  [folderField setStringValue:f];
}
- (void)controlTextDidEndEditing:(NSNotification *)n { if ([n object] == folderField) [self folderChanged:nil]; }
- (void)windowWillClose:(NSNotification *)n { (void)n; [self folderChanged:nil]; }
- (void)expiryChanged:(id)s {
  int k = [expiryPopup indexOfSelectedItem]; (void)s;
  [[NSUserDefaults standardUserDefaults] setInteger:k >= 0 && k < 4 ? kDays[k] : 0 forKey:@"LinkDays"];
  [[NSUserDefaults standardUserDefaults] synchronize];
}
- (void)noteChanged:(NSButton *)b { [NBNotifier setEnabled:[b state] == NSOnState forType:[[b cell] representedObject]]; }
- (void)loginChanged:(id)s { (void)s; [NBLoginItem setEnabled:[loginCheck state] == NSOnState forPath:[[NSBundle mainBundle] bundlePath]]; }

/* ---- the home route ---- */
- (void)homeAsk {
  if (homeTask || ![controller engine]) return;
  homeTask = [[NBTask run:[controller engine] args:[NSArray arrayWithObjects:@"-p", @"home", nil] input:nil target:self line:NULL done:@selector(homeAsked:) tag:@"home"] retain];
}
- (void)homeAsked:(NBTask *)t {
  NSArray *w = [[[[t output] componentsSeparatedByString:@"\n"] objectAtIndex:0] componentsSeparatedByString:@" "];
  [homeWhere release]; homeWhere = [w count] >= 4 ? [[w objectAtIndex:3] retain] : [@"" retain];   /* "HOME on <addr> here" */
  [homeTask autorelease]; homeTask = nil;
  [self refresh];
}
- (void)homeDone:(NBTask *)t {
  [homeTask autorelease]; homeTask = nil;
  [homeWhere release]; homeWhere = nil;
  if ([t status]) {
    NSAlert *a = [[NSAlert alloc] init];                     /* released when its sheet ends */
    [a setMessageText:@"NextBridge can't use that address."]; [a setInformativeText:[t errorText]]; [a addButtonWithTitle:@"OK"];
    [a beginSheetModalForWindow:window modalDelegate:self didEndSelector:@selector(homeAlert:code:context:) contextInfo:NULL];
  } else if ([[[t output] componentsSeparatedByString:@" here"] count] > 1) { [homeWhere release]; homeWhere = [@"here" retain]; }
  [controller refreshStatus];
  [self refresh];
}
- (void)homeAlert:(NSAlert *)a code:(int)code context:(void *)x { (void)code; (void)x; [a autorelease]; }
- (IBAction)homeChanged:(id)s {
  NSString *v = [[homeField stringValue] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]; NSArray *args;
  (void)s;
  if (homeTask || ![controller engine]) return;
  if ([[[controller account] objectForKey:@"home"] length]) args = [NSArray arrayWithObjects:@"-p", @"home", @"off", nil];
  else if ([v length]) args = [NSArray arrayWithObjects:@"-p", @"home", @"set", v, nil];
  else return;
  [homeNote setStringValue:[args count] == 4 ? [NSString stringWithFormat:U("Checking %@" NB_ELLIPSIS), v] : @""];
  homeTask = [[NBTask run:[controller engine] args:args input:nil target:self line:NULL done:@selector(homeDone:) tag:@"home"] retain];
  [homeButton setEnabled:NO];
}

/* ---- sign out ---- */
- (void)signInOrOut:(id)s {
  if (![[[controller account] objectForKey:@"signedIn"] boolValue]) { [self beginSignIn:s]; return; }
  {
    NSAlert *a = [[NSAlert alloc] init];                     /* released when its sheet ends */
    [a setMessageText:@"Sign out of Nextcloud?"];
    [a setInformativeText:@"NextBridge forgets its sign-in, Nextcloud revokes its app password, and syncing stops. Synced folders on this Mac stay; links you've made keep working."];
    [a addButtonWithTitle:@"Sign Out"]; [a addButtonWithTitle:@"Cancel"];
    [a beginSheetModalForWindow:window modalDelegate:self didEndSelector:@selector(signOutAlert:code:context:) contextInfo:NULL];
  }
}
- (void)signOutDone:(NBTask *)t {
  if ([t status]) NSRunAlertPanel(@"Signing out didn't finish.", @"%@", @"OK", nil, nil, [t errorText]);
  [controller refreshStatus];
}
- (void)signOutAlert:(NSAlert *)a code:(int)code context:(void *)x {
  (void)x;
  [a autorelease];
  if (code != NSAlertFirstButtonReturn || ![controller engine]) return;
  [signButton setEnabled:NO];
  [NBTask run:[controller engine] args:[NSArray arrayWithObjects:@"-p", @"remove", nil] input:nil target:self line:NULL done:@selector(signOutDone:) tag:@"remove"];
}

/* ---- the sign-in sheet ---- */
- (void)buildSheet {
  NSView *c; NSButton *b;
  sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 470, 330) styleMask:NSTitledWindowMask backing:NSBackingStoreBuffered defer:YES];
  c = [sheet contentView];
  formView = [[NSView alloc] initWithFrame:[c bounds]];
  NBLabel(formView, NSMakeRect(20, 284, 430, 20), @"Sign in to Nextcloud", 13, YES);
  NBWrappingLabel(formView, NSMakeRect(20, 214, 430, 62),
    @"Type your Nextcloud's address. NextBridge then shows a link (and a QR code for your phone) to sign in with. "
     "It never sees your Nextcloud password: it gets its own app password, which Sign Out revokes.", 11);
  NBFormLabel(formView, NSMakeRect(20, 176, 70, 18), @"Address:");
  serverField = NBField(formView, NSMakeRect(96, 173, 354, 22), NO);
  [[serverField cell] setPlaceholderString:@"cloud.example.org"];
  sheetError = NBWrappingLabel(formView, NSMakeRect(96, 104, 354, 60), @"", 11);
  [sheetError setTextColor:[NSColor colorWithCalibratedRed:0.7 green:0.1 blue:0.1 alpha:1]];
  b = NBButton(formView, NSZeroRect, @"Cancel", self, @selector(cancelSignIn:)); [b setKeyEquivalent:@"\033"];
  continueButton = NBButton(formView, NSZeroRect, @"Continue", self, @selector(startSignIn:));
  NBButtonRow(formView, 456, 12, [NSArray arrayWithObjects:b, continueButton, nil]);

  linkView = [[NSView alloc] initWithFrame:[c bounds]];
  NBLabel(linkView, NSMakeRect(20, 284, 430, 20), @"Sign in to Nextcloud", 13, YES);
  qrView = [[[NSImageView alloc] initWithFrame:NSMakeRect(20, 76, 196, 196)] autorelease];
  [qrView setImageScaling:NSScaleNone]; [linkView addSubview:qrView];
  NBWrappingLabel(linkView, NSMakeRect(232, 196, 218, 76),
    @"Scan the code with your phone's camera, or open the link on any computer. Sign in there and choose \"Grant access\".", 11);
  linkField = NBField(linkView, NSMakeRect(232, 164, 218, 22), NO);
  [linkField setEditable:NO]; [linkField setSelectable:YES];
  [[linkField cell] setLineBreakMode:NSLineBreakByTruncatingMiddle];
  NBButton(linkView, NSMakeRect(226, 124, 104, 32), @"Copy Link", self, @selector(copyLink:));
  NBButton(linkView, NSMakeRect(328, 124, 128, 32), @"Open in Browser", self, @selector(openLink:));
  spinner = [[[NSProgressIndicator alloc] initWithFrame:NSMakeRect(232, 92, 16, 16)] autorelease];
  [spinner setStyle:NSProgressIndicatorSpinningStyle]; [spinner setControlSize:NSSmallControlSize]; [spinner setDisplayedWhenStopped:NO];
  [linkView addSubview:spinner];
  waitLabel = NBWrappingLabel(linkView, NSMakeRect(254, 78, 196, 32), U("Waiting for you to grant access" NB_ELLIPSIS), 11);
  b = NBButton(linkView, NSZeroRect, @"Cancel", self, @selector(cancelSignIn:));
  NBButtonRow(linkView, 456, 12, [NSArray arrayWithObject:b]);
  [b setKeyEquivalent:@"\033"];  /* (the row made it Return) */
}
- (void)showStep:(NSString *)link {
  NSView *c = [sheet contentView], *want = link ? linkView : formView;
  if ([[c subviews] count] && [[c subviews] objectAtIndex:0] == want) return;
  while ([[c subviews] count]) [[[c subviews] objectAtIndex:0] removeFromSuperview];
  [c addSubview:want];
  if (link) {
    [qrView setImage:NBQRImage(link, 196)];
    [linkField setStringValue:link];
    [spinner startAnimation:nil];
  } else { [spinner stopAnimation:nil]; [sheet makeFirstResponder:serverField]; }
}
- (NSWindow *)sheetShowingLink:(NSString *)link {
  if (!window) [self build];
  if (!sheet) [self buildSheet];
  [self showStep:link];
  return sheet;
}

- (IBAction)beginSignIn:(id)s {
  (void)s;
  [self show]; [self showTab:@"account"];
  if (!sheet) [self buildSheet];
  if ([sheet isVisible]) return;
  [sheetError setStringValue:@""];
  [continueButton setEnabled:YES];
  [self showStep:nil];
  [NSApp beginSheet:sheet modalForWindow:window modalDelegate:self didEndSelector:@selector(sheetEnded:code:context:) contextInfo:NULL];
}
- (void)sheetEnded:(NSWindow *)w code:(int)c context:(void *)x { (void)c; (void)x; [w orderOut:nil]; }
- (void)endSheet { [signin stop]; signin = nil; [spinner stopAnimation:nil]; if ([sheet isVisible]) [NSApp endSheet:sheet]; [self refresh]; }
- (void)cancelSignIn:(id)s { (void)s; [self endSheet]; }
- (void)copyLink:(id)s {
  NSPasteboard *pb = [NSPasteboard generalPasteboard]; (void)s;
  [pb declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
  [pb setString:[linkField stringValue] forType:NSStringPboardType];
}
- (void)openLink:(id)s { (void)s; [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:[linkField stringValue]]]; }

- (void)startSignIn:(id)s {
  NSString *server = [[serverField stringValue] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  (void)s;
  if (![server length]) { [sheetError setStringValue:@"Type your Nextcloud's address first, like cloud.example.org."]; return; }
  if (![controller engine]) { [sheetError setStringValue:@"NextBridge's engine is missing. Reinstall NextBridge."]; return; }
  [sheetError setStringValue:@""];
  [continueButton setEnabled:NO];
  sawError = NO;
  signin = [NBTask run:[controller engine] args:[NSArray arrayWithObjects:@"-p", @"add", server, nil] input:nil
                target:self line:@selector(signinLine:task:) done:@selector(signinDone:) tag:@"signin"];
}
- (void)signinLine:(NSString *)l task:(NBTask *)t {
  (void)t;
  if ([l hasPrefix:@"LINK "]) [self showStep:[l substringFromIndex:5]];
  else if ([l hasPrefix:@"EXPIRES "]) {
    int m = [[l substringFromIndex:8] intValue] / 60;
    if (m > 0) [waitLabel setStringValue:[NSString stringWithFormat:U("Waiting for you to grant access" NB_ELLIPSIS " (the link works for %d minutes)"), m]];
  } else if ([l hasPrefix:@"USER "]) [waitLabel setStringValue:[NSString stringWithFormat:U("Signed in as %@. Finishing" NB_ELLIPSIS), [l substringFromIndex:5]]];
  else if ([l hasPrefix:@"ERROR "]) {
    sawError = YES;
    [self showStep:nil];
    [sheetError setStringValue:[l substringFromIndex:6]];
    [continueButton setEnabled:YES];
  }
}
- (void)signinDone:(NBTask *)t {
  if (t != signin) return;                           /* cancelled: a newer one may run */
  signin = nil;
  if ([t status] == 0) { [self endSheet]; [controller refreshStatus]; return; }
  if (!sawError) {
    [self showStep:nil];
    [sheetError setStringValue:[[t errorText] length] ? [t errorText] : @"The sign-in stopped."];
  }
  [continueButton setEnabled:YES];
}
@end
