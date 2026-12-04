/* synctest: NextBridge's folder sync, one situation at a time, against the Nextcloud test account
 * (claude only), in a temporary server folder and /tmp.
 *   synctest -c account.conf */
#include "ppcdav.h"
#include "../engine/sync.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <sys/stat.h>

static char url[512], user[256], pass[256], L[512], T[128], S[512], TR[512];
static int fails, checks, requests, faultAt = -1, faultAfter, faultCount, sendOnly, onDemand;
static const char *excl[] = { "skip", NULL };
static dav_session *s;
static nb_sync_result R;
static dav_err E;
#define CHECK(c, what) do { checks++; if (!(c)) { fails++; printf("  FAIL %s (line %d)\n", what, __LINE__); } else printf("  ok   %s\n", what); fflush(stdout); } while (0)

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
static void count_req(void *c, const char *l) { (void)c; (void)l; requests++; }
static void synclog(void *c, const char *l) { (void)c; printf("         . %s\n", l); }
static int fault(void *c, int after) { (void)c; if (faultAt < 0) return 0; if (after == faultAfter && faultCount++ == faultAt) return 1; return 0; }

static int ondemand_(const char *rel, int action) {
  nb_sync_opts o; int rc;
  memset(&o, 0, sizeof o); memset(&E, 0, sizeof E);
  o.local_root = L; o.remote_root = T; o.state_dir = S; o.trash_dir = TR; o.mac_name = "TestMac"; o.on_demand = 1; o.log = synclog;
  rc = nb_ondemand(s, &o, rel, action, &R, &E);
  if (rc) printf("         (ondemand: %s)\n", E.msg);
  return rc;
}
static int sync_(int allow) {
  nb_sync_opts o; int rc;
  memset(&o, 0, sizeof o); memset(&E, 0, sizeof E);
  o.local_root = L; o.remote_root = T; o.state_dir = S; o.trash_dir = TR; o.mac_name = "TestMac";
  o.allow_deletes = allow; o.log = synclog; o.fault = fault; o.send_only = sendOnly;
  o.on_demand = onDemand; o.exclude = onDemand ? excl : NULL;
  faultCount = 0; requests = 0;
  rc = nb_sync(s, &o, &R, &E);
  if (rc) printf("         (sync: %s)\n", E.msg);
  return rc;
}

/* local side */
static char *lp(const char *rel) { static char b[4][1024]; static int k; k = (k + 1) & 3; snprintf(b[k], sizeof b[k], "%s/%s", L, rel); return b[k]; }
static void lwrite(const char *rel, const char *text) {
  char *p = lp(rel), d[1024], *sl; FILE *f;
  snprintf(d, sizeof d, "%s", p); sl = strrchr(d, '/'); *sl = 0;
  { char cmd[1200]; snprintf(cmd, sizeof cmd, "mkdir -p '%s'", d); system(cmd); }
  f = fopen(p, "w"); fputs(text, f); fclose(f);
}
static char *lread(const char *rel) {
  static char b[4096]; FILE *f = fopen(lp(rel), "r"); size_t n;
  if (!f) return NULL;
  n = fread(b, 1, sizeof b - 1, f); b[n] = 0; fclose(f);
  return b;
}
static int lexists(const char *rel) { struct stat st; return !lstat(lp(rel), &st); }
static unsigned long long lino(const char *rel) { struct stat st; return lstat(lp(rel), &st) ? 0 : (unsigned long long)st.st_ino; }
static void lmv(const char *a, const char *b) { char x[1024]; snprintf(x, sizeof x, "%s", lp(a)); rename(x, lp(b)); }
static void lrm(const char *rel) { char cmd[1200]; snprintf(cmd, sizeof cmd, "rm -rf '%s'", lp(rel)); system(cmd); }

