/* The drive: all of Nextcloud as a disk in the Finder.
 *
 * "nextbridge drive serve [port]" runs a WebDAV server on 127.0.0.1 that the Mac's own WebDAV client
 * (webdav_fs) mounts as http://127.0.0.1:<port>/Nextcloud/. Every request goes on to Nextcloud
 * through NextBridge's session (signed, over the home route when at home), so Nextcloud does
 * everything as usual: deletes go to its trash, versions are kept, the files stay Nextcloud's.
 *
 *  - Local clients must sign in with the password printed at start ("READY <port> <password>"; any
 *    user name), so other users of this Mac can't reach this account through it.
 *  - Paths: /Nextcloud/<path> here is <files root>/<path> there; hrefs in replies and the
 *    Destination/If headers are mapped both ways.
 *  - The client's User-Agent goes along: Nextcloud then answers LOCK for the Mac's WebDAV client
 *    (its fake locks), which the client needs to mount read-write.
 *  - Opens and saves stream: a download goes to the client as it arrives and an upload goes up as
 *    the client sends it, in 256 KB pieces (few big writes are what a one-CPU Mac can afford).
 *  - Downloads are cached on disk (~/Library/Caches/NextBridge/Drive, capped): a GET of a cached
 *    file asks Nextcloud with If-None-Match, and a 304 serves the cached copy. Uploads go into the
 *    cache too.
 *  - The Mac's own files (._ AppleDouble files, .DS_Store, .Spotlight-V100, ...) stay on this Mac in
 *    a local store (<support>/DriveLocal, by path) and never reach Nextcloud; they follow renames
 *    and deletes of their files and folders.
 *  - One thread and one session per client connection, all sharing Nextcloud's session cookie (a
 *    request without it costs the server a password check, ~1 s); bodies over 256 KB go through
 *    temp files.
 *  - PROPFIND replies are kept for 10 s: the Mac's client lists a folder, then asks about every
 *    item in it one by one (same props); those come from the listing (or 404 when it isn't there).
 *    Any change made through the disk clears them.
 * 10.4+, manual retain/release. */
#import "engine.h"
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <dirent.h>
#include <pthread.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <signal.h>
#include <sys/param.h>
#include <sys/mount.h>

#define MOUNT "/Nextcloud/"
#define MEMBODY (256 * 1024)

static char *rootURL;              /* the files root on the server (absolute, ends in '/') */
static char *rootPath;             /* its path part ("/remote.php/dav/files/<id>/") */
static char localBase[64];         /* "http://127.0.0.1:<port>" */
static char *password;             /* what local clients must send */
static char *cacheDir;
static long long cacheMax = 2LL << 30;
static pthread_mutex_t sessLock = PTHREAD_MUTEX_INITIALIZER, cacheLock = PTHREAD_MUTEX_INITIALIZER;
static NSDictionary *account;
static char *localDir;
static char *sharedJar;            /* Nextcloud's session cookies, for every connection's session */
static pthread_mutex_t jarLock = PTHREAD_MUTEX_INITIALIZER, pfLock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary *pfCache;   /* "depth|path|bodyhash" -> [time, body] */
#define PF_TTL 10.0             /* the Mac's own files: <support>/DriveLocal/<path below /Nextcloud/> */
static pthread_mutex_t localLock = PTHREAD_MUTEX_INITIALIZER;

static unsigned long long fnvh(const char *s) { unsigned long long h = 1469598103934665603ULL; for (; *s; s++) { h ^= (unsigned char)*s; h *= 1099511628211ULL; } return h; }

/* ---- reading a client connection ---- */
typedef struct { int fd; char b[131072]; size_t n, off; } rd;
static int rd_fill(rd *r) {
  ssize_t k;
  if (r->off < r->n) return 1;
  r->off = r->n = 0;
  do k = read(r->fd, r->b, sizeof r->b); while (k < 0 && errno == EINTR);
  if (k <= 0) return 0;
  r->n = (size_t)k; return 1;
}
/* one line without CRLF; 0 at EOF or when too long */
static int rd_line(rd *r, char *out, size_t cap) {
  size_t n = 0;
  while (1) {
    char c;
    if (!rd_fill(r)) return 0;
    c = r->b[r->off++];
    if (c == '\n') { if (n && out[n - 1] == '\r') n--; out[n] = 0; return 1; }
    if (n + 1 >= cap) return 0;
    out[n++] = c;
  }
}
static int rd_bytes(rd *r, char *out, size_t want) {
  while (want) {
    size_t k;
    if (!rd_fill(r)) return 0;
    k = r->n - r->off; if (k > want) k = want;
    memcpy(out, r->b + r->off, k); r->off += k; out += k; want -= k;
  }
  return 1;
}
static int wr(int fd, const char *p, size_t n) {
  while (n) { ssize_t k = write(fd, p, n); if (k < 0 && errno == EINTR) continue; if (k <= 0) return 0; p += k; n -= (size_t)k; }
  return 1;
}

/* ---- a request ---- */
#define MAXH 64
typedef struct {
  char method[32], target[4096];
  char *name[MAXH], *val[MAXH]; int nh;
  char hbuf[32768]; size_t hused;
} req;
static const char *hget(req *q, const char *n) { int i; for (i = 0; i < q->nh; i++) if (!strcasecmp(q->name[i], n)) return q->val[i]; return NULL; }
static int read_req(rd *r, req *q) {
  char line[8192], *sp, *sp2;
  memset(q, 0, sizeof *q);
  do { if (!rd_line(r, line, sizeof line)) return 0; } while (!*line);    /* (stray CRLF between requests) */
  if (!(sp = strchr(line, ' ')) || !(sp2 = strchr(sp + 1, ' '))) return -1;
  *sp = 0; *sp2 = 0;
  snprintf(q->method, sizeof q->method, "%s", line); snprintf(q->target, sizeof q->target, "%s", sp + 1);
  while (1) {
    char *c; size_t l;
    if (!rd_line(r, line, sizeof line)) return 0;
    if (!*line) break;
    if (!(c = strchr(line, ':')) || q->nh >= MAXH) continue;
    *c++ = 0; while (*c == ' ' || *c == '\t') c++;
    l = strlen(line) + strlen(c) + 2;
    if (q->hused + l > sizeof q->hbuf) continue;
    q->name[q->nh] = q->hbuf + q->hused; strcpy(q->name[q->nh], line); q->hused += strlen(line) + 1;
    q->val[q->nh] = q->hbuf + q->hused; strcpy(q->val[q->nh], c); q->hused += strlen(c) + 1;
    q->nh++;
  }
  return 1;
}

