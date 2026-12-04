/* filestest: the files layer against a real Nextcloud, inside a temporary folder only.
 *   filestest -c account.conf [-b MB]
 * Makes "ppcdav-files-test-<pid>", runs listings, uploads (plain and chunked, resumed),
 * downloads (resumed), conditional writes, moves, copies, deletes, folder etags, a walk and
 * share links, then deletes the folder. Refuses any account but the test account "claude".
 * -b: size of the big (chunked) file in MB, default 12. */
#include "ppcdav.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>

static char url[512], user[256], pass[256], tmpdir[256];
static int fails, checks;
static dav_err e;
#define CHECK(c, what) do { checks++; if (!(c)) { fails++; printf("  FAIL %s (line %d)%s%s\n", what, __LINE__, e.msg[0] ? ": " : "", e.msg); } else printf("  ok   %s\n", what); e.msg[0] = 0; } while (0)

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
static char *lpath(const char *name) { static char b[4][512]; static int k; k = (k + 1) & 3; snprintf(b[k], sizeof b[k], "%s/%s", tmpdir, name); return b[k]; }
static void mkfile(const char *p, long long n, unsigned seed) {
  FILE *f = fopen(p, "wb"); long long i; unsigned x = seed;
  for (i = 0; i < n; i++) { x = x * 1103515245u + 12345u; fputc((int)(x >> 16) & 255, f); }
  fclose(f);
}
static int same(const char *a, const char *b) {
  FILE *fa = fopen(a, "rb"), *fb = fopen(b, "rb"); int ca, cb, eq = fa && fb;
  while (eq) { ca = getc(fa); cb = getc(fb); if (ca != cb) eq = 0; if (ca == EOF) break; }
  if (fa) fclose(fa); if (fb) fclose(fb);
  return eq;
}
static long long fsize(const char *p) { struct stat st; return stat(p, &st) ? -1 : (long long)st.st_size; }
static int find(dav_session *s, const char *path, dav_entry *out) {
  dav_entry *v; int n; dav_err e2;
  if (dav_files_list(s, path, 0, &v, &n, &e2) || n < 1) return 0;
  *out = v[0]; free(v);     /* (the strings now belong to out) */
  return 1;
}
static void efree(dav_entry *x) { free(x->path); free(x->href); free(x->etag); free(x->fileid); free(x->perms); free(x->ctype); memset(x, 0, sizeof *x); }
static int cancel_after(void *ctx, long long done, long long total) { (void)total; return done >= *(long long *)ctx; }
static long walked;
static const char *skipdir;
static int on_walk(void *ctx, const dav_entry *x) { (void)ctx; walked++; return skipdir && !strcmp(x->path, skipdir) ? 0 : 1; }

