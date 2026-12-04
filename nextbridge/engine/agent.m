/* nextbridge: the synced folders and the background agent (board e56, slice 3).
 *
 * Folders: folders.plist in the support folder: pairs of a folder on this Mac (anywhere: it stays
 * where it is, e.g. ~/Documents) and a folder in Nextcloud (by default the same name at the top).
 * Nothing else of the account is touched (it's mass storage: browse it in the window). Each pair
 * keeps its state in pairs/p<hash of server, user, both folders>. 0.2's ~/Nextcloud/<folder>
 * entries become pairs as they are.
 *
 * The agent (`nextbridge run`, a LaunchAgent): one session for its whole life; every INTERVAL
 * seconds (60) each folder gets a pass (one request when nothing changed on the server); on 10.5
 * FSEvents also starts one a few seconds after a local change (10.4: the interval only).
 * Status: status.plist (state, per-folder results, recent changes, events for notes), announced
 * with the distributed notification io.github.cmstuberg.NextBridge.status. Commands come as
 * io.github.cmstuberg.NextBridge.command ("sync", "reload"). */
#import "engine.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <dlfcn.h>
#include <signal.h>
#include <sys/file.h>
#include <sys/param.h>
#include <sys/mount.h>
#include <sys/utsname.h>
#include <CoreFoundation/CoreFoundation.h>

#define NOTE_STATUS @"io.github.cmstuberg.NextBridge.status"
#define NOTE_COMMAND @"io.github.cmstuberg.NextBridge.command"

static NSString *label(void) {
  const char *l = getenv("NEXTBRIDGE_AGENT_LABEL");          /* tests install their own */
  return l && *l ? [NSString stringWithUTF8String:l] : @"io.github.cmstuberg.NextBridge.agent";
}
static NSString *agentPlist(void) {
  return [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents"] stringByAppendingPathComponent:[label() stringByAppendingString:@".plist"]];
}
NSString *agentStatusPath(void) { return [supportDir() stringByAppendingPathComponent:@"status.plist"]; }
static NSString *foldersPath(void) { return [supportDir() stringByAppendingPathComponent:@"folders.plist"]; }
static NSString *mirrorDir(void);
static NSString *mirrorState(void);
static void mirrorUnlink(NSDictionary *pair);
static NSString *pausedPath(void) { return [supportDir() stringByAppendingPathComponent:@"paused"]; }
static void command(NSString *what) {
  [[NSDistributedNotificationCenter defaultCenter] postNotificationName:NOTE_COMMAND object:what userInfo:nil deliverImmediately:YES];
}

/* ---- the folders: pairs of a folder on this Mac and a folder in Nextcloud ---- */
static NSString *std(NSString *p) { return [[p stringByExpandingTildeInPath] stringByStandardizingPath]; }
static NSMutableDictionary *loadFolders(void) {
  NSMutableDictionary *d = [[[NSDictionary dictionaryWithContentsOfFile:foldersPath()] mutableCopy] autorelease];
  NSMutableArray *list; unsigned i; BOOL migrated = NO;
  if (!d) d = [NSMutableDictionary dictionary];
  list = [[[d objectForKey:@"folders"] mutableCopy] autorelease];
  if (!list) list = [NSMutableArray array];
  for (i = 0; i < [list count]; i++) {                         /* 0.2: <localRoot>/<remote> */
    NSDictionary *f = [list objectAtIndex:i];
    if (![f objectForKey:@"local"] && [d objectForKey:@"localRoot"]) {
      [list replaceObjectAtIndex:i withObject:[NSDictionary dictionaryWithObjectsAndKeys:[f objectForKey:@"remote"], @"remote",
                                               [[d objectForKey:@"localRoot"] stringByAppendingPathComponent:[f objectForKey:@"remote"]], @"local", nil]];
      migrated = YES;
    }
  }
  [d setObject:list forKey:@"folders"];
  if ([d objectForKey:@"localRoot"]) { [d removeObjectForKey:@"localRoot"]; migrated = YES; }
  if (migrated) [d writeToFile:foldersPath() atomically:YES];
  return d;
}
static BOOL saveFolders(NSDictionary *d) { return [d writeToFile:foldersPath() atomically:YES]; }
static NSString *clean(NSString *p) {
  NSString *s = [p precomposedStringWithCanonicalMapping];
  while ([s hasPrefix:@"/"]) s = [s substringFromIndex:1];
  while ([s hasSuffix:@"/"]) s = [s substringToIndex:[s length] - 1];
  return s;
}
static NSString *pairDir(NSString *remote, NSString *local) {
  NSDictionary *a = loadAccount();
  const char *k = [[NSString stringWithFormat:@"%@\n%@\n%@\n%@", [a objectForKey:@"server"], [a objectForKey:@"user"], remote, local] UTF8String];
  unsigned long h = 2166136261UL; for (; *k; k++) h = (h ^ (unsigned char)*k) * 16777619UL;
  return [[supportDir() stringByAppendingPathComponent:@"pairs"] stringByAppendingPathComponent:[NSString stringWithFormat:@"p%08lx", h & 0xffffffffUL]];
}
/* the pair named by its Mac folder or its Nextcloud folder */
static NSDictionary *findPair(NSArray *list, const char *key) {
  NSString *k = [NSString stringWithUTF8String:key]; unsigned i;
  for (i = 0; i < [list count]; i++) {
    NSDictionary *f = [list objectAtIndex:i];
    if ([[f objectForKey:@"local"] isEqualToString:std(k)] || [[f objectForKey:@"remote"] isEqualToString:clean(k)]) return f;
  }
  return nil;
}
static BOOL nested(NSString *a, NSString *b) {             /* a is b, or one is inside the other */
  return [a isEqualToString:b] || [a hasPrefix:[b stringByAppendingString:@"/"]] || [b hasPrefix:[a stringByAppendingString:@"/"]];
}
static BOOL agentRunning(void) {
  int fd = open([[supportDir() stringByAppendingPathComponent:@"agent.lock"] fileSystemRepresentation], O_RDONLY | O_CREAT, 0600);
  BOOL busy = fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) != 0;
  if (fd >= 0) close(fd);
  return busy;
}
static long long freeBytes(NSString *path) {
  struct statfs sf; NSString *p = path;
  while ([p length] > 1 && ![[NSFileManager defaultManager] fileExistsAtPath:p]) p = [p stringByDeletingLastPathComponent];
  return statfs([p fileSystemRepresentation], &sf) ? -1 : (long long)sf.f_bavail * (long long)sf.f_bsize;
}
static int printPlist(id x) {
  NSString *err = nil; NSData *d = [NSPropertyListSerialization dataFromPropertyList:x format:NSPropertyListXMLFormat_v1_0 errorDescription:&err];
  fwrite([d bytes], 1, [d length], stdout);
  return d ? 0 : 1;
}

