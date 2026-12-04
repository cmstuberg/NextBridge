/* nextbridge: NextBridge's engine (board e56). Everything that talks to Nextcloud or touches the
 * Keychain runs here; the menu-bar app runs it (NBTask) from ~/Library/Application Support/
 * NextBridge/, so the Keychain item it makes stays readable without an extra "Allow".
 *
 *   nextbridge [-v] [-p] add <server>                  sign in with a link (any device)
 *   nextbridge [-v] [-p] add-password <server> <user>  app password (asked for, or on stdin)
 *   nextbridge [-v] remove                             sign out (revokes the app password)
 *   nextbridge status                                  the account, as a property list
 *   nextbridge [-v] [-p] share [-f folder] [-e days] [-n] path...
 *                         upload files or folders into the links folder and make a public link
 *                         each (-e: links expire after that many days; -n: new links only)
 *   nextbridge [-v] [-p] link [-e days] [-n] remote...
 *                         a public link for something already uploaded (path in your files)
 *   nextbridge [-v] [-p] sync [-d] [-s state-dir] <local folder> <folder in Nextcloud>
 *                         two-way sync of one folder (-d: allow many deletes; the state lives in
 *                         Application Support/NextBridge/pairs/<hash> unless -s)
 *   nextbridge folders | add-folder <Mac folder> [Nextcloud folder] | remove-folder <either>
 *                         folders on this Mac kept in step with folders in Nextcloud (by default
 *                         the same name at the top); mkdir <Nextcloud folder>;
 *                         set-mode <either> two-way|send   (send: deleting on the Mac frees space,
 *                         Nextcloud keeps the file; nothing comes down)
 *   nextbridge list-remote [server folder]    its folders with sizes (for picking)
 *   nextbridge mirror [on [place] | off]      all of Nextcloud in a Finder folder (default ~/Nextcloud),
 *                         files as placeholders; download <path> | free <path> (Download Now / Free Up Space)
 *   nextbridge pause | resume | sync-now | allow-deletes <folder> | restore-deletes <folder>
 *   nextbridge install | uninstall | run      the background agent (a LaunchAgent runs "run")
 *   nextbridge serve                          for NextBridge's window: requests on stdin (serve.m)
 *   nextbridge version
 *
 * -p ("porcelain", for the app): human messages go away and only these lines reach stdout:
 *   sign-in: LINK <url>, EXPIRES <seconds>, USER <name>, ADDED, ERROR <message>
 *   sync:    SYNCED <up> <down> <deleted here> <deleted there> <moved> <conflicts> <errors> <deferred>,
 *            DELETES <n> (paused: run again with -d to allow), ERROR <message>
 *   share:   ITEM <path>, PROGRESS <done> <total>, UPLOADED <remote path>, LINK <url>,
 *            FAILED <message> (BUSY <remote path> too, when Nextcloud limits new links), DONE
 * -v: also log to the terminal (the log is ~/Library/Logs/NextBridge.log).
 * Tests: $NEXTBRIDGE_SUPPORT_DIR replaces the support folder and $NEXTBRIDGE_TEST_SECRETS_DIR the
 * Keychain (mode-600 files), because a rebuilt unsigned binary can't read Keychain items without
 * a click. */
#import <Foundation/Foundation.h>
#include <Security/Security.h>
#include "ppcdav.h"
#include "sync.h"
#include "engine.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <signal.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/utsname.h>

#ifndef NEXTBRIDGE_VERSION
#define NEXTBRIDGE_VERSION "0.1"
#endif
static const char *SERVICE = "NextBridge";
static const char *KEY_ACCOUNT = "account";
int verbose;
FILE *porc;

/* ---- output and log ---- */
void machine(const char *key, NSString *value) {
  if (porc) { fprintf(porc, "%s%s%s\n", key, value ? " " : "", value ? [value UTF8String] : ""); fflush(porc); }
}
void say(const char *fmt, ...) {
  va_list ap;
  if (porc) return;
  va_start(ap, fmt); vprintf(fmt, ap); va_end(ap); fflush(stdout);
}
void logline(NSString *msg) {
  NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/NextBridge.log"], *line;
  FILE *f; struct stat st;
  line = [NSString stringWithFormat:@"%@ %@\n", [[NSCalendarDate calendarDate] descriptionWithCalendarFormat:@"%Y-%m-%d %H:%M:%S"], msg];
  mkdir([[path stringByDeletingLastPathComponent] fileSystemRepresentation], 0700);   /* a new 10.4 user has no ~/Library/Logs */
  if (!stat([path fileSystemRepresentation], &st) && st.st_size > 1024 * 1024)
    rename([path fileSystemRepresentation], [[path stringByAppendingString:@".1"] fileSystemRepresentation]);
  if ((f = fopen([path fileSystemRepresentation], "a"))) { fputs([line UTF8String], f); fclose(f); }
  if (verbose) fputs([line UTF8String], stderr);
}
void davlog(void *ctx, const char *l) { (void)ctx; logline([NSString stringWithUTF8String:l]); }
/* a failure: to stderr (the app shows the last line), the log, and -p's ERROR/FAILED line */
void fail(const char *key, NSString *msg) {
  logline(msg);
  fprintf(stderr, "%s\n", [msg UTF8String]);
  machine(key, msg);
}