static const char *reason(long st) {
  switch (st) {
    case 100: return "Continue"; case 200: return "OK"; case 201: return "Created"; case 204: return "No Content";
    case 206: return "Partial Content"; case 207: return "Multi-Status"; case 301: return "Moved Permanently";
    case 304: return "Not Modified"; case 400: return "Bad Request"; case 401: return "Unauthorized";
    case 403: return "Forbidden"; case 404: return "Not Found"; case 405: return "Method Not Allowed";
    case 409: return "Conflict"; case 412: return "Precondition Failed"; case 415: return "Unsupported Media Type";
    case 416: return "Range Not Satisfiable"; case 423: return "Locked"; case 500: return "Internal Server Error";
    case 502: return "Bad Gateway"; case 503: return "Service Unavailable"; case 507: return "Insufficient Storage";
  }
  return "Status";
}
static int reply(int fd, long st, const char *headers, const char *body, size_t blen, FILE *file, long long flen, BOOL head) {
  char h[512]; long long left = file ? flen : (long long)blen;
  if (head && headers && strstr(headers, "Content-Length:"))          /* HEAD: the server's length, passed on */
    snprintf(h, sizeof h, "HTTP/1.1 %ld %s\r\nServer: NextBridge\r\n", st, reason(st));
  else snprintf(h, sizeof h, "HTTP/1.1 %ld %s\r\nServer: NextBridge\r\nContent-Length: %lld\r\n", st, reason(st), left);
  if (!wr(fd, h, strlen(h)) || (headers && !wr(fd, headers, strlen(headers))) || !wr(fd, "\r\n", 2)) return 0;
  if (head) return 1;
  if (file) {                                             /* big reads straight from the file */
    int ff = fileno(file); char *b = malloc(262144); int ok = b != NULL;
    lseek(ff, 0, SEEK_SET);
    while (ok && left > 0) { ssize_t k = read(ff, b, left > 262144 ? 262144 : (size_t)left); if (k <= 0 || !wr(fd, b, (size_t)k)) ok = 0; else left -= k; }
    free(b);
    return ok;
  }
  return blen ? wr(fd, body, blen) : 1;
}

/* ---- paths ---- */
/* the server URL for a local target ("/Nextcloud/a%20b" or "http://127.0.0.1:p/Nextcloud/..."), malloc'd, or NULL */
static char *toServer(const char *t) {
  size_t ml = strlen(MOUNT) - 1; char *u;
  if (!strncasecmp(t, "http://", 7)) { const char *p = strchr(t + 7, '/'); if (!p) return NULL; t = p; }
  if (strncmp(t, MOUNT, ml) || (t[ml] && t[ml] != '/')) return NULL;
  t += ml; if (*t == '/') t++;
  u = malloc(strlen(rootURL) + strlen(t) + 1); strcpy(u, rootURL); strcat(u, t);
  return u;
}
/* every occurrence of `from` in s replaced by `to`; malloc'd */
static char *replaceAll(const char *s, size_t n, const char *from, const char *to, size_t *outn) {
  size_t fl = strlen(from), tl = strlen(to), cap = n + 1, k = 0; char *o = malloc(cap); const char *p = s, *end = s + n;
  while (p < end) {
    if ((size_t)(end - p) >= fl && !memcmp(p, from, fl)) {
      if (k + tl + 1 > cap) { cap = (cap + tl) * 2; o = realloc(o, cap); }
      memcpy(o + k, to, tl); k += tl; p += fl;
    } else { if (k + 2 > cap) { cap *= 2; o = realloc(o, cap); } o[k++] = *p++; }
  }
  o[k] = 0; if (outn) *outn = k;
  return o;
}
/* a header value with local URLs made server ones (Destination, If) */
static char *mapLocal(const char *v) {
  char lm[128], *a, *b; size_t n;
  snprintf(lm, sizeof lm, "%s%s", localBase, MOUNT);
  a = replaceAll(v, strlen(v), lm, rootURL, &n);
  b = replaceAll(a, n, MOUNT, rootPath, NULL);      /* (bare paths) */
  free(a);
  return b;
}

/* ---- the Mac's own files, kept here ---- */
static int macName(const char *target) {
  static const char *names[] = { ".DS_Store", ".Spotlight-V100", ".Trashes", ".fseventsd", ".TemporaryItems",
    ".metadata_never_index", ".metadata_never_index_unless_rootfs", ".VolumeIcon.icns", ".com.apple.timemachine.donotpresent",
    ".hidden", "Backups.backupdb", "mach_kernel", ".apdisk", NULL };
  const char *b = strrchr(target, '/'); size_t l; int i;
  if (!b) return 0;
  b++; l = strlen(b);
  if (!l && target[0]) {                                   /* "x/" : the folder's own name */
    const char *e = b - 1, *s = e; while (s > target && s[-1] != '/') s--;
    b = s; l = (size_t)(e - s);
  }
  if (l >= 2 && !strncmp(b, "._", 2)) return 1;
  for (i = 0; names[i]; i++) if (strlen(names[i]) == l && !strncmp(b, names[i], l)) return 1;
  return 0;
}
/* the local store's path for a local target, malloc'd (NULL outside the mount) */
static char *localPath(const char *t) {
  size_t ml = strlen(MOUNT); char *p; size_t l;
  if (!strncasecmp(t, "http://", 7)) { const char *s = strchr(t + 7, '/'); if (!s) return NULL; t = s; }
  if (strncmp(t, MOUNT, ml)) return NULL;
  t += ml;
  if (strstr(t, "..")) return NULL;
  p = malloc(strlen(localDir) + strlen(t) + 2); sprintf(p, "%s/%s", localDir, t);
  l = strlen(p); while (l > 1 && p[l - 1] == '/') p[--l] = 0;
  return p;
}
static void mkparents(const char *p) {
  char *d = strdup(p), *s;
  for (s = d + 1; (s = strchr(s, '/')); s++) { *s = 0; mkdir(d, 0700); *s = '/'; }
  free(d);
}
static int rmtree(const char *p) {
  struct stat st; DIR *d; struct dirent *de;
  if (lstat(p, &st)) return 0;
  if (!S_ISDIR(st.st_mode)) return unlink(p);
  if ((d = opendir(p))) {
    while ((de = readdir(d))) {
      char *c; if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
      c = malloc(strlen(p) + strlen(de->d_name) + 2); sprintf(c, "%s/%s", p, de->d_name); rmtree(c); free(c);
    }
    closedir(d);
  }
  return rmdir(p);
}
static void httpDate(time_t t, char *b, size_t cap) { struct tm g; gmtime_r(&t, &g); strftime(b, cap, "%a, %d %b %Y %H:%M:%S GMT", &g); }