int cmdFolders(void) {
  NSMutableDictionary *cfg = loadFolders(), *out = [NSMutableDictionary dictionary];
  [out setObject:[cfg objectForKey:@"folders"] forKey:@"folders"];
  [out setObject:[NSNumber numberWithBool:[[NSFileManager defaultManager] fileExistsAtPath:pausedPath()]] forKey:@"paused"];
  [out setObject:[NSNumber numberWithBool:[[NSFileManager defaultManager] fileExistsAtPath:agentPlist()]] forKey:@"installed"];
  [out setObject:[NSNumber numberWithBool:agentRunning()] forKey:@"running"];
  [out setObject:[NSNumber numberWithLongLong:freeBytes(NSHomeDirectory())] forKey:@"freeBytes"];
  if ([cfg objectForKey:@"mirror"]) [out setObject:[cfg objectForKey:@"mirror"] forKey:@"mirror"];
  return printPlist(out);
}

/* a session ready for files, or an ERROR line */
static dav_session *filesSession(void) {
  dav_err e; dav_session *s; NSDictionary *a = loadAccount();
  memset(&e, 0, sizeof e);
  if (!(s = sessionFor(a, &e)) || filesReady(s, a, &e)) { fail("ERROR", friendly(&e)); if (s) dav_session_free(s); return NULL; }
  return s;
}

/* keep a folder on this Mac in step with a folder in Nextcloud (by default: the same name, at
 * the top; made there if it isn't yet). The two merge: what's only on one side goes to the other. */
int cmdAddFolder(const char *local0, const char *remote0) {
  NSString *local = std([NSString stringWithUTF8String:local0]), *remote; NSMutableDictionary *cfg = loadFolders(); NSMutableArray *list;
  dav_session *s; dav_entry *v; int n, rc; dav_err e; unsigned i; BOOL dir;
  memset(&e, 0, sizeof e);
  if (![local isAbsolutePath] || ![[NSFileManager defaultManager] fileExistsAtPath:local isDirectory:&dir] || !dir) {
    fail("ERROR", [NSString stringWithFormat:@"There's no folder %@ on this Mac.", local]); return 1; }
  if ([local isEqualToString:@"/"] || [local isEqualToString:std(NSHomeDirectory())]) {
    fail("ERROR", @"That's too much to sync: pick a folder inside your home folder, like Documents."); return 1; }
  remote = clean(remote0 && *remote0 ? [NSString stringWithUTF8String:remote0] : [local lastPathComponent]);
  if (![remote length]) { fail("ERROR", @"Name the folder in Nextcloud."); return 1; }
  list = [[[cfg objectForKey:@"folders"] mutableCopy] autorelease];
  for (i = 0; i < [list count]; i++) {
    NSDictionary *f = [list objectAtIndex:i];
    if ([[f objectForKey:@"local"] isEqualToString:local] && [[f objectForKey:@"remote"] isEqualToString:remote]) { say("Already syncing %s.\n", [local UTF8String]); return 0; }
    if (nested(local, [f objectForKey:@"local"])) {
      fail("ERROR", [NSString stringWithFormat:@"%@ is already synced, or is inside (or around) %@, which is.", [local lastPathComponent], [f objectForKey:@"local"]]); return 1; }
    if (nested(remote, [f objectForKey:@"remote"])) {
      fail("ERROR", [NSString stringWithFormat:@"\"%@\" in Nextcloud is already synced with %@ (or is inside or around it).", remote, [f objectForKey:@"local"]]); return 1; }
  }
  if (!(s = filesSession())) return 1;
  rc = dav_files_list(s, [remote UTF8String], 0, &v, &n, &e);
  if (rc == DAV_ENOTFOUND) rc = dav_files_mkdirs(s, [remote UTF8String], &e);          /* new in Nextcloud */
  else if (!rc) { dir = v[0].dir; dav_entries_free(v, n);
    if (!dir) { dav_session_free(s); fail("ERROR", [NSString stringWithFormat:@"\"%@\" in Nextcloud is a file, not a folder.", remote]); return 1; } }
  dav_session_free(s);
  if (rc) { fail("ERROR", friendly(&e)); return 1; }
  [list addObject:[NSDictionary dictionaryWithObjectsAndKeys:local, @"local", remote, @"remote", nil]];
  [cfg setObject:list forKey:@"folders"];
  if (!saveFolders(cfg)) { fail("ERROR", @"Couldn't save the folder list."); return 1; }
  logline([NSString stringWithFormat:@"folders: + %@ <-> %@", local, remote]);
  say("Syncing %s with \"%s\" in Nextcloud.\n", [local UTF8String], [remote UTF8String]);
  command(@"reload");
  return 0;
}

int cmdRemoveFolder(const char *key) {
  NSMutableDictionary *cfg = loadFolders(); NSMutableArray *list = [[[cfg objectForKey:@"folders"] mutableCopy] autorelease];
  NSDictionary *f = findPair(list, key);
  if (!f) { fail("ERROR", [NSString stringWithFormat:@"%s isn't synced.", key]); return 1; }
  [[f retain] autorelease];
  [list removeObject:f];
  [cfg setObject:list forKey:@"folders"];
  if (!saveFolders(cfg)) { fail("ERROR", @"Couldn't save the folder list."); return 1; }
  [[NSFileManager defaultManager] removeFileAtPath:pairDir([f objectForKey:@"remote"], [f objectForKey:@"local"]) handler:nil];
  mirrorUnlink(f);                                       /* the Finder view shows Nextcloud's folder there again */
  logline([NSString stringWithFormat:@"folders: - %@ <-> %@ (both sides kept)", [f objectForKey:@"local"], [f objectForKey:@"remote"]]);
  say("Stopped syncing %s; the files on this Mac and in Nextcloud stay where they are.\n", [[f objectForKey:@"local"] UTF8String]);
  command(@"reload");
  return 0;
}

