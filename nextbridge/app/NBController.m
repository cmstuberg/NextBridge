#import "NBController.h"
#import "NBDrive.h"
#import "NBClipboard.h"
#import "NBPrefs.h"
#import "NBBrowser.h"
#import "NBFolders.h"
#import "NBUI.h"
#import <Sparkle/Sparkle.h>
#include <stdlib.h>

NSString *const NBAccountChangedNotification = @"NBAccountChanged";
NSString *const NBSyncChangedNotification = @"NBSyncChanged";
#define NOTE_STATUS @"io.github.cmstuberg.NextBridge.status"
#define NOTE_COMMAND @"io.github.cmstuberg.NextBridge.command"
#define UP "\xe2\x86\x91"
#define DOWN "\xe2\x86\x93"
#define ARROW "\xe2\x86\x92"
#define CROSS "\xc3\x97"
#define RECENT_MAX 8

@interface NBController (Private)
- (void)rebuildMenu;
- (void)readStatus:(BOOL)first;
- (void)saveRecent;
- (BOOL)signedIn;
@end

@implementation NBController

- (id)init {
  if ((self = [super init])) { recent = [[NSMutableArray alloc] init]; fetching = [[NSMutableArray alloc] init]; }
  return self;
}
- (void)dealloc {
  [item release]; [view release]; [menu release]; [notifier release]; [prefs release]; [browser release]; [uploadPicker release];
  [pendingUploads release]; [supportDir release]; [engine release]; [account release]; [recent release]; [uiTestDir release];
  [folders release]; [syncStatus release]; [fetching release];
  [super dealloc];
}
- (void)setUITestDir:(NSString *)d { [uiTestDir release]; uiTestDir = [d copy]; }
- (NSDictionary *)account { return account; }
- (NBNotifier *)notifier { return notifier; }
- (NSDictionary *)folders { return folders; }
- (NSDictionary *)syncStatus { return syncStatus; }
- (BOOL)signedIn { return [[account objectForKey:@"signedIn"] boolValue]; }
- (NBBrowser *)browser { if (!browser) browser = [[NBBrowser alloc] initWithController:self]; return browser; }

/* ---- the engine: Resources/nextbridge -> Application Support (only when it changed) ---- */
- (NSString *)engine {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *src = [[NSBundle mainBundle] pathForResource:@"nextbridge" ofType:nil];
  NSString *ca = [[NSBundle mainBundle] pathForResource:@"cacert" ofType:@"pem"];
  NSString *dst = [supportDir stringByAppendingPathComponent:@"nextbridge"];
  NSDictionary *sa, *da;
  if (!src) return nil;
  sa = [fm fileAttributesAtPath:src traverseLink:YES]; da = [fm fileAttributesAtPath:dst traverseLink:NO];
  if (!da || [sa fileSize] != [da fileSize] || ![[sa fileModificationDate] isEqualToDate:[da fileModificationDate]]) {
    NSString *tmp = [dst stringByAppendingString:@".new"];
    [fm removeFileAtPath:tmp handler:nil];
    if (![fm copyPath:src toPath:tmp handler:nil]) return nil;
    [fm changeFileAttributes:[NSDictionary dictionaryWithObjectsAndKeys:[sa fileModificationDate], NSFileModificationDate,
                              [NSNumber numberWithInt:0755], NSFilePosixPermissions, nil] atPath:tmp];
    if (rename([tmp fileSystemRepresentation], [dst fileSystemRepresentation])) return nil;
    if (da) engineReplaced = YES;                     /* (an update, not the first copy) */
  }
  if (ca) {
    NSString *cd = [supportDir stringByAppendingPathComponent:@"cacert.pem"];
    NSDictionary *ca1 = [fm fileAttributesAtPath:ca traverseLink:YES], *ca2 = [fm fileAttributesAtPath:cd traverseLink:NO];
    if (!ca2 || [ca1 fileSize] != [ca2 fileSize]) { [fm removeFileAtPath:cd handler:nil]; [fm copyPath:ca toPath:cd handler:nil]; }
  }
  if (!engine) engine = [dst retain];
  return engine;
}