/* a request for one of the Mac's own files, answered from the local store */
static int handleLocal(int fd, req *q, const char *body, size_t blen, FILE *in) {
  char *p = localPath(q->target); struct stat st; int rc; const char *m = q->method;
  if (!p) return reply(fd, 404, NULL, "", 0, NULL, 0, NO);
  pthread_mutex_lock(&localLock);
  if (!strcmp(m, "PROPFIND")) {
    if (stat(p, &st)) rc = reply(fd, 404, NULL, "", 0, NULL, 0, NO);
    else {
      char x[2048], d[64];
      httpDate(st.st_mtime, d, sizeof d);
      snprintf(x, sizeof x, "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<d:multistatus xmlns:d=\"DAV:\"><d:response><d:href>%s</d:href>"
               "<d:propstat><d:prop><d:resourcetype>%s</d:resourcetype><d:getcontentlength>%lld</d:getcontentlength>"
               "<d:getlastmodified>%s</d:getlastmodified><d:getetag>\"m%lx-%llx\"</d:getetag>"
               "<d:getcontenttype>application/octet-stream</d:getcontenttype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>"
               "</d:response></d:multistatus>", q->target, S_ISDIR(st.st_mode) ? "<d:collection/>" : "", (long long)st.st_size, d,
               (long)st.st_mtime, (unsigned long long)st.st_size);
      rc = reply(fd, 207, "Content-Type: application/xml; charset=utf-8\r\n", x, strlen(x), NULL, 0, NO);
    }
  } else if (!strcmp(m, "GET") || !strcmp(m, "HEAD")) {
    FILE *f = stat(p, &st) || S_ISDIR(st.st_mode) ? NULL : fopen(p, "r");
    if (!f) rc = reply(fd, 404, NULL, "", 0, NULL, 0, NO);
    else { rc = reply(fd, 200, "Content-Type: application/octet-stream\r\n", NULL, 0, f, st.st_size, !strcmp(m, "HEAD")); fclose(f); }
  } else if (!strcmp(m, "PUT")) {
    BOOL was = !stat(p, &st); FILE *f;
    mkparents(p);
    if (!(f = fopen(p, "w"))) rc = reply(fd, 409, NULL, "", 0, NULL, 0, NO);
    else {
      if (in) { char b[32768]; size_t k; rewind(in); while ((k = fread(b, 1, sizeof b, in))) fwrite(b, 1, k, f); }
      else if (blen) fwrite(body, 1, blen, f);
      fclose(f);
      rc = reply(fd, was ? 204 : 201, NULL, "", 0, NULL, 0, NO);
    }
  } else if (!strcmp(m, "MKCOL")) {
    mkparents(p); rc = reply(fd, mkdir(p, 0700) ? 405 : 201, NULL, "", 0, NULL, 0, NO);
  } else if (!strcmp(m, "DELETE")) {
    rc = reply(fd, stat(p, &st) ? 404 : (rmtree(p), 204), NULL, "", 0, NULL, 0, NO);
  } else if (!strcmp(m, "MOVE") || !strcmp(m, "COPY")) {
    const char *dh = hget(q, "Destination"); char *to = dh && macName(dh) ? localPath(dh) : NULL;
    if (!to || stat(p, &st)) rc = reply(fd, to ? 404 : 403, NULL, "", 0, NULL, 0, NO);
    else {
      BOOL was = !stat(to, &st); int ok;
      mkparents(to); rmtree(to);
      if (!strcmp(m, "MOVE")) ok = !rename(p, to);
      else { FILE *a = fopen(p, "r"), *b = fopen(to, "w"); char buf[32768]; size_t k; ok = a && b;
             while (ok && (k = fread(buf, 1, sizeof buf, a))) fwrite(buf, 1, k, b); if (a) fclose(a); if (b) fclose(b); }
      rc = reply(fd, !ok ? 409 : was ? 204 : 201, NULL, "", 0, NULL, 0, NO);
    }
    free(to);
  } else if (!strcmp(m, "LOCK")) {
    char x[1024], h[160], tok[64]; struct timeval tv; gettimeofday(&tv, NULL);
    snprintf(tok, sizeof tok, "opaquelocktoken:nb-%lx-%lx", (long)tv.tv_sec, (long)tv.tv_usec);
    snprintf(x, sizeof x, "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<d:prop xmlns:d=\"DAV:\"><d:lockdiscovery><d:activelock>"
             "<d:locktype><d:write/></d:locktype><d:lockscope><d:exclusive/></d:lockscope><d:depth>0</d:depth>"
             "<d:timeout>Second-600</d:timeout><d:locktoken><d:href>%s</d:href></d:locktoken>"
             "<d:lockroot><d:href>%s</d:href></d:lockroot></d:activelock></d:lockdiscovery></d:prop>", tok, q->target);
    snprintf(h, sizeof h, "Lock-Token: <%s>\r\nContent-Type: application/xml; charset=utf-8\r\n", tok);
    rc = reply(fd, 200, h, x, strlen(x), NULL, 0, NO);
  } else if (!strcmp(m, "UNLOCK")) rc = reply(fd, 204, NULL, "", 0, NULL, 0, NO);
  else if (!strcmp(m, "PROPPATCH")) rc = reply(fd, 403, NULL, "", 0, NULL, 0, NO);
  else rc = reply(fd, 405, NULL, "", 0, NULL, 0, NO);
  pthread_mutex_unlock(&localLock);
  free(p);
  return rc;
}
/* a server change to a path takes the Mac's own files below it along */
static void localFollow(req *q, long status) {
  char *p;
  if (status < 200 || status >= 300 || !(p = localPath(q->target))) return;
  pthread_mutex_lock(&localLock);
  if (!strcmp(q->method, "DELETE")) rmtree(p);
  else if (!strcmp(q->method, "MOVE")) {
    const char *dh = hget(q, "Destination"); char *to = dh ? localPath(dh) : NULL; struct stat st;
    if (to && !stat(p, &st)) { mkparents(to); rmtree(to); rename(p, to); }
    free(to);
  }
  pthread_mutex_unlock(&localLock);
  free(p);
}