/* ---- where things live ---- */
NSString *supportDir(void) {
  const char *d = getenv("NEXTBRIDGE_SUPPORT_DIR");
  NSString *p = d && *d ? [NSString stringWithUTF8String:d]
                        : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/NextBridge"];
  NSFileManager *fm = [NSFileManager defaultManager];
  if (![fm fileExistsAtPath:p]) {
    [fm createDirectoryAtPath:[p stringByDeletingLastPathComponent] attributes:nil];
    [fm createDirectoryAtPath:p attributes:[NSDictionary dictionaryWithObject:[NSNumber numberWithInt:0700] forKey:NSFilePosixPermissions]];
  }
  return p;
}
static NSString *accountPath(void) { return [supportDir() stringByAppendingPathComponent:@"account.plist"]; }
NSDictionary *loadAccount(void) { return [NSDictionary dictionaryWithContentsOfFile:accountPath()]; }

/* ---- the secret: login Keychain, or test files ---- */
static NSString *testSecretPath(void) {
  const char *d = getenv("NEXTBRIDGE_TEST_SECRETS_DIR");
  return d && *d ? [[NSString stringWithUTF8String:d] stringByAppendingPathComponent:@"account"] : nil;
}
static SecKeychainItemRef findItem(NSString **secret) {
  UInt32 len = 0; void *data = NULL; SecKeychainItemRef item = NULL;
  OSStatus st = SecKeychainFindGenericPassword(NULL, (UInt32)strlen(SERVICE), SERVICE, (UInt32)strlen(KEY_ACCOUNT), KEY_ACCOUNT, &len, &data, &item);
  if (st != noErr) return NULL;
  if (secret) *secret = [[[NSString alloc] initWithBytes:data length:len encoding:NSUTF8StringEncoding] autorelease];
  if (data) { memset(data, 0, len); SecKeychainItemFreeContent(NULL, data); }
  return item;
}
static BOOL secretSet(NSString *secret) {
  const char *pw = [secret UTF8String]; SecKeychainItemRef item; OSStatus st;
  if (testSecretPath()) {
    FILE *f; mode_t old = umask(077);
    f = fopen([testSecretPath() fileSystemRepresentation], "w"); umask(old);
    if (!f) return NO;
    fputs(pw, f); fclose(f); return YES;
  }
  if ((item = findItem(NULL))) { st = SecKeychainItemModifyAttributesAndData(item, NULL, (UInt32)strlen(pw), pw); CFRelease(item); }
  else st = SecKeychainAddGenericPassword(NULL, (UInt32)strlen(SERVICE), SERVICE, (UInt32)strlen(KEY_ACCOUNT), KEY_ACCOUNT, (UInt32)strlen(pw), pw, NULL);
  if (st != noErr) logline([NSString stringWithFormat:@"Keychain: couldn't save the sign-in (error %ld)", (long)st]);
  return st == noErr;
}
static NSString *secretGet(void) {
  NSString *s = nil; SecKeychainItemRef item;
  if (testSecretPath()) return [NSString stringWithContentsOfFile:testSecretPath()];
  if ((item = findItem(&s))) CFRelease(item);
  return s;
}
static void secretDelete(void) {
  SecKeychainItemRef item;
  if (testSecretPath()) { unlink([testSecretPath() fileSystemRepresentation]); return; }
  if ((item = findItem(NULL))) { SecKeychainItemDelete(item); CFRelease(item); }
}

/* ---- sessions ---- */
static void userAgent(char *ua, size_t cap) {
  struct utsname n; int min = 4;
  if (!uname(&n)) min = atoi(n.release) >= 9 ? 5 : 4;
  snprintf(ua, cap, "NextBridge/%s (Mac OS X 10.%d; PowerPC) libppcdav/%s", NEXTBRIDGE_VERSION, min, PPCDAV_VERSION);
}
static void secretChanged(void *ctx, dav_auth *a) { const char *s = dav_auth_secret(a); (void)ctx; if (s) secretSet([NSString stringWithUTF8String:s]); }