/* remote side (another device) */
static char *rp(const char *rel) { static char b[4][1024]; static int k; k = (k + 1) & 3; snprintf(b[k], sizeof b[k], "%s/%s", T, rel); return b[k]; }
static void rwrite(const char *rel, const char *text) {
  char tmp[600], par[1024], *sl; FILE *f; dav_err e;
  snprintf(tmp, sizeof tmp, "%s.up", S); f = fopen(tmp, "w"); fputs(text, f); fclose(f);
  snprintf(par, sizeof par, "%s", rp(rel)); sl = strrchr(par, '/'); *sl = 0;
  dav_files_mkdirs(s, par, &e);
  if (dav_files_put(s, rp(rel), tmp, NULL, NULL, NULL, &e)) printf("         (rwrite %s: %s)\n", rel, e.msg);
  unlink(tmp);
}
static char *rread(const char *rel) {
  static char b[4096]; char tmp[600]; FILE *f; size_t n; dav_err e;
  snprintf(tmp, sizeof tmp, "%s.down", S);
  if (dav_files_get(s, rp(rel), tmp, NULL, NULL, NULL, NULL, &e)) return NULL;
  f = fopen(tmp, "r"); n = fread(b, 1, sizeof b - 1, f); b[n] = 0; fclose(f); unlink(tmp);
  return b;
}
static int rexists(const char *rel) { dav_entry *v; int n; dav_err e; if (dav_files_list(s, rp(rel), 0, &v, &n, &e)) return 0; dav_entries_free(v, n); return 1; }
static char *rfileid(const char *rel) {
  static char b[64]; dav_entry *v; int n; dav_err e;
  if (dav_files_list(s, rp(rel), 0, &v, &n, &e)) return "";
  snprintf(b, sizeof b, "%s", v[0].fileid); dav_entries_free(v, n); return b;
}
static void rmv(const char *a, const char *b) { char x[1024]; dav_err e; snprintf(x, sizeof x, "%s", rp(a)); dav_files_move(s, x, rp(b), 0, NULL, &e); }
static void rrm(const char *rel) { dav_err e; dav_files_delete(s, rp(rel), NULL, &e); }
static int count_matching(const char *dir, const char *needle) {     /* local files whose name contains needle */
  char cmd[1200]; FILE *p; int n = 0; char line[1024];
  snprintf(cmd, sizeof cmd, "ls '%s'", dir); p = popen(cmd, "r");
  while (fgets(line, sizeof line, p)) if (strstr(line, needle)) n++;
  pclose(p);
  return n;
}
static int rcount_matching(const char *dir, const char *needle) {
  dav_entry *v; int n, i, k = 0; dav_err e;
  if (dav_files_list(s, rp(dir), 1, &v, &n, &e)) return -1;
  for (i = 1; i < n; i++) if (strstr(v[i].path, needle)) k++;
  dav_entries_free(v, n);
  return k;
}