/* ---- PROPFIND replies, briefly ---- */
static NSString *normPath(const char *t) {                 /* decoded, no trailing slash */
  NSString *s = [[NSString stringWithUTF8String:t] stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
  if (!s) s = [NSString stringWithUTF8String:t];
  while ([s length] > 1 && [s hasSuffix:@"/"]) s = [s substringToIndex:[s length] - 1];
  return s;
}
static NSString *pfKey(const char *depth, NSString *path, const char *body) {
  return [NSString stringWithFormat:@"%s|%@|%016llx", depth, path, body ? fnvh(body) : 0ULL];
}
static NSData *pfGet(NSString *key) {
  NSArray *e; NSData *d = nil;
  pthread_mutex_lock(&pfLock);
  e = [pfCache objectForKey:key];
  if (e && [NSDate timeIntervalSinceReferenceDate] - [[e objectAtIndex:0] doubleValue] < PF_TTL) d = [[[e objectAtIndex:1] retain] autorelease];
  pthread_mutex_unlock(&pfLock);
  return d;
}
static void pfPut(NSString *key, const char *b, size_t n) {
  pthread_mutex_lock(&pfLock);
  if (!pfCache) pfCache = [[NSMutableDictionary alloc] init];
  if ([pfCache count] > 300) [pfCache removeAllObjects];
  [pfCache setObject:[NSArray arrayWithObjects:[NSNumber numberWithDouble:[NSDate timeIntervalSinceReferenceDate]], [NSData dataWithBytes:b length:n], nil] forKey:key];
  pthread_mutex_unlock(&pfLock);
}
static void pfClear(void) { pthread_mutex_lock(&pfLock); [pfCache removeAllObjects]; pthread_mutex_unlock(&pfLock); }
/* a Depth 0 reply for path, cut from its folder's Depth 1 reply: the multistatus with only its
 * <d:response>; *missing = 1 when the folder's listing doesn't have it */
static NSData *pfFromParent(NSString *path, const char *body, int *missing) {
  NSString *parent = [path stringByDeletingLastPathComponent], *xml; NSData *d; NSRange r, start, end; unsigned pos = 0;
  *missing = 0;
  if ([path isEqualToString:@"/Nextcloud"] || [parent length] < 10) return nil;
  if (!(d = pfGet(pfKey("1", parent, body)))) return nil;
  xml = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease];
  if (!xml) return nil;
  while ((r = [xml rangeOfString:@"<d:href>" options:0 range:NSMakeRange(pos, [xml length] - pos)]).location != NSNotFound) {
    NSRange he = [xml rangeOfString:@"</d:href>" options:0 range:NSMakeRange(NSMaxRange(r), [xml length] - NSMaxRange(r))];
    if (he.location == NSNotFound) break;
    if ([normPath([[xml substringWithRange:NSMakeRange(NSMaxRange(r), he.location - NSMaxRange(r))] UTF8String]) isEqualToString:path]) {
      start = [xml rangeOfString:@"<d:response>" options:NSBackwardsSearch range:NSMakeRange(0, r.location)];
      end = [xml rangeOfString:@"</d:response>" options:0 range:NSMakeRange(he.location, [xml length] - he.location)];
      if (start.location == NSNotFound || end.location == NSNotFound) return nil;
      { NSRange first = [xml rangeOfString:@"<d:response>"];
        NSString *one = [NSString stringWithFormat:@"%@%@</d:multistatus>\n", [xml substringToIndex:first.location],
                         [xml substringWithRange:NSMakeRange(start.location, NSMaxRange(end) - start.location)]];
        return [one dataUsingEncoding:NSUTF8StringEncoding]; }
    }
    pos = NSMaxRange(he);
  }
  *missing = 1;
  return nil;
}

/* ---- the cache: <key> (bytes), <key>.e (etag), <key>.t (content type) ---- */
static unsigned long long fnv(const char *s) { unsigned long long h = 1469598103934665603ULL; for (; *s; s++) { h ^= (unsigned char)*s; h *= 1099511628211ULL; } return h; }
static char *cachePath(const char *url, const char *ext) {
  char *p = malloc(strlen(cacheDir) + 40);
  sprintf(p, "%s/%016llx%s", cacheDir, fnv(url), ext);
  return p;
}
static char *readSmall(const char *p) {
  FILE *f = fopen(p, "r"); char b[512]; size_t n;
  if (!f) return NULL;
  n = fread(b, 1, sizeof b - 1, f); fclose(f); b[n] = 0;
  return n ? strdup(b) : NULL;
}
static void writeSmall(const char *p, const char *v) { FILE *f = fopen(p, "w"); if (f) { fputs(v ? v : "", f); fclose(f); } }
static void cacheDrop(const char *url) {
  char *a = cachePath(url, ""), *e = cachePath(url, ".e"), *t = cachePath(url, ".t");
  unlink(a); unlink(e); unlink(t); free(a); free(e); free(t);
}
/* oldest first until under the cap */
static void cacheTrim(void) {
  DIR *d = opendir(cacheDir); struct dirent *de; long long total = 0; int n = 0, cap = 0, i;
  struct ent { char name[40]; time_t at; long long size; } *v = NULL;
  if (!d) return;
  while ((de = readdir(d))) {
    char p[1024]; struct stat st;
    if (de->d_name[0] == '.' || strchr(de->d_name, '.') || strlen(de->d_name) >= 40) continue;
    snprintf(p, sizeof p, "%s/%s", cacheDir, de->d_name);
    if (stat(p, &st)) continue;
    if (n == cap) { cap = cap ? cap * 2 : 256; v = realloc(v, cap * sizeof *v); }
    strcpy(v[n].name, de->d_name); v[n].at = st.st_mtime; v[n].size = st.st_size; total += st.st_size; n++;
  }
  closedir(d);
  while (total > cacheMax && n) {
    int o = 0; char p[1024];
    for (i = 1; i < n; i++) if (v[i].at < v[o].at) o = i;
    snprintf(p, sizeof p, "%s/%s", cacheDir, v[o].name); unlink(p);
    snprintf(p, sizeof p, "%s/%s.e", cacheDir, v[o].name); unlink(p);
    snprintf(p, sizeof p, "%s/%s.t", cacheDir, v[o].name); unlink(p);
    total -= v[o].size; v[o] = v[--n];
  }
  free(v);
}
/* a downloaded or uploaded file into the cache (the temp file is moved in) */
static void cachePut(const char *url, const char *tmp, const char *etag, const char *ctype) {
  char *a, *e, *t;
  if (!etag || !*etag) { unlink(tmp); return; }
  pthread_mutex_lock(&cacheLock);
  a = cachePath(url, ""); e = cachePath(url, ".e"); t = cachePath(url, ".t");
  if (!rename(tmp, a)) { writeSmall(e, etag); writeSmall(t, ctype); cacheTrim(); } else unlink(tmp);
  free(a); free(e); free(t);
  pthread_mutex_unlock(&cacheLock);
}

/* ---- headers from the server's reply ---- */
static char *hdrValue(const char *headers, const char *name) {
  const char *p = headers; size_t nl = strlen(name);
  while (p && *p) {
    const char *e = strchr(p, '\n');
    if (!strncasecmp(p, name, nl) && p[nl] == ':') {
      const char *v = p + nl + 1; size_t l; char *o;
      while (*v == ' ') v++;
      l = (e ? (size_t)(e - v) : strlen(v)); while (l && (v[l - 1] == '\r' || v[l - 1] == ' ')) l--;
      o = malloc(l + 1); memcpy(o, v, l); o[l] = 0; return o;
    }
    p = e ? e + 1 : NULL;
  }
  return NULL;
}
/* the reply's headers to pass on (the last response's; minus hop-by-hop and what we set ourselves) */
static char *passHeaders(const char *headers, BOOL head) {
  static const char *drop[] = { "Content-Length", "Transfer-Encoding", "Connection", "Keep-Alive", "Set-Cookie",
    "Content-Encoding", "Strict-Transport-Security", "WWW-Authenticate", "Server", "Date", "Vary",
    "X-Robots-Tag", "X-Frame-Options", "Content-Security-Policy", "Referrer-Policy", "X-XSS-Protection",
    "X-Content-Type-Options", "X-Download-Options", "X-Permitted-Cross-Domain-Policies", "Alt-Svc",
    "CF-RAY", "CF-Cache-Status", "Report-To", "NEL", "Expires", "Pragma", "Cache-Control", NULL };
  NSMutableString *o = [NSMutableString string]; const char *p = headers, *last = headers;
  while (p && *p) { if (!strncmp(p, "HTTP/", 5)) last = p; p = strchr(p, '\n'); if (p) p++; }   /* after 100 Continue etc. */
  for (p = last; p && *p; ) {
    const char *e = strchr(p, '\n'), *c = strchr(p, ':'); size_t l = e ? (size_t)(e - p) : strlen(p); int i, keep = 1;
    char line[4096];
    if (l && p[l - 1] == '\r') l--;
    if (!l || !strncmp(p, "HTTP/", 5) || !c || c > p + l || l >= sizeof line) keep = 0;
    for (i = head ? 1 : 0; keep && drop[i]; i++) if ((size_t)(c - p) == strlen(drop[i]) && !strncasecmp(p, drop[i], c - p)) keep = 0;
    if (keep) {
      memcpy(line, p, l); line[l] = 0;
      if (!strncasecmp(line, "Location:", 9)) { char lm[128], *m; snprintf(lm, sizeof lm, "%s%s", localBase, MOUNT);
        m = replaceAll(line, l, rootURL, lm, NULL); [o appendFormat:@"%s\r\n", m]; free(m); }
      else [o appendFormat:@"%s\r\n", line];
    }
    p = e ? e + 1 : NULL;
  }
  return strdup([o UTF8String]);
}