/* ---- launch ---- */
- (void)applicationWillFinishLaunching:(NSNotification *)n {
  (void)n;   /* nextbridge:// from the Finder's right-click items (also the one that launched us) */
  [[NSAppleEventManager sharedAppleEventManager] setEventHandler:self andSelector:@selector(getURL:withReplyEvent:)
                                                   forEventClass:kInternetEventClass andEventID:kAEGetURL];
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
  const char *sd = getenv("NEXTBRIDGE_SUPPORT_DIR");
  NSFileManager *fm = [NSFileManager defaultManager];
  (void)n;
  supportDir = sd && *sd ? [[NSString alloc] initWithUTF8String:sd]
             : [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/NextBridge"] retain];
  if (![fm fileExistsAtPath:supportDir]) {
    [fm createDirectoryAtPath:[supportDir stringByDeletingLastPathComponent] attributes:nil];
    [fm createDirectoryAtPath:supportDir attributes:[NSDictionary dictionaryWithObject:[NSNumber numberWithInt:0700] forKey:NSFilePosixPermissions]];
  }
  { NSArray *r = [NSArray arrayWithContentsOfFile:[supportDir stringByAppendingPathComponent:@"recent.plist"]]; unsigned i;
    for (i = 0; i < [r count]; i++) if ([[r objectAtIndex:i] objectForKey:@"remote"]) [recent addObject:[r objectAtIndex:i]]; }
  notifier = [[NBNotifier alloc] init];
  item = [[[NSStatusBar systemStatusBar] statusItemWithLength:26] retain];
  view = [[NBStatusView alloc] initWithStatusItem:item delegate:self];
  [item setView:view];
  [view setFaded:YES];
  menu = [[NSMenu alloc] initWithTitle:@"NextBridge"];
  [menu setAutoenablesItems:NO];
  if (![self engine]) {
    NSAlert *a = [NSAlert alertWithMessageText:@"NextBridge can't start its engine." defaultButton:@"Quit" alternateButton:nil otherButton:nil
                     informativeTextWithFormat:@"It couldn't copy it into %@. Check that the folder can be written to, then open NextBridge again.", supportDir];
    [NSApp activateIgnoringOtherApps:YES]; [a runModal]; [NSApp terminate:nil];
  }
  drive = [[NBDrive alloc] initWithController:self];
  clipboard = [[NBClipboard alloc] initWithController:self];
  [[NSDistributedNotificationCenter defaultCenter] addObserver:self selector:@selector(agentStatus:) name:NOTE_STATUS object:nil
                                               suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
  [self readStatus:YES];
  [self refreshStatus];
  if (uiTestDir) [self performSelector:@selector(runUITest) withObject:nil afterDelay:0.5];
  else [SUUpdater sharedUpdater];   /* scheduled update checks (Sparkle asks once whether to) */
}

/* ---- account ---- */
- (void)statusDone:(NBTask *)t {
  NSDictionary *d = nil;
  if ([t status] == 0) {
    NSString *err = nil;
    d = [NSPropertyListSerialization propertyListFromData:[[t output] dataUsingEncoding:NSUTF8StringEncoding]
                                         mutabilityOption:NSPropertyListImmutable format:NULL errorDescription:&err];
  }
  if (![d isKindOfClass:[NSDictionary class]]) d = [NSDictionary dictionary];
  [account release]; account = [d retain];
  [view setFaded:![self signedIn]];
  [[NSNotificationCenter defaultCenter] postNotificationName:NBAccountChangedNotification object:self];
  [self refreshFolders];
  if ([self signedIn] && !driveTried && !uiTestDir) {        /* the Nextcloud disk, if wanted at launch */
    driveTried = YES;
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"DriveAtLaunch"]) [drive connect];
  }
}
- (void)applicationWillTerminate:(NSNotification *)n { (void)n; [drive forceOff]; [clipboard stop]; }
- (NBDrive *)drive { return drive; }
- (NBClipboard *)clipboard { return clipboard; }
- (void)driveConnect:(id)s { (void)s; [drive connect]; }
- (void)driveEject:(id)s { (void)s; [drive eject]; }
- (void)driveOpen:(id)s { (void)s; if ([drive path]) [[NSWorkspace sharedWorkspace] openFile:[drive path]]; }
- (void)refreshStatus {
  if ([self engine]) [NBTask run:engine args:[NSArray arrayWithObject:@"status"] input:nil target:self line:NULL done:@selector(statusDone:) tag:@"status"];
}