dav_session *sessionFor(NSDictionary *acc, dav_err *e) {
  NSString *secret = secretGet(), *server = [acc objectForKey:@"server"], *user = [acc objectForKey:@"user"];
  dav_auth *a; dav_session *s; char ua[160];
  if (!acc) { e->code = DAV_EAUTH; snprintf(e->msg, sizeof e->msg, "NextBridge isn't signed in."); return NULL; }
  if (!secret) { e->code = DAV_EAUTH; snprintf(e->msg, sizeof e->msg, "The sign-in is missing from the Keychain. Sign out and sign in again."); return NULL; }
  if ([[acc objectForKey:@"method"] isEqualToString:@"nextcloud"]) a = dav_auth_nextcloud_restore([server UTF8String], [user UTF8String], [secret UTF8String]);
  else a = dav_auth_password_new([user UTF8String], [secret UTF8String]);
  if (!a) { e->code = DAV_EARG; snprintf(e->msg, sizeof e->msg, "The saved account is incomplete. Sign out and sign in again."); return NULL; }
  dav_auth_set_on_change(a, secretChanged, NULL);
  if (!(s = dav_session_new([server UTF8String], a, e))) return NULL;
  userAgent(ua, sizeof ua); dav_session_set_user_agent(s, ua);
  dav_session_set_log(s, davlog, NULL);
  routeCheck(s, acc, YES);                         /* at home: straight over the home network */
  return s;
}

/* the files folder: the one saved at sign-in (no discovery), else found again */
int filesReady(dav_session *s, NSDictionary *acc, dav_err *e) {
  NSString *root = [acc objectForKey:@"filesRoot"];
  if ([root length]) return dav_files_set_root(s, [root UTF8String], e);
  return dav_files_discover(s, e);
}

NSString *friendly(const dav_err *e) {
  switch (e->code) {
    case DAV_ENET: return [NSString stringWithFormat:@"Couldn't reach the server (%s). Check that this Mac is online.", e->msg];
    case DAV_EAUTH: return [NSString stringWithFormat:@"Nextcloud didn't accept NextBridge's sign-in (%s). Sign out and sign in again.", e->msg];
    case DAV_EBUSY: return @"Nextcloud is limiting how many links can be made right now. Try again in a few minutes.";
    default: return [NSString stringWithUTF8String:e->msg];
  }
}

/* ---- sign-in ---- */
static int save(NSDictionary *acc0, NSString *secret, dav_session *s) {
  dav_err e; NSMutableDictionary *acc = [[acc0 mutableCopy] autorelease];
  memset(&e, 0, sizeof e);
  dav_session_set_log(s, davlog, NULL);
  if (dav_files_discover(s, &e)) { fail("ERROR", [NSString stringWithFormat:@"Signed in, but couldn't find your files: %@", friendly(&e)]); return 1; }
  [acc setObject:[NSString stringWithUTF8String:dav_files_root(s)] forKey:@"filesRoot"];
  if (!secretSet(secret)) { fail("ERROR", @"Couldn't save the sign-in in the Keychain."); return 1; }
  if (![acc writeToFile:accountPath() atomically:YES]) { secretDelete(); fail("ERROR", @"Couldn't save the account."); return 1; }
  logline([NSString stringWithFormat:@"signed in as %@ on %@", [acc objectForKey:@"user"], [acc objectForKey:@"server"]]);
  say("Signed in as %s.\n", [[acc objectForKey:@"user"] UTF8String]);
  machine("ADDED", nil);
  return 0;
}

