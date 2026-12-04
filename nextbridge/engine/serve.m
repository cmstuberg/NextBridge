/* nextbridge serve: the engine for NextBridge's window (board e56, 0.3). One process stays signed
 * in while the window is open, so a click doesn't cost a new TLS connection (~1 s on a G3).
 *
 * Requests on stdin, one per line, fields separated by tabs; in a field \t, \n and \\ are escaped:
 *   <id> LS <path>                         a folder's contents
 *   <id> GET <remote> <local file>         download (into place when complete)
 *   <id> PUT <local> <remote folder> <mode> upload a file or a folder tree into the folder;
 *                                          mode: ask (an existing name fails with EXISTS),
 *                                          replace, keep (a free name: "name 2.ext")
 *   <id> MKDIR <path> | DELETE <path> | MOVE <from> <to>
 *   <id> LINK <path> <days> <password>     a public link (days 0 = no expiry; password may be empty)
 *   <id> QUOTA
 *   <id> TRASH                             Nextcloud's Deleted files: ITEM dir size deleted href name original
 *   <id> RESTORE <href> | PURGE <href>     back where it was | gone for good
 *   <id> THUMB <fileid> <px> <local file>  Nextcloud's own preview of a photo (at most px square,
 *                                          as Nextcloud makes it: JPEG or PNG) into the file;
 *                                          ERR "no preview" when Nextcloud has none for it
 * Replies on stdout, one per line, each starting with <id>:
 *   <id> ITEM <dir 0|1> <size> <mtime> <fileid> <name> <etag> <content type>     (LS, one per entry)
 *   <id> PROGRESS <done> <total>
 *   <id> OK [<info>]      (GET: the local path; PUT: where it went; LINK: the url; QUOTA: used avail)
 *   <id> EXISTS <remote path>
 *   <id> ERR <message>
 * SIGINT cancels the transfer under way (ERR cancelled); stdin closing ends the process. */
#import "engine.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/time.h>

static volatile sig_atomic_t cancelled;
static void on_int(int sig) { (void)sig; cancelled = 1; }

static NSString *unesc(const char *s) {
  NSMutableData *d = [NSMutableData data]; char c;
  for (; *s; s++) {
    c = *s;
    if (c == '\\' && s[1]) { s++; c = *s == 't' ? '\t' : *s == 'n' ? '\n' : *s; }
    [d appendBytes:&c length:1];
  }
  return [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease];
}
static void out(NSString *ident, NSString *kind, NSArray *fields) {
  NSMutableString *l = [NSMutableString stringWithFormat:@"%@\t%@", ident, kind]; unsigned i;
  for (i = 0; i < [fields count]; i++) {
    NSMutableString *f = [[[fields objectAtIndex:i] description] mutableCopy];
    [f replaceOccurrencesOfString:@"\\" withString:@"\\\\" options:0 range:NSMakeRange(0, [f length])];
    [f replaceOccurrencesOfString:@"\t" withString:@"\\t" options:0 range:NSMakeRange(0, [f length])];
    [f replaceOccurrencesOfString:@"\n" withString:@"\\n" options:0 range:NSMakeRange(0, [f length])];
    [l appendFormat:@"\t%@", f]; [f release];
  }
  fprintf(stdout, "%s\n", [l UTF8String]); fflush(stdout);
}
static void err(NSString *ident, NSString *msg) { out(ident, @"ERR", [NSArray arrayWithObject:msg]); }

typedef struct { NSString *ident; double last; long long base, total; } prog;
static double now(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec + t.tv_usec / 1e6; }
static int on_prog(void *ctx, long long done, long long total) {
  prog *p = ctx; double t = now();
  if (cancelled) return 1;
  if (t - p->last >= 0.3) {
    p->last = t;
    out(p->ident, @"PROGRESS", [NSArray arrayWithObjects:[NSNumber numberWithLongLong:p->base + done],
                                [NSNumber numberWithLongLong:p->total > 0 ? p->total : total], nil]);
  }
  return 0;
}
static NSString *why(const dav_err *e, int rc) {
  if (rc == DAV_ECANCELED || cancelled) return @"cancelled";
  return friendly(e);
}

