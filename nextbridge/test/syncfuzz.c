/* syncfuzz: NextBridge's data-safety test. Random edits on both sides of a sync pair (this Mac:
 * the files in /tmp; "another device": straight to the server), syncs in between, and some syncs
 * stopped part-way as a crash would. Test account "claude" only, in a temporary server folder.
 *   syncfuzz -c account.conf [-n edits] [-s seed] [-f percent of syncs made to fail]
 *
 * Every file holds a unique token. A token dies when a user replaces or deletes the copy they can
 * see (on that side); syncing never kills one. After the last sync (until clean, no failures):
 *   mismatched  paths or contents that differ between the two sides         must be 0
 *   lost        live tokens found nowhere                                     must be 0
 *   duplicated  tokens found under more than one path                          must be 0
 *   resurrected dead tokens still there (a delete lost to a change on the other side:
 *               the safe outcome, reported, not a failure) */
#include "ppcdav.h"
#include "../engine/sync.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <dirent.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/time.h>

#define MAXTOK 20000
static char url[512], user[256], pass[256], L[512], T[128], S[512], TR[512];
static dav_session *s;
static char alive[MAXTOK]; static int ntok;
static int failAt = -1, failAfter, failCount;

typedef struct { char **v; int n, cap; } list;
static void ladd(list *l, const char *p) { if (l->n == l->cap) { l->cap = l->cap ? l->cap * 2 : 64; l->v = realloc(l->v, l->cap * sizeof *l->v); } l->v[l->n++] = strdup(p); }
static void lclear(list *l) { int i; for (i = 0; i < l->n; i++) free(l->v[i]); l->n = 0; }
static int lfind(list *l, const char *p) { int i; for (i = 0; i < l->n; i++) if (!strcmp(l->v[i], p)) return i; return -1; }
static void ldel(list *l, int i) { free(l->v[i]); l->v[i] = l->v[--l->n]; }
static int under(const char *p, const char *d) { size_t n = strlen(d); return !strncmp(p, d, n) && p[n] == '/'; }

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
static int rnd(int n) { return (int)(random() % n); }
static const char *fnames[] = { "a", "b", "notes", "Caf\xc3\xa9", "\xc3\x9c" "ber", "x y", "data", "Re", "readme", "m\xc3\xbcnchen" };
static const char *dnames[] = { "docs", "Fotos", "\xc3\xbcn\xc3\xaf", "deep", "Projects", "old" };
static int newtok(char *buf, size_t cap) {
  int t = ntok++, pad = rnd(300), i; size_t n;
  alive[t] = 1;
  n = (size_t)snprintf(buf, cap, "tok-%06d\n", t);
  for (i = 0; i < pad && n + 2 < cap; i++) buf[n++] = 'a' + (i % 26);
  buf[n] = 0;
  return t;
}
static int tokof(const char *content) { int t; return content && sscanf(content, "tok-%d", &t) == 1 ? t : -1; }
static void kill_(int t) { if (t >= 0 && t < ntok) alive[t] = 0; }

/* ---- this Mac (the sync's local folder) ---- */
static list lf, ld;
static void lscan_dir(const char *rel) {
  char p[1200]; DIR *d; struct dirent *de;
  snprintf(p, sizeof p, "%s%s%s", L, *rel ? "/" : "", rel);
  if (!(d = opendir(p))) return;
  while ((de = readdir(d))) {
    char r[1200], full[1400]; struct stat st;
    if (de->d_name[0] == '.') continue;                 /* ., .., .nextbridge-* */
    snprintf(r, sizeof r, "%s%s%s", rel, *rel ? "/" : "", de->d_name);
    snprintf(full, sizeof full, "%s/%s", L, r);
    if (lstat(full, &st)) continue;
    { char *key = nb_nfc(r);                             /* NFC: what HFS+ opens just as well */
      if (S_ISDIR(st.st_mode)) { ladd(&ld, key); lscan_dir(r); } else ladd(&lf, key);
      free(key); }
  }
  closedir(d);
}
static void lscan(void) { lclear(&lf); lclear(&ld); lscan_dir(""); }
static char *lfull(const char *rel) { static char b[2][1400]; static int k; k ^= 1; snprintf(b[k], sizeof b[k], "%s%s%s", L, *rel ? "/" : "", rel); return b[k]; }
static int lread_tok(const char *rel) { char b[64] = ""; FILE *f = fopen(lfull(rel), "r"); if (!f) return -1; fgets(b, sizeof b, f); fclose(f); return tokof(b); }
static void lwrite(const char *rel) { char b[400]; FILE *f = fopen(lfull(rel), "w"); newtok(b, sizeof b); fputs(b, f); fclose(f); }
static void lkill_tree(const char *rel) { int i; lscan(); for (i = 0; i < lf.n; i++) if (under(lf.v[i], rel)) kill_(lread_tok(lf.v[i])); }