static int cmdAdd(const char *server) {
  dav_auth *a; dav_prompt p; dav_err e; int done = 0, rc; dav_session *s; char ua[160];
  memset(&e, 0, sizeof e);
  if (loadAccount()) { fail("ERROR", @"NextBridge is already signed in. Sign out first."); return 1; }
  if (!(a = dav_auth_nextcloud_new(server))) { fail("ERROR", [NSString stringWithFormat:@"\"%s\" isn't a server address NextBridge can use (https only).", server]); return 1; }
  /* Nextcloud names the app password after this, in Settings > Security */
  userAgent(ua, sizeof ua); dav_auth_set_user_agent(a, ua);
  dav_auth_set_log(a, davlog, NULL);
  if (dav_auth_start(a, &p, &e)) {
    fail("ERROR", e.code == DAV_ENET ? [NSString stringWithFormat:@"Couldn't reach %s. Check the address and that this Mac is online.", dav_auth_server(a)]
                                    : [NSString stringWithFormat:@"Couldn't start the sign-in: %s", e.msg]);
    dav_auth_free(a); return 1;
  }
  say("Open this link in a browser on any device (your phone is fine), sign in, and grant access:\n\n  %s\n\n"
      "Waiting (the link works for %d minutes; Ctrl-C to give up)...\n", p.url, p.expires_in / 60);
  machine("LINK", [NSString stringWithUTF8String:p.url]); machine("EXPIRES", [NSString stringWithFormat:@"%d", p.expires_in]);
  do { sleep((unsigned)dav_auth_poll_seconds(a)); rc = dav_auth_wait(a, &done, &e); } while (!rc && !done);
  if (rc) { fail("ERROR", [NSString stringWithFormat:@"The sign-in didn't finish: %s", e.msg]); dav_auth_free(a); return 1; }
  machine("USER", [NSString stringWithUTF8String:dav_auth_user(a)]);
  { NSDictionary *acc = [NSDictionary dictionaryWithObjectsAndKeys:@"nextcloud", @"method",
                         [NSString stringWithUTF8String:dav_auth_server(a)], @"server",
                         [NSString stringWithUTF8String:dav_auth_user(a)], @"user", nil];
    NSString *secret = [NSString stringWithUTF8String:dav_auth_secret(a)];
    if (!(s = dav_session_new(dav_auth_server(a), a, &e))) { fail("ERROR", friendly(&e)); return 1; }
    dav_session_set_user_agent(s, ua);
    rc = save(acc, secret, s);
    if (rc) dav_auth_signout(a, NULL);          /* don't leave an unused app password behind */
    dav_session_free(s);
  }
  return rc;
}

static int cmdAddPassword(const char *server, const char *user) {
  dav_session *s; dav_err e; char *pw; NSString *secret; NSDictionary *acc; int rc;
  memset(&e, 0, sizeof e);
  if (loadAccount()) { fail("ERROR", @"NextBridge is already signed in. Sign out first."); return 1; }
  if (isatty(0)) pw = getpass("App password: ");
  else { static char line[512]; size_t n; pw = fgets(line, sizeof line, stdin);
         if (pw) { n = strlen(pw); while (n && (pw[n-1] == '\n' || pw[n-1] == '\r')) pw[--n] = 0; } }
  if (!pw || !*pw) { fail("ERROR", @"No password given."); return 1; }
  secret = [NSString stringWithUTF8String:pw]; memset(pw, 0, strlen(pw));
  acc = [NSDictionary dictionaryWithObjectsAndKeys:@"password", @"method", [NSString stringWithUTF8String:server], @"server",
         [NSString stringWithUTF8String:user], @"user", nil];
  if (!(s = dav_session_new(server, dav_auth_password_new(user, [secret UTF8String]), &e))) { fail("ERROR", friendly(&e)); return 1; }
  { char ua[160]; userAgent(ua, sizeof ua); dav_session_set_user_agent(s, ua); }
  rc = save(acc, secret, s);
  dav_session_free(s);
  return rc;
}

static int cmdRemove(void) {
  NSDictionary *acc = loadAccount(); dav_err e; dav_session *s;
  memset(&e, 0, sizeof e);
  if (!acc) { say("Not signed in.\n"); return 0; }
  if ([[acc objectForKey:@"method"] isEqualToString:@"nextcloud"] && (s = sessionFor(acc, &e))) {
    /* revoke the app password on the server; signing out here works even if that fails */
    dav_auth *a = dav_auth_nextcloud_restore([[acc objectForKey:@"server"] UTF8String], [[acc objectForKey:@"user"] UTF8String], [secretGet() UTF8String]);
    if (a) { dav_auth_set_log(a, davlog, NULL); if (dav_auth_signout(a, &e)) logline([NSString stringWithFormat:@"sign-out: couldn't revoke the app password (%s)", e.msg]); dav_auth_free(a); }
    dav_session_free(s);
  }
  secretDelete();
  unlink([accountPath() fileSystemRepresentation]);
  cmdUninstall();                                  /* no syncing without an account; folders stay listed */
  logline(@"signed out");
  say("Signed out.\n");
  return 0;
}

static int cmdStatus(void) {
  NSMutableDictionary *d = [NSMutableDictionary dictionary]; NSDictionary *acc = loadAccount(); NSString *err = nil; NSData *x;
  [d setObject:@NEXTBRIDGE_VERSION forKey:@"version"];
  [d setObject:[NSNumber numberWithBool:acc != nil] forKey:@"signedIn"];
  if (acc) { [d setObject:[acc objectForKey:@"server"] forKey:@"server"]; [d setObject:[acc objectForKey:@"user"] forKey:@"user"];
             [d setObject:[acc objectForKey:@"method"] forKey:@"method"];
             if ([[acc objectForKey:@"home"] length]) [d setObject:[acc objectForKey:@"home"] forKey:@"home"]; }
  x = [NSPropertyListSerialization dataFromPropertyList:d format:NSPropertyListXMLFormat_v1_0 errorDescription:&err];
  fwrite([x bytes], 1, [x length], stdout);
  return 0;
}