/* ---- synced folders and the agent ---- */
- (void)foldersDone:(NBTask *)t {
  NSDictionary *d = nil; NSString *err = nil;
  if ([t status] == 0)
    d = [NSPropertyListSerialization propertyListFromData:[[t output] dataUsingEncoding:NSUTF8StringEncoding] mutabilityOption:NSPropertyListImmutable format:NULL errorDescription:&err];
  if (![d isKindOfClass:[NSDictionary class]]) return;
  [folders release]; folders = [d retain];
  if ([self mirrorDir] && !pluginChecked && !uiTestDir) { pluginChecked = YES; [self installFinderPlugin]; }
  /* something to sync and signed in, but no agent yet (first folder, after signing in again) or an old one */
  if ([self signedIn] && ([[folders objectForKey:@"folders"] count] || [self mirrorDir]) && !uiTestDir &&
      (![[folders objectForKey:@"installed"] boolValue] || engineReplaced)) {
    engineReplaced = NO;                              /* install = unload + load: the new engine runs */
    [NBTask run:engine args:[NSArray arrayWithObject:@"install"] input:nil target:self line:NULL done:@selector(installed:) tag:@"install"];
  }
  [[NSNotificationCenter defaultCenter] postNotificationName:NBSyncChangedNotification object:self];
}
- (void)installed:(NBTask *)t { (void)t; [self refreshFolders]; }
- (void)refreshFolders {
  if ([self engine]) [NBTask run:engine args:[NSArray arrayWithObject:@"folders"] input:nil target:self line:NULL done:@selector(foldersDone:) tag:@"folders"];
}
/* the agent's status.plist; its new events become notes (the first read only notes where it is) */
- (void)readStatus:(BOOL)first {
  NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:[supportDir stringByAppendingPathComponent:@"status.plist"]];
  NSArray *ev = [d objectForKey:@"events"]; unsigned i; BOOL waiting = NO; NSEnumerator *e; NSDictionary *f;
  if (!d) return;
  [syncStatus release]; syncStatus = [d retain];
  if (first) lastEvent = [[d objectForKey:@"eventSeq"] intValue];
  for (i = 0; i < [ev count]; i++) {
    NSDictionary *x = [ev objectAtIndex:i]; int ident = [[x objectForKey:@"id"] intValue];
    if (ident <= lastEvent) continue;
    lastEvent = ident;
    if (![notifier note:[x objectForKey:@"type"] title:[x objectForKey:@"title"] text:[x objectForKey:@"text"]] &&
        ([[x objectForKey:@"type"] isEqual:NBNoteConflict] || [[x objectForKey:@"type"] isEqual:NBNoteSyncProblem]))
      [view setAttention:YES];                        /* no note shown: the dot says "look at the menu" */
  }
  e = [[d objectForKey:@"folders"] objectEnumerator];
  while ((f = [e nextObject])) if ([[f objectForKey:@"pendingDeletes"] intValue]) waiting = YES;
  if (waiting) [view setAttention:YES];               /* needs an answer, Growl or not */
  [[NSNotificationCenter defaultCenter] postNotificationName:NBSyncChangedNotification object:self];
}
- (void)agentStatus:(NSNotification *)n { (void)n; [self readStatus:NO]; }

static NSString *ago(NSDate *d) {
  int s = d ? (int)-[d timeIntervalSinceNow] : -1;
  if (s < 0) return @"";
  if (s < 60) return @"just now";
  if (s < 3600) return [NSString stringWithFormat:@"%d minute%s ago", s / 60, s / 60 == 1 ? "" : "s"];
  if (s < 86400) return [NSString stringWithFormat:@"%d hour%s ago", s / 3600, s / 3600 == 1 ? "" : "s"];
  return [NSString stringWithFormat:@"%d days ago", s / 86400];
}
- (NSString *)describeFolder:(NSString *)remote {
  NSDictionary *f = [[syncStatus objectForKey:@"folders"] objectForKey:remote];
  if ([remote isEqual:@"\nmirror"] && [f objectForKey:@"lastSync"] && ![f objectForKey:@"error"] && ![[f objectForKey:@"pendingDeletes"] intValue])
    return [NSString stringWithFormat:@"Up to date, %d files", [[f objectForKey:@"files"] intValue]];
  if ([[f objectForKey:@"pendingDeletes"] intValue]) return [NSString stringWithFormat:@"%d deletes wait for your answer", [[f objectForKey:@"pendingDeletes"] intValue]];
  if ([f objectForKey:@"error"]) return [f objectForKey:@"error"];
  if ([[syncStatus objectForKey:@"current"] isEqual:remote] && [[syncStatus objectForKey:@"state"] isEqual:@"syncing"]) return U("Syncing" NB_ELLIPSIS);
  if ([f objectForKey:@"lastSync"]) return [NSString stringWithFormat:@"Synced %@, %d files", ago([f objectForKey:@"lastSync"]), [[f objectForKey:@"files"] intValue]];
  return U("Waiting for the first sync" NB_ELLIPSIS);
}
- (NSString *)syncLine {
  NSString *st = [syncStatus objectForKey:@"state"];
  if ([[folders objectForKey:@"paused"] boolValue] || [st isEqual:@"paused"]) return @"Syncing is paused";
  if ([st isEqual:@"syncing"]) return [NSString stringWithFormat:U("Syncing %@" NB_ELLIPSIS), [syncStatus objectForKey:@"current"]];
  if ([st isEqual:@"offline"]) return @"Offline: syncs again when the server can be reached";
  if ([st isEqual:@"problem"]) return @"Some folders didn't sync (see Preferences)";
  if ([syncStatus objectForKey:@"lastPass"]) return [NSString stringWithFormat:@"Synced folders up to date, checked %@%@", ago([syncStatus objectForKey:@"lastPass"]),
                                                      [[syncStatus objectForKey:@"route"] isEqual:@"home"] ? @" (home network)" : @""];
  return U("Waiting for the first sync" NB_ELLIPSIS);
}