int main(int argc, char **argv) {
  const char *conf = NULL; int c; long long big = 12; dav_session *s;
  char T[128], p[600], q[600], *et = NULL, *et2 = NULL, *fid = NULL; dav_entry a, b; dav_put_opts o;
  while ((c = getopt(argc, argv, "c:b:")) != -1) { if (c == 'c') conf = optarg; else if (c == 'b') big = atoll(optarg); }
  if (!conf) { fprintf(stderr, "usage: filestest -c account.conf [-b MB]\n"); return 2; }
  readconf(conf);
  if (strcmp(user, "claude")) { fprintf(stderr, "filestest runs only on the test account \"claude\"\n"); return 2; }
  memset(&e, 0, sizeof e);
  snprintf(tmpdir, sizeof tmpdir, "/tmp/filestest-%d", (int)getpid()); mkdir(tmpdir, 0700);
  s = dav_session_new(url, dav_auth_password_new(user, pass), &e); memset(pass, 0, sizeof pass);
  if (!s) { printf("FAIL session: %s\n", e.msg); return 1; }
  printf("filestest [%s]\n", PPC_SLICE);
  CHECK(dav_files_discover(s, &e) == 0 && dav_files_root(s), "discover the files folder");
  if (fails) return 1;
  snprintf(T, sizeof T, "ppcdav-files-test-%d", (int)getpid());

  /* folders */
  CHECK(dav_files_mkdir(s, T, &e) == 0, "mkdir the test folder");
  if (fails) return 1;
  CHECK(dav_files_mkdir(s, T, &e) == DAV_ECONFLICT, "mkdir again -> already there");
  snprintf(p, sizeof p, "%s/no/such/parent", T);
  CHECK(dav_files_mkdir(s, p, &e) == DAV_ENOTFOUND, "mkdir without its parent -> not found");
  snprintf(p, sizeof p, "%s/a/b/c", T);
  CHECK(dav_files_mkdirs(s, p, &e) == 0 && dav_files_mkdirs(s, p, &e) == 0, "mkdirs a/b/c, twice");
  snprintf(p, sizeof p, "%s/side", T);
  CHECK(dav_files_mkdir(s, p, &e) == 0, "mkdir side");

  /* a small file with a hard name */
  mkfile(lpath("small"), 3000, 1);
  memset(&o, 0, sizeof o); o.mtime = 1700000000; o.if_match = "";
  snprintf(p, sizeof p, "%s/Caf\xC3\xA9 #%%?&+ \xE2\x80\x94 x.txt", T);
  CHECK(dav_files_put(s, p, lpath("small"), &o, &et, &fid, &e) == 0 && et && *et && fid && *fid, "put a new file (hard name, mtime kept)");
  CHECK(find(s, p, &a) && !a.dir && a.size == 3000 && a.mtime == 1700000000 && !strcmp(a.etag, et ? et : "") && !strcmp(a.fileid, fid ? fid : ""),
        "listing: size, mtime, etag and fileid match the upload");
  CHECK(dav_files_get(s, p, lpath("small.back"), NULL, NULL, NULL, &et2, &e) == 0 && same(lpath("small"), lpath("small.back")) && et2 && !strcmp(et2, et),
        "get it back: same bytes, same etag");
  free(et2); et2 = NULL;
  CHECK(dav_files_put(s, p, lpath("small"), &o, NULL, NULL, &e) == DAV_ECONFLICT, "put \"only if new\" over it -> conflict");
  mkfile(lpath("small2"), 2000, 2);
  o.if_match = "\"stale-etag\""; o.mtime = 0;
  CHECK(dav_files_put(s, p, lpath("small2"), &o, NULL, NULL, &e) == DAV_ECONFLICT, "put over a stale etag -> conflict");
  o.if_match = et;
  CHECK(dav_files_put(s, p, lpath("small2"), &o, &et2, NULL, &e) == 0 && et2 && strcmp(et2, et), "put over the right etag -> new etag");
  { dav_entry x; CHECK(find(s, p, &x) && x.size == 2000 && !strcmp(x.fileid, a.fileid), "replaced in place: same fileid, new size"); efree(&x); }

  /* empty file */
  mkfile(lpath("empty"), 0, 0);
  snprintf(q, sizeof q, "%s/empty", T);
  CHECK(dav_files_put(s, q, lpath("empty"), NULL, NULL, NULL, &e) == 0, "put an empty file");
  mkfile(lpath("empty.back"), 50, 3);    /* something in the way: must end up empty */
  CHECK(dav_files_get(s, q, lpath("empty.back"), NULL, NULL, NULL, NULL, &e) == 0 && fsize(lpath("empty.back")) == 0, "get an empty file (replaces a local file)");

  /* resumed download */
  { FILE *f; char buf[1000]; FILE *src = fopen(lpath("small2"), "rb");
    size_t got = fread(buf, 1, sizeof buf, src); fclose(src);
    f = fopen(lpath("part"), "wb"); fwrite(buf, 1, got, f); fclose(f);
    CHECK(dav_files_get(s, p, lpath("part"), et2, NULL, NULL, NULL, &e) == 0 && same(lpath("small2"), lpath("part")), "resumed download: the rest after 1000 bytes");
    f = fopen(lpath("part"), "wb"); fwrite("XXXXXXXXXX", 1, 10, f); fclose(f);
    CHECK(dav_files_get(s, p, lpath("part"), "\"old-etag\"", NULL, NULL, NULL, &e) == 0 && same(lpath("small2"), lpath("part")), "resume with an old etag: the whole file again");
  }

  /* big file: chunked, interrupted, resumed */
  { long long stop = 6LL * 1024 * 1024; char *bfid = NULL, *bet = NULL; long long n = big * 1024 * 1024 + 12345;
    mkfile(lpath("big"), n, 7);
    snprintf(q, sizeof q, "%s/a/b/c/big.bin", T);
    memset(&o, 0, sizeof o); o.chunk_size = 5 * 1024 * 1024; o.upload_id = "filestest-resume"; o.mtime = 1600000000;
    o.progress = cancel_after; o.pctx = &stop;
    dav_files_put_abort(s, "filestest-resume", NULL);
    CHECK(dav_files_put(s, q, lpath("big"), &o, NULL, NULL, &e) == DAV_ECANCELED, "chunked upload, stopped after ~6 MB");
    o.progress = NULL;
    CHECK(dav_files_put(s, q, lpath("big"), &o, &bet, &bfid, &e) == 0 && bet && bfid && *bfid, "the same upload id resumes and finishes");
    { dav_entry x; CHECK(find(s, q, &x) && x.size == n && x.mtime == 1600000000 && !strcmp(x.fileid, bfid ? bfid : ""), "chunked file: size, mtime, fileid"); efree(&x); }
    CHECK(dav_files_get(s, q, lpath("big.back"), NULL, NULL, NULL, NULL, &e) == 0 && same(lpath("big"), lpath("big.back")), "download it: same bytes");
    memset(&o, 0, sizeof o); o.chunk_size = 5 * 1024 * 1024; o.if_match = "\"stale-etag\"";
    CHECK(dav_files_put(s, q, lpath("big"), &o, NULL, NULL, &e) == DAV_ECONFLICT, "chunked put over a stale etag -> conflict");
    o.if_match = "";
    CHECK(dav_files_put(s, q, lpath("big"), &o, NULL, NULL, &e) == DAV_ECONFLICT, "chunked put \"only if new\" over it -> conflict");
    { char *bet2 = NULL; o.if_match = bet;
      CHECK(dav_files_put(s, q, lpath("big"), &o, &bet2, NULL, &e) == 0 && bet2 && strcmp(bet2, bet ? bet : ""), "chunked put over the right etag -> new etag");
      free(bet2); }
    snprintf(p, sizeof p, "%s/a/b/c/big-new.bin", T);
    o.if_match = "";
    CHECK(dav_files_put(s, p, lpath("big"), &o, NULL, NULL, &e) == 0, "chunked put \"only if new\" to a new name -> ok");
    CHECK(dav_files_delete(s, p, NULL, &e) == 0, "(remove it again)");
    free(bet); free(bfid);
  }

  /* folder etags: a change deep down changes every folder above it, not the side folder */
  { dav_entry top0, side0, top1, side1; snprintf(q, sizeof q, "%s/side", T);
    CHECK(find(s, T, &top0) && find(s, q, &side0), "folder etags read");
    snprintf(p, sizeof p, "%s/a/b/c/new.txt", T);
    CHECK(dav_files_put(s, p, lpath("small"), NULL, NULL, NULL, &e) == 0, "put a file three folders down");
    CHECK(find(s, T, &top1) && find(s, q, &side1) && strcmp(top0.etag, top1.etag) && !strcmp(side0.etag, side1.etag),
          "the top folder's etag changed; the side folder's didn't");
    efree(&top0); efree(&side0); efree(&top1); efree(&side1);
  }

  /* walk */
  walked = 0; skipdir = NULL;
  CHECK(dav_files_walk(s, T, on_walk, NULL, &e) == 0 && walked == 8, "walk: 8 entries below the test folder");
  { char sk[200]; snprintf(sk, sizeof sk, "%s/a", T); walked = 0; skipdir = sk;
    CHECK(dav_files_walk(s, T, on_walk, NULL, &e) == 0 && walked == 4, "walk skipping folder a: 4 entries"); skipdir = NULL; }

  /* move, copy, delete */
  snprintf(p, sizeof p, "%s/Caf\xC3\xA9 #%%?&+ \xE2\x80\x94 x.txt", T);
  snprintf(q, sizeof q, "%s/side/renamed \xC3\xA9.txt", T);
  CHECK(dav_files_move(s, p, q, 0, NULL, &e) == 0, "move + rename into another folder");
  { dav_entry x; CHECK(find(s, q, &x) && !strcmp(x.fileid, a.fileid), "moved file keeps its fileid"); efree(&x); }
  CHECK(!find(s, p, &b), "old name gone");
  snprintf(p, sizeof p, "%s/empty", T);
  CHECK(dav_files_copy(s, q, p, 0, &e) == DAV_ECONFLICT, "copy onto an existing file without overwrite -> conflict");
  CHECK(dav_files_copy(s, q, p, 1, &e) == 0, "copy with overwrite");
  { dav_entry x; CHECK(find(s, p, &x) && x.size == 2000 && strcmp(x.fileid, a.fileid), "copy: same size, its own fileid"); efree(&x); }
  CHECK(dav_files_move(s, p, q, 0, "\"stale\"", &e) == DAV_ECONFLICT, "move with a stale etag -> conflict");
  CHECK(dav_files_delete(s, p, "\"stale\"", &e) == DAV_ECONFLICT, "delete with a stale etag -> conflict");
  CHECK(dav_files_delete(s, p, NULL, &e) == 0 && !find(s, p, &b), "delete");
  CHECK(dav_files_delete(s, p, NULL, &e) == 0, "delete again: already gone is fine");

  /* share links */
  { dav_share sh, sh2;
    CHECK(dav_share_link(s, q, NULL, NULL, 1, &sh, &e) == 0 && strstr(sh.url, "/s/") && *sh.id, "share link");
    CHECK(dav_share_link(s, q, NULL, NULL, 1, &sh2, &e) == 0 && !strcmp(sh.id, sh2.id), "asking again reuses it");
    dav_share_free(&sh2);
    CHECK(dav_share_link(s, q, "ppc-Test-pw-2026!x", "2030-01-31", 1, &sh2, &e) == 0 && strcmp(sh.id, sh2.id) && !strncmp(sh2.expires, "2030-01-31", 10),
          "a second link with password and expiry");
    CHECK(dav_share_delete(s, sh2.id, &e) == 0 && dav_share_delete(s, sh.id, &e) == 0, "delete both links");
    snprintf(p, sizeof p, "%s/no-such-file", T);
    { dav_share x; CHECK(dav_share_link(s, p, NULL, NULL, 1, &x, &e) == DAV_ENOTFOUND, "link to a missing file -> not found"); }
    dav_share_free(&sh); dav_share_free(&sh2);
  }

  { long long u, av; CHECK(dav_files_quota(s, &u, &av, &e) == 0 && u > 0, "quota"); }

  /* the trash: delete a file, find it there, restore it; delete again, then for good */
  { dav_trash_item *tv; int tn, i, found = -1; char tp[600];
    snprintf(tp, sizeof tp, "%s/trash-me-%d.txt", T, (int)getpid());
    dav_files_put(s, tp, lpath("small"), NULL, NULL, NULL, &e);
    CHECK(dav_files_delete(s, tp, NULL, &e) == 0, "delete a file (to the trash)");
    CHECK(dav_trash_list(s, &tv, &tn, &e) == 0, "list the trash");
    for (i = 0; i < tn; i++) if (!strcmp(tv[i].original, tp)) found = i;
    CHECK(found >= 0 && tv[found].deleted > 0 && !tv[found].dir && tv[found].size == 3000, "it's there: where it was, when, its size");
    CHECK(found >= 0 && dav_trash_restore(s, tv[found].href, &e) == 0 && find(s, tp, &b), "restore: back where it was");
    if (found >= 0) efree(&b);
    dav_trash_free(tv, tn);
    dav_files_delete(s, tp, NULL, &e);
    dav_trash_list(s, &tv, &tn, &e); found = -1;
    for (i = 0; i < tn; i++) if (!strcmp(tv[i].original, tp)) found = i;
    CHECK(found >= 0 && dav_trash_delete(s, tv[found].href, &e) == 0, "delete it for good");
    dav_trash_free(tv, tn);
    dav_trash_list(s, &tv, &tn, &e); found = -1;
    for (i = 0; i < tn; i++) if (!strcmp(tv[i].original, tp)) found = i;
    CHECK(found < 0, "and it's gone from the trash");
    dav_trash_free(tv, tn); }

  CHECK(dav_files_delete(s, T, NULL, &e) == 0 && !find(s, T, &b), "delete the test folder");
  efree(&a);
  free(et); free(et2); free(fid);
  { char cmd[300]; snprintf(cmd, sizeof cmd, "rm -rf %s", tmpdir); system(cmd); }
  dav_session_free(s);
  printf("filestest [%s]: %d checks, %d failed\n", PPC_SLICE, checks, fails);
  return fails != 0;
}