/* ---- sessions: one per connection ---- */
static dav_session *newSession(void) {
  dav_session *s; dav_err e; NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  memset(&e, 0, sizeof e);
  pthread_mutex_lock(&sessLock);
  s = sessionFor(account, &e);
  if (s && dav_files_set_root(s, rootURL, &e)) { dav_session_free(s); s = NULL; }
  pthread_mutex_unlock(&sessLock);
  [pool release];
  return s;
}

static int authorized(req *q) {
  const char *a = hget(q, "Authorization"); NSString *s; NSRange r;
  if (!password) return 1;
  if (!a || strncasecmp(a, "Basic ", 6)) return 0;
  { /* base64 decode */
    static const char *tbl = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    const char *in = a + 6; char out[512]; int n = 0, bits = 0; unsigned v = 0;
    for (; *in && *in != '=' && n < (int)sizeof out - 1; in++) {
      const char *k = strchr(tbl, *in); if (!k) break;
      v = (v << 6) | (unsigned)(k - tbl); bits += 6;
      if (bits >= 8) { bits -= 8; out[n++] = (char)((v >> bits) & 0xff); }
    }
    out[n] = 0;
    s = [NSString stringWithUTF8String:out];
  }
  if (!s) return 0;
  r = [s rangeOfString:@":"];
  return r.location != NSNotFound && [[s substringFromIndex:r.location + 1] isEqualToString:[NSString stringWithUTF8String:password]];
}

/* ---- one request ---- */
static double msNow(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec * 1000.0 + t.tv_usec / 1000.0; }
/* ---- streaming: a PUT's body from the client as Nextcloud takes it; a GET's body to the client as it comes ---- */
static size_t rd_some(rd *r, char *out, size_t n) {
  size_t k;
  if (r->off < r->n) { k = r->n - r->off; if (k > n) k = n; memcpy(out, r->b + r->off, k); r->off += k; return k; }
  do k = (size_t)read(r->fd, out, n); while ((ssize_t)k < 0 && errno == EINTR);
  return (ssize_t)k > 0 ? k : 0;
}
typedef struct { rd *r; int chunked, crlf, done; long long left; FILE *tee; long long total; } bodysrc;
static size_t bodyIn1(bodysrc *b, char *buf, size_t n);
/* as much as curl asks for (up to the end of the body): the Mac's client sends small chunks,
 * and on a one-CPU Mac many small sends upstream cost more than the wait to gather them */
static size_t bodyIn(void *ctx, char *buf, size_t n) {
  bodysrc *b = ctx; size_t got = 0, k;
  while (got < n && !b->done) {
    k = bodyIn1(b, buf + got, n - got);
    if (k == (size_t)-1) return got ? got : (size_t)-1;
    if (!k) break;
    got += k;
  }
  return got;
}
static size_t bodyIn1(bodysrc *b, char *buf, size_t n) {
  size_t k; char line[128];
  if (b->done) return 0;
  if (b->chunked) {
    while (b->left == 0) {
      if (b->crlf && !rd_line(b->r, line, sizeof line)) return (size_t)-1;
      b->crlf = 0;
      if (!rd_line(b->r, line, sizeof line)) return (size_t)-1;
      b->left = strtoll(line, NULL, 16);
      if (b->left <= 0) { while (rd_line(b->r, line, sizeof line) && *line) ; b->done = 1; return 0; }   /* (trailers) */
    }
  } else if (b->left <= 0) { b->done = 1; return 0; }
  if ((long long)n > b->left) n = (size_t)b->left;
  if (!(k = rd_some(b->r, buf, n))) return (size_t)-1;
  b->left -= k; b->total += k;
  if (b->chunked && !b->left) b->crlf = 1;
  if (!b->chunked && !b->left) b->done = 1;
  if (b->tee && fwrite(buf, 1, k, b->tee) != k) { fclose(b->tee); b->tee = NULL; }
  return k;
}
#define GBUF (256 * 1024)
typedef struct { int fd, chunked, failed; FILE *tee; long status; char *buf; size_t n; } getsink;
/* what's gathered goes to the client (and the cache copy) in one go: on a one-CPU Mac, few big
 * writes cost much less than many small ones */
static int getFlush(getsink *g) {
  if (!g->n) return 0;
  if (g->tee && fwrite(g->buf, 1, g->n, g->tee) != g->n) { fclose(g->tee); g->tee = NULL; }
  if (g->chunked) { char h[24]; snprintf(h, sizeof h, "%lx\r\n", (unsigned long)g->n); if (!wr(g->fd, h, strlen(h))) return g->failed = 1; }
  if (!wr(g->fd, g->buf, g->n) || (g->chunked && !wr(g->fd, "\r\n", 2))) return g->failed = 1;
  g->n = 0;
  return 0;
}
static int getHead(void *ctx, long status, const char *headers) {
  getsink *g = ctx; char *ph = passHeaders(headers, NO), *cl = hdrValue(headers, "Content-Length"), h[256];
  g->status = status; g->chunked = !cl;
  snprintf(h, sizeof h, "HTTP/1.1 %ld %s\r\nServer: NextBridge\r\n", status, reason(status));
  if (!wr(g->fd, h, strlen(h)) || !wr(g->fd, ph, strlen(ph))) g->failed = 1;
  if (!g->failed) { if (cl) snprintf(h, sizeof h, "Content-Length: %s\r\n\r\n", cl); else strcpy(h, "Transfer-Encoding: chunked\r\n\r\n");
                    if (!wr(g->fd, h, strlen(h))) g->failed = 1; }
  free(ph); free(cl);
  return g->failed;
}
static int getOut(void *ctx, const char *p, size_t n) {
  getsink *g = ctx;
  while (n) {
    size_t k = GBUF - g->n; if (k > n) k = n;
    memcpy(g->buf + g->n, p, k); g->n += k; p += k; n -= k;
    if (g->n == GBUF && getFlush(g)) return 1;
  }
  return 0;
}