/* ---- the menu ---- */
static NSMenuItem *add(NSMenu *m, NSString *title, id target, SEL action) {
  NSMenuItem *i = [m addItemWithTitle:title action:action keyEquivalent:@""];
  [i setTarget:target]; [i setEnabled:action != NULL];
  return i;
}
- (NSString *)host {
  NSString *s = [account objectForKey:@"server"];
  NSURL *u = [NSURL URLWithString:[s rangeOfString:@"://"].location == NSNotFound ? [@"https://" stringByAppendingString:s] : s];
  return [u host] ? [u host] : s;
}
- (void)rebuildMenu {
  NSMenuItem *i; unsigned k; BOOL in = [self signedIn]; NSArray *pairs = [folders objectForKey:@"folders"];
  while ([menu numberOfItems]) [menu removeItemAtIndex:0];
  if (!in) {
    add(menu, @"Not signed in to Nextcloud", nil, NULL);
    add(menu, U("Sign In" NB_ELLIPSIS), self, @selector(signIn:));
    [menu addItem:[NSMenuItem separatorItem]];
  } else {
    i = add(menu, U("Browse Nextcloud" NB_ELLIPSIS), self, @selector(browse:));
    [i setKeyEquivalent:@"b"];
    if ([self mirrorDir]) add(menu, @"Open Nextcloud in the Finder", self, @selector(openMirror:));
    if ([drive connected]) { add(menu, @"Open Nextcloud Disk", self, @selector(driveOpen:)); add(menu, @"Eject Nextcloud Disk", self, @selector(driveEject:)); }
    else if ([drive busy]) add(menu, U("Nextcloud Disk: connecting" NB_ELLIPSIS), nil, NULL);
    else {
      add(menu, @"Connect Nextcloud Disk", self, @selector(driveConnect:));
      if ([drive problem]) { NSMenuItem *pi = add(menu, [drive problem], nil, NULL); [pi setIndentationLevel:1]; }
    }
    add(menu, U("Upload Files" NB_ELLIPSIS), self, @selector(chooseUploads:));
    i = add(menu, @"Clipboard", nil, NULL); [i setEnabled:YES]; [i setSubmenu:[clipboard menu]];
    if ([fetching count]) add(menu, [NSString stringWithFormat:U("Downloading %@" NB_ELLIPSIS), [[fetching objectAtIndex:0] lastPathComponent]], nil, NULL);
    if (browser && [browser transferring]) add(menu, U("Transfers under way " NB_DASH " Show"), self, @selector(browse:));
    [menu addItem:[NSMenuItem separatorItem]];
  }
  if (in && [pairs count]) {                             /* ---- synced folders ---- */
    NSEnumerator *e = [[[syncStatus objectForKey:@"folders"] allKeys] objectEnumerator]; NSString *r;
    BOOL paused = [[folders objectForKey:@"paused"] boolValue];
    add(menu, [self syncLine], nil, NULL);
    while ((r = [e nextObject])) {
      int n = [[[[syncStatus objectForKey:@"folders"] objectForKey:r] objectForKey:@"pendingDeletes"] intValue];
      if (n) { i = add(menu, [NSString stringWithFormat:U("%@: %d files would be deleted " NB_DASH " Decide" NB_ELLIPSIS), [r isEqual:@"\nmirror"] ? @"Nextcloud folder" : r, n], self, @selector(decideDeletes:));
               [i setRepresentedObject:[NSArray arrayWithObjects:r, [NSNumber numberWithInt:n], nil]]; }
    }
    i = add(menu, @"Sync Now", self, @selector(syncNow:)); [i setEnabled:!paused];
    add(menu, paused ? @"Resume Syncing" : @"Pause Syncing", self, @selector(togglePause:));
    { NSMenu *sub = [[[NSMenu alloc] initWithTitle:@"Synced Folders"] autorelease];
      for (k = 0; k < [pairs count]; k++) {
        NSDictionary *p = [pairs objectAtIndex:k];
        i = add(sub, [NSString stringWithFormat:U("%@ " ARROW " %@"), [[p objectForKey:@"local"] stringByAbbreviatingWithTildeInPath], [p objectForKey:@"remote"]], self, @selector(openLocal:));
        [i setRepresentedObject:[p objectForKey:@"local"]];
      }
      [sub addItem:[NSMenuItem separatorItem]];
      add(sub, U("Sync Another Folder" NB_ELLIPSIS), self, @selector(syncAFolder:));
      i = add(menu, @"Synced Folders", nil, NULL); [i setEnabled:YES]; [i setSubmenu:sub]; }
    if ([[syncStatus objectForKey:@"recent"] count]) {
      NSMenu *sub = [[[NSMenu alloc] initWithTitle:@"Recent Changes"] autorelease]; NSArray *rc = [syncStatus objectForKey:@"recent"];
      for (k = 0; k < [rc count] && k < 12; k++) {
        NSDictionary *c = [rc objectAtIndex:k]; NSString *kind = [c objectForKey:@"kind"], *mark;
        mark = [kind isEqual:@"up"] ? U(UP) : [kind isEqual:@"down"] ? U(DOWN) : [kind hasPrefix:@"delete"] ? U(CROSS) : [kind hasPrefix:@"move"] ? U(ARROW) : @"!";
        i = add(sub, [NSString stringWithFormat:@"%@ %@", mark, [c objectForKey:@"path"]], self, @selector(revealChange:));
        [i setRepresentedObject:[c objectForKey:@"local"] ? [c objectForKey:@"local"] : @""];
      }
      i = add(menu, @"Recent Changes", nil, NULL); [i setEnabled:YES]; [i setSubmenu:sub];
    }
    [menu addItem:[NSMenuItem separatorItem]];
  } else if (in) {
    add(menu, U("Sync a Folder on This Mac" NB_ELLIPSIS), self, @selector(syncAFolder:));
    [menu addItem:[NSMenuItem separatorItem]];
  }
  if ([recent count]) {
    add(menu, @"Recent Uploads", nil, NULL);
    for (k = 0; k < [recent count] && k < RECENT_MAX; k++) {
      NSDictionary *r = [recent objectAtIndex:k];
      i = add(menu, [r objectForKey:@"name"], self, @selector(showUpload:)); [i setRepresentedObject:r]; [i setIndentationLevel:1];
      [i setToolTip:[NSString stringWithFormat:@"In Nextcloud: %@ (choose to show it there)", [r objectForKey:@"remote"]]];
    }
    add(menu, @"Clear Recent Uploads", self, @selector(clearRecent:));
    [menu addItem:[NSMenuItem separatorItem]];
  } else if (in) {
    add(menu, @"Drop files on this icon to upload them", nil, NULL);
    [menu addItem:[NSMenuItem separatorItem]];
  }
  add(menu, U("Preferences" NB_ELLIPSIS), self, @selector(showPrefs:));
  add(menu, U("Check for Updates" NB_ELLIPSIS), self, @selector(checkForUpdates:));
  add(menu, @"About NextBridge", self, @selector(about:));
  add(menu, @"Quit NextBridge", NSApp, @selector(terminate:));
}
- (void)statusViewWantsMenu:(NBStatusView *)v {
  (void)v;
  if ([self signedIn]) [clipboard refresh];              /* (fills in while the menu is open) */
  [self rebuildMenu];
  [view setAttention:NO];
  [view setHighlighted:YES];
  [item popUpStatusItemMenu:menu];
  [view setHighlighted:NO];
}