/* ---- share ---- */
typedef struct { double last; long long base, total, shown; } progctx;
static double now(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec + t.tv_usec / 1e6; }
static int onProgress(void *ctx, long long done, long long total) {
  progctx *p = ctx; double t = now(); (void)total;
  if (p->base + done == p->shown) return 0;                /* nothing new to say */
  if (t - p->last >= 0.4 || p->base + done >= p->total) {
    p->last = t; p->shown = p->base + done;
    machine("PROGRESS", [NSString stringWithFormat:@"%lld %lld", p->base + done, p->total]);
    if (!porc && verbose) fprintf(stderr, "  %lld / %lld bytes\n", p->base + done, p->total);
  }
  return 0;
}

static BOOL skipName(NSString *n) {
  return [n isEqualToString:@".DS_Store"] || [n hasPrefix:@"._"] || [n isEqualToString:@"Icon\r"] ||
         [n isEqualToString:@".localized"];
}
/* bytes in a file or folder tree (what will be uploaded) */
static long long treeSize(NSString *path) {
  NSDictionary *at = [[NSFileManager defaultManager] fileAttributesAtPath:path traverseLink:NO]; long long n = 0;
  if ([[at fileType] isEqualToString:NSFileTypeDirectory]) {
    NSArray *kids = [[NSFileManager defaultManager] directoryContentsAtPath:path]; unsigned i;
    for (i = 0; i < [kids count]; i++) if (!skipName([kids objectAtIndex:i])) n += treeSize([path stringByAppendingPathComponent:[kids objectAtIndex:i]]);
  } else if ([[at fileType] isEqualToString:NSFileTypeRegular]) n = [at fileSize];
  return n;
}
/* Mac names are decomposed (NFD); Nextcloud and the web expect composed (NFC) */
static NSString *nfc(NSString *s) { return [s precomposedStringWithCanonicalMapping]; }

static int uploadFile(dav_session *s, NSString *local, NSString *remote, BOOL onlyNew, progctx *pc, dav_err *e) {
  dav_put_opts o; struct stat st; int rc;
  memset(&o, 0, sizeof o);
  o.if_match = onlyNew ? "" : NULL;
  if (!stat([local fileSystemRepresentation], &st)) o.mtime = (long)st.st_mtime;
  o.progress = onProgress; o.pctx = pc;
  rc = dav_files_put(s, [remote UTF8String], [local fileSystemRepresentation], &o, NULL, NULL, e);
  if (!rc) pc->base += (long long)st.st_size;
  return rc;
}
static int uploadTree(dav_session *s, NSString *local, NSString *remote, progctx *pc, dav_err *e) {
  NSArray *kids = [[NSFileManager defaultManager] directoryContentsAtPath:local]; unsigned i; int rc = 0;
  for (i = 0; i < [kids count] && !rc; i++) {
    NSString *k = [kids objectAtIndex:i], *lp = [local stringByAppendingPathComponent:k], *rp = [remote stringByAppendingPathComponent:nfc(k)];
    NSString *type = [[[NSFileManager defaultManager] fileAttributesAtPath:lp traverseLink:NO] fileType];
    if (skipName(k)) continue;
    if ([type isEqualToString:NSFileTypeDirectory]) {
      if (!(rc = dav_files_mkdir(s, [rp UTF8String], e))) rc = uploadTree(s, lp, rp, pc, e);
    } else if ([type isEqualToString:NSFileTypeRegular]) rc = uploadFile(s, lp, rp, NO, pc, e);
  }
  return rc;
}
/* "name.ext", "name 2.ext", "name 3.ext", ... */
static NSString *candidate(NSString *name, int n, BOOL dir) {
  NSString *ext = dir ? @"" : [name pathExtension], *base = dir || ![ext length] ? name : [name stringByDeletingPathExtension];
  if (n < 2) return name;
  return [ext length] ? [NSString stringWithFormat:@"%@ %d.%@", base, n, ext] : [NSString stringWithFormat:@"%@ %d", base, n];
}

