/* ncfiles: the libppcdav files layer from the command line (board e56, NextBridge slice 0).
 *   ncfiles -c account.conf [-v] [-P] [options] command ...
 *     ls [path]              one level: type, size, modified, fileid, etag, name
 *     walk [path]            the whole tree below path: counts and time (-l: every entry)
 *     get path local         download (-r etag: resume an interrupted download into local)
 *     put local path         upload (-z MB: chunk size, 0 = never; -i id: resumable upload id;
 *                            -m etag: only over this version, "" = only if new)
 *     mkdir path | mkdirs path | rm path | mv from to | cp from to   (-f: overwrite)
 *     share path             public link (-p password, -e YYYY-MM-DD, -n: always a new one)
 *     unshare id | quota
 * account.conf: url= user= password= (mode 600, never in a repo). */
#include "ppcdav.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/time.h>

static char url[512], user[256], pass[256];
static int listall;
static long nfiles, ndirs; static long long nbytes;

static void readconf(const char *f) {
  char l[700]; FILE *fp = fopen(f, "r");
  if (!fp) { perror(f); exit(2); }
  while (fgets(l, sizeof l, fp)) {
    char *v = strchr(l, '='); size_t n;
    if (!v) continue; *v++ = 0; n = strlen(v); while (n && (v[n-1] == '\n' || v[n-1] == '\r')) v[--n] = 0;
    if (!strcmp(l, "url")) snprintf(url, sizeof url, "%s", v);
    else if (!strcmp(l, "user")) snprintf(user, sizeof user, "%s", v);
    else if (!strcmp(l, "password")) snprintf(pass, sizeof pass, "%s", v);
  }
  fclose(fp);
}
static void logline(void *ctx, const char *l) { (void)ctx; fprintf(stderr, "  %s\n", l); }
static double now(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec + t.tv_usec / 1e6; }
static int progress(void *ctx, long long done, long long total) {
  static double last; double t = now(); (void)ctx;
  if (t - last >= 1 || done == total) { last = t; fprintf(stderr, "  %lld / %lld bytes\n", done, total); }
  return 0;
}
static void show(const dav_entry *e) {
  char tb[32]; time_t t = e->mtime; struct tm tm;
  gmtime_r(&t, &tm); strftime(tb, sizeof tb, "%Y-%m-%d %H:%M", &tm);
  printf("%s %12lld  %s  %8s  %-24s %s%s\n", e->dir ? "d" : "-", e->size, tb, e->fileid, e->etag, e->path, e->dir ? "/" : "");
}
static int on_walk(void *ctx, const dav_entry *e) {
  (void)ctx;
  if (e->dir) ndirs++; else { nfiles++; nbytes += e->size; }
  if (listall) show(e);
  return 1;
}