static int handle(int fd, rd *r, req *q, dav_session **sp) {
  double t0 = msNow(), tsess = 0;
  const char *te = hget(q, "Transfer-Encoding"), *cl = hget(q, "Content-Length"), *ex;
  char *url = NULL, *body = NULL, tmpIn[64] = "", tmpOut[64] = "", *hdrs[MAXH + 4], *ph = NULL;
  size_t blen = 0; FILE *in = NULL; int nh = 0, i, keep = 1, rc, tfd; long long inLen = 0;
  BOOL get = !strcmp(q->method, "GET"), head = !strcmp(q->method, "HEAD"), cached = NO, streamed = NO;
  BOOL putUp = !strcmp(q->method, "PUT") && !macName(q->target) && (url = toServer(q->target)) != NULL;   /* streamed up */
  char *cpath = NULL, *cetag = NULL, *ctype = NULL;
  dav_raw_resp rs; dav_err e; dav_raw_stream st; bodysrc bs; getsink gs;
  memset(&e, 0, sizeof e); memset(&rs, 0, sizeof rs); memset(&st, 0, sizeof st); memset(&bs, 0, sizeof bs); memset(&gs, 0, sizeof gs);
  if ((ex = hget(q, "Connection")) && !strcasecmp(ex, "close")) keep = 0;

  if ((ex = hget(q, "Expect")) && !strcasecmp(ex, "100-continue")) wr(fd, "HTTP/1.1 100 Continue\r\n\r\n", 25);
  if (!putUp) {                       /* other bodies first (always read, so the connection stays in step) */
    if (te && !strcasecmp(te, "chunked")) {
      char line[128];
      strcpy(tmpIn, "/tmp/nbdrive-in-XXXXXX"); tfd = mkstemp(tmpIn); in = tfd >= 0 ? fdopen(tfd, "w+") : NULL;
      if (!in) return 0;
      while (1) {
        unsigned long n; char b[65536];
        if (!rd_line(r, line, sizeof line)) { fclose(in); unlink(tmpIn); return 0; }
        n = strtoul(line, NULL, 16);
        if (!n) { while (rd_line(r, line, sizeof line) && *line) ; break; }
        while (n) { size_t k = n > sizeof b ? sizeof b : n; if (!rd_bytes(r, b, k)) { fclose(in); unlink(tmpIn); return 0; } fwrite(b, 1, k, in); n -= k; inLen += k; }
        rd_line(r, line, sizeof line);
      }
      fflush(in); rewind(in);
      if (inLen <= MEMBODY) { body = malloc((size_t)inLen + 1); blen = fread(body, 1, (size_t)inLen, in); body[blen] = 0; fclose(in); in = NULL; unlink(tmpIn); *tmpIn = 0; }
    } else if (cl && atoll(cl) > 0) {
      long long n = atoll(cl);
      if (n > 64LL << 20) return 0;                                 /* (only PUTs are big) */
      body = malloc((size_t)n + 1); if (!rd_bytes(r, body, (size_t)n)) { free(body); return 0; } blen = (size_t)n; body[blen] = 0;
    }
  }

  if (!authorized(q)) {
    rc = reply(fd, 401, "WWW-Authenticate: Basic realm=\"NextBridge\"\r\n", "", 0, NULL, 0, NO);
    if (putUp) keep = 0;                                         /* (its body wasn't read) */
    goto done;
  }
  if (!strcmp(q->method, "OPTIONS") && !toServer(q->target)) {        /* the server root etc.: ours */
    rc = reply(fd, 200, "DAV: 1, 2\r\nAllow: OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND, PROPPATCH, MKCOL, COPY, MOVE, LOCK, UNLOCK\r\n", "", 0, NULL, 0, NO);
    goto done;
  }
  if (macName(q->target) && strcmp(q->method, "OPTIONS")) {
    rc = handleLocal(fd, q, body, blen, in);
    logline([NSString stringWithFormat:@"drive: %s %s (kept on this Mac)", q->method, q->target]);
    goto done;
  }
  if (!url && !(url = toServer(q->target))) { rc = reply(fd, 404, NULL, "", 0, NULL, 0, head); goto done; }
  if (!strcmp(q->method, "PROPFIND") && !in) {
    const char *dp = hget(q, "Depth") ? hget(q, "Depth") : "infinity"; NSString *np = normPath(q->target); NSData *d = nil; int missing = 0;
    if (!strcmp(dp, "0") || !strcmp(dp, "1")) {
      d = pfGet(pfKey(dp, np, body));
      if (!d && !strcmp(dp, "0")) d = pfFromParent(np, body, &missing);
      if (d || missing) {
        rc = missing ? reply(fd, 404, NULL, "", 0, NULL, 0, NO)
                     : reply(fd, 207, "Content-Type: application/xml; charset=utf-8\r\n", [d bytes], [d length], NULL, 0, NO);
        logline([NSString stringWithFormat:@"drive: PROPFIND %s -> %d (from a listing)  %.0f ms", q->target, missing ? 404 : 207, msNow() - t0]);
        goto done;
      }
    }
  }
  if (!*sp) {
    double a = msNow();
    if (!(*sp = newSession())) { rc = reply(fd, 503, "Retry-After: 30\r\n", "", 0, NULL, 0, head); if (putUp) keep = 0; goto done; }
    tsess = msNow() - a;
  }

  /* the request's headers, mapped */
  for (i = 0; i < q->nh; i++) {
    static const char *drop[] = { "Host", "Authorization", "Content-Length", "Transfer-Encoding", "Expect", "Connection",
      "Keep-Alive", "Accept-Encoding", "X-Expected-Entity-Length", "Cookie", "Proxy-Connection", "TE", NULL };
    int k, skip = 0; char *line;
    for (k = 0; drop[k]; k++) if (!strcasecmp(q->name[i], drop[k])) skip = 1;
    if (skip || nh >= MAXH) continue;
    if (!strcasecmp(q->name[i], "Destination") || !strcasecmp(q->name[i], "If")) {
      char *m = mapLocal(q->val[i]); line = malloc(strlen(q->name[i]) + strlen(m) + 3); sprintf(line, "%s: %s", q->name[i], m); free(m);
    } else { line = malloc(strlen(q->name[i]) + strlen(q->val[i]) + 3); sprintf(line, "%s: %s", q->name[i], q->val[i]); }
    hdrs[nh++] = line;
  }
  /* a cached copy: ask whether it's still current */
  if (get && !hget(q, "Range") && !hget(q, "If-None-Match") && !hget(q, "If-Match") && !hget(q, "If-Modified-Since")) {
    pthread_mutex_lock(&cacheLock);
    cpath = cachePath(url, "");
    { char *ep = cachePath(url, ".e"), *tp = cachePath(url, ".t"); struct stat sb;
      if (!stat(cpath, &sb)) { cetag = readSmall(ep); ctype = readSmall(tp); }
      free(ep); free(tp); }
    pthread_mutex_unlock(&cacheLock);
    if (cetag) { char *l = malloc(strlen(cetag) + 20); sprintf(l, "If-None-Match: %s", cetag); hdrs[nh++] = l; }
  }
  hdrs[nh] = NULL;

  pthread_mutex_lock(&jarLock);
  if (sharedJar) { char *mine = dav_session_cookies(*sp); if (!mine) dav_session_set_session_cookies(*sp, sharedJar); free(mine); }
  pthread_mutex_unlock(&jarLock);
  if (putUp) {                       /* up as it comes in; a copy for the cache on the side */
    const char *xel = hget(q, "X-Expected-Entity-Length");
    bs.r = r; bs.chunked = te && !strcasecmp(te, "chunked"); bs.left = bs.chunked ? 0 : (cl ? atoll(cl) : 0);
    strcpy(tmpIn, "/tmp/nbdrive-in-XXXXXX"); tfd = mkstemp(tmpIn); bs.tee = tfd >= 0 ? fdopen(tfd, "w") : NULL;
    if (!bs.tee) *tmpIn = 0; else setvbuf(bs.tee, NULL, _IOFBF, GBUF);
    st.in_fn = bodyIn; st.ctx = &bs;
    st.in_len = bs.chunked ? (xel && atoll(xel) >= 0 ? atoll(xel) : -1) : bs.left;
    rc = dav_raw_streamed(*sp, "PUT", url, (const char *const *)hdrs, NULL, 0, &st, &rs, &e);
    if (!bs.done) keep = 0;                                      /* the rest of its body is still on the line */
    if (bs.tee) { fclose(bs.tee); bs.tee = NULL; } else if (*tmpIn) { unlink(tmpIn); *tmpIn = 0; }
    if (!rc && bs.total != (st.in_len >= 0 ? st.in_len : bs.total)) rs.status = 400;
  } else if (get) {                  /* down as it comes; a copy for the cache on the side */
    strcpy(tmpOut, "/tmp/nbdrive-out-XXXXXX"); tfd = mkstemp(tmpOut); gs.tee = tfd >= 0 ? fdopen(tfd, "w") : NULL;
    if (gs.tee) setvbuf(gs.tee, NULL, _IOFBF, GBUF);
    if (!gs.tee) *tmpOut = 0;
    gs.fd = fd; gs.buf = malloc(GBUF);
    st.head_fn = getHead; st.out_fn = getOut; st.ctx = &gs;
    rc = dav_raw_streamed(*sp, "GET", url, (const char *const *)hdrs, NULL, 0, &st, &rs, &e);
    if (!rc && st.headed) getFlush(&gs);
    free(gs.buf); gs.buf = NULL;
    if (gs.tee) { fclose(gs.tee); gs.tee = NULL; }
    if (st.headed) {                 /* the client has the headers: finish or drop the connection */
      streamed = YES;
      if (rc || gs.failed) keep = 0;
      else if (gs.chunked && !wr(fd, "0\r\n\r\n", 5)) keep = 0;
      if (!rc && !gs.failed && rs.status == 200 && *tmpOut) {
        char *etag = hdrValue(rs.headers, "ETag"), *ct = hdrValue(rs.headers, "Content-Type");
        cachePut(url, tmpOut, etag, ct); *tmpOut = 0;
        free(etag); free(ct);
      }
      rc = keep;
      logline([NSString stringWithFormat:@"drive: GET %s -> %ld (streamed)  %.0f ms%@", q->target, gs.status, msNow() - t0,
               tsess > 0 ? [NSString stringWithFormat:@" (new session %.0f ms)", tsess] : @""]);
      goto done;
    }
  } else rc = dav_raw(*sp, q->method, url, (const char *const *)hdrs, in, in ? inLen : 0, body, blen, NULL, &rs, &e);
  if (!rc) {
    char *mine = dav_session_cookies(*sp);
    pthread_mutex_lock(&jarLock);
    if (mine && (!sharedJar || strcmp(mine, sharedJar))) { free(sharedJar); sharedJar = mine; mine = NULL; }
    pthread_mutex_unlock(&jarLock);
    free(mine);
  }
  if (rc == DAV_ENET) {        /* a fresh connection next time (left home, or the server went away) */
    dav_session_free(*sp); *sp = NULL;
  }
  if (rc) { rc = reply(fd, 502, NULL, "", 0, NULL, 0, head); goto done; }

  if (get && cetag && rs.status == 304) {                     /* still current: the cached copy */
    FILE *f = fopen(cpath, "r"); struct stat sb;
    if (f && !fstat(fileno(f), &sb)) {
      char h[1024]; struct timeval tv[2];
      snprintf(h, sizeof h, "ETag: %s\r\nContent-Type: %s\r\nAccept-Ranges: bytes\r\n", cetag, ctype && *ctype ? ctype : "application/octet-stream");
      gettimeofday(&tv[0], NULL); tv[1] = tv[0]; utimes(cpath, tv);          /* (recently used) */
      rc = reply(fd, 200, h, NULL, 0, f, sb.st_size, NO); fclose(f); cached = YES;
    } else { if (f) fclose(f); rc = reply(fd, 502, NULL, "", 0, NULL, 0, NO); }
    goto done;
  }
  ph = passHeaders(rs.headers, head);
  {
    char *b = rs.body; size_t bl = rs.blen;
    if (bl && (rs.status == 207 || strstr(rs.headers, "xml"))) b = replaceAll(rs.body, rs.blen, rootPath, MOUNT, &bl);   /* hrefs */
    if (!strcmp(q->method, "PROPFIND") && rs.status == 207 && !in) {
      const char *dp = hget(q, "Depth") ? hget(q, "Depth") : "infinity";
      if (!strcmp(dp, "0") || !strcmp(dp, "1")) pfPut(pfKey(dp, normPath(q->target), body), b, bl);
    }
    rc = reply(fd, rs.status, ph, b, bl, NULL, 0, head);
    if (b != rs.body) free(b);
  }
  localFollow(q, rs.status);
  if (rs.status >= 200 && rs.status < 300 && strcmp(q->method, "PROPFIND") && strcmp(q->method, "GET") && strcmp(q->method, "HEAD") &&
      strcmp(q->method, "OPTIONS") && strcmp(q->method, "LOCK") && strcmp(q->method, "UNLOCK")) pfClear();   /* something changed */
  /* an upload: the cache gets it; anything else that changes a path: drop it */
  if (rs.status >= 200 && rs.status < 300) {
    if (putUp && *tmpIn && bs.done) {
      char *etag = hdrValue(rs.headers, "ETag");
      cachePut(url, tmpIn, etag, hget(q, "Content-Type")); *tmpIn = 0;
      free(etag);
    } else if (!strcmp(q->method, "PUT") || !strcmp(q->method, "DELETE") || !strcmp(q->method, "MOVE")) {
      pthread_mutex_lock(&cacheLock); cacheDrop(url); pthread_mutex_unlock(&cacheLock);
    }
  }
  logline([NSString stringWithFormat:@"drive: %s %s -> %ld%s  %.0f ms%@", q->method, q->target, rs.status, putUp ? " (streamed)" : "",
            msNow() - t0, tsess > 0 ? [NSString stringWithFormat:@" (new session %.0f ms)", tsess] : @""]);
done:
  if (cached) logline([NSString stringWithFormat:@"drive: %s %s -> 200 (cached)  %.0f ms%@", q->method, q->target, msNow() - t0,
                        tsess > 0 ? [NSString stringWithFormat:@" (new session %.0f ms)", tsess] : @""]);
  (void)streamed;
  for (i = 0; i < nh; i++) free(hdrs[i]);
  if (in) fclose(in);
  if (*tmpIn) unlink(tmpIn);
  if (*tmpOut) unlink(tmpOut);
  free(url); free(body); free(ph); free(cpath); free(cetag); free(ctype);
  dav_raw_free(&rs);
  return rc && keep;
}