/* ---- uploads ---- */
static BOOL junk(NSString *n) { return [n isEqualToString:@".DS_Store"] || [n hasPrefix:@"._"] || [n isEqualToString:@"Icon\r"] || [n isEqualToString:@".localized"]; }
static long long treeSize(NSString *p) {
  NSDictionary *a = [[NSFileManager defaultManager] fileAttributesAtPath:p traverseLink:NO]; long long n = 0;
  if ([[a fileType] isEqualToString:NSFileTypeDirectory]) {
    NSArray *k = [[NSFileManager defaultManager] directoryContentsAtPath:p]; unsigned i;
    for (i = 0; i < [k count]; i++) if (!junk([k objectAtIndex:i])) n += treeSize([p stringByAppendingPathComponent:[k objectAtIndex:i]]);
  } else if ([[a fileType] isEqualToString:NSFileTypeRegular]) n = [a fileSize];
  return n;
}
static int putFile(dav_session *s, NSString *local, NSString *remote, const char *if_match, prog *p, dav_err *e) {
  dav_put_opts o; struct stat st; int rc;
  memset(&o, 0, sizeof o);
  o.if_match = if_match; o.progress = on_prog; o.pctx = p;
  if (!stat([local fileSystemRepresentation], &st)) o.mtime = (long)st.st_mtime;
  rc = dav_files_put(s, [remote UTF8String], [local fileSystemRepresentation], &o, NULL, NULL, e);
  if (!rc) p->base += (long long)st.st_size;
  return rc;
}
static int putTree(dav_session *s, NSString *local, NSString *remote, prog *p, dav_err *e) {
  NSArray *k = [[NSFileManager defaultManager] directoryContentsAtPath:local]; unsigned i; int rc = 0;
  for (i = 0; i < [k count] && !rc; i++) {
    NSString *n = [k objectAtIndex:i], *lp = [local stringByAppendingPathComponent:n],
             *rp = [remote stringByAppendingPathComponent:[n precomposedStringWithCanonicalMapping]];
    NSString *t = [[[NSFileManager defaultManager] fileAttributesAtPath:lp traverseLink:NO] fileType];
    if (junk(n)) continue;
    if ([t isEqualToString:NSFileTypeDirectory]) { rc = dav_files_mkdir(s, [rp UTF8String], e); if (rc == DAV_ECONFLICT) rc = 0; if (!rc) rc = putTree(s, lp, rp, p, e); }
    else if ([t isEqualToString:NSFileTypeRegular]) rc = putFile(s, lp, rp, NULL, p, e);
  }
  return rc;
}
static BOOL exists(dav_session *s, NSString *remote) {
  dav_entry *v; int n; dav_err e;
  if (dav_files_list(s, [remote UTF8String], 0, &v, &n, &e)) return NO;
  dav_entries_free(v, n); return YES;
}
static NSString *freeName(dav_session *s, NSString *folder, NSString *name, BOOL dir) {
  NSString *ext = dir ? @"" : [name pathExtension], *base = [ext length] ? [name stringByDeletingPathExtension] : name; int n;
  for (n = 2; n < 1000; n++) {
    NSString *c = [ext length] ? [NSString stringWithFormat:@"%@ %d.%@", base, n, ext] : [NSString stringWithFormat:@"%@ %d", base, n];
    NSString *r = [folder stringByAppendingPathComponent:c];
    if (!exists(s, r)) return r;
  }
  return nil;
}
static void doPut(dav_session *s, NSString *ident, NSString *local, NSString *folder, NSString *mode) {
  NSString *t = [[[NSFileManager defaultManager] fileAttributesAtPath:local traverseLink:YES] fileType];
  BOOL dir = [t isEqualToString:NSFileTypeDirectory]; NSString *name = [[local lastPathComponent] precomposedStringWithCanonicalMapping];
  NSString *remote = [folder length] ? [folder stringByAppendingPathComponent:name] : name; prog p; dav_err e; int rc = 0;
  memset(&p, 0, sizeof p); memset(&e, 0, sizeof e); p.ident = ident;
  if (!dir && ![t isEqualToString:NSFileTypeRegular]) { err(ident, [NSString stringWithFormat:@"%@ isn't a file or folder that can be uploaded.", name]); return; }
  if (exists(s, remote)) {
    if ([mode isEqual:@"ask"]) { out(ident, @"EXISTS", [NSArray arrayWithObject:remote]); return; }
    if ([mode isEqual:@"keep"]) remote = freeName(s, folder, name, dir);
    else if (dir || [mode isEqual:@"replace"]) {
      if (dir && (rc = dav_files_delete(s, [remote UTF8String], NULL, &e))) { err(ident, why(&e, rc)); return; }   /* replace a folder: whole */
    }
  }
  p.total = treeSize(local);
  if (dir) { rc = dav_files_mkdir(s, [remote UTF8String], &e); if (!rc) rc = putTree(s, local, remote, &p, &e); }
  else rc = putFile(s, local, remote, NULL, &p, &e);
  if (rc) { err(ident, why(&e, rc)); return; }
  logline([NSString stringWithFormat:@"window: uploaded %@ as %@", local, remote]);
  out(ident, @"OK", [NSArray arrayWithObject:remote]);
}