int main(int argc, char **argv) {
  const char *conf = NULL; int c, i; char fid[64], buf[64]; unsigned long long ino;
  while ((c = getopt(argc, argv, "c:")) != -1) if (c == 'c') conf = optarg;
  if (!conf) { fprintf(stderr, "usage: synctest -c account.conf\n"); return 2; }
  readconf(conf);
  if (strcmp(user, "claude")) { fprintf(stderr, "synctest runs only on the test account \"claude\"\n"); return 2; }
  snprintf(T, sizeof T, "ppc-nb-sync-%d", (int)getpid());
  snprintf(L, sizeof L, "/tmp/nbsync-%d/local", (int)getpid());
  snprintf(S, sizeof S, "/tmp/nbsync-%d/state", (int)getpid());
  snprintf(TR, sizeof TR, "/tmp/nbsync-%d/trash", (int)getpid());
  { char cmd[700]; snprintf(cmd, sizeof cmd, "mkdir -p '%s' '%s'", L, S); system(cmd); }
  s = dav_session_new(url, dav_auth_password_new(user, pass), &E); memset(pass, 0, sizeof pass);
  if (!s || dav_files_discover(s, &E)) { printf("FAIL session: %s\n", E.msg); return 1; }
  dav_session_set_log(s, count_req, NULL);
  printf("synctest [%s]\n", PPC_SLICE);

  printf("-- first sync: local files up\n");
  lwrite("a.txt", "alpha\n"); lwrite("d/b.txt", "bravo\n"); lwrite("d/e/deep.txt", "deep\n");
  lwrite("Cafe\xcc\x81.txt", "accent\n");                       /* decomposed, as HFS+ keeps it */
  lwrite(".DS_Store", "junk"); lwrite("d/._b.txt", "junk");
  CHECK(sync_(0) == 0 && R.uploaded == 4 && R.errors == 0, "4 files up (and their folders)");
  CHECK(rexists("a.txt") && rexists("d/b.txt") && rexists("d/e/deep.txt") && rexists("Caf\xc3\xa9.txt"), "they're on the server; the accent arrives composed");
  CHECK(!rexists(".DS_Store") && !rexists("d/._b.txt"), ".DS_Store and ._ files stay here");
  CHECK(sync_(0) == 0 && R.steps == 0, "again: nothing to do (the tree is read once more, to learn the folders' etags)");
  CHECK(sync_(0) == 0 && R.steps == 0 && requests == 1, "and again: one request (the folder's etag hadn't changed)");

  printf("-- changes there come here\n");
  rwrite("new there.txt", "from the phone\n"); rwrite("a.txt", "alpha v2\n");
  CHECK(sync_(0) == 0 && R.downloaded == 2, "2 down");
  CHECK(lread("new there.txt") && !strcmp(lread("new there.txt"), "from the phone\n") && !strcmp(lread("a.txt"), "alpha v2\n"), "new file and edit arrived");
  CHECK(sync_(0) == 0 && R.steps == 0, "again: nothing to do");

  printf("-- an edit here goes up in place\n");
  snprintf(fid, sizeof fid, "%s", rfileid("a.txt"));
  sleep(1); lwrite("a.txt", "alpha v3 from here\n");
  CHECK(sync_(0) == 0 && R.uploaded == 1 && !strcmp(rread("a.txt"), "alpha v3 from here\n"), "uploaded");
  CHECK(!strcmp(rfileid("a.txt"), fid), "same file on the server (fileid kept)");

  printf("-- both edited\n");
  sleep(1); lwrite("a.txt", "edit HERE\n"); rwrite("a.txt", "edit THERE, longer\n");
  CHECK(sync_(0) == 0 && R.conflicts == 1, "a conflict");
  CHECK(!strcmp(lread("a.txt"), "edit THERE, longer\n"), "the server's copy keeps the name here");
  CHECK(count_matching(L, "a (conflicted copy, TestMac") == 1 && rcount_matching("", "a (conflicted copy, TestMac") == 1, "ours is a conflicted copy, here and there");
  sleep(1); lwrite("d/b.txt", "same words\n"); rwrite("d/b.txt", "same words\n");
  CHECK(sync_(0) == 0 && R.conflicts == 0 && R.adopted == 1, "both made the same edit: no conflict");

  printf("-- deletes\n");
  lrm("d/b.txt");
  CHECK(sync_(0) == 0 && R.deleted_remote == 1 && !rexists("d/b.txt"), "deleted here -> deleted there");
  rrm("new there.txt");
  CHECK(sync_(0) == 0 && R.deleted_local == 1 && !lexists("new there.txt") && count_matching(TR, "new there.txt") == 1, "deleted there -> in the Trash here");
  lwrite("x.txt", "x\n"); lwrite("y.txt", "y\n"); sync_(0);
  sleep(1); lwrite("x.txt", "x edited here\n"); rrm("x.txt");
  rwrite("y.txt", "y edited there\n"); lrm("y.txt");
  CHECK(sync_(0) == 0, "edit vs delete, both ways");
  CHECK(rread("x.txt") && !strcmp(rread("x.txt"), "x edited here\n"), "edited here, deleted there: the edit wins (back on the server)");
  CHECK(lread("y.txt") && !strcmp(lread("y.txt"), "y edited there\n"), "edited there, deleted here: the edit wins (back here)");

  printf("-- renames\n");
  snprintf(fid, sizeof fid, "%s", rfileid("x.txt"));
  lmv("x.txt", "x renamed.txt");
  CHECK(sync_(0) == 0 && R.moved_remote == 1 && R.uploaded == 0, "renamed here: moved there, nothing uploaded");
  CHECK(!strcmp(rfileid("x renamed.txt"), fid) && !rexists("x.txt"), "same fileid under the new name");
  snprintf(fid, sizeof fid, "%s", rfileid("d/e/deep.txt"));
  lmv("d", "d moved");
  CHECK(sync_(0) == 0 && R.moved_remote == 1 && R.uploaded == 0 && R.deleted_remote == 0, "a folder renamed here: one move there");
  CHECK(!strcmp(rfileid("d moved/e/deep.txt"), fid) && !rexists("d"), "its files kept their fileids");
  ino = lino("y.txt");
  rmv("y.txt", "y renamed there.txt");
  CHECK(sync_(0) == 0 && R.moved_local == 1 && R.downloaded == 0, "renamed there: renamed here, nothing downloaded");
  CHECK(lino("y renamed there.txt") == ino && !lexists("y.txt"), "same file here (inode kept)");
  ino = lino("d moved/e/deep.txt");
  rmv("d moved", "d back");
  CHECK(sync_(0) == 0 && R.moved_local == 1 && R.downloaded == 0 && R.deleted_local == 0, "a folder renamed there: one rename here");
  CHECK(lino("d back/e/deep.txt") == ino, "its files are the same files here");
  lwrite("z.txt", "zulu\n"); sync_(0);
  ino = lino("z.txt");
  lmv("z.txt", "z here.txt"); rmv("z.txt", "z there.txt");
  CHECK(sync_(0) == 0 && R.uploaded == 0 && R.downloaded == 0, "renamed differently on both sides: nothing copied");
  CHECK(lino("z there.txt") == ino && !lexists("z here.txt") && !rexists("z here.txt") && rexists("z there.txt"), "one file, under the server's name");
  CHECK(sync_(0) == 0 && R.steps == 0, "again: nothing to do");

  printf("-- a folder deleted here while something new arrived in it there\n");
  lwrite("f/one.txt", "1\n"); lwrite("f/two.txt", "2\n"); sync_(0);
  lrm("f"); rwrite("f/three.txt", "3, new there\n");
  CHECK(sync_(0) == 0, "synced");
  CHECK(!rexists("f/one.txt") && !rexists("f/two.txt") && lread("f/three.txt") && !lexists("f/one.txt"), "the old files are gone on both sides; the new one is kept");

  printf("-- many deletes at once wait for a yes\n");
  for (i = 0; i < 30; i++) { snprintf(buf, sizeof buf, "many/%02d.txt", i); lwrite(buf, "m\n"); }
  CHECK(sync_(0) == 0 && R.uploaded == 30, "30 files up");
  lrm("many");
  CHECK(sync_(0) == NB_EDELETES && R.pending_deletes == 30 && rexists("many/00.txt"), "deleting all 30: paused, nothing deleted");
  CHECK(sync_(1) == 0 && R.deleted_remote == 1 && !rexists("many"), "allowed: the folder goes in one delete");

  printf("-- a crash right after an upload, before it was recorded\n");
  sleep(1); lwrite("a.txt", "after the crash\n");
  faultAt = 0; faultAfter = 1;
  CHECK(sync_(0) == DAV_ECANCELED, "stopped right after the upload");
  faultAt = -1;
  CHECK(!strcmp(rread("a.txt"), "after the crash\n"), "the upload itself happened");
  CHECK(sync_(0) == 0 && R.conflicts == 0 && R.adopted == 1 && R.uploaded == 0, "next run: same bytes both sides, adopted, no conflict");
  sleep(1); rwrite("a.txt", "downloaded, then crash\n");
  faultAt = 0; faultAfter = 1;
  CHECK(sync_(0) == DAV_ECANCELED && !strcmp(lread("a.txt"), "downloaded, then crash\n"), "stopped right after a download");
  faultAt = -1;
  CHECK(sync_(0) == 0 && R.conflicts == 0 && R.adopted == 1, "next run: adopted");
  CHECK(count_matching(L, "conflicted") == 1, "still just the one conflicted copy from before");

  printf("-- names that differ only in case (this Mac's disk can't hold both)\n");
  rwrite("Case.txt", "upper\n"); rwrite("case.txt", "lower\n");
  CHECK(sync_(0) == 0 && R.downloaded == 1 && R.skipped == 1, "one comes down, the other is skipped");
  CHECK(sync_(0) == 0 && R.skipped == 1 && R.errors == 0, "and stays skipped, without errors");
  rrm("case.txt"); sync_(0);

  printf("-- a big file (chunked both ways)\n");
  { char cmd[700]; snprintf(cmd, sizeof cmd, "dd if=/dev/urandom of='%s' bs=1048576 count=11 2>/dev/null", lp("big.bin")); system(cmd); }
  CHECK(sync_(0) == 0 && R.uploaded == 1, "11 MB up");
  { char cmd[700]; snprintf(cmd, sizeof cmd, "cp '%s' '%s/big.copy'", lp("big.bin"), S); system(cmd); }
  lrm("big.bin");
  CHECK(sync_(0) == 0 && R.deleted_remote == 1, "deleted here");
  { char cmd[700]; dav_err e; snprintf(cmd, sizeof cmd, "%s/big.copy", S); dav_files_put(s, rp("big2.bin"), cmd, NULL, NULL, NULL, &e); }
  CHECK(sync_(0) == 0 && R.downloaded == 1, "11 MB down");
  { char cmd[1200]; snprintf(cmd, sizeof cmd, "cmp -s '%s' '%s/big.copy'", lp("big2.bin"), S); CHECK(system(cmd) == 0, "same bytes"); }

  CHECK(sync_(0) == 0 && R.steps == 0 && !lexists(".nextbridge-tmp"), "in sync; no temporary files left");

  printf("-- send to Nextcloud only (another pair)\n");
  { char sL[512], sT[128], sS[512];
    memcpy(sL, L, sizeof sL); memcpy(sT, T, sizeof sT); memcpy(sS, S, sizeof sS);
    snprintf(L, sizeof L, "%s-send", sL); snprintf(T, sizeof T, "%s-send", sT); snprintf(S, sizeof S, "%s-send", sS);
    { char cmd[1200]; snprintf(cmd, sizeof cmd, "mkdir -p '%s' '%s'", L, S); system(cmd); }
    sendOnly = 1;
    lwrite("a.txt", "a\n"); lwrite("big.txt", "a big file to free up\n");
    CHECK(sync_(0) == 0 && R.uploaded == 2, "the Mac's files go up");
    rwrite("from cloud.txt", "made in Nextcloud\n");
    CHECK(sync_(0) == 0 && R.downloaded == 0 && !lexists("from cloud.txt"), "nothing comes down");
    lrm("big.txt");
    CHECK(sync_(0) == 0 && R.deleted_remote == 0 && rexists("big.txt"), "deleting here frees the space; Nextcloud keeps it");
    CHECK(sync_(0) == 0 && !lexists("big.txt") && R.downloaded == 0, "and it doesn't come back");
    rwrite("a.txt", "edited in Nextcloud\n");
    CHECK(sync_(0) == 0 && !strcmp(lread("a.txt"), "a\n"), "changes made in Nextcloud don't come down");
    sleep(1); lwrite("a.txt", "edited on the Mac\n");
    CHECK(sync_(0) == 0 && R.conflicts == 1 && rread("a.txt") && !strcmp(rread("a.txt"), "edited on the Mac\n"), "both changed: the Mac's goes up under the name");
    CHECK(rcount_matching("", "a (conflicted copy, Nextcloud") == 1, "and Nextcloud's is kept there as a conflicted copy");
    rrm("a.txt");
    CHECK(sync_(0) == 0 && rexists("a.txt"), "deleted in Nextcloud but still here: it goes up again");
    snprintf(fid, sizeof fid, "%s", rfileid("a.txt"));
    lmv("a.txt", "a moved.txt");
    CHECK(sync_(0) == 0 && R.moved_remote == 1 && !rexists("a.txt") && !strcmp(rfileid("a moved.txt"), fid), "renamed here: renamed there (same file)");
    CHECK(sync_(0) == 0 && R.steps == 0, "in step");
    sendOnly = 0;
    dav_files_delete(s, T, NULL, &E);
    memcpy(L, sL, sizeof sL); memcpy(T, sT, sizeof sT); memcpy(S, sS, sizeof sS);
  }

  printf("-- on demand: placeholders (the Finder mirror)\n");
  { char sL[512], sT[128], sS[512]; char *p; int i;
    memcpy(sL, L, sizeof sL); memcpy(sT, T, sizeof sT); memcpy(sS, S, sizeof sS);
    snprintf(L, sizeof L, "%s-od", sL); snprintf(T, sizeof T, "%s-od", sT); snprintf(S, sizeof S, "%s-od", sS);
    { char cmd[1200]; snprintf(cmd, sizeof cmd, "mkdir -p '%s' '%s'", L, S); system(cmd); }
    onDemand = 1;
    rwrite("a.txt", "alpha in Nextcloud\n"); rwrite("d/b.txt", "bravo\n"); rwrite("skip/s.txt", "synced elsewhere\n");
    CHECK(sync_(0) == 0 && R.placeholders == 2 && R.downloaded == 0, "Nextcloud's files arrive as placeholders; nothing downloads");
    CHECK(nb_is_placeholder(lp("a.txt")) && nb_is_placeholder(lp("d/b.txt")), "0-byte placeholders, typed for NextBridge");
    CHECK(!lexists("skip"), "a folder synced elsewhere is left out");
    CHECK(sync_(0) == 0 && R.steps == 0, "in step");
    CHECK(ondemand_("a.txt", NB_HYDRATE) == 0 && R.downloaded == 1 && !nb_is_placeholder(lp("a.txt")) && !strcmp(lread("a.txt"), "alpha in Nextcloud\n"), "Download Now: the real file, in place");
    CHECK(sync_(0) == 0 && R.steps == 0, "in step after the download");
    sleep(1); lwrite("a.txt", "alpha edited here\n");
    CHECK(sync_(0) == 0 && R.uploaded == 1 && !strcmp(rread("a.txt"), "alpha edited here\n"), "a downloaded file syncs: the edit goes up");
    CHECK(ondemand_("a.txt", NB_FREE) == 0 && R.placeholders == 1 && nb_is_placeholder(lp("a.txt")), "Free Up Space: back to a placeholder");
    CHECK(!strcmp(rread("a.txt"), "alpha edited here\n") && sync_(0) == 0 && R.steps == 0, "Nextcloud keeps it; nothing else happens");
    rwrite("d/b.txt", "bravo edited in Nextcloud\n");
    CHECK(sync_(0) == 0 && R.downloaded == 0 && nb_is_placeholder(lp("d/b.txt")), "a change in Nextcloud only updates the placeholder");
    CHECK(ondemand_("d", NB_HYDRATE) == 0 && !strcmp(lread("d/b.txt"), "bravo edited in Nextcloud\n"), "Download Now on a folder: its files, the latest version");
    CHECK(ondemand_("d", NB_FREE) == 0 && nb_is_placeholder(lp("d/b.txt")), "Free Up Space on a folder");
    sleep(1); { FILE *f = fopen(lp("d/b.txt"), "w"); fputs("written into the placeholder\n", f); fclose(f); }
    CHECK(sync_(0) == 0 && R.uploaded == 1 && !strcmp(rread("d/b.txt"), "written into the placeholder\n"), "something written into a placeholder goes up");
    lwrite("new here.txt", "made in the Finder\n");
    CHECK(sync_(0) == 0 && R.uploaded == 1 && !nb_is_placeholder(lp("new here.txt")), "a new file here goes up and stays");
    p = rfileid("a.txt"); { char fid2[64]; snprintf(fid2, sizeof fid2, "%s", p);
      lmv("a.txt", "a renamed.txt");
      CHECK(sync_(0) == 0 && R.moved_remote == 1 && !strcmp(rfileid("a renamed.txt"), fid2), "renaming a placeholder renames it in Nextcloud"); }
    lrm("a renamed.txt");
    CHECK(sync_(0) == 0 && R.deleted_remote == 1 && !rexists("a renamed.txt"), "deleting a placeholder deletes it in Nextcloud (into Deleted Files)");
    rwrite("gone.txt", "x\n"); sync_(0); rrm("gone.txt");
    CHECK(sync_(0) == 0 && !lexists("gone.txt") && count_matching(TR, "gone.txt") == 0, "deleted in Nextcloud: its placeholder just goes (not to the Trash)");
    for (i = 0; i < 25; i++) { char n[64]; snprintf(n, sizeof n, "many/%02d.txt", i); rwrite(n, "m\n"); }
    sync_(0); lrm("many");
    CHECK(sync_(0) == NB_EDELETES && R.pending_deletes == 25 && rexists("many/00.txt"), "deleting 25 placeholders here waits for a yes (always, in this folder)");
    lwrite("changed.txt", "c\n"); sync_(0); sleep(1); lwrite("changed.txt", "changed, not synced yet\n");
    CHECK(ondemand_("changed.txt", NB_FREE) == 0 && R.deferred == 1 && !nb_is_placeholder(lp("changed.txt")), "Free Up Space leaves a file changed since its last sync");
    onDemand = 0;
    dav_files_delete(s, T, NULL, &E);
    memcpy(L, sL, sizeof sL); memcpy(T, sT, sizeof sT); memcpy(S, sS, sizeof sS);
  }

  dav_files_delete(s, T, NULL, &E);
  { char cmd[700]; snprintf(cmd, sizeof cmd, "rm -rf /tmp/nbsync-%d", (int)getpid()); system(cmd); }
  dav_session_free(s);
  printf("synctest [%s]: %d checks, %d failed\n", PPC_SLICE, checks, fails);
  return fails != 0;
}