/* the app went away (this process was handed to launchd): take the disk off, then stop */
static int servePort;
static void *watchdog(void *x) {
  (void)x;
  while (1) {
    sleep(2);
    if (getppid() == 1) {
      struct statfs *m; int n = getmntinfo(&m, MNT_NOWAIT), i; char want[64];
      snprintf(want, sizeof want, "http://127.0.0.1:%d/", servePort);
      for (i = 0; i < n; i++) if (!strncmp(m[i].f_mntfromname, want, strlen(want))) unmount(m[i].f_mntonname, MNT_FORCE);
      _exit(0);
    }
  }
  return NULL;
}

@interface NBDriveConn : NSObject
+ (void)serve:(NSNumber *)fd;
@end
@implementation NBDriveConn
+ (void)serve:(NSNumber *)n {
  int fd = [n intValue], one = 1; dav_session *s = NULL; rd *r = calloc(1, sizeof *r); req *q = malloc(sizeof *q);
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  { int big = 512 * 1024; setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &big, sizeof big); setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &big, sizeof big); }
  r->fd = fd;
  while (1) {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init]; int k = read_req(r, q), go;
    if (k <= 0) { if (k < 0) reply(fd, 400, NULL, "", 0, NULL, 0, NO); [pool release]; break; }
    go = handle(fd, r, q, &s);
    [pool release];
    if (!go) break;
  }
  if (s) dav_session_free(s);
  close(fd); free(r); free(q);
}
@end