/* two-way, or "send to Nextcloud only" (deleting on the Mac frees space; nothing comes down) */
int cmdSetMode(const char *key, const char *mode) {
  NSMutableDictionary *cfg = loadFolders(); NSMutableArray *list = [[[cfg objectForKey:@"folders"] mutableCopy] autorelease];
  NSDictionary *f = findPair(list, key); NSMutableDictionary *g;
  if (!f) { fail("ERROR", [NSString stringWithFormat:@"%s isn't synced.", key]); return 1; }
  if (strcmp(mode, "two-way") && strcmp(mode, "send")) { fail("ERROR", @"The mode is two-way or send."); return 1; }
  g = [[f mutableCopy] autorelease];
  [g setObject:[NSString stringWithUTF8String:mode] forKey:@"mode"];
  [list replaceObjectAtIndex:[list indexOfObject:f] withObject:g];
  [cfg setObject:list forKey:@"folders"];
  if (!saveFolders(cfg)) { fail("ERROR", @"Couldn't save the folder list."); return 1; }
  logline([NSString stringWithFormat:@"folders: %@ is now %s", [f objectForKey:@"local"], mode]);
  command(@"sync");
  return 0;
}

/* a new folder in Nextcloud (for the folder pickers) */
int cmdMkdir(const char *path) {
  dav_session *s = filesSession(); dav_err e; int rc;
  memset(&e, 0, sizeof e);
  if (!s) return 1;
  rc = dav_files_mkdir(s, [clean([NSString stringWithUTF8String:path]) UTF8String], &e);
  dav_session_free(s);
  if (rc) { fail("ERROR", rc == DAV_ECONFLICT ? @"There's already something with that name." : friendly(&e)); return 1; }
  return 0;
}

/* the folders inside a server folder, with their sizes (for the pickers) */
int cmdListRemote(const char *path) {
  dav_session *s = filesSession(); dav_entry *v; int n, i, rc; dav_err e; NSMutableArray *out = [NSMutableArray array]; long long files = 0;
  memset(&e, 0, sizeof e);
  if (!s) return 1;
  rc = dav_files_list(s, path ? path : "", 1, &v, &n, &e);
  dav_session_free(s);
  if (rc) { fail("ERROR", friendly(&e)); return 1; }
  for (i = 1; i < n; i++) {
    NSString *name = [[NSString stringWithUTF8String:v[i].path] lastPathComponent];
    if (!v[i].dir) { files++; continue; }
    if ([name hasPrefix:@"."]) continue;
    [out addObject:[NSDictionary dictionaryWithObjectsAndKeys:name, @"name", [NSString stringWithUTF8String:v[i].path], @"path",
                    [NSNumber numberWithLongLong:v[i].size], @"size", nil]];
  }
  dav_entries_free(v, n);
  return printPlist([NSDictionary dictionaryWithObjectsAndKeys:out, @"folders", [NSNumber numberWithLongLong:files], @"files", nil]);
}

int cmdPause(int on) {
  if (on) { FILE *f = fopen([pausedPath() fileSystemRepresentation], "w"); if (f) fclose(f); }
  else unlink([pausedPath() fileSystemRepresentation]);
  logline(on ? @"paused" : @"resumed");
  command(@"reload");
  return 0;
}
int cmdSyncNow(void) { command(@"sync"); return 0; }

/* the answer to "N files would be deleted": go ahead (restore 0) or put them back (restore 1), once */
int cmdDeletes(const char *key, int restore) {
  NSDictionary *f = findPair([loadFolders() objectForKey:@"folders"], key); NSString *pd, *p; FILE *x;
  if (!strcmp(key, "Nextcloud") || [std([NSString stringWithUTF8String:key]) isEqualToString:mirrorDir()]) pd = mirrorState();
  else if (!f) { fail("ERROR", [NSString stringWithFormat:@"%s isn't synced.", key]); return 1; }
  else pd = pairDir([f objectForKey:@"remote"], [f objectForKey:@"local"]);
  p = [pd stringByAppendingPathComponent:restore ? @"restore-once" : @"allow-once"];
  [[NSFileManager defaultManager] createDirectoryAtPath:[pd stringByDeletingLastPathComponent] attributes:nil];
  [[NSFileManager defaultManager] createDirectoryAtPath:pd attributes:nil];
  if (!(x = fopen([p fileSystemRepresentation], "w"))) { fail("ERROR", @"Couldn't save the answer."); return 1; }
  fclose(x);
  logline([NSString stringWithFormat:@"deletes in %s: %@", key, restore ? @"put back" : @"allowed"]);
  command(@"sync");
  return 0;
}

/* ---- the Finder mirror: all of Nextcloud in a folder, files on demand ---- */
static NSDictionary *mirrorConfig(void) { return [loadFolders() objectForKey:@"mirror"]; }
static NSString *mirrorDir(void) { return [[[mirrorConfig() objectForKey:@"local"] retain] autorelease]; }
static BOOL mirrorOn(void) { return [[mirrorConfig() objectForKey:@"enabled"] boolValue] && [mirrorDir() length]; }
static NSString *mirrorState(void) { return [[supportDir() stringByAppendingPathComponent:@"pairs"] stringByAppendingPathComponent:@"mirror"]; }
/* two-way folders are the same on both sides, so the mirror links to the Mac folder; a send-only
 * folder's Nextcloud side holds more (what was deleted on the Mac), so the mirror shows that */