/* ---- the rest ---- */
static void doLs(dav_session *s, NSString *ident, NSString *path) {
  dav_entry *v; int n, i, rc; dav_err e;
  memset(&e, 0, sizeof e);
  if ((rc = dav_files_list(s, [path UTF8String], 1, &v, &n, &e))) { err(ident, why(&e, rc)); return; }
  for (i = 1; i < n; i++) {
    NSString *name = [[NSString stringWithUTF8String:v[i].path] lastPathComponent];
    out(ident, @"ITEM", [NSArray arrayWithObjects:v[i].dir ? @"1" : @"0", [NSNumber numberWithLongLong:v[i].size],
                         [NSNumber numberWithLong:v[i].mtime], [NSString stringWithUTF8String:v[i].fileid], name,
                         [NSString stringWithUTF8String:v[i].etag], [NSString stringWithUTF8String:v[i].ctype], nil]);
  }
  dav_entries_free(v, n);
  out(ident, @"OK", [NSArray array]);
}
static void doGet(dav_session *s, NSString *ident, NSString *remote, NSString *local) {
  NSString *tmp = [[local stringByDeletingLastPathComponent] stringByAppendingPathComponent:[NSString stringWithFormat:@".%@.download", [local lastPathComponent]]];
  prog p; dav_err e; int rc; dav_entry *v; int n;
  memset(&p, 0, sizeof p); memset(&e, 0, sizeof e); p.ident = ident;
  if (!dav_files_list(s, [remote UTF8String], 0, &v, &n, &e)) {
    if (v[0].dir) { dav_entries_free(v, n); err(ident, @"That's a folder; open it and download what's inside."); return; }
    p.total = v[0].size; dav_entries_free(v, n);
  }
  rc = dav_files_get(s, [remote UTF8String], [tmp fileSystemRepresentation], NULL, on_prog, &p, NULL, &e);
  if (rc) { unlink([tmp fileSystemRepresentation]); err(ident, why(&e, rc)); return; }
  if (rename([tmp fileSystemRepresentation], [local fileSystemRepresentation])) { unlink([tmp fileSystemRepresentation]); err(ident, [NSString stringWithFormat:@"Couldn't save %@", local]); return; }
  logline([NSString stringWithFormat:@"window: downloaded %@ to %@", remote, local]);
  out(ident, @"OK", [NSArray arrayWithObject:local]);
}
/* Nextcloud's preview (index.php/core/preview, the same one its web page shows), signed like any
 * other request and over the home route when that's on. Nextcloud makes it the first time it's
 * asked (a moment for a big photo); after that it's kept on the server. */