/*   drive serve [port [cacheMB]]   serves until killed (or its parent goes away); prints
 *   "READY <port> <password>" (-p: a machine line) */
int cmdDrive(const char *sub, const char *arg, const char *mb) {
  int ls, one = 1, port = arg ? atoi(arg) : 0; pthread_t wd; struct sockaddr_in a; socklen_t al = sizeof a; dav_session *s; dav_err e;
  NSString *cd; const char *noauth = getenv("NEXTBRIDGE_DRIVE_NOAUTH"), *cm = getenv("NEXTBRIDGE_DRIVE_CACHE_MB");
  memset(&e, 0, sizeof e);
  if (!sub || strcmp(sub, "serve")) { fail("ERROR", @"usage: drive serve [port]"); return 2; }
  signal(SIGPIPE, SIG_IGN);
  account = [loadAccount() retain];
  if (!(s = sessionFor(account, &e)) || filesReady(s, account, &e)) { fail("ERROR", friendly(&e)); if (s) dav_session_free(s); return 1; }
  rootURL = strdup(dav_files_root(s));
  { const char *p = strchr(rootURL + 8, '/'); rootPath = strdup(p ? p : "/"); }
  dav_session_free(s);                                     /* (curl, TLS and the route are set up now) */
  cd = [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/NextBridge/Drive"] retain];
  if (getenv("NEXTBRIDGE_SUPPORT_DIR")) cd = [[[NSString stringWithUTF8String:getenv("NEXTBRIDGE_SUPPORT_DIR")] stringByAppendingPathComponent:@"DriveCache"] retain];
  [[NSFileManager defaultManager] createDirectoryAtPath:[cd stringByDeletingLastPathComponent] attributes:nil];
  [[NSFileManager defaultManager] createDirectoryAtPath:cd attributes:[NSDictionary dictionaryWithObject:[NSNumber numberWithInt:0700] forKey:NSFilePosixPermissions]];
  cacheDir = strdup([cd fileSystemRepresentation]);
  { NSString *ld = [supportDir() stringByAppendingPathComponent:@"DriveLocal"];
    [[NSFileManager defaultManager] createDirectoryAtPath:ld attributes:nil];
    localDir = strdup([ld fileSystemRepresentation]); }
  if (cm && atoll(cm) > 0) cacheMax = atoll(cm) << 20;
  if (mb && atoll(mb) > 0) cacheMax = atoll(mb) << 20;
  if (!noauth || strcmp(noauth, "1")) {
    unsigned char b[18]; int f = open("/dev/urandom", O_RDONLY), i; char pw[40];
    if (f < 0 || read(f, b, sizeof b) != sizeof b) { fail("ERROR", @"no randomness"); return 1; }
    close(f);
    for (i = 0; i < 18; i++) snprintf(pw + i * 2, 3, "%02x", b[i]);
    password = strdup(pw);
  }
  if ((ls = socket(AF_INET, SOCK_STREAM, 0)) < 0) { fail("ERROR", @"socket"); return 1; }
  setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  memset(&a, 0, sizeof a); a.sin_family = AF_INET; a.sin_port = htons((unsigned short)port); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (bind(ls, (struct sockaddr *)&a, sizeof a) || listen(ls, 16) || getsockname(ls, (struct sockaddr *)&a, &al)) {
    fail("ERROR", [NSString stringWithFormat:@"Couldn't open the drive's port (%s).", strerror(errno)]); return 1;
  }
  port = ntohs(a.sin_port);
  snprintf(localBase, sizeof localBase, "http://127.0.0.1:%d", port);
  servePort = port;
  pthread_create(&wd, NULL, watchdog, NULL); pthread_detach(wd);
  logline([NSString stringWithFormat:@"drive: serving %@ on port %d", [account objectForKey:@"server"], port]);
  machine("READY", [NSString stringWithFormat:@"%d %s", port, password ? password : "-"]);
  say("READY %d %s\n", port, password ? password : "-");
  while (1) {
    NSAutoreleasePool *pool; int c = accept(ls, NULL, NULL);
    if (c < 0) { if (errno == EINTR) continue; break; }
    pool = [[NSAutoreleasePool alloc] init];
    [NSThread detachNewThreadSelector:@selector(serve:) toTarget:[NBDriveConn class] withObject:[NSNumber numberWithInt:c]];
    [pool release];
  }
  return 0;
}