int main(int argc, char **argv) {
  const char *conf = NULL, *cmd, *resume = NULL, *upid = NULL, *ifm = NULL, *pw = NULL, *exp = NULL;
  int c, verbose = 0, prog = 0, force = 0, fresh = 0, rc = 0; long long chunk = 0; dav_err e; dav_session *s;
  while ((c = getopt(argc, argv, "c:vPlr:z:i:m:fp:e:n")) != -1) switch (c) {
    case 'c': conf = optarg; break;
    case 'v': verbose = 1; break;
    case 'P': prog = 1; break;
    case 'l': listall = 1; break;
    case 'r': resume = optarg; break;
    case 'z': chunk = atoll(optarg) > 0 ? atoll(optarg) * 1024 * 1024 : -1; break;
    case 'i': upid = optarg; break;
    case 'm': ifm = optarg; break;
    case 'f': force = 1; break;
    case 'p': pw = optarg; break;
    case 'e': exp = optarg; break;
    case 'n': fresh = 1; break;
    default: return 2;
  }
  if (!conf || optind >= argc) { fprintf(stderr, "usage: ncfiles -c account.conf [-v] command ... (see the source)\n"); return 2; }
  cmd = argv[optind++];
  readconf(conf);
  memset(&e, 0, sizeof e);
  s = dav_session_new(url, dav_auth_password_new(user, pass), &e); memset(pass, 0, sizeof pass);
  if (!s) { fprintf(stderr, "session: %s\n", e.msg); return 1; }
  dav_session_set_user_agent(s, "ncfiles/" PPCDAV_VERSION " (libppcdav; PowerPC)");
  if (verbose) dav_session_set_log(s, logline, NULL);
  if ((rc = dav_files_discover(s, &e))) { fprintf(stderr, "discover: %s\n", e.msg); return 1; }
#define ARG(i) (optind + (i) < argc ? argv[optind + (i)] : NULL)
#define NEED(k) do { if (argc - optind < (k)) { fprintf(stderr, "%s: needs %d argument(s)\n", cmd, (k)); return 2; } } while (0)
  if (!strcmp(cmd, "ls")) {
    dav_entry *v; int n, i;
    if (!(rc = dav_files_list(s, ARG(0) ? ARG(0) : "", 1, &v, &n, &e))) { for (i = 0; i < n; i++) show(&v[i]); dav_entries_free(v, n); }
  } else if (!strcmp(cmd, "walk")) {
    double t0 = now();
    rc = dav_files_walk(s, ARG(0) ? ARG(0) : "", on_walk, NULL, &e);
    if (!rc) printf("walk: %ld folders, %ld files, %lld bytes in %.2f s\n", ndirs, nfiles, nbytes, now() - t0);
  } else if (!strcmp(cmd, "get")) {
    char *et = NULL; double t0 = now(); NEED(2);
    if (!(rc = dav_files_get(s, ARG(0), ARG(1), resume, prog ? progress : NULL, NULL, &et, &e)))
      printf("got %s (etag %s) in %.2f s\n", ARG(0), et ? et : "?", now() - t0);
    free(et);
  } else if (!strcmp(cmd, "put")) {
    dav_put_opts o; char *et = NULL, *fid = NULL; double t0 = now(); NEED(2);
    memset(&o, 0, sizeof o);
    o.chunk_size = chunk; o.upload_id = upid; o.if_match = ifm; o.progress = prog ? progress : NULL;
    if (!(rc = dav_files_put(s, ARG(1), ARG(0), &o, &et, &fid, &e)))
      printf("put %s (etag %s, fileid %s) in %.2f s\n", ARG(1), et ? et : "?", fid ? fid : "?", now() - t0);
    free(et); free(fid);
  } else if (!strcmp(cmd, "mkdir")) { NEED(1); rc = dav_files_mkdir(s, ARG(0), &e); }
  else if (!strcmp(cmd, "mkdirs")) { NEED(1); rc = dav_files_mkdirs(s, ARG(0), &e); }
  else if (!strcmp(cmd, "rm")) { NEED(1); rc = dav_files_delete(s, ARG(0), ifm, &e); }
  else if (!strcmp(cmd, "mv")) { NEED(2); rc = dav_files_move(s, ARG(0), ARG(1), force, ifm, &e); }
  else if (!strcmp(cmd, "cp")) { NEED(2); rc = dav_files_copy(s, ARG(0), ARG(1), force, &e); }
  else if (!strcmp(cmd, "share")) {
    dav_share sh; NEED(1);
    if (!(rc = dav_share_link(s, ARG(0), pw, exp, !fresh, &sh, &e))) { printf("%s\n(id %s, expires %s)\n", sh.url, sh.id, *sh.expires ? sh.expires : "never"); dav_share_free(&sh); }
  } else if (!strcmp(cmd, "unshare")) { NEED(1); rc = dav_share_delete(s, ARG(0), &e); }
  else if (!strcmp(cmd, "quota")) {
    long long u, a;
    if (!(rc = dav_files_quota(s, &u, &a, &e))) printf("used %lld bytes, available %lld%s\n", u, a, a < 0 ? " (unlimited)" : "");
  } else { fprintf(stderr, "unknown command %s\n", cmd); return 2; }
  if (rc) fprintf(stderr, "%s: %s (%s)\n", cmd, e.msg, dav_strerror(rc));
  dav_session_free(s);
  return rc ? 1 : 0;
}