/* ---- menu actions ---- */
- (IBAction)browse:(id)s { (void)s; [[self browser] show]; }
- (IBAction)showPrefs:(id)s {
  (void)s;
  if (!prefs) prefs = [[NBPrefs alloc] initWithController:self];
  [prefs show];
}
- (void)signIn:(id)s { [self showPrefs:s]; [prefs beginSignIn:s]; }
- (void)checkForUpdates:(id)s { [NSApp activateIgnoringOtherApps:YES]; [[SUUpdater sharedUpdater] checkForUpdates:s]; }
- (void)about:(id)s { (void)s; [NSApp activateIgnoringOtherApps:YES]; [NSApp orderFrontStandardAboutPanel:nil]; }
- (void)syncNow:(id)s {
  (void)s;
  [[NSDistributedNotificationCenter defaultCenter] postNotificationName:NOTE_COMMAND object:@"sync" userInfo:nil deliverImmediately:YES];
}
- (void)togglePause:(id)s {
  (void)s;
  [NBTask run:engine args:[NSArray arrayWithObject:[[folders objectForKey:@"paused"] boolValue] ? @"resume" : @"pause"] input:nil
       target:self line:NULL done:@selector(installed:) tag:@"pause"];
}
- (void)syncAFolder:(id)s { [self showPrefs:s]; [prefs addFolder:s]; }
- (void)openLocal:(NSMenuItem *)i { [[NSWorkspace sharedWorkspace] openFile:[i representedObject]]; }
- (void)revealChange:(NSMenuItem *)i {
  NSString *p = [i representedObject];
  if (![p length]) return;
  if ([[NSFileManager defaultManager] fileExistsAtPath:p]) [[NSWorkspace sharedWorkspace] selectFile:p inFileViewerRootedAtPath:@""];
  else [[NSWorkspace sharedWorkspace] openFile:[p stringByDeletingLastPathComponent]];
}
- (void)decideDeletes:(NSMenuItem *)i {
  NSString *r = [[i representedObject] objectAtIndex:0]; int n = [[[i representedObject] objectAtIndex:1] intValue], choice;
  NSString *shown = [r isEqual:@"\nmirror"] ? @"the Nextcloud folder" : r;
  if ([r isEqual:@"\nmirror"]) r = @"Nextcloud";
  [NSApp activateIgnoringOtherApps:YES];
  choice = NSRunAlertPanel([NSString stringWithFormat:@"Delete %d files in \"%@\" on both sides?", n, shown],
    @"They were deleted on this Mac or in Nextcloud, and NextBridge would delete them on the other side too (into the Trash, or into Nextcloud's trash). "
     "If that wasn't meant, put them back: they're copied back from the side that still has them.",
    @"Put Them Back", @"Decide Later", @"Delete Them");
  if (choice == NSAlertDefaultReturn) [NBTask run:engine args:[NSArray arrayWithObjects:@"restore-deletes", r, nil] input:nil target:self line:NULL done:NULL tag:@"deletes"];
  else if (choice == NSAlertOtherReturn) [NBTask run:engine args:[NSArray arrayWithObjects:@"allow-deletes", r, nil] input:nil target:self line:NULL done:NULL tag:@"deletes"];
}