/* the public link for remote (already uploaded): LINK, or FAILED (+ BUSY when rate-limited) */
static int makeLink(dav_session *s, NSString *remote, int days, int reuse) {
  dav_share sh; dav_err e; char exp[16] = ""; int rc;
  memset(&e, 0, sizeof e);
  if (days > 0) { time_t t = time(NULL) + (time_t)days * 86400; strftime(exp, sizeof exp, "%Y-%m-%d", localtime(&t)); }
  if ((rc = dav_share_link(s, [remote UTF8String], NULL, *exp ? exp : NULL, reuse, &sh, &e))) {
    fail("FAILED", [NSString stringWithFormat:@"%@ is uploaded, but NextBridge couldn't make its link: %@", [remote lastPathComponent], friendly(&e)]);
    if (rc == DAV_EBUSY) machine("BUSY", remote);
    return 1;
  }
  logline([NSString stringWithFormat:@"link for %@ (%s)", remote, *exp ? exp : "no expiry"]);
  say("%s\n", sh.url);
  machine("LINK", [NSString stringWithUTF8String:sh.url]);
  dav_share_free(&sh);
  return 0;
}

static int shareOne(dav_session *s, NSString *path, NSString *folder, int days, int reuse) {
  NSString *type = [[[NSFileManager defaultManager] fileAttributesAtPath:path traverseLink:YES] fileType], *name, *remote = nil;
  BOOL dir = [type isEqualToString:NSFileTypeDirectory]; dav_err e; progctx pc; int n, rc = 0;
  memset(&e, 0, sizeof e); memset(&pc, 0, sizeof pc); pc.shown = -1;
  machine("ITEM", path);
  if (!dir && ![type isEqualToString:NSFileTypeRegular]) { fail("FAILED", [NSString stringWithFormat:@"%@ isn't a file or folder NextBridge can share.", [path lastPathComponent]]); return 1; }
  path = [path stringByResolvingSymlinksInPath];
  name = nfc([path lastPathComponent]);
  pc.total = treeSize(path); pc.last = 0;
  /* the first free name in the links folder (asked first, so a big file goes up only once) */
  for (n = 1; n < 1000; n++) {
    dav_entry *v; int m;
    remote = [folder stringByAppendingPathComponent:candidate(name, n, dir)];
    rc = dav_files_list(s, [remote UTF8String], 0, &v, &m, &e);
    if (!rc) { dav_entries_free(v, m); continue; }   /* taken */
    if (rc == DAV_ENOTFOUND) rc = 0;
    break;
  }
  /* (the links folder exists: cmdShare made sure, so a 404 above means only "the name is free") */
  if (!rc) rc = dir ? dav_files_mkdir(s, [remote UTF8String], &e) : uploadFile(s, path, remote, YES, &pc, &e);
  if (!rc && dir) rc = uploadTree(s, path, remote, &pc, &e);
  if (rc) { fail("FAILED", [NSString stringWithFormat:@"Couldn't upload %@: %@", [path lastPathComponent], friendly(&e)]); return 1; }
  if (pc.shown != pc.total) machine("PROGRESS", [NSString stringWithFormat:@"%lld %lld", pc.total, pc.total]);
  machine("UPLOADED", remote);
  logline([NSString stringWithFormat:@"uploaded %@ as %@", path, remote]);
  return makeLink(s, remote, days, reuse);
}

static int cmdShare(int argc, char **argv, BOOL linkOnly) {
  NSString *folder = @"Shared Links"; int days = 0, reuse = 1, c, i, bad = 0; dav_err e; dav_session *s;
  memset(&e, 0, sizeof e);
  optreset = 1; optind = 1;
  while ((c = getopt(argc, argv, "f:e:n")) != -1) switch (c) {
    case 'f': folder = [NSString stringWithUTF8String:optarg]; break;
    case 'e': days = atoi(optarg); break;
    case 'n': reuse = 0; break;
    default: return 2;
  }
  while ([folder hasPrefix:@"/"]) folder = [folder substringFromIndex:1];
  while ([folder hasSuffix:@"/"]) folder = [folder substringToIndex:[folder length] - 1];
  if (![folder length]) folder = @"Shared Links";
  if (optind >= argc) { fprintf(stderr, "%s: what should I share?\n", linkOnly ? "link" : "share"); return 2; }
  if (!(s = sessionFor(loadAccount(), &e)) || filesReady(s, loadAccount(), &e)) {
    fail("FAILED", friendly(&e)); machine("DONE", nil); if (s) dav_session_free(s); return 1;
  }
  /* the links folder, once per run (one MKCOL when it's there already), so that no upload
   * finds its folder missing only after sending the whole file */
  if (!linkOnly && dav_files_mkdirs(s, [nfc(folder) UTF8String], &e)) {
    fail("FAILED", [NSString stringWithFormat:@"Couldn't make the links folder \"%@\": %@", folder, friendly(&e)]);
    machine("DONE", nil); dav_session_free(s); return 1;
  }
  for (i = optind; i < argc; i++) {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    if (linkOnly) {
      NSString *r = [NSString stringWithUTF8String:argv[i]];
      while ([r hasPrefix:@"/"]) r = [r substringFromIndex:1];
      machine("ITEM", r);
      bad |= makeLink(s, r, days, reuse);
    } else
      bad |= shareOne(s, [[NSFileManager defaultManager] stringWithFileSystemRepresentation:argv[i] length:strlen(argv[i])], nfc(folder), days, reuse);
    [pool release];
  }
  machine("DONE", nil);
  dav_session_free(s);
  return bad;
}