static BOOL linked(NSDictionary *pair) { return ![[pair objectForKey:@"mode"] isEqual:@"send"]; }
/* the two-way folders' Nextcloud paths: left out of the mirror (it links to them instead) */
static NSArray *mirrorExcludes(void) {
  NSArray *list = [loadFolders() objectForKey:@"folders"]; NSMutableArray *x = [NSMutableArray array]; unsigned i;
  for (i = 0; i < [list count]; i++) if (linked([list objectAtIndex:i])) [x addObject:[[list objectAtIndex:i] objectForKey:@"remote"]];
  return x;
}
static void mirrorOpts(nb_sync_opts *o, const char **ex, unsigned cap) {
  NSArray *x = mirrorExcludes(); unsigned i;
  memset(o, 0, sizeof *o);
  o->local_root = [mirrorDir() fileSystemRepresentation]; o->remote_root = ""; o->state_dir = [mirrorState() fileSystemRepresentation];
  o->on_demand = 1; o->settle = 2;
  for (i = 0; i < [x count] && i + 1 < cap; i++) ex[i] = [[x objectAtIndex:i] UTF8String];
  ex[i] = NULL; o->exclude = ex;
}
static void mirrorClean(NSString *dir);
/* a pair's link in the mirror goes (stopped syncing, or now send-only); only our own link */
static void mirrorUnlink(NSDictionary *pair) {
  NSFileManager *fm = [NSFileManager defaultManager]; NSString *at;
  if (![mirrorDir() length]) return;
  at = [mirrorDir() stringByAppendingPathComponent:[pair objectForKey:@"remote"]];
  if ([[[fm fileAttributesAtPath:at traverseLink:NO] fileType] isEqualToString:NSFileTypeSymbolicLink] &&
      [[fm pathContentOfSymbolicLinkAtPath:at] isEqualToString:[pair objectForKey:@"local"]]) unlink([at fileSystemRepresentation]);
}
/* two-way folders appear in the mirror as links to where they really are; send-only ones don't */
static void mirrorLinks(void) {
  NSArray *list = [loadFolders() objectForKey:@"folders"]; NSFileManager *fm = [NSFileManager defaultManager]; unsigned i;
  for (i = 0; i < [list count]; i++) {
    NSString *at = [mirrorDir() stringByAppendingPathComponent:[[list objectAtIndex:i] objectForKey:@"remote"]], *to = [[list objectAtIndex:i] objectForKey:@"local"];
    NSDictionary *a = [fm fileAttributesAtPath:at traverseLink:NO];
    if (!linked([list objectAtIndex:i])) { mirrorUnlink([list objectAtIndex:i]); continue; }
    if ([[a fileType] isEqualToString:NSFileTypeSymbolicLink]) { if ([[fm pathContentOfSymbolicLinkAtPath:at] isEqualToString:to]) continue; unlink([at fileSystemRepresentation]); }
    else if (a) {      /* was shown from Nextcloud (send-only before): placeholders go; downloads are in the Mac folder too, but keep any in the Trash */
      if ([[a fileType] isEqualToString:NSFileTypeDirectory]) { mirrorClean(at); rmdir([at fileSystemRepresentation]); }
      if ([fm fileAttributesAtPath:at traverseLink:NO]) {
        NSString *t = [NSHomeDirectory() stringByAppendingPathComponent:@".Trash"];
        [fm movePath:at toPath:[t stringByAppendingPathComponent:[NSString stringWithFormat:@"%@ %ld", [at lastPathComponent], (long)time(NULL)]] handler:nil];
      }
    }
    [fm createDirectoryAtPath:[at stringByDeletingLastPathComponent] attributes:nil];
    symlink([to fileSystemRepresentation], [at fileSystemRepresentation]);
  }
}
/* placeholders and empty folders go; downloaded files stay */
static void mirrorClean(NSString *dir) {
  NSArray *k = [[NSFileManager defaultManager] directoryContentsAtPath:dir]; unsigned i;
  for (i = 0; i < [k count]; i++) {
    NSString *p = [dir stringByAppendingPathComponent:[k objectAtIndex:i]];
    NSDictionary *a = [[NSFileManager defaultManager] fileAttributesAtPath:p traverseLink:NO];
    if ([[a fileType] isEqualToString:NSFileTypeSymbolicLink]) unlink([p fileSystemRepresentation]);
    else if ([[a fileType] isEqualToString:NSFileTypeDirectory]) { mirrorClean(p); rmdir([p fileSystemRepresentation]); }
    else if (nb_is_placeholder([p fileSystemRepresentation])) unlink([p fileSystemRepresentation]);
  }
}
int cmdMirror(const char *onoff, const char *where) {
  NSMutableDictionary *cfg = loadFolders(), *m = [[[cfg objectForKey:@"mirror"] mutableCopy] autorelease];
  if (!m) m = [NSMutableDictionary dictionary];
  if (!onoff) {                                           /* status */
    printf("%s %s\n", mirrorOn() ? "on" : "off", [[mirrorDir() length] ? mirrorDir() : @"" UTF8String]); return 0; }
  if (!strcmp(onoff, "on")) {
    NSString *dir = where && *where ? [[[NSString stringWithUTF8String:where] stringByExpandingTildeInPath] stringByStandardizingPath]
                                    : [[m objectForKey:@"local"] length] ? [m objectForKey:@"local"] : [NSHomeDirectory() stringByAppendingPathComponent:@"Nextcloud"];
    unsigned i; NSArray *list = [cfg objectForKey:@"folders"];
    for (i = 0; i < [list count]; i++) {
      NSString *l = [[list objectAtIndex:i] objectForKey:@"local"];
      if ([dir isEqualToString:l] || [dir hasPrefix:[l stringByAppendingString:@"/"]] || [l hasPrefix:[dir stringByAppendingString:@"/"]]) {
        fail("ERROR", [NSString stringWithFormat:@"%@ is (or holds) a synced folder; pick another place for Nextcloud in the Finder.", dir]); return 1; }
    }
    if ([[m objectForKey:@"local"] length] && ![[m objectForKey:@"local"] isEqualToString:dir] && [[NSFileManager defaultManager] fileExistsAtPath:[m objectForKey:@"local"]]) {
      if (rename([[m objectForKey:@"local"] fileSystemRepresentation], [dir fileSystemRepresentation])) {   /* moved: keep it all */
        fail("ERROR", [NSString stringWithFormat:@"Couldn't move %@ to %@.", [m objectForKey:@"local"], dir]); return 1; }
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:dir attributes:nil];
    [m setObject:dir forKey:@"local"]; [m setObject:[NSNumber numberWithBool:YES] forKey:@"enabled"];
  } else {
    [m setObject:[NSNumber numberWithBool:NO] forKey:@"enabled"];
    if ([[m objectForKey:@"local"] length]) mirrorClean([m objectForKey:@"local"]);
    [[NSFileManager defaultManager] removeFileAtPath:mirrorState() handler:nil];
  }
  [cfg setObject:m forKey:@"mirror"];
  if (!saveFolders(cfg)) { fail("ERROR", @"Couldn't save the settings."); return 1; }
  logline([NSString stringWithFormat:@"Nextcloud in the Finder: %s (%@)", onoff, [m objectForKey:@"local"]]);
  command(@"reload");
  return 0;
}
/* Download Now / Free Up Space for a path in the mirror (a file or a folder) */
/* one pass of the mirror, without the agent (tests) */
int cmdMirrorSync(void) {
  dav_session *s; nb_sync_opts o; nb_sync_result r; dav_err e; const char *ex[64]; int rc;
  if (!mirrorOn()) { fail("ERROR", @"Nextcloud in the Finder is off."); return 1; }
  if (!(s = filesSession())) return 1;
  memset(&e, 0, sizeof e);
  [[NSFileManager defaultManager] createDirectoryAtPath:mirrorDir() attributes:nil];
  mirrorLinks();
  mirrorOpts(&o, ex, 64);
  rc = nb_sync(s, &o, &r, &e);
  dav_session_free(s);
  if (rc && rc != NB_EDELETES) { fail("ERROR", [NSString stringWithUTF8String:e.msg]); return 1; }
  say("%d placeholders, %d up, %d down, %d deleted (%d files)\n", r.placeholders, r.uploaded, r.downloaded, r.deleted_local + r.deleted_remote, r.files);
  return rc ? 3 : 0;
}
int cmdOnDemand(const char *path0, int action) {
  NSString *path = [std([NSString stringWithUTF8String:path0]) stringByResolvingSymlinksInPath], *root = [mirrorDir() stringByResolvingSymlinksInPath], *rel;
  dav_session *s; nb_sync_opts o; nb_sync_result r; dav_err e; const char *ex[64]; int rc;
  if (!mirrorOn() || !([path isEqualToString:root] || [path hasPrefix:[root stringByAppendingString:@"/"]])) {
    fail("ERROR", [NSString stringWithFormat:@"%@ isn't in the Nextcloud folder.", path]); return 1; }
  rel = [path isEqualToString:root] ? @"" : [path substringFromIndex:[root length] + 1];
  if (!(s = filesSession())) return 1;
  memset(&e, 0, sizeof e);
  mirrorOpts(&o, ex, 64);
  rc = nb_ondemand(s, &o, [rel UTF8String], action, &r, &e);
  dav_session_free(s);
  if (rc) { fail("ERROR", rc == DAV_ENET || rc == DAV_EAUTH ? friendly(&e) : [NSString stringWithUTF8String:e.msg]); return 1; }
  machine("DONE", [NSString stringWithFormat:@"%d %d %d", r.downloaded, r.placeholders, r.deferred]);
  say("%d downloaded, %d freed, %d left alone (changed here since the last sync)\n", r.downloaded, r.placeholders, r.deferred);
  logline([NSString stringWithFormat:@"%@ %@", action == NB_HYDRATE ? @"downloaded" : @"freed", path]);
  return 0;
}