/* ---- uploads: from the icon or the menu, into a folder of your choosing ---- */
- (void)statusView:(NBStatusView *)v dropped:(NSArray *)paths { (void)v; [self uploadFiles:paths]; }
- (void)chooseUploads:(id)s {
  NSOpenPanel *p = [NSOpenPanel openPanel]; (void)s;
  [p setCanChooseFiles:YES]; [p setCanChooseDirectories:YES]; [p setAllowsMultipleSelection:YES];
  [p setPrompt:@"Choose"]; [p setTitle:@"Upload to Nextcloud"];
  [NSApp activateIgnoringOtherApps:YES];
  if ([p runModalForTypes:nil] == NSOKButton) [self uploadFiles:[p filenames]];
}
- (void)uploadFiles:(NSArray *)paths {
  NSString *last = [[NSUserDefaults standardUserDefaults] stringForKey:@"LastUploadFolder"];
  if (![paths count]) return;
  if (![self signedIn]) {
    [NSApp activateIgnoringOtherApps:YES];
    if (NSRunAlertPanel(@"NextBridge isn't signed in yet.", @"Sign in to your Nextcloud first; then drop the files again.",
                        U("Sign In" NB_ELLIPSIS), @"Cancel", nil) == NSAlertDefaultReturn) [self signIn:nil];
    return;
  }
  [pendingUploads release]; pendingUploads = [paths copy];
  if (!uploadPicker) uploadPicker = [[NBFolderPicker alloc] initWithController:self];
  [uploadPicker setTitle:[paths count] == 1 ? [NSString stringWithFormat:@"Upload \"%@\" to Nextcloud", [[paths objectAtIndex:0] lastPathComponent]]
                                            : [NSString stringWithFormat:@"Upload %u items to Nextcloud", (unsigned)[paths count]]
                 message:@"Choose the folder to put it in (or make a new one). Nothing is shared: make a link later in Browse Nextcloud, if you want one."
                  button:@"Upload Here" allowTop:YES newFolder:YES select:last];
  [uploadPicker beginForWindow:nil target:self done:@selector(uploadPlace:)];
}
- (void)uploadPlace:(NSString *)folder {
  if (!folder || !pendingUploads) return;
  [[NSUserDefaults standardUserDefaults] setObject:folder forKey:@"LastUploadFolder"];
  [[NSUserDefaults standardUserDefaults] synchronize];
  [view setProgress:0];
  [[self browser] uploadPaths:pendingUploads into:folder];
  [pendingUploads release]; pendingUploads = nil;
}
- (void)uploaded:(NSString *)remote {
  [recent insertObject:[NSDictionary dictionaryWithObjectsAndKeys:[remote lastPathComponent], @"name", remote, @"remote", [NSDate date], @"date", nil] atIndex:0];
  [self saveRecent];
  if (![browser transferring]) { [view setProgress:-1]; [view flashDone]; }
}
- (void)showUpload:(NSMenuItem *)i { [[self browser] showPath:[[i representedObject] objectForKey:@"remote"]]; }
- (void)saveRecent {
  while ([recent count] > 30) [recent removeLastObject];
  [recent writeToFile:[supportDir stringByAppendingPathComponent:@"recent.plist"] atomically:YES];
}
- (void)clearRecent:(id)s { (void)s; [recent removeAllObjects]; [self saveRecent]; }