/* ---- the other device (straight to the server); the tree is cached between syncs ---- */
static list rf, rd;
static char *rp(const char *rel) { static char b[2][1200]; static int k; k ^= 1; snprintf(b[k], sizeof b[k], "%s%s%s", T, *rel ? "/" : "", rel); return b[k]; }
static int on_walk(void *c, const dav_entry *e) {
  size_t n = strlen(T); const char *rel; (void)c;
  if (strncmp(e->path, T, n) || e->path[n] != '/') return 0;
  rel = e->path + n + 1;
  if (e->dir) ladd(&rd, rel); else ladd(&rf, rel);
  return 1;
}
static void rscan(void) { dav_err e; lclear(&rf); lclear(&rd); dav_files_walk(s, T, on_walk, NULL, &e); }
static int rread_tok(const char *rel) {
  char tmp[600], b[64] = ""; FILE *f; dav_err e;
  snprintf(tmp, sizeof tmp, "%s/r.tmp", S);
  if (dav_files_get(s, rp(rel), tmp, NULL, NULL, NULL, NULL, &e)) return -1;
  f = fopen(tmp, "r"); fgets(b, sizeof b, f); fclose(f); unlink(tmp);
  return tokof(b);
}
static int rwrite(const char *rel) {
  char tmp[600], b[400]; FILE *f; dav_err e; int rc;
  snprintf(tmp, sizeof tmp, "%s/w.tmp", S);
  f = fopen(tmp, "w"); newtok(b, sizeof b); fputs(b, f); fclose(f);
  rc = dav_files_put(s, rp(rel), tmp, NULL, NULL, NULL, &e);
  unlink(tmp);
  return rc;
}
static void rkill_tree(const char *rel) { int i; for (i = 0; i < rf.n; i++) if (under(rf.v[i], rel)) kill_(rread_tok(rf.v[i])); }
static void rename_prefix(list *l, const char *from, const char *to) {
  int i;
  for (i = 0; i < l->n; i++) if (!strcmp(l->v[i], from) || under(l->v[i], from)) {
    char b[1400]; snprintf(b, sizeof b, "%s%s", to, l->v[i] + strlen(from)); free(l->v[i]); l->v[i] = strdup(b);
  }
}
static void drop_prefix(list *l, const char *p) { int i; for (i = l->n - 1; i >= 0; i--) if (!strcmp(l->v[i], p) || under(l->v[i], p)) ldel(l, i); }

/* a random folder ("" = the top), and a new name in it */
static const char *pick_dir(list *d) { return d->n && rnd(3) ? d->v[rnd(d->n)] : ""; }
static int depth(const char *p) { int n = *p ? 1 : 0; for (; *p; p++) if (*p == '/') n++; return n; }
static void new_path(char *out, size_t cap, const char *dir, int isdir, list *files, list *dirs) {
  int tries;
  for (tries = 0; tries < 50; tries++) {
    if (isdir) snprintf(out, cap, "%s%s%s %d", dir, *dir ? "/" : "", dnames[rnd(6)], rnd(9));
    else snprintf(out, cap, "%s%s%s %d.txt", dir, *dir ? "/" : "", fnames[rnd(11)], rnd(20));
    if (lfind(files, out) < 0 && lfind(dirs, out) < 0) return;
  }
}