/* ---- the LaunchAgent ---- */
static int launchctl(const char *verb, NSString *plist) {
  NSTask *t = [[[NSTask alloc] init] autorelease]; struct utsname un;
  NSMutableArray *args = [NSMutableArray arrayWithObject:[NSString stringWithUTF8String:verb]];
  /* 10.5: name the session (Aqua), or a launchctl started from another launchd job loads nothing
   * ("nothing found to load"); 10.4's launchctl has no -S */
  if (!uname(&un) && atoi(un.release) >= 9) { [args addObject:@"-S"]; [args addObject:@"Aqua"]; }
  [args addObject:plist];
  [t setLaunchPath:@"/bin/launchctl"]; [t setArguments:args];
  [t setStandardOutput:[NSFileHandle fileHandleWithNullDevice]]; [t setStandardError:[NSFileHandle fileHandleWithNullDevice]];
  NS_DURING [t launch]; [t waitUntilExit]; NS_HANDLER return 1; NS_ENDHANDLER
  return [t terminationStatus];
}
int cmdInstall(const char *argv0) {
  char exe[1024]; NSMutableDictionary *plist, *env = [NSMutableDictionary dictionary]; NSFileManager *fm = [NSFileManager defaultManager];
  const char *keep[] = { "NEXTBRIDGE_SUPPORT_DIR", "NEXTBRIDGE_TEST_SECRETS_DIR", "NEXTBRIDGE_INTERVAL", "NEXTBRIDGE_AGENT_LABEL", "PPC_TLS_CAFILE", NULL };
  int i;
  if (!realpath(argv0, exe)) { fail("ERROR", @"Can't find the engine itself."); return 1; }
  for (i = 0; keep[i]; i++) if (getenv(keep[i])) [env setObject:[NSString stringWithUTF8String:getenv(keep[i])] forKey:[NSString stringWithUTF8String:keep[i]]];
  plist = [NSMutableDictionary dictionaryWithObjectsAndKeys:label(), @"Label",
           [NSArray arrayWithObjects:[NSString stringWithUTF8String:exe], @"run", nil], @"ProgramArguments",
           [NSNumber numberWithBool:YES], @"RunAtLoad",
           [NSNumber numberWithBool:NO], @"OnDemand",                 /* 10.4: keep it running */
           [NSNumber numberWithBool:YES], @"KeepAlive",               /* 10.5 */
           @"Aqua", @"LimitLoadToSessionType",                        /* 10.5: the login session */
           [NSNumber numberWithInt:10], @"Nice",
           [NSNumber numberWithBool:YES], @"LowPriorityIO", nil];
  if ([env count]) [plist setObject:env forKey:@"EnvironmentVariables"];
  [fm createDirectoryAtPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents"] attributes:nil];
  launchctl("unload", agentPlist());
  if (![plist writeToFile:agentPlist() atomically:YES]) { fail("ERROR", [NSString stringWithFormat:@"Couldn't write %@", agentPlist()]); return 1; }
  if (launchctl("load", agentPlist())) say("launchctl couldn't start it now; it starts at your next login.\n");
  logline(@"agent installed");
  say("Syncing in the background (log: ~/Library/Logs/NextBridge.log).\n");
  return 0;
}
int cmdUninstall(void) {
  launchctl("unload", agentPlist());
  [[NSFileManager defaultManager] removeFileAtPath:agentPlist() handler:nil];
  logline(@"agent removed");
  say("Background syncing stopped; folders and files stay as they are.\n");
  return 0;
}

/* ---- the agent ---- */
/* FSEvents is 10.5 only (and not in the 10.4 SDK): found at run time */
typedef void *NBStreamRef;
typedef void (*NBStreamCallback)(const void *stream, void *info, size_t n, void *paths, const UInt32 flags[], const UInt64 ids[]);
typedef struct { CFIndex version; void *info; void *retain, *release, *copyDescription; } NBStreamContext;
static NBStreamRef (*fsCreate)(CFAllocatorRef, NBStreamCallback, NBStreamContext *, CFArrayRef, UInt64, CFTimeInterval, UInt32);
static void (*fsSchedule)(NBStreamRef, CFRunLoopRef, CFStringRef);
static Boolean (*fsStart)(NBStreamRef);
static void (*fsStop)(NBStreamRef);
static void (*fsInvalidate)(NBStreamRef);
static void (*fsRelease)(NBStreamRef);

@interface NBAgent : NSObject {
  dav_session *session;
  NSMutableDictionary *status;
  NSMutableArray *recent, *events;
  int eventSeq, interval;
  NSTimer *soon;
  NSDate *next;
  NBStreamRef stream;
  NSString *watching, *current, *currentLocal;
  BOOL runBegun;
  NSMutableDictionary *pending;          /* remote -> deletes waiting (announced once) */
}
- (void)scheduleSoon:(double)secs;
- (void)watch;
- (void)pass;
@end

static void fsCallback(const void *st, void *info, size_t n, void *paths, const UInt32 flags[], const UInt64 ids[]) {
  (void)st; (void)n; (void)paths; (void)flags; (void)ids;
  [(NBAgent *)info scheduleSoon:3.0];                 /* a change here: sync in a moment */
}
static void syncEvent(void *ctx, const char *kind, const char *path);
static void agentSyncLog(void *ctx, const char *l) { (void)ctx; logline([NSString stringWithFormat:@"sync: %s", l]); }

@implementation NBAgent
- (id)init {
  if ((self = [super init])) {
    const char *iv = getenv("NEXTBRIDGE_INTERVAL");
    interval = iv && atoi(iv) > 0 ? atoi(iv) : 60;
    status = [[NSMutableDictionary alloc] init];
    recent = [[NSMutableArray alloc] init]; events = [[NSMutableArray alloc] init];
    pending = [[NSMutableDictionary alloc] init];
    { NSDictionary *old = [NSDictionary dictionaryWithContentsOfFile:agentStatusPath()];   /* keep the history */
      if ([old objectForKey:@"recent"]) [recent addObjectsFromArray:[old objectForKey:@"recent"]];
      if ([old objectForKey:@"events"]) [events addObjectsFromArray:[old objectForKey:@"events"]];
      eventSeq = [[old objectForKey:@"eventSeq"] intValue];
      if ([old objectForKey:@"folders"]) [status setObject:[old objectForKey:@"folders"] forKey:@"folders"]; }
    [[NSDistributedNotificationCenter defaultCenter] addObserver:self selector:@selector(command:) name:NOTE_COMMAND object:nil
                                                 suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
    next = [[NSDate dateWithTimeIntervalSinceNow:2] retain];
    [self watch];
  }
  return self;
}
- (void)scheduleSoon:(double)secs {
  NSDate *t = [NSDate dateWithTimeIntervalSinceNow:secs];
  if ([t compare:next] == NSOrderedAscending) { [next release]; next = [t retain]; }
}
- (void)command:(NSNotification *)n {
  if ([[n object] isEqual:@"reload"]) [self watch];
  [self scheduleSoon:0.5];
}
/* FSEvents on the local folder (10.5) */
- (void)watch {
  NSArray *list = [loadFolders() objectForKey:@"folders"]; NSMutableArray *paths = [NSMutableArray array]; NSString *root; NBStreamContext ctx; unsigned i;
  static int looked;
  if (!looked) {
    void *h = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY);
    looked = 1;
    if (h) {
      fsCreate = dlsym(h, "FSEventStreamCreate"); fsSchedule = dlsym(h, "FSEventStreamScheduleWithRunLoop");
      fsStart = dlsym(h, "FSEventStreamStart"); fsStop = dlsym(h, "FSEventStreamStop");
      fsInvalidate = dlsym(h, "FSEventStreamInvalidate"); fsRelease = dlsym(h, "FSEventStreamRelease");
    }
    logline(fsCreate ? @"agent: FSEvents (changes here start a sync within seconds)" : @"agent: no FSEvents (10.4): changes here sync at the next pass");
  }
  for (i = 0; i < [list count]; i++) [paths addObject:[[list objectAtIndex:i] objectForKey:@"local"]];
  if (mirrorOn()) [paths addObject:mirrorDir()];
  root = [paths componentsJoinedByString:@"\n"];
  if (!fsCreate || !fsSchedule || !fsStart || [root isEqualToString:watching]) return;
  if (stream) { fsStop(stream); fsInvalidate(stream); fsRelease(stream); stream = NULL; }
  [watching release]; watching = [root retain];
  if (![paths count]) return;
  memset(&ctx, 0, sizeof ctx); ctx.info = self;
  stream = fsCreate(NULL, fsCallback, &ctx, (CFArrayRef)paths, 0xFFFFFFFFFFFFFFFFULL /* since now */, 2.0, 0);
  if (stream) { fsSchedule(stream, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode); fsStart(stream); }
}

- (void)event:(NSString *)type title:(NSString *)title text:(NSString *)text {
  [events addObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithInt:++eventSeq], @"id", type, @"type", title, @"title", text, @"text", [NSDate date], @"date", nil]];
  while ([events count] > 20) [events removeObjectAtIndex:0];
}
- (void)publish:(NSString *)state {
  [status setObject:state forKey:@"state"];
  if (current) [status setObject:current forKey:@"current"]; else [status removeObjectForKey:@"current"];
  [status setObject:recent forKey:@"recent"]; [status setObject:events forKey:@"events"];
  [status setObject:[NSNumber numberWithInt:eventSeq] forKey:@"eventSeq"];
  [status setObject:[NSNumber numberWithInt:getpid()] forKey:@"pid"];
  [status setObject:[NSDate date] forKey:@"updated"];
  [status writeToFile:agentStatusPath() atomically:YES];
  [[NSDistributedNotificationCenter defaultCenter] postNotificationName:NOTE_STATUS object:nil userInfo:nil deliverImmediately:YES];
}
- (void)sawEvent:(const char *)kind path:(const char *)path {
  NSString *k = [NSString stringWithUTF8String:kind], *p = [current stringByAppendingPathComponent:[NSString stringWithUTF8String:path]];
  NSString *lp = [currentLocal stringByAppendingPathComponent:[NSString stringWithUTF8String:path]];
  if ([k isEqual:@"begin"]) {
    runBegun = YES;
    [self event:@"Sync started" title:@"Syncing" text:[NSString stringWithFormat:@"%@ is syncing.", current]];
    [self publish:@"syncing"];
    return;
  }
  [recent insertObject:[NSDictionary dictionaryWithObjectsAndKeys:p, @"path", lp, @"local", k, @"kind", [NSDate date], @"date", nil] atIndex:0];
  while ([recent count] > 20) [recent removeLastObject];
  if ([k isEqual:@"conflict"])
    [self event:@"Conflict" title:@"Edited in two places" text:[NSString stringWithFormat:@"%@ changed here and on the server. The server's copy keeps the name; yours is next to it as a conflicted copy.", p]];
}