/* ---- Nextcloud in the Finder: placeholders, Download Now / Free Up Space, the Finder plugin ---- */
- (NSString *)mirrorDir {
  NSDictionary *m = [folders objectForKey:@"mirror"];
  return [[m objectForKey:@"enabled"] boolValue] && [[m objectForKey:@"local"] length] ? [m objectForKey:@"local"] : nil;
}
- (NSArray *)fetching { return fetching; }
- (void)openMirror:(id)s { (void)s; if ([self mirrorDir]) [[NSWorkspace sharedWorkspace] openFile:[self mirrorDir]]; }
static BOOL inside(NSString *p, NSString *root) { return root && ([p isEqualToString:root] || [p hasPrefix:[root stringByAppendingString:@"/"]]); }
- (NSString *)remoteForLocal:(NSString *)path0 {
  NSString *path = [path0 stringByResolvingSymlinksInPath], *m = [[self mirrorDir] stringByResolvingSymlinksInPath];
  NSArray *pairs = [folders objectForKey:@"folders"]; unsigned i;
  for (i = 0; i < [pairs count]; i++) {
    NSString *l = [[[pairs objectAtIndex:i] objectForKey:@"local"] stringByResolvingSymlinksInPath];
    if (inside(path, l)) return [[[pairs objectAtIndex:i] objectForKey:@"remote"] stringByAppendingString:[path substringFromIndex:[l length]]];
  }
  if (inside(path, m)) return [path length] > [m length] ? [path substringFromIndex:[m length] + 1] : @"";
  return nil;
}
- (void)fetched:(NBTask *)t {
  NSString *p = [t tag];
  if ([t status]) { [NSApp activateIgnoringOtherApps:YES]; NSRunAlertPanel([NSString stringWithFormat:@"\"%@\" didn't download.", [p lastPathComponent]], @"%@", @"OK", nil, nil, [t errorText]); }
  else if ([p hasPrefix:@"\nopen "]) {
    p = [p substringFromIndex:6];
    if (!uiTestDir) [[NSWorkspace sharedWorkspace] openFile:p];   /* (it's a real file now: its own app) */
  }
  if ([p hasPrefix:@"\n"]) p = [p substringFromIndex:[p rangeOfString:@" "].location + 1];
  [fetching removeObject:p];
  if (![fetching count]) { [view setProgress:-1]; if (![t status]) [view flashDone]; }
}
- (void)openPlaceholders:(NSArray *)paths open:(BOOL)openIt {
  unsigned i;
  for (i = 0; i < [paths count]; i++) {
    NSString *p = [paths objectAtIndex:i];
    if ([fetching containsObject:p]) continue;
    [fetching addObject:p];
    [view setProgress:0.0];
    [NBTask run:[self engine] args:[NSArray arrayWithObjects:@"-p", @"download", p, nil] input:nil target:self line:NULL done:@selector(fetched:)
            tag:[NSString stringWithFormat:@"\n%@ %@", openIt ? @"open" : @"keep", p]];
  }
}
- (void)freed:(NBTask *)t {
  if ([t status]) { [NSApp activateIgnoringOtherApps:YES]; NSRunAlertPanel(@"That couldn't be freed.", @"%@", @"OK", nil, nil, [t errorText]); }
  else if ([[t output] rangeOfString:@"DONE "].location != NSNotFound) {
    NSArray *f = [[[[t output] substringFromIndex:[[t output] rangeOfString:@"DONE "].location + 5] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] componentsSeparatedByString:@" "];
    if ([f count] == 3 && [[f objectAtIndex:2] intValue]) {
      [NSApp activateIgnoringOtherApps:YES];
      NSRunAlertPanel(@"Some files weren't freed.", @"%d of them changed on this Mac since they last synced. They go up to Nextcloud first; free them again afterwards.", @"OK", nil, nil, [[f objectAtIndex:2] intValue]);
    }
  }
}
- (void)freePaths:(NSArray *)paths {
  unsigned i;
  for (i = 0; i < [paths count]; i++)
    [NBTask run:[self engine] args:[NSArray arrayWithObjects:@"-p", @"free", [paths objectAtIndex:i], nil] input:nil target:self line:NULL done:@selector(freed:) tag:@"free"];
}
/* the Finder opens a placeholder with NextBridge (its creator code): download it, then open it */
- (void)application:(NSApplication *)app openFiles:(NSArray *)paths {
  NSMutableArray *ph = [NSMutableArray array]; unsigned i;
  for (i = 0; i < [paths count]; i++) {
    NSDictionary *a = [[NSFileManager defaultManager] fileAttributesAtPath:[paths objectAtIndex:i] traverseLink:NO];
    if ([[a objectForKey:NSFileHFSTypeCode] unsignedLongValue] == 'NBph') [ph addObject:[paths objectAtIndex:i]];
  }
  [self openPlaceholders:ph open:YES];
  [app replyToOpenOrPrint:NSApplicationDelegateReplySuccess];
}
/* nextbridge://download|free|share|show?path=...&path=... (the Finder's right-click items) */
- (void)getURL:(NSAppleEventDescriptor *)ev withReplyEvent:(NSAppleEventDescriptor *)reply {
  NSString *u = [[ev paramDescriptorForKeyword:keyDirectObject] stringValue], *verb, *q;
  NSMutableArray *paths = [NSMutableArray array]; NSArray *parts; unsigned i; NSRange r;
  (void)reply;
  if (![u hasPrefix:@"nextbridge://"]) return;
  u = [u substringFromIndex:13];
  r = [u rangeOfString:@"?"];
  verb = r.location == NSNotFound ? u : [u substringToIndex:r.location];
  q = r.location == NSNotFound ? @"" : [u substringFromIndex:r.location + 1];
  parts = [q componentsSeparatedByString:@"&"];
  for (i = 0; i < [parts count]; i++)
    if ([[parts objectAtIndex:i] hasPrefix:@"path="]) {
      NSString *p = [[[parts objectAtIndex:i] substringFromIndex:5] stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
      if (p) [paths addObject:p];
    }
  if (![paths count]) return;
  if ([verb isEqual:@"download"]) [self openPlaceholders:paths open:NO];
  else if ([verb isEqual:@"free"]) [self freePaths:paths];
  else {
    NSString *remote = [self remoteForLocal:[paths objectAtIndex:0]];
    if (!remote) return;
    if ([verb isEqual:@"share"]) [[self browser] sharePath:remote];
    else [[self browser] showPath:remote];
  }
}
/* the right-click items live in ~/Library/Contextual Menu Items (the Finder loads them at its start) */
- (void)installFinderPlugin {
  const char *cmd = getenv("NEXTBRIDGE_CM_DIR");
  NSString *dir = cmd && *cmd ? [NSString stringWithUTF8String:cmd] : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Contextual Menu Items"];
  NSString *src = [[NSBundle mainBundle] pathForResource:@"NextBridge" ofType:@"plugin"], *dst = [dir stringByAppendingPathComponent:@"NextBridge.plugin"];
  NSString *v1 = [[NSDictionary dictionaryWithContentsOfFile:[src stringByAppendingPathComponent:@"Contents/Info.plist"]] objectForKey:@"CFBundleVersion"];
  NSString *v2 = [[NSDictionary dictionaryWithContentsOfFile:[dst stringByAppendingPathComponent:@"Contents/Info.plist"]] objectForKey:@"CFBundleVersion"];
  NSFileManager *fm = [NSFileManager defaultManager];
  if (!src || (v2 && [v1 isEqual:v2])) return;
  [fm createDirectoryAtPath:dir attributes:nil];
  [fm removeFileAtPath:dst handler:nil];
  if (![fm copyPath:src toPath:dst handler:nil]) return;
  if (cmd && *cmd) return;                                 /* (tests) */
  [NSApp activateIgnoringOtherApps:YES];
  if (NSRunAlertPanel(@"Relaunch the Finder now?", @"So that it shows NextBridge's items when you right-click files in the Nextcloud folder (Download Now, Free Up Space, Share Link...). Finder windows reopen as they were.",
                      @"Relaunch Finder", @"Later", nil) == NSAlertDefaultReturn) {
    NSAppleScript *q = [[[NSAppleScript alloc] initWithSource:@"tell application \"Finder\" to quit"] autorelease];
    [q executeAndReturnError:nil];
    [[NSWorkspace sharedWorkspace] performSelector:@selector(launchApplication:) withObject:@"Finder" afterDelay:1.5];
  }
}

/* ---- pairing a Nextcloud folder (from the window) with a folder on this Mac ---- */
- (void)syncRemoteFolder:(NSString *)remote {
  NSOpenPanel *p = [NSOpenPanel openPanel];
  [p setCanChooseFiles:NO]; [p setCanChooseDirectories:YES]; [p setCanCreateDirectories:YES];
  [p setPrompt:@"Sync with This Folder"];
  [p setMessage:[NSString stringWithFormat:@"Choose the folder on this Mac to keep in step with \"%@\". Both keep their files: what's only on one side is copied to the other.", [remote length] ? remote : @"Nextcloud"]];
  [NSApp activateIgnoringOtherApps:YES];
  if ([p runModalForDirectory:NSHomeDirectory() file:nil types:nil] == NSOKButton)
    [self addPairLocal:[p filename] remote:remote window:[browser window]];
}
- (void)modeSet:(NBTask *)t { (void)t; [self refreshFolders]; [self syncNow:nil]; }
- (void)pairAdded:(NBTask *)t {
  if ([t status]) { [NSApp activateIgnoringOtherApps:YES]; NSRunAlertPanel(@"That folder can't be synced.", @"%@", @"OK", nil, nil, [t errorText]); }
  else if ([[t tag] hasPrefix:@"send "])
    { [NBTask run:engine args:[NSArray arrayWithObjects:@"set-mode", [[t tag] substringFromIndex:5], @"send", nil] input:nil target:self line:NULL done:@selector(modeSet:) tag:@"mode"]; return; }
  [self refreshFolders];
  [self syncNow:nil];
}
/* how should it sync? (tests: NEXTBRIDGE_UITEST_MODE answers) */
- (BOOL)askSendOnly:(NSString *)local {
  const char *t = getenv("NEXTBRIDGE_UITEST_MODE");
  if (uiTestDir) return t && !strcmp(t, "send");
  [NSApp activateIgnoringOtherApps:YES];
  return NSRunAlertPanel([NSString stringWithFormat:@"How should \"%@\" sync?", [local lastPathComponent]],
    @"Two-way: changes and deletes go both ways (deleted files go into the Trash or Nextcloud's Deleted Files).\n\n"
     "Send to Nextcloud only: this Mac's new and changed files go up. Deleting a file here frees the space and leaves it in Nextcloud. "
     "Nothing comes down from Nextcloud. Good for a Desktop or a folder you clear out.",
    @"Two-Way", @"Send to Nextcloud Only", nil) == NSAlertAlternateReturn;
}
- (void)addPairLocal:(NSString *)local remote:(NSString *)remote window:(NSWindow *)w {
  BOOL send;
  (void)w;
  if (![self engine]) return;
  send = [self askSendOnly:local];
  [NBTask run:engine args:remote ? [NSArray arrayWithObjects:@"-p", @"add-folder", local, remote, nil] : [NSArray arrayWithObjects:@"-p", @"add-folder", local, nil]
        input:nil target:self line:NULL done:@selector(pairAdded:) tag:send ? [@"send " stringByAppendingString:local] : @"add"];
}
@end