static int edits, syncs, failed, conflicts, moves;
static void local_edit(void) {
  int op = rnd(100); char p[1200];
  lscan();
  if (op < 25 || !lf.n) {                                     /* create */
    const char *d = pick_dir(&ld); struct stat st; new_path(p, sizeof p, d, 0, &lf, &ld);
    if (lstat(lfull(p), &st)) lwrite(p);                     /* (never over an existing file) */
  } else if (op < 50) {                                       /* edit */
    const char *f = lf.v[rnd(lf.n)]; kill_(lread_tok(f)); lwrite(f);
  } else if (op < 62) {                                       /* delete */
    const char *f = lf.v[rnd(lf.n)]; kill_(lread_tok(f)); unlink(lfull(f));
  } else if (op < 74) {                                       /* rename / move a file */
    const char *f = lf.v[rnd(lf.n)], *d = pick_dir(&ld); char from[1200];
    snprintf(from, sizeof from, "%s", f); new_path(p, sizeof p, d, 0, &lf, &ld);
    { char a[1400]; snprintf(a, sizeof a, "%s", lfull(from)); rename(a, lfull(p)); }
  } else if (op < 86) {                                       /* new folder */
    const char *d = pick_dir(&ld);
    if (depth(d) >= 3) d = "";
    new_path(p, sizeof p, d, 1, &lf, &ld); mkdir(lfull(p), 0755);
  } else if (op < 93 && ld.n) {                               /* delete a folder */
    char d[1200], cmd[1500]; snprintf(d, sizeof d, "%s", ld.v[rnd(ld.n)]);
    lkill_tree(d); snprintf(cmd, sizeof cmd, "rm -rf '%s'", lfull(d)); system(cmd);
  } else if (ld.n) {                                          /* rename / move a folder */
    char d[1200], a[1400]; const char *to; snprintf(d, sizeof d, "%s", ld.v[rnd(ld.n)]);
    to = pick_dir(&ld);
    if (!strcmp(to, d) || under(to, d) || depth(to) >= 2) to = "";
    new_path(p, sizeof p, to, 1, &lf, &ld);
    snprintf(a, sizeof a, "%s", lfull(d)); rename(a, lfull(p));
  }
}
static void remote_edit(void) {
  int op = rnd(100); char p[1200]; dav_err e;
  if (op < 25 || !rf.n) {
    const char *d = pick_dir(&rd); new_path(p, sizeof p, d, 0, &rf, &rd);
    if (!rwrite(p)) ladd(&rf, p);
  } else if (op < 50) {
    const char *f = rf.v[rnd(rf.n)]; kill_(rread_tok(f)); rwrite(f);
  } else if (op < 62) {
    int i = rnd(rf.n); kill_(rread_tok(rf.v[i]));
    if (!dav_files_delete(s, rp(rf.v[i]), NULL, &e)) ldel(&rf, i);
  } else if (op < 74) {
    int i = rnd(rf.n); const char *d = pick_dir(&rd); char from[1200];
    snprintf(from, sizeof from, "%s", rf.v[i]); new_path(p, sizeof p, d, 0, &rf, &rd);
    { char a[1300]; snprintf(a, sizeof a, "%s", rp(from)); if (!dav_files_move(s, a, rp(p), 0, NULL, &e)) { free(rf.v[i]); rf.v[i] = strdup(p); } }
  } else if (op < 86) {
    const char *d = pick_dir(&rd);
    if (depth(d) >= 3) d = "";
    new_path(p, sizeof p, d, 1, &rf, &rd);
    if (!dav_files_mkdir(s, rp(p), &e)) ladd(&rd, p);
  } else if (op < 93 && rd.n) {
    char d[1200]; snprintf(d, sizeof d, "%s", rd.v[rnd(rd.n)]);
    rkill_tree(d);
    if (!dav_files_delete(s, rp(d), NULL, &e)) { drop_prefix(&rf, d); drop_prefix(&rd, d); }
  } else if (rd.n) {
    char d[1200], a[1300]; const char *to; snprintf(d, sizeof d, "%s", rd.v[rnd(rd.n)]);
    to = pick_dir(&rd);
    if (!strcmp(to, d) || under(to, d) || depth(to) >= 2) to = "";
    new_path(p, sizeof p, to, 1, &rf, &rd);
    snprintf(a, sizeof a, "%s", rp(d));
    if (!dav_files_move(s, a, rp(p), 0, NULL, &e)) { rename_prefix(&rf, d, p); rename_prefix(&rd, d, p); }
  }
}

static int fault(void *c, int after) { (void)c; if (failAt < 0) return 0; if (after == failAfter && failCount++ >= failAt) return 1; return 0; }
static int sync_(int allowfail, nb_sync_result *r) {
  nb_sync_opts o; dav_err e; int rc;
  memset(&o, 0, sizeof o); memset(&e, 0, sizeof e);
  o.local_root = L; o.remote_root = T; o.state_dir = S; o.trash_dir = TR; o.mac_name = "Fuzz";
  o.allow_deletes = 1; o.fault = fault;
  failCount = 0; failAt = -1;
  if (allowfail) { failAt = rnd(12); failAfter = rnd(2); }
  rc = nb_sync(s, &o, r, &e);
  syncs++;
  if (rc == DAV_ECANCELED) failed++;
  else if (rc) printf("  sync %d: %s\n", syncs, e.msg);
  conflicts += r->conflicts; moves += r->moved_local + r->moved_remote;
  rscan();
  return rc;
}