/* ---- sync ---- */
static void synclog(void *ctx, const char *l) { (void)ctx; logline([NSString stringWithFormat:@"sync: %s", l]); }
static int cmdSync(int argc, char **argv) {
  int c, allow = 0, rc; const char *state = NULL; dav_err e; dav_session *s; nb_sync_opts o; nb_sync_result r;
  NSString *local, *remote, *sdir;
  memset(&e, 0, sizeof e); memset(&o, 0, sizeof o);
  optreset = 1; optind = 1;
  while ((c = getopt(argc, argv, "ds:")) != -1) switch (c) {
    case 'd': allow = 1; break;
    case 's': state = optarg; break;
    default: return 2;
  }
  if (argc - optind != 2) { fprintf(stderr, "sync: <local folder> <folder in Nextcloud>\n"); return 2; }
  local = [[NSString stringWithUTF8String:argv[optind]] stringByStandardizingPath];
  if (![local isAbsolutePath]) local = [[[NSFileManager defaultManager] currentDirectoryPath] stringByAppendingPathComponent:local];
  remote = [NSString stringWithUTF8String:argv[optind + 1]];
  if (state) sdir = [NSString stringWithUTF8String:state];
  else {                                                   /* one state folder per pair */
    const char *k = [[NSString stringWithFormat:@"%@\n%@\n%@", [loadAccount() objectForKey:@"server"], local, remote] UTF8String];
    unsigned long h = 2166136261UL; for (; *k; k++) h = (h ^ (unsigned char)*k) * 16777619UL;
    sdir = [[supportDir() stringByAppendingPathComponent:@"pairs"] stringByAppendingPathComponent:[NSString stringWithFormat:@"%08lx", h & 0xffffffffUL]];
  }
  if (!(s = sessionFor(loadAccount(), &e)) || filesReady(s, loadAccount(), &e)) { fail("ERROR", friendly(&e)); if (s) dav_session_free(s); return 1; }
  o.local_root = [local fileSystemRepresentation]; o.remote_root = [remote UTF8String]; o.state_dir = [sdir fileSystemRepresentation];
  o.allow_deletes = allow; o.settle = 2; o.log = synclog;
  logline([NSString stringWithFormat:@"sync %@ <-> %@", local, remote]);
  rc = nb_sync(s, &o, &r, &e);
  dav_session_free(s);
  if (rc == NB_EDELETES) {
    machine("DELETES", [NSString stringWithFormat:@"%d", r.pending_deletes]);
    fail("ERROR", [NSString stringWithFormat:@"%d files would be deleted. Nothing was changed; run again with -d to allow it.", r.pending_deletes]);
    return 3;
  }
  if (rc) { fail("ERROR", rc == DAV_ENET || rc == DAV_EAUTH ? friendly(&e) : [NSString stringWithUTF8String:e.msg]); return 1; }
  machine("SYNCED", [NSString stringWithFormat:@"%d %d %d %d %d %d %d %d", r.uploaded, r.downloaded, r.deleted_local, r.deleted_remote,
                     r.moved_local + r.moved_remote, r.conflicts, r.errors, r.deferred]);
  say("%d up, %d down, %d deleted here, %d deleted there, %d moved, %d conflicts, %d errors, %d waiting (%d files in sync)\n",
      r.uploaded, r.downloaded, r.deleted_local, r.deleted_remote, r.moved_local + r.moved_remote, r.conflicts, r.errors, r.deferred, r.files);
  logline([NSString stringWithFormat:@"sync done: %d steps, %d errors", r.steps, r.errors]);
  return r.errors ? 4 : 0;
}

