/* filesbench: speed numbers for NextBridge's sync engine (board e56, slice 0).
 *   filesbench -c account.conf mktree NAME      server tree: NAME/dNN/sNN with 16 files each
 *                                                (10 x 6 folders, 960 files) + NAME/flat (1000 files)
 *   filesbench -c account.conf walk NAME [N]    N full walks, then N "changed?" checks (Depth 0)
 *   filesbench localtree DIR FILES              FILES small files, 100 per folder
 *   filesbench scan DIR [N]                     N lstat walks (inode, size, mtime of everything)
 *   filesbench bulkscan DIR [N]                 the same with getdirentriesattr (whole folders per call)
 * The server commands run only on the test account "claude". */
#include "ppcdav.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fts.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/attr.h>
#include <fcntl.h>

static char url[512], user[256], pass[256];
static long nd, nf;
static double now(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec + t.tv_usec / 1e6; }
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
static int on_walk(void *ctx, const dav_entry *e) { (void)ctx; if (e->dir) nd++; else nf++; return 1; }

/* getdirentriesattr (10.4+, HFS+): name, type, inode, mtime and size for many entries per call */
typedef struct {
  u_int32_t len;
  attrreference_t name;
  fsobj_type_t type;
  fsobj_id_t id;
  struct timespec mod;
  off_t size;          /* only for files */
} __attribute__((packed)) bulkent;
static long long bsum;
static int bulkdir(const char *dir) {
  struct attrlist al; char buf[32768]; int fd; unsigned long count, base, state; int done = 0;
  memset(&al, 0, sizeof al);
  al.bitmapcount = ATTR_BIT_MAP_COUNT;
  al.commonattr = ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_OBJID | ATTR_CMN_MODTIME;
  al.fileattr = ATTR_FILE_DATALENGTH;
  if ((fd = open(dir, O_RDONLY, 0)) < 0) return -1;
  nd++;
  while (!done) {
    char *p; unsigned long i;
    count = sizeof buf / 64;
    if (getdirentriesattr(fd, &al, buf, sizeof buf, &count, &base, &state, 0) < 0) { close(fd); return -1; }
    done = count == 0;
    for (p = buf, i = 0; i < count; i++) {
      bulkent *e = (bulkent *)p; char *name = (char *)&e->name + e->name.attr_dataoffset;
      if (e->type == 2 /* VDIR */) {
        char sub[1024]; snprintf(sub, sizeof sub, "%s/%s", dir, name); bulkdir(sub);
      } else if (e->type == 1 /* VREG */) { nf++; bsum += e->id.fid_objno + e->size + e->mod.tv_sec; }
      p += e->len;
    }
  }
  close(fd);
  return 0;
}
static int die(const char *what, dav_err *e) { fprintf(stderr, "%s: %s\n", what, e->msg); return 1; }