/* one pass over every folder */
- (void)pass {
  NSDictionary *cfg = loadFolders(), *acc = loadAccount(); NSArray *list = [cfg objectForKey:@"folders"];
  NSMutableDictionary *fst = [[[status objectForKey:@"folders"] mutableCopy] autorelease]; unsigned i; BOOL offline = NO, problem = NO;
  if (!fst) fst = [NSMutableDictionary dictionary];
  { NSArray *keys = [fst allKeys];                                   /* folders no longer synced */
    for (i = 0; i < [keys count]; i++) {
      NSString *k = [keys objectAtIndex:i]; unsigned j; BOOL keep = [k isEqual:@"\nmirror"];
      for (j = 0; j < [list count]; j++) if ([[[list objectAtIndex:j] objectForKey:@"remote"] isEqual:k]) keep = YES;
      if (!keep) [fst removeObjectForKey:k];
    } }
  [status setObject:fst forKey:@"folders"];
  if (!acc) { [self publish:@"signedOut"]; return; }
  if ([[NSFileManager defaultManager] fileExistsAtPath:pausedPath()]) { [self publish:@"paused"]; return; }
  if (![list count] && !mirrorOn()) { [self publish:@"idle"]; return; }
  if (!session) {
    dav_err e; memset(&e, 0, sizeof e);
    if (!(session = sessionFor(acc, &e)) || filesReady(session, acc, &e)) {
      if (session) { dav_session_free(session); session = NULL; }
      [status setObject:friendly(&e) forKey:@"error"];
      [self publish:e.code == DAV_ENET ? @"offline" : @"problem"];
      return;
    }
  } else {                                           /* (a changed home setting counts at once) */
    static NSString *homeSeen = nil; NSString *h = [acc objectForKey:@"home"]; BOOL changed = !(h == homeSeen || [h isEqual:homeSeen]);
    if (changed) { [homeSeen release]; homeSeen = [h copy]; }
    routeCheck(session, acc, changed);
  }
  if (dav_session_route(session)) [status setObject:@"home" forKey:@"route"]; else [status removeObjectForKey:@"route"];
  for (i = 0; i < [list count] && !offline; i++) {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSString *remote = [[list objectAtIndex:i] objectForKey:@"remote"], *local = [[list objectAtIndex:i] objectForKey:@"local"], *pd = pairDir(remote, local);
    NSString *allow = [pd stringByAppendingPathComponent:@"allow-once"], *restore = [pd stringByAppendingPathComponent:@"restore-once"];
    nb_sync_opts o; nb_sync_result r; dav_err e; int rc; NSMutableDictionary *f = [NSMutableDictionary dictionary]; NSString *summary;
    memset(&o, 0, sizeof o); memset(&e, 0, sizeof e);
    [current release]; current = [remote retain]; [currentLocal release]; currentLocal = [local retain]; runBegun = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:local]) {       /* moved or deleted on this Mac: don't recreate it */
      [fst setObject:[NSDictionary dictionaryWithObjectsAndKeys:local, @"local", [NSString stringWithFormat:@"%@ isn't on this Mac any more", local], @"error", nil] forKey:remote];
      problem = YES; [pool release]; continue;
    }
    o.local_root = [local fileSystemRepresentation]; o.remote_root = [remote UTF8String]; o.state_dir = [pd fileSystemRepresentation];
    o.settle = 2; o.log = agentSyncLog;
    o.event = syncEvent; o.eventctx = self;
    o.allow_deletes = [[NSFileManager defaultManager] fileExistsAtPath:allow];
    o.restore_deletes = [[NSFileManager defaultManager] fileExistsAtPath:restore];
    o.send_only = [[[list objectAtIndex:i] objectForKey:@"mode"] isEqual:@"send"];
    rc = nb_sync(session, &o, &r, &e);
    if (o.allow_deletes && rc != DAV_ENET) unlink([allow fileSystemRepresentation]);
    if (o.restore_deletes && rc != DAV_ENET) unlink([restore fileSystemRepresentation]);
    [f setObject:local forKey:@"local"];
    [f setObject:[NSNumber numberWithInt:r.files] forKey:@"files"];
    if (rc == NB_EDELETES) {
      [f setObject:[NSNumber numberWithInt:r.pending_deletes] forKey:@"pendingDeletes"];
      if ([[pending objectForKey:remote] intValue] != r.pending_deletes)
        [self event:@"Deletes waiting" title:@"Many deletes waiting" text:[NSString stringWithFormat:@"%d files in %@ would be deleted. Nothing changes until you choose in the NextBridge menu.", r.pending_deletes, remote]];
      [pending setObject:[NSNumber numberWithInt:r.pending_deletes] forKey:remote];
    } else [pending removeObjectForKey:remote];
    if (rc == DAV_ENET) { offline = YES; [f setObject:@"Can't reach the server" forKey:@"error"]; }
    else if (rc && rc != NB_EDELETES) {
      problem = YES;
      [f setObject:[NSString stringWithUTF8String:e.msg] forKey:@"error"];
      if (rc == DAV_EAUTH) { dav_session_free(session); session = NULL; }
      if (![[[fst objectForKey:remote] objectForKey:@"error"] isEqual:[f objectForKey:@"error"]])
        [self event:@"Sync problem" title:[NSString stringWithFormat:@"%@ didn't sync", remote] text:[f objectForKey:@"error"]];
    } else if (!rc) {
      [f setObject:[NSDate date] forKey:@"lastSync"];
      if (r.no_space) [f setObject:[NSString stringWithFormat:@"%d files wait for free space on this Mac", r.no_space] forKey:@"error"];
      if (r.errors) [f setObject:[NSString stringWithFormat:@"%d files didn't sync (see the log)", r.errors] forKey:@"error"];
    }
    summary = [NSString stringWithFormat:@"%d up, %d down, %d deleted, %d moved", r.uploaded, r.downloaded, r.deleted_local + r.deleted_remote, r.moved_local + r.moved_remote];
    if (r.steps) [f setObject:summary forKey:@"lastChanges"];
    else if ([[fst objectForKey:remote] objectForKey:@"lastChanges"]) [f setObject:[[fst objectForKey:remote] objectForKey:@"lastChanges"] forKey:@"lastChanges"];
    [fst setObject:f forKey:remote];
    if (runBegun && !rc) [self event:@"Sync finished" title:@"Synced" text:[NSString stringWithFormat:@"%@: %@.", remote, summary]];
    [pool release];
  }
  if (!offline && mirrorOn()) {                       /* ---- Nextcloud in the Finder ---- */
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    nb_sync_opts o; nb_sync_result r; dav_err e; const char *ex[64]; int rc; NSMutableDictionary *f = [NSMutableDictionary dictionary];
    memset(&e, 0, sizeof e);
    [current release]; current = [@"Nextcloud" retain]; [currentLocal release]; currentLocal = [mirrorDir() retain]; runBegun = NO;
    [[NSFileManager defaultManager] createDirectoryAtPath:mirrorDir() attributes:nil];
    mirrorLinks();
    mirrorOpts(&o, ex, 64);
    o.log = agentSyncLog; o.event = syncEvent; o.eventctx = self;
    { NSString *allow = [mirrorState() stringByAppendingPathComponent:@"allow-once"], *restore = [mirrorState() stringByAppendingPathComponent:@"restore-once"];
      o.allow_deletes = [[NSFileManager defaultManager] fileExistsAtPath:allow];
      o.restore_deletes = [[NSFileManager defaultManager] fileExistsAtPath:restore];
      rc = nb_sync(session, &o, &r, &e);
      if (o.allow_deletes && rc != DAV_ENET) unlink([allow fileSystemRepresentation]);     /* only an answer this pass used: */
      if (o.restore_deletes && rc != DAV_ENET) unlink([restore fileSystemRepresentation]); } /* one given meanwhile waits for the next */
    [f setObject:mirrorDir() forKey:@"local"];
    [f setObject:[NSNumber numberWithInt:r.files] forKey:@"files"];
    if (rc == NB_EDELETES) [f setObject:[NSNumber numberWithInt:r.pending_deletes] forKey:@"pendingDeletes"];
    if (rc == DAV_ENET) offline = YES;
    else if (rc && rc != NB_EDELETES) { problem = YES; [f setObject:[NSString stringWithUTF8String:e.msg] forKey:@"error"]; }
    else [f setObject:[NSDate date] forKey:@"lastSync"];
    [fst setObject:f forKey:@"\nmirror"];
    [pool release];
  } else [fst removeObjectForKey:@"\nmirror"];
  [current release]; current = nil;
  if (!offline) { [status setObject:[NSDate date] forKey:@"lastPass"]; [status removeObjectForKey:@"error"]; }
  [self publish:offline ? @"offline" : problem ? @"problem" : @"idle"];
  if (offline && session) { dav_session_free(session); session = NULL; }   /* a fresh connection next time */
}
- (void)tick:(NSTimer *)t {
  (void)t;
  if ([next compare:[NSDate date]] == NSOrderedDescending) return;
  [next release]; next = [[NSDate dateWithTimeIntervalSinceNow:interval] retain];
  [self pass];
}
@end

static void syncEvent(void *ctx, const char *kind, const char *path) { [(NBAgent *)ctx sawEvent:kind path:path]; }

int cmdRun(void) {
  int fd = open([[supportDir() stringByAppendingPathComponent:@"agent.lock"] fileSystemRepresentation], O_RDWR | O_CREAT, 0600);
  if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB)) { fprintf(stderr, "NextBridge's agent is already running.\n"); return 0; }
  logline([NSString stringWithFormat:@"agent started (pid %d)", getpid()]);
  [[NBAgent alloc] init];
  [[NSRunLoop currentRunLoop] run];
  return 0;
}