static int usage(void) {
  fprintf(stderr, "usage: nextbridge [-v] [-p] add <server> | add-password <server> <user> | remove | status | version\n"
                  "       nextbridge [-v] [-p] share [-f folder] [-e days] [-n] path...\n"
                  "       nextbridge [-v] [-p] link [-e days] [-n] remote-path...\n"
                  "       nextbridge [-v] [-p] sync [-d] [-s state-dir] <local folder> <folder in Nextcloud>\n"
                  "       nextbridge folders | add-folder <Mac folder> [Nextcloud folder] | remove-folder <f> | mkdir <f> | list-remote [f]\n"
                  "       nextbridge pause | resume | sync-now | allow-deletes <f> | restore-deletes <f>\n"
                  "       nextbridge install | uninstall | run\n");
  return 2;
}

int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  int c, rc = 2; const char *cmd;
  signal(SIGPIPE, SIG_IGN);
  while ((c = getopt(argc, argv, "vp")) != -1) switch (c) {
    case 'v': verbose = 1; break;
    case 'p': porc = stdout; break;
    default: return usage();
  }
  if (optind >= argc) return usage();
  cmd = argv[optind];
  if (!strcmp(cmd, "add") && optind + 1 < argc) rc = cmdAdd(argv[optind + 1]);
  else if (!strcmp(cmd, "add-password") && optind + 2 < argc) rc = cmdAddPassword(argv[optind + 1], argv[optind + 2]);
  else if (!strcmp(cmd, "remove")) rc = cmdRemove();
  else if (!strcmp(cmd, "status")) rc = cmdStatus();
  else if (!strcmp(cmd, "share")) rc = cmdShare(argc - optind, argv + optind, NO);
  else if (!strcmp(cmd, "link")) rc = cmdShare(argc - optind, argv + optind, YES);
  else if (!strcmp(cmd, "sync")) rc = cmdSync(argc - optind, argv + optind);
  else if (!strcmp(cmd, "folders")) rc = cmdFolders();
  else if (!strcmp(cmd, "add-folder") && optind + 1 < argc) rc = cmdAddFolder(argv[optind + 1], optind + 2 < argc ? argv[optind + 2] : NULL);
  else if (!strcmp(cmd, "remove-folder") && optind + 1 < argc) rc = cmdRemoveFolder(argv[optind + 1]);
  else if (!strcmp(cmd, "mkdir") && optind + 1 < argc) rc = cmdMkdir(argv[optind + 1]);
  else if (!strcmp(cmd, "set-mode") && optind + 2 < argc) rc = cmdSetMode(argv[optind + 1], argv[optind + 2]);
  else if (!strcmp(cmd, "mirror")) rc = cmdMirror(optind + 1 < argc ? argv[optind + 1] : NULL, optind + 2 < argc ? argv[optind + 2] : NULL);
  else if (!strcmp(cmd, "mirror-sync")) rc = cmdMirrorSync();
  else if (!strcmp(cmd, "download") && optind + 1 < argc) rc = cmdOnDemand(argv[optind + 1], NB_HYDRATE);
  else if (!strcmp(cmd, "free") && optind + 1 < argc) rc = cmdOnDemand(argv[optind + 1], NB_FREE);
  else if (!strcmp(cmd, "list-remote")) rc = cmdListRemote(optind + 1 < argc ? argv[optind + 1] : "");
  else if (!strcmp(cmd, "pause")) rc = cmdPause(1);
  else if (!strcmp(cmd, "resume")) rc = cmdPause(0);
  else if (!strcmp(cmd, "sync-now")) rc = cmdSyncNow();
  else if (!strcmp(cmd, "allow-deletes") && optind + 1 < argc) rc = cmdDeletes(argv[optind + 1], 0);
  else if (!strcmp(cmd, "restore-deletes") && optind + 1 < argc) rc = cmdDeletes(argv[optind + 1], 1);
  else if (!strcmp(cmd, "install")) rc = cmdInstall(argv[0]);
  else if (!strcmp(cmd, "uninstall")) rc = cmdUninstall();
  else if (!strcmp(cmd, "run")) rc = cmdRun();
  else if (!strcmp(cmd, "serve")) rc = cmdServe();
  else if (!strcmp(cmd, "drive")) rc = cmdDrive(optind + 1 < argc ? argv[optind + 1] : NULL, optind + 2 < argc ? argv[optind + 2] : NULL, optind + 3 < argc ? argv[optind + 3] : NULL);
  else if (!strcmp(cmd, "home")) rc = cmdHome(optind + 1 < argc ? argv[optind + 1] : NULL, optind + 2 < argc ? argv[optind + 2] : NULL);
  else if (!strcmp(cmd, "version")) { printf("%s\n", NEXTBRIDGE_VERSION); rc = 0; }
  else rc = usage();
  [pool release];
  return rc;
}