int main(int argc, char **argv) {
  const char *conf = NULL, *cmd; int c, i, j, k, n = 3; dav_err e; dav_session *s = NULL;
  while ((c = getopt(argc, argv, "c:")) != -1) if (c == 'c') conf = optarg;
  if (optind >= argc) { fprintf(stderr, "usage: see the source\n"); return 2; }
  cmd = argv[optind];
  memset(&e, 0, sizeof e);
  if (!strcmp(cmd, "localtree") && argc - optind >= 3) {
    const char *dir = argv[optind + 1]; long files = atol(argv[optind + 2]); char p[1024]; double t0 = now();
    mkdir(dir, 0755);
    for (i = 0; i < files; i++) {
      FILE *f;
      if (i % 100 == 0) { snprintf(p, sizeof p, "%s/d%04d", dir, i / 100); mkdir(p, 0755); }
      snprintf(p, sizeof p, "%s/d%04d/file %05d.txt", dir, i / 100, i);
      if (!(f = fopen(p, "w"))) { perror(p); return 1; }
      fprintf(f, "file %d\n", i); fclose(f);
    }
    printf("localtree: %ld files in %.1f s\n", files, now() - t0);
    return 0;
  }
  if (!strcmp(cmd, "scan") && argc - optind >= 2) {
    char *paths[2]; if (argc - optind >= 3) n = atoi(argv[optind + 2]);
    paths[0] = argv[optind + 1]; paths[1] = NULL;
    for (k = 0; k < n; k++) {
      FTS *ft; FTSENT *en; double t0 = now(); long long sum = 0; nd = nf = 0;
      if (!(ft = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL))) { perror("fts_open"); return 1; }
      while ((en = fts_read(ft))) {
        if (en->fts_info == FTS_D) nd++;
        else if (en->fts_info == FTS_F) { nf++; sum += en->fts_statp->st_ino + en->fts_statp->st_size + en->fts_statp->st_mtime; }
      }
      fts_close(ft);
      printf("scan %d: %ld folders, %ld files in %.2f s (%lld)\n", k + 1, nd, nf, now() - t0, sum & 1);
    }
    return 0;
  }
  if (!strcmp(cmd, "bulkscan") && argc - optind >= 2) {
    if (argc - optind >= 3) n = atoi(argv[optind + 2]);
    for (k = 0; k < n; k++) {
      double t0 = now(); nd = nf = 0; bsum = 0;
      if (bulkdir(argv[optind + 1])) { perror("getdirentriesattr"); return 1; }
      printf("bulkscan %d: %ld folders, %ld files in %.2f s (%lld)\n", k + 1, nd, nf, now() - t0, bsum & 1);
    }
    return 0;
  }
  if (!conf || argc - optind < 2) { fprintf(stderr, "usage: see the source\n"); return 2; }
  readconf(conf);
  if (strcmp(user, "claude")) { fprintf(stderr, "server commands run only on the test account \"claude\"\n"); return 2; }
  s = dav_session_new(url, dav_auth_password_new(user, pass), &e); memset(pass, 0, sizeof pass);
  if (!s || dav_files_discover(s, &e)) return die("session", &e);
  if (!strcmp(cmd, "mktree")) {
    const char *name = argv[optind + 1]; char p[512], lf[64]; double t0 = now(); long made = 0; FILE *f;
    snprintf(lf, sizeof lf, "/tmp/filesbench-%d", (int)getpid());
    f = fopen(lf, "w"); fputs("bench\n", f); fclose(f);
    if (dav_files_mkdirs(s, name, &e)) return die("mkdirs", &e);
    for (i = 0; i < 10; i++) for (j = 0; j < 6; j++) {
      snprintf(p, sizeof p, "%s/d%02d/s%02d", name, i, j);
      if (dav_files_mkdirs(s, p, &e)) return die("mkdirs", &e);
      for (k = 0; k < 16; k++) {
        snprintf(p, sizeof p, "%s/d%02d/s%02d/f%02d.txt", name, i, j, k);
        if (dav_files_put(s, p, lf, NULL, NULL, NULL, &e)) return die("put", &e);
        made++;
      }
    }
    snprintf(p, sizeof p, "%s/flat", name);
    if (dav_files_mkdirs(s, p, &e)) return die("mkdirs", &e);
    for (k = 0; k < 1000; k++) {
      snprintf(p, sizeof p, "%s/flat/f%04d.txt", name, k);
      if (dav_files_put(s, p, lf, NULL, NULL, NULL, &e)) return die("put", &e);
      made++;
    }
    unlink(lf);
    printf("mktree: %ld files in %.0f s (%.0f ms each)\n", made, now() - t0, (now() - t0) * 1000 / made);
  } else if (!strcmp(cmd, "walk")) {
    const char *name = argv[optind + 1];
    if (argc - optind >= 3) n = atoi(argv[optind + 2]);
    for (k = 0; k < n; k++) {
      double t0 = now(); nd = nf = 0;
      if (dav_files_walk(s, name, on_walk, NULL, &e)) return die("walk", &e);
      printf("walk %d: %ld folders, %ld files in %.2f s\n", k + 1, nd, nf, now() - t0);
    }
    for (k = 0; k < n; k++) {
      dav_entry *v; int m; double t0 = now();
      if (dav_files_list(s, "", 0, &v, &m, &e)) return die("check", &e);
      printf("changed? check %d (root etag): %.3f s\n", k + 1, now() - t0);
      dav_entries_free(v, m);
    }
    { dav_entry *v; int m; char p[512]; double t0 = now(); snprintf(p, sizeof p, "%s/flat", name);
      if (dav_files_list(s, p, 1, &v, &m, &e)) return die("flat", &e);
      printf("one folder of %d entries (Depth 1): %.2f s\n", m - 1, now() - t0);
      dav_entries_free(v, m); }
  } else { fprintf(stderr, "unknown command\n"); return 2; }
  dav_session_free(s);
  return 0;
}