int main(int argc, char **argv) {
  const char *conf = NULL; int c, n = 1000, failpct = 15, i, k; unsigned seed = (unsigned)time(NULL);
  int lost = 0, dup = 0, mismatched = 0, resurrected = 0, clean = 0; nb_sync_result r;
  static int seen[MAXTOK];
  while ((c = getopt(argc, argv, "c:n:s:f:")) != -1) switch (c) {
    case 'c': conf = optarg; break; case 'n': n = atoi(optarg); break;
    case 's': seed = (unsigned)strtoul(optarg, NULL, 10); break; case 'f': failpct = atoi(optarg); break;
  }
  if (!conf) { fprintf(stderr, "usage: syncfuzz -c account.conf [-n edits] [-s seed] [-f percent]\n"); return 2; }
  readconf(conf);
  if (strcmp(user, "claude")) { fprintf(stderr, "syncfuzz runs only on the test account \"claude\"\n"); return 2; }
  srandom(seed);
  snprintf(T, sizeof T, "ppc-nb-fuzz-%d", (int)getpid());
  snprintf(L, sizeof L, "/tmp/nbfuzz-%d/local", (int)getpid());
  snprintf(S, sizeof S, "/tmp/nbfuzz-%d/state", (int)getpid());
  snprintf(TR, sizeof TR, "/tmp/nbfuzz-%d/trash", (int)getpid());
  { char cmd[700]; snprintf(cmd, sizeof cmd, "mkdir -p '%s' '%s'", L, S); system(cmd); }
  { dav_err e; s = dav_session_new(url, dav_auth_password_new(user, pass), &e); memset(pass, 0, sizeof pass);
    if (!s || dav_files_discover(s, &e) || dav_files_mkdir(s, T, &e)) { printf("FAIL setup: %s\n", e.msg); return 1; } }
  printf("syncfuzz [%s]: %d edits, seed %u, %d%% of syncs made to fail\n", PPC_SLICE, n, seed, failpct); fflush(stdout);

  for (i = 0, k = 5 + rnd(15); i < n; i++) {
    if (rnd(2)) local_edit(); else remote_edit();
    edits++;
    if (--k == 0) { sync_(rnd(100) < failpct, &r); k = 5 + rnd(15); }
    if (edits % 100 == 0) { printf("  %d edits, %d syncs (%d stopped), %d conflicts, %d moves\n", edits, syncs, failed, conflicts, moves); fflush(stdout); }
  }
  for (i = 0; i < 8 && !clean; i++) { int rc = sync_(0, &r); clean = !rc && r.steps == 0 && r.deferred == 0 && r.errors == 0; }
  printf("  final: %s after %d more syncs\n", clean ? "clean" : "NOT CLEAN", i);

  /* compare the two sides */
  lscan(); rscan();
  if (lf.n != rf.n || ld.n != rd.n) { printf("  mismatch: here %d files %d folders, there %d files %d folders\n", lf.n, ld.n, rf.n, rd.n); mismatched++; }
  for (i = 0; i < lf.n; i++) {
    char *key = nb_nfc(lf.v[i]); int j = lfind(&rf, key), lt = lread_tok(lf.v[i]), rt;
    if (j < 0) { printf("  mismatch: %s only here\n", key); mismatched++; free(key); continue; }
    rt = rread_tok(rf.v[j]);
    if (lt != rt) { printf("  mismatch: %s holds %d here, %d there\n", key, lt, rt); mismatched++; }
    if (lt >= 0) seen[lt]++;
    free(key);
  }
  for (i = 0; i < ld.n; i++) { char *key = nb_nfc(ld.v[i]); if (lfind(&rd, key) < 0) { printf("  mismatch: folder %s only here\n", key); mismatched++; } free(key); }
  for (i = 0; i < ntok; i++) {
    if (alive[i] && !seen[i]) { lost++; if (lost <= 10) printf("  lost: tok-%06d\n", i); }
    if (seen[i] > 1) { dup++; if (dup <= 10) printf("  duplicated: tok-%06d (%d times)\n", i, seen[i]); }
    if (!alive[i] && seen[i]) resurrected++;
  }
  printf("syncfuzz [%s]: %d edits, %d syncs (%d stopped part-way), %d conflicts, %d moves; %d files at the end\n",
         PPC_SLICE, edits, syncs, failed, conflicts, moves, lf.n);
  printf("  lost %d, duplicated %d, mismatched %d (resurrected %d: deletes that lost to a change)\n", lost, dup, mismatched, resurrected);
  if (!lost && !dup && !mismatched && clean) {
    dav_err e; char cmd[700];
    dav_files_delete(s, T, NULL, &e);
    snprintf(cmd, sizeof cmd, "rm -rf /tmp/nbfuzz-%d", (int)getpid()); system(cmd);
  } else printf("  (left for a look: %s and server folder %s)\n", L, T);
  dav_session_free(s);
  return lost || dup || mismatched || !clean;
}