static void doThumb(dav_session *s, NSString *ident, NSString *fileid, NSString *px, NSString *local) {
  const char *root = dav_files_root(s), *rp = root ? strstr(root, "/remote.php/") : NULL;
  NSString *tmp = [local stringByAppendingString:@".part"], *url; FILE *f; dav_raw_resp r; dav_err e; int rc, n = [px intValue];
  const char *hdrs[] = { "Accept: image/jpeg, image/png", NULL };
  memset(&r, 0, sizeof r); memset(&e, 0, sizeof e);
  if (!rp || ![fileid length] || [fileid rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location != NSNotFound || n < 16 || n > 1024) {
    err(ident, @"no preview"); return;
  }
  url = [NSString stringWithFormat:@"%@/index.php/core/preview?fileId=%@&x=%d&y=%d&a=1&forceIcon=0",
         [[[NSString alloc] initWithBytes:root length:(unsigned)(rp - root) encoding:NSUTF8StringEncoding] autorelease], fileid, n, n];
  if (!(f = fopen([tmp fileSystemRepresentation], "wb"))) { err(ident, @"Couldn't save the preview."); return; }
  rc = dav_raw(s, "GET", [url UTF8String], hdrs, NULL, 0, NULL, 0, f, &r, &e);
  if (fclose(f) || rc || r.status != 200 || r.written <= 0 || (r.headers && !strstr(r.headers, "image/") && !strstr(r.headers, "Image/"))) {
    unlink([tmp fileSystemRepresentation]);
    if (rc) err(ident, why(&e, rc)); else err(ident, @"no preview");
    dav_raw_free(&r); return;
  }
  dav_raw_free(&r);
  if (rename([tmp fileSystemRepresentation], [local fileSystemRepresentation])) { unlink([tmp fileSystemRepresentation]); err(ident, @"Couldn't save the preview."); return; }
  out(ident, @"OK", [NSArray arrayWithObject:local]);
}
static void simple(NSString *ident, int rc, dav_err *e, NSString *info) {
  if (rc) err(ident, why(e, rc)); else out(ident, @"OK", info ? [NSArray arrayWithObject:info] : [NSArray array]);
}

int cmdServe(void) {
  NSDictionary *acc = loadAccount(); dav_session *s; dav_err e; char line[65536];
  struct sigaction sa;
  memset(&e, 0, sizeof e);
  memset(&sa, 0, sizeof sa); sa.sa_handler = on_int; sigaction(SIGINT, &sa, NULL);   /* no SA_RESTART: reads see it */
  if (!(s = sessionFor(acc, &e)) || filesReady(s, acc, &e)) { err(@"0", friendly(&e)); return 1; }
  out(@"0", @"READY", [NSArray arrayWithObject:[NSString stringWithUTF8String:dav_files_root(s)]]);
  while (1) {
    NSAutoreleasePool *pool; NSMutableArray *f = [NSMutableArray array]; char *p, *t; NSString *ident, *cmd; size_t len;
    if (!fgets(line, sizeof line, stdin)) { if (ferror(stdin) && cancelled) { clearerr(stdin); cancelled = 0; continue; } break; }
    pool = [[NSAutoreleasePool alloc] init];
    cancelled = 0;
    len = strlen(line); while (len && (line[len - 1] == '\n' || line[len - 1] == '\r')) line[--len] = 0;
    for (p = line; (t = strchr(p, '\t')); p = t + 1) { *t = 0; [f addObject:unesc(p)]; }
    [f addObject:unesc(p)];
    while ([f count] < 6) [f addObject:@""];
    ident = [f objectAtIndex:0]; cmd = [f objectAtIndex:1];
    memset(&e, 0, sizeof e);
    routeCheck(s, acc, NO);                        /* left home, or came back */
    if ([cmd isEqual:@"LS"]) doLs(s, ident, [f objectAtIndex:2]);
    else if ([cmd isEqual:@"GET"]) doGet(s, ident, [f objectAtIndex:2], [f objectAtIndex:3]);
    else if ([cmd isEqual:@"PUT"]) doPut(s, ident, [f objectAtIndex:2], [f objectAtIndex:3], [f objectAtIndex:4]);
    else if ([cmd isEqual:@"THUMB"]) doThumb(s, ident, [f objectAtIndex:2], [f objectAtIndex:3], [f objectAtIndex:4]);
    else if ([cmd isEqual:@"MKDIR"]) simple(ident, dav_files_mkdir(s, [[f objectAtIndex:2] UTF8String], &e), &e, nil);
    else if ([cmd isEqual:@"DELETE"]) { int rc = dav_files_delete(s, [[f objectAtIndex:2] UTF8String], NULL, &e);
      if (!rc) logline([NSString stringWithFormat:@"window: deleted %@ (in Nextcloud's trash)", [f objectAtIndex:2]]);
      simple(ident, rc, &e, nil); }
    else if ([cmd isEqual:@"MOVE"]) simple(ident, dav_files_move(s, [[f objectAtIndex:2] UTF8String], [[f objectAtIndex:3] UTF8String], 0, NULL, &e), &e, nil);
    else if ([cmd isEqual:@"LINK"]) {
      dav_share sh; int days = [[f objectAtIndex:3] intValue], rc; char exp[16] = ""; NSString *pw = [f objectAtIndex:4];
      if (days > 0) { time_t tt = time(NULL) + (time_t)days * 86400; strftime(exp, sizeof exp, "%Y-%m-%d", localtime(&tt)); }
      rc = dav_share_link(s, [[f objectAtIndex:2] UTF8String], [pw length] ? [pw UTF8String] : NULL, *exp ? exp : NULL, !*exp && ![pw length], &sh, &e);
      if (rc) err(ident, why(&e, rc));
      else { logline([NSString stringWithFormat:@"window: link for %@", [f objectAtIndex:2]]); out(ident, @"OK", [NSArray arrayWithObject:[NSString stringWithUTF8String:sh.url]]); dav_share_free(&sh); }
    } else if ([cmd isEqual:@"TRASH"]) {
      dav_trash_item *tv; int tn, i, rc = dav_trash_list(s, &tv, &tn, &e);
      if (rc) err(ident, why(&e, rc));
      else {
        for (i = 0; i < tn; i++)
          out(ident, @"ITEM", [NSArray arrayWithObjects:tv[i].dir ? @"1" : @"0", [NSNumber numberWithLongLong:tv[i].size], [NSNumber numberWithLong:tv[i].deleted],
                               [NSString stringWithUTF8String:tv[i].href], [NSString stringWithUTF8String:tv[i].name], [NSString stringWithUTF8String:tv[i].original], nil]);
        dav_trash_free(tv, tn);
        out(ident, @"OK", [NSArray array]);
      }
    } else if ([cmd isEqual:@"RESTORE"]) { int rc = dav_trash_restore(s, [[f objectAtIndex:2] UTF8String], &e);
      if (!rc) logline([NSString stringWithFormat:@"window: restored %@", [f objectAtIndex:2]]); simple(ident, rc, &e, nil); }
    else if ([cmd isEqual:@"PURGE"]) { int rc = dav_trash_delete(s, [[f objectAtIndex:2] UTF8String], &e);
      if (!rc) logline([NSString stringWithFormat:@"window: deleted for good %@", [f objectAtIndex:2]]); simple(ident, rc, &e, nil); }
    else if ([cmd isEqual:@"QUOTA"]) {
      long long u, a; int rc = dav_files_quota(s, &u, &a, &e);
      if (rc) err(ident, why(&e, rc)); else out(ident, @"OK", [NSArray arrayWithObjects:[NSNumber numberWithLongLong:u], [NSNumber numberWithLongLong:a], nil]);
    } else err(ident, [NSString stringWithFormat:@"unknown request %@", cmd]);
    if (e.code == DAV_ENET) { dav_session_free(s); s = sessionFor(acc, &e); if (!s || filesReady(s, acc, &e)) { s = NULL; } }   /* a fresh connection */
    if (!s) { [pool release]; err(@"0", @"Lost the connection to the server."); return 1; }
    [pool release];
  }
  dav_session_free(s);
  return 0;
}
